#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# fresh-clone: anonymous public clone of this repo at a commit, then (task_b1dab922ce9625736f9aa2d2098c4828)
#   1. sha256 of the code files at the pin = the copies hashed in the recorded install (log 01 step 0) and the
#      copies installed on both hosts
#   2. the offline suite from the clone (shellcheck + ruff + pytest + promtool + digest-list sync), then the
#      negative controls by name with -rp so each PASSED line is visible
#   3. live, read-only on both hosts: `pft-dockerdisk report`, both textfiles, Prometheus series for host=validator
#      and host=sentry, the 5 rules loaded + ok, the node containers still the ones of log 01 (same id, StartedAt,
#      RestartCount 0: no restart since), integrity PASS, and every operator topic empty for the run-01 window.
# Changes nothing on either host (report/inspect/verify/query only; no docker exec into a node container).
#   bash dockerdisk/drill/fresh-clone.sh SHA 2>&1 | tee LOG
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
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
x() { printf '$'; printf ' %q' "$@" | red; echo; ( "$@" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
xs() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { "$@" || FAILS=$((FAILS + 1)); }
LOG01=dockerdisk/logs/task_b1da-01-install.log
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | dockerdisk fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must x env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$REPO_URL" repo
cd repo || exit 3
must xs "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must xs "git merge-base --is-ancestor $SHA origin/main && echo 'pin is on origin/main'"
must xs "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. code at the pin = the recorded install's copies = the installed copies on both hosts"
RUNHEAD="$(grep -m1 -o 'repo HEAD [0-9a-f]\{40\}' "$LOG01" | cut -d' ' -f3)"
echo "recorded install 01 ran at repo HEAD ${RUNHEAD:-<not found>} (log 01 header)"
must xs "[ -n '$RUNHEAD' ] && git cat-file -t $RUNHEAD && git merge-base --is-ancestor $RUNHEAD $SHA && echo 'run HEAD is an ancestor of the pin'"
must xs "git diff --name-status $RUNHEAD $SHA"
must xs "[ -z \"\$(git diff --name-only $RUNHEAD $SHA -- dockerdisk alerts fleet rulecheck | grep -vE '^dockerdisk/(logs/|drill/fresh-clone\.sh$|EVIDENCE\.md$|README\.md$)')\" ] && echo 'no code/rule/manifest change between the run HEAD and the pin (only logs, fresh-clone.sh, EVIDENCE.md, README.md)'"
CODE="dockerdisk/pft-dockerdisk.sh dockerdisk/pft_dockerdisk.py dockerdisk/install.sh dockerdisk/drill/install-run.sh dockerdisk/systemd/pft-dockerdisk-collect.service dockerdisk/systemd/pft-dockerdisk-collect.timer dockerdisk/systemd/pft-dockerdisk-pull@.service dockerdisk/systemd/pft-dockerdisk-pull@.timer alerts/dockerdisk.rules.yml alerts/dockerdisk.tests.yml alerts/alertstats.rules.yml fleet/manifest.tsv"
# shellcheck disable=SC2086 # CODE is a fixed list of repo paths without spaces
sha256sum $CODE > "$W/sums"; cat "$W/sums"
for f in $CODE; do
  must xs "h=\$(sha256sum $f | cut -c1-64); grep -nE \"^  \$h  $f\$\" $LOG01"
done
inst() { # installed copy vs the clone: INSTALLPATH CLONEFILE [validator-only]
  local a b c; a="$(sha256sum < "$2" | cut -c1-64)"
  b="$(sudo -n sha256sum "$1" | cut -c1-64)"
  if [ "${3:-}" = validator-only ]; then echo "$2 clone=$a validator=$b"; [ "$a" = "$b" ]; return; fi
  c="$(R "sudo -n sha256sum $1" | cut -c1-64)"
  echo "$2 clone=$a validator=$b sentry=$c"; [ "$a" = "$b" ] && [ "$a" = "$c" ]
}
must xs "inst /usr/local/bin/pft-dockerdisk dockerdisk/pft-dockerdisk.sh"
must xs "inst /usr/local/lib/pft-dockerdisk/pft_dockerdisk.py dockerdisk/pft_dockerdisk.py"
must xs "inst /etc/systemd/system/pft-dockerdisk-collect.service dockerdisk/systemd/pft-dockerdisk-collect.service"
must xs "inst /etc/systemd/system/pft-dockerdisk-collect.timer dockerdisk/systemd/pft-dockerdisk-collect.timer"
must xs "inst /etc/systemd/system/pft-dockerdisk-pull@.service dockerdisk/systemd/pft-dockerdisk-pull@.service validator-only"
must xs "inst /etc/systemd/system/pft-dockerdisk-pull@.timer dockerdisk/systemd/pft-dockerdisk-pull@.timer validator-only"

echo; echo "== 2. offline suite from the clone, then the negative controls by name"
must xs "TMPDIR=$W bash dockerdisk/tests/run-tests.sh </dev/null 2>&1 | tail -n 12"
must xs "cd dockerdisk && TMPDIR=$W python3 -m pytest -q -p no:cacheprovider -rp -k 'nc' tests/ </dev/null 2>&1 | grep -E '^PASSED|^FAILED|passed|failed'"
must xs "shellcheck dockerdisk/drill/install-run.sh dockerdisk/drill/fresh-clone.sh && echo 'shellcheck runner + fresh-clone: OK'"
must xs "python3 -I alertcov/check_alertcov.py 2>&1 | grep -E 'dockerdisk|^SUMMARY|^open='; python3 -I alertcov/check_alertcov.py >/dev/null 2>&1"

echo; echo "== 3. live, read-only, both hosts"
must xs "sudo -n pft-dockerdisk report"
must xs "R 'sudo -n pft-dockerdisk report'"
must xs "grep -E '^pft_dockerdisk_(up|reclaimable_bytes|volumes|node_volume_bytes|report_timestamp_seconds)\\{' /var/lib/pft-exporter/textfile/pft_dockerdisk_validator.prom"
must xs "R \"grep -E '^pft_dockerdisk_(up|reclaimable_bytes|volumes|node_volume_bytes|report_timestamp_seconds)\\\\{' /var/lib/pft-exporter/textfile/pft_dockerdisk_sentry.prom\""
must xs "curl -s $PROM/api/v1/query --data-urlencode 'query={__name__=~\"pft_dockerdisk_(up|reclaimable_bytes|volumes|node_volume_bytes)\"}' | jq -r '.data.result[] | \"\\(.metric.host) \\(.metric.__name__){\\(.metric | del(.__name__, .host, .job, .instance) | to_entries | map(\"\\(.key)=\\(.value)\") | join(\",\"))} \\(.value[1])\"' | sort | tee $W/series; [ \"\$(grep -cE '^(validator|sentry) pft_dockerdisk_up\\{\\} 1\$' $W/series)\" = 2 ]"
must xs "curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-dockerdisk\") | .rules[] | \"\\(.name) health=\\(.health) state=\\(.state)\"' | tee $W/rules; [ \"\$(grep -c 'health=ok' $W/rules)\" = 5 ]"
NF='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
node_cmp() { # HOST CONTAINER: the node container now vs log 01's BEFORE line (no restart, same container since)
  local now ref
  if [ "$1" = validator ]; then now="$(sudo -n docker inspect -f "$NF" "$2" | cut -c1-12,65-)"
  else now="$(R "sudo -n docker inspect -f $(printf %q "$NF") $2" | cut -c1-12,65-)"; fi
  ref="$(grep -m1 "^  $1 node: " "$LOG01" | sed "s/^  $1 node: //")"
  echo "$1 now:              $now"; echo "$1 log 01 (BEFORE): $ref"
  [ -n "$now" ] && [ "$now" = "$ref" ] && echo "$1: same container, same StartedAt, no restart since the install"
}
must xs "node_cmp validator postfiatd"
must xs "node_cmp sentry postfiatd-sentry"
must xs "sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
S="$(date -u -d "$(sed -n '1s/.* - \(20[0-9-]*T[0-9:]*Z\) - .*/\1/p' "$LOG01")" +%s)"
E="$(date -u -d "$(sed -n 's/^install-run done \(20[0-9-]*T[0-9:]*Z\):.*/\1/p' "$LOG01")" +%s)"
echo "run-01 window from log 01: $(date -u -d @"$S" +%FT%TZ) .. $(date -u -d @"$E" +%FT%TZ); operator topics: $(wc -l < "$OPS") (not printed)"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$S" | jq -c "select(.event == \"message\" and .time <= $E)" | wc -l)"
  echo "  operator #$i topic: $n message(s) in the run-01 window"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
must xs "[ $i -ge 1 ] && [ $OPN = 0 ] && echo 'operator topics: $i read, 0 with messages in the run-01 window'"

echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
