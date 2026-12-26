#!/usr/bin/env bash
# ci-redgreen.sh: red/green proof for the uninstcheck CI gate (for logs/uninstcheck/06-ci-redgreen.log).
# Usage: bash uninstcheck/ci-redgreen.sh [BASE]   (BASE default a200bc88405bc55bc50b228478b5c0110a1e614b)
#   red    BASE's tree (git archive) + HEAD's ci/run-local.sh: `ci/run-local.sh uninst` runs BASE's checker on BASE's
#          add-ons and must fail (the seven original open rows); exit 1 and fails=1.
#   before HEAD's checker (extended discovery) on BASE's add-ons, with HEAD's reasons/exclusions: SUMMARY with open>0.
#   green  HEAD: `ci/run-local.sh uninst` must pass with open=0; exit 0 and fails=0.
# Offline and read-only (the base tree is a temp dir under ~/.cache, removed afterwards, its path never printed).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
base="${1:-a200bc88405bc55bc50b228478b5c0110a1e614b}"
head="$(git rev-parse HEAD)"
work="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/uninst-redgreen-XXXXXX")"
trap 'rm -rf "$work"' EXIT
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
echo "uninstcheck CI red/green - $(date -u +%FT%TZ) - HEAD $head (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - BASE $(git rev-parse "$base")"
sha256sum ci/run-local.sh uninstcheck/check_uninst.py uninstcheck/reasons.tsv uninstcheck/installers.tsv .github/workflows/ci.yml | sed 's/^/  /'
echo "  workflow job: $(grep -n 'ci/run-local.sh uninst' .github/workflows/ci.yml | tr -s ' ')"

echo; echo "== red: BASE tree + HEAD's ci/run-local.sh"
echo "\$ git archive BASE | tar -x -C <base>; cp ci/run-local.sh <base>/ci/; cd <base> && ci/run-local.sh uninst"
git archive "$base" | tar -x -C "$work" || exit 2
cp ci/run-local.sh "$work/ci/run-local.sh"
echo "  BASE checker sha256 $(sha256sum < "$work/uninstcheck/check_uninst.py" | cut -c1-64)"
out="$(cd "$work" && ci/run-local.sh uninst 2>&1)"; rc=$?
printf '%s\n' "$out" | sed 's/^/  /'; echo "  (exit $rc)"
check "red: BASE fails the gate (exit 1, CHECK FAIL uninstcheck open=0, RESULT fails=1)" \
  "$([ "$rc" = 1 ] && grep -q '^CHECK FAIL uninstcheck open=0' <<<"$out" && grep -qx 'RESULT: fails=1 checks=1' <<<"$out" && echo 0 || echo 1)"
check "red: the reason is the seven original open rows (open=7)" "$(grep -q ' open=7$' <<<"$out" && echo 0 || echo 1)"

echo; echo "== before: HEAD's checker (extended discovery) on BASE's add-ons"
echo "\$ python3 -I uninstcheck/check_uninst.py --root <base> --reasons uninstcheck/reasons.tsv --exclusions uninstcheck/installers.tsv --quiet"
out="$(python3 -I uninstcheck/check_uninst.py --root "$work" --reasons uninstcheck/reasons.tsv --exclusions uninstcheck/installers.tsv --quiet 2>&1)"; rc=$?
printf '%s\n' "$out" | sed "s#$work#<base>#g; s/^/  /"; echo "  (exit $rc)"
check "before: extended discovery finds open rows in BASE (exit 1, open>0)" \
  "$([ "$rc" = 1 ] && grep -Eq ' open=[1-9][0-9]*$' <<<"$out" && echo 0 || echo 1)"

echo; echo "== green: HEAD"
echo "\$ ci/run-local.sh uninst"
out="$(ci/run-local.sh uninst 2>&1)"; rc=$?
printf '%s\n' "$out" | sed 's/^/  /'; echo "  (exit $rc)"
check "green: HEAD passes the gate (exit 0, CHECK ok uninstcheck open=0, RESULT fails=0)" \
  "$([ "$rc" = 0 ] && grep -q '^CHECK ok   uninstcheck open=0' <<<"$out" && grep -qx 'RESULT: fails=0 checks=1' <<<"$out" && echo 0 || echo 1)"
check "green: SUMMARY open=0" "$(grep -q ' open=0$' <<<"$out" && echo 0 || echo 1)"

echo; echo "CI REDGREEN $(git rev-parse --short HEAD) fails=$FAILS"
exit "$((FAILS > 0))"
