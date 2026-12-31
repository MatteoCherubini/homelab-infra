# Disk alerts

A disk that is failing, told through ntfy: the RAID through `mdadm`, the
health of every disk through `smartd`.

**This runs on the host, not in Compose.** Both daemons already run there, and
both know how to call a program when something happens. What was missing was
the program: they wrote to root's mail, on a server with no mail.

| Piece | Where |
|-------|-------|
| The script both daemons call, installed to `/usr/local/bin` | `host/kg-disk-alert` |
| The RAID's caller | `PROGRAM` in `/etc/mdadm/mdadm.conf` |
| The disks' caller | a link in `/etc/smartmontools/run.d` |
| The ntfy token, shared with the UPS handler | `/etc/nut/kg-ups.env` |

## Why

RAID 1 hides its own failure, which is what it is for. An array on one disk
answers exactly like a whole one, so the first failure is only useful if
somebody hears of it before the second.

## What is sent

To `homelab-disks`, a topic of its own: rare, and always something to do.

| Event | Priority |
|-------|----------|
| A disk failed; the array runs on one disk; the array is gone; a spare is missing | urgent |
| `smartd` sees a disk getting worse | urgent |
| The monthly check found sectors that differ between the two disks | high |
| The array is whole again; the test of either caller | default |

Everything else — the start of the monthly check, its progress, its end with
no difference — goes to the journal: `journalctl -t kg-disk-alert`.

**The false alarm of every night.** mdadm 4.3 looks for `/dev/md/md<n>` and, when
only `/dev/md<n>` exists, reports `DeviceDisappeared` at every start and at every
daily run. It was fixed upstream in September 2025. The script asks the kernel
first (`/sys/block/md<n>/md/array_state`) and stays silent when the array is
there: an urgent message every night is one nobody reads by the second week.

## Install

On the server, from `/opt/homelab-infra`:

```bash
sudo install -m 0755 host/kg-disk-alert /usr/local/bin/kg-disk-alert
```
```bash
sudo /usr/local/bin/kg-disk-alert TestMessage /dev/md<n>     # → «Disk alert: test» on the phone
```

If nothing arrives, stop here: the token and the topic come first
([core](core.md#ntfy)). Then the RAID:

```bash
sudo cp -a /etc/mdadm/mdadm.conf /etc/mdadm/mdadm.conf.before
echo 'PROGRAM /usr/local/bin/kg-disk-alert' | sudo tee -a /etc/mdadm/mdadm.conf
sudo systemctl restart mdmonitor && systemctl is-active mdmonitor     # → active
```
```bash
sudo mdadm --monitor --scan --oneshot --test               # → a test message; the disks are not touched
```

And `smartd`, which watches the system disk too:

```bash
sudo ln -s /usr/local/bin/kg-disk-alert /etc/smartmontools/run.d/20kg-disk-alert
```
```bash
sudo env SMARTD_MESSAGE='test' SMARTD_DEVICE=/dev/sda SMARTD_FAILTYPE=EmailTest \
  /usr/share/smartmontools/smartd-runner </dev/null        # → a test message
```

A complaint about `/usr/bin/mail` is the package's own hook, and normal.

`make healthcheck` then has a line per array and one per caller. It fails on
an array with a disk missing, and on an alert that is not wired.

## When it comes

1. `cat /proc/mdstat` — `[UU]` is whole, `[U_]` is one disk — and
   `sudo mdadm --detail /dev/md<n>`, which names the disk that left.
2. `make backup` before touching anything: the data is on one disk.
3. The disk's serial number, so the right one is pulled:
   `lsblk -o NAME,SIZE,MODEL,SERIAL`.
4. Power off, change the disk for one at least as large, power on.
5. `sudo mdadm /dev/md<n> --add /dev/<new disk>`, then `cat /proc/mdstat` until
   it reads `[UU]`. «RAID: whole again» arrives by itself.

**Not rehearsed on this server.** A disk that leaves for real is untested.

## What it does not cover

- The script runs on the server: when the whole server is off, nothing is sent.
- The token belongs to a user that can only write, to the `homelab-*` topics
  ([core](core.md#ntfy)): whoever reads it can send a false alarm, and nothing
  else.
- When the disks differ, RAID 1 cannot say which copy is right.
