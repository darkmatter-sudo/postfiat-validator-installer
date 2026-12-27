#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq programs, PromQL and command lines are single-quoted on purpose
# Recorded fix of the DEAD pft-diskio digest rule on the validator (task_5d7a9a3a). Both hosts have one disk, and it
# holds the nodestore, so the digest write-latency rule for every OTHER disk never has a series and pft-rulecheck
# reported it DEAD (PFTRuleDead, digest). Before this change it shared the name PFTDiskWriteLatencyHigh with the
# nodestore page rule, so `ignore-rule pft-diskio/PFTDiskWriteLatencyHigh` would have hidden the page rule too. It is
# now PFTDiskWriteLatencyHighOther (expression, threshold, hold, labels unchanged) and the validator ignores it.
# Phases (each prints CHECK lines; any FAIL stops at the next gate):
#   0 preflight  read-only: node full, live checkout clean at the base, live rules = base, rulecheck DEAD 1 on idx 1
#   1 offline    shellcheck + bash -n, diskio suite, promtool on all alerts/*.yml, pytest of the alert tooling,
#                rulecheck suite, every diskio mutant, amtool routes, alertcov, runbookcheck, page set, rule identity
#   2 deploy     validator only: fast-forward the live checkout (the live Prometheus bind-mounts its alerts/) to PIN,
#                promtool check in the live image, SIGHUP pft-prometheus (no restart), ignore-rule in
#                /etc/pft-rulecheck.conf, pft-integrity accept, pft-rulecheck run, PFTRuleDead{group=pft-diskio} clears
#   3 end        node still full with the same StartedAt, integrity PASS, no alert newly firing vs the preflight
# The sentry, postfiatd and every threshold are out of scope; postfiatd is never restarted.
#   bash diskio/drill/dead-rule-fix.sh 2>&1 | tee LOG     (from a clean clone at the pushed PIN; agent user, sudo)
#   MODE=preflight bash diskio/drill/dead-rule-fix.sh     (phases 0-1 only; changes nothing on the host)
#   DEV=1 ...                                             (allows an unpushed HEAD; dry runs, not published)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
PIN="$(git rev-parse HEAD)"
BASE=ecff9744a0315952505c7140dd4aff17ff195c28
LIVE="${LIVE:-$HOME/work/postfiat-validator-installer}"
MODE="${MODE:-full}"
TASK=task_5d7a9a3a22ed13bd139193360bd9c052
CONF=/etc/pft-rulecheck.conf
IGN='ignore-rule pft-diskio/PFTDiskWriteLatencyHighOther single disk: the nodestore disk is the only kind="disk" device'
OUT="$REPO/diskio/logs/06-out"
LPROM=http://127.0.0.1:9090
AM_IMAGE="prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c"
ME="$(id -un)"; HN="$(hostname)"
red() { # home only as a path prefix (never inside a repo path), user and host names as words, public IPs
  sed -E -e "s#(^|[ \"'=(:])$HOME/#\1<home>/#g; s#\b$ME\b#<user>#g; s#\b$HN\b#<host>#g" \
    -e "s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" \
    -e '/\b127\.0\.0\.1\b/!s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g'
}
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
gate() { [ "$FAILS" = 0 ] || { echo "RESULT: FAIL - $FAILS check(s) failed, stopping after phase $1"; exit 1; }; }
srv() { sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state; }
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; }
diskio_rows() { sudo -n pft-rulecheck check 2>&1 | awk '$2 ~ /^pft-diskio\// || /^RESULT/'; }
ruledead() { # active PFTRuleDead alerts for the pft-diskio group in the live Prometheus
  curl -fsS "$LPROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname == "PFTRuleDead" and .labels.group == "pft-diskio") | [.labels.rule, .labels.idx, .labels.state, .state] | @tsv'
}
firing() { curl -fsS "$LPROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.state == "firing") | "\(.labels.alertname) \(.labels.host // "-") \(.labels.group // "-")"' | sort -u; }
SCR="$(mktemp -d -p "$HOME/.cache" deadrule.XXXXXX)"
trap 'rm -rf "$SCR"' EXIT

echo "diskio dead-rule fix - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - MODE=$MODE"
echo "recorder HEAD (PIN) $PIN, base $BASE (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
if [ "${DEV:-0}" != 1 ]; then
  [ "$(git ls-remote origin refs/heads/main | cut -f1)" = "$PIN" ] || { echo "HEAD is not origin/main - stopping (DEV=1 for dry runs)"; exit 3; }
fi

echo; echo "== 0. preflight (read-only) $(date -u +%FT%TZ)"
x "srv; started"
check "postfiatd server_state full" "$([ "$(head -1 <<<"$XOUT")" = full ] && echo 0 || echo 1)"
START0="$(started)"
x "git -C '$LIVE' rev-parse HEAD; git -C '$LIVE' status --short | wc -l"
LIVE0="$(head -1 <<<"$XOUT")"
check "live checkout clean at the base or already at PIN" "$( { [ "$LIVE0" = "$BASE" ] || [ "$LIVE0" = "$PIN" ]; } && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "docker inspect pft-prometheus -f '{{range .Mounts}}{{if eq .Destination \"/etc/pft-alerts\"}}{{.Source}}{{end}}{{end}}'"
check "live Prometheus mounts the live checkout's alerts/ at /etc/pft-alerts" "$([ "$XOUT" = "$LIVE/alerts" ] && echo 0 || echo 1)"
x "docker exec pft-prometheus sha256sum /etc/pft-alerts/diskio.rules.yml | cut -c1-64; git show $BASE:alerts/diskio.rules.yml | sha256sum | cut -c1-64; git show $PIN:alerts/diskio.rules.yml | sha256sum | cut -c1-64"
check "mounted diskio.rules.yml = base (or PIN on a re-run)" "$( { [ "$(sed -n 1p <<<"$XOUT")" = "$(sed -n 2p <<<"$XOUT")" ] || [ "$(sed -n 1p <<<"$XOUT")" = "$(sed -n 3p <<<"$XOUT")" ]; } && echo 0 || echo 1)"
x "curl -fsS $LPROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-diskio\") | .rules[] | [.name, (.labels.page // .labels.notify), .health] | @tsv'"
x "diskio_rows"
x "ruledead"
x "grep -n 'PFTDiskWriteLatency' $CONF || echo 'no PFTDiskWriteLatency line'"
x "sudo -n pft-integrity verify | tail -2"
check "pft-integrity PASS before the change" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
FIRING0="$(firing)"
echo "firing before (alertname host group):"; printf '%s\n' "${FIRING0:-none}" | sed 's/^/  /'
gate 0

echo; echo "== 1. offline checks at PIN $(date -u +%FT%TZ)"
MUT="$OUT/mutants"; [ "$MODE" = preflight ] && MUT="$SCR/mutants"
mkdir -p "$MUT"
x "bash -n diskio/drill/dead-rule-fix.sh && bash -n diskio/drill/two-host-drill.sh && bash -n diskio/tests/run-tests.sh && echo bash-n ok"
check "bash -n on the diskio scripts" "$XRC"
x "docker run --rm --network none -v \"\$PWD:/mnt:ro\" -w /mnt koalaman/shellcheck:v0.8.0@sha256:4c4427336d2b4bdb054a1e97396fa2e9ca0c329a1f43f831b99bcaae4ac24fcd -S warning -x -P SCRIPTDIR diskio/drill/dead-rule-fix.sh diskio/drill/two-host-drill.sh diskio/tests/run-tests.sh diskio/pft-diskio.sh diskio/install.sh diskio/fresh-clone.sh && echo shellcheck ok"
check "shellcheck (pinned image) on the diskio scripts" "$XRC"
x "TMPDIR=\$HOME/.cache bash diskio/tests/run-tests.sh 2>&1 | tail -12"
check "diskio offline suite (ruff, pytest, tests file current, promtool check/test rules)" "$([ "$XRC" = 0 ] && grep -qx 'diskio tests: OK' <<<"$XOUT" && echo 0 || echo 1)"
x "bash ci/run-local.sh rules 2>&1 | grep -E '^CHECK|^RESULT'"
check "ci rules: promtool check/test rules on every alerts/*.yml, check config, amtool check-config" "$(grep -qx 'RESULT: fails=0 checks=[0-9]*' <<<"$XOUT" && echo 0 || echo 1)"
x "bash ci/run-local.sh pytest diskio alertstats alertcov runbookcheck quiet-alerts 2>&1 | grep -E '^CHECK|^RESULT'"
check "ci pytest: diskio alertstats alertcov runbookcheck quiet-alerts" "$(grep -qx 'RESULT: fails=0 checks=5' <<<"$XOUT" && echo 0 || echo 1)"
x "cd rulecheck && TMPDIR=\$HOME/.cache bash tests/run-tests.sh 2>&1 | tail -1; cd \"$REPO\""
check "rulecheck suite (ignore-rule parsing, IGNORED state)" "$(grep -qE '^RESULT: [0-9]+ passed, 0 failed' <<<"$XOUT" && echo 0 || echo 1)"
x "TMPDIR=\$HOME/.cache python3 -u diskio/tests/mutants.py \"$MUT\" 2>&1 | cut -c1-240"
check "every diskio mutant killed, controls ok" "$([ "$XRC" = 0 ] && grep -qE '^RESULT: killed=[0-9]+ survived=0 control=ok$' <<<"$XOUT" && echo 0 || echo 1)"
for f in "$MUT"/*.log; do printf '%s\n' "$(red < "$f")" > "$f"; done
amr() { docker run --rm --network none --entrypoint amtool -v "$REPO/alerts:/w:ro" "$AM_IMAGE" config routes test --config.file=/w/alertmanager.yml "$@"; }
x "python3 - <<'EOP'
import yaml
for r in yaml.safe_load(open('alerts/diskio.rules.yml'))['groups'][0]['rules']:
    if r['alert'].startswith('PFTDiskWriteLatency'):
        print(r['alert'], ' '.join(f'{k}={v}' for k, v in r['labels'].items()))
EOP"
x "amr alertname=PFTDiskWriteLatencyHigh severity=critical page=yes host=validator device=sda role=nodestore; amr alertname=PFTDiskWriteLatencyHighOther severity=warning notify=digest host=validator device=dm-0 role=other"
check "amtool: PFTDiskWriteLatencyHigh (its rule labels) -> page, PFTDiskWriteLatencyHighOther -> digest" "$([ "$(printf '%s' "$XOUT" | paste -sd' ')" = 'page digest' ] && echo 0 || echo 1)"
x "grep -nx 'PFTDiskWriteLatency.*' quiet-alerts/page-set.txt"
check "quiet-alerts/page-set.txt holds only the paging PFTDiskWriteLatencyHigh" "$([ "$XOUT" = '17:PFTDiskWriteLatencyHigh' ] && echo 0 || echo 1)"
x "python3 -I alertcov/check_alertcov.py --rows 2>&1 | grep -E '^PFTDiskWriteLatency|open='"
check "alertcov: both write-latency alerts covered, open=0" "$([ "$XRC" = 0 ] && [ "$(grep -c '^PFTDiskWriteLatency' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "python3 -I runbookcheck/check_runbook.py --rows 2>&1 | grep -E '^PFTDiskWriteLatency|open='"
check "runbookcheck: both write-latency alerts resolve to their own README section, open=0" "$([ "$XRC" = 0 ] && [ "$(grep -cP '^PFTDiskWriteLatency.*\tok\tok\tok\tok\tok$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "python3 - $BASE <<'EOP'
import subprocess, sys, yaml
def rules(rev):
    doc = yaml.safe_load(subprocess.run(['git', 'show', rev + ':alerts/diskio.rules.yml'], capture_output=True, text=True, check=True).stdout)
    return [r for g in doc['groups'] for r in g['rules']]
base, pin = rules(sys.argv[1]), rules('HEAD')
print('base names:', ' '.join(r['alert'] for r in base))
print('pin  names:', ' '.join(r['alert'] for r in pin))
same = all(b['expr'] == p['expr'] and b['for'] == p['for'] and b['labels'] == p['labels'] for b, p in zip(base, pin))
print('rules', len(base), len(pin), 'expr/for/labels identical by position:', same)
diff = [(b['alert'], p['alert']) for b, p in zip(base, pin) if b['alert'] != p['alert']]
print('renamed:', diff)
sys.exit(0 if same and len(base) == len(pin) and diff == [('PFTDiskWriteLatencyHigh', 'PFTDiskWriteLatencyHighOther')] else 1)
EOP"
check "rule identity vs base: only idx 1 renamed, every expr/for/labels unchanged" "$XRC"
x "git diff --stat $BASE $PIN -- alerts/ rulecheck/ quiet-alerts/"
gate 1
[ "$MODE" = preflight ] && { echo "MODE=preflight: stopping before any host change"; echo "RESULT: PREFLIGHT fails=$FAILS"; exit 0; }

echo; echo "== 2. deploy to the validator monitoring stack $(date -u +%FT%TZ)"
x "srv; started"
check "postfiatd full before the deploy" "$([ "$(head -1 <<<"$XOUT")" = full ] && echo 0 || echo 1)"
x "git -C '$LIVE' fetch -q origin && git -C '$LIVE' merge --ff-only -q $PIN && git -C '$LIVE' rev-parse HEAD && git -C '$LIVE' status --short | wc -l"
check "live checkout fast-forwarded to PIN, clean" "$([ "$(head -1 <<<"$XOUT")" = "$PIN" ] && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "docker exec pft-prometheus sha256sum /etc/pft-alerts/diskio.rules.yml /etc/pft-alerts/alertstats.rules.yml; sha256sum alerts/diskio.rules.yml alerts/alertstats.rules.yml"
check "mounted rule files = PIN" "$([ "$(awk '{print $1}' <<<"$XOUT" | sed -n 1,2p)" = "$(awk '{print $1}' <<<"$XOUT" | sed -n 3,4p)" ] && echo 0 || echo 1)"
x "docker exec pft-prometheus promtool check rules /etc/pft-alerts/diskio.rules.yml /etc/pft-alerts/alertstats.rules.yml"
check "promtool check rules in the live image" "$XRC"
CT0="$(curl -fsS $LPROM/api/v1/status/runtimeinfo | jq -r .data.lastConfigTime)"
x "docker kill -s HUP pft-prometheus >/dev/null && sleep 8 && curl -fsS $LPROM/api/v1/status/runtimeinfo | jq -r '.data | \"\(.reloadConfigSuccess) \(.lastConfigTime)\"'"
check "SIGHUP reload succeeded (config time moved on from $CT0)" "$([ "$(cut -d' ' -f1 <<<"$XOUT")" = true ] && [ "$(cut -d' ' -f2 <<<"$XOUT")" != "$CT0" ] && echo 0 || echo 1)"
x "curl -fsS $LPROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-diskio\") | .rules[] | [.name, (.labels.page // .labels.notify), .health] | @tsv'"
check "live pft-diskio group: PFTDiskWriteLatencyHigh page + PFTDiskWriteLatencyHighOther digest, 5 rules health ok" "$([ "$(grep -c $'\tok$' <<<"$XOUT")" = 5 ] && grep -qx $'PFTDiskWriteLatencyHigh\tyes\tok' <<<"$XOUT" && grep -qx $'PFTDiskWriteLatencyHighOther\tdigest\tok' <<<"$XOUT" && echo 0 || echo 1)"
x "srv; started"
check "postfiatd full after the reload, StartedAt unchanged" "$([ "$(head -1 <<<"$XOUT")" = full ] && [ "$(sed -n 2p <<<"$XOUT")" = "$START0" ] && echo 0 || echo 1)"
if ! sudo -n grep -qxF "$IGN" "$CONF"; then
  x "sudo -n cp -p $CONF $SCR/rulecheck.conf.before && printf '%s\n' '# pft-diskio: the validator has one disk and it holds the nodestore ($TASK)' '$IGN' | sudo -n tee -a $CONF >/dev/null && sudo -n diff $SCR/rulecheck.conf.before $CONF"
  check "ignore-rule appended to $CONF (diff = the two new lines)" "$([ "$XRC" = 1 ] && [ "$(grep -c '^>' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
else
  echo "ignore-rule already present in $CONF (re-run)"
fi
x "sudo -n grep -n 'PFTDiskWriteLatency' $CONF"
# /etc/pft-rulecheck.conf is not an item of the pft-integrity manifest (bin/unit/compose/... only), so verify stays
# PASS; the accept is still made so accept.log records the change and its reason with the manifest hash
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)'"
check "pft-integrity after the config change: no WARN/FAIL item other than $CONF" "$(grep -E '^(WARN|FAIL)' <<<"$XOUT" | grep -qv 'pft-rulecheck.conf' && echo 1 || echo 0)"
x "sudo -n pft-integrity accept --reason '$TASK: ignore-rule pft-diskio/PFTDiskWriteLatencyHighOther in /etc/pft-rulecheck.conf (single nodestore disk); diskio rules reloaded' | tail -2; sudo -n tail -1 /var/lib/pft-integrity/accept.log | cut -f1,4-"
check "accept.log records the $TASK accept" "$(grep -q "reason=$TASK" <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS after accept" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-rulecheck.service; systemctl show -p Result --value pft-rulecheck.service; diskio_rows"
check "pft-rulecheck: pft-diskio rules LIVE except Other IGNORED; DEAD 0 PARTIAL 0 IGNORED 1" "$(grep -qE '^IGNORED +pft-diskio/PFTDiskWriteLatencyHighOther\b' <<<"$XOUT" && grep -qE 'rules: LIVE [0-9]+ PARTIAL 0 DEAD 0 ERROR 0 IGNORED 1 ' <<<"$XOUT" && echo 0 || echo 1)"
x "grep -h 'pft_rulecheck_rule_dead{.*group=\"pft-diskio\"' /var/lib/pft-exporter/textfile/pft_rulecheck_validator.prom"
check "textfile: no pft-diskio rule_dead 1" "$(grep -qE ' 1$' <<<"$XOUT" && echo 1 || echo 0)"
echo "waiting for PFTRuleDead{group=pft-diskio} to leave the live Prometheus (poll 30 s, <= 12 min)"
for i in $(seq 1 24); do
  P="$(ruledead)"; echo "$(date -u +%T) +$((i * 30 - 30))s: ${P:-none}"
  [ -z "$P" ] && break
  sleep 30
done
x "ruledead; curl -fsS $LPROM/api/v1/query --data-urlencode 'query=pft_rulecheck_rule_dead{group=\"pft-diskio\"} == 1' | jq -r '.data.result | length'"
check "PFTRuleDead for pft-diskio cleared, no rule_dead 1 series left" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
gate 2

echo; echo "== 3. end state $(date -u +%FT%TZ)"
x "srv; started"
check "postfiatd full at the end, StartedAt unchanged (never restarted)" "$([ "$(head -1 <<<"$XOUT")" = full ] && [ "$(sed -n 2p <<<"$XOUT")" = "$START0" ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS at the end" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
# shellcheck disable=SC2034  # read by the eval in x() below
FIRING1="$(firing)"
x "comm -13 <(printf '%s\n' \"\$FIRING0\") <(printf '%s\n' \"\$FIRING1\")"
check "no alert newly firing vs the preflight" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
echo "RESULT: $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
