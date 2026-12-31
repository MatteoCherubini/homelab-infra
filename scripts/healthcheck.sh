#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════╗
# ║  healthcheck.sh — check that the stack actually responds     ║
# ╚══════════════════════════════════════════════════════════════╝
#
# Meant to be run BEFORE and AFTER every upgrade: `docker compose ps` only
# reports that a process is alive, not that the service works. This queries
# each service's health endpoint and counts rows in the databases, so a
# before/after comparison shows whether a migration lost anything.
#
# Usage:
#   ./scripts/healthcheck.sh              # everything
#   ./scripts/healthcheck.sh n8n forgejo  # selected services only
#   ./scripts/healthcheck.sh certificates # what Nginx serves, and for how long
#   ./scripts/healthcheck.sh gpu          # the driver Ollama starts on
#   ./scripts/healthcheck.sh disks        # the RAID, and who hears of a failure
#   ./scripts/healthcheck.sh clocks       # the jobs the server starts by itself
#   ./scripts/healthcheck.sh access       # what n8n's account may do, and who hears of a login
#
# Every check runs before anything is reported — a comparison is only useful
# whole — and the exit code is 0 when they all passed, 1 otherwise, so an
# upgrade script can use it as a rollback condition.

set -uo pipefail

# Everything below (.env, docker compose) is relative to the repository root:
# if the cd failed, the checks would run somewhere else and report meaningless
# results instead of failing.
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

