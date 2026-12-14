#!/usr/bin/env bash
# Docs checks for the admin-RPC guide fix: both copies changed identically, the site builds with the CI's Hugo
# version (same warnings as the base), the rendered page carries the command, the agents copy is served verbatim.
#   bash doccheck.sh HUGO_BIN BASE_SHA HEAD_SHA        (run inside a postfiatorg.github.io clone that has both SHAs)
# ck takes its test as a string and evals it: single quotes are intended.
# shellcheck disable=SC2016
set -uo pipefail
H="${1:?HUGO_BIN}"; BASE="${2:?BASE_SHA}"; HEAD="${3:?HEAD_SHA}"; fails=0
for t in git sha256sum diff cmp mktemp sed; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
ck() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
echo "doccheck start $(date -u +%FT%TZ) | $("$H" version | cut -d' ' -f1-2) | base $BASE head $HEAD"
echo "parent of head: $(git rev-parse "$HEAD^")"
git diff --stat "$BASE" "$HEAD"
hunk() { git diff -U0 "$BASE" "$HEAD" -- "$1" | grep -E '^[-+]([^-+]|$)'; }
ck "both copies carry the identical change" 'diff <(hunk content/validator-setup.md) <(hunk static/agents/validator-setup.md)'
for p in content/validator-setup.md static/agents/validator-setup.md; do
  echo "$p @head: $(git show "$HEAD:$p" | grep -n -E '^- (Host RPC on|All host-side callers|Scope: this describes)' | cut -c1-60 | paste -sd' ')"
  echo "$p @head sha256 $(git show "$HEAD:$p" | sha256sum | cut -d' ' -f1)"
done
W=$(mktemp -d); trap 'git worktree remove --force "$W/b" >/dev/null 2>&1; git worktree remove --force "$W/h" >/dev/null 2>&1; rm -rf "$W"' EXIT
git worktree add -q --detach "$W/b" "$BASE" && git worktree add -q --detach "$W/h" "$HEAD"
build() { (cd "$W/$1" && "$H" --gc --minify -d "$W/out-$1" 2>&1) > "$W/$1.log"; echo $?; }
rb=$(build b); rh=$(build h)
echo "build base rc=$rb head rc=$rh"
grep -E '^(WARN|ERROR)' "$W/h.log" | sed 's/^/  head: /'
ck "head build exit 0" '[ "$rh" = 0 ]'
ck "head build has no ERROR" '! grep -q "^ERROR" "$W/h.log"'
ck "head warnings == base warnings" 'diff <(grep -E "^(WARN|ERROR)" "$W/b.log") <(grep -E "^(WARN|ERROR)" "$W/h.log") >/dev/null'
# text of the rendered page without tags, read once (a `sed | grep -q` pipe fails under pipefail when grep exits early)
# shellcheck disable=SC2034 # used inside ck's eval
TXT="$(sed 's/<[^>]*>//g' "$W/out-h/validator-setup/index.html")"
ck "rendered page has the new item and the docker exec command" \
  'grep -qF "Host RPC on http://localhost:5005/ answers non-admin methods only" <<<"$TXT" && grep -qF "docker exec postfiatd curl -s http://localhost:5005/ -X POST" <<<"$TXT"'
ck "rendered page no longer has the old claim" '! grep -q "Local admin RPC still reachable" "$W/out-h/validator-setup/index.html"'
ck "agents copy served verbatim" 'cmp -s "$W/h/static/agents/validator-setup.md" "$W/out-h/agents/validator-setup.md"'
echo "doccheck end $(date -u +%FT%TZ) fails=$fails"
[ "$fails" = 0 ]
