#!/usr/bin/env bash
# task_04e3 final-state transcript: read-only. postfiatd IDs/StartedAt, collectors, integrity/privesc both hosts,
# and attribution of the one operator-topic message seen during the live install (16:17:50Z).
set -uo pipefail
export TZ=UTC
PROM=http://127.0.0.1:9090
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
red() { sed -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#\b127\.0\.0\.1\b#@LOOP@#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#@LOOP@#127.0.0.1#g"; }
x() { printf '$ %s\n' "$*" | red; ( eval "$*" ) 2>&1 | red | sed 's/^/  /'; rc=${PIPESTATUS[0]}; echo "  (exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
ids() { sudo -n docker inspect -f '{{.Id}} {{.State.StartedAt}} restarts={{.RestartCount}}' postfiatd | sed 's/^/validator /'; R "sudo -n docker inspect -f '{{.Id}} {{.State.StartedAt}} restarts={{.RestartCount}}' postfiatd-sentry" | sed 's/^/sentry /'; }
echo "roundwatch final state - $(date -u +%FT%TZ) - $(lsb_release -ds)"
echo "== postfiatd containers (install log 01 lines 358-359: d658ad69... 2026-11-24T16:08:15.907959686Z / 923fcdc3... 2026-11-27T07:25:34.425256078Z)"
must "ids"
must "ids | awk '{print \$1, \$2, \$3}' | cmp - <(printf '%s\n' 'validator d658ad69a7a8af86db3ed05635909c0dd32c1da85d15bd6cd6e1b8b13c453267 2026-11-24T16:08:15.907959686Z' 'sentry 923fcdc30430224fde8fb159bcdd1f4b925b6a5067761cfc1010e9839148db6e 2026-11-27T07:25:34.425256078Z') && echo 'IDs + StartedAt unchanged (both hosts)'"
echo "== collectors"
must "systemctl is-active pft-roundwatch@postfiatd.service pft-roundwatch-pull@postfiatd-sentry.timer; R 'systemctl is-active pft-roundwatch@postfiatd-sentry.service'"
must "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=pft_roundwatch_up' | jq -r '.data.result[] | \"\\(.metric.container) up \\(.value[1])\"' | sort"
echo "== pft-integrity / pft-privesc"
must "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
must "sudo -n pft-privesc audit | tail -1; R 'sudo -n pft-privesc audit | tail -1'"
echo "== attribution of the install run's operator-topic message (log 01 line 371-372): statewatch rule, not roundwatch"
x "sed -n '31,37p' alerts/statewatch.rules.yml"
must "for t in 2026-11-29T13:05:00Z 2026-11-29T16:20:00Z; do curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=max_over_time(ALERTS{alertname=\"PFTNodeBriefFullExit\",alertstate=\"firing\"}[10m])' --data-urlencode time=\$(date -u -d \$t +%s) | jq -r --arg t \$t '.data.result[] | \"\\(\$t) firing in the 10 min before: \\(.metric.alertname) container=\\(.metric.container) \\(.value[1])\"'; done"
must "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=increase(pft_statewatch_full_exits_total[7d])' | jq -r '.data.result[] | \"full exits 7d \\(.metric.container): \\(.value[1])\"'"
must "curl -s -m 10 $PROM/api/v1/query_range --data-urlencode 'query=pft_roundwatch_seconds_since_last_ledger{container=\"postfiatd\"}' --data-urlencode start=\$(date -u -d 2026-11-29T16:10:00Z +%s) --data-urlencode end=\$(date -u -d 2026-11-29T16:20:00Z +%s) --data-urlencode step=15 | jq -r '[.data.result[].values[][1] | tonumber] | \"roundwatch validator 16:10-16:20Z: max seconds since last ledger \\(max)\"'"
echo "RESULT: $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
