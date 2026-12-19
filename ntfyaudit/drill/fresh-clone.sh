#!/usr/bin/env bash
# fresh-clone: re-run every offline ntfyaudit check from a fresh anonymous clone of the public repo (task step 5).
# Usage: bash ntfyaudit/drill/fresh-clone.sh PIN_SHA [SCRATCH_PARENT] 2>&1 | tee LOG
#   SCRATCH_PARENT must allow exec (pft-push runs the redactor as a program; /tmp is noexec on these hosts).
# Checks: clone HEAD = PIN; ntfyaudit pytest suite; quiet-alerts pytest suite + install-monitor sandbox test;
# bridge unittest + mutants; shellcheck + ruff; raw-ntfy lint 0; inventory at PIN; red-green drill base vs PIN;
# pubscan over ntfyaudit/ (logs included). Exit 0 and CLONE_RESULT fails=0 only if every check passed.
set -uo pipefail
export LC_ALL=C TZ=UTC
PIN="${1:-}"; PARENT="${2:-$HOME/work/scratch}"
[[ "$PIN" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 PIN_SHA [SCRATCH_PARENT]" >&2; exit 2; }
BASE=7186e08420ebf16fe568e527512a4a649af49995
URL=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
mkdir -p "$PARENT"
S="$(mktemp -d -p "$PARENT" fresh.XXXXXX)"; trap 'rm -rf "$S"' EXIT
export TMPDIR="$S/tmp"; mkdir -p "$TMPDIR"
FAILS=0
ts() { date -u +%FT%TZ; }
x() { # description, command... -> CHECK line graded on the command's own exit code; output tail kept on FAIL
  local d="$1"; shift; local out rc
  out="$("$@" 2>&1)"; rc=$?
  printf '%s\n' "$out" | tail -n 3 | sed "s|$S|SCRATCH|g; s/^/  | /"
  if [ "$rc" = 0 ]; then echo "CHECK ok   $d"; else echo "CHECK FAIL $d (rc=$rc)"; FAILS=$((FAILS + 1)); fi
}
echo "fresh-clone start $(ts) pin $PIN"
x "anonymous clone" env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$URL" "$S/repo"
C="$S/repo"
x "checkout pin" git -C "$C" checkout -q "$PIN"
h="$(git -C "$C" rev-parse HEAD)"
if [ "$h" = "$PIN" ]; then echo "CHECK ok   HEAD = pin ($h)"; else echo "CHECK FAIL HEAD $h"; FAILS=$((FAILS + 1)); fi
cd "$C" || exit 2
x "ntfyaudit tests" python3 -m pytest -q -p no:cacheprovider --basetemp "$S/pt1" ntfyaudit/tests
x "quiet-alerts tests (pft-push redaction incl.)" python3 -m pytest -q -p no:cacheprovider --basetemp "$S/pt2" quiet-alerts/tests
x "install-monitor sandbox test" bash quiet-alerts/tests/test-install-monitor.sh
x "bridge unittest" bash -c 'cd alerts && python3 -m unittest -q test_ntfy_bridge'
x "bridge mutants" bash -c 'cd alerts && python3 mutate_bridge.py'
x "shellcheck" shellcheck -x ntfyaudit/*.sh ntfyaudit/drill/*.sh quiet-alerts/pft-push.sh alerts/run-stack.sh monitor/install-monitor.sh
x "ruff check + format" bash -c 'ruff check ntfyaudit alerts/ntfy_bridge.py alerts/test_ntfy_bridge.py alerts/mutate_bridge.py && ruff format --check ntfyaudit'
x "raw-ntfy lint (0 raw sends)" python3 -I quiet-alerts/lint_raw_ntfy.py
x "inventory at pin" python3 -I ntfyaudit/inventory_ntfyaudit.py
x "fleet tests (manifest row)" bash fleet/tests/run-tests.sh
x "manifest coverage" python3 -m pytest -q -p no:cacheprovider --basetemp "$S/pt3" fleet/tests/test_manifest_coverage.py
x "red-green base vs pin" python3 -I ntfyaudit/drill/redgreen.py --repo "$C" --base "$BASE" --fix "$PIN" --scratch "$S/rg"
# shellcheck disable=SC2016  # expands inside the inner bash
x "pubscan over ntfyaudit/ (logs incl.)" bash -c 'python3 -I pubscan/pft_pubscan.py files $(git ls-files ntfyaudit)'
echo
echo "CLONE_RESULT pin=$PIN fails=$FAILS ($(ts))"
[ "$FAILS" = 0 ]