# The .env is NOT sourced: it is a data file, not a script. A legitimate
# value containing spaces (an email provider app password, say) would make the
# shell execute its second word as a command. Only the keys needed here are
# read, one at a time.
env_get() {
  local key=$1 def=${2:-} val
  [ -f .env ] || { printf '%s' "$def"; return; }
  val=$(sed -n "s/^[[:space:]]*${key}=//p" .env | tail -1 | tr -d '"'\''\r' | xargs 2>/dev/null)
  printf '%s' "${val:-$def}"
}

NGINX_ADMIN_PORT=$(env_get NGINX_ADMIN_PORT 81)
FORGEJO_HTTP_PORT=$(env_get FORGEJO_HTTP_PORT 3001)
N8N_PORT=$(env_get N8N_PORT 5678)
OLLAMA_PORT=$(env_get OLLAMA_PORT 11434)
NTFY_PORT=$(env_get NTFY_PORT 8091)
EXCALIDRAW_PORT=$(env_get EXCALIDRAW_PORT 8092)
VAULTWARDEN_PORT=$(env_get VAULTWARDEN_PORT 8096)
SYNCTHING_GUI_PORT=$(env_get SYNCTHING_GUI_PORT 8384)
IMMICH_PORT=$(env_get IMMICH_PORT 2283)
IMMICH_DB_USER=$(env_get IMMICH_DB_USER immich)
IMMICH_DB_NAME=$(env_get IMMICH_DB_NAME immich)
PAPERLESS_PORT=$(env_get PAPERLESS_PORT 8010)
PAPERLESS_DB_USER=$(env_get PAPERLESS_DB_USER paperless)
PAPERLESS_DB_NAME=$(env_get PAPERLESS_DB_NAME paperless)
GRIST_PORT=$(env_get GRIST_PORT 8484)
VIKUNJA_PORT=$(env_get VIKUNJA_PORT 3456)
N8N_DB_USER=$(env_get N8N_DB_USER n8n)
N8N_DB_NAME=$(env_get N8N_DB_NAME n8n)
DATA_ROOT=$(env_get DATA_ROOT ./data)
BACKUP_MAX_AGE_HOURS=$(env_get BACKUP_MAX_AGE_HOURS 26)
MEDIA_ROOT=$(env_get MEDIA_ROOT ./media)
HOST_CONFIG_MAX_AGE_DAYS=$(env_get HOST_CONFIG_MAX_AGE_DAYS 100)
NGINX_HTTPS_PORT=$(env_get NGINX_HTTPS_PORT 443)
CERT_MIN_VALID_DAYS=$(env_get CERT_MIN_VALID_DAYS 21)

# Where the kernel and the host keep what the disks section reads: the tests
# point them at a tree of their own.
SYS_BLOCK=${SYS_BLOCK:-/sys/block}
MDADM_CONF=${MDADM_CONF:-/etc/mdadm/mdadm.conf}
SMARTD_RUN=${SMARTD_RUN:-/etc/smartmontools/run.d}

# And the same for the clocks and the access sections.
SYSTEMD_DIR=${SYSTEMD_DIR:-/etc/systemd/system}
SSHD_DROPINS=${SSHD_DROPINS:-/etc/ssh/sshd_config.d}
PAM_SSHD=${PAM_SSHD:-/etc/pam.d/sshd}
HOST_BIN=${HOST_BIN:-/usr/local/bin}
LOGIN_KNOWN=${LOGIN_KNOWN:-/etc/kg-login-alert.known}

PASS=0
FAIL=0
ok()    { printf "  \033[32m✔\033[0m %-34s %s\n" "$1" "${2:-}"; PASS=$((PASS+1)); }
bad()   { printf "  \033[31m✘\033[0m %-34s %s\n" "$1" "${2:-}"; FAIL=$((FAIL+1)); }
title() { printf "\n\033[1m%s\033[0m\n" "$1"; }

SEL=("$@")
# True when no filter was given, or when this service is among those asked for.
want() {
  [ "${#SEL[@]}" -eq 0 ] && return 0
  local a; for a in "${SEL[@]}"; do [ "$a" = "$1" ] && return 0; done
  return 1
}

# http <label> <url> [expected-code] [regex the body must contain]
# The body check exists because several services answer 200 from a frontend
# even when the backend behind it is broken.
http() {
  local label=$1 url=$2 want_code=${3:-200} pat=${4:-} body code
  body=$(curl -s -m 8 -w $'\n%{http_code}' "$url" 2>/dev/null)
  code=$(printf '%s' "$body" | tail -n1)
  body=$(printf '%s' "$body" | sed '$d')
  if [ "$code" != "$want_code" ]; then bad "$label" "HTTP $code (expected $want_code)"; return 1; fi
  if [ -n "$pat" ] && ! grep -qE "$pat" <<<"$body"; then
    bad "$label" "HTTP $code but the body does not contain /$pat/"; return 1
  fi
  ok "$label" "HTTP $code"
}

# Container id of a compose service, without assuming the project prefix.
# `-a` matters: without it `ps -q` lists only RUNNING containers, so a stopped
# or created one is reported as "no container" — the least useful thing to say
# at exactly the moment someone is diagnosing why a service is down.
# The AI stack is a project of its own (docs/stacks/ai.md), so both are asked;
# each answers only for its own services.
AI_COMPOSE=(docker compose --project-directory . -f stacks/ai/compose.yml)
cid() { { docker compose ps -qa "$1"; "${AI_COMPOSE[@]}" ps -qa "$1"; } 2>/dev/null | head -1; }

# state <service> — running, and healthy when the service declares a healthcheck.
state() {
  local svc=$1 id st
  id=$(cid "$svc")
  if [ -z "$id" ]; then bad "$svc" "no container declared"; return 1; fi
  st=$(docker inspect -f '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' "$id" 2>/dev/null)
  case "$st" in
    running|running/healthy) ok "$svc" "$st" ;;
    *)                       bad "$svc" "$st" ;;
  esac
}

title "Containers"
for s in nginx cloudflared ntfy forgejo n8n n8n-worker n8n-db n8n-redis \
         syncthing ollama excalidraw vaultwarden immich-server immich-db immich-redis \
         paperless paperless-db paperless-redis grist vikunja; do
  want "$s" && state "$s"
done

