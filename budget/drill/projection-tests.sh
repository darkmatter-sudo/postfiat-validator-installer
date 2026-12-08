#!/usr/bin/env bash
# Recorded base-RED / fix-GREEN run for the projection fix (task_bd94f653: PROJ_MIN_RUNS=10 + Theil-Sen slope).
#   bash budget/drill/projection-tests.sh BASE 2>&1 | tee LOG     (repo root, clean tree, HEAD pushed; DRY=1 skips that)
# 1. RED: a scratch worktree of BASE (the commit before the fix) with only the fixed budget/tests/ copied in; the
#    regression tests must fail there, each for its own assertion.  2. GREEN: the full suite at HEAD.
# 3. ruff check + format --check on budget/, shellcheck on every budget shell script.  Read-only: no host change.
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
BASE="$(git rev-parse --verify "${1:?BASE commit}^{commit}")" || exit 3
SHA="$(git rev-parse HEAD)"
ME="$(id -un)"; HN="$(hostname)"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
WT="$(mktemp -d -p "$HOME/.cache" bd94-base.XXXXXX)"
trap 'git worktree remove --force "$WT" >/dev/null 2>&1; rm -rf "$WT"' EXIT
export TMPDIR="$HOME/.cache"

echo "budget projection tests - $(date -u +%FT%TZ) - HEAD $SHA base $BASE (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
if [ "${DRY:-0}" != 1 ]; then  # DRY=1: hand dry run of an uncommitted copy (never published)
  [ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }
fi
x "git log -1 --format='%H %s' $BASE; git log --format='%H %s' $BASE..$SHA -- budget/budget.py budget/tests"
x "git diff --name-status $BASE $SHA -- budget | grep -vE '^[AM]\s+budget/(logs|drill)/'"
x "sha256sum budget/budget.py budget/tests/test_budget.py budget/tests/fixtures/*.jsonl; git show $BASE:budget/budget.py | sha256sum"

echo; echo "== 0. the live defect, reproduced from the real records on BASE code"
x "git worktree add -q --detach $WT $BASE && cp -r budget/tests/test_budget.py budget/tests/fixtures $WT/budget/tests/ && git -C $WT status --short"
check "base worktree at $BASE, only budget/tests changed" "$([ "$XRC" = 0 ] && [ "$(git -C "$WT" rev-parse HEAD)" = "$BASE" ] && ! grep -vE '^( M budget/tests/test_budget\.py|\?\? budget/tests/fixtures/)$' <<<"$XOUT" | grep -q . && echo 0 || echo 1)"
# shellcheck disable=SC2016  # $r etc. are jq / python variables
PROBE='import json, sys
sys.path.insert(0, "budget")
import budget
conf = budget.load_conf("/nonexistent")
for fx in ("imagescan-validator-4runs.jsonl", "imagescan-sentry-6runs.jsonl"):
    p = "budget/tests/fixtures/" + fx
    recs = [json.loads(line) for line in open(p)]
    t_now = max(r["t_last"] for r in recs) + 3600
    rep = budget.build_report(conf, t_now, [p])
    u = rep["units"][0]
    plan = budget.build_plan(rep, conf, host=u["host"])
    print(fx, u["host"], "runs", u["invocations"], "proj30", u["proj30"], "verdict", u["verdict"], "plan_to",
          [q["to"] for q in plan], "|", "; ".join(u["reasons"]))'
x "(cd $WT && python3 -I -c '$PROBE')"
check "BASE: both real fixtures FAIL on a 30-day projection >= cap, plan proposes 7616 MiB (7.4 GiB) on the validator" "$([ "$(grep -c 'verdict FAIL .*30-day projection' <<<"$XOUT")" = 2 ] && grep -q 'validator-4runs.*plan_to \[7985954816\]' <<<"$XOUT" && echo 0 || echo 1)"
x "python3 -I -c '$PROBE'"
check "HEAD: both real fixtures WARN (headroom only), no projection, insufficient-history reason, plan 1024 MiB" "$([ "$(grep -c 'proj30 None verdict WARN .*insufficient history: [46] run(s) < PROJ_MIN_RUNS 10: no projection' <<<"$XOUT")" = 2 ] && grep -q 'validator-4runs.*plan_to \[1073741824\]' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 1. RED: fixed tests against BASE budget.py"
x "(cd $WT && python3 -m pytest -q -p no:cacheprovider budget/tests -rf 2>&1 | grep -E '^(FAILED|E  )|passed|failed')"
RED_WANT="test_fit_theil_sen test_flat_with_outlier_stays_flat test_plan_sizing_gate test_proj_min_runs_conf test_real_imagescan_four_runs_no_false_fail test_real_imagescan_sentry_six_runs_no_false_fail"
RED_GOT="$(grep -oE '^FAILED [^ ]+::TestReport::[a-z0-9_]+' <<<"$XOUT" | sed 's/.*:://' | sort | tr '\n' ' ' | sed 's/ $//')"
check "RED on BASE: exactly the 6 new regression tests fail ($RED_GOT)" "$([ "$RED_GOT" = "$RED_WANT" ] && grep -qE '^6 failed, [0-9]+ passed' <<<"$(tail -1 <<<"$XOUT" | sed 's/^ *//')" && echo 0 || echo 1)"

echo; echo "== 2. GREEN: full suite at HEAD"
x "python3 -m pytest -q -p no:cacheprovider budget/tests -rA 2>&1 | grep -E '^(PASSED|FAILED|ERROR)|passed|failed'"
check "GREEN at HEAD: all tests pass, 0 failed" "$(tail -1 <<<"$XOUT" | grep -qE '^ *[0-9]+ passed in' && ! grep -q '^FAILED' <<<"$XOUT" && echo 0 || echo 1)"
for t in $RED_WANT test_twelve_run_growing_projects test_linear_projection_hand_computed; do
  grep -q "^PASSED budget/tests/test_budget.py::TestReport::$t$" <<<"$XOUT"; check "GREEN: $t passed" "$?"
done

echo; echo "== 3. lint"
x "cd budget && ruff --version && ruff check . && ruff format --check budget.py tests/test_budget.py; cd '$REPO'"
check "ruff check + format --check clean" "$XRC"
x "shellcheck --version | sed -n 2p; shellcheck budget/*.sh budget/drill/*.sh && echo shellcheck-clean"
check "shellcheck clean on every budget shell script" "$XRC"

echo; echo "projection-tests done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
