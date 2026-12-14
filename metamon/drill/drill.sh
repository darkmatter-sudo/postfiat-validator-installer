#!/usr/bin/env bash
# shellcheck disable=SC1091  # /etc/os-release is read for the log header only
# metamon throwaway-container drill (task_41d42bb9f77937d0ef43a879d4ea132e). Proves, with REAL failures in a
# throwaway Prometheus + Alertmanager, that the metamon rules fire, route and resolve as designed, while the live
# stack and the operator's ntfy topics are untouched.
#
# Stack: one --network none namespace container (loopback only, no published ports, no route out) that every other
# drill container joins, so the REAL ../../alerts/alertmanager.yml (webhooks on 127.0.0.1:9095/9096) and the REAL
# pft-prometheus / pft-alertmanager scrape jobs from ../../alerts/prometheus.yml work unchanged inside it:
#   Prometheus  same image as live; rule_files = the real metamon.rules.yml + alertpath.rules.yml (its watchdog drives
#               a webhook every minute) + a drill-only fault group; scrape_configs = the two real metamon jobs
#   Alertmanager same image as live, the real alertmanager.yml
#   bridge      the real ../../alerts/ntfy_bridge.py, PAGE_ONLY=1, NTFY_URL = the fake ntfy below
#   fake ntfy   httprec.py ntfy on 127.0.0.1:8080, one JSON line per message (the "phone")
#   sink        httprec.py sink on 127.0.0.1:9096, started only in phase 5 (until then the alertpath webhook fails)
# Phases:
#   0 preflight + BEFORE snapshot (live container StartedAt, host listeners, docker volumes/containers)
#   1 start; both self-scrapes up, Alertmanager discovered, reload OK, 3 rule groups loaded, nothing published
#   2 REAL rule evaluation failure (drill-fault: many-to-many match on up) -> PFTMetamonRuleEvalFailures FIRING,
#     Alertmanager receiver = digest (never pushed)
#   3 fix the fault rule + SIGHUP -> reload OK, failures stop -> RESOLVED
#   4 REAL Alertmanager notification failure (alertpath webhook -> nothing on :9096) -> PFTMetamonAlertmanagerNotifyFailing
#     FIRING (digest), then after the 1 h hold PFTMetamonAlertmanagerNotifyFailingPersistent FIRING (receiver page)
#     -> the bridge pushes exactly one [FIRING] to the fake ntfy
#   5 start the sink -> failures stop -> both RESOLVED, the bridge pushes exactly one [RESOLVED]
#   6 fake-ntfy audit (only the page alert ever reached the "phone"), ALERTS timeline
#   7 teardown; AFTER snapshot = BEFORE; live stack untouched; operator ntfy topics read back: 0 messages
# Usage: bash metamon/drill/drill.sh 2>&1 | tee LOG     (any checkout; changes nothing outside the drill containers)
# Env (rehearsals only, both force RESULT FAIL and say so; the recorded drill sets neither):
#   STOP_AFTER=3          phases 0-3 + 7 only
#   REHEARSAL_PAGE_HOLD=D mounts a COPY of metamon.rules.yml whose page rule holds D instead of 1h (grader rehearsal)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
ID="$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
NS="mmd-ns-$ID"; P="mmd-prom-$ID"; A="mmd-am-$ID"; B="mmd-bridge-$ID"; N="mmd-ntfy-$ID"; S="mmd-sink-$ID"
PROM_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-prometheus 2>/dev/null || echo prom/prometheus:v3.16.0)"
AM_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-alertmanager 2>/dev/null || echo prom/alertmanager:v0.35.0)"
PY_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-alert-bridge 2>/dev/null || echo python:3.12-alpine)"
ME="$(id -un)"; HN="$(hostname)"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
T0="$(date -u +%s)"
el() { local s=$(( $(date -u +%s) - T0 )); printf '+%dm%02ds' $((s / 60)) $((s % 60)); }
mkdir -p "$HOME/.cache"
W="$(mktemp -d -p "$HOME/.cache" metamon-drill-XXXXXX)"; chmod 755 "$W"
mkdir -m 755 "$W/conf"; mkdir -m 777 "$W/out"   # Prometheus/Alertmanager run as nobody; out/ is written by the fake ntfy
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
teardown() {
  local c
  for c in "$S" "$N" "$B" "$A" "$P" "$NS"; do docker rm -fv "$c" >/dev/null 2>&1 || true; done
}
trap 'teardown; rm -rf "$W" "$OPS"' EXIT
q() { # q PATH: GET http://127.0.0.1:PORT/PATH from inside the drill namespace (busybox wget in the namespace container)
  docker exec "$NS" wget -qO- -T 10 "http://127.0.0.1:$1"
}
pq() { # pq PROMQL -> "labels value" lines from the drill Prometheus
  docker exec "$NS" wget -qO- -T 10 "http://127.0.0.1:9090/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')" \
    | jq -r '.data.result[] | "\(.metric | del(.__name__) | to_entries | map("\(.key)=\(.value)") | join(",")) \(.value[1])"'
}
alerts() { # firing/pending metamon alerts in the drill Prometheus: "NAME STATE labels"
  q 9090/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | startswith("PFTMetamon"))
    | "\(.labels.alertname) \(.state) \(.labels | del(.alertname) | to_entries | map("\(.key)=\(.value)") | join(","))"' | sort
}
am_alerts() { # alerts held by the drill Alertmanager with their receivers
  q 9093/api/v2/alerts | jq -r '.[] | select(.labels.alertname | startswith("PFTMetamon"))
    | "\(.labels.alertname) \(.status.state) receivers=\([.receivers[].name] | join(","))"' | sort
}
wait_for() { # wait_for DESC TIMEOUT_SEC CMD... : polls every 15 s until CMD succeeds; one line per poll
  local desc="$1" to="$2" s; shift 2; s="$(date -u +%s)"
  while :; do
    if "$@" >/dev/null 2>&1; then echo "  $(el) $desc: yes after $(( $(date -u +%s) - s ))s"; return 0; fi
    [ $(( $(date -u +%s) - s )) -ge "$to" ] && { echo "  $(el) $desc: TIMEOUT after ${to}s"; return 1; }
    sleep 15
  done
}
state_is() { alerts | grep -q "^$1 $2 "; }
gone() { ! alerts | grep -q "^$1 "; }
ntfy_count() { if [ -f "$W/out/ntfy.jsonl" ]; then grep -c . "$W/out/ntfy.jsonl"; else echo 0; fi; }
ntfy_has() { [ -f "$W/out/ntfy.jsonl" ] && jq -r .title "$W/out/ntfy.jsonl" | grep -q "$1"; }
live_snap() {
  docker inspect -f '{{.Name}} {{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}}' pft-prometheus pft-alertmanager pft-alert-bridge | cut -c1-14,66-
  echo "host listeners: $(ss -Htln | awk '{print $4}' | sort -u | tr '\n' ' ' | sha256sum | cut -c1-16) ($(ss -Htln | awk '{print $4}' | sort -u | wc -l))"
  echo "docker volumes: $(docker volume ls -q | sort | sha256sum | cut -c1-16) ($(docker volume ls -q | wc -l))"
  echo "docker containers (not mmd-*): $(docker ps -a --format '{{.Names}}' | grep -v '^mmd-' | sort | sha256sum | cut -c1-16)"
  echo "live Prometheus reload: $(curl -s -m 5 http://127.0.0.1:9090/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess)"
}
fault_rules() { # $1 = bad|good
  local e='vector(1) * on() group_left() up'
  [ "$1" = good ] && e='vector(1)'
  printf 'groups:\n  - name: drill-fault\n    rules:\n      - record: drill:fault\n        expr: %s\n' "$e" > "$W/conf/fault.rules.yml"
  chmod 644 "$W/conf/fault.rules.yml"
}

