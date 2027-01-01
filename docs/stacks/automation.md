# Automation stack

`stacks/automation/compose.yml` — n8n in queue mode with a dedicated worker,
PostgreSQL 18, Redis 8, and Syncthing.

| Service | Role |
|---------|------|
| `n8n` | Editor, REST API, webhook listener, scheduler |
| `n8n-worker` | Executes workflow nodes off the Redis queue |
| `n8n-db` | PostgreSQL 18 — workflows, credentials, execution history |
| `n8n-redis` | Redis 8 — the Bull job queue |
| `syncthing` | File ingress, driven over its REST API by n8n |

---

## Queue mode, and the trap it sets

`EXECUTIONS_MODE` is `queue`. Nodes do not run in the `n8n` container; they run
in `n8n-worker`. The `n8n` process serves the editor, registers webhooks and
schedules triggers, then pushes jobs onto Redis for the worker to pick up.

This has one consequence that is easy to get wrong and hard to debug:
**`{{ $env.X }}` is resolved by whichever process executes the node.** A
variable set only on `n8n` produces a workflow that looks perfectly configured
in the editor and resolves to an empty string at run time. The failure surfaces
far from its cause — as an `ssh '' 'some command'` that does nothing, rather
than as a missing-variable error.

That is why every variable the workflows read as `$env` lives in a single YAML
anchor, `x-kg-env`, merged into both services:

```yaml
x-kg-env: &kg-env
  KG_AI_HOST: ${KG_AI_HOST}
  # ...

services:
  n8n:
    environment:
      <<: *kg-env
  n8n-worker:
    environment:
      <<: *kg-env
```

Before the anchor, both `environment:` blocks repeated the same keys by hand,
which is precisely how a variable ends up on one service and not the other.
With the anchor, that state is not representable.

`.env` supplies the values; the anchor guarantees they reach both processes.

### Variables that deliberately are *not* in the anchor

Webhook paths. A Webhook node's `path` is registered when the workflow is
**activated**, before any execution context exists, so it cannot be an
expression and n8n cannot read it from the environment. The value is typed into
the node by hand on import.

Three `KG_*_WEBHOOK_PATH` variables were passed in for a year, read by nothing.
A rotation was once carried out against them while the nodes went on listening
on their old paths. They were removed rather than left as decoration.

This is a recurring failure mode in this repository — a value that looks
configured and never reaches its destination. Two more were found and removed
the same way: `N8N_WORKER_VERSION` (the worker image comes from `N8N_VERSION`)
and `N8N_NODE_FUNCTION_ALLOW_BUILTIN` (never passed to any container).

The 2.41.6 upgrade surfaced four more, and they are the reason the deprecation
warnings were misleading: n8n asked for settings that `.env.example` appeared
to supply. Three were wired into both services — see the runtime limits below.
The fourth, `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS`, was deleted instead: n8n
3.0 removes it and makes workers run manual executions unconditionally, so
adopting it early would move real load rather than silence a warning.

The lesson is not about any one variable. A variable that appears in
`.env.example` and in no compose file is indistinguishable, from the outside,
from one that works — until the day its value matters. `make check-env`
compares `.env` against the template; nothing compares the template against
what the containers are actually handed.

---

## Addressing: container names, not public hostnames

Internal calls use the Docker network. n8n reaches Forgejo at
`http://forgejo:3000` — the **internal** port, not the published one — for two
reasons: `forgejo` is on the `N8N_SSRF_ALLOWED_HOSTNAMES` allowlist and the
public hostname is not, and the call never leaves the machine, so it keeps
working while the Cloudflare tunnel is down.

The database and the queue sit on a network of their own, `automation`, with
n8n and its worker: the queue has no password, and Forgejo or ntfy, which the
internet reaches, could otherwise write in it. The network is `internal`, so
neither of the two can go out.

`FORGEJO_WEB_BASE` exists for the opposite case and must never hold the same
value. It is the address a **person** reaches. Notifications build their tap
target from it; a link built from the container address opens nothing on a
phone. Left unset, the workflows emit no link and name the missing key in the
message body instead — a tap that fails is worse than a line saying why.

SSRF protection stays enabled, with an explicit hostname allowlist rather than
being switched off.

---

## Reaching the other machines: roles, aliases, forced commands

The workflows never name a machine. A node's SSH credential reaches
`n8n-runner` on this host; the command then runs `ssh $KG_HYPERVISOR_HOST …` or
`ssh $KG_AI_HOST …`. The two values are **aliases** in `n8n-runner`'s
`~/.ssh/config`, and that file is the only place that knows which machine sits
behind a role:

```
Host <hypervisor-alias>
    HostName <hypervisor-address>
    User root
    IdentityFile ~/.ssh/id_ed25519

Host <ai-node-alias>
    HostName <ai-node-address>
    User <service-user>
    IdentityFile ~/.ssh/id_ed25519
```

It is backed up with the `work` set (`/home/n8n-runner/.ssh`). Cloned onto
another setup, this repository needs those two aliases and the variables below;
nothing in a workflow changes. `make test` fails on a workflow that reaches a
machine by name or holds a private address.

