# Architecture

A single Ubuntu Server host running twenty services in ten stacks, run as
two Docker Compose projects, plus what deliberately runs on the host rather
than in a container: the UPS subsystem, the disk alerts, and [the server's own
clock](stacks/host-jobs.md).

---

## Stacks

`docker-compose.yml` at the root does four things: it fixes the project name,
it includes the stacks, it declares the shared networks, and it names the one
shared volume. Each stack is a directory under `stacks/` containing a single
`compose.yml`.

```yaml
name: homelab-infra
include:
  - stacks/core/compose.yml
  - stacks/automation/compose.yml
  - stacks/git/compose.yml
  - stacks/tools/compose.yml
  - stacks/security/compose.yml
  - stacks/photos/compose.yml
  - stacks/documents/compose.yml
  - stacks/business/compose.yml
  - stacks/tasks/compose.yml
```

Disabling a stack is commenting out one line. Stacks are grouped by
responsibility, not by dependency, so a stack can be removed without unpicking
the others.

| Stack | Services | Doc |
|-------|----------|-----|
| `core` | nginx, cloudflared, ntfy | [core](stacks/core.md) |
| `ai` (own project) | ollama | [ai](stacks/ai.md) |
| `automation` | n8n, n8n-worker, n8n-db, n8n-redis, syncthing | [automation](stacks/automation.md) |
| `git` | forgejo | [git](stacks/git.md) |
| `security` | vaultwarden | [security](stacks/security.md) |
| `tools` | excalidraw | [tools](stacks/tools.md) |
| `photos` | immich-server, immich-db, immich-redis | [photos](stacks/photos.md) |
| `documents` | paperless, paperless-db, paperless-redis | [documents](stacks/documents.md) |
| `business` | grist | [business](stacks/business.md) |
| `tasks` | vikunja | [tasks](stacks/tasks.md) |

The two networks that more than one stack names, `homelab` and `security`, are
declared at the root and inherited through the merge, so included files must
not redeclare them. A network that belongs to one stack is declared there.