echo "metamon drill $ID - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
echo "images: prometheus $PROM_IMAGE | alertmanager $AM_IMAGE | python $PY_IMAGE (= the live stack's images)"

echo; echo "== 0. preflight + BEFORE snapshot (read-only)"
x "sha256sum alerts/metamon.rules.yml alerts/metamon.tests.yml alerts/alertpath.rules.yml alerts/alertmanager.yml alerts/prometheus.yml alerts/ntfy_bridge.py metamon/drill/drill.sh metamon/drill/httprec.py"
x "docker run --rm --network none -v \"$REPO/alerts:/w:ro\" -w /w --entrypoint promtool $PROM_IMAGE test rules metamon.tests.yml"
check "promtool test rules metamon.tests.yml (drill's image)" "$XRC"
x "docker image inspect -f '{{.Id}}' $PROM_IMAGE $AM_IMAGE $PY_IMAGE | cut -c1-19"
check "all three images present locally (nothing pulled)" "$XRC"
x "docker ps -a --format '{{.Names}}' | grep -c '^mmd-' || true"
check "no leftover mmd-* drill containers" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back at the end: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "live_snap"
BEFORE="$XOUT"
check "live stack answers (reload true) before the drill" "$(grep -q 'live Prometheus reload: true' <<<"$XOUT" && echo 0 || echo 1)"
python3 -I - "$REPO/alerts/prometheus.yml" "$W/conf/prometheus.yml" <<'PY'
import sys, yaml
src = yaml.safe_load(open(sys.argv[1]))
jobs = [j for j in src["scrape_configs"] if j["job_name"] in ("pft-prometheus", "pft-alertmanager")]
assert len(jobs) == 2, "the real prometheus.yml must define both metamon scrape jobs"
cfg = {"global": src["global"], "alerting": src["alerting"], "scrape_configs": jobs,
       "rule_files": ["/etc/pft-alerts/metamon.rules.yml", "/etc/pft-alerts/alertpath.rules.yml", "/drill/fault.rules.yml"]}
