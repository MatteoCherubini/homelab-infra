# Testing and verification

Two layers, deliberately separate: one that never touches the infrastructure,
and one that can only be run against it.

---

## `make test` — offline, no Docker

Runs with no network, no containers and no `.env`. That is what lets it run on
a freshly cloned laptop and in CI, and lets it run *before* touching the server
rather than after.

| Check | Why |
|-------|-----|
| Shell syntax, and `shellcheck` at `warning` severity | Behavioural defects only, not style — a gate that reports everything stops being read |
| Python syntax | |
| Tracked JSON parses | `services_metadata.json` drives the checker; `workflows/` are n8n exports, and broken JSON surfaces at import time, which is when it is needed; a stack's settings file, like Immich's, stops that service from starting |
| Every file in `workflows/` carries its n8n id and name | An import replaces a flow only when the ids match, otherwise it adds a second one; and `make healthcheck` cannot tell which flow in n8n a file without an id is. A flow written by hand has none until its first import: the hours reminder went a week like that, the health check red on it |
| Every compose file parses, every include resolves | A wrong include path breaks *every* compose command, not just that stack |
| Every network has a fixed address, outside Docker's own pools, and none overlap | A network Docker numbers on its own can take another's address at a reboot, and then nothing starts |
| A stack the root file does not include has its own `name:`, joins the network as `external`, and is asked by the Makefile, the health check and the update checker | The AI stack runs apart so a GPU failure stops only it; a tool that forgets that project reports Ollama as missing, or drops it from the update manifest without a word |
| Workflows and host scripts reach other machines by role, never by name or private address | A host name or an address written in is silently wrong on the next machine this is cloned to |
| Every event the UPS runbook configures has a case in `host/kg-ups-handler`, and its `upsmon.conf` sets `POWERDOWNFLAG` | NUT is configured by hand from the runbook; an event renamed on one side only ends in "unknown event" during the outage itself, and a missing flag means no killpower, silently |
| The topics table in [core](stacks/core.md#ntfy) names the topics the repository publishes to | A subscription to a topic nobody writes to gives no error, only silence |
| No private key or JWT in tracked files; `.env` not tracked | The check that matters before publishing |
| No name of this installation in tracked files: the machines, domains and addresses listed in `.private-names`, which git ignores | Roles and placeholders only, because the repository is meant to be published. Without the file the check is a skip, not a pass |
| Unit tests | See below |

**Checks that cannot run produce an explicit skip, not a pass.** A test that
reports success without having executed is worse than no test, because it
removes the reason to look elsewhere. On a machine without `shellcheck` the
suite reports one skip rather than a clean sweep.

### The unit tests

148 tests, standard library only — nothing to install — with HTTP calls replaced
by canned responses.

They began for one reason: `scripts/check_updates.py` **fails silently**. If
release selection wrongly discards a valid release it raises nothing and
reports "no updates", which is indistinguishable from there genuinely being
none. Each test pins one concrete way of failing like that, including the
defects found in this codebase — picking whichever release the forge listed
first, matching pre-release keywords as bare substrings, and a display name
carried over from the previous service (or a crash, when a dependency came
first). Others check that the manifest reads both compose projects, and that
a calendar version is searched across years rather than kept on one.

`tests/test_check_updates.py` also asserts on `services_metadata.json` itself:
a service that loses its `repo` or owner/name pair stays *tracked* but becomes
*uncheckable*, which is exactly the case that goes unnoticed. The same goes for a
`versioning` value outside the known ones.

`tests/test_power_manager.py` reads `workflows/power-manager.json` as a graph:
no Wake-on-LAN and no AI node start can be reached without the battery gate,
`ensure-on` meets it first, `ensure-off` never does. The gate's command runs
for real under `/bin/sh` against a fake `upsc`: on battery the flow ends in
`blocked`, on mains or with no reading it goes on. A wake on battery shows
nothing until a blackout, so this is the only place it can be seen. The
standby is pinned the same way: `hypervisor: standby` is reachable only
through the check that the hypervisor went down, and that check runs under
`/bin/sh` against a fake `ssh` that stays down, never goes down, answers with
an error, or comes back after two calls.

`tests/test_disk_alert.py` runs `host/kg-disk-alert` for real against a fake
`curl` and a `/sys/block` of its own: a failed disk is urgent and named, the
false alarm mdadm raises every night stays silent, an array that is gone does
not, and a message that cannot be sent is an error. The disks section of the
health check runs the same way: green on a healthy server, red on an array
with a disk missing and on an alert that is not wired.

`tests/test_host_jobs.py` covers what the server does from its own clock. The
nightly backup runs against a script that succeeds, fails once, fails twice, or
dies without a report. The watch tells each problem once, stays quiet on a value
that sits on its limit, and tries again what did not leave. `kg-ssh-gate` runs
for real: the command behaves as it would have, and nothing added to a known
one hides behind the dots. `kg-login-alert` is silent for the listed logins and
urgent for every other, and takes nothing from the environment. The clocks and
access sections of the health check are green on a server as the runbook leaves
it, and red on one thing broken at a time.

### Has the suite ever failed?

A suite that has only ever been green is unproven. This one was verified by
injecting six faults and confirming each is caught: broken YAML, a missing
include target, a committed JWT, a committed private key, broken shell syntax,
and the release-selection regression reintroduced. The last fails with
`'n8n@2.39.9' != 'n8n@2.39.10'`. The battery gate of Power Manager was
verified the same way, on 2026-11-02: ten faults planted in the flow (the gate
bypassed, its branches swapped, put only in front of Wake-on-LAN, blind to
`OB`, closed on an unreadable UPS, reading only the first UPS, in front of
`ensure-off`, answering `ok`, without the UPS's words, a second Wake-on-LAN
around it), each one caught. The standby check on 2026-11-09: eleven faults
(the check bypassed, its branches swapped, no `BatchMode`, a long timeout,
always "down", any failed command taken as asleep, one probe only, two
minutes of waiting, the AI node asked instead, `blocked` answering `ok`, a
`skip:` sent through the check), each one caught. The disk alerts and the topics table on
2026-12-30: nineteen faults (a failed disk not sent, the nightly false alarm
back, a real disappearance taken for one, the UPS's topic used, a message that
did not leave answering `ok`, an array with a disk missing shown green, a
`PROGRAM` line in a comment taken as wired, a topic nobody writes to), each one
caught. The server's own jobs on 2026-12-31: thirty-five faults (a second
attempt after a minute, a night told to nobody that answers `ok`, yesterday's
report taken as today's, a command hidden behind the dots, a list that matches
a longer address, a clock without its time zone, the account back in a group
that means root), each one caught.

