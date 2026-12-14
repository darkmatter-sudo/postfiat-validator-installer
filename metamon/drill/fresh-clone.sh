#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# fresh-clone: anonymous public clone of this repo at a commit, then (task_41d42bb9f77937d0ef43a879d4ea132e)
#   1. the pin vs the recorded runs: drill log 01 and live-install log 03 ran at ancestors of the pin with no
#      change since to the code each one exercised; sha256 of every code file at the pin = the copies hashed in
#      log 03 step 0
#      = the installed CLI and the rules/config files the live Prometheus and Alertmanager have loaded
#   2. the offline suite from the clone (shellcheck + ruff + pytest + promtool check/test + 25 red-control mutants),
#      a shellcheck pass over both runners and this script, pft-pubscan over metamon/ + the rule files, alertcov open=0
#   3. live, read-only: up{job=pft-prometheus|pft-alertmanager} == 1, rule group pft-metamon 10 rules health=ok and
#      inactive, per-alert amtool route tests in the live Alertmanager, pft-metamon status, integrity PASS on both
#      hosts, pft-fleet skew exit 0, and every operator topic empty for the log-03 install window.
# Changes nothing on either host (query/inspect/verify only; no docker exec into a node container).
#   bash metamon/drill/fresh-clone.sh SHA 2>&1 | tee LOG
# REPO_URL overrides the clone source (dry runs against a local commit). The work dir is a new mktemp dir under
# ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
REPO_URL="${REPO_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
export TZ=UTC
PROM=http://127.0.0.1:9090
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
trap 'rm -rf "$W" "$OPS"' EXIT
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$(hostname)}"
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
x() { printf '$'; printf ' %q' "$@" | red; echo; ( "$@" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
xs() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { "$@" || FAILS=$((FAILS + 1)); }
LOG01=metamon/logs/01-drill.log
LOG03=metamon/logs/03-install.log
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | metamon fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must x env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$REPO_URL" repo
cd repo || exit 3
must xs "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must xs "git merge-base --is-ancestor $SHA origin/main && echo 'pin is on origin/main'"
must xs "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. the pin vs the recorded runs and the live copies"
must xs "grep -nE 'repo HEAD|^metamon drill done|^EXIT ' $LOG01; grep -nE 'repo HEAD|^install-run done' $LOG03"
# what each recorded run exercised: the drill = rules/tests/alertmanager.yml/bridge + the drill code; the install = all
DRILLPATHS="metamon/drill/drill.sh metamon/drill/httprec.py alerts quiet-alerts"
CODEDIRS="metamon/pft-metamon.sh metamon/install.sh metamon/drill/drill.sh metamon/drill/httprec.py metamon/drill/install-run.sh metamon/tests alerts fleet quiet-alerts"
for L in $LOG01 $LOG03; do
  RUNHEAD="$(grep -m1 -o 'repo HEAD [0-9a-f]\{40\}' "$L" | cut -d' ' -f3)"
  P="$CODEDIRS"; [ "$L" = "$LOG01" ] && P="$DRILLPATHS"
  echo "$L ran at repo HEAD ${RUNHEAD:-<not found>}"
  must xs "[ -n '$RUNHEAD' ] && git cat-file -t $RUNHEAD && git merge-base --is-ancestor $RUNHEAD $SHA && echo 'run HEAD is an ancestor of the pin'"
  must xs "git diff --name-status $RUNHEAD $SHA"
  must xs "[ -z \"\$(git diff --name-only $RUNHEAD $SHA -- $P)\" ] && echo 'no change to $P between this run HEAD and the pin'"
done
CODE="metamon/pft-metamon.sh metamon/install.sh metamon/drill/install-run.sh alerts/metamon.rules.yml alerts/metamon.tests.yml alerts/prometheus.yml alerts/alertmanager.yml quiet-alerts/page-set.txt fleet/manifest.tsv"
# shellcheck disable=SC2086 # CODE is a fixed list of repo paths without spaces
sha256sum $CODE > "$W/sums"; cat "$W/sums"
for f in $CODE; do
  must xs "h=\$(sha256sum $f | cut -c1-64); grep -nE \"^  \$h  $f\$\" $LOG03"
done
must xs "a=\$(sha256sum < metamon/pft-metamon.sh | cut -c1-64); b=\$(sudo -n sha256sum /usr/local/bin/pft-metamon | cut -c1-64); echo \"metamon/pft-metamon.sh clone=\$a installed=\$b\"; [ \"\$a\" = \"\$b\" ]"
live_cmp() { # CONTAINER CLONEFILE: the file the live container has mounted at /etc/pft-alerts/<name> vs the clone
  local pid a b; pid="$(sudo -n docker inspect -f '{{.State.Pid}}' "$1")"
  a="$(sha256sum < "$2" | cut -c1-64)"; b="$(sudo -n sha256sum "/proc/$pid/root/etc/pft-alerts/$(basename "$2")" | cut -c1-64)"
  echo "$2 clone=$a $1=$b"; [ -n "$b" ] && [ "$a" = "$b" ]
}
must xs "live_cmp pft-prometheus alerts/metamon.rules.yml"
must xs "live_cmp pft-prometheus alerts/prometheus.yml"
must xs "live_cmp pft-alertmanager alerts/alertmanager.yml"

echo; echo "== 2. offline suite from the clone"
must xs "TMPDIR=$W bash metamon/tests/run-tests.sh </dev/null 2>&1 | grep -vE '^ *$'"
must xs "shellcheck metamon/drill/install-run.sh metamon/drill/fresh-clone.sh && echo 'shellcheck runners + fresh-clone: OK'"
must xs "pubscan/pft-pubscan --summary files metamon alerts/metamon.rules.yml alerts/metamon.tests.yml"
must xs "timeout 900 python3 -I alertcov/check_alertcov.py --rows > $W/cov 2>&1; grep -E 'Metamon|^SUMMARY|^open=' $W/cov; [ \"\$(grep -c '^PFTMetamon' $W/cov)\" = 10 ] && grep -q '^open=0 ' $W/cov"

echo; echo "== 3. live, read-only"
must xs "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=up{job=~\"pft-prometheus|pft-alertmanager\"}' | jq -r '.data.result[] | \"up{job=\\\"\\(.metric.job)\\\",instance=\\\"\\(.metric.instance)\\\"} \\(.value[1])\"' | sort | tee $W/up; [ \"\$(grep -c ' 1\$' $W/up)\" = 2 ]"
must xs "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-metamon\") | .rules[] | \"\\(.name) state=\\(.state) health=\\(.health)\"' | tee $W/rules; [ \"\$(grep -c 'state=inactive health=ok\$' $W/rules)\" = 10 ]"
RT=0
for a in PFTMetamonTargetDown PFTMetamonRuleEvalFailures PFTMetamonPrometheusReloadFailed PFTMetamonAlertmanagerReloadFailed PFTMetamonNotificationsDropped PFTMetamonNotificationErrors PFTMetamonNoAlertmanager PFTMetamonTSDBFailures PFTMetamonAlertmanagerNotifyFailing; do
  xs "r=\$(sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml alertname=$a severity=warning); echo \"$a -> \$r\"; [ \"\$r\" = digest ]" || RT=$((RT + 1))
done
xs "r=\$(sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml alertname=PFTMetamonAlertmanagerNotifyFailingPersistent severity=critical page=yes integration=webhook); echo \"PFTMetamonAlertmanagerNotifyFailingPersistent page=yes -> \$r\"; [ \"\$r\" = page ]" || RT=$((RT + 1))
must xs "[ $RT = 0 ] && echo 'routes: 9 digest-only alerts -> digest, the persistent notify failure -> page'"
must xs "pft-metamon status"
must xs "sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'; [ \"\$( (sudo -n pft-integrity verify; R 'sudo -n pft-integrity verify') | grep -c 'RESULT: PASS')\" = 2 ]"
must xs "sudo -n pft-fleet skew | grep -E 'metamon|SUMMARY'; sudo -n pft-fleet skew >/dev/null"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
S="$(date -u -d "$(sed -n '1s/.* - \(20[0-9-]*T[0-9:]*Z\) - .*/\1/p' "$LOG03")" +%s)"
E="$(date -u -d "$(sed -n 's/^install-run done \(20[0-9-]*T[0-9:]*Z\):.*/\1/p' "$LOG03")" +%s)"
echo "log-03 install window: $(date -u -d @"$S" +%FT%TZ) .. $(date -u -d @"$E" +%FT%TZ); operator topics: $(wc -l < "$OPS") (not printed)"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$S" | jq -c "select(.event == \"message\" and .time <= $E)" | wc -l)"
  echo "  operator #$i topic: $n message(s) in the log-03 window"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
must xs "[ $i -ge 1 ] && [ $OPN = 0 ] && echo 'operator topics: $i read, 0 with messages in the log-03 window'"

echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
