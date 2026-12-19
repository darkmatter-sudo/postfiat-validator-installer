#!/usr/bin/env bash
# Start/stop a loopback-only Prometheus + Alertmanager (+ webhook->ntfy bridge) for a Post Fiat node.
#
# Usage: run-stack.sh up|down|status|check|bridge
#   up      validate configs with promtool/amtool, start 3 containers, verify loopback-only listeners
#   down    stop and remove the containers (Prometheus data volume is kept)
#   status  container state, target health, active alerts
#   check   promtool check rules + promtool test rules + amtool check-config only
#   bridge  recreate only pft-alert-bridge (new NTFY_ENV_FILE); Prometheus + Alertmanager keep running
#
# Env:
#   DOCKER          docker command (default "docker"; e.g. DOCKER="sudo docker")
#   NTFY_ENV_FILE   optional file containing NTFY_URL=https://ntfy.sh/<topic>, mode 600, owned by an
#                   unprivileged user; it is mounted read-only into the bridge (which runs as that user),
#                   so the topic never appears in `docker inspect`. Without it the bridge only logs.
#   EXPORTER        exporter address to preflight (default 127.0.0.1:9877)
#   EXPORTER_CHECK  1 (default) = refuse to start without the exporter; 0 = skip (a canary stack on a host
#                   without the exporter, ../monupgrade/drill/canary.sh: its scrape targets stay down)
#   SLO_DIR         folder with *.rules.yml mounted at /etc/pft-slo (default ../slo; empty = none)
#   NTFYAUDIT_CONTEXT_FILE  host/login names for the bridge's redactor (../ntfyaudit; default
#                   /etc/pft-ntfyaudit/context.json, mounted read-only when present; absent = pattern classes only)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SLO_DIR="${SLO_DIR-$HERE/../slo}"
[ -n "$SLO_DIR" ] && [ -d "$SLO_DIR" ] && SLO_DIR="$(readlink -f "$SLO_DIR")" || SLO_DIR=""
read -r -a DOCKER <<< "${DOCKER:-docker}"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.5.0}"
AM_IMAGE="${AM_IMAGE:-prom/alertmanager:v0.28.1}"
PY_IMAGE="${PY_IMAGE:-python:3.12-alpine}"
EXPORTER="${EXPORTER:-127.0.0.1:9877}"
PORTS="9090 9093 9094 9095"
NTFYAUDIT_CONTEXT_FILE="${NTFYAUDIT_CONTEXT_FILE:-/etc/pft-ntfyaudit/context.json}"

slo_mount=()
[ -n "$SLO_DIR" ] && slo_mount=(-v "$SLO_DIR:/etc/pft-slo:ro")
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

check() {
  log "promtool check rules"
  "${DOCKER[@]}" run --rm -v "$HERE:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules postfiat.rules.yml divergence.rules.yml logship.rules.yml resources.rules.yml alertpath.rules.yml timesync.rules.yml statewatch.rules.yml vulnscan.rules.yml fleet.rules.yml rulecheck.rules.yml sshcrypto.rules.yml authwatch.rules.yml privesc.rules.yml feewatch.rules.yml mounts.rules.yml cluster.rules.yml
  log "promtool test rules"
  "${DOCKER[@]}" run --rm -v "$HERE:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules tests.yml divergence.tests.yml logship.tests.yml resources.tests.yml alertpath.tests.yml timesync.tests.yml statewatch.tests.yml vulnscan.tests.yml fleet.tests.yml rulecheck.tests.yml sshcrypto.tests.yml authwatch.tests.yml privesc.tests.yml feewatch.tests.yml mounts.tests.yml cluster.tests.yml
  log "promtool check config (prometheus.yml${SLO_DIR:+ + slo rules at /etc/pft-slo})"
  "${DOCKER[@]}" run --rm -v "$HERE:/etc/pft-alerts:ro" "${slo_mount[@]}" --entrypoint promtool "$PROM_IMAGE" \
    check config /etc/pft-alerts/prometheus.yml
  log "amtool check-config"
  "${DOCKER[@]}" run --rm -v "$HERE:/w:ro" --entrypoint amtool "$AM_IMAGE" check-config /w/alertmanager.yml
}

