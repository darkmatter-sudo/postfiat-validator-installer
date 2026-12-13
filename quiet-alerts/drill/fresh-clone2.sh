#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq programs and remote commands are single-quoted on purpose
# fresh-clone2: anonymous public clone of this repo at a commit, then every quiet-alerts PART 2 check from the clone
# (task_eceaacec4c23730fae8d227eea2948db step 5):
#   1. pin = origin/main ancestor, clean tree, quiet-alerts/SHA256SUMS verifies and lists every other tracked file
#      of quiet-alerts/
#   2. shellcheck on pft-push, the runners and every migrated shell sender + its suite; ruff on the part-2 python
#   3. raw-ntfy lint RED at the pre-migration commit (PRE, from the same clone) and GREEN at the pin, with counts
#   4. offline suites with counts: quiet-alerts pytest (helper, lint, monitor + integrity call sites, row map),
#      install-monitor, and every add-on suite named in tests/callsite-map.tsv
#   5. live, read-only: installed /usr/local/bin/pft-push == the clone's pft-push.sh on both hosts, pft-integrity PASS
#      on both hosts, both nodes full (sentry state from Prometheus/pft-statewatch, never by exec into a node container)
# Nothing on either host is changed and nothing is sent to any ntfy topic (every suite sends to an outbox file).
#   bash quiet-alerts/drill/fresh-clone2.sh SHA 2>&1 | tee LOG
# REPO_URL overrides the clone source (dry runs against a local commit). The work dir is a new mktemp dir under
# ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
SHA="${1:?usage: fresh-clone2.sh SHA}"
REPO_URL="${REPO_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
PRE=e6a5f89ccb45f27160260eb364fc655d7520f993   # helper committed, no sender migrated yet
PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005
export TZ=UTC
for t in git curl jq python3 ruff shellcheck ssh sha256sum openssl flock; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/tmp"; export TMPDIR="$W/tmp"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
ME="$(id -un)"; HN="$(hostname)"
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"; RME="$(R id -un 2>/dev/null)"; RME="${RME:-$ME}"; [ "$RME" = root ] && RME="$ME"
red() { sed -u -E "s#$HOME#~#g; s#/home/$ME#~#g; s#/home/$RME#~#g; s#\b$ME\b#<user>#g; s#\b$RME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
xs() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; local rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { "$@" || { FAILS=$((FAILS + 1)); echo "!! FAILED: $*" | red; }; }
SH=(quiet-alerts/pft-push.sh quiet-alerts/drill/rollout2.sh quiet-alerts/drill/fresh-clone2.sh
  quiet-alerts/tests/test-install-monitor.sh monitor/postfiat-monitor.sh monitor/install-monitor.sh
  integrity/pft-integrity.sh alertpath/pft-alertpath.sh watchdog/pft-watchdog.sh maint/pft-maint.sh
  authwatch/pft-authwatch.sh valwatch/pft-valwatch.sh upstreamwatch/pft-upstreamwatch.sh vlwatch/pft-vlwatch.sh
  unitguard/pft-unitguard.sh watchdog/test-watchdog.sh maint/test-maint.sh alertpath/tests/test-alertpath.sh
  vlwatch/tests/run-tests.sh authwatch/tests/run-tests.sh digest/tests/test-legacy-guards.sh)

echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | quiet-alerts part 2 fresh-clone verification at $SHA"
echo "tools: $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | $(ruff --version) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}')"
echo "(work dir and TMPDIR: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must xs "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q '$REPO_URL' repo"
cd repo || exit 3
must xs "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must xs "git merge-base --is-ancestor $SHA origin/main && echo 'pin is on origin/main'"
must xs "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. SHA256SUMS (quiet-alerts/)"
must xs "cd quiet-alerts && sha256sum -c --strict SHA256SUMS | tail -n 3 && echo \"\$(wc -l < SHA256SUMS) files verified\""
must xs "cd quiet-alerts && diff <(git ls-files | grep -vx SHA256SUMS | sort) <(awk '{print \$2}' SHA256SUMS | sort) && echo 'SHA256SUMS lists every other tracked file, not itself'"
must xs "sha256sum quiet-alerts/pft-push.sh quiet-alerts/lint_raw_ntfy.py quiet-alerts/script-pushers.md quiet-alerts/tests/callsite-map.tsv"

echo; echo "== 2. lint"
must xs "shellcheck ${SH[*]} && echo 'shellcheck: ${#SH[@]} files OK'"
must xs "ruff check --no-cache quiet-alerts && ruff format --check --no-cache quiet-alerts"
must xs "ruff check --no-cache --config digest/ruff.toml digest && ruff format --check --no-cache --config digest/ruff.toml digest/pft_digest.py digest/tests/test_digest.py"
must xs "(cd valwatch && ruff check --no-cache .) && (cd upstreamwatch && ruff check --no-cache .)"

echo; echo "== 3. raw-ntfy lint: RED at the pre-migration commit $PRE, GREEN at the pin"
must xs "git worktree add -q --detach $W/pre $PRE && git -C $W/pre rev-parse HEAD"
xs "python3 -I quiet-alerts/lint_raw_ntfy.py $W/pre > $W/red; r=\$?; cat $W/red; exit \$r"; r=$?
if [ "$r" -eq 1 ]; then echo "RED ok: exit 1 at $PRE"; else echo "RED FAIL: exit $r (want 1)"; FAILS=$((FAILS + 1)); fi
must xs "tail -n 1 $W/red | grep -x 'RESULT: 11 raw send(s) in 11 file(s)' && echo 'RED count ok: 11 sends in 11 files'"
must xs "python3 -I quiet-alerts/lint_raw_ntfy.py && echo 'GREEN ok: exit 0 at the pin'"
must xs "git worktree remove --force $W/pre"

echo; echo "== 4. offline suites"
must xs "python3 -B -m pytest -q -p no:cacheprovider quiet-alerts/tests </dev/null"
must xs "bash quiet-alerts/tests/test-install-monitor.sh </dev/null"
must xs "bash alertpath/tests/test-alertpath.sh </dev/null | tail -n 25"
must xs "bash watchdog/test-watchdog.sh </dev/null | tail -n 25"
must xs "bash maint/test-maint.sh </dev/null | tail -n 25"
must xs "bash vlwatch/tests/run-tests.sh </dev/null | tail -n 25"
must xs "bash authwatch/tests/run-tests.sh </dev/null | tail -n 25"
must xs "bash digest/tests/test-legacy-guards.sh </dev/null"
must xs "python3 -B -m pytest -q -p no:cacheprovider valwatch/tests/test_valwatch.py </dev/null"
must xs "python3 -B -m pytest -q -p no:cacheprovider upstreamwatch/tests/test_upstreamwatch.py </dev/null"
must xs "python3 -B -m pytest -q -p no:cacheprovider digest/tests/test_digest.py </dev/null"

echo; echo "== 5. live, read-only"
must xs "sha256sum quiet-alerts/pft-push.sh /usr/local/bin/pft-push | awk '{print \$1}' | uniq | wc -l | grep -x 1 && echo 'validator: installed pft-push == clone'"
must xs "[ \"\$(R 'sha256sum /usr/local/bin/pft-push' | awk '{print \$1}')\" = \"\$(sha256sum < quiet-alerts/pft-push.sh | awk '{print \$1}')\" ] && echo 'sentry: installed pft-push == clone'"
must xs "{ sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'; } | tee $W/i; [ \"\$(grep -c 'RESULT: PASS' $W/i)\" = 2 ]"
must xs "curl -s -m 10 -d '{\"method\":\"server_info\"}' $RPC | jq -r '\"validator server_state=\" + .result.info.server_state' | tee $W/v; grep -qx 'validator server_state=full' $W/v"
must xs "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=pft_statewatch_server_state{container=\"postfiatd-sentry\"} == 1' | jq -r '\"sentry server_state=\" + (.data.result[0].metric.state // \"?\")' | tee $W/s; grep -qx 'sentry server_state=full' $W/s"

echo; echo "fresh-clone2 done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
