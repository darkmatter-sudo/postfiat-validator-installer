#!/usr/bin/env bash
# Recorded fresh public clone of the PR branch for postfiatl1v2 #343 / PR #344:
# HEAD check, two-file diff, then OFFLINE (unshare -rn, no network) RED on
# base + the new test file only, GREEN at the PR head, the planted-file proof
# (base scanner misses, head scanner catches seed_hex / full_viewing_key_hex in
# tree and history mode, values never printed), and both scanner modes on the
# head clone with exit codes and finding counts.
# Usage: fresh-clone.sh <expected-pr-head-sha>
set -uo pipefail
EXPECT=$1
BASE=f6fd31608933bd58c95a4b2d659e0c48d71531ca
SCAN=scripts/public-secret-scan
TEST=scripts/test-public-secret-scan
# The scanner is executed directly by its test, so the clone must not live on
# a noexec /tmp; the home prefix is redacted from everything below.
WORK=$(mktemp -d -p "$HOME/.cache" l1v2-secscan.XXXXXX)
chmod 755 "$WORK"
export TMPDIR=$WORK/tmp
mkdir -p "$TMPDIR"
exec > >(sed -u "s#$HOME#~#g") 2>&1
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
off() { printf '$ [offline]'; printf ' %q' "$@"; printf '\n'; unshare -rn -- "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
echo "# l1v2-secret-scan-fields fresh public clone $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q --branch secret-scan-seed-fields https://github.com/darkmatter-sudo/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git remote add upstream https://github.com/postfiatorg/postfiatl1v2.git
# every upstream branch, so --history covers the refs of a full upstream clone
x git fetch -q upstream
echo "# upstream branches fetched: $(git branch -r --list 'upstream/*' | wc -l)"
HEAD_SHA=$(git rev-parse HEAD)
echo "# HEAD=$HEAD_SHA expected=$EXPECT match=$([ "$HEAD_SHA" = "$EXPECT" ] && echo yes || echo NO)"
x git merge-base --is-ancestor "$BASE" HEAD
x git log --format='%H parent=%P %s' "$BASE..HEAD"
x git diff --stat "$BASE..HEAD"
x git diff --numstat "$BASE..HEAD"
x git diff --name-only "$BASE..HEAD"
x git diff "$BASE..HEAD" -- "$SCAN"
echo "# sha256 at HEAD"
x sha256sum "$SCAN" "$TEST"
echo "# --- network is off for everything below"
off python3 -c 'import socket; socket.create_connection(("github.com", 443), 3)'
x python3 --version
x git --version
echo "# --- RED tree: base $BASE with only the new test file from HEAD"
x git worktree add -q --detach ../red "$BASE"
x git -C ../red checkout "$HEAD_SHA" -- "$TEST"
x git -C ../red rev-parse HEAD
x git -C ../red status --porcelain
x git -C ../red diff --stat "$BASE"
echo "# scanner blob in RED tree $(git -C ../red hash-object "$SCAN") == base $(git rev-parse "$BASE:$SCAN")"
echo "# test blob in RED tree $(git -C ../red hash-object "$TEST") == head $(git rev-parse "HEAD:$TEST")"
(cd ../red && off "$TEST")
echo "# --- GREEN: PR head"
off "$TEST"
echo "# --- planted files: base scanner vs head scanner (values random, never printed)"
P=$WORK/planted
mkdir -p "$P/evidence"
git -C "$P" init -q
V1=$(python3 -c 'import os; print(os.urandom(32).hex())')
V2=$(python3 -c 'import os; print(os.urandom(48).hex())')
printf '{"validator_seed_hex": "%s"}\n' "$V1" > "$P/evidence/seed.json"
printf '{"full_viewing_key_hex": "%s"}\n' "$V2" > "$P/evidence/fvk.json"
pc() { git -C "$P" add -A && git -C "$P" -c user.name=t -c user.email=t@example.invalid \
  -c core.hooksPath=/dev/null commit --no-gpg-sign -qm "$1"; }
pc "plant seed_hex and full_viewing_key_hex"
echo "# planted: evidence/seed.json (validator_seed_hex, 64 hex) evidence/fvk.json (full_viewing_key_hex, 96 hex)"
git show "$BASE:$SCAN" > ../base-scan && chmod 755 ../base-scan
echo "# ../base-scan blob $(git hash-object ../base-scan) == base $(git rev-parse "$BASE:$SCAN")"
OUT=$WORK/planted.out
pscan() { local label=$1; shift
  printf '$ [offline] POSTFIAT_SECRET_SCAN_ROOT=%s' "$P"; printf ' %q' "$@"; printf '\n'
  POSTFIAT_SECRET_SCAN_ROOT=$P unshare -rn -- "$@" > "$OUT" 2>&1; rc=$?
  cat "$OUT"; echo "# exit=$rc"
  echo "# $label value occurrences in output: $(grep -c -e "$V1" -e "$V2" "$OUT" || true)"; }
pscan "base tree" ../base-scan
pscan "head tree" "./$SCAN"
rm "$P/evidence/seed.json" "$P/evidence/fvk.json"
pc "remove planted files"
pscan "base tree after removal" ../base-scan
pscan "head tree after removal" "./$SCAN"
pscan "base history" ../base-scan --history
pscan "head history" "./$SCAN" --history
echo "# --- head scanner on this clone (tracked tree, then every reachable diff)"
off "./$SCAN"
off nice -n 15 "./$SCAN" --history
echo "# --- same two modes with the base scanner on this clone (root passed explicitly: ../base-scan lives outside the clone)"
echo "# expected: tree exit 0; history exit 1 = the 2 pre-existing aws-access-key literals on upstream/nav-tee/move-into-l1"
off env POSTFIAT_SECRET_SCAN_ROOT="$PWD" ../base-scan
off env POSTFIAT_SECRET_SCAN_ROOT="$PWD" nice -n 15 ../base-scan --history
echo "# --- compile and lint (PR head)"
off python3 -c 'import sys; [compile(open(f, "rb").read(), f, "exec") for f in sys.argv[1:]]' "$SCAN" "$TEST"
x ruff --version
off ruff check --isolated --no-cache --select E4,E7,E9,F "$SCAN" "$TEST"
echo "# HEAD after runs $(git rev-parse HEAD) tree clean: $([ -z "$(git status --porcelain)" ] && echo yes || echo NO)"
echo "# done $(date -u +%FT%TZ)"
cd / && rm -rf "$WORK"
