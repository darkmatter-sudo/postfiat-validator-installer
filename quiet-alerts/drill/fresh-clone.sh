#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands and jq programs are single-quoted on purpose
# fresh-clone: anonymous public clone of this repo at a commit, then every quiet-alerts check from the clone
# (task_c8b01e2d863429aa50bc9394b9b963ce step 5):
#   1. pin = origin/main ancestor, clean tree, sha256 of the files the policy depends on
#   2. shellcheck + ruff (check and format --check) on every shell/python file the quiet-alerts work touched;
#      the two promtool test generators reproduce the committed tests files byte for byte
#   3. offline suites: promtool (rules, tests, page set, RED), Alertmanager inhibits (+ RED against the pre-work
#      alertmanager.yml), bridge unit tests + mutants, alertcov --full, pft-digest record (unit, mutants, guards)
#   4. live, read-only: server_state full + pft-integrity PASS on both hosts, pft-digest.timer enabled and the three
#      old digest timers disabled, the running bridge has PAGE_ONLY=1
# Only throwaway containers (--network none, or loopback-only for the inhibit test) run; nothing on either host is
# changed and nothing is sent to any ntfy topic.
#   bash quiet-alerts/drill/fresh-clone.sh SHA 2>&1 | tee LOG
# REPO_URL overrides the clone source (dry runs against a local commit). The work dir is a new mktemp dir under
# ~/.cache, mode 755 (/tmp is noexec here; promtool runs as nobody and must read the clone), removed at the end.
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
REPO_URL="${REPO_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
BASE=94ec991f7d2517f2cdd0554aa499f4196c56af29   # main before the quiet-alerts work
export TZ=UTC
for t in git docker curl jq python3 ruff shellcheck ssh sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"
trap 'rm -rf "$W"' EXIT
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$(hostname)}"
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
xs() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; local rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { "$@" || { FAILS=$((FAILS + 1)); echo "!! FAILED: $*" | red; }; }
SH=(alerts/run-stack.sh alertcov/record.sh authwatch/install.sh digest/install.sh digest/tests/record.sh
  digest/tests/test-legacy-guards.sh quiet-alerts/drill/rollout.sh quiet-alerts/drill/fresh-clone.sh
  quiet-alerts/tests/run-promtool.sh quiet-alerts/tests/test-am-inhibit.sh specdrill/drill/live-run.sh
  upstreamwatch/install.sh valwatch/install.sh)
PY=(alerts/gen_tests.py alerts/mutate_bridge.py alerts/ntfy_bridge.py alerts/test_ntfy_bridge.py
  statewatch/tests/gen_rule_tests.py)

echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | quiet-alerts fresh-clone verification at $SHA"
echo "tools: $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | $(ruff --version) | $(docker --version | cut -d, -f1)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must xs "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q '$REPO_URL' repo"
cd repo || exit 3
must xs "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must xs "git merge-base --is-ancestor $SHA origin/main && echo 'pin is on origin/main'"
must xs "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. files the policy depends on"
must xs "sha256sum quiet-alerts/page-set.txt alerts/alertmanager.yml alerts/ntfy_bridge.py alerts/run-stack.sh digest/pft_digest.py digest/systemd/pft-digest.timer ${SH[*]}"

echo; echo "== 2. lint"
must xs "shellcheck ${SH[*]} && echo 'shellcheck: ${#SH[@]} files OK'"
must xs "ruff check --no-cache ${PY[*]} && ruff format --check --no-cache ${PY[*]}"
must xs "ruff check --no-cache alertcov && ruff format --check --no-cache alertcov"
must xs "ruff check --no-cache --config digest/ruff.toml digest && ruff format --check --no-cache --config digest/ruff.toml digest"
must xs "(cd alerts && python3 -I -B gen_tests.py) | cmp - alerts/tests.yml && echo 'gen_tests.py output == alerts/tests.yml'"
must xs "python3 -I -B statewatch/tests/gen_rule_tests.py | cmp - alerts/statewatch.tests.yml && echo 'gen_rule_tests.py output == alerts/statewatch.tests.yml'"

echo; echo "== 3a. promtool: rules, tests, page set, RED vs $BASE"
must xs "bash quiet-alerts/tests/run-promtool.sh </dev/null"
echo; echo "== 3b. Alertmanager inhibits (throwaway container), then RED: the same cases against $BASE's alertmanager.yml must fail"
must xs "bash quiet-alerts/tests/test-am-inhibit.sh </dev/null"
git show "$BASE:alerts/alertmanager.yml" > "$W/am-base.yml"; chmod 644 "$W/am-base.yml"
xs "AM_CFG=$W/am-base.yml bash quiet-alerts/tests/test-am-inhibit.sh </dev/null"; r=$?
if [ "$r" -eq 1 ]; then echo "RED ok: exit 1 on the pre-work config"; else echo "RED FAIL: exit $r (want 1)"; FAILS=$((FAILS + 1)); fi
echo; echo "== 3c. bridge: unit tests + mutants"
must xs "cd alerts && python3 -I -B -m unittest test_ntfy_bridge </dev/null 2>&1 | tail -n 4"
must xs "cd alerts && python3 -I -B mutate_bridge.py </dev/null"
echo; echo "== 3d. alertcov --full"
must xs "bash alertcov/record.sh fresh-clone --full </dev/null"
echo; echo "== 3e. pft-digest record"
must xs "TMPDIR=$W bash digest/tests/record.sh </dev/null"

echo; echo "== 4. live, read-only"
must xs "curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r '.result.info | \"validator server_state=\\(.server_state)\"' | tee $W/v; grep -q 'server_state=full' $W/v"
must xs "R 'sudo -n docker exec postfiatd-sentry curl -s --max-time 10 http://localhost:5005/ -X POST -H \"Content-Type: application/json\" -d \"{\\\"method\\\":\\\"server_info\\\",\\\"params\\\":[{}]}\"' | jq -r '.result.info | \"sentry server_state=\\(.server_state)\"' | tee $W/s; grep -q 'server_state=full' $W/s"
must xs "{ sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'; } | tee $W/i; [ \"\$(grep -c 'RESULT: PASS' $W/i)\" = 2 ]"
must xs "systemctl is-enabled pft-digest.timer && systemctl is-active pft-digest.timer"
must xs "for u in pft-authwatch-digest pft-valwatch-digest pft-upstreamwatch-digest; do printf '%s.timer: ' \$u; systemctl is-enabled \$u.timer 2>&1 | tr -d '\\n'; echo; done | tee $W/o; ! grep -q ': enabled\$' $W/o"
must xs "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' \$(docker ps -q --filter name=bridge) | grep -x 'PAGE_ONLY=1'"

echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
