#!/usr/bin/env bash
# Host runner for the postfiatd PR #45/#46 review. One build tree (HEAD stays at main so the
# embedded git hash never changes); per variant only the files the PR touches are swapped to the
# content of a real `git merge` commit, so make rebuilds just those objects.
# Usage: review-run.sh <worktree> <conan-cache-dir> <variant>
#   prepare            create refs/review/merge45 + merge46 (real merges of origin/pr45, origin/pr46 into HEAD)
#   base | red46 | merge45 | m45-1 | m45-2 | merge46 | m46-1 | m46-2
# DRY_RUN=1: prepare the tree and print the checks, but skip the running-container guard and the
#   container run (used to rehearse on a scratch clone while the real tree is still building).
# Each variant ends with "RESULT variant=<v> PASS|FAIL"; exit 0 only on PASS.
set -uo pipefail
WT=${1:?worktree}; CC_DIR=${2:?conan cache}; VARIANT=${3:?variant}
HERE=$(cd "$(dirname "$0")" && pwd)
IMG=pr4546-build:24.04
MEM=${MEM:-4500m}
for t in git docker cmp mktemp patch sha256sum; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
g() { git -C "$WT" "$@"; }
# one user of the tree at a time: never swap files under a running build/test container
if [ "${DRY_RUN:-0}" != 1 ] && docker ps --format '{{.Names}}' | grep -qx 'pr4546-build\|pr4546-test'; then
  echo "pr4546-build/pr4546-test container running; refusing to touch $WT" >&2; exit 2
fi
F45=(src/xrpld/app/main/Main.cpp src/test/main/force_ledger_present_range_cli_test.py)
F46=(src/xrpld/app/main/GRPCServer.cpp src/test/rpc/ServerInfo_test.cpp)
REVIEW_TEST=src/test/rpc/GrpcPortReview_test.cpp
PYTEST=src/test/main/force_ledger_present_range_cli_test.py

echo "== $(date -u +%FT%TZ) review-run variant=$VARIANT"
echo "worktree_head=$(g rev-parse HEAD)"

if [ "$VARIANT" = prepare ]; then
  for n in 45 46; do
    tmp=$(mktemp -d /tmp/pr4546-merge.XXXXXX)
    g worktree add --detach "$tmp" HEAD >/dev/null || exit 4
    git -C "$tmp" -c user.name=review -c user.email=review@invalid \
      merge --no-ff --no-edit "origin/pr$n" >/dev/null || { echo "merge pr$n conflict"; exit 4; }
    sha=$(git -C "$tmp" rev-parse HEAD)
    g update-ref "refs/review/merge$n" "$sha"
    g worktree remove --force "$tmp"
    echo "merge$n commit=$sha tree=$(g rev-parse "$sha^{tree}") pr_head=$(g rev-parse "origin/pr$n")"
    echo "merge$n files vs HEAD: $(g diff --name-only HEAD "$sha" | tr '\n' ' ')"
  done
  exit 0
fi

# put_file <rev> <path>: write path's content at rev into the worktree, only if it differs
# (unchanged files keep their mtime, so make does not rebuild them).
put_file() {
  local tmp; tmp=$(mktemp)
  g show "$1:$2" > "$tmp" || { rm -f "$tmp"; return 1; }
  if cmp -s "$tmp" "$WT/$2"; then rm -f "$tmp"; return 0; fi
  if ! mkdir -p "$(dirname "$WT/$2")" || ! cat "$tmp" > "$WT/$2"; then rm -f "$tmp"; echo "cannot write $2"; return 1; fi
  rm -f "$tmp"; echo "swapped $2 -> $1"
}
set_tree() {  # <rev>: PR-touched files to rev's content (absent at rev -> removed)
  local f
  for f in "${F45[@]}" "${F46[@]}"; do
    if g cat-file -e "$1:$f" 2>/dev/null; then put_file "$1" "$f" || exit 5
    elif [ -e "$WT/$f" ]; then rm -f "$WT/$f"; echo "removed $f"; fi
  done
}
apply_mutant() {  # <variant id, e.g. m45-1>: the single mutants/<id>-*.patch
  local p=("$HERE/mutants/$1-"*.patch)
  if [ "${#p[@]}" -ne 1 ] || [ ! -f "${p[0]}" ]; then echo "need exactly one mutants/$1-*.patch"; exit 5; fi
  patch -d "$WT" -p1 --no-backup-if-mismatch < "${p[0]}" || { echo "mutant $1 does not apply"; exit 5; }
  echo "applied mutant $(basename "${p[0]}") sha256=$(sha256sum < "${p[0]}" | cut -c1-64)"
}