title "Health endpoints"
want nginx       && http "nginx (admin)"     "http://127.0.0.1:${NGINX_ADMIN_PORT}/"                  200
want forgejo     && http "forgejo"           "http://127.0.0.1:${FORGEJO_HTTP_PORT}/api/healthz"    200 '"status": *"pass"'
want n8n         && http "n8n liveness"      "http://127.0.0.1:${N8N_PORT}/healthz"                 200 '"status":"ok"'
want n8n         && http "n8n readiness"     "http://127.0.0.1:${N8N_PORT}/healthz/readiness"       200
want ollama      && http "ollama"            "http://127.0.0.1:${OLLAMA_PORT}/api/tags"            200 'models'
want ntfy        && http "ntfy"              "http://127.0.0.1:${NTFY_PORT}/v1/health"              200 '"healthy":true'
want excalidraw  && http "excalidraw"        "http://127.0.0.1:${EXCALIDRAW_PORT}/"                 200
want vaultwarden && http "vaultwarden"       "http://127.0.0.1:${VAULTWARDEN_PORT}/alive"           200
want syncthing   && http "syncthing"         "http://127.0.0.1:${SYNCTHING_GUI_PORT}/rest/noauth/health" 200 '"status": *"OK"'
want immich-server && http "immich"         "http://127.0.0.1:${IMMICH_PORT}/api/server/ping"      200 '"res": *"pong"'
# localhost, not 127.0.0.1: once PAPERLESS_URL is set, Django answers 400 to
# any other host, and localhost is the one it always allows.
want paperless   && http "paperless"         "http://localhost:${PAPERLESS_PORT}/accounts/login/"   200 'csrfmiddlewaretoken'
# db=1 asks Grist to query its own database; ready=1, that it finished starting.
want grist       && http "grist"             "http://127.0.0.1:${GRIST_PORT}/status?db=1&ready=1"    200 'db ok, ready ok'
# Vikunja's own check pings its database before it answers.
want vikunja     && http "vikunja"           "http://127.0.0.1:${VIKUNJA_PORT}/health"               200 '^OK$'

title "Persistence"
if want n8n-db; then
  if docker compose exec -T n8n-db pg_isready -U "${N8N_DB_USER}" >/dev/null 2>&1; then
    ok "postgres accepting connections"
  else bad "postgres accepting connections"; fi
fi
if want n8n-redis; then
  if [ "$(docker compose exec -T n8n-redis redis-cli ping 2>/dev/null | tr -d '\r')" = "PONG" ]; then
    ok "redis responding"
  else bad "redis responding"; fi
fi
if want immich-db; then
  if docker compose exec -T immich-db pg_isready -U "${IMMICH_DB_USER}" -d "${IMMICH_DB_NAME}" >/dev/null 2>&1; then
    ok "immich postgres accepting connections"
  else bad "immich postgres accepting connections"; fi
fi
if want immich-redis; then
  if [ "$(docker compose exec -T immich-redis redis-cli ping 2>/dev/null | tr -d '\r')" = "PONG" ]; then
    ok "immich valkey responding"
  else bad "immich valkey responding"; fi
fi
if want paperless-db; then
  if docker compose exec -T paperless-db pg_isready -U "${PAPERLESS_DB_USER}" -d "${PAPERLESS_DB_NAME}" >/dev/null 2>&1; then
    ok "paperless postgres accepting connections"
  else bad "paperless postgres accepting connections"; fi
fi
if want paperless-redis; then
  if [ "$(docker compose exec -T paperless-redis redis-cli ping 2>/dev/null | tr -d '\r')" = "PONG" ]; then
    ok "paperless valkey responding"
  else bad "paperless valkey responding"; fi
fi