preflight() {
  command -v "${DOCKER[-1]}" >/dev/null || die "docker not found"
  "${DOCKER[@]}" info >/dev/null 2>&1 || die "cannot talk to docker (try DOCKER=\"sudo docker\")"
  command -v ss >/dev/null || die "ss (iproute2) not found"
  # capture first: with pipefail, `curl | grep -q` fails (curl exit 23) once /metrics outgrows the pipe buffer
  local m
  [ "${EXPORTER_CHECK:-1}" = 0 ] && log "exporter preflight skipped (EXPORTER_CHECK=0)" ||
  { m="$(curl -fsS --max-time 5 "http://$EXPORTER/metrics")" && grep -q '^pft_up ' <<<"$m"; } \
    || die "exporter not answering on $EXPORTER (install ../exporter first)"
  if [ -n "${NTFY_ENV_FILE:-}" ]; then
    [ -r "$NTFY_ENV_FILE" ] || die "NTFY_ENV_FILE $NTFY_ENV_FILE not readable"
    grep -q '^NTFY_URL=https://' "$NTFY_ENV_FILE" || die "NTFY_ENV_FILE must contain NTFY_URL=https://..."
    [ "$(stat -c %u "$NTFY_ENV_FILE")" != 0 ] || die "NTFY_ENV_FILE must be owned by an unprivileged user (bridge runs as the owner)"
    [ "$(stat -c %a "$NTFY_ENV_FILE")" = 600 ] || [ "$(stat -c %a "$NTFY_ENV_FILE")" = 400 ] \
      || die "NTFY_ENV_FILE must be mode 600 or 400"
  fi
}

# Fail if anything listens on our ports on a non-loopback address.
verify_loopback() {
  local p bad=0 lines
  for p in $PORTS; do
    lines="$(ss -Htln "sport = :$p" || true)"
    [ -z "$lines" ] && continue
    printf '%s\n' "$lines" | awk -v p="$p" '{print "  listen :" p " -> " $4}'
    if printf '%s\n' "$lines" | awk '{print $4}' | grep -qvE '^(127\.0\.0\.1|\[::1\]):'; then
      log "NON-LOOPBACK listener on port $p"; bad=1
    fi
  done
  [ "$bad" -eq 0 ] || die "a stack port is exposed beyond loopback; run '$0 down'"
  log "all stack listeners are loopback-only"
}

start_bridge() {
  local ntfy_args=(--user 65534:65534)
  local ntfy_state=off
  if [ -n "${NTFY_ENV_FILE:-}" ]; then
    # mount the file instead of --env-file: env vars are readable by anyone who can run `docker inspect`
    ntfy_args=(--user "$(stat -c %u:%g "$NTFY_ENV_FILE")" -e NTFY_URL_FILE=/run/secrets/ntfy.env
      -v "$(readlink -f "$NTFY_ENV_FILE"):/run/secrets/ntfy.env:ro")
    ntfy_state=on
  fi
  # the ntfyaudit redactor sits next to the bridge in the container; without it every field is withheld (fail closed)
  [ -f "$HERE/../ntfyaudit/redact_ntfyaudit.py" ] || die "missing $HERE/../ntfyaudit/redact_ntfyaudit.py (bridge redactor)"
  local redact_args=(-v "$(readlink -f "$HERE/../ntfyaudit/redact_ntfyaudit.py"):/app/redact_ntfyaudit.py:ro")
  [ ! -f "$NTFYAUDIT_CONTEXT_FILE" ] ||
    redact_args+=(-v "$(readlink -f "$NTFYAUDIT_CONTEXT_FILE"):/etc/pft-ntfyaudit/context.json:ro")
  log "starting pft-alert-bridge (ntfy: $ntfy_state, redactor context: $([ -f "$NTFYAUDIT_CONTEXT_FILE" ] && echo on || echo patterns-only))"
  "${DOCKER[@]}" run -d --name pft-alert-bridge --restart unless-stopped --network host --read-only \
    --security-opt no-new-privileges --cap-drop ALL "${ntfy_args[@]}" -e PAGE_ONLY="${PAGE_ONLY:-1}" \
    -v "$HERE/ntfy_bridge.py:/app/ntfy_bridge.py:ro" "${redact_args[@]}" "$PY_IMAGE" python3 -u /app/ntfy_bridge.py >/dev/null
}

# Recreate ONLY the bridge (e.g. to point it at a throwaway topic for a drill and back). Prometheus and
# Alertmanager keep running, so silences, alert state and `for:` timers survive; Alertmanager retries the webhook
# while the bridge is down (~2 s).
bridge() {
  preflight
  "${DOCKER[@]}" rm -f pft-alert-bridge >/dev/null 2>&1 || true
  start_bridge
  local i
  for i in $(seq 1 10); do
    ss -Htln "sport = :9095" | grep -q . && { log "pft-alert-bridge listening"; return 0; }
    sleep 1
  done
  die "pft-alert-bridge not listening on :9095 after ${i}s"
}

up() {
  preflight
  check
  down quiet
  start_bridge
  log "starting pft-alertmanager"
  "${DOCKER[@]}" run -d --name pft-alertmanager --restart unless-stopped --network host \
    --security-opt no-new-privileges --cap-drop ALL -v "$HERE/alertmanager.yml:/etc/pft-alerts/alertmanager.yml:ro" \
    "$AM_IMAGE" --config.file=/etc/pft-alerts/alertmanager.yml --web.listen-address=127.0.0.1:9093 \
    --cluster.listen-address= --storage.path=/alertmanager >/dev/null
  log "starting pft-prometheus"
  "${DOCKER[@]}" run -d --name pft-prometheus --restart unless-stopped --network host \
    --security-opt no-new-privileges --cap-drop ALL -v "$HERE:/etc/pft-alerts:ro" "${slo_mount[@]}" \
    -v pft-prometheus-data:/prometheus \
    "$PROM_IMAGE" --config.file=/etc/pft-alerts/prometheus.yml --web.listen-address=127.0.0.1:9090 \
    --storage.tsdb.path=/prometheus --storage.tsdb.retention.time=15d >/dev/null
  local i ready=0
  for i in $(seq 1 30); do
    if curl -fsS --max-time 2 http://127.0.0.1:9090/-/ready >/dev/null 2>&1 \
      && curl -fsS --max-time 2 http://127.0.0.1:9093/-/ready >/dev/null 2>&1; then
      ready=1; break
    fi
    sleep 2
  done
  [ "$ready" -eq 1 ] || die "Prometheus/Alertmanager not ready after $((i * 2))s"
  verify_loopback
  status
}

down() {
  local c
  for c in pft-prometheus pft-alertmanager pft-alert-bridge; do
    "${DOCKER[@]}" rm -f "$c" >/dev/null 2>&1 && [ "${1:-}" != quiet ] && log "removed $c"
  done
  return 0
}

status() {
  "${DOCKER[@]}" ps --filter name=pft-prometheus --filter name=pft-alertmanager --filter name=pft-alert-bridge \
    --format '  {{.Names}}  {{.Status}}  {{.Image}}'
  log "scrape targets:"
  curl -fsS http://127.0.0.1:9090/api/v1/targets \
    | jq -r '.data.activeTargets[] | "  \(.labels.job) \(.scrapeUrl) health=\(.health)"'
  log "Prometheus alerts (pending/firing):"
  curl -fsS http://127.0.0.1:9090/api/v1/alerts \
    | jq -r '.data.alerts[] | "  \(.labels.alertname) state=\(.state) since=\(.activeAt)"'
  log "Alertmanager alerts:"
  curl -fsS http://127.0.0.1:9093/api/v2/alerts \
    | jq -r '.[] | "  \(.labels.alertname) state=\(.status.state) startsAt=\(.startsAt)"'
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  status) status ;;
  check) check ;;
  bridge) bridge ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