**`n8n-runner` can do little here, on purpose.** It is in no group that means
root — not `docker`, for one — and does not read `.env`. Its `sudo` runs the
orchestrator's genome scripts and nothing else. Every command it receives is
written down by `kg-ssh-gate`, and its key opens no tunnel: see [the server's
own clock, and who enters](host-jobs.md). A flow that needs Docker is a job for
the server's clock instead, and n8n reads the result, as the update checker
does.

**Both keys carry a forced command** on the other side — `n8n-qm-wrap` on the
hypervisor, `n8n-pi-wrap` on the AI node, both from the knowledge-genome
orchestrator's `deploy/`. Only their verbs run; anything else answers
`unauthorized command`. So a probe has to be a verb too: Power Manager asks the
hypervisor `hypervisor-vm-arbiter status $KG_AI_VMID` and the AI node
`pi idle-check`, both read-only. Its earlier probes were `echo up` and
`echo ready`, which no wrapper ever accepted: they failed every time, and the
step after them ran anyway (found on 2026-10-14, after an ingest started against
a node that was not answering).

| Variable | What it is |
|----------|------------|
| `KG_HYPERVISOR_HOST` | The hypervisor's alias in `n8n-runner`'s SSH config |
| `KG_AI_HOST` | The AI node's alias in `n8n-runner`'s SSH config |
| `KG_AI_VMID` | The AI node's guest id on the hypervisor. The wrapper's `ai-node` verbs act on one fixed guest; this must be the same one |
| `KG_HYPERVISOR_MAC` | The hypervisor's Wake-on-LAN address |

### Power Manager

Called as a sub-workflow with `mode` set to `ensure-on`, `ensure-off` or
`status`. It answers `status: ok`, or `status: blocked` with `blocked_by`, and
every caller refuses anything blocked.

- **On battery it switches nothing on.** `ensure-on` first reads every UPS the
  server knows (`upsc -l`, then `ups.status`), as `n8n-runner`, and with `OB`
  or `FSD` in any of them answers `blocked`, with what the UPS said in
  `blocked_by`. In a blackout the UPS handler shuts the hypervisor down after
  the grace period, and only once per outage ([ups](ups.md)): the next ingest,
  or the fifteen-minute safety-net, would otherwise wake it on battery, and at
  low battery it would lose power hard. The check comes before everything,
  the grace period included, since a guest started then is lost a minute
  later. A UPS that cannot be read changes nothing: the lost link has its own
  notice, and without a reading there is no shutdown to protect. `ensure-off`
  and `status` never ask. `tests/test_power_manager.py` holds all of this.
  The gate asks `upsc -l` for the names, so it does not depend on what
  `ups.conf` calls the UPS; a check must not either. After a NUT change,
  `sudo -u n8n-runner sh -c 'for u in $(upsc -l 2>/dev/null); do echo "$u: $(upsc "$u" ups.status 2>/dev/null)"; done'`
  must list every UPS with `OL`.
- **Every wait checks what it waited for.** The hypervisor not waking, the AI
  node not reaching `running`, or not answering over SSH once running, each
  ends in `blocked` — never in `ok`. A node that Proxmox reports as running is
  not taken as answering: the SSH check runs on that branch too.
- **`ensure-off` never suspends by itself.** It stops the AI node, waits for it
  to stop (or answers `blocked`, leaving the hypervisor on), then asks the
  hypervisor's arbiter for `standby-if-idle`. The arbiter refuses while any
  guest is not stopped, while the hypervisor runs a task of its own — a
  backup that started when it woke, a guest shutting down, a console open in
  its web interface — or while someone has a terminal open on it, an SSH shell
  or a tmux left running. So a desktop guest in use, a weekly backup or an
  upgrade over SSH keeps the hypervisor on: `status: ok`, `hypervisor: on`,
  with the arbiter's answer (`skip:<ids>`, `skip:task:<types>` or
  `skip:terminals:<n>`) in `note`. A forgotten shell keeps it on too, until it
  is closed.
- **`standby` means the hypervisor went down and stayed down.** After the
  arbiter's suspend, the flow waits 20 seconds, then asks the hypervisor
  every five seconds for 40 more, with `BatchMode` and a three-second
  timeout. Only ssh's own 255, nothing answering, counts as asleep: any
  other answer, an error included, means it is awake. Awake at any point,
  the answer is `blocked` (the suspend failed, or something woke it at once),
  and the janitor's error reaches the phone. On 2026-11-08 a USB wake left an
  ACPI event firing, the hypervisor woke from every suspend, and for half an
  hour this flow answered `standby` every five minutes: it read only whether
  the arbiter had said `skip:`. A `skip:` is still not checked, so a guest in
  use costs no wait and raises no alarm.

## Hours reminder

`workflows/studio-hours-reminder.json` sends one notification every evening
at 18:00, weekends included, on the ntfy topic `studio`. A tap opens the Grist
hours form, which writes straight into the `Ore` table of the «Studio»
document. **No form means no hours**: the workflow reads nothing back and
filters nothing, because a day without a row adds nothing to any sum, and
neither does a row of zero minutes.