# These numbers are not a health check but a fingerprint: comparing them
# before and after an upgrade is the most direct way to notice that a
# migration lost something.
if want n8n; then
  title "n8n data fingerprint (compare before/after an upgrade)"
  q() { docker compose exec -T n8n-db psql -U "${N8N_DB_USER}" -d "${N8N_DB_NAME}" -tAc "$1" 2>/dev/null | tr -d '\r'; }
  WF=$(q "select count(*) from workflow_entity")
  if [ -n "$WF" ]; then
    ok "workflows"           "$WF"
    ok "active workflows"      "$(q "select count(*) from workflow_entity where active")"
    ok "credentials"         "$(q "select count(*) from credentials_entity")"
    ok "migrations applied"  "$(q "select count(*) from migrations")"
  else
    bad "reading the n8n database" "no response"
  fi

  # Each flow kept in workflows/ must be the one n8n runs. An import replaces a
  # flow only when the ids match — otherwise it adds a second one, and both
  # run — and it always leaves the flow unpublished, which nobody notices
  # until its message is missed.
  if [ -n "$WF" ]; then
    title "n8n flows from workflows/"
    for f in workflows/*.json; do
      [ -f "$f" ] || continue
      meta=$(python3 -c 'import json,sys; w=json.load(open(sys.argv[1])); print(w.get("id","")); print(w.get("name",""))' "$f" 2>/dev/null)
      id=$(printf '%s\n' "$meta" | sed -n 1p); name=$(printf '%s\n' "$meta" | sed -n 2p)
      if [ -z "$id" ] || [ -z "$name" ]; then bad "$f" "no id or name in the file"; continue; fi
      qname=${name//\'/\'\'}
      act=$(q "select active from workflow_entity where id = '$id'")
      twins=$(q "select count(*) from workflow_entity where name = '$qname' and active and id <> '$id'")
      if [ -z "$act" ]; then bad "flow: $name" "not in n8n with id $id: import $f"
      elif [ "$act" != "t" ]; then bad "flow: $name" "imported but not published"
      elif [ "${twins:-0}" != "0" ]; then bad "flow: $name" "another active flow has the same name"
      else ok "flow: $name" "active, id $id"
      fi
    done
  fi
fi

# Nginx Proxy Manager renews a certificate from 30 days before it expires, once
# an hour, and reports a failure only in its own log. In November 2026 two
# renewals failed that way for three weeks — the DNS provider had stopped
# accepting the token — while every check here passed. So this reads the
# certificate Nginx actually serves for each proxy host, as a browser would,
# and fails once fewer than CERT_MIN_VALID_DAYS remain: past 30, NPM has
# already been failing. docs/stacks/core.md
if want nginx || want certificates; then
  title "Certificates"
  # NGINX_HTTPS_PORT may carry an address (docs/stacks/core.md): use it as is.
  addr=$NGINX_HTTPS_PORT
  [[ $addr == *:* ]] || addr="127.0.0.1:$addr"
  # The first server name of each proxy host that has a certificate. Read in
  # the container: on the host these files may belong to root.
  names=$(docker compose exec -T nginx sh -c '
    for f in /data/nginx/proxy_host/*.conf; do
      grep -qE "^[[:space:]]*ssl_certificate[[:space:]]" "$f" 2>/dev/null || continue
      sed -n "s/^[[:space:]]*server_name[[:space:]][[:space:]]*\([^ ;]*\).*/\1/p" "$f" | head -1
    done' 2>/dev/null | tr -d '\r')
  rc=$?
  if ! command -v openssl >/dev/null 2>&1; then
    bad "certificates" "openssl is not installed on this host"
  elif [ "$rc" -ne 0 ]; then
    bad "certificates" "cannot read Nginx's proxy hosts"
  elif [ -z "$names" ]; then
    ok "certificates" "no proxy host serves one"
  else
    while read -r n; do
      [ -n "$n" ] || continue
      end=$(timeout 10 openssl s_client -connect "$addr" -servername "$n" </dev/null 2>/dev/null \
              | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
      if [ -z "$end" ]; then bad "cert: $n" "nothing served on $addr"; continue; fi
      left=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
      if [ "$left" -ge "$CERT_MIN_VALID_DAYS" ]; then
        ok "cert: $n" "$left days left"
      else
        bad "cert: $n" "$left days left (limit $CERT_MIN_VALID_DAYS): NPM's log says why"
      fi
    done <<<"$names"
  fi
fi

# Funnel puts a port of a tailnet machine on the internet, under the tailnet's
# own domain — and Grist trusts every page of that domain as its own, so a
# public one could act for whoever opens it. It is never used, and the
# tailnet's policy should not even allow it. docs/stacks/business.md
if want tailnet && command -v tailscale >/dev/null 2>&1; then
  title "Tailnet"
  ts=$(tailscale status --json 2>/dev/null)
  sv=$(tailscale serve status --json 2>/dev/null)
  sv=${sv:-'{}'}   # no configuration at all: nothing served, nothing public
  # jq -e: 0 true, 1 false, anything else unreadable — which must not pass.
  jq -e '[.AllowFunnel // {} | .[]] | any' <<<"$sv" >/dev/null 2>&1; public=$?
  jq -e '[(.Self.CapMap // {} | keys[]), ((.Self.Capabilities // [])[])] | any(test("funnel"; "i"))' \
    <<<"${ts:-x}" >/dev/null 2>&1; allowed=$?
  if [ "$public" -eq 0 ]; then
    bad "tailscale funnel" "a port is on the internet: tailscale funnel status"
  elif [ "$allowed" -eq 0 ]; then
    bad "tailscale funnel" "the tailnet's policy allows it: remove the funnel attribute"
  elif [ "$public" -ne 1 ] || [ "$allowed" -ne 1 ]; then
    bad "tailscale funnel" "cannot read tailscale's status"
  else
    ok "tailscale funnel" "off, and the tailnet's policy does not allow it"
  fi
fi

# A UPS the server cannot read protects nothing, and fails in silence: the
# driver retries forever and upsmon writes to the journal. After a move the
# cable stayed unplugged for days while every check here passed. Only where NUT
# is installed — a setup without a UPS has no line here. docs/stacks/ups.md
if want ups && command -v upsc >/dev/null 2>&1; then
  title "Power"
  if upsl=$(upsc -l 2>/dev/null) && [ -n "$upsl" ]; then
    for u in $upsl; do
      st=$(upsc "$u" ups.status 2>&1 | grep -v '^Init SSL' | head -1)
      case "$st" in
        *RB*|*LB*|*OVER*) bad "ups: $u" "$st" ;;
        OL*)              ok  "ups: $u" "$st" ;;
        *)                bad "ups: $u" "${st:-no answer}" ;;
      esac
    done
  else
    bad "ups server" "upsc -l lists nothing: is nut-server running?"
  fi
