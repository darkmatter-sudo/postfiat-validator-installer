#!/usr/bin/env bash
# uninstfix red/green harness. Every case runs in its own fresh throwaway container (--rm, --network none), with
# the tree under test mounted read-only at /t and this folder at /h; systemctl is a call-recording stub, so no
# unit is ever started and no host is touched.
#   bash uninstfix/run-harness.sh TREE red     base tree: the fix cases must FAIL and the controls PASS
#   bash uninstfix/run-harness.sh TREE green   fixed tree: every case must PASS
# Installer cases (vulnscan, patch: cases.sh) run on ubuntu:22.04 pinned by digest; the upstreamwatch cases
# (tests/test_heal_unit_missing.py) run on uninstfix-py:22.04, built from Dockerfile on the same pinned base.
# Exit 0 when the result matches the mode (RESULT PASS), 1 otherwise.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TREE="$(cd "${1:?usage: run-harness.sh TREE red|green}" && pwd)"; MODE="${2:?red|green}"
case "$MODE" in red|green) ;; *) echo "mode must be red or green" >&2; exit 2 ;; esac
BASE_IMG=ubuntu@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb
PY_IMG=uninstfix-py:22.04
SHELL_CASES=(V1-vulnscan-uninstall-removes-heal V2-control-vulnscan-uninstall-without-heal-unit
  V3-control-vulnscan-pull-uninstall P1-patch-uninstall-removes-unit-and-binary
  P2-patch-uninstall-refuses-with-resume-json P3-patch-uninstall-host-only P4-control-patch-install)
PY_CASES=(U1_vulnscan_heal_unit_missing_is_skipped_without_records
  U2_imagescan_heal_unit_missing_is_skipped_without_records U3_no_rate_limit_slot_used_heals_after_reinstall
  U4_control_installed_heal_unit_still_heals)
# fix cases (FAIL on the base tree); every other case is a control (PASS on both)
FIX_CASES=(V1-vulnscan-uninstall-removes-heal P1-patch-uninstall-removes-unit-and-binary
  P2-patch-uninstall-refuses-with-resume-json P3-patch-uninstall-host-only "${PY_CASES[@]:0:3}")
is_fix() { local f; for f in "${FIX_CASES[@]}"; do [ "$f" = "$1" ] && return 0; done; return 1; }

echo "# uninstfix harness mode=$MODE tree=$(git -C "$TREE" rev-parse HEAD 2>/dev/null || echo '?')" \
  "harness=$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo '?') at $(date -u +%FT%TZ)"
docker image inspect "$BASE_IMG" > /dev/null 2>&1 || docker pull -q "$BASE_IMG" > /dev/null
docker build -q -t "$PY_IMG" -f "$HERE/Dockerfile" "$HERE" > /dev/null || { echo "image build failed"; exit 1; }
echo "# images: $BASE_IMG ; $PY_IMG $(docker image inspect "$PY_IMG" --format '{{.Id}}')"
run() {  # run IMAGE CMD... -> fresh container, tree + harness read-only, no network
  docker run --rm --network none -v "$TREE:/t:ro" -v "$HERE:/h:ro" "$1" "${@:2}"
}
bad=0; npass=0; nfail=0
grade() {  # grade CASE RC
  local want got
  if [ "$MODE" = red ] && is_fix "$1"; then want=FAIL; else want=PASS; fi
  if [ "$2" -eq 0 ]; then got=PASS; npass=$((npass + 1)); else got=FAIL; nfail=$((nfail + 1)); fi
  [ "$got" = "$want" ] || bad=$((bad + 1))
  printf 'GRADE %-60s %s (expected %s)%s\n' "$1" "$got" "$want" "$([ "$got" = "$want" ] || echo ' <- UNEXPECTED')"
}
for c in "${SHELL_CASES[@]}"; do
  echo "== $c"
  run "$BASE_IMG" bash /h/cases.sh "$c"; grade "$c" $?
done
for c in "${PY_CASES[@]}"; do
  echo "== $c"
  run "$PY_IMG" env UNINSTFIX_TREE=/t PYTHONDONTWRITEBYTECODE=1 python3 -m pytest -q -p no:cacheprovider \
    "/h/tests/test_heal_unit_missing.py::test_$c" 2>&1; grade "$c" $?
done
echo "SUMMARY mode=$MODE cases=$((npass + nfail)) pass=$npass fail=$nfail unexpected=$bad"
if [ "$bad" -eq 0 ]; then echo "RESULT PASS ($MODE as expected)"; exit 0; fi
echo "RESULT FAIL ($bad unexpected)"; exit 1
