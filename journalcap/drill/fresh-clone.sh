#!/usr/bin/env bash
# shellcheck disable=SC2016  # the single-quoted bash -c bodies expand in the inner shell on purpose
# fresh-clone: re-run every offline journalcap check from a fresh anonymous clone of the public repo (card step 5).
# Usage: bash journalcap/drill/fresh-clone.sh PIN_SHA [SCRATCH_PARENT] 2>&1 | tee LOG
#   SCRATCH_PARENT must allow exec (/tmp is noexec on these hosts; the suite runs helper scripts from TMPDIR).
# Network: only the clone uses it. Every test step runs under `unshare -cn` (new user namespace mapping the same uid + network namespace: only a
# down loopback link, printed below with a failing network probe); promtool runs in Docker with --network none.
# Checks: clone HEAD = PIN; sha256 of the key files; the offline suite (shellcheck, ruff, pytest, wrapper exit codes,
# test-apply.sh) without network; promtool check/test + red control; offline re-grade of the committed facts
# (BEFORE fails, AFTER passes); SHA256SUMS; the RESULT line of every committed log; fleet + logship + fwaudit suites
# (manifest rows, DOCKER_NAMESPACE, 19533 policy line); pubscan over journalcap/ (logs incl.).
# Exit 0 and RERUN_RESULT fails=0 only if every check passed.
set -uo pipefail
export LC_ALL=C TZ=UTC
PIN="${1:-}"; PARENT="${2:-$HOME/work/scratch}"
[[ "$PIN" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 PIN_SHA [SCRATCH_PARENT]" >&2; exit 2; }
URL=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
mkdir -p "$PARENT"
S="$(mktemp -d -p "$PARENT" fresh.XXXXXX)"; trap 'rm -rf "$S"' EXIT
export TMPDIR="$S/tmp"; mkdir -p "$TMPDIR"
FAILS=0
ts() { date -u +%FT%TZ; }
x() { # description, command... -> CHECK line graded on the command's own exit code; output tail kept (more on FAIL)
  local d="$1"; shift; local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$out" | tail -n 4; else printf '%s\n' "$out" | tail -n 40; fi | sed "s|$S|SCRATCH|g; s|$HOME|~|g; s/^/  | /"
  if [ "$rc" = 0 ]; then echo "CHECK ok   $d"; else echo "CHECK FAIL $d (rc=$rc)"; FAILS=$((FAILS + 1)); fi
}
off() { unshare -cn "$@"; }   # no network for the wrapped command (own uid kept: the test stubs refuse to run as root)
echo "fresh-clone start $(ts) pin $PIN"
x "anonymous clone" env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$URL" "$S/repo"
C="$S/repo"
x "checkout pin" git -C "$C" checkout -q "$PIN"
h="$(git -C "$C" rev-parse HEAD)"
if [ "$h" = "$PIN" ]; then echo "CHECK ok   HEAD = pin ($h)"; else echo "CHECK FAIL HEAD $h"; FAILS=$((FAILS + 1)); fi
cd "$C" || exit 2
echo "sha256 of the key files at the pin:"
sha256sum journalcap/pft-journalcap.sh journalcap/journalcap_*.sh journalcap/journalcap_audit.py journalcap/drill/*.sh \
  journalcap/tests/*.sh journalcap/tests/*.py logship/pft-logship.sh alerts/journalcap.rules.yml alerts/journalcap.tests.yml | sed 's/^/  /'
echo "sandbox used by the offline steps:"
off ip -o link | sed 's/^/  | /'
if off curl -s -m 5 -o /dev/null https://github.com; then echo "CHECK FAIL network reachable inside unshare -cn"; FAILS=$((FAILS + 1))
else echo "CHECK ok   network probe inside unshare -cn fails (only lo, down)"; fi
x "shellcheck -x of every journalcap shell file (no network)" off bash -c 'cd journalcap && f=$(git ls-files "*.sh") && shellcheck -x $f && echo "shellcheck: OK ($(echo $f | wc -w) files: $(echo $f))"'
x "offline suite: shellcheck, ruff, pytest, wrapper exit codes, test-apply.sh (no network)" off env SKIP_PROMTOOL=1 bash journalcap/tests/run-tests.sh
printf '#!/bin/sh\nif [ "$1" = run ]; then shift; exec docker run --network none "$@"; fi\nexec docker "$@"\n' > "$S/docker-nonet"
chmod 755 "$S/docker-nonet"
x "promtool check + test + red control (docker run --network none), tests file = generator output" env DOCKER="$S/docker-nonet" bash -c 'cd journalcap && TMPDIR="$TMPDIR" bash tests/run-tests.sh 2>&1 | grep -E "promtool|SUCCESS|FAIL|journalcap tests: OK"; [ "${PIPESTATUS[0]}" = 0 ]'
regrade() { # FILE WANT_RC
  local rc; python3 -I journalcap/journalcap_audit.py grade "$1" | tail -n 1; rc=${PIPESTATUS[0]}
  echo "rc=$rc want $2"; [ "$rc" = "$2" ]
}
for f in journalcap/data/before-*.json; do x "offline re-grade $f: FAIL (rc 1) as captured" off bash -c "$(declare -f regrade); regrade $f 1"; done
for f in journalcap/data/after-*.json; do x "offline re-grade $f: PASS (rc 0)" off bash -c "$(declare -f regrade); regrade $f 0"; done
x "journalcap/SHA256SUMS verifies every listed file" bash -c 'set -o pipefail; cd journalcap && [ -s SHA256SUMS ] && sha256sum -c --strict SHA256SUMS | tail -n 3 && echo "files: $(wc -l < SHA256SUMS)"'
x "committed logs end in PASS (01 BEFORE fails=0, 02 live cap, 03 rollout, 04 rollback-fix red/green, 05 AFTER)" bash -c '
  grep -x "RESULT fails=0" journalcap/logs/01-before.log &&
  grep -x "RESULT fails=0 host_rc=0" journalcap/logs/02-live-cap-sentry.log &&
  grep -E "^rollout done .* -> PASS fails=0$" journalcap/logs/03-rollout.log &&
  grep -x "RESULT fails=0" journalcap/logs/04-rollback-fix-redgreen.log &&
  grep -E "^after done .* -> PASS fails=0$" journalcap/logs/05-after.log &&
  [ "$(cat journalcap/logs/0[1-5]-*.log | grep -c "^CHECK FAIL")" = 0 ] && echo "CHECK FAIL lines in logs 01-05: 0"'
x "red/green of the live-rollback fix re-run (old cleanup line fails both new checks, HEAD passes)" off bash journalcap/drill/redgreen-rollback.sh f4499eab6bd996e7f67f1b47782bc11b2490431a
x "fleet suite (journalcap manifest rows)" off bash fleet/tests/run-tests.sh
x "logship suite (DOCKER_NAMESPACE)" off bash logship/tests/run-tests.sh
x "fwaudit suite (19533 @peer in both policies)" off python3 -m pytest -q -p no:cacheprovider --basetemp "$S/pt-fw" fwaudit/tests
x "pubscan over journalcap/ (logs and data incl.)" off bash -c 'python3 -I pubscan/pft_pubscan.py files $(git ls-files journalcap)'
echo
echo "RERUN_RESULT pin=$PIN fails=$FAILS ($(ts))"
[ "$FAILS" = 0 ]
