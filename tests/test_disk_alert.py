#!/usr/bin/env python3
"""
Tests for host/kg-disk-alert and for the disks section of the health check —
standard library only, nothing sent: curl, logger and systemctl are recording
stand-ins, and the kernel's files are a tree made for each test.

What each test pins is a way of going wrong that would not announce itself: a
failed disk nobody hears of, a false alarm every night that teaches people to
ignore the topic, a health check that is green on an array with one disk.
"""

import os
import subprocess
import tempfile
import unittest

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ALERT = os.path.join(BASE, "host", "kg-disk-alert")
HEALTH = os.path.join(BASE, "scripts", "healthcheck.sh")


def write(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)
    return path


class Machine(unittest.TestCase):
    """A server of our own: a PATH with the stand-ins first, a /sys/block."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        self.sent = os.path.join(self.root, "sent")
        self.stand_in("curl", 'for a; do printf "%s\\n" "$a"; done > "$SENT"; exit "${CURL_EXIT:-0}"')
        self.stand_in("logger", "exit 0")
        self.stand_in("systemctl", 'for a; do last=$a; done; case " $STOPPED " in *" $last "*) exit 3 ;; esac')
        self.conf = write(self.at("kg-ups.env"), "NTFY_TOKEN=tk_test\n")

    def at(self, *parts):
        return os.path.join(self.root, *parts)

    def stand_in(self, name, body):
        write(self.at("bin", name), "#!/bin/sh\n" + body + "\n", 0o755)

    def array(self, name="md9", state="clean", disks=2, missing=0, action="idle"):
        for f, v in (("array_state", state), ("raid_disks", disks),
                     ("degraded", missing), ("sync_action", action)):
            write(self.at("block", name, "md", f), f"{v}\n")

    def run_it(self, cmd, **env):
        # Nothing of the caller's: a SMARTD_MESSAGE left in the shell would
        # turn every mdadm event into a smartd one.
        full = {"PATH": self.at("bin") + ":/usr/bin:/bin", "SENT": self.sent, "STOPPED": "",
                "KG_DISK_ALERT_CONF": self.conf, "SYS_BLOCK": self.at("block"),
                "MDADM_CONF": self.at("mdadm.conf"), "SMARTD_RUN": self.at("run.d")}
        full.update(env)
        return subprocess.run(cmd, env=full, capture_output=True, text=True, timeout=30)


class DiskAlert(Machine):

    def alert(self, *args, **env):
        r = self.run_it([ALERT, *args], **env)
        self.message = None
        if os.path.exists(self.sent):
            with open(self.sent) as f:
                self.message = f.read()
            os.remove(self.sent)
        return r

    def assertSent(self, title, priority):
        self.assertIsNotNone(self.message, "nothing was sent")
        self.assertIn(f"Title: {title}", self.message)
        self.assertIn(f"Priority: {priority}", self.message)
        self.assertTrue(self.message.rstrip().endswith("/homelab-disks"), self.message)

    def test_a_failed_disk_is_urgent_and_named(self):
        for event in ("Fail", "FailSpare"):
            self.assertEqual(self.alert(event, "/dev/md9", "/dev/sdb").returncode, 0)
            self.assertSent("RAID: a disk failed", "urgent")
            self.assertIn("/dev/sdb left /dev/md9", self.message)

    def test_one_disk_left_is_urgent(self):
        self.alert("DegradedArray", "/dev/md9")
        self.assertSent("RAID: running on one disk", "urgent")

    def test_the_nightly_false_alarm_stays_silent(self):
        # mdadm 4.3, every day, about an array the kernel has.
        self.array(state="active")
        r = self.alert("DeviceDisappeared", "/dev/md/md9")
        self.assertEqual(r.returncode, 0)
        self.assertIsNone(self.message)
        self.assertIn("false alarm", r.stdout)

    def test_an_array_that_is_gone_is_urgent(self):
        self.alert("DeviceDisappeared", "/dev/md/md9")
        self.assertSent("RAID: the array is gone", "urgent")

    def test_an_array_that_stopped_is_urgent(self):
        for state in ("inactive", "clear", "broken"):
            self.array(state=state)
            self.alert("DeviceDisappeared", "/dev/md9")
            self.assertSent("RAID: the array is gone", "urgent")

    def test_the_monthly_check_speaks_only_when_the_disks_differ(self):
        self.alert("RebuildFinished", "/dev/md9")
        self.assertIsNone(self.message)
        self.alert("RebuildFinished", "/dev/md9", "mismatches found: 0")
        self.assertIsNone(self.message)
        self.alert("RebuildFinished", "/dev/md9", "mismatches found: 128 (on raid level 1)")
        self.assertSent("RAID: the two disks differ", "high")
        self.assertIn("128 sectors", self.message)

    def test_routine_events_go_to_the_journal_only(self):
        for event in ("NewArray", "RebuildStarted", "Rebuild20", "MoveSpare"):
            self.assertEqual(self.alert(event, "/dev/md9").returncode, 0)
            self.assertIsNone(self.message, event)

    def test_smartd_is_heard(self):
        self.alert(SMARTD_MESSAGE="Device: /dev/sda, 8 Currently unreadable sectors",
                   SMARTD_DEVICE="/dev/sda", SMARTD_FAILTYPE="CurrentPendingSector")
        self.assertSent("Disk warning: /dev/sda", "urgent")
        self.assertIn("8 Currently unreadable sectors", self.message)

    def test_smartd_wins_over_the_arguments_of_its_runner(self):
        self.alert("/tmp/message", "root", SMARTD_MESSAGE="x", SMARTD_DEVICE="/dev/sda")
        self.assertSent("Disk warning: /dev/sda", "urgent")

    def test_the_tests_of_both_callers_arrive_quietly(self):
        self.alert("TestMessage", "/dev/md9")
        self.assertSent("Disk alert: test", "default")
        self.alert(SMARTD_MESSAGE="TEST", SMARTD_FAILTYPE="EmailTest")
        self.assertSent("Disk alert: test", "default")

    def test_the_ups_topic_in_the_shared_file_is_not_used(self):
        write(self.conf, "NTFY_TOKEN=tk_test\nNTFY_URL=http://127.0.0.1:8091/homelab-power\n")
        self.alert("Fail", "/dev/md9", "/dev/sda")
        self.assertSent("RAID: a disk failed", "urgent")

    def test_what_cannot_be_sent_is_an_error(self):
        self.assertNotEqual(self.alert("Fail", "/dev/md9", CURL_EXIT="22").returncode, 0)
        write(self.conf, "")
        r = self.alert("Fail", "/dev/md9")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("no NTFY_TOKEN", r.stdout)
        self.assertEqual(self.alert().returncode, 2)


class DisksHealth(Machine):

    def setUp(self):
        super().setUp()
        # A healthy server. Each test breaks one thing.
        self.array()
        self.prog = write(self.at("sbin", "kg-disk-alert"), "#!/bin/sh\n", 0o755)
        write(self.at("mdadm.conf"), f"MAILADDR root\nPROGRAM {self.prog}\n")
        os.makedirs(self.at("run.d"))
        write(self.at("run.d", "10mail"), "#!/bin/sh\n", 0o755)
        self.link = self.at("run.d", "20kg-disk-alert")
        os.symlink(self.prog, self.link)

    def check(self, **env):
        r = self.run_it([HEALTH, "disks"], **env)
        return r.returncode, r.stdout

    def assertRed(self, *words, **env):
        code, out = self.check(**env)
        self.assertEqual(code, 1, out)
        for w in words:
            self.assertIn(w, out)

    def test_a_healthy_server_is_green_on_all_three(self):
        code, out = self.check()
        self.assertEqual(code, 0, out)
        self.assertIn("2 of 2 disks, clean", out)
        self.assertIn("3 passed, 0 failed", out)

    def test_one_disk_missing_is_red_even_when_clean(self):
        self.array(missing=1)
        self.assertRed("1 of 2 disks, clean")

    def test_a_rebuild_is_red_and_says_so(self):
        self.array(state="active", missing=1, action="recover")
        self.assertRed("1 of 2 disks, active, recover")

    def test_the_monthly_check_is_not_a_fault(self):
        self.array(state="active", action="check")
        code, out = self.check()
        self.assertEqual(code, 0, out)
        self.assertIn("active, check", out)

    def test_an_array_that_does_not_run_is_red(self):
        for state in ("inactive", "readonly", "broken", ""):
            self.array(state=state)
            self.assertRed("raid: md9")

    def test_every_array_is_read(self):
        self.array("md8", missing=1)
        self.assertRed("raid: md8")

    def test_an_alert_nobody_wired_is_red(self):
        write(self.at("mdadm.conf"), "MAILADDR root\n#PROGRAM /usr/local/bin/kg-disk-alert\n")
        self.assertRed("no PROGRAM")
        os.remove(self.at("mdadm.conf"))
        self.assertRed("cannot read")

    def test_a_script_that_is_gone_is_red_for_both_callers(self):
        os.remove(self.prog)
        self.assertRed("is missing or not executable", "no link to kg-disk-alert")

    def test_a_missing_link_is_red(self):
        os.remove(self.link)
        self.assertRed("no link to kg-disk-alert")

    def test_a_stopped_service_is_red(self):
        self.assertRed("mdmonitor is not running", STOPPED="mdmonitor")
        self.assertRed("smartd is not running", STOPPED="smartmontools")

    def test_a_machine_with_neither_has_no_line(self):
        code, out = self.check(SYS_BLOCK=self.at("none"), SMARTD_RUN=self.at("none"))
        self.assertEqual(code, 0, out)
        self.assertNotIn("Disks", out)


if __name__ == "__main__":
    unittest.main()
