#!/usr/bin/env bash
# fresh-clone: anonymous public clone of this repo at a commit, then every offline sockwatch check on that clone
# (shellcheck, the shell suite, the ISOLATED_NS + re-sample mutants, the CI pytest entry, promtool check + test + red
# control, uninstcheck, runbookcheck, the rebuild/stack.list coverage test), a red run of the current suite against
# pft-sockwatch.sh at the re-sample base, and a re-grade of the committed transcripts in sockwatch/logs/ (two-host
# run, ISOLATED_NS drill, ownerless re-sample tests + two-host deploy: CHECK lines, final checks, operator topics,
# no unredacted port/address).
# Nothing on the host is read or changed. Ends "CLONE_RESULT fails=N"; exit 0 only if N=0.
#   bash sockwatch/drill/fresh-clone.sh SHA 2>&1 | tee LOG
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red | sed 's/^/    | /'; rc=${PIPESTATUS[0]}; echo "    (exit $rc)"; return "$rc"; }
FAILS=0; N=0
check() { N=$((N + 1)); if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
DOCKER="${DOCKER:-$(command -v docker || echo docker)}" # absolute: run-tests.sh puts a docker stub on PATH
echo "sockwatch fresh-clone verification at $SHA - $(date -u +%FT%TZ)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
x "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
check "anonymous clone" $?
cd repo || exit 3
x "git checkout -q $SHA && git rev-parse HEAD && git status --short | wc -l"
check "checked out $SHA, clean" $?
x "sha256sum sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/pft-sockwatch.allow.example sockwatch/systemd/* sockwatch/drill/*.sh sockwatch/tests/* alerts/sockwatch.rules.yml alerts/sockwatch.tests.yml sockwatch/logs/*.log"

echo "== static + offline suite"
x "shellcheck -x sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/*.sh"
check "shellcheck clean (tool, install.sh, tests, mutants, drills)" $?
x "TMPDIR=$W DOCKER_CLI='$DOCKER' bash sockwatch/tests/run-tests.sh | grep -E '^(==|CHECK FAIL|RESULT)'"
check "sockwatch/tests/run-tests.sh: RESULT fails=0 (incl. promtool check/test + red control)" $?
echo "\$ TMPDIR=\$W bash sockwatch/tests/mutants.sh   (~22 suite runs)"
MUT="$(TMPDIR=$W bash sockwatch/tests/mutants.sh 2>&1)"; echo "    (exit $?)"
printf '%s\n' "$MUT" | red | sed 's/^/    | /'
check "sockwatch/tests/mutants.sh: every mutant (ISOLATED_NS + re-sample) killed, unmodified control passes" "$(grep -qE '^MUTANTS killed=([0-9]+) total=\1 control=ok$' <<<"$(tail -n 1 <<<"$MUT")" && echo 0 || echo 1)"
echo "\$ SW_UNDER_TEST=<pft-sockwatch.sh at 0eaa3a7> SKIP_PROMTOOL=1 bash sockwatch/tests/run-tests.sh   (red: pre-fix code)"
git show 0eaa3a70475d5713b4c73d28235e2cdbc0e6a1a6:sockwatch/pft-sockwatch.sh > "$W/base.sh"
REDOUT="$(TMPDIR=$W SW_UNDER_TEST="$W/base.sh" SKIP_PROMTOOL=1 bash sockwatch/tests/run-tests.sh 2>&1)"; echo "    (exit $?)"
grep -E '^CHECK FAIL|^RESULT' <<<"$REDOUT" | red | sed 's/^/    | /'
check "red: the pre-fix code fails the vanished-ownerless case and nothing before the ownerless section" "$(grep -q '^CHECK FAIL (1) vanished ownerless flow' <<<"$REDOUT" && [ "$(sed '/^== ownerless/,$d' <<<"$REDOUT" | grep -c '^CHECK FAIL')" = 0 ] && echo 0 || echo 1)"
x "TMPDIR=$W SKIP_PROMTOOL=1 python3 -m pytest -q -p no:cacheprovider sockwatch/tests 2>&1 | tail -n 1"
check "CI pytest entry passes" $?
x "python3 -I uninstcheck/check_uninst.py --addon sockwatch | tail -n 1"
check "uninstcheck: every sockwatch artefact REMOVED by --uninstall, open=0" "$(python3 -I uninstcheck/check_uninst.py --addon sockwatch | tail -n 1 | grep -q 'REMOVED=7 .* open=0$' && echo 0 || echo 1)"
x "python3 -I runbookcheck/check_runbook.py 2>&1 | grep -c PFTSockwatch"
check "runbookcheck: no open finding for PFTSockwatchDrift" "$(python3 -I runbookcheck/check_runbook.py 2>&1 | grep -q PFTSockwatch && echo 1 || echo 0)"
x "python3 -u rebuild/tests/test_rebuild.py 2>&1 | grep -E '^RESULT|sockwatch'"
check "rebuild stack.list covers every fleet add-on (incl. sockwatch)" "$(python3 -u rebuild/tests/test_rebuild.py 2>&1 | grep -q '^RESULT: PASS' && echo 0 || echo 1)"

echo "== committed two-host transcripts"
LOGS=(sockwatch/logs/*-two-host.log); F="${LOGS[${#LOGS[@]}-1]}"
echo "final recorded run: $F"
x "grep -E '^two-host-run done|^CHECK FAIL' $F"
check "final run ends PASS fails=0 and has no CHECK FAIL line" "$(grep -q '^two-host-run done .* -> PASS fails=0$' "$F" && ! grep -q '^CHECK FAIL' "$F" && echo 0 || echo 1)"
x "grep -c '^CHECK ok' $F"
for h in sentry validator; do
  check "$h drill: NEW_LISTENER, accept, WIDENED_BIND + NEW + UNEXPECTED_OUTBOUND, GONE_LISTENER, restore, final exit 0" \
    "$(n=$(grep -cE "^CHECK ok   $h: (NEW_LISTENER sw-drill|snapshot accepts|WIDENED_BIND loopback->wildcard|GONE_LISTENER loopback->none|baseline and env sha256 equal|final check exit 0)" "$F"); [ "$n" = 6 ] && echo 0 || echo 1)"
  check "$h drill: metric flips in the textfile and in Prometheus, back to 0" \
    "$(n=$(grep -cE "^CHECK ok   $h: (textfile NEW_LISTENER 1|textfile NEW_LISTENER 1, WIDENED_BIND 1|Prometheus sees|textfile all four classes 0)" "$F"); [ "$n" = 6 ] && echo 0 || echo 1)"
done
check "clean uninstall verified on both hosts + leftover control" "$([ "$(grep -cE '^CHECK ok   (sentry|validator): uninstall --purge exit 0, verify-uninstalled: 0 artefacts left|^CHECK ok   control: verify-uninstalled exits 1' "$F")" = 3 ] && echo 0 || echo 1)"
check "throwaway topic: 6 [DRILL] pushes, port-redacted bodies" "$(grep -q '^CHECK ok   6 \[DRILL\] pushes on the throwaway topic' "$F" && grep -q '^CHECK ok   push bodies: one line per finding (10), drill ports redacted' "$F" && echo 0 || echo 1)"
check "operator topics received nothing; nodes not restarted and full" "$(grep -q '^CHECK ok   operator topics received nothing during the run' "$F" && grep -q '^CHECK ok   AFTER node ids/StartedAt/RestartCount identical' "$F" && grep -q '^CHECK ok   both nodes full after the run' "$F" && echo 0 || echo 1)"
check "pft-integrity PASS on both hosts after the rebaseline" "$(grep -q '^CHECK ok   pft-integrity PASS on both hosts after the rebaseline' "$F" && echo 0 || echo 1)"
echo "== committed ISOLATED_NS drill transcript"
I="sockwatch/logs/06-isolated-ns-drill.log"
x "grep -E '^isolated-ns-drill done|^CHECK FAIL' $I; grep -c '^CHECK ok' $I"
check "ISOLATED_NS drill ends PASS fails=0 and has no CHECK FAIL line" "$(grep -q '^isolated-ns-drill done .* -> PASS fails=0$' "$I" && ! grep -q '^CHECK FAIL' "$I" && echo 0 || echo 1)"
check "pre-fix binary: the isolated container IS reported (false alert reproduced) + control" "$([ "$(grep -cE '^CHECK ok   pre-fix: (the isolated container IS reported|the control is reported too)' "$I")" = 2 ] && echo 0 || echo 1)"
check "deployed with install.sh on both hosts, integrity accept + PASS, baselines kept" "$([ "$(grep -cE '^CHECK ok   (sentry install.sh exit 0|validator install.sh exit 0|sentry pft-integrity accept \+ verify PASS|pft-integrity accept on the validator; verify PASS on both hosts|installed binary = repo bytes|baselines and env files byte-identical to step 0)' "$I")" = 6 ] && echo 0 || echo 1)"
check "isolated container: exit 0, INFO line, metric 1, no alert over 90 s" "$([ "$(grep -cE '^CHECK ok   (check exit 0, RESULT: OK, one INFO line|unit run success; textfile isolated_ns_skipped 1|Prometheus: isolated_ns_skipped 1, findings 0|no PFTSockwatchDrift for the validator over 90 s)' "$I")" = 4 ] && echo 0 || echo 1)"
check "bridge control: NEW_LISTENER, exit 1, PFTSockwatchDrift pending" "$([ "$(grep -cE '^CHECK ok   (NEW_LISTENER ns=sw-ctl-drill none->loopback, exit 1|Prometheus NEW_LISTENER 1; PFTSockwatchDrift host=validator class=NEW_LISTENER pending)' "$I")" = 2 ] && echo 0 || echo 1)"
check "cleanup: exit 0, baseline + env byte-identical, metrics 0, alert gone; nodes not restarted; operator topics quiet" "$([ "$(grep -cE '^CHECK ok   (both containers removed; check exit 0|baseline and env byte-identical to step 0|Prometheus findings 0, skipped 0, PFTSockwatchDrift gone|AFTER node ids/StartedAt/RestartCount identical|operator topics received nothing during the run|pft-integrity PASS on both hosts at the end)' "$I")" = 6 ] && echo 0 || echo 1)"
echo "== committed ownerless re-sample transcripts"
O="sockwatch/logs/08-ownerless-tests.log"; D="sockwatch/logs/09-ownerless-deploy.log"
x "grep -E '^TESTS_RESULT|^CHECK FAIL' $O; grep -c '^CHECK ok' $O; grep -E '^ownerless-deploy done|^CHECK FAIL' $D; grep -c '^CHECK ok' $D"
check "tests transcript ends TESTS_RESULT fails=0, no CHECK FAIL line" "$(grep -q '^TESTS_RESULT fails=0 ' "$O" && ! grep -q '^CHECK FAIL' "$O" && echo 0 || echo 1)"
check "tests transcript: red at the base, green suite, every mutant killed, shellcheck, docdrift, pytest" "$([ "$(grep -cE '^CHECK ok   (red: suite exits 1 against the base|red: \(1\) vanished ownerless flow|green: RESULT fails=0, exit 0|green: every ownerless boundary case ran and passed|mutants: every mutant killed|mutants: 12 re-sample mutants present and killed|shellcheck clean|docdrift: RESULT CLEAN|CI pytest entry passes)' "$O")" = 9 ] && echo 0 || echo 1)"
check "deploy transcript ends PASS fails=0, no CHECK FAIL line" "$(grep -q '^ownerless-deploy done .* -> PASS fails=0$' "$D" && ! grep -q '^CHECK FAIL' "$D" && echo 0 || echo 1)"
check "deploy: install.sh on both hosts, integrity = binary + units only, accept + PASS, baselines kept" "$([ "$(grep -cE '^CHECK ok   (sentry install.sh exit 0|validator install.sh exit 0|sentry integrity: changed items|validator integrity: changed items|sentry pft-integrity accept \+ verify PASS|pft-integrity accept on the validator; verify PASS on both hosts|installed binary = repo bytes|baselines and env files byte-identical to step 0)' "$D")" = 8 ] && echo 0 || echo 1)"
check "deploy: clean scan + metric on both hosts (CLI, unit, textfile, pull, Prometheus), no alert" "$([ "$(grep -cE '^CHECK ok   (validator CLI check: RESULT: OK|sentry CLI check: RESULT: OK|validator unit run: Result=success|sentry unit run: Result=success|validator pull of the sentry textfile|Prometheus: pft_sockwatch_transient_outbound_dropped for both hosts|no PFTSockwatchDrift pending or firing)' "$D")" = 7 ] && echo 0 || echo 1)"
check "deploy: nodes not restarted and full, integrity PASS at the end, operator topics quiet" "$([ "$(grep -cE '^CHECK ok   (AFTER node ids/StartedAt/RestartCount identical|both nodes full after the run|pft-integrity PASS on both hosts at the end|operator topics received nothing during the run)' "$D")" = 4 ] && echo 0 || echo 1)"
x "grep -hoE '([0-9]{1,3}\\.){3}[0-9]{1,3}|<redacted-ip>:[0-9]+|port=[0-9]+' sockwatch/logs/*.log | sort | uniq -c"
# shellcheck disable=SC2143 # capture, not grep -q: under pipefail an early-exit reader SIGPIPEs the producer
check "transcripts: no IPv4 address but 0.0.0.0/loopback 127.0.0.0/8, only :22/:2559 after <redacted-ip>, port= only 22/2559" "$( [ -z "$(grep -hoE '([0-9]{1,3}\.){3}[0-9]{1,3}|<redacted-ip>:[0-9]+|port=[0-9]+' sockwatch/logs/*.log | grep -vE '^((<redacted-ip>:|port=)(22|2559)|0\.0\.0\.0|127(\.[0-9]{1,3}){3})$')" ] && echo 0 || echo 1)"
echo "CLONE_RESULT fails=$FAILS checks=$N ($(date -u +%FT%TZ))"
[ "$FAILS" = 0 ]
