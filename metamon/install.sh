#!/usr/bin/env bash
# Install/uninstall metamon on the host that runs ../alerts (the validator).
#   sudo ./install.sh              install /usr/local/bin/pft-metamon, SIGHUP pft-prometheus, then verify: reload
#                                  successful, both self-scrape targets up, rule group pft-metamon loaded (10 rules)
#   sudo ./install.sh --uninstall  remove /usr/local/bin/pft-metamon. The scrape jobs and the rules file are part of
#                                  ../alerts (git): delete the `metamon.rules.yml` rule_files line and the
#                                  pft-prometheus / pft-alertmanager jobs from ../alerts/prometheus.yml, then
#                                  `sudo docker kill -s HUP pft-prometheus` (README "Uninstall").
# Needs: the checkout's alerts/prometheus.yml with both metamon jobs + the rules line (refuses otherwise), a running
# pft-prometheus container that mounts THIS checkout's alerts/ (run-stack.sh up), curl, jq.
# Afterwards: `sudo pft-integrity accept --reason ...` (new /usr/local/bin file), pft-fleet skew.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ALERTS="$(cd "$HERE/../alerts" && pwd)"
BIN=/usr/local/bin/pft-metamon
PROM="${PROM:-http://127.0.0.1:9090}"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root (sudo)"
for t in curl jq docker install; do command -v "$t" >/dev/null || die "missing tool: $t"; done

if [ "${1:-}" = --uninstall ]; then
  rm -f "$BIN"
  log "removed $BIN; to stop scraping/alerting, remove the metamon lines from $ALERTS/prometheus.yml and HUP pft-prometheus"
  exit 0
fi
[ $# = 0 ] || die "usage: install.sh [--uninstall]"

grep -q '^  - /etc/pft-alerts/metamon.rules.yml' "$ALERTS/prometheus.yml" || die "prometheus.yml lacks the metamon.rules.yml line"
[ "$(grep -cE '^  - job_name: pft-(prometheus|alertmanager)$' "$ALERTS/prometheus.yml")" = 2 ] \
  || die "prometheus.yml lacks the pft-prometheus / pft-alertmanager scrape jobs"
src="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/pft-alerts"}}{{.Source}}{{end}}{{end}}' pft-prometheus)" \
  || die "pft-prometheus container not found"
[ "$(readlink -f "$src")" = "$ALERTS" ] || die "pft-prometheus mounts $src, not this checkout's $ALERTS"

# Same bytes already installed (e.g. by pft-fleet sync, which accepts them into pft-integrity): leave the file and its
# mtime alone, else pft-integrity WARNs "changed mtime" on an identical binary.
if cmp -s "$HERE/pft-metamon.sh" "$BIN" && [ "$(stat -c %a "$BIN")" = 755 ]; then
  log "$BIN already current ($("$BIN" version)), not rewritten"
else
  install -m 0755 "$HERE/pft-metamon.sh" "$BIN"
  log "installed $BIN ($("$BIN" version))"
fi
before="$(curl -fsS --max-time 10 "$PROM/api/v1/status/runtimeinfo" | jq -r .data.lastConfigTime)"
docker kill -s HUP pft-prometheus >/dev/null
log "SIGHUP sent to pft-prometheus (last config time before: $before)"
for _ in $(seq 1 30); do
  info="$(curl -fsS --max-time 10 "$PROM/api/v1/status/runtimeinfo")" || info='{}'
  [ "$(jq -r .data.lastConfigTime <<<"$info")" != "$before" ] && break
  sleep 2
done
[ "$(jq -r .data.reloadConfigSuccess <<<"$info")" = true ] || die "Prometheus reload failed (reloadConfigSuccess false; previous config still active)"
log "reload successful (last config time now: $(jq -r .data.lastConfigTime <<<"$info"))"
for _ in $(seq 1 12); do
  n="$(curl -fsS --max-time 10 "$PROM/api/v1/query" --data-urlencode 'query=sum(up{job=~"pft-prometheus|pft-alertmanager"})' \
    | jq -r '.data.result[0].value[1] // 0')"
  [ "$n" = 2 ] && break
  sleep 5
done
[ "$n" = 2 ] || die "self-scrape targets not both up after 60 s (sum(up) = $n)"
log "both self-scrape targets up"
rc=0; "$BIN" status || rc=$?
[ "$rc" -le 1 ] || die "pft-metamon status FAIL after install"
log "metamon installed"
