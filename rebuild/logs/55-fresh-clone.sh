#!/bin/bash
# task_2b903 fresh anonymous public clone: tests + per-fix red/green at the code pin, then the publication commit.
# usage: 55-fresh-clone.sh PIN PUB   (PIN = last code commit, PUB = commit that adds COMPAT.md + logs 42-54)
set -uo pipefail
PIN="$1"; PUB="$2"; BASE=c8ed1b4; fails=0
red() { sed -e "s#$HOME#~#g"; }
x() { echo "\$ $*" | red; eval "$*" 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(rc $rc)"; return "$rc"; }
want() { [ "$rc" = "$1" ] || { echo "UNEXPECTED rc $rc (want $1)"; fails=$((fails+1)); }; }
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; cd "$W" || exit 1
echo "== fresh public clone $(date -u +%FT%TZ) (anonymous https, scratch dir under ~/.cache, removed at the end)"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git pvi || exit 1
cd pvi || exit 1
echo "== 1. code pin"
x git checkout -q "$PIN"; want 0
x git rev-parse HEAD
x "git log --format='%h %s' $BASE..$PIN"
x sha256sum vulnscan/install.sh vulnscan/pft-vulnscan.sh rebuild/stack.list rebuild/exceptions.list rebuild/exceptions-24.04.list rebuild/pft-rebuild-drill.sh rebuild/rebuild_lib.py rebuild/compat.py rebuild/probes/sshharden-release.stack audit/fixes/40-pft-hardening.conf
x "python3 -B rebuild/tests/test_rebuild.py | grep -E '^(FAIL|RESULT)'"; want 0
x "python3 -B rebuild/tests/test_compat.py | grep -E '^(FAIL|RESULT)'"; want 0
x "bash vulnscan/tests/run-tests.sh | grep -E '^(FAIL|RESULT)'"; want 0
x "bash vulnscan/tests/test-install-pkg.sh | grep -E '^(FAIL|RESULT)'"; want 0
x "git diff --name-only $BASE $PIN -- '*.sh' | xargs shellcheck"; want 0
x "git diff --name-only $BASE $PIN -- '*.py' | xargs ruff check"; want 0
echo "== 2. red: each fix's tests against the base file(s), green: restored"
x "git show $BASE:vulnscan/pft-vulnscan.sh > vulnscan/pft-vulnscan.sh && bash vulnscan/tests/run-tests.sh | grep -E '^(FAIL|RESULT)'"; want 1
x "git show $BASE:vulnscan/install.sh > vulnscan/install.sh && bash vulnscan/tests/test-install-pkg.sh | grep -E '^RESULT'"; want 1
x git checkout -q -- vulnscan
x "git show $BASE:rebuild/stack.list > rebuild/stack.list && python3 -B rebuild/tests/test_rebuild.py | grep -E '^RESULT'"; want 1
x git checkout -q -- rebuild/stack.list
x "git show 5a68446:rebuild/rebuild_lib.py > rebuild/rebuild_lib.py && git show 5a68446:rebuild/pft-rebuild-drill.sh > rebuild/pft-rebuild-drill.sh && python3 -B rebuild/tests/test_rebuild.py 2>&1 | grep -E '^(FAIL|RESULT)|Error' | cut -c1-160"; want 1
x git checkout -q -- rebuild
x "python3 -B rebuild/tests/test_rebuild.py | grep -E '^RESULT'"; want 0
x git status --porcelain
echo "== 3. publication commit: only docs + logs on top of the pin; COMPAT.md table rebuilt from the logs"
x git checkout -q "$PUB"; want 0
x "git log -1 --format='%H parent=%P %s'"
x git diff --name-status "$PIN" "$PUB"
x "git diff --name-status $PIN $PUB | grep -vcE '\s(README\.md|rebuild/(README\.md|COMPAT\.md|compat-notes\.tsv|logs/[0-9]+-[a-z0-9-]+\.log))\$'"; want 1
x "python3 -B rebuild/compat.py --stack rebuild/stack.list --notes rebuild/compat-notes.tsv --log '24.04 @ c8ed1b4 (base)=rebuild/logs/42-run-2404-base.log' --log '22.04 @ 7e42d46=rebuild/logs/54-run-2204-final.log' --log '24.04 @ 7e42d46=rebuild/logs/53-run-2404-final.log' > ../table.md"; want 0
x "awk '/^\| Order /{p=1} p&&/^\$/{exit} p' rebuild/COMPAT.md | cmp - ../table.md && echo COMPAT table identical"; want 0
x "grep -cE '^\| [0-9]+ ' ../table.md; grep -cE '^STEP ' rebuild/logs/53-run-2404-final.log rebuild/logs/54-run-2204-final.log; grep -oE '\| (SUPPORTED|FIXED|UNSUPPORTED) \|' ../table.md | sort | uniq -c"
x "sha256sum rebuild/logs/42-run-2404-base.log rebuild/logs/53-run-2404-final.log rebuild/logs/54-run-2204-final.log rebuild/logs/43-vulnscan-redgreen.log rebuild/logs/44-vulnscan-install-pkg-redgreen.log rebuild/logs/45-stack-redgreen.log rebuild/logs/47-probe-sshharden-2404.log rebuild/logs/48-probe-sshharden-2204.log rebuild/logs/52-drill-5c-redgreen.log rebuild/COMPAT.md"
for f in 53-run-2404-final 54-run-2204-final; do
  x "grep -nE '^run |CHECK ok   live (node postfiatd )?server_state full|live pft-integrity verify (still )?PASS|^SUMMARY|^TIME_TO_FULL|TEARDOWN|operator ntfy topics|^RESULT' rebuild/logs/$f.log"
  x "grep -E '^STEP' rebuild/logs/$f.log | grep -vc ' rc=0 '"; want 1
done
x "grep -nE '^STEP' rebuild/logs/42-run-2404-base.log | grep -v ' rc=0 ' | cut -c1-40"
x "grep -nE 'PROBE (release|ssh\.socket|/run/sshd|old-line|new-line)' rebuild/logs/47-probe-sshharden-2404.log rebuild/logs/48-probe-sshharden-2204.log"
x "grep -rnE '([0-9]{1,3}\.){3}[0-9]{1,3}' rebuild/logs/4[2-9]-*.log rebuild/logs/5[0-4]-*.log | grep -cvE '10\.209\.77\.|127\.0\.0\.1|192\.0\.2\.'"; want 1   # count 0, rc 1 = only sandbox/loopback/TEST-NET addresses
cd / && rm -rf "$W"
echo "fails=$fails"
