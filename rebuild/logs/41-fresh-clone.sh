#!/bin/bash
# fresh public clone: reproduce on 80e2ea9, then test the pin; usage: fresh-clone.sh PIN PUB
set -uo pipefail
PIN="$1"; PUB="$2"; fails=0
red() { sed -e "s#$HOME#~#g"; }
x() { echo "\$ $*" | red; eval "$*" 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(rc $rc)"; return "$rc"; }
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; cd "$W" || exit 1
echo "== fresh public clone $(date -u +%FT%TZ) (scratch dir under ~/.cache, removed at the end)"
x git clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git pvi || exit 1
cd pvi || exit 1
x git log -1 --format=%H origin/task-ce91-rebuild-stack
echo "== 1. reproduce at 80e2ea9 (expect exactly 1 FAIL: the 24 add-ons without a step)"
x git checkout -q 80e2ea9
x "python3 -u rebuild/tests/test_rebuild.py | grep -E '^(FAIL|RESULT)'"; [ "$rc" = 1 ] || { echo "UNEXPECTED rc"; fails=$((fails+1)); }
echo "== 2. the pin"
x git checkout -q "$PIN" || fails=$((fails+1))
x git rev-parse HEAD
x git status --porcelain
x sha256sum rebuild/stack.list rebuild/exceptions.list rebuild/unithealth.list rebuild/rebuild_lib.py rebuild/pft-rebuild-drill.sh rebuild/bin/rb-limit rebuild/bin/rb-manifest rebuild/tests/test_rebuild.py rebuild/tests/mutate.py rulecheck/install.sh fleet/manifest.tsv
x "python3 -u rebuild/tests/test_rebuild.py | grep -E '^(FAIL|RESULT)|every fleet add-on'" || fails=$((fails+1))
x shellcheck rebuild/pft-rebuild-drill.sh rebuild/bin/* rebuild/drill/*.sh rulecheck/install.sh || fails=$((fails+1))
x ruff check rebuild/ || fails=$((fails+1))
x "python3 -I -c 'import collections,re,sys; m={l.split()[0] for l in open(\"fleet/manifest.tsv\") if l.strip() and not l.startswith(\"#\")}; o={l.split()[1] for l in sys.stdin if l.strip() and not l.startswith(\"#\")}; print(len(m), len(m-o))' < <(git show 80e2ea9:rebuild/stack.list)"
x "grep -nE '^[0-9]+ +(acctpolicy|alertstats|aptrust|backupwatch|budget|coredump|dnsaudit|dockerdisk|fwaudit|histarchive|imagescan|internals|jobwatch|kmod|memtrend|peertls|peerwatch|resolvers|rollbackgc|roundwatch|schedaudit|selfheal|upstreamwatch|valwatch) ' rebuild/stack.list | cut -c1-60"
echo "== 3. the publication commit changes only logs + README on top of the pin"
x git checkout -q "$PUB" || fails=$((fails+1))
x "git log -1 --format='%H parent=%P %s'"
x git diff --name-status "$PIN" "$PUB"
x "git diff --name-status $PIN $PUB | grep -vcE '\srebuild/(logs/[0-9]+-[a-z0-9-]+\.log|README\.md)\$'"; [ "$rc" = 1 ] || fails=$((fails+1))
x "sha256sum rebuild/logs/37-run-pass.log rebuild/logs/38-mutants.log rebuild/logs/39-checks.log rebuild/logs/40-peraddon.log"
x "grep -nE '^SUMMARY|^TIME_TO_FULL|UNITHEALTH|TEARDOWN|operator ntfy|^RESULT' rebuild/logs/37-run-pass.log"
x "grep -nE 'MUTANTS|orphan|CONTROL' rebuild/logs/38-mutants.log"
cd / && rm -rf "$W"
echo "fails=$fails"