yaml.safe_dump(cfg, open(sys.argv[2], "w"), sort_keys=False, width=200)
print("drill prometheus.yml: global/alerting/2 scrape jobs copied verbatim from alerts/prometheus.yml; rule_files:",
      ", ".join(cfg["rule_files"]))
PY
check "drill prometheus.yml generated from the real one" "$?"
chmod 644 "$W/conf/prometheus.yml"; cp metamon/drill/httprec.py "$W/conf/"; chmod 644 "$W/conf/httprec.py"
fault_rules bad
x "cat \$W/conf/fault.rules.yml"
RULES_MOUNT=()
if [ -n "${REHEARSAL_PAGE_HOLD:-}" ]; then
  sed "/alert: PFTMetamonAlertmanagerNotifyFailingPersistent/,/for: 1h/s/for: 1h/for: $REHEARSAL_PAGE_HOLD/" alerts/metamon.rules.yml > "$W/conf/metamon.rules.yml"
  chmod 644 "$W/conf/metamon.rules.yml"
  RULES_MOUNT=(-v "$W/conf/metamon.rules.yml:/etc/pft-alerts/metamon.rules.yml:ro")
  echo "REHEARSAL: page rule hold 1h -> $REHEARSAL_PAGE_HOLD in a rules COPY (diff below); this run is NOT evidence and ends FAIL"
  diff alerts/metamon.rules.yml "$W/conf/metamon.rules.yml" | sed 's/^/  /'
  REHEARSAL=1
fi
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any container starts"; echo "RESULT: FAIL fails=$FAILS"; exit 3; }

