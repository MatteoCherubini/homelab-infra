# The server's own clock, and who enters

What the server does by itself, without n8n; and the two pieces that say who
logs in over SSH and what n8n runs there.

**This runs on the host, not in Compose.** Every file is in `host/` or
`scripts/`; the ones in `host/` are installed by hand, once and after every
change. `make healthcheck` fails when an installed copy is not the one here.

| Piece | What it does | Tells |
|-------|--------------|-------|
| `homelab-backup.timer` → `scripts/nightly_backup.py` | The backup, every night at 02:30, with a second attempt two hours later ([backup](../backup.md#every-night)) | `homelab-jobs` |
| `homelab-check-updates.timer` → `scripts/check_updates.py` | The release check, weekdays at 21:45, into a file n8n reads at 22:00 ([updating](../updating.md)) | n8n does |
| `homelab-watch.timer` → `scripts/server_watch.py` | Every five minutes: temperatures, full disks, failed units, commands of n8n's never seen before | `homelab-alerts` |
| `kg-login-alert`, from PAM | An SSH login from somewhere new | `homelab-alerts`, urgent |
| `kg-ssh-gate`, from `sshd` | Writes down every command n8n sends | the journal |

## Why

**n8n had the keys of the whole server.** It logs in as `n8n-runner`, and that
account was in the `docker` group, which on any machine means root: one
`docker run` with `/` mounted reads and writes every file. Two of its
thirty-two SSH steps needed it, the nightly backup and the release check. The
server now starts those two by itself, and the account is out of the group:
whoever breaks into n8n no longer finds `.env`, the databases' files or the
backup keys behind it.

**Nobody would have noticed a stranger.** A login left a line in the journal
among two thousand a day of n8n's own.

## Install

On the server, from `/opt/homelab-infra`, in this order. Nothing here restarts
a service. The first step needs the phone subscribed to `homelab-alerts` on
this server ([core](core.md#ntfy)).

**1. The three clocks.**

```bash
sudo install -m 0644 host/homelab-*.timer host/homelab-*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-check-updates.timer homelab-watch.timer
systemctl list-timers 'homelab-*'          # three lines, with the next time of each
```

They run as `homelab`, the account that owns this repository, and read the ntfy
token from `/etc/nut/kg-ups.env`, the UPS handler's file. The zone is written in
the units: change it there, not on the server.

**2. Prove them** before taking anything away from n8n:

```bash
sudo systemctl start homelab-check-updates && ls -l /var/lib/homelab-updates/report.json
sudo systemctl start homelab-backup        # as long as a backup takes → «Homelab - Backup OK»
```

**3. n8n's two flows.** *Homelab Backup*: unpublish it, then delete it. *Homelab
Update Checker*: import `workflows/homelab-update-checker.json` over it, publish
it, run it once by hand.

**4. The account loses its powers.**

```bash
sudo gpasswd -d n8n-runner docker
sudo chmod 750 <DATA_ROOT>
sudo chown root:homelab <MEDIA_ROOT> && sudo chmod 750 <MEDIA_ROOT>
sudo -u n8n-runner docker ps                          # → permission denied
sudo -u n8n-runner cat /opt/homelab-infra/.env        # → Permission denied
sudo -l -U n8n-runner                                 # the orchestrator's genome scripts, nothing else
```

A container mounts the folder it needs, below those two, and does not pass
through them.

**5. The gate.** `sshd -t` comes before the reload: a mistake there would
otherwise close the door to everybody.

```bash
sudo install -m 0755 host/kg-ssh-gate /usr/local/bin/kg-ssh-gate
sudo install -m 0644 host/sshd-n8n-runner.conf /etc/ssh/sshd_config.d/n8n-runner.conf
sudo sshd -t && sudo systemctl reload ssh
journalctl -t kg-ssh-gate -f -o cat                   # a line a minute, from n8n
```

**6. The login alert.** The list first: without it, n8n's login of every minute
is news too.

```bash
sudo install -m 0755 host/kg-login-alert /usr/local/bin/kg-login-alert
printf '%s\n' '<user>@<laptop, tailnet address>' '<user>@<laptop, home address>' 'n8n-runner@172.20.*' \
  | sudo tee /etc/kg-login-alert.known
sudo cp -a /etc/pam.d/sshd /etc/pam.d/sshd.before
sudo sed -i '1i session optional pam_exec.so type=open_session quiet /usr/local/bin/kg-login-alert' /etc/pam.d/sshd
```

`172.20.*` is the network n8n leaves from: `HOMELAB_SUBNET` in `.env`. **Keep
the session open and log in from a second one** before closing the first. Then
log in from anywhere not listed: the phone must ring.

`make healthcheck` then has six lines more: three under *Clocks*, three under
*Access*.

## What the watch tells

| Problem | Limit |
|---------|-------|
| The processor is hot | 90 °C, over again below 80 |
| The GPU is hot | 87 °C, over again below 77 |
| The GPU does not answer | `nvidia-smi` fails: the driver was updated under it ([ai](ai.md)) |
| A disk is filling up | 85%, over again below 80 |
| A systemd unit failed | any, until it works again or `sudo systemctl reset-failed <unit>` |
| n8n ran a command never seen before | — |

Each one is told once, and once more when it is over. The second limit is there
because a value that sits on the first would ring all day. What was told is in
`/var/lib/homelab-watch/state.json`; deleting it tells everything again.

## The gate that listens

`kg-ssh-gate` stands in front of every command of n8n's (`ForceCommand`) and
**refuses nothing**: it writes the command down and runs it. A closed list
written from memory would stop a flow on a Sunday; this one is written by the
flows themselves:

```bash
journalctl -t kg-ssh-gate -o cat --since -30d | sort | uniq -c | sort -rn
```

What changes at each run — a genome's name, a file, a comment — is written `…`,
only where the command has exactly the form the flows give it. A command that
adds something of its own is written whole, and is new.

The same file closes the account's tunnels and terminals: the key ran commands
and also reached whatever listens only on this server.

The first days bring a few messages, one for each command not run since the
installation. After that, a new one means that a flow was changed, or that
somebody else is writing them.

## When an alert comes

**A login that was not you.** From a machine that is trusted:

1. Who is in, and since when: `who`, then
   `journalctl -u ssh -o cat --since -2h | grep Accepted` — the address, and the
   fingerprint of the key.
2. Out with the key: remove its line from that user's `~/.ssh/authorized_keys`
   (`ssh-keygen -lf ~/.ssh/authorized_keys` names each by fingerprint), then
   `sudo loginctl terminate-user <user>`.
3. The account can use Docker, so it could read everything: treat every secret
   in `.env` as known, and start from the backup's nightly key and ntfy.

**A command that no flow explains.** Unpublish the flows, or stop n8n
altogether: `docker compose stop n8n n8n-worker`. Then read which run sent it,
in n8n's executions at that minute.

## Two choices worth knowing

**The line in PAM comes first, and only at the login.** `pam_exec` hands the
program the environment PAM has built so far, and further down `pam_env` adds
what the user wrote in their own `~/.pam_environment`. With the line below it,
or without `type=open_session`, any account that logs in runs a library of its
own as root. Tried with the real PAM on 2026-12-31, both ways. The health check
fails on either.

**The new commands are told by the watch, not by the gate.** The gate runs as
the account it watches, so it holds no token and no memory of its own: it only
writes in the journal, which that account cannot erase.

## What it does not cover

- **A server that is off tells nobody.** Everything here runs on it.
- **The long way round is still open.** n8n holds Syncthing's key, Syncthing
  writes in the genomes' folders, their `.git` included, and git runs there
  every minute as `homelab`, who has Docker. It closes with an account for the
  genomes alone.
- `n8n-runner` may still run, through `sudo`, the genomes' scripts of the
  orchestrator: a closed list, in `/etc/sudoers.d`.
- A login from the laptop is silent, whoever is sitting at it.
- A container that stops is not told: `make health`.
- **Not rehearsed on this server** until the first installation. The scripts,
  the gate on the server's own version of `sshd`, and the alert through the
  real PAM library were tried on a laptop.