PY="python3 /src/$PYTEST ./postfiatd"
C45="bash /review/cases45.sh ./postfiatd"
UT="timeout -k 10 1800 ./postfiatd --unittest-jobs 1 --unittest"
checks=$(mktemp)
case "$VARIANT" in
  base)    set_tree HEAD
           put_file origin/pr45 "$PYTEST" || exit 5; echo "PR #45 test file present on base (red run)"
           printf '%s\t%s\t%s\n' \
             pr45-cli-test fail "$PY" \
             cases45 pass "$C45 base" \
             serverinfo pass "$UT=ServerInfo" \
             config-suite pass "$UT=ripple.core.Config" \
             grpcport-review pass "PR46_REVIEW_LABEL=base $UT=GrpcPortReview" > "$checks" ;;
  red46)   set_tree HEAD; put_file "origin/pr46" src/test/rpc/ServerInfo_test.cpp || exit 5
           printf '%s\t%s\t%s\n' pr46-serverinfo-test fail "$UT=ServerInfo" > "$checks" ;;
  merge45) set_tree refs/review/merge45
           printf '%s\t%s\t%s\n' \
             pr45-cli-test pass "$PY" \
             cases45 pass "$C45 head" \
             serverinfo pass "$UT=ServerInfo" \
             config-suite pass "$UT=ripple.core.Config" > "$checks" ;;
  m45-1|m45-2) set_tree refs/review/merge45; apply_mutant "$VARIANT"
           printf '%s\t%s\t%s\n' \
             pr45-cli-test fail "$PY" \
             cases45 fail "$C45 head" > "$checks" ;;
  merge46) set_tree refs/review/merge46
           printf '%s\t%s\t%s\n' \
             pr46-serverinfo-test pass "$UT=ServerInfo" \
             config-suite pass "$UT=ripple.core.Config" \
             cases45-main pass "$C45 base" \
             grpcport-review pass "PR46_REVIEW_LABEL=head $UT=GrpcPortReview" > "$checks" ;;
  m46-1|m46-2) set_tree refs/review/merge46; apply_mutant "$VARIANT"
           printf '%s\t%s\t%s\n' \
             pr46-serverinfo-test fail "$UT=ServerInfo" \
             grpcport-review fail "PR46_REVIEW_LABEL=head $UT=GrpcPortReview" > "$checks" ;;
  *) echo "unknown variant: $VARIANT" >&2; exit 2 ;;
esac
cmp -s "$HERE/GrpcPortReview_test.cpp" "$WT/$REVIEW_TEST" || { cp "$HERE/GrpcPortReview_test.cpp" "$WT/$REVIEW_TEST"; echo "copied $REVIEW_TEST"; }

echo "== tree state (tracked diff vs HEAD, untracked review files)"
g diff --stat HEAD
g status --short --untracked-files=all -- src | grep '^??'
case "$VARIANT" in
  merge45|merge46)  # every PR-touched file must equal the real merge commit (new files are untracked here)
    nd=0
    for f in "${F45[@]}" "${F46[@]}"; do
      if g cat-file -e "refs/review/$VARIANT:$f" 2>/dev/null; then
        if g show "refs/review/$VARIANT:$f" | cmp -s - "$WT/$f"; then st=identical; else st=DIFFERS; nd=$((nd + 1)); fi
      else
        if [ -e "$WT/$f" ]; then st=EXTRA; nd=$((nd + 1)); else st=absent-both; fi
      fi
      echo "merge-check $f $st"
    done
    echo "merge-check vs refs/review/$VARIANT differing=$nd"
    [ "$nd" -eq 0 ] || exit 6 ;;
esac
for f in "${F45[@]}" "${F46[@]}" "$REVIEW_TEST"; do [ -e "$WT/$f" ] && sha256sum "$WT/$f" | sed "s|$WT/||"; done
echo "== checks"; cat "$checks"

if [ "${DRY_RUN:-0}" = 1 ]; then
  rm -f "$checks"; echo "== DRY_RUN: container not started"; exit 0
fi
docker run --rm --name pr4546-test --network none --user "$(id -u):$(id -g)" \
  --memory="$MEM" --memory-swap="$MEM" --cpu-shares=256 --pids-limit=4096 \
  -e HOME=/conan/home -e CONAN_HOME=/conan -e JOBS=1 -e VARIANT="$VARIANT" \
  -v "$WT":/src -v "$CC_DIR":/conan \
  -v "$HERE/test-variant.sh":/test-variant.sh:ro -v "$HERE/cases45.sh":/review/cases45.sh:ro \
  -v "$checks":/review/checks.tsv:ro \
  "$IMG" bash /test-variant.sh
rc=$?
rm -f "$checks"
echo "== $(date -u +%FT%TZ) review-run end variant=$VARIANT rc=$rc"
exit $rc