echo; echo "== 1. start the throwaway stack in one --network none namespace (no published ports)"
J=(--network "container:$NS" --security-opt no-new-privileges --cap-drop ALL)
x "docker run -d --name $NS --network none --security-opt no-new-privileges --cap-drop ALL $PY_IMAGE sleep 14400 | cut -c1-12"
x "docker run -d --name $N ${J[*]} --user $(id -u):$(id -g) -v \$W/conf/httprec.py:/app/httprec.py:ro -v \$W/out:/out $PY_IMAGE python3 -u /app/httprec.py ntfy 8080 /out/ntfy.jsonl | cut -c1-12"
x "docker run -d --name $B ${J[*]} --read-only --user 65534:65534 -e PAGE_ONLY=1 -e NTFY_URL=http://127.0.0.1:8080/mmd-$ID -v \"$REPO/alerts/ntfy_bridge.py:/app/ntfy_bridge.py:ro\" $PY_IMAGE python3 -u /app/ntfy_bridge.py | cut -c1-12"
x "docker run -d --name $A ${J[*]} -v \"$REPO/alerts/alertmanager.yml:/etc/pft-alerts/alertmanager.yml:ro\" $AM_IMAGE --config.file=/etc/pft-alerts/alertmanager.yml --web.listen-address=127.0.0.1:9093 --cluster.listen-address= --storage.path=/alertmanager | cut -c1-12"
x "docker run -d --name $P ${J[*]} -v \"$REPO/alerts:/etc/pft-alerts:ro\" ${RULES_MOUNT[*]} -v \$W/conf:/drill:ro $PROM_IMAGE --config.file=/drill/prometheus.yml --web.listen-address=127.0.0.1:9090 --storage.tsdb.path=/prometheus | cut -c1-12"
STARTED="$(date -u +%FT%TZ)"
wait_for "Prometheus + Alertmanager ready" 120 bash -c "docker exec $NS wget -qO- -T 3 http://127.0.0.1:9090/-/ready && docker exec $NS wget -qO- -T 3 http://127.0.0.1:9093/-/ready"
check "drill Prometheus and Alertmanager ready" "$?"
x "for c in $NS $N $B $A $P; do docker inspect -f '{{.Name}} net={{.HostConfig.NetworkMode}} ports={{json .NetworkSettings.Ports}} state={{.State.Status}}' \$c; done"
NSID="$(docker inspect -f '{{.Id}}' "$NS")"
check "5 drill containers running, namespace net=none, every other container joined it, no published ports" "$([ "$(grep -c 'state=running' <<<"$XOUT")" = 5 ] && grep -q "^/$NS net=none" <<<"$XOUT" && [ "$(grep -c "net=container:$NSID" <<<"$XOUT")" = 4 ] && ! grep -qE 'ports=\{"[0-9]' <<<"$XOUT" && echo 0 || echo 1)"
wait_for "both self-scrapes up" 120 bash -c "[ \"\$(docker exec $NS wget -qO- -T 3 'http://127.0.0.1:9090/api/v1/query?query=sum(up%7Bjob%3D~%22pft-prometheus%7Cpft-alertmanager%22%7D)' | jq -r '.data.result[0].value[1]')\" = 2 ]"
x "pq 'up'"
check "up{job=pft-prometheus} 1 and up{job=pft-alertmanager} 1 (loopback scrapes from the real jobs), no other target" "$([ "$(grep -c . <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^instance=127\.0\.0\.1:909[03],job=pft-(prometheus|alertmanager) 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "pq 'prometheus_notifications_alertmanagers_discovered'; pq 'prometheus_config_last_reload_successful'; pq 'alertmanager_config_last_reload_successful'"
check "Alertmanager discovered 1, both last reloads successful" "$([ "$(grep -cE ' 1$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "q 9090/api/v1/rules | jq -r '.data.groups[] | \"\(.name) rules=\(.rules | length) file=\(.file)\"'"
check "3 rule groups loaded: pft-metamon (10 rules), alertpath, drill-fault" "$(grep -q '^pft-metamon rules=10 ' <<<"$XOUT" && grep -q '^alertpath rules=1 ' <<<"$XOUT" && grep -q '^drill-fault rules=1 ' <<<"$XOUT" && echo 0 || echo 1)"
x "pq 'count by (job) ({job=~\"pft-.*\"})'"
echo "  (series kept per job after metric_relabel_configs keep: shown above)"
x "live_snap | grep 'host listeners'"
check "host listener set unchanged by the drill stack (nothing opened on the host)" "$([ "$XOUT" = "$(grep 'host listeners' <<<"$BEFORE")" ] && echo 0 || echo 1)"

echo; echo "== 2. REAL rule evaluation failure -> PFTMetamonRuleEvalFailures FIRING (digest only)"
wait_for "drill:fault evaluation failing (both up series present)" 120 bash -c "docker exec $NS wget -qO- -T 3 http://127.0.0.1:9090/api/v1/rules | jq -e '.data.groups[] | select(.name == \"drill-fault\") | .rules[0].health == \"err\"' | grep -qx true"
x "q 9090/api/v1/rules | jq -r '.data.groups[] | select(.name == \"drill-fault\") | .rules[] | \"\(.name) health=\(.health) lastError=\(.lastError)\"'"
check "drill:fault evaluation really fails (health err)" "$(grep -q 'health=err' <<<"$XOUT" && echo 0 || echo 1)"
wait_for "PFTMetamonRuleEvalFailures firing" 900 state_is PFTMetamonRuleEvalFailures firing
check "PFTMetamonRuleEvalFailures FIRING" "$?"
x "alerts; pq 'prometheus_rule_evaluation_failures_total{rule_group=~\".*drill-fault\"}'"
check "fired for rule_group=/drill/fault.rules.yml;drill-fault" "$(grep -q '^PFTMetamonRuleEvalFailures firing .*rule_group=/drill/fault.rules.yml;drill-fault' <<<"$XOUT" && echo 0 || echo 1)"
wait_for "Alertmanager holds PFTMetamonRuleEvalFailures" 120 bash -c "$(declare -f q am_alerts); NS=$NS; am_alerts | grep -q '^PFTMetamonRuleEvalFailures active receivers=digest$'"
x "am_alerts"
check "Alertmanager routed it to receiver digest only (never pushed)" "$(grep -q '^PFTMetamonRuleEvalFailures active receivers=digest$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 3. fix the fault rule + SIGHUP -> PFTMetamonRuleEvalFailures RESOLVED"
fault_rules good
x "cat \$W/conf/fault.rules.yml; docker kill -s HUP $P >/dev/null && echo HUP sent"
wait_for "reload applied (drill:fault health ok)" 120 bash -c "docker exec $NS wget -qO- -T 3 http://127.0.0.1:9090/api/v1/rules | jq -e '.data.groups[] | select(.name == \"drill-fault\") | .rules[0].health == \"ok\"' | grep -qx true"
x "pq 'prometheus_config_last_reload_successful'; q 9090/api/v1/rules | jq -r '.data.groups[] | select(.name == \"drill-fault\") | .rules[] | \"\(.name) health=\(.health) query=\(.query)\"'"
check "reload successful, drill:fault now evaluates (health ok)" "$(grep -q ' 1$' <<<"$XOUT" && grep -q 'health=ok' <<<"$XOUT" && echo 0 || echo 1)"
wait_for "PFTMetamonRuleEvalFailures resolved" 900 gone PFTMetamonRuleEvalFailures
check "PFTMetamonRuleEvalFailures RESOLVED (no longer pending/firing)" "$?"
x "alerts"

if [ "${STOP_AFTER:-}" = 3 ]; then
  echo; echo "STOP_AFTER=3: rehearsal stops after phase 3 (phases 4-6 skipped; NOT a full drill)"; FAILS=$((FAILS + 1))
else
echo; echo "== 4. REAL Alertmanager notification failure (nothing listens on the alertpath sink :9096)"
x "docker logs $A 2>&1 | grep -m 3 -E 'Notify (attempt )?failed|connection refused' | sed -E 's/ts=[^ ]+ //'"
check "Alertmanager really fails to deliver (connection refused in its log)" "$(grep -q 'connection refused' <<<"$XOUT" && echo 0 || echo 1)"
x "pq 'alertmanager_notifications_failed_total{integration=\"webhook\"} > 0'"
wait_for "PFTMetamonAlertmanagerNotifyFailing firing" 1200 state_is PFTMetamonAlertmanagerNotifyFailing firing
check "PFTMetamonAlertmanagerNotifyFailing FIRING (digest-only stage)" "$?"
wait_for "Alertmanager holds PFTMetamonAlertmanagerNotifyFailing" 120 bash -c "$(declare -f q am_alerts); NS=$NS; am_alerts | grep -q '^PFTMetamonAlertmanagerNotifyFailing active receivers=digest$'"
x "alerts; am_alerts; echo fake-ntfy messages: \$(ntfy_count)"
check "NotifyFailing routed to digest; Persistent still pending; fake ntfy got nothing yet" "$(grep -q '^PFTMetamonAlertmanagerNotifyFailing active receivers=digest$' <<<"$XOUT" && grep -q '^PFTMetamonAlertmanagerNotifyFailingPersistent pending ' <<<"$XOUT" && grep -q 'fake-ntfy messages: 0' <<<"$XOUT" && echo 0 || echo 1)"
echo "  waiting out the page rule's 1 h hold (for: 1h)"
wait_for "PFTMetamonAlertmanagerNotifyFailingPersistent firing" 4500 state_is PFTMetamonAlertmanagerNotifyFailingPersistent firing
check "PFTMetamonAlertmanagerNotifyFailingPersistent FIRING after its hold (1h; REHEARSAL_PAGE_HOLD only in rehearsals)" "$?"
wait_for "fake ntfy got the [FIRING] page" 300 ntfy_has '^\[FIRING\] PFTMetamonAlertmanagerNotifyFailingPersistent'
check "the real bridge pushed the page to the fake ntfy" "$?"
x "alerts; am_alerts; jq -c '{ts, title, priority}' \$W/out/ntfy.jsonl"
check "Alertmanager routed Persistent to receiver page" "$(grep -q '^PFTMetamonAlertmanagerNotifyFailingPersistent active receivers=page$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 5. start the sink on :9096 -> deliveries succeed -> both notify alerts RESOLVED"
x "docker run -d --name $S ${J[*]} --read-only --user 65534:65534 -v \$W/conf/httprec.py:/app/httprec.py:ro $PY_IMAGE python3 -u /app/httprec.py sink 9096 | cut -c1-12"
wait_for "sink receiving watchdog deliveries" 180 bash -c "docker logs $S 2>&1 | grep -q 'POST /watchdog'"
check "Alertmanager delivers to the sink again" "$?"
x "pq 'sum by (integration) (alertmanager_notifications_failed_total{integration=\"webhook\"})'"
wait_for "PFTMetamonAlertmanagerNotifyFailing resolved" 1500 gone PFTMetamonAlertmanagerNotifyFailing
check "PFTMetamonAlertmanagerNotifyFailing RESOLVED" "$?"
wait_for "PFTMetamonAlertmanagerNotifyFailingPersistent resolved" 300 gone PFTMetamonAlertmanagerNotifyFailingPersistent
check "PFTMetamonAlertmanagerNotifyFailingPersistent RESOLVED" "$?"
wait_for "fake ntfy got the [RESOLVED] page" 300 ntfy_has '^\[RESOLVED\] PFTMetamonAlertmanagerNotifyFailingPersistent'
check "the real bridge pushed the RESOLVED to the fake ntfy" "$?"
x "alerts; echo metamon alerts pending/firing: \$(alerts | grep -c .)"

echo; echo "== 6. fake-ntfy audit + ALERTS timeline"
x "jq -c '{ts, path, title, priority}' \$W/out/ntfy.jsonl"
check "fake ntfy got exactly 2 messages: [FIRING] then [RESOLVED] PFTMetamonAlertmanagerNotifyFailingPersistent, nothing else" "$([ "$(grep -c . "$W/out/ntfy.jsonl")" = 2 ] && [ "$(jq -r .title "$W/out/ntfy.jsonl" | sed -n 1p | cut -d' ' -f1,2)" = '[FIRING] PFTMetamonAlertmanagerNotifyFailingPersistent' ] && [ "$(jq -r .title "$W/out/ntfy.jsonl" | sed -n 2p | cut -d' ' -f1,2)" = '[RESOLVED] PFTMetamonAlertmanagerNotifyFailingPersistent' ] && echo 0 || echo 1)"
x "docker logs $B 2>&1 | grep -E '^(ntfy|skip)' | sed -E 's#http://127.0.0.1:8080/[^ ]*#<fake-ntfy>#'"
check "bridge log: 2 ntfy sends, both HTTP 200" "$([ "$(grep -c -- '-> HTTP 200' <<<"$XOUT")" = 2 ] && ! grep -q 'ERROR' <<<"$XOUT" && echo 0 || echo 1)"
END="$(date -u +%s)"
RQ="$(jq -rn '"ALERTS{alertname=~\"PFTMetamon.*\"}" | @uri')"
x "docker exec $NS wget -qO- -T 10 'http://127.0.0.1:9090/api/v1/query_range?query=$RQ&start=$T0&end=$END&step=15' | jq -r '.data.result[] | \"\\(.metric.alertname) \\(.metric.alertstate) first=\\(.values[0][0] | todate) last=\\(.values[-1][0] | todate) samples=\\(.values | length)\"' | sort -k3"
check "ALERTS history: pending then firing for RuleEvalFailures, NotifyFailing and Persistent" "$([ "$(grep -cE '^PFTMetamon(RuleEvalFailures|AlertmanagerNotifyFailing|AlertmanagerNotifyFailingPersistent) (pending|firing) ' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"

fi

echo; echo "== 7. teardown, AFTER snapshot = BEFORE, operator topics"
teardown
x "docker ps -a --format '{{.Names}}' | grep -c '^mmd-' || true"
check "every drill container removed (with its anonymous volumes)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "live_snap"
check "AFTER = BEFORE: live Prometheus/Alertmanager/bridge same container + StartedAt, host listeners, volumes, containers" "$([ "$XOUT" = "$BEFORE" ] && echo 0 || echo 1)"
x "curl -s -m 10 http://127.0.0.1:9090/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | startswith(\"PFTMetamon\"))] | length'"
echo "  (the live Prometheus has its own metamon alerts only once metamon is installed; the drill never touched it)"
echo "operator topic read-back since $STARTED (started $(el) ago)"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$T0" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the drill" "$([ "$OPN" = 0 ] && [ "$i" -gt 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
[ "${REHEARSAL:-0}" = 1 ] && { echo "REHEARSAL rules copy was used: counted as a failed check"; FAILS=$((FAILS + 1)); }
echo; echo "metamon drill done $(date -u +%FT%TZ) ($(el)): $FAILS check(s) failed -> RESULT: $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
