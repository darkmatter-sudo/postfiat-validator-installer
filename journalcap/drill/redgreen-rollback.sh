#!/usr/bin/env bash
# shellcheck disable=SC2016  # literal ${R:?} patterns and an inline python body
# redgreen-rollback: red/green proof for the live-rollback fix (drop_state). The first recorded AFTER run stopped in
# `pft-journalcap rollback` on the sentry with "R: parameter null or not set": the old cleanup line guarded the test
# path prefix R with ${R:?}, and R is empty on every live host. RED = tests/test-apply.sh against the parent
# commit's journalcap_apply.sh with that old line moved verbatim into drop_state(); GREEN = the same tests at HEAD.
# Usage: bash journalcap/drill/redgreen-rollback.sh OLD_SHA 2>&1 | tee LOG   (offline; scratch copies under ~/.cache)
set -uo pipefail
export LC_ALL=C TZ=UTC
OLD="${1:-}"; [[ "$OLD" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 OLD_SHA" >&2; exit 2; }
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 2
export TMPDIR="${TMPDIR:-$HOME/.cache}"
S="$(mktemp -d -p "$TMPDIR" jc-rg.XXXXXX)"; trap 'rm -rf "$S"' EXIT
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
NEW1='rollback state cleanup works with an empty path prefix'
NEW2='no :[?] guard on the path prefix R in the programs'
echo "redgreen-rollback $(date -u +%FT%TZ) old $OLD head $(git rev-parse HEAD) (clean: $([ -z "$(git status --short journalcap)" ] && echo yes || echo NO))"
echo "old line at $OLD:"
git show "$OLD:journalcap/journalcap_apply.sh" | grep -nF 'rm -rf "${R:?}$BACKUP_DIR"' | sed 's/^/  /'
mkdir -p "$S/red" "$S/green"
git archive HEAD journalcap logship | tar -x -C "$S/red"; git archive HEAD journalcap logship | tar -x -C "$S/green"   # apply installs ../logship
# red tree: HEAD's tests + the old library with its cleanup line wrapped (verbatim) as drop_state
git show "$OLD:journalcap/journalcap_apply.sh" | python3 -I -c '
import sys
s = sys.stdin.read()
old = "    rm -rf \"${R:?}$BACKUP_DIR\" && rm -f \"$R$MANIFEST\"\n"
assert s.count(old) == 1, "old line not found exactly once"
s = s.replace(old, "    drop_state\n")
s = s.replace("do_rollback() {\n", "drop_state() {\n" + old + "}\ndo_rollback() {\n", 1)
sys.stdout.write(s)' > "$S/red/journalcap/journalcap_apply.sh"
echo "red tree drop_state (old line verbatim):"; grep -n -A2 '^drop_state() {' "$S/red/journalcap/journalcap_apply.sh" | sed 's/^/  /'
echo "green tree drop_state (HEAD):"; grep -n -A3 '^drop_state() {' "$S/green/journalcap/journalcap_apply.sh" | sed 's/^/  /'
for t in red green; do
  (cd "$S/$t/journalcap" && bash tests/test-apply.sh) > "$S/$t.out" 2>&1; echo "$t: rc=$? $(tail -1 "$S/$t.out")"
  grep -E "^(ok|FAIL) +($NEW1|$NEW2)" "$S/$t.out" | sed "s/^/  $t: /"
  grep -F 'parameter null or not set' "$S/$t.out" | sed "s|$S|SCRATCH|g; s/^/  $t stderr: /"
done
check "red: both new checks FAIL on the old cleanup line (and only they)" "$([ "$(grep -cE "^FAIL +($NEW1|$NEW2)" "$S/red.out")" = 2 ] && [ "$(grep -c '^FAIL ' "$S/red.out")" = 2 ] && echo 0 || echo 1)"
check "red: the empty-prefix check fails for the live reason ('R: parameter null or not set')" "$(grep -q 'R: parameter null or not set' "$S/red.out" && echo 0 || echo 1)"
check "green: every test-apply check passes at HEAD" "$(grep -qx 'RESULT: [0-9]* checks, fails=0' "$S/green.out" && [ "$(grep -cE "^ok +($NEW1|$NEW2)" "$S/green.out")" = 2 ] && echo 0 || echo 1)"
echo "RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
