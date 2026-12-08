#!/usr/bin/env bash
# projfix-fresh-clone: anonymous public clone at PIN for the projection fix (task_bd94f653: PROJ_MIN_RUNS=10 +
# Theil-Sen slope), then: sha256 of budget.py (+ script, tests, fixtures), the files changed since BASE, the full
# budget test suite, ruff, shellcheck, promtool check/test of the unchanged budget rules, and the real 4-run / 6-run
# pft-imagescan fixtures through the PIN's report + plan. Reads and changes nothing on the host.
#   bash budget/drill/projfix-fresh-clone.sh PIN BASE 2>&1 | tee LOG
# The work dir is a new mktemp dir under ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
PIN="${1:?usage: projfix-fresh-clone.sh PIN BASE}"; BASE="${2:?usage: projfix-fresh-clone.sh PIN BASE}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | budget projection-fix fresh clone at $PIN (base $BASE) | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 3
must "git checkout -q $PIN && git rev-parse HEAD && test \"\$(git rev-parse HEAD)\" = \"\$(git rev-parse $PIN^{commit})\""
must "test \"\$(git status --short | wc -l)\" = 0 && echo 'worktree clean'"
echo "== sha256 at the pin"
must "sha256sum budget/budget.py budget/pft-budget.sh budget/tests/test_budget.py budget/tests/fixtures/*.jsonl"
echo "== files changed since the base (outside budget/logs and budget/drill)"
must "git diff --name-status $BASE $PIN | grep -vE '\sbudget/(logs|drill)/'"
echo "== static checks"
must "shellcheck budget/*.sh budget/drill/*.sh && echo shellcheck-clean"
must "cd budget && ruff check . && ruff format --check budget.py tests/test_budget.py"
echo "== test suite"
must "cd budget && TMPDIR=$W timeout 900 python3 -m pytest -q -p no:cacheprovider tests -rA </dev/null 2>&1 | grep -E '^(PASSED|FAILED|ERROR) .*(theil_sen|outlier|sizing_gate|proj_min_runs|real_imagescan|twelve_run|linear_projection)|passed|failed'"
must "cd budget && TMPDIR=$W timeout 900 python3 -m pytest -q -p no:cacheprovider tests </dev/null 2>&1 | tail -n 1 | grep -E '^[0-9]+ passed in'"
echo "== promtool (pinned image already on the host; rules unchanged by the fix)"
must "docker run --rm --network none --entrypoint promtool -v \"\$PWD/alerts\":/w:ro -w /w prom/prometheus:v3.5.0 check rules budget.rules.yml"
must "docker run --rm --network none --entrypoint promtool -v \"\$PWD/alerts\":/w:ro -w /w prom/prometheus:v3.5.0 test rules budget.tests.yml"
echo "== the real pft-imagescan records through the pin's report + plan (default conf: PROJ_MIN_RUNS 10)"
# shellcheck disable=SC2016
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
must "python3 -I -c '$PROBE' | tee $W/probe.txt && test \"\$(grep -c 'proj30 None verdict WARN .*insufficient history' $W/probe.txt)\" = 2"
echo; echo "projfix-fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
