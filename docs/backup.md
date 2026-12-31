# Backup

`scripts/backup.sh` — consistent copies of every database, then
[restic](https://restic.net/) to an off-site, S3-compatible repository. The
server runs it every night and reports through ntfy.

| Piece | Role |
|-------|------|
| `scripts/backup.sh` | Dumps, restic, a JSON report; also init, snapshots, restore drill, maintenance, a client's exit |
| `backup/<set>.paths`, `backup/<set>.exclude` | What each backup set contains |
| `backup/postgres.list`, `backup/sqlite.list` | Databases copied consistently before every run |
| `homelab-backup.timer`, `scripts/nightly_backup.py` | The nightly schedule, the second attempt and the notification ([the server's own clock](stacks/host-jobs.md)) |
| `make healthcheck` | Fails when the last successful run is older than `BACKUP_MAX_AGE_HOURS` |
| `scripts/host-config-copy.sh` | Run on the laptop: another machine's configuration, copied to the server |
| `backup/hosts/<profile>.paths` | What is copied from each kind of machine |

---

## Why it is shaped like this

**Before 0.6.0 nothing left the machine.** RAID1 survives a disk, not a
deletion, ransomware, a fire or a theft, and `${DATA_ROOT}` — the vault, the
n8n database, the certificates — sits on a single SSD.

**Encrypted before it leaves.** restic encrypts on this host; the provider
only ever stores ciphertext. The repository password lives in `.env` and on a
paper recovery sheet, never with the provider.

**Append-only in practice.** The key used every night can write and read but
cannot delete, except restic's own lock files. A compromised server cannot
destroy history itself. It could only add snapshots with false dates, so that
the next cleanup keeps those and drops the real ones — a known limit of
append-only restic ([#22057](https://github.com/restic/restic/issues/22057)):
the attacker deletes nothing, the cleanup does. So the cleanup needs a second
key that never touches the disk, shows what it would remove, and removes it
only once a person has looked; and whatever it removes stays in the bucket
for 30 more days as an old version.

**A database file in use is not a backup.** The live files are excluded and
replaced by consistent copies: Postgres through `pg_dump -Fc`, SQLite through
`sqlite3 .backup`, which takes the proper locks while the service keeps
running. Each copy is integrity-checked before it replaces the previous one,
and runs as the owner of the database file: it never leaves a root-owned file
behind in a service's data. A service that names its files itself — Grist,
one file per document — gets a line with a `*` in `backup/sqlite.list`: each
file is copied on its own, and the copy of a file that is gone is removed, so
a deleted document leaves the next snapshot.

**No sudo.** Everything root-owned is read inside a throwaway container — even
the check that a listed path exists — so the same command sees the same files
from a terminal and from the server's clock. Docker is what it needs, and
Docker is root: until 0.16.0 an n8n flow started it, with an account that was
in the `docker` group for this.

**Data, not code.** What goes off-site is a list of paths and databases under
`backup/`. Adding a service's data is one line, not a script change.

**Compartments.** Each backup set has its own repository and its own password.
Losing or leaking one set's password exposes that set only.

**Each set lives as long as its contents must.** The documents the law asks to
keep for ten years and the data a client may ask to have deleted cannot share
one history. The archive keeps ten years; every other set keeps about three
months — enough to undo a mistake, short enough to promise in a contract that
a client's data leaves the backups.

## Backup sets

| Set | `.env` keys | Holds | History |
|-----|-------------|-------|---------|
| `work` | `BACKUP_WORK_REPOSITORY`, `BACKUP_WORK_PASSWORD` | Database copies (Immich's, Grist's and Vikunja's too), Forgejo, the genome vaults, the genomes' media without their RAW, Immich's profile pictures, Vaultwarden, NPM and certificates, ntfy, n8n's files, Vikunja's attachments, Homepage's configuration while it is off, Syncthing's configuration, `.env`; the host's own configuration — fstab, RAID, disk alerts, network, SSH, NUT, the Compose unit; the [other machines'](#other-machines) configuration; the [laptop's](#the-laptop) encrypted copy | About three months |
| `archive` | `BACKUP_ARCHIVE_REPOSITORY`, `BACKUP_ARCHIVE_PASSWORD` | `${MEDIA_ROOT}/archive`: signed contracts, invoices, receipts, filings; Paperless's export, every document's original under a readable name with its manifest | Ten years |
| `personal` | `BACKUP_PERSONAL_REPOSITORY`, `BACKUP_PERSONAL_PASSWORD` | `${PHOTO_PERSONAL_ROOT}`: the photographs chosen to keep, edited and RAW, one folder per project; the few uploads from Immich's phone app | Ten years |

A set is a file: `backup/<set>.paths` (and optionally `<set>.exclude`). The
credentials are `BACKUP_<SET>_REPOSITORY` and `BACKUP_<SET>_PASSWORD`, its
history `BACKUP_<SET>_KEEP_*`, with `-` written as `_`. `make backup` picks up
every set it finds.

**A set added later** needs its two keys in `.env` first, then
`./scripts/backup.sh init <set>` once: `make backup-init` initialises every set
and stops at the first one that already exists. The bucket policy names
`*/data/*` and its siblings, so it covers a new prefix without a change.

**The personal set** is never a client's material and never the work. Its
RAW make it the large one, so its restore drill takes a sample (below).
[Photos](stacks/photos.md#backup-and-restore) has what Immich keeps where.

**The archive** is a plain folder, readable in ten years without any software
of ours. Nothing is deleted from it before its time; its history only covers
mistakes. Paperless writes its export into `archive/paperless` right before
every run, so each document filed there goes off-site that night, under the
name it has on disk; a document deleted in Paperless leaves the export, and
stays in the history. [Documents](stacks/documents.md#backup-and-restore) has
the rest.

**Not backed up, on purpose:** Ollama's models (downloadable again), the Redis
queues, Immich's thumbnails, previews and converted videos (made again),
Paperless's media folder (its originals are in the export; archive copies and
thumbnails are made again) and its search index and classifier (rebuilt), restic's cache, n8n's execution binary data, Vaultwarden's icon cache,
container images; Syncthing's index and Forgejo's queues and search indexes,
rebuilt by the services; Forgejo's sessions, temporary files and download
archives, and the access logs — worthless after a restore.

## Off-site storage

Any S3-compatible store works. This setup uses Hetzner Object Storage: an EU
provider, a base price that includes about 1 TB, free API calls. Object
Storage, not the same provider's Storage Box: that one speaks SFTP, the key
that writes there can also delete, and none of the protections below exist.
One bucket, one prefix per set:

```
BACKUP_WORK_REPOSITORY=s3:https://fsn1.your-objectstorage.com/<bucket>/work
BACKUP_ARCHIVE_REPOSITORY=s3:https://fsn1.your-objectstorage.com/<bucket>/archive
```

### Two keys

| Key | Where it lives | Can |
|-----|----------------|-----|
| Nightly | `.env` (`BACKUP_S3_ACCESS_KEY_ID`, `BACKUP_S3_SECRET_ACCESS_KEY`) | Read, write and list; delete nothing but restic's lock files |
| Admin | Vaultwarden and the recovery sheet only | Everything, including deleting and pruning |

Keys in a Hetzner project can reach every bucket of that project by default,
so the nightly key is restricted with **deny** statements. Turn on bucket
**versioning** as well: then even an object overwritten with garbage keeps its
previous version, and the nightly key is denied deleting versions.

The policy names every part of a restic repository except `locks/`, instead
of denying everything else with `NotResource`: the provider does not document
`NotResource`, and plain `Resource` patterns work on any S3 implementation.
Starting point, applied with the admin key. The test in
[first-time setup](#first-time-setup) is what proves it works on the provider.
Do not trust the policy until that test has passed.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "NightlyKeyCannotDeleteHistory",
      "Effect": "Deny",
      "Principal": {"AWS": ["arn:aws:iam:::user/p<project-id>:<nightly-access-key>"]},
      "Action": ["s3:DeleteObject", "s3:DeleteObjectVersion"],
      "Resource": ["arn:aws:s3:::<bucket>/*/config",
                   "arn:aws:s3:::<bucket>/*/data/*",
                   "arn:aws:s3:::<bucket>/*/index/*",
                   "arn:aws:s3:::<bucket>/*/keys/*",
                   "arn:aws:s3:::<bucket>/*/snapshots/*"]
    },
    {
      "Sid": "NightlyKeyCannotChangeTheBucket",
      "Effect": "Deny",
      "Principal": {"AWS": ["arn:aws:iam:::user/p<project-id>:<nightly-access-key>"]},
      "Action": ["s3:PutBucketPolicy", "s3:DeleteBucketPolicy", "s3:PutBucketVersioning",
                 "s3:PutLifecycleConfiguration", "s3:DeleteBucket"],
      "Resource": ["arn:aws:s3:::<bucket>"]
    }
  ]
}
```

### Old versions expire after 30 days

Versioning has a cost of its own: an object that `prune` deletes — a client's
data after an exit, say — stays behind as an old version, forever, unless a
lifecycle rule expires it. Thirty days leave time to notice an attack that
overwrites the bucket and to bring the previous versions back, and keep a
deletion real. The nightly key is denied changing the rule.

```json
{
  "Rules": [
    {"ID": "old-versions-expire", "Status": "Enabled", "Prefix": "",
     "NoncurrentVersionExpiration": {"NoncurrentDays": 30},
     "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 7}},
    {"ID": "lone-delete-markers", "Status": "Enabled", "Prefix": "",
     "Expiration": {"ExpiredObjectDeleteMarker": true}}
  ]
}
```

## First-time setup

Once, in this order. Every step states what it should print. The AWS CLI runs
in a container, and the keys are typed, never written into a file or into the
shell history:

```bash
aws() { docker run --rm -i -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION=fsn1 \
          -v "$PWD:/w:ro" -w /w amazon/aws-cli --endpoint-url https://fsn1.your-objectstorage.com "$@"; }
key() { read -rp "Access key id: " AWS_ACCESS_KEY_ID; read -rsp "Secret access key: " AWS_SECRET_ACCESS_KEY
        echo; export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; }
```

1. **Provider**, in the Console: a private bucket with Object Lock **off** —
   it can never be turned off again, and nothing here needs it — and two S3
   credentials, nightly and admin. Each secret is shown only once: put the
   admin key in Vaultwarden straight away.
2. **Versioning, policy and lifecycle rule.** The Console does not offer
   versioning; the S3 API does. Save the two documents above as `policy.json`
   and `lifecycle.json` in the current directory — the project id is the
   number in the Console's address bar — then, with the **admin** key (`key`):

   ```bash
   aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled
   aws s3api get-bucket-versioning --bucket <bucket>                # "Status": "Enabled"
   aws s3api put-bucket-policy --bucket <bucket> --policy file://policy.json
   aws s3api put-bucket-lifecycle-configuration --bucket <bucket> --lifecycle-configuration file://lifecycle.json
   aws s3api get-bucket-lifecycle-configuration --bucket <bucket>   # prints the two rules
   ```

3. **The archive's folder**, owned by whoever files the documents:

   ```bash
   docker run --rm --mount type=bind,src=<MEDIA_ROOT>,dst=/m alpine:3.24 \
     sh -c "mkdir -p /m/archive && chown $(id -u):$(id -g) /m/archive"   # src: your MEDIA_ROOT
   ```

4. **`.env`:** set both `BACKUP_*_REPOSITORY`, the nightly key and both
   `BACKUP_*_PASSWORD` (`openssl rand -hex 32`, one each). `make check-env` →
   aligned. It holds every secret: owner and `docker` group only — `chgrp docker .env && chmod 640 .env` →
   `-rw-r----- … homelab docker`. A `.env` copied by hand from the template
   is readable by everyone on the host.
5. **Recovery sheet** (below), written by hand before going on.
6. `make backup-init` → `created restic repository … at s3:…`, once per set.
7. `make backup` → a JSON report with `"status": "ok"` and both sets.
8. `make backup-restore-test` → `ok:` for every database copy, a line for the
   archive (`nothing to verify` while it is empty), then `restore test passed`.
9. **Prove append-only** on a canary object, never on real data. `canary/data/`
   matches the same `*/data/*` pattern that protects restic's data, outside
   any repository. With the **nightly** key (`key`), one command at a time:

   ```bash
   echo canary | aws s3 cp - s3://<bucket>/canary/data/test.txt   # allowed; prints nothing
   aws s3 ls s3://<bucket>/canary/data/                            # lists test.txt
   aws s3api delete-object --bucket <bucket> --key canary/data/test.txt \
     --debug 2>&1 | grep -o '<Code>[^<]*</Code>'                   # <Code>AccessDenied</Code>
   aws s3 ls s3://<bucket>/canary/data/                            # test.txt still there
   echo lock | aws s3 cp - s3://<bucket>/canary/locks/test         # allowed
   aws s3 rm s3://<bucket>/canary/locks/test                       # delete: … — restic may unlock
   aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled \
     --debug 2>&1 | grep -o '<Code>[^<]*</Code>'                   # <Code>AccessDenied</Code>
   ```

   The error code is read from the provider's raw answer because recent AWS
   CLI releases crash while formatting a refusal whose message is empty, as
   Hetzner's is: «argument of type 'NoneType' is not a container or
   iterable» ([aws-cli #10161](https://github.com/aws/aws-cli/issues/10161)).
   The crash is not the result; the code and the listing are. Exercised on
   Hetzner on 2026-10-11: both refusals and the lock deletion as above.

   Then remove the canary with the admin key; its old version leaves with the
   lifecycle rule. If the nightly key could delete it, the policy is not doing
   its job: fix it before relying on the backup. (A maintenance run with the
   nightly key is *not* a test: with few snapshots there may be nothing to
   delete, and it would pass for the wrong reason.)
10. **The clock:** install the units ([the server's own
    clock](stacks/host-jobs.md#install)), then
    `sudo systemctl start homelab-backup` → an ntfy message titled
    `Homelab - Backup OK`.
11. `make healthcheck` → `last off-site backup  0 h ago`, and
    `clock: homelab-backup  next …`.
12. `make backup-maintenance` once, with the admin key → `no snapshot to
    remove` for each set, then the checks: the admin path works before the day
    it is needed.

## Every night

`homelab-backup.timer` starts `scripts/nightly_backup.py` at 02:30, on the
server itself: with n8n down the backup runs all the same. A successful run is
announced at minimum priority. A night the server spent powered off is made up
at the next boot.

A failed or unreadable run is **tried once more, two hours later**. A storage
provider that answers `503 Service Unavailable` for a quarter of an hour, as
on 2026-10-16, should cost a delay, not a night. One notification reports the
outcome: success at the second attempt at normal priority, with the first
attempt's errors, and two failures as urgent. To see it without waiting two
hours, hold the backup's lock while the first attempt starts, and shorten the
wait; run by hand it has no token, so it prints the message instead of sending
it:

```bash
flock backup sleep 20 & BACKUP_RETRY_AFTER=60 python3 scripts/nightly_backup.py
```

A restart of the server during those two hours loses the second attempt. That
night, and one that never ran at all, are caught by `make healthcheck`, which
reads the stamp the script writes after a fully successful run. A run that
could tell nobody fails its unit, and the
[watch](stacks/host-jobs.md#what-the-watch-tells) says so.

The JSON report on stdout is the contract with it:

```json
{"run_at": "…", "status": "ok|error", "host": "<server>",
 "sets": [{"name": "work", "status": "ok", "snapshot": "…", "data_added": 0, "duration_s": 0}],
 "dumps": ["n8n-db.dump", "vaultwarden.sqlite3", "grist-doc-* (3 files)"], "errors": []}
```

A failed dump does not stop the run: the previous copy and every other path
still go off-site, and the run is reported as an error.

## Other machines

The firewall, the hypervisor and its guests are not backed up by the server,
and on purpose: the server holds no key that opens them, so a compromised
server does not hand them over too. Their **configuration** — never the
guests' disks — is copied by hand from the laptop, which already reaches them
over SSH, into `${MEDIA_ROOT}/host-configs/<alias>/` on the server. From there
the `work` set takes it off-site every night.

```bash
# On the laptop, from this repository. <MEDIA_ROOT> is the server's, written out:
# the laptop has no .env to read it from.
./scripts/host-config-copy.sh opnsense <firewall> <server>:<MEDIA_ROOT>/host-configs
./scripts/host-config-copy.sh proxmox  <hypervisor> <server>:<MEDIA_ROOT>/host-configs
./scripts/host-config-copy.sh ai-node  <guest> <server>:<MEDIA_ROOT>/host-configs
```

| Profile | Machine | What is copied |
|---------|---------|----------------|
| `opnsense` | An OPNsense firewall | `/conf/config.xml`: everything the web interface configures |
| `proxmox` | A Proxmox VE host | The cluster file system file by file — every guest's `.conf`, storage, jobs, `priv/` with the authorized keys — then network, boot and passthrough modules, fstab, package sources, SSH, local scripts and hookscripts, cron, units of its own |
| `ai-node` | The knowledge-genome AI node | The environment file with the bots' tokens, the automation key, the wrappers as installed, the model server's unit settings |

A profile is a file, `backup/hosts/<profile>.paths`, in the format of the
sets: one path per line, `?` for a path that may be absent, and `~/` for the
login user's home.

**Once, before the first copy:** the folder on the server, owned by the account
the laptop logs in as. `MEDIA_ROOT` usually belongs to root, so it is made the
same way as the archive's:

```bash
docker run --rm --mount type=bind,src=<MEDIA_ROOT>,dst=/m alpine:3.24 \
  sh -c "mkdir -p /m/host-configs && chown $(id -u):$(id -g) /m/host-configs && chmod 700 /m/host-configs"
```

**From outside the home network** the laptop reaches the server only, through
the VPN. A rule in the laptop's SSH configuration sends the other machines
through it:

```
Match originalhost <firewall>,<hypervisor>,<guest> !exec "ping -c1 -W1 <gateway> >/dev/null 2>&1"
    ProxyJump <server>
```

The server only forwards the connection (`AllowTcpForwarding`, on by default
in OpenSSH): authentication stays between the laptop and each machine, with
the laptop's keys, and the server still holds no key that opens them. The same
rule makes the hypervisor, the AI node and the firewall reachable for anything
else done from afar.

**When:** after every change to one of those machines, and at the quarterly
session. Their configuration changes a few times a year; a forgotten copy
costs only the changes made since the last one, and `make healthcheck` fails
once a machine's newest copy is older than `HOST_CONFIG_MAX_AGE_DAYS`
(default 100).

**What the script guarantees:**

- The archive streams from the machine to the server through the laptop.
  Nothing is written on the laptop.
- A required path that is missing stops the copy before a byte is sent. A file
  the machine cannot read stops it after, and the copy is removed: an
  incomplete configuration never passes for a good one.
- On the server the copy is owner-only (700 and 600), tested with `gzip -t`,
  renamed from `.part` only once whole, and given a `.sha256`.
  `make backup-restore-test` checks every copy against it after the round trip
  off-site.
- Each run adds a copy named after the alias and the time; none is deleted.
  They weigh a few hundred KB, and each is a point to go back to.

The machine must be awake. A hypervisor that suspends when idle is woken
first, and a guest must be running.

A Proxmox host rewrites a few status files under `/etc/pve/nodes/<node>/`
while it runs. If tar reports *file changed as we read it*, the copy is
refused and removed; run it again.

**These copies hold private keys:** the firewall's VPN and certificate keys,
the hypervisor's host and API keys, the AI node's tokens. They are treated
like `.env`: owner-only on the server, encrypted off-site.

**Restoring:**

- **A firewall.** Without it there is no DHCP and no routing. Give the laptop
  a static address in the server's subnet, on the server's VLAN, and fetch the
  latest `config.xml` from the server. Install the same OPNsense version and
  import it — from the installer, with a USB stick holding `/conf/config.xml`,
  or afterwards from *System → Configuration → Backups*. The console's
  *Restore a backup* only offers the revisions kept on the same machine.
  Different hardware may need its interfaces reassigned at the console.
  Rehearse it in a VM whose network cards are disconnected (`link_down=1`): a
  second firewall answering for the gateway's address and serving DHCP would
  break the whole home network. How, below.
- **A hypervisor.** Install Proxmox VE under the same node name, so that the
  copied paths match. Put back the network, boot and module files, then
  reboot. Then copy the guests' `.conf` files back under
  `/etc/pve/nodes/<node>/` and the storage definitions under `/etc/pve/`. The
  copied `.link` files give the network cards the names `interfaces` expects.
  A guest whose disk survived starts as it was; one whose disk is gone comes
  back from the host's own vzdump archives, when they live on another disk
  (`qmrestore`), or is rebuilt. Restore the host's SSH keys last: every client
  that knew the host recognises it again.
- **A guest.** Reinstall its system, rebuild its runtime from its own
  repository, then put back the files the copy holds. For the AI node, that
  means the orchestrator's `deploy/ai-node/install.sh` and
  `setup-dev-env.sh`, then the environment file. Check that file before using
  it: `KG_CONFIG=<file> install.sh --verify`.

### Rehearsing the firewall restore

Done on 2026-10-16 on the hypervisor, with the same OPNsense version as the
firewall: the copied `config.xml` imported, the interfaces were reassigned to
the VM's cards, and the ruleset it generated matched the live one but for the
lines that depend on a WAN lease. What it took:

1. **The stick.** A small disk image with one FAT partition holding
   `conf/config.xml`, the layout the importer looks for. The file streams from
   the server's copy to the hypervisor (`tar -xzO -f <copy> conf/config.xml`
   piped from one `ssh` to the other), so it never lands on the laptop:
   ```bash
   truncate -s 64M stick.img && echo 'type=6' | sfdisk -q stick.img
   mkfs.vfat -F 16 -h 2048 --offset 2048 stick.img 64512
   mount -o loop,offset=1048576 stick.img /mnt/stick
   mkdir /mnt/stick/conf && cp config.xml /mnt/stick/conf/ && umount /mnt/stick
   ```
   Writing the filesystem at the partition's offset avoids waiting for a loop
   partition device, which may not exist yet when `mkfs` runs.
2. **The VM.** Both network cards with `link_down=1`, the installer ISO as the
   boot device, no system disk: the live mode is enough. Proxmox takes no disk
   from an arbitrary path, so the stick goes into a storage first
   (`qm disk import <vmid> stick.img <storage>`, then attach the volume).
3. **The import.** The live boot asks twice, a few seconds each. *Press any
   key to start the configuration importer* comes **first**: take that one and
   give the stick's device. *…start the manual interface assignment* comes
   second, and answering it instead leads to an assignment of the factory
   configuration. Missed it: reset the VM. Interrupting the boot with Ctrl+C
   and resuming it from the emergency shell hung on "Mounting filesystems".
4. **Different hardware.** The live boot did not stop on the missing cards.
   The console's option 1 reassigns them. For VLANs, answer yes, let it clear
   the old ones, and recreate each on the new parent with the same tag; then
   give WAN, LAN and the optional interfaces in their old order, so each OPTn
   keeps its addresses and rules.
5. **The check**, at the console's shell. The Proxmox console maps the keyboard
   as US English, so a pipe may be hard to type, and none is needed:
   ```
   pfctl -s info
   wc -l /tmp/rules.debug
   grep -c pass /tmp/rules.debug
   pfctl -nf /tmp/rules.debug
   ```
   `pfctl -nf` prints nothing when the ruleset loads. Compare the counts with
   the live firewall's, after checking that the copy is still the live
   configuration — the same SHA-256 for both `config.xml` — so a difference
   means hardware, not a change made since the copy.
6. **Afterwards**, destroy the VM with its disks and shred the stick and the
   copied file. The ISO is worth keeping on the hypervisor: in an emergency it
   can run the firewall as a VM until replacement hardware arrives.

## The laptop

The laptop copies its documents to `${MEDIA_ROOT}/laptop`: a restic repository
of its own, written over SFTP, encrypted before it leaves the laptop. The
script lives with the laptop, not here; the server only stores the result, and
the `work` set takes it off-site every night, like any other folder.

- **The server cannot open it.** The password is on the laptop, in Vaultwarden
  and on the recovery sheet, never in `.env`.
- **The laptop can delete it.** SFTP has no append-only key: whoever holds the
  unlocked laptop can wipe the copy on the server. The off-site history cannot
  be reached from there, and keeps about three months.
- **Off-site it is a repository inside a repository.** To get it back: restore
  the folder (*one path*, below), point `RESTIC_REPOSITORY` at it, and use the
  laptop's password.
- **Not while the nightly run reads it.** A copy taken across 02:30 may reach
  the off-site set half written. The next night puts it right.

**Once**, on the server, for the account the laptop logs in as:

```bash
sudo install -d -o <user> -g <user> -m 700 <MEDIA_ROOT>/laptop
```

`make backup-restore-test` does not open it: it has no password for it. The
laptop's own drill reads every byte back from the server and compares it with
the originals; the way back from off-site is one for the quarterly session.

## Restore

**The drill:** `make backup-restore-test` brings every set back from off-site
into a scratch directory, emptied before and after. The set holding the
database copies has every Postgres dump opened with `pg_restore -l` and every
SQLite copy checked with `pragma integrity_check`; every other set is restored
whole, each file verified against the repository (`restic restore --verify`).
Past `BACKUP_RESTORE_WHOLE_MAX_MB` (2 GB) a set is restored as a random sample
of `BACKUP_RESTORE_SAMPLE_FILES` files instead, different every time, each
verified the same way: a set of photographs restored whole would fill the disk
the scratch directory is on.
Every copy of another machine is checked against the `.sha256` written when
it reached the server, and opened. When the archive is restored whole,
Paperless's export in it is checked as an import would need it: the manifest
opens, and every document it lists has its original beside it.
Run it at least every quarter.

**One path**, into a scratch directory. The values are typed or pasted — not
read from `.env` by the shell, and kept out of its history:

```bash
read -rp "Repository: " RESTIC_REPOSITORY; read -rsp "Password: " RESTIC_PASSWORD; echo
read -rp "Key id: " AWS_ACCESS_KEY_ID; read -rsp "Secret: " AWS_SECRET_ACCESS_KEY; echo
export RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
docker run --rm -e RESTIC_REPOSITORY -e RESTIC_PASSWORD -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY \
  -v /tmp/restore:/restore restic/restic:0.19.1 -o s3.region=fsn1 \
  restore latest --target /restore --include /opt/homelab-infra/data/vaultwarden/data
```

Paths inside a snapshot are the real host paths, so the restored tree mirrors
the server's layout under the target.

**The whole server:** install Docker, clone this repository to
`/opt/homelab-infra`, restore `.env` and the data with the command above using
the recovery sheet, put each tree back in place, restore the databases from
their copies, `make up`, `make healthcheck`.

## When a client leaves

Their data — genome, repositories, media — is deleted from the server first.
Every snapshot taken before still holds it, so:

1. `make backup`: a fresh snapshot, without it.
2. `./scripts/backup.sh drop-history work`, and the same for any other set
   that held it. It shows the time of the snapshot it will keep, asks for the
   set name and the admin key, then forgets every older snapshot and prunes.
3. The pruned objects stay in the bucket as old versions for 30 days (the
   lifecycle rule), then they are gone.

The deletion certificate states that date: the session plus 30 days. The
older history of everything else in the set goes too — the price of a
deletion that is real, paid only when a client leaves. The archive is never
part of it: the contract and the invoices are what the law asks to keep.

If step 2 is forgotten, the data still leaves on its own: three months of
history, up to a quarter until the next maintenance, 30 days of old versions —
about seven months.

## Leaving the provider

Nothing here is tied to Hetzner. A restic repository is a folder of encrypted
files in a documented format, readable by restic and by an independent
program, [rustic](https://github.com/rustic-rs/rustic); the scripts only know
an S3 address, a region and a key, all in `.env`. Moving to another
S3-compatible provider changes five lines of `.env` and no code. Within the
EU, from 12 January 2027 the Data Act (Regulation 2023/2854, art. 29) forbids
switching charges; until then, at this size, the egress included every month
(1 TB here) is the whole bill.

Not yet exercised end to end. The quarterly copy to a disk, planned, will
exercise steps 2 and 3 every quarter.

**1. The new provider first.** A bucket and the same three protections, each
written the provider's way — the Hetzner policy above does not travel:

- a nightly key that can read, write and list, and delete nothing but
  `*/locks/*` — IAM permission sets, user policies or a bucket policy,
  depending on the provider;
- versioning;
- old versions expiring after 30 days, lone delete markers removed.

Then the canary test of [first-time setup](#first-time-setup), on the new
bucket.

**2. Copy the files as they are:** same repositories, same passwords, same
history, nothing re-encrypted. Only the current versions are copied, which is
all restic needs; stale locks stay behind. [rclone](https://rclone.org/) in a
container, the two remotes described by environment variables, the keys
typed — on the new side the nightly key is enough, copying only writes:

```bash
read -rp "Old key id: " RCLONE_CONFIG_OLD_ACCESS_KEY_ID; read -rsp "Old secret: " RCLONE_CONFIG_OLD_SECRET_ACCESS_KEY; echo
read -rp "New key id: " RCLONE_CONFIG_NEW_ACCESS_KEY_ID; read -rsp "New secret: " RCLONE_CONFIG_NEW_SECRET_ACCESS_KEY; echo
export RCLONE_CONFIG_OLD_ACCESS_KEY_ID RCLONE_CONFIG_OLD_SECRET_ACCESS_KEY \
       RCLONE_CONFIG_NEW_ACCESS_KEY_ID RCLONE_CONFIG_NEW_SECRET_ACCESS_KEY
docker run --rm \
  -e RCLONE_CONFIG_OLD_TYPE=s3 -e RCLONE_CONFIG_OLD_PROVIDER=Other -e RCLONE_CONFIG_OLD_REGION=fsn1 \
  -e RCLONE_CONFIG_OLD_ENDPOINT=https://fsn1.your-objectstorage.com \
  -e RCLONE_CONFIG_OLD_ACCESS_KEY_ID -e RCLONE_CONFIG_OLD_SECRET_ACCESS_KEY \
  -e RCLONE_CONFIG_NEW_TYPE=s3 -e RCLONE_CONFIG_NEW_PROVIDER=Other -e RCLONE_CONFIG_NEW_REGION=<region> \
  -e RCLONE_CONFIG_NEW_ENDPOINT=<https endpoint> \
  -e RCLONE_CONFIG_NEW_ACCESS_KEY_ID -e RCLONE_CONFIG_NEW_SECRET_ACCESS_KEY \
  rclone/rclone copy old:<bucket> new:<bucket> --s3-no-check-bucket \
    --exclude '*/locks/**' --exclude 'canary/**' --progress
```

The data travels through this server, so its connection sets the pace: minutes
for the databases and the archive, hours or days for terabytes of media — for
those, the same command can run on a temporary cloud server.

**3. Prove it, set by set,** with the new provider's nightly key (`key`): the
new address, the same password, every byte read back and checked.
`no errors were found` for each:

```bash
read -rsp "Repository password: " RESTIC_PASSWORD; echo; export RESTIC_PASSWORD
docker run --rm -e RESTIC_PASSWORD -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY \
  -e RESTIC_REPOSITORY=s3:<https endpoint>/<bucket>/work \
  restic/restic:0.19.1 -o s3.region=<region> check --read-data
```

**4. Switch.** In `.env`: both `BACKUP_*_REPOSITORY`, `BACKUP_S3_REGION` and
the nightly key; the passwords stay. Then `make backup`,
`make backup-restore-test`, `make healthcheck`, and the new provider on the
recovery sheet.

**5. Close the old bucket** a few weeks later, with its admin key. With
versioning, emptying a bucket means removing the old versions too; the
simplest way is a lifecycle rule that expires everything after a day, saved as
`empty.json` and applied like the first one
(`aws s3api put-bucket-lifecycle-configuration … file://empty.json`):

```json
{
  "Rules": [
    {"ID": "expire-everything", "Status": "Enabled", "Prefix": "",
     "Expiration": {"Days": 1},
     "NoncurrentVersionExpiration": {"NoncurrentDays": 1},
     "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1}},
    {"ID": "lone-delete-markers", "Status": "Enabled", "Prefix": "",
     "Expiration": {"ExpiredObjectDeleteMarker": true}}
  ]
}
```

Two or three days later, `aws s3api delete-bucket --bucket <bucket>`. Hetzner
bills by the hour for as long as any bucket exists, even an empty one.

**Another way: a new repository.** `restic init --from-repo <old>
--copy-chunker-params`, then `restic copy --from-repo <old>`: a new password,
or only the recent snapshots. Slower — everything is downloaded, re-encrypted
and uploaded again.

**If the provider disappears overnight**, or locks the account: the history is
lost, the data is not — it is on this server. A new bucket elsewhere, the
`.env` lines, `make backup-init` and `make backup` the same evening. Nothing is
ever deleted from the archive's folder, so not even an old document is lost.

## Maintenance — the quarterly session

`make backup-maintenance` asks for the admin key and applies each set's
history (`BACKUP_<SET>_KEEP_*`, else `BACKUP_KEEP_*`): `work` keeps 14 daily,
8 weekly and 3 monthly snapshots; `archive` 7 daily, 5 weekly, 12 monthly and
10 yearly — invoices and contracts must be kept ten years. A set's snapshots
form one history whatever paths they hold, so a path added by a release never
starts a history of its own that would never age out.

For each set it first shows what the rules would remove, and asks for the set
name before removing anything. Look at the list before typing it: the nightly
run makes one snapshot per set per night, at the same time, from this host.
Two snapshots in one night, a time far from the nightly run or another host
are snapshots this server did not take in the ordinary way — stop, and find
out why before removing anything. Then it prunes and reads back a random
10% of the data with `restic check` — a different tenth each session, so the
sessions together cover all of it. While a repository holds only a few packs,
the draw may contain none: the check then verifies structure only. In the same session:

- copy the [other machines'](#other-machines) configuration again, if a
  change since the last session has not been copied;
- run `make backup-restore-test`;
- bring the [laptop's](#the-laptop) copy back from off-site once, and open it
  with its own password: no drill does that;
- check restic's and Alpine's releases: they run through `docker run`, not
  Compose, so the release checker does not see them;
- confirm the recovery sheet still matches `.env`.

## The recovery sheet

Vaultwarden is itself backed up by this repository, so its contents cannot be
the only place where the way back is written. Keep on paper, somewhere other
than next to the server, and in the offline copy of Bitwarden on a phone and a
laptop:

- each `BACKUP_<SET>_REPOSITORY` URL and `BACKUP_<SET>_PASSWORD`;
- the admin key id and secret;
- the password of the [laptop's](#the-laptop) copy;
- the provider account and how to log in to it;
- this file's path in the repository.
