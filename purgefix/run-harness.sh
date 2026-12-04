#!/usr/bin/env bash
# purgefix red/green harness. Every case runs in its own fresh throwaway container (--rm, --network none) on
# ubuntu:22.04 pinned by digest, with the tree under test mounted read-only at /t and this folder at /h;
# systemctl is a call-recording stub, so no unit is ever started and no host is touched.
#   bash purgefix/run-harness.sh TREE red     base tree: the fix cases must FAIL and the controls PASS
#   bash purgefix/run-harness.sh TREE green   fixed tree: every case must PASS
# Exit 0 when the result matches the mode (RESULT PASS), 1 otherwise.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TREE="$(cd "${1:?usage: run-harness.sh TREE red|green}" && pwd)"; MODE="${2:?red|green}"
case "$MODE" in red|green) ;; *) echo "mode must be red or green" >&2; exit 2 ;; esac
IMG=ubuntu@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb
CASES=(B1-control-budget-plain-uninstall B2-budget-purge B3-budget-purge-alone-rejected B4-budget-purge-twice
  B5-budget-purge-refused-with-pull-timer H1-control-histarchive-plain-uninstall H2-histarchive-purge
  H3-histarchive-purge-alone-rejected H4-histarchive-purge-twice)
is_control() { [[ "$1" == *-control-* ]]; }  # controls PASS on both trees; every other case is a fix case

echo "# purgefix harness mode=$MODE tree=$(git -C "$TREE" rev-parse HEAD 2>/dev/null || echo '?')" \
  "harness=$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo '?') at $(date -u +%FT%TZ)"
docker image inspect "$IMG" > /dev/null 2>&1 || docker pull -q "$IMG" > /dev/null
echo "# image: $IMG"
bad=0; npass=0; nfail=0
for c in "${CASES[@]}"; do
  echo "== $c"
  docker run --rm --network none -v "$TREE:/t:ro" -v "$HERE:/h:ro" "$IMG" bash /h/cases.sh "$c"; rc=$?
  if [ "$MODE" = red ] && ! is_control "$c"; then want=FAIL; else want=PASS; fi
  if [ "$rc" -eq 0 ]; then got=PASS; npass=$((npass + 1)); else got=FAIL; nfail=$((nfail + 1)); fi
  [ "$got" = "$want" ] || bad=$((bad + 1))
  printf 'GRADE %-45s %s (expected %s)%s\n' "$c" "$got" "$want" "$([ "$got" = "$want" ] || echo ' <- UNEXPECTED')"
done
echo "SUMMARY mode=$MODE cases=$((npass + nfail)) pass=$npass fail=$nfail unexpected=$bad"
if [ "$bad" -eq 0 ]; then echo "RESULT PASS ($MODE as expected)"; exit 0; fi
echo "RESULT FAIL ($bad unexpected)"; exit 1
