#!/usr/bin/env bash
# limitwatch fresh public clone check: clone the public repo anonymously at PIN and prove that the committed
# PASS logs belong to it.
#   1. HEAD is PIN; every file changed between RUN_SHA (the commit the recorded logs ran at, named in each log
#      header) and PIN is one of: limitwatch/README.md, limitwatch/fresh-clone.sh, limitwatch/logs/*
#   2. sha256 of the code, the alert files and every committed log
#   3. each committed log names RUN_SHA (clean: yes) in its header and ends in PASS
#   4. pubscan (from the same clone) finds no public IP, host/user name, home path, ntfy topic or local-time stamp
#      in the logs
#   5. the full offline suite at PIN: tests/run-tests.sh (shellcheck, ruff, pytest, promtool, 40 mutants)
#   6. with DRILL=1 (needs sudo): the two-netns burst/no-burst drill from the clone
# Network is used only for the clone (and the promtool image if it is not cached). Prints one CHECK line per
# check and ends with fails=N; exit 0 only when fails=0.
# usage: [DRILL=1] fresh-clone.sh PIN RUN_SHA [REPO_URL]
set -uo pipefail
pin=${1:?pin sha}
run=${2:?run sha}
url=${3:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}
for t in git python3 sha256sum shellcheck ruff docker mktemp; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
fails=0
check() { local name=$1; shift; if "$@"; then echo "CHECK PASS $name"; else echo "CHECK FAIL $name"; fails=$((fails + 1)); fi; }
# scratch under ~/.cache (/tmp is noexec on the hosts), readable for the promtool container (runs as nobody)
mkdir -p "$HOME/.cache"
w=$(mktemp -d -p "$HOME/.cache" lw-clone.XXXXXX) || exit 2
chmod 755 "$w"
trap 'rm -rf "$w"' EXIT
echo "FRESH_CLONE_START $(date -u +%FT%TZ) url=$url pin=$pin run=$run"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" "$w/repo" || { echo "CHECK FAIL clone"; exit 1; }
cd "$w/repo" || exit 1
git -c advice.detachedHead=false checkout -q "$pin" || { echo "CHECK FAIL checkout"; exit 1; }
echo "HEAD $(git rev-parse HEAD) $(git log -1 --format=%cI)"
check head-is-pin test "$(git rev-parse HEAD)" = "$(git rev-parse "$pin^{commit}")"
check run-sha-is-ancestor git merge-base --is-ancestor "$run" "$pin"

echo "--- files changed between RUN_SHA and PIN"
changed=$(git diff --name-only "$run" "$pin")
printf '%s\n' "$changed" | sed 's/^/  /'
other=$(printf '%s\n' "$changed" | grep -vE '^limitwatch/(README\.md|fresh-clone\.sh|logs/[^/]+\.log)$' || true)
check "code identical to the recorded runs (only README, fresh-clone.sh, logs changed)" test -z "$other"

echo "--- sha256"
git ls-files limitwatch alerts/limitwatch.rules.yml alerts/limitwatch.tests.yml unitguard/profiles \
  | grep -E '^(limitwatch/|alerts/|unitguard/profiles/pft-limitwatch)' | LC_ALL=C sort | xargs sha256sum

echo "--- committed logs: header names RUN_SHA, last result PASS"
for log in limitwatch/logs/*.log; do
  hdr=$(head -1 "$log")
  check "$log header: repo HEAD $run (clean: yes)" grep -qF "repo HEAD $run (clean: yes)" <<<"$hdr"
  body=$(cat "$log")
  case "$log" in
    */01-tests.log) check "$log ends 'limitwatch tests: OK' + exit 0" \
      grep -qzE 'RESULT: 40/40 CAUGHT, 0 not caught -> PASS
limitwatch tests: OK
exit 0
?$' <<<"$body" ;;
    */02-netns-drill.log) check "$log ends 'RESULT: PASS' + exit 0" \
      grep -qzE 'RESULT: PASS
exit 0
RECORDER_DONE
?$' <<<"$body" ;;
    */03-install.log) check "$log ends 'PASS fails=0' + RUNNER_EXIT 0" \
      grep -qzE 'PASS fails=0
RUNNER_EXIT 0
?$' <<<"$body" ;;
    *) ;;
  esac
  fl=$(grep -c 'CHECK FAIL' <<<"$body" || true)
  check "$log has 0 'CHECK FAIL' lines" test "$fl" = 0
done

echo "--- pubscan on the published logs"
scan=$(pubscan/pft-pubscan files limitwatch/logs/*.log 2>&1); rc=$?
printf '%s\n' "$scan" | sed 's/^/  /'
check "pubscan CLEAN (exit $rc)" test "$rc" = 0

echo "--- offline suite at PIN"
LW_SCRATCH="$w/scratch" bash limitwatch/tests/run-tests.sh > "$w/tests.out" 2>&1; rc=$?
tail -n 25 "$w/tests.out" | sed 's/^/  /'
check "tests/run-tests.sh exit 0 (exit $rc)" test "$rc" = 0

if [ "${DRILL:-0}" = 1 ]; then
  echo "--- netns drill from the clone"
  drill=$(sudo -n bash limitwatch/drill/netns-drill.sh 2>&1); rc=$?
  grep -E 'CHECK|RESULT|limitwatch sha256|ruleset' <<<"$drill" | sed 's/^/  /'
  check "netns drill exit 0 (exit $rc)" test "$rc" = 0
fi
echo "FRESH_CLONE_END $(date -u +%FT%TZ) fails=$fails"
[ "$fails" -eq 0 ]
