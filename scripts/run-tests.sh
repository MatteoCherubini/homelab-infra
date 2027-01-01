#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════╗
# ║  run-tests.sh — checks that never touch the infrastructure   ║
# ╚══════════════════════════════════════════════════════════════╝
#
# This suite runs OFFLINE and without Docker: no network calls, no containers,
# no .env required. That is what lets it run on a freshly cloned laptop and in
# CI, and lets it run BEFORE touching the server rather than after.
#
# Verifying the running system is a different job and lives elsewhere:
#   make healthcheck   → queries the live services
#   make verify        → declared image tags vs running containers
#   make check-env     → drift between .env and .env.example
#
# Exits 0 when everything passes, 1 otherwise.

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

PASS=0; FAIL=0; SKIP=0
ok()    { printf "  \033[32m✔\033[0m %s\n" "$1"; PASS=$((PASS+1)); }
bad()   { printf "  \033[31m✘\033[0m %s\n" "$1"; FAIL=$((FAIL+1)); }
skip()  { printf "  \033[33m•\033[0m %s\n" "$1"; SKIP=$((SKIP+1)); }
title() { printf "\n\033[1m%s\033[0m\n" "$1"; }

# host/ holds what is installed on a machine: scripts, and files that are not
# (udev rules). Only a file that starts with #! is checked as a script.
SHELL_FILES=(scripts/*.sh)
for f in host/*; do
  [ -f "$f" ] && [ "$(head -c2 "$f")" = "#!" ] && SHELL_FILES+=("$f")
done
PY_FILES=(scripts/*.py)

# ── 1. Shell syntax ──────────────────────────────────────────────────────
title "Shell script syntax"
for f in "${SHELL_FILES[@]}"; do
  [ -f "$f" ] || continue
  if bash -n "$f" 2>/dev/null; then ok "$f"; else bad "$f — syntax error"; fi
done

# ── 2. shellcheck ────────────────────────────────────────────────────────
# At `warning` severity: the defects that change behaviour (a `cd` that can
# fail without stopping the script, an unquoted variable that splits on
# spaces). Style notes stay out, because a gate that reports everything stops
# being read.
title "shellcheck (severity: warning)"
if command -v shellcheck >/dev/null 2>&1; then
  for f in "${SHELL_FILES[@]}"; do
    [ -f "$f" ] || continue
    if out=$(shellcheck -S warning "$f" 2>&1); then
      ok "$f"
    else
      bad "$f"; printf '%s\n' "$out" | sed 's/^/      /'
    fi
  done
else
  skip "shellcheck not installed (apt install shellcheck)"
fi

# ── 3. Python ────────────────────────────────────────────────────────────
title "Python syntax"
for f in "${PY_FILES[@]}"; do
  [ -f "$f" ] || continue
  if python3 -m py_compile "$f" 2>/dev/null; then ok "$f"; else bad "$f — syntax error"; fi
done
rm -rf scripts/__pycache__

# ── 4. JSON ──────────────────────────────────────────────────────────────
# services_metadata.json drives the update checker and the files under
# workflows/ are n8n exports: broken JSON here surfaces at the next import,
# which is exactly when it is needed. A stack's own settings file, like
# Immich's, stops that service from starting.
title "JSON files parse"
for f in services_metadata.json workflows/*.json stacks/*/*.json; do
  [ -f "$f" ] || continue
  if python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$f" 2>/dev/null; then
    ok "$f"
  else
    bad "$f — invalid JSON"
  fi
done

# ── 4b. Every flow file carries its n8n id ───────────────────────────────
# An import replaces a flow only when the ids match; without one it adds a
# second flow, and `make healthcheck` cannot tell which flow in n8n the file
# is. A flow written by hand has no id until n8n gives it one, and the hours
# reminder went a week like that (2026-10-27 to 11-02) with the health check
# red on it. The id comes from n8n, after the first import: /workflow/<id>.
title "Workflows carry their n8n id and name"
for f in workflows/*.json; do
  [ -f "$f" ] || continue
  if python3 -c "import json,sys; w=json.load(open(sys.argv[1])); sys.exit(0 if w.get('id') and w.get('name') else 1)" "$f" 2>/dev/null; then
    ok "$f"
  else
    bad "$f — no id or name: import it once, then copy the id from n8n's address bar (/workflow/<id>)"
  fi
done

# ── 5. Compose consistency ───────────────────────────────────────────────
# Without Docker the configuration cannot be resolved, but every file can
# still be checked for valid YAML, and every stack the root file includes can
# be checked to exist: a wrong include path breaks EVERY compose command, not
# just that stack.
title "Compose: valid YAML and resolvable includes"
# PyYAML is checked ONCE, up front. Checking it inside the loop and exiting 0
# when it is missing would print an OK for every file without anything having
# been verified: a test that passes without running is worse than no test,
# because it removes the reason to look elsewhere.
if python3 -c "import yaml" 2>/dev/null; then
  for f in docker-compose.yml stacks/*/compose.yml; do
    [ -f "$f" ] || continue
    if python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$f" 2>/dev/null; then
      ok "$f"
    else
      bad "$f - invalid YAML"
    fi
  done
else
  skip "PyYAML not installed: YAML validation skipped (pip install pyyaml)"
fi

while read -r inc; do
  [ -z "$inc" ] && continue
  if [ -f "$inc" ]; then ok "include -> $inc"; else bad "include -> $inc (file missing)"; fi
done < <(grep -E '^\s*-\s+stacks/.*\.yml\s*$' docker-compose.yml | sed -E 's/^\s*-\s+//; s/\s*$//')

# ── 5b. Stacks that run as a project of their own ───────────────────────
# A stack the root file does not include is either forgotten or deliberately
# separate, like the AI stack that holds the GPU (docs/stacks/ai.md). Separate
# means: its own `name:`, the shared network joined as external, and every
# tool that reads the stack — the Makefile, the health check, the update
# checker — asking that project too. A tool that does not ask it reports its
# services as missing, or drops them from the manifest without a word.
title "Compose: stacks outside the root file run as their own project"
if python3 -c "import yaml" 2>/dev/null; then
  if out=$(python3 - <<'PY' 2>&1
import glob, re, sys, yaml
root = open('docker-compose.yml', encoding='utf-8').read()
included = set(re.findall(r'^\s*-\s+(stacks/\S+\.yml)\s*$', root, re.M))
tools = {f: open(f, encoding='utf-8').read()
         for f in ('Makefile', 'scripts/healthcheck.sh', 'scripts/check_updates.py')}
bad = 0
for f in sorted(glob.glob('stacks/*/compose.yml')):
    if f in included:
        continue
    doc = yaml.safe_load(open(f, encoding='utf-8')) or {}
    if not doc.get('name'):
        print(f"{f}: not included by the root file and has no `name:` of its own"); bad += 1
    for net, conf in (doc.get('networks') or {}).items():
        if not (conf or {}).get('external'):
            print(f"{f}: network {net} is not external, so the services would not reach the rest"); bad += 1
    for tool, text in tools.items():
        if f not in text:
            print(f"{f}: {tool} does not ask this project"); bad += 1
    if not bad:
        print(f"{f}: project {doc['name']}")
sys.exit(1 if bad else 0)
PY
); then
    ok "every stack outside the root file is a project the tools know ($(printf '%s' "$out" | tr '\n' ' ' | sed 's/ $//'))"
  else
    bad "a stack outside the root file is not a complete project"; printf '%s\n' "$out" | sed 's/^/      /'
  fi
else
  skip "PyYAML not installed: separate projects not checked (pip install pyyaml)"
fi

# ── 5c. Every network has a fixed address, and no two overlap ───────────
# The stack takes its networks down at every stop and creates them together at
# the next start. One without a `subnet` takes the first free address in
# Docker's own pools, and can take the one another network declares: that one
# then fails, and nothing starts. It happened at a reboot on 2027-01-01.
# docs/architecture.md, «Networking»
title "Compose: every network has an address of its own"
if python3 -c "import yaml" 2>/dev/null; then
  if out=$(python3 - <<'PY' 2>&1
import glob, ipaddress, itertools, re, sys, yaml
# What Docker hands out when a network asks for nothing:
# https://docs.docker.com/engine/network/#subnet-allocation
POOLS = [ipaddress.ip_network(n) for n in (
    '172.17.0.0/16', '172.18.0.0/16', '172.19.0.0/16', '172.20.0.0/14',
    '172.24.0.0/14', '172.28.0.0/14', '192.168.0.0/16')]
# The shared network was in the pools before this rule, and its address is
# written elsewhere too. It is safe there as long as no other network of ours
# is given an address by Docker.
IN_THE_POOLS = {'homelab'}
found, bad = {}, 0
for f in ['docker-compose.yml'] + sorted(glob.glob('stacks/*/compose.yml')):
    doc = yaml.safe_load(open(f, encoding='utf-8')) or {}
    for name, conf in (doc.get('networks') or {}).items():
        conf = conf or {}
        if conf.get('external'):
            continue
        config = (conf.get('ipam') or {}).get('config') or []
        subnets = [c['subnet'] for c in config if c.get('subnet')]
        if not subnets:
            print(f"{f}: network {name} has no subnet: Docker would pick one at every start"); bad += 1
            continue
        for raw in subnets:
            value = re.sub(r'\$\{\w+:?-([^}]*)\}', r'\1', raw)
            try:
                net = ipaddress.ip_network(value)
            except ValueError as e:
                print(f"{f}: network {name}: {e}"); bad += 1
                continue
            if name not in IN_THE_POOLS and any(net.overlaps(p) for p in POOLS):
                print(f"{f}: network {name} ({net}) is in Docker's own pools: another network could take it"); bad += 1
            found[name] = net
for (a, x), (b, y) in itertools.combinations(sorted(found.items()), 2):
    if x.overlaps(y):
        print(f"{a} ({x}) and {b} ({y}) overlap: one of the two would not be created"); bad += 1
if not found and not bad:
    print("no network found: has the format of the compose files changed?"); bad += 1
if not bad:
    print(len(found))
sys.exit(1 if bad else 0)
PY
); then
    ok "$out networks, each with a fixed address, none overlapping"
  else
    bad "a network could stop the stack from starting"; printf '%s\n' "$out" | sed 's/^/      /'
  fi
else
  skip "PyYAML not installed: network addresses not checked (pip install pyyaml)"
fi

# ── 6. Documentation links ───────────────────────────────────────────────
# Relative links between documents are the first thing to rot when a file is
# renamed or moved, and nothing else notices until a reader follows one.
title "Documentation links resolve"
if out=$(python3 - <<'PY' 2>&1
import os, re, glob, sys
bad = 0
for f in sorted(glob.glob('*.md') + glob.glob('docs/**/*.md', recursive=True)):
    base = os.path.dirname(f)
    for text, target in re.findall(r'\[([^\]]+)\]\(([^)]+)\)',
                                   open(f, encoding='utf-8').read()):
        if target.startswith(('http://', 'https://', '#', 'mailto:')):
            continue
        path = os.path.normpath(os.path.join(base, target.split('#')[0]))
        if not os.path.exists(path):
            print(f"{f}: [{text}]({target}) -> {path} does not exist")
            bad += 1
sys.exit(1 if bad else 0)
PY
); then
  ok "every relative link in the Markdown files resolves"
else
  bad "broken links"; printf '%s\n' "$out" | sed 's/^/      /'
fi

# ── 6b. Machines by role, never by address ───────────────────────────────
# The workflows reach other machines through SSH aliases that come from .env,
# and the scripts installed on the host read their targets from their own
# configuration. An address or a host name written into either is a value
# that is silently wrong on the next machine this repository is cloned to.
title "Machines are reached by role"
if out=$(python3 - <<'PY' 2>&1
import glob, json, re, sys
bad = 0
private = re.compile(r'\b(?:10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])|192\.168)\.\d{1,3}\.\d{1,3}\b')
ssh_cmd = re.compile(r'(?<![\w-])ssh\s+([^;|&]*)')
with_arg = set('oiplFJEbcDLRWSOQem')
for f in sorted(glob.glob('workflows/*.json')):
    for n in json.load(open(f, encoding='utf-8')).get('nodes', []):
        params = n.get('parameters', {})
        for m in ssh_cmd.finditer(params.get('command', '')):
            toks, i = m.group(1).split(), 0
            while i < len(toks) and toks[i].startswith('-'):
                i += 2 if len(toks[i]) == 2 and toks[i][1] in with_arg else 1
            target = toks[i] if i < len(toks) else ''
            if not target.startswith('{{'):
                print(f"{f}: '{n['name']}' reaches '{target}' by name, not through $env")
                bad += 1
        for hit in private.findall(json.dumps(params)):
            print(f"{f}: '{n['name']}' holds the address {hit}")
            bad += 1
for f in sorted(glob.glob('host/*')):
    for i, line in enumerate(open(f, encoding='utf-8'), 1):
        for hit in private.findall(line):
            print(f"{f}:{i}: holds the address {hit}")
            bad += 1
sys.exit(1 if bad else 0)
PY
); then
  ok "workflows and host scripts name no machine and no private address"
else
  bad "a machine reached by name or address"; printf '%s\n' "$out" | sed 's/^/      /'
fi

# ── 6c. Every UPS event has a handler ────────────────────────────────────
# NUT is configured by hand from docs/stacks/ups.md, and the handler is
# installed from host/. An event the configuration sends and the handler does
# not know ends in "unknown event" during the outage itself, the one moment
# nobody is reading logs. Renaming an event on one side only does exactly that.
title "UPS: the runbook and the handler agree"
if out=$(python3 - <<'PY' 2>&1
import re, sys
doc = open('docs/stacks/ups.md', encoding='utf-8').read()
handler = open('host/kg-ups-handler', encoding='utf-8').read()
sent = set()
for verb, a, b in re.findall(r'^AT\s+\S+\s+\S+\s+(START-TIMER|EXECUTE|CANCEL-TIMER)\s+(\S+)(?:[ \t]+(\S+))?', doc, re.M):
    if verb == 'CANCEL-TIMER':
        if b:
            sent.add(b)
    else:
        sent.add(a)
sent.update(re.findall(r'/kg-ups-handler\s+([a-z][a-z-]*)', doc))
body = handler[handler.index('case "${1:-}" in'):]
handled = {e for alt in re.findall(r'^\s+([a-z][a-z|-]*)\)', body, re.M) for e in alt.split('|')}
if len(sent) < 4:
    print(f"only {sorted(sent)} found in the runbook: has its format changed?")
    sys.exit(1)
missing = sorted(sent - handled)
for e in missing:
    print(f"'{e}' is sent by the configuration in docs/stacks/ups.md, and host/kg-ups-handler does not handle it")
# No built-in default: without this line the halt happens and the UPS is never
# told to cut its outlets, which nothing reports.
flag = re.search(r'^POWERDOWNFLAG\s+\S+', doc, re.M)
if not flag:
    print("the upsmon.conf in docs/stacks/ups.md has no POWERDOWNFLAG: killpower would never happen")
sys.exit(1 if missing or not flag else 0)
PY
); then
  ok "every event in docs/stacks/ups.md has a case in host/kg-ups-handler, and killpower has its flag"
else
  bad "the UPS runbook and the handler disagree"; printf '%s\n' "$out" | sed 's/^/      /'
fi

# ── 6d. udev rules parse ─────────────────────────────────────────────────
# A rule udev cannot read is skipped at boot with one line in the journal,
# and the machine keeps the behaviour the rule was there to change.
title "udev rules parse"
for f in host/*.rules; do
  [ -f "$f" ] || continue
  if ! udevadm verify --help >/dev/null 2>&1; then
    skip "$f — udevadm verify not available (systemd 254 or later)"
  elif out=$(udevadm verify --resolve-names=never "$f" 2>&1); then
    ok "$f"
  else
    bad "$f"; printf '%s\n' "$out" | sed 's/^/      /'
  fi
done

# ── 7. No committed secrets ──────────────────────────────────────────────
# The check that matters before making the repository public. It looks only at
# TRACKED files: ignored ones (.env and friends) can and should hold real
# credentials.
title "No secrets in tracked files"
leaks=0
while read -r f; do
  [ -f "$f" ] || continue
  case "$f" in *.example) continue ;; esac
  if grep -qE 'BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY|eyJ[A-Za-z0-9_-]{30,}\.' "$f" 2>/dev/null; then
    bad "$f contains what looks like a key or a token"; leaks=1
  fi
done < <(git ls-files 2>/dev/null)
[ "$leaks" -eq 0 ] && ok "no private key or JWT in tracked files"

if git ls-files --error-unmatch .env >/dev/null 2>&1; then
  bad ".env IS TRACKED BY GIT"
else
  ok ".env is not tracked"
fi

# ── 7b. No name of this installation ─────────────────────────────────────
# Roles and placeholders only: the repository is meant to be published. The
# real names — machines, domains, accounts, addresses — are listed one per
# line in .private-names, which git ignores, so the list itself is never
# published. Without that file there is nothing to compare against, and the
# check says so instead of passing. LICENSE names its author on purpose.
title "No name of this installation in tracked files"
if [ ! -f .private-names ]; then
  skip "no .private-names: list the real names there, one per line (git ignores it)"
elif ! names=$(grep -vE '^[[:space:]]*(#|$)' .private-names) || [ -z "$names" ]; then
  skip ".private-names lists no name"
elif hits=$(git grep -n -I -i -w -F -f <(printf '%s\n' "$names") -- . ':!LICENSE' 2>/dev/null); then
  bad "a real name in tracked files"; printf '%s\n' "$hits" | cut -c1-160 | sed 's/^/      /'
else
  ok "none of the $(printf '%s\n' "$names" | wc -l) names in .private-names appears"
fi

# ── 8. Unit tests ────────────────────────────────────────────────────────
title "Unit tests"
if out=$(python3 -m unittest discover -s tests 2>&1); then
  n=$(printf '%s' "$out" | grep -oE 'Ran [0-9]+ test' | grep -oE '[0-9]+')
  ok "${n:-?} tests passed"
else
  bad "tests failed"
  printf '%s\n' "$out" | tail -30 | sed 's/^/      /'
fi

printf "\n\033[1mResult:\033[0m %d passed, %d failed, %d skipped\n" "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ]