The link is `STUDIO_HOURS_FORM_URL`, from the anchor: the published form's
*Copy link*, a tailnet address that opens only with Tailscale on — Grist has no
public form ([business](business.md#who-can-reach-it)). Unset, the message
names the key instead of carrying a link.

`studio` is a topic of its own, so it can be muted apart from `homelab-jobs`,
and ntfy denies every topic nobody was granted:

```bash
docker exec ntfy ntfy user list                             # who has which topic
docker exec ntfy ntfy access <n8n-user> studio write-only   # the token the workflow sends with
docker exec ntfy ntfy access <phone-user> studio read-only  # the account the phone subscribes with
```

An `admin` user needs no grant. Then subscribe to `studio` in the app.

## Syncthing

Syncthing lives in this stack rather than in `tools` because it works as a pair
with n8n: n8n polls the Syncthing REST API to detect modified files, maps them
to a collaborator, and commits them.

**Reachability.** `STGUIADDRESS=0.0.0.0:8384` makes the API listen on the whole
container network, so n8n can call `http://syncthing:8384` with an
`X-API-Key` header. `syncthing` must be on `N8N_SSRF_ALLOWED_HOSTNAMES` or SSRF
protection blocks it.

**Exposure.** Port 8384 (GUI and API) is published on the host's `127.0.0.1`
only — it is an admin surface, not a LAN service. The sync ports are on the LAN
for peers: 22000 TCP and UDP for data, 21027/UDP for local discovery.

**Volumes.** The entire Syncthing home directory is mounted, not just a
`/config` subpath: v2 keeps its SQLite index database alongside the config, and
the official Docker guide mounts the whole `/var/syncthing`.

The working tree is mounted at an **identical host and container path**, so the
SSH-based commit job running on the host and Syncthing inside the container
refer to the same path and no translation is needed.

---

## Operational notes

- Execution history is pruned automatically: `EXECUTIONS_DATA_PRUNE=true` with
  `EXECUTIONS_DATA_MAX_AGE=168` (7 days).
- Binary data goes to the filesystem, not the database.
- `NODE_OPTIONS=--max-old-space-size=1024` caps n8n's heap.
- Three runtime limits are pinned to what is the default today, on both
  services, because n8n 3.0 shrinks all three: `N8N_RUNNERS_TASK_TIMEOUT`
  (300s → 60s), `N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES` (2 GiB →
  256 MiB) and `N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES` (5000 → 1000). Pinning
  them makes the 3.0 upgrade a version change and nothing else.
- The three `N8N_SSRF_*` settings sit in the anchor both services share. Until
  0.14.0 only `n8n` had them, so a flow tried by hand in the editor was
  protected and the same flow on the worker, where it really runs, was not. A
  host a flow calls must be in `N8N_SSRF_ALLOWED_HOSTNAMES`: on 2026-12-31 the
  active flows called four, `forgejo`, `ntfy`, `syncthing` and `ollama`, all in.
- `N8N_SSRF_BLOCKED_IP_RANGES` keeps the `default` keyword rather than listing
  ranges literally. `default` is n8n's built-in set and it grows; a literal
  list would freeze and quietly stop tracking it. n8n 3.0 adds the CGNAT space
  `100.64.0.0/10` — where Tailscale lives — which costs nothing here, because
  n8n addresses internal services by container name and the SSH hops are not
  n8n requests. Anything that does need a blocked range goes on the hostname
  allowlist.
- Both services run as `PUID:PGID` from `.env`, so files written into the
  mounted data directory stay owned by the host user.

### Upgrading

The 2.x line gets security and critical fixes until
[at least 2027-12-01](https://blog.n8n.io/n8n-v3-is-here/), so 3.x can wait for
a session of its own. It is a one-way step: the way back is the dump.

n8n runs database migrations on startup of the **main** instance. Start `n8n`
alone, wait for `/healthz` to answer, then start the worker — a worker that
comes up mid-migration is a race with nothing to gain.

Migrations are not reversible by restoring the previous image tag, so take a
logical dump first and verify it is restorable rather than assuming it:

```bash
docker compose stop n8n-worker n8n
docker exec <db-container> pg_dump -U n8n -Fc -d n8n > n8n-db.dump
docker exec <db-container> pg_restore -l /path/inside/container.dump   # verify

# bump N8N_VERSION in .env
docker compose pull n8n n8n-worker
docker compose up -d --no-deps n8n          # migrations run here
# wait for healthz, then:
docker compose up -d --no-deps n8n-worker
```

Compare `make healthcheck` on both sides: the workflow, active-workflow,
credential and migration counts are the fingerprint that shows whether a
migration lost anything. See [testing](../testing.md).

Restarting a service that other workflows poll produces a transient failure in
those workflows. Stopping Syncthing for 34 seconds during an upgrade made one
scheduled run fail on its `GET Syncthing folders` node; the next run a minute
later succeeded. Expected, and self-healing.
