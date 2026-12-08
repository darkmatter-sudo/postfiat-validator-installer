#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# fresh-clone: anonymous public clone of this repo at a commit, then (task_5ace595b192009a2185fa407e54dbc2d)
#   1. sha256 of the code files at the pin = the copies hashed in the recorded run (log 01 header) and the copies
#      installed on both hosts; `git diff --stat` from the run's HEAD to the pin touches no code except the runner fix
#   2. the offline suite from the clone (shellcheck + ruff + pytest with the fake docker + promtool), then the
#      negative controls by name with -rp so each PASSED line is visible
#   3. the run-01 false FAIL, found -> fixed: the old and the fixed dry-run presence expression graded on the
#      recorded `docker ps -a` output of log 01 (old = 1 although every copy is listed, fixed = 0)
#   4. live AFTER, read-only on both hosts: check exit 0, the retired copy absent and the kept copies present, sentry
#      volumes and live mounts = log 01, server_state, PFTRollbackCopies loaded + inactive, no PFTRollback* alert in
#      Alertmanager, integrity PASS, and every operator topic empty for the run-01 window (anonymous ntfy read-back).
# Changes nothing on either host (list/check/inspect/verify only).
#   bash rollbackgc/drill/fresh-clone.sh SHA 2>&1 | tee LOG
# REPO_URL overrides the clone source (dry runs against a local commit). The work dir is a new mktemp dir under
# ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
REPO_URL="${REPO_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
trap 'rm -rf "$W" "$OPS"' EXIT
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$(hostname)}"
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
LOG01=rollbackgc/logs/task_5ace-01-install-retire.log
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | rollbackgc fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $REPO_URL repo"
cd repo || exit 3
must "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must "test \"\$(git rev-parse origin/main)\" = $SHA && echo 'origin/main == pin'"
must "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. code at the pin = the recorded run's copies = the installed copies on both hosts"
RUNHEAD="$(sed -n '1s/.*repo HEAD \([0-9a-f]\{40\}\) .*/\1/p' "$LOG01")"
echo "recorded run 01 ran at repo HEAD $RUNHEAD (log 01 line 1)"
must "git cat-file -t $RUNHEAD && git merge-base --is-ancestor $RUNHEAD $SHA && echo 'run HEAD is an ancestor of the pin'"
must "git diff --stat $RUNHEAD $SHA -- rollbackgc alerts fleet prometheus.yml"
CODE="rollbackgc/pft-rollbackgc.sh rollbackgc/pft_rollbackgc.py rollbackgc/install.sh rollbackgc/systemd/pft-rollbackgc-collect.service rollbackgc/systemd/pft-rollbackgc-collect.timer rollbackgc/systemd/pft-rollbackgc-pull@.service rollbackgc/systemd/pft-rollbackgc-pull@.timer alerts/rollbackgc.rules.yml alerts/rollbackgc.tests.yml"
must "sha256sum $CODE"
for f in $CODE; do
  must "h=\$(sha256sum $f | cut -c1-64); grep -nE \"^  \$h  $f\$\" $LOG01"
done
inst() { # installed copy vs the clone: LOCALPATH CLONEFILE
  local a b c; a="$(sha256sum < "$2" | cut -c1-64)"
  b="$(sudo -n sha256sum "$1" | cut -c1-64)"; c="$(R "sudo -n sha256sum $1" | cut -c1-64)"
  echo "$2 clone=$a validator=$b sentry=$c"; [ "$a" = "$b" ] && [ "$a" = "$c" ]
}
must "inst /usr/local/bin/pft-rollbackgc rollbackgc/pft-rollbackgc.sh"
must "inst /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py rollbackgc/pft_rollbackgc.py"
must "inst /etc/systemd/system/pft-rollbackgc-collect.service rollbackgc/systemd/pft-rollbackgc-collect.service"
must "inst /etc/systemd/system/pft-rollbackgc-collect.timer rollbackgc/systemd/pft-rollbackgc-collect.timer"

echo; echo "== 2. offline suite from the clone, then the negative controls by name"
must "TMPDIR=$W bash rollbackgc/tests/run-tests.sh </dev/null 2>&1 | tail -n 4"
must "cd rollbackgc && TMPDIR=$W python3 -m pytest -q -p no:cacheprovider -rp -k 'control or forbidden or rm_call or exact_name or dry_run' tests/ </dev/null 2>&1 | grep -E '^PASSED|^FAILED|passed|failed'"
must "grep -nE 'def test_control_|assert .*(REFUSE|reason|FAIL|exit)' rollbackgc/tests/test_rollbackgc.py | sed -n '1,60p'"
must "shellcheck rollbackgc/drill/install-run.sh rollbackgc/drill/fresh-clone.sh && echo 'shellcheck runner + fresh-clone: OK'"