**The `ai` stack is the exception:** it holds the GPU, so it runs as a project
of its own, `homelab-ai`, under its own systemd unit, and joins the network as
`external` (`homelab-infra_homelab`, a name the fixed project name keeps
stable). A broken NVIDIA driver then stops Ollama and nothing else. See
[the AI stack](stacks/ai.md#a-project-of-its-own).

---

## Networking

Services address each other by service name, over Docker bridge networks. **A
service joins the shared one, `homelab`, when it needs it, not by default:** a
container broken into reaches every service and every database on its networks,
so whoever has nobody to talk to sits apart.

| Network | Who joins it | Why |
|---------|--------------|-----|
| `homelab` | nginx, cloudflared, ntfy, forgejo, n8n with its worker, syncthing, ollama, excalidraw | They call each other. The subnet comes from `HOMELAB_SUBNET` |
| `automation` | n8n, its worker, its database, its queue | The queue has no password, and whoever writes in it hands n8n its work. `internal`: the database and the queue cannot go out |
| `security` | Vaultwarden, nginx | Nginx is its only way in |
| `documents` | Paperless, its database, its queue | Nothing else calls Paperless |
| `photos` | Immich, its database, its queue | Nothing else calls Immich |
| `business` | Grist | It believes the identity header on every request, and any container beside it could send one: see [business](stacks/business.md#who-you-are-a-header-grist-believes) |
| `tasks` | Vikunja | Nothing calls it |

A flow that needs one of them adds n8n to that network, in the compose file,
where it can be read.

**Every network has a fixed address.** The unit takes the networks down when
the server stops, and Compose creates them again, in parallel, when it starts.
A network without a `subnet` takes the first free one in
[Docker's own pools](https://docs.docker.com/engine/network/#subnet-allocation),
172.17 to 172.31 and 192.168, and `homelab` declares an address in there. On
2027-01-01, at a reboot, the network of the tasks stack came first and took it:
Docker answered `Pool overlaps with other one on this address space`, and not
one service started. Three networks had that one chance in three; four more
would have made it seven in ten.

So each network declares its own `/24` in 172.16.0.0/16, private and outside
those pools, and `make test` fails on one that does not. A new network takes
the next free number. `homelab` keeps its address, which the tailnet's route
and Forgejo's webhooks know: with every other network fixed, nothing of ours
is handed it. On a LAN or a VPN that already uses 172.16, change them together.

**What this does not stop.** A bridge network still goes out, unless it is
`internal`: a container on any of the others reaches the internet, the LAN and
the ports this server publishes on it. The networks keep one service's fall
away from the others' databases; they are not a wall around the host.

Internal calls use container addresses and internal ports, never public
hostnames: n8n reaches Forgejo at `http://forgejo:3000`, not through the proxy.
This keeps working when the tunnel is down, never leaves the machine, and
avoids a round trip out and back in.

n8n's SSRF protection stays enabled, with an explicit hostname allowlist
(`N8N_SSRF_ALLOWED_HOSTNAMES`) rather than being switched off. A service that
n8n needs to call must be added there, or the request is blocked.

## Host network and physical topology

The Docker network above sits on a physical layout described nowhere else. It
cost an afternoon to reconstruct from switch screenshots after a house move,
which is the only argument this section needs.

The server has **one** interface, addressed statically in
`/etc/netplan/50-cloud-init.yaml`:

| | |
|---|---|
| Server | `<server-address>/24` on its one interface |
| Gateway and DNS | `<gateway>` — an OPNsense firewall on a small board |
| Hypervisor | `<hypervisor-address>` |

Static rather than DHCP, because the addresses are dependencies: the UPS
handler and the workflows reach the hypervisor through SSH forced commands,
and a lease that moves breaks them silently. Each address is written in one
place on the server — `n8n-runner`'s SSH aliases, `/etc/nut/kg-ups.env` —
never in this repository. See [UPS orchestration](stacks/ups.md) and
[the automation stack](stacks/automation.md#reaching-the-other-machines-roles-aliases-forced-commands).

The segment is carried by a TP-Link Easy Smart switch with 802.1Q VLANs:

| VLAN | Name | Untagged ports | Carries |
|------|------|----------------|---------|
| 1 | Default | 7, 8 | — |
| **10** | **TRUSTED** | 2, 3, 4 | the trusted subnet — server, hypervisor |
| 20 | IOT | 5, 6 | isolated devices |

Port 1 is the trunk to the router, tagged on 10 and 20 and untagged on 1. The
switch's own management page answers over HTTP on the TRUSTED VLAN and has no
SSH; its address comes from DHCP, so it moves.

The consequence worth carrying: **moving a machine to a port outside its VLAN
puts it in a different broadcast domain**, where it is unreachable however
correct its addressing is, because ARP does not cross a VLAN boundary. A cable
that lands in the wrong port during a move looks exactly like a dead host.

## External access

**Nothing comes in.** The whole setup moves between places during the year,
so the upstream router is never configured: no port forward, no exposed host,
no dynamic DNS. Every path from outside is a connection the server opens
itself:

- **Cloudflare Tunnel** for the public services, over an outbound connection.
- **Tailscale** for administration, reaching the server only; the other
  machines are reached through it by SSH (`ProxyJump`), with the laptop's keys.
  The web services it carries — Immich, Paperless, Grist, Vikunja — go through
  `tailscale serve`, for the tailnet only.
- **Never `tailscale funnel`, on any machine of the tailnet.** It would put a
  page on the internet under the tailnet's own domain, and Grist trusts that
  whole domain: see [business](stacks/business.md#what-the-devices-identity-means).
  `make healthcheck` checks this server's configuration and the tailnet's
  policy.

The firewall's WAN is a DHCP client with no inbound rule, which works behind
any router, carrier-grade NAT included. Its internal subnets must not overlap
the upstream router's, and common modem ranges are best avoided.

Inside, **Nginx Proxy Manager** terminates TLS and routes by hostname; the
firewall's DNS resolves the same hostnames to the server.

Only the services that need to be reachable from outside are published. Admin
surfaces and unauthenticated APIs are bound to loopback — Syncthing's GUI and
API on `127.0.0.1:8384`, Ollama on `127.0.0.1:11434` — and are not exposed on
the LAN at all. Vaultwarden's own port is on loopback too, `127.0.0.1:8096`:
its only door is Nginx, over https.

**n8n is not an administrator.** It logs in to the server with an account that
has no Docker and does not read `.env`; what needs either is started by the
server's own clock, and n8n reads the result. Every command it sends is written
down, and a login from somewhere new makes the phone ring. See [the server's
own clock, and who enters](stacks/host-jobs.md).

## Storage

| Path | Holds |
|------|-------|
| `${DATA_ROOT}` | Per-service state: databases, configuration, Ollama models, Immich's thumbnails, Paperless's search index, Grist's documents, Vikunja's tasks |
| `${MEDIA_ROOT}` | Forgejo repositories, on the RAID array |
| `${MEDIA_ROOT}/backup/dumps` | Consistent database copies, refreshed before every off-site backup |
| `${MEDIA_ROOT}/archive` | Documents kept ten years — contracts, invoices, filings, and Paperless's export — backed up as a set of their own |
| `${MEDIA_ROOT}/host-configs` | The firewall's, the hypervisor's and the guests' configuration, copied from the laptop — see [backup](backup.md#other-machines) |
| `${MEDIA_ROOT}/immich` | Immich's own files: the phone app's uploads, profile pictures, converted videos — see [photos](stacks/photos.md#folders) |
| `${MEDIA_ROOT}/paperless` | Paperless's originals and its consumption folder; its export lives in `archive/paperless` — see [documents](stacks/documents.md#folders) |
| `${GENOME_MEDIA_ROOT}` | One folder per genome, `media/` catalogued by Immich read-only, `sorgenti/` (RAW) and `inbox/` beside it |
| `${PHOTO_PERSONAL_ROOT}` | One folder per personal project, the same shape; backed up as the `personal` set |
| Off-site (S3) | restic repositories, one per backup set, encrypted on this host — see [backup](backup.md) |

Nothing stateful is tracked in git. Both roots live outside the repository
directory in intent, and `data/` is gitignored regardless.

The split is deliberate: the root disk is fast and expendable, the array holds
the one dataset — git repositories — whose loss cannot be recovered from an
image.

## GPU

One NVIDIA GPU, reserved by one container: Ollama, with the `gpu` capability.
It is the one part of the host an unattended update can take away under a
running container, so everything that reserves it lives in the `ai` project
and nowhere else.

---

## Design decisions

**Compose rather than Kubernetes.** The workload is a single host with a GPU.
Kubernetes would add an orchestration layer whose failure modes are harder to
debug than the problems it would solve here.

**Pinned tags, with two exceptions.** Excalidraw holds no state; Ollama's
models live in a volume the image does not own. Everything else is pinned so
that "what is running" is answerable from the repository. Cloudflared floated
too, until it was found seven months behind. See [updating](updating.md).

**Configuration is data, not shell.** `.env` is parsed key by key rather than
sourced. See [configuration](configuration.md).

**Verification is a first-class artefact.** `docker compose ps` reports that a
process is alive, which is not the same as the service working. See
[testing](testing.md).

**Host-level pieces are visible.** Anything installed outside a container lives
in `host/` rather than being described only in prose, so the boundary between
what Compose manages and what it does not is explicit.
