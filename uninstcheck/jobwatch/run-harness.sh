#!/usr/bin/env bash
# Red/green harness for the rollbackgc uninstall fix (pft-jobwatch forget). Every case runs in its own fresh throwaway
# container (--rm, --network none) on the digest-pinned ubuntu:22.04 of ../../uninstfix, with the tree under test
# mounted read-only at /t; systemctl and pft-jobwatch are call-recording stubs. Nothing on the host is touched.
#   bash uninstcheck/jobwatch/run-harness.sh TREE red     base tree: the fix cases must FAIL and the control PASS
#   bash uninstcheck/jobwatch/run-harness.sh TREE green   fixed tree: every case must PASS
# Exit: 0 when every case graded as expected, 1 otherwise, 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UF="$(cd "$HERE/../../uninstfix" && pwd)"
TREE="$(cd "${1:?usage: run-harness.sh TREE red|green}" && pwd)"; MODE="${2:?red|green}"
case "$MODE" in red|green) ;; *) echo "mode must be red or green" >&2; exit 2 ;; esac
BASE_IMG="$(sed -n 's/^BASE_IMG=//p' "$UF/run-harness.sh" | tr -d '"')"
[ -n "$BASE_IMG" ] || { echo "no BASE_IMG in uninstfix/run-harness.sh" >&2; exit 2; }
CASES=(J1-rollbackgc-uninstall-forgets-collect-timer J2-rollbackgc-pull-uninstall-forgets-pull-timer
  J3-control-dockerdisk-uninstall)
FIX_CASES=(J1-rollbackgc-uninstall-forgets-collect-timer J2-rollbackgc-pull-uninstall-forgets-pull-timer)
is_fix() { local f; for f in "${FIX_CASES[@]}"; do [ "$f" = "$1" ] && return 0; done; return 1; }
echo "# uninstcheck/jobwatch harness mode=$MODE tree=$(git -C "$TREE" rev-parse HEAD 2>/dev/null || echo '?')" \
  "harness=$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo '?') at $(date -u +%FT%TZ)"
docker image inspect "$BASE_IMG" > /dev/null 2>&1 || docker pull -q "$BASE_IMG" > /dev/null
echo "# image: $BASE_IMG"
bad=0; npass=0; nfail=0
for c in "${CASES[@]}"; do
  echo "== $c"
  docker run --rm --network none -v "$TREE:/t:ro" -v "$HERE:/h:ro" -v "$UF:/u:ro" "$BASE_IMG" bash /h/case.sh "$c"
  rc=$?
  if [ "$MODE" = red ] && is_fix "$c"; then want=FAIL; else want=PASS; fi
  if [ "$rc" -eq 0 ]; then got=PASS; npass=$((npass + 1)); else got=FAIL; nfail=$((nfail + 1)); fi
  [ "$got" = "$want" ] || bad=$((bad + 1))
  printf 'GRADE %-55s %s (expected %s)%s\n' "$c" "$got" "$want" "$([ "$got" = "$want" ] || echo ' <- UNEXPECTED')"
done
echo "SUMMARY mode=$MODE cases=$((npass + nfail)) pass=$npass fail=$nfail unexpected=$bad"
if [ "$bad" -eq 0 ]; then echo "RESULT PASS ($MODE as expected)"; exit 0; fi
echo "RESULT FAIL ($bad unexpected)"; exit 1