---

## `make healthcheck` — against the running system

`docker compose ps` reports that a process is alive, which is not the same as
the service working.

This queries each service's health endpoint and, where a service returns
something meaningful, **asserts on the response body too** — Nginx and Forgejo
both answer `200` from the frontend while the backend behind them is broken.

It also prints a fingerprint of the n8n database: workflow count, active
workflows, credentials, migrations applied. And it fails when the last
successful off-site backup is older than `BACKUP_MAX_AGE_HOURS` — the check
that still works when the nightly notification itself never left — and when
another machine's newest configuration copy is older than
`HOST_CONFIG_MAX_AGE_DAYS`. See [backup](backup.md). Comparing that fingerprint on both
sides of an upgrade is the most direct way to notice that a migration lost
something.

For each flow kept in `workflows/`, it checks that n8n runs that very flow:
present under the file's id, published, and with no other active flow of the
same name. An import replaces a flow only when the ids match, and otherwise
adds a second one; it also always leaves the flow unpublished. Both happened
to the nightly backup in October 2026, when it was a flow, and either would have
gone unnoticed until a night was missing.

For every proxy host with a certificate, it reads the certificate Nginx
serves, as a browser would, and fails when fewer than `CERT_MIN_VALID_DAYS`
remain. NPM renews by itself and reports a failed renewal only in its own log,
where two of them went unread for three weeks. See [core](stacks/core.md).

Where NUT is installed it also reads every UPS the server knows, and fails
unless the status is on line: a UPS the server cannot read protects nothing,
and says so nowhere else. See [ups](stacks/ups.md).

Where there is a RAID array it reads its state from the kernel, and fails when
a disk is missing: every service answers as before on an array with one disk.
It also fails when the alert that should report it is not wired, for the array
and for `smartd`. See [disks](stacks/disks.md).

It reads the three clocks the server starts by itself, and fails when one is
not installed, is not the one in `host/`, is stopped, or failed at its last
run. Where n8n's account exists, it fails when the account is in a group that
means root or can read the secrets or the data, when its commands are not
written down, and when a login tells nobody. See [the server's own
clock](stacks/host-jobs.md).

Where the NVIDIA driver is installed it asks `nvidia-smi` for the GPU and
systemd for `nvidia-persistenced`, and fails if either does not answer. An
unattended driver update breaks both while Ollama keeps answering on what it
loaded at start, so no other check shows it: in December 2026 it went eleven
days that way. See [ai](stacks/ai.md#unattended-driver-upgrades-will-break-this).

It runs every check before reporting, rather than stopping at the first
failure — when you are comparing before and after an upgrade, the full picture
is the point — and exits non-zero if any of them failed, so it can gate a
rollback.

```bash
make healthcheck              # everything
./scripts/healthcheck.sh n8n  # one service
```

Container names are resolved through `docker compose ps -q` rather than
assuming the project prefix, and ports are read from `.env` — key by key, not
by sourcing it. See [configuration](configuration.md).

---

## What neither layer covers

A full restore. `make backup-restore-test` brings every set back from
off-site and proves it opens — every Postgres dump with `pg_restore -l`, every
SQLite copy with `pragma integrity_check`, every copy of another machine against
its checksum, every other file verified against the repository — but nothing automated rebuilds a service from them into a
scratch instance. Restoring a
whole service, or the whole server, remains a manual exercise, described in
[backup](backup.md).
