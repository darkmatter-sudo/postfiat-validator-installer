#!/usr/bin/env bash
# pft-metamon: read-only status of the alerting pipeline's self-monitoring (../alerts/metamon.rules.yml).
# Usage: pft-metamon status [--json] | version
#   status   asks the local Prometheus (HTTP GETs only) for the two self-scrape targets, both last config reloads,
#            the Alertmanager discovery count, the pft-metamon rule group (loaded, 10 rules, every rule health ok)
#            and the metamon alerts that are pending or firing.
# Exit: 0 OK | 1 WARN (a metamon alert pending/firing) | 2 FAIL (a target down, a reload failed, no Alertmanager,
#       rule group missing/unhealthy, or Prometheus unreachable) | 3 usage
# Env: PROM (default http://127.0.0.1:9090), EXPECT_RULES (default 10)
set -uo pipefail
VERSION=1.0.0
PROM="${PROM:-http://127.0.0.1:9090}"
EXPECT_RULES="${EXPECT_RULES:-10}"
usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 3; }
for t in curl jq; do command -v "$t" >/dev/null || { echo "pft-metamon: missing tool: $t" >&2; exit 2; }; done

get() { curl -fsS --max-time 10 "$PROM$1"; }
val() { # val PROMQL -> first sample value, or "none"
  get "/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')" | jq -r '.data.result[0].value[1] // "none"'
}

status() {
  local json=0 st=0 reasons=() up_p up_a rp ra disc grp alerts n
  [ "${1:-}" = --json ] && json=1
  if [ $# -gt 1 ] || { [ $# = 1 ] && [ "$1" != --json ]; }; then usage; fi
  if ! get /-/ready >/dev/null 2>&1; then
    reasons+=("prometheus unreachable at $PROM"); st=2
  else
    up_p="$(val 'up{job="pft-prometheus"}')"; up_a="$(val 'up{job="pft-alertmanager"}')"
    rp="$(val 'prometheus_config_last_reload_successful{job="pft-prometheus"}')"
    ra="$(val 'alertmanager_config_last_reload_successful{job="pft-alertmanager"}')"
    disc="$(val 'prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"}')"
    grp="$(get /api/v1/rules | jq -c '[.data.groups[] | select(.name == "pft-metamon")][0]
      | if . == null then {n: 0, bad: [], age: null} else
        {n: (.rules | length), bad: [.rules[] | select(.health != "ok") | .name], last: .lastEvaluation} end')"
    alerts="$(get /api/v1/alerts | jq -c '[.data.alerts[] | select(.labels.alertname | startswith("PFTMetamon"))
      | {alert: .labels.alertname, state: .state, labels: (.labels | del(.alertname))}]')"
    [ "$up_p" = 1 ] || reasons+=("self-scrape pft-prometheus up=$up_p")
    [ "$up_a" = 1 ] || reasons+=("self-scrape pft-alertmanager up=$up_a")
    [ "$rp" = 1 ] || reasons+=("prometheus last reload successful=$rp")
    [ "$ra" = 1 ] || reasons+=("alertmanager last reload successful=$ra")
    [ "$disc" != none ] && [ "${disc%%.*}" -ge 1 ] 2>/dev/null || reasons+=("alertmanagers discovered=$disc")
    n="$(jq -r .n <<<"$grp")"
    [ "$n" = "$EXPECT_RULES" ] || reasons+=("rule group pft-metamon has $n rules (expected $EXPECT_RULES)")
    [ "$(jq -r '.bad | length' <<<"$grp")" = 0 ] || reasons+=("unhealthy metamon rules: $(jq -r '.bad | join(",")' <<<"$grp")")
    [ "${#reasons[@]}" -gt 0 ] && st=2
    if [ "$st" = 0 ] && [ "$(jq length <<<"$alerts")" -gt 0 ]; then
      st=1; reasons+=("$(jq -r 'map("\(.alert) \(.state)") | join(", ")' <<<"$alerts")")
    fi
  fi
  local word; word="$(case $st in 0) echo OK ;; 1) echo WARN ;; *) echo FAIL ;; esac)"
  if [ "$json" = 1 ]; then
    jq -nc --arg s "$word" --argjson rc "$st" --arg up_p "${up_p:-}" --arg up_a "${up_a:-}" --arg rp "${rp:-}" \
      --arg ra "${ra:-}" --arg disc "${disc:-}" --argjson grp "${grp:-null}" --argjson alerts "${alerts:-[]}" \
      '{state: $s, exit: $rc, up: {"pft-prometheus": $up_p, "pft-alertmanager": $up_a},
        reload_ok: {prometheus: $rp, alertmanager: $ra}, alertmanagers_discovered: $disc, rule_group: $grp,
        alerts: $alerts, reasons: $ARGS.positional}' --args "${reasons[@]}"
  else
    echo "pft-metamon $VERSION status: $word"
    if [ -n "${up_p:-}" ]; then
      echo "  self-scrape up: pft-prometheus=$up_p pft-alertmanager=$up_a"
      echo "  last reload successful: prometheus=$rp alertmanager=$ra; alertmanagers discovered: $disc"
      echo "  rule group pft-metamon: $(jq -r '"\(.n) rules, unhealthy: \(.bad | length), last evaluation \(.last // "-")"' <<<"$grp")"
      echo "  metamon alerts pending/firing: $(jq -r 'if length == 0 then "none" else map("\(.alert)[\(.state)]") | join(" ") end' <<<"$alerts")"
    fi
    local r; for r in "${reasons[@]}"; do echo "  reason: $r"; done
  fi
  return "$st"
}

case "${1:-}" in
  status) shift; status "$@" ;;
  version) echo "pft-metamon $VERSION" ;;
  *) usage ;;
esac