echo; echo "== 3. run 01's only FAIL (log 01 'CHECK FAIL dry run changed nothing'), found -> fixed in 1a50ad7"
must "grep -n 'CHECK FAIL' $LOG01"
PS="\$ R 'sudo -n docker ps -a --format \"{{.Names}}\" | sort'"
n="$(grep -nxF "$PS" "$LOG01" | head -n 1 | cut -d: -f1)"
XOUT="$(sed -n "$((n + 1)),\$p" "$LOG01" | sed '/^  (exit /q' | sed '$d' | sed 's/^  //')"
ELIG="$(sed -n 's/^eligible on the sentry: //p' "$LOG01")"; KEPT="$(sed -n 's/^kept on the sentry: //p' "$LOG01")"
echo "log 01 line $n: the recorded dry-run 'docker ps -a' output ($(wc -l <<<"$XOUT") names):"; printf '%s\n' "$XOUT" | sed 's/^/  /'
echo "eligible (log 01): $ELIG"; echo "kept (log 01): $KEPT"
old() { (set -o pipefail; for c in $ELIG $KEPT; do grep -qx "$c" <<<"$XOUT" || echo missing; done | grep -c missing | grep -qx 0 && echo 0 || echo 1); }
new() { r=0; for c in $ELIG $KEPT; do grep -qx "$c" <<<"$XOUT" || r=1; done; echo $r; }
must "git show 1a50ad7 -- rollbackgc/drill/install-run.sh | grep -E '^[-+]check'"
must "grep -cF 'r=0; for c in \$ELIG \$KEPT; do grep -qx \"\$c\" <<<\"\$XOUT\" || r=1; done; echo \$r' rollbackgc/drill/install-run.sh"
must "o=\$(old); f=\$(new); echo \"old expression -> \$o (1 = the false FAIL), fixed expression -> \$f\"; [ \"\$o\" = 1 ] && [ \"\$f\" = 0 ]"
must "XOUT=\$(grep -v 'presc-20261202T061355Z' <<<\"\$XOUT\"); f=\$(new); echo \"control: one copy missing -> fixed expression \$f (must be 1)\"; [ \"\$f\" = 1 ]"

echo; echo "== 4. live AFTER on both hosts (read-only)"
must "sudo -n pft-rollbackgc check"
must "R 'sudo -n pft-rollbackgc check'"
must "R 'sudo -n docker ps -a --format \"{{.Names}} {{.Status}}\" | sort'"
must "names=\$(R 'sudo -n docker ps -a --format \"{{.Names}}\"'); ! grep -qx postfiatd-sentry-presc-20261202T061355Z <<<\"\$names\" && echo 'retired copy absent'"
must "names=\$(R 'sudo -n docker ps -a --format \"{{.Names}}\"'); r=0; for c in $KEPT; do grep -qx \"\$c\" <<<\"\$names\" || r=1; done; [ \$r = 0 ] && echo 'every kept copy present: $KEPT'"
m='{{.Id}} {{range .Mounts}}{{.Type}}:{{if eq .Type "volume"}}{{.Name}}{{else}}{{.Source}}{{end}}->{{.Destination}} {{end}}'
must "v=\"sentry volumes: \$(R 'sudo -n docker volume ls -q | sort | wc -l') sha256 \$(R 'sudo -n docker volume ls -q | sort | sha256sum | cut -c1-16')\"; echo \"\$v\"; grep -nF \"  \$v (\" $LOG01"
live_now() { # HOST: live container id + mounts (validator local, sentry over ssh; the format is %q-quoted for ssh)
  if [ "$1" = validator ]; then sudo -n docker inspect -f "$m" postfiatd; else R "sudo -n docker inspect -f $(printf %q "$m") postfiatd-sentry"; fi | cut -c1-12,65-
}
live_cmp() { # HOST: live id + mount set now vs the BEFORE line of log 01, compared as sorted sets (Mounts order varies)
  local now ref n; now="$(live_now "$1")"; n="$(grep -n "^  $1 live: " "$LOG01" | head -n 1 | cut -d: -f1)"
  ref="$(sed -n "${n}s/^  $1 live: //p" "$LOG01")"
  echo "$1 live now: $now"; echo "log 01 line $n (BEFORE): $ref"
  [ -n "$now" ] && [ "$(tr ' ' '\n' <<<"$now" | grep -v '^$' | sort)" = "$(tr ' ' '\n' <<<"$ref" | grep -v '^$' | sort)" ] && echo "$1: same container id and mount set as BEFORE"
}
must "live_cmp validator"
must "live_cmp sentry"
must "a=\$(sudo -n docker exec postfiatd curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r .result.info.server_state); b=\$(R \"sudo -n docker exec postfiatd-sentry curl -s -m 10 -d '{\\\"method\\\":\\\"server_info\\\"}' http://127.0.0.1:5005 | jq -r .result.info.server_state\"); echo \"validator \$a sentry \$b\"; [ \"\$a\" = full ] && [ \"\$b\" = full ]"
must "curl -s http://127.0.0.1:9090/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-rollbackgc\") | .rules[] | \"\\(.name) health=\\(.health) state=\\(.state) last=\\(.lastEvaluation[0:19])Z\"' | tee /dev/stderr | grep -qx 'PFTRollbackCopies health=ok state=inactive last=.*'"
must "curl -s 'http://127.0.0.1:9090/api/v1/query' --data-urlencode 'query={__name__=~\"pft_rollbackgc_(up|copies|eligible_copies|unsafe_copies|referenced_copies)\"}' | jq -r '.data.result[] | \"\\(.metric.host) \\(.metric.__name__) \\(.value[1])\"' | sort"
must "n=\$(curl -s 'http://127.0.0.1:9093/api/v2/alerts?silenced=true&inhibited=true' | jq '[.[] | select(.labels.alertname | test(\"Rollback\"))] | length'); echo \"Alertmanager PFTRollback* alerts (incl. silenced): \$n\"; [ \"\$n\" = 0 ]"
must "sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'"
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
must "[ $i -ge 1 ] && [ $OPN = 0 ] && echo 'operator topics: $i read, 0 with messages in the run-01 window'"

echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
