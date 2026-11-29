#!/usr/bin/env bash
# pft-pubscan pre-commit hook demo in a throwaway repository (under $TEST_TMPDIR or ~/.cache, removed at exit).
# Shows: a clean commit passes; a commit adding a planted value is BLOCKED (rule + file:line, value not shown,
# HEAD unchanged); the fixed file commits; a pragma-allowed line commits; an old finding on an unchanged line
# does not block an unrelated commit. Planted values are built at run time. Exit 0 only if every check passes.
set -uo pipefail
here=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
hook=$(readlink -f "$here/../hooks/pre-commit")
base=${TEST_TMPDIR:-$HOME/.cache}
mkdir -p "$base"
T=$(mktemp -d -p "$base" pubscan-hook.XXXXXX)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() { # check <desc> <condition-rc>
  if [[ $2 -eq 0 ]]; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi
}
printf '%s\n' 0123456789abcdef0123456789abcdef >"$T/machine-id"
export PUBSCAN_MACHINE_ID=$T/machine-id
ip=$(printf '%s.%s.%s.%s' 93 184 216 34)
topic=$(printf '%s-%s' ab12 topic)
r=$T/repo
git init -q -b main "$r"
cd "$r" || exit 2
git config user.name demo
git config user.email demo@example.invalid
printf '[host]\nauto = no\n' >.pubscan.conf
ln -s "$hook" .git/hooks/pre-commit
echo "hook: .git/hooks/pre-commit -> pubscan/hooks/pre-commit"

commit() { # commit <msg> -> prints hook output, returns git commit rc
  local out rc
  out=$(TZ=UTC git commit -q -m "$1" 2>&1)
  rc=$?
  if [[ -n $out ]]; then while IFS= read -r l; do echo "  | $l"; done <<<"$out"; fi
  last_out=$out
  return $rc
}

echo "== 1. clean commit"
printf 'node ok, peers 22\n' >status.log
git add .pubscan.conf status.log
commit "clean"; check "clean commit accepted (rc=$?)" $?
head1=$(git rev-parse HEAD)

echo "== 2. commit adding a planted public IP and ntfy URL"
printf 'node ok, peers 22\npeer %s:2559 connected\nalert https://ntfy.sh/%s\n' "$ip" "$topic" >status.log
git add status.log
commit "leak"; rc=$?
check "commit blocked (rc=$rc)" $(( rc == 0 ))
grep -q '^status.log:2: public-ip fp=[0-9a-f]\{12\}$' <<<"$last_out"; check "finding names rule + file:line (public-ip line 2)" $?
grep -q '^status.log:3: ntfy fp=[0-9a-f]\{12\}$' <<<"$last_out"; check "finding names rule + file:line (ntfy line 3)" $?
! grep -qF -e "$ip" -e "$topic" <<<"$last_out"; check "planted values not printed" $?
[[ $(git rev-parse HEAD) == "$head1" ]]; check "HEAD unchanged after blocked commit" $?

echo "== 3. fixed file"
printf 'node ok, peers 22\npeer <redacted-ip>:2559 connected\nalert https://ntfy.sh/<redacted>\n' >status.log
git add status.log
commit "redacted"; check "redacted commit accepted (rc=$?)" $?

echo "== 4. pragma-allowed line"
printf 'doc example peer %s  # pubscan:allow=public-ip\n' "$ip" >doc.md
git add doc.md
commit "doc with allowed value"; check "pragma-allowed commit accepted (rc=$?)" $?

echo "== 5. old finding on an unchanged line does not block an unrelated change"
printf 'old peer %s\n' "$ip" >legacy.log
git add legacy.log
TZ=UTC git commit -q --no-verify -m "legacy (pre-hook) content" >/dev/null
printf 'old peer %s\nnew clean line\n' "$ip" >legacy.log
git add legacy.log
commit "touch legacy"; check "unrelated change accepted (rc=$?)" $?

echo "== 6. hook fails closed when the scanner errors"
printf '[pubscan]\nrules = nosuchrule\n' >.pubscan.conf
printf 'x\n' >>status.log
git add .pubscan.conf status.log
commit "bad config"; rc=$?
check "commit blocked on scanner error (rc=$rc)" $(( rc == 0 ))
grep -q 'scanner error (rc=2)' <<<"$last_out"; check "hook reports scanner error rc=2" $?

echo "git log: $(git log --oneline | wc -l) commits ($(git log --format=%s | tr '\n' ',' ))"
echo "RESULT: $([[ $fail -eq 0 ]] && echo PASS || echo FAIL) - $pass passed, $fail failed"
[[ $fail -eq 0 ]]
