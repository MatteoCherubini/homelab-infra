# Tasks stack

`stacks/tasks/compose.yml` — Vikunja, what there is to do and by when. The
reasons and the papers stay where they are: a task says *what* and *when*, and
names the file, the document or the row that says *why*.

| Service | Role |
|---------|------|
| `vikunja` | Web UI, API and SQLite database, in one program |

One container. The image holds that program and nothing else, not even a
shell, so it runs with a read-only root, no capabilities, as `PUID:PGID`. It
writes to its two folders and to a `/tmp` in memory.

---

## Who can reach it

The port is published on `127.0.0.1` only. The way in is `tailscale serve` on
the host, on an HTTPS port of its own:

```bash
sudo tailscale serve --bg --https=10443 3456   # 3456 is VIKUNJA_PORT
tailscale serve status                         # → https://<server>.<tailnet>.ts.net:10443 (tailnet only) → http://127.0.0.1:3456
```

`VIKUNJA_URL` in `.env` is that address, port included. **Never on the
internet:** Vikunja publishes security fixes at nearly every release — 2.9.0
alone closed about two dozen — and nobody outside the tailnet needs it.

It sits on a Docker network of its own, `tasks`, that no other container
joins: a flaw in it does not reach the databases and the passwords on the
shared network. n8n joins it on purpose when a flow needs the API.

**It shares the tailnet's domain with Grist**, which trusts every page of it
([why that matters](business.md#what-the-devices-identity-means)). So a text
copied from elsewhere into a task is worth a look, and an update that fixes a
script injection does not wait.

## Accounts

Vikunja does not read the tailnet's identity: it has passwords of its own.
Registration is off, so an account is made on the server, and the password is
asked rather than written on the command line:

```bash
docker compose exec vikunja /app/vikunja/vikunja user create -u <name> -e <email>
```

There is no mail server behind it, so a lost password is not reset from the
page but the same way:

```bash
docker compose exec vikunja /app/vikunja/vikunja user list
docker compose exec vikunja /app/vikunja/vikunja user reset-password <id> --direct
```

## Reminders

No mail and no ntfy: the phone's own app keeps a copy of the tasks and rings
by itself, with no connection too. On Android it is in beta since 2.9.0, and
wants the address with its port. The browser works everywhere, but it is not
what to count on for ringing.

## Settings

| Setting | Value | Why |
|---------|-------|-----|
| `VIKUNJA_SERVICE_SECRET` | from `.env` | Signs the sessions. Unset, a new one is made at every start and a restart signs every device out |
| `VIKUNJA_SERVICE_ENABLEREGISTRATION` | `false` | [Accounts](#accounts) |
| `VIKUNJA_SERVICE_ENABLELINKSHARING` | `false` | A shared link opens a project with no password. On when a project is shared with someone on the tailnet who has no account |
| `VIKUNJA_SERVICE_ENABLECALDAV` | `false` | On when a calendar has to show the due dates |
| `VIKUNJA_WEBHOOKS_ENABLED` | `false` | On with the first flow that waits for an event. Vikunja refuses private addresses, so a call to n8n also takes `VIKUNJA_OUTGOINGREQUESTS_ALLOWNONROUTABLEIPS` |
| `VIKUNJA_SERVICE_TIMEZONE` | `TZ` | Without it Vikunja counts in GMT |
| `VIKUNJA_DEFAULTSETTINGS_WEEK_START` | `1` | Monday. Read when an account is created; later it is changed in the account's settings |

Mail, metrics and error reporting are off by default, and stay so.

## Folders

| Host path | In the container | What | Backup |
|-----------|------------------|------|--------|
| `${DATA_ROOT}/vikunja/db/vikunja.db` | `/db` | accounts, projects, tasks | copied into `work` |
| `${DATA_ROOT}/vikunja/files` | `/app/vikunja/files` | attachments and backgrounds | in `work` as they are |

Both must exist and belong to `PUID:PGID` before the first start: `make init`
creates them. Docker would create them as root, and Vikunja could not write.

## Backup and restore

The database is copied online with `sqlite3 .backup` before every backup, by
its line in `backup/sqlite.list`. The two go back together, from the same
night, with Vikunja stopped:

```bash
docker compose stop vikunja
# the copies restored from the work set into /tmp/restore (docs/backup.md), then:
docker run --rm -v "$VIKUNJA_DIR:/v" -v /tmp/restore:/r alpine sh -c '
  rm -f /v/db/vikunja.db-wal /v/db/vikunja.db-shm
  cp /r/vikunja.sqlite3 /v/db/vikunja.db
  cp -a /r/files/. /v/files/
  chown -R "$1" /v' sh "$PUID:$PGID"
docker compose up -d vikunja
```

`$VIKUNJA_DIR` is `${DATA_ROOT}/vikunja`, `$PUID` and `$PGID` the values in
`.env`, all set by hand: `.env` is never sourced.

**The way out:** the export in the account's settings gives a zip with every
project, task and attachment. The page promises an email; none will come, and
the zip is downloaded from the same page a moment later, for a week.

## Updating

Vikunja migrates its database at start, and there is no way back but the
copy. Read the release notes and the
[advisories](https://github.com/go-vikunja/vikunja/security/advisories) first.
The image's tags have no `v`: `2.9.1`.

## Memory

| Service | Limit |
|---------|-------|
| `vikunja` | 512 MiB |

A ceiling, not a reservation: it was using about 110 MiB with one account.

## Tested

On the server since the evening of 2026-12-30, with 2.9.1: the health check
passes, and the off-site backup of that night took its database and its
attachments.

Before that, on a laptop and not in Docker: the release's own program in a
sandbox shaped like the image — root read-only, no capabilities, the two
folders and `/tmp` — with the environment `docker compose config` produces.

- **Accounts:** registering from outside answered 404; the account made from
  the command line signed in.
- **Lost password:** reset from the command line, the old one was refused.
- **Export:** made and downloaded with no mail server, attachment included.
- **Restart:** the session was still valid after it.
- **Backup and restore:** the database copied while in use passed
  `integrity_check`, and with the files opened in an empty folder with its
  task and its attachment.
