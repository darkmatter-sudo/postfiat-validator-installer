#!/usr/bin/env bash
# Runs INSIDE the throwaway container (--network none): incremental build of the postfiatd
# target for the tree prepared by review-run.sh, then the checks listed in /review/checks.tsv.
# checks.tsv: name<TAB>expect(pass|fail)<TAB>command   (command runs via bash -c in /src/.build)
# Every check prints its full output; a CHECK line records rc and whether it matched the
# expectation. Exit 0 only when the build succeeds and every check matched.
set -uo pipefail
cd /src/.build || exit 2
VARIANT=${VARIANT:?variant}
echo "== variant=$VARIANT src_head=$(git -c safe.directory=/src -C /src rev-parse HEAD)"
t0=$(date +%s)
echo "== incremental build (target postfiatd, -j ${JOBS})"
cmake --build . -j "${JOBS}" --target postfiatd; rc=$?
echo "build_rc=$rc build_seconds=$(( $(date +%s) - t0 ))"
[ "$rc" -eq 0 ] || { echo "RESULT variant=$VARIANT FAIL (build)"; exit 3; }
sha256sum postfiatd

ok=0; bad=0
while IFS=$'\t' read -r name expect cmd; do
  [ -z "$name" ] || [ "${name:0:1}" = "#" ] && continue
  echo "== check $name (expect $expect)"
  echo "\$ $cmd"
  t1=$(date +%s)
  bash -c "$cmd" 2>&1; rc=$?
  got=pass; [ "$rc" -eq 0 ] || got=fail
  m=MATCH; [ "$got" = "$expect" ] || m=MISMATCH
  [ "$m" = MATCH ] && ok=$((ok + 1)) || bad=$((bad + 1))
  printf 'CHECK\t%s\t%s\texpect=%s\tgot=%s\trc=%s\tseconds=%s\t%s\n' \
    "$VARIANT" "$name" "$expect" "$got" "$rc" "$(( $(date +%s) - t1 ))" "$m"
done < /review/checks.tsv
res=PASS; [ "$bad" -eq 0 ] || res=FAIL
echo "RESULT variant=$VARIANT $res checks_matched=$ok mismatched=$bad"
[ "$bad" -eq 0 ]