fi

# An array on one disk answers exactly like a whole one: every service runs,
# and the second failure takes the data. The alert that would say so is wired
# by hand in two host files, and an alert nobody wired is silent too, so both
# are asked. Only where there is an array, or smartd. docs/stacks/disks.md
if want disks; then
  arrays=()
  for a in "$SYS_BLOCK"/md*/md; do [ -d "$a" ] && arrays+=("$a"); done
  if [ "${#arrays[@]}" -gt 0 ] || [ -d "$SMARTD_RUN" ]; then title "Disks"; fi
  for a in "${arrays[@]}"; do
    m=$(basename "$(dirname "$a")")
    st=$(cat "$a/array_state" 2>/dev/null)
    all=$(cat "$a/raid_disks" 2>/dev/null)
    missing=$(cat "$a/degraded" 2>/dev/null)     # RAID 0 has no such file
    act=$(cat "$a/sync_action" 2>/dev/null)
    detail="$(( ${all:-0} - ${missing:-0} )) of ${all:-?} disks, ${st:-no state}"
    [ -z "$act" ] || [ "$act" = idle ] || detail+=", $act"
    case "$st" in
      clean|active|active-idle|write-pending|read-auto)
        if [ "${missing:-0}" -eq 0 ]; then ok "raid: $m" "$detail"; else bad "raid: $m" "$detail"; fi ;;
      *) bad "raid: $m" "$detail" ;;
    esac
  done
  if [ "${#arrays[@]}" -gt 0 ]; then
    prog=$(sed -n 's/^PROGRAM[[:space:]][[:space:]]*//p' "$MDADM_CONF" 2>/dev/null | tail -1)
    if [ ! -r "$MDADM_CONF" ]; then bad "raid alert" "cannot read $MDADM_CONF"
    elif [ -z "$prog" ]; then bad "raid alert" "no PROGRAM in $MDADM_CONF: a failed disk would tell nobody"
    elif [ ! -x "$prog" ]; then bad "raid alert" "$prog is missing or not executable"
    elif ! systemctl is-active --quiet mdmonitor 2>/dev/null; then bad "raid alert" "mdmonitor is not running"
    else ok "raid alert" "mdmonitor runs $prog"; fi
  fi
  if [ -d "$SMARTD_RUN" ]; then
    hook=
    for f in "$SMARTD_RUN"/*; do
      [ "$(basename "$(readlink -f "$f")")" = kg-disk-alert ] && [ -x "$f" ] && hook=$f
    done
    if [ -z "$hook" ]; then bad "smart alert" "no link to kg-disk-alert in $SMARTD_RUN"
    elif ! systemctl is-active --quiet smartmontools 2>/dev/null; then bad "smart alert" "smartd is not running"
    else ok "smart alert" "smartd runs $hook"; fi
  fi
fi

# The GPU fails in silence as well. An unattended driver update leaves the
# loaded kernel module and the new libraries mismatched and stops
# nvidia-persistenced; Ollama goes on answering with what it loaded at start,
# so every check above passes, and the next start of Ollama has no GPU. On
# 2026-12-05 that went unnoticed until a reboot eleven days later. Only where
# the driver is installed — a server without a GPU has no line here.
# docs/stacks/ai.md
if { want gpu || want ollama; } && command -v nvidia-smi >/dev/null 2>&1; then
  title "GPU"
  if g=$(timeout 10 nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>&1); then
    ok "gpu: driver" "$(head -1 <<<"$g")"
  else
    bad "gpu: driver" "$(head -1 <<<"${g:-no answer in 10 s}"): a reboot loads the matching module"
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    bad "gpu: nvidia-persistenced" "systemctl is not available to ask"
  elif systemctl is-active --quiet nvidia-persistenced; then
    ok "gpu: nvidia-persistenced" "active"
  else
    bad "gpu: nvidia-persistenced" "$(systemctl is-active nvidia-persistenced 2>/dev/null): no GPU container can start"
  fi
fi

# The jobs the server starts by itself — the nightly backup, the release check,
# the watch — are units installed by hand from host/. A clock that was never
# installed, or is a release behind, makes no noise: the night is just empty.
# docs/stacks/host-jobs.md
if want clocks && command -v systemctl >/dev/null 2>&1; then
  title "Clocks"
  for f in host/homelab-*.timer; do
    u=$(basename "$f" .timer)
    if [ ! -f "$SYSTEMD_DIR/$u.timer" ] || [ ! -f "$SYSTEMD_DIR/$u.service" ]; then
      bad "clock: $u" "not installed: docs/stacks/host-jobs.md"
    elif ! cmp -s "$f" "$SYSTEMD_DIR/$u.timer" || ! cmp -s "host/$u.service" "$SYSTEMD_DIR/$u.service"; then
      bad "clock: $u" "the installed unit is not the one in host/: install it again"
    elif ! systemctl is-active --quiet "$u.timer"; then
      bad "clock: $u" "installed, not running: systemctl enable --now $u.timer"
    elif systemctl is-failed --quiet "$u.service"; then
      bad "clock: $u" "its last run failed: journalctl -u $u"
    else
      ok "clock: $u" "next $(systemctl show --value -p NextElapseUSecRealtime "$u.timer" 2>/dev/null)"
    fi
  done
fi

# n8n logs in to this server with an account of its own. In the docker group
# that account is root, and reads every secret: it was, until 0.16.0, for two
# jobs. Nothing breaks when it goes back in, so this is what would tell. Then
# the two pieces that say who enters and what n8n runs, wired by hand in files
# of the host. Only where the account exists. docs/stacks/host-jobs.md
if want access && id n8n-runner >/dev/null 2>&1; then
  title "Access"
  open=
  for g in $(id -nG n8n-runner); do
    case $g in docker|sudo|lxd|adm) open+=" in group $g;" ;; esac
  done
  for p in .env "$DATA_ROOT" "$MEDIA_ROOT"; do
    [ -e "$p" ] || continue
    [[ $(stat -Lc %a "$p") == *0 ]] || open+=" $p is open to everyone;"
  done
  if [ -z "$open" ]; then ok "n8n's account" "no Docker, no secrets, no data"
  else bad "n8n's account" "${open# }"; fi

  if [ ! -x "$HOST_BIN/kg-ssh-gate" ] || [ ! -f "$SSHD_DROPINS/n8n-runner.conf" ]; then
    bad "n8n's commands" "not written down: docs/stacks/host-jobs.md"
  elif ! cmp -s host/kg-ssh-gate "$HOST_BIN/kg-ssh-gate" \
    || ! cmp -s host/sshd-n8n-runner.conf "$SSHD_DROPINS/n8n-runner.conf"; then
    bad "n8n's commands" "the installed gate is not the one in host/: install it again"
  else ok "n8n's commands" "written down by kg-ssh-gate"; fi

  # Before pam_env and at the login only, or what a user writes in
  # ~/.pam_environment reaches a program that runs as root: host/kg-login-alert.
  line=$(grep -nE '^session[[:space:]].*pam_exec\.so.*kg-login-alert' "$PAM_SSHD" 2>/dev/null | head -1 | cut -d: -f1)
  env=$(grep -nE '^[^#]*pam_env\.so' "$PAM_SSHD" 2>/dev/null | head -1 | cut -d: -f1)
  if [ -z "$line" ]; then bad "login alert" "no line in $PAM_SSHD: a login from anywhere tells nobody"
  elif [ -n "$env" ] && [ "$line" -gt "$env" ]; then bad "login alert" "after pam_env in $PAM_SSHD: move it to the top"
  elif ! sed -n "${line}p" "$PAM_SSHD" | grep -q 'type=open_session'; then
    bad "login alert" "without type=open_session in $PAM_SSHD: docs/stacks/host-jobs.md"
  elif ! cmp -s host/kg-login-alert "$HOST_BIN/kg-login-alert" || [ ! -x "$HOST_BIN/kg-login-alert" ]; then
    bad "login alert" "the installed script is not the one in host/: install it again"
  elif [ ! -s "$LOGIN_KNOWN" ]; then bad "login alert" "$LOGIN_KNOWN is empty: n8n's own logins are told too"
  else ok "login alert" "silent for the $(grep -cvE '^[[:space:]]*(#|$)' "$LOGIN_KNOWN") known, urgent for the rest"; fi
fi

# The nightly off-site backup reports through ntfy; this is the check that
# still notices when the notification itself never left. The stamp is written
# by scripts/backup.sh only after a fully successful run. docs/backup.md
if want backup; then
  title "Backup"
  stamp="$DATA_ROOT/backup/last-success"
  ts=$(cat "$stamp" 2>/dev/null)
  if [[ $ts =~ ^[0-9]+$ ]]; then
    age=$(( ($(date +%s) - ts) / 3600 ))
    if [ "$age" -le "$BACKUP_MAX_AGE_HOURS" ]; then
      ok "last off-site backup" "${age} h ago"
    else
      bad "last off-site backup" "${age} h ago (limit ${BACKUP_MAX_AGE_HOURS} h)"
    fi
  else
    bad "last off-site backup" "never recorded ($stamp)"
  fi

  # The other machines' configuration is copied by hand, from the laptop: this
  # is the check that remembers it. Only where copies exist — a setup with no
  # other machine has no folder and no line here. docs/backup.md
  hosts="$MEDIA_ROOT/host-configs"
  if [ -d "$hosts" ]; then
    if [ -r "$hosts" ] && [ -x "$hosts" ]; then
      for d in "$hosts"/*/; do
        [ -d "$d" ] || continue
        m=$(basename "$d")
        newest=$(find "$d" -maxdepth 1 -name '*.tar.gz' -printf '%T@\n' | sort -n | tail -1)
        if [ -z "$newest" ]; then bad "config copy: $m" "no copy in $d"; continue; fi
        days=$(( ($(date +%s) - ${newest%.*}) / 86400 ))
        if [ "$days" -le "$HOST_CONFIG_MAX_AGE_DAYS" ]; then
          ok "config copy: $m" "${days} days ago"
        else
          bad "config copy: $m" "${days} days ago (limit ${HOST_CONFIG_MAX_AGE_DAYS})"
        fi
      done
    else
      bad "other machines' copies" "$hosts is not readable by $(id -un)"
    fi
  fi
fi

printf "\n\033[1mResult:\033[0m %d passed, %d failed\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
