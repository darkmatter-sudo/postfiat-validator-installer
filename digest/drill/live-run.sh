#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq programs and remote commands are single-quoted on purpose
# digest acknowledgements (task_635e): recorded live run on the validator (the host running ../alerts and the digest;
# the sentry runs no Prometheus and no digest, it is checked read-only). postfiatd is never touched.
#   0. preflight (read-only): tree clean, HEAD == origin/main, not 06:40-07:20 UTC (the 07:00 digest), validator
#      full, integrity PASS on both hosts, operator topics found (read back in step 9, never printed).
#   1. BEFORE: the INSTALLED pft-digest `send --dry-run` (nothing sent, no stamp).
#   2. install: digest/install.sh (script, units, /etc/pft-digest/page-set.txt, ack.tsv template if absent, ack check,
#      metrics); pft-fleet skew for digest.
#   3. /etc/pft-digest/ack.tsv with 4 acks (root 644): ack check + list as root; the same check as the non-root user
#      must fail (owner check); metrics.
#   4. AFTER: `send --dry-run` again; diff BEFORE AFTER; acked alerts only in the last section; paged section
#      unchanged; body <= MAX_BYTES; MAX_BYTES = lead + 150 bytes: body within it, lead intact, ack lines cut.
#   5. fail-open: a scratch ack file with one page-set line: check exit 1, dry run starts with "Acknowledgements
#      IGNORED" and lists the 4 acked alerts in full, metrics --stdout valid 0. The real ack file is not touched.
#   6. throwaway send: `send --force` with a scratch ntfy env (throwaway topic), scratch stamp, textfile and pft-push
#      state and no peer spool (the real spools are never trimmed); the topic must hold exactly that message.
#   7. Prometheus SIGHUP reload: config reload ok, PFTDigestAckInvalid loaded (health ok, inactive),
#      pft_digest_ack_file_valid 1 and 4 active acks scraped.
#   8. pft-rulecheck check on both hosts (dead 0), pft-integrity accept (validator) -> PASS on both hosts.
#   9. end: validator full (postfiatd StartedAt unchanged), no page-set alert firing, operator topics read back: 0
#      messages since the start; scratch dir removed.
#   RUN=01 bash digest/drill/live-run.sh 2>&1 | tee LOG        (repo root, the live checkout at the pushed commit)
set -uo pipefail
export TZ=UTC
cd "$(git rev-parse --show-toplevel)" || exit 3
TASK=task_635e1c4ed6362b2935de76bb778c99c0
RUN="${RUN:?set RUN}"
PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005
ACK=/etc/pft-digest/ack.tsv; TF=/var/lib/pft-exporter/textfile/pft_digest_ack.prom
ME="$(id -un)"; HN="$(hostname)"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"; RME="$(R id -un 2>/dev/null)"; RME="${RME:-$ME}"
rnd() { head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
TT="pft-drill-ack-$(rnd)"
red() { sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#/home/$RME#~#g; s#\b$ME\b#<user>#g; s#\b$RME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
gate() { [ "$FAILS" = 0 ] || { echo "a step failed - stopping"; cleanup; echo "RESULT fails=$FAILS"; exit 1; }; }
DDIR="/var/lib/pft-digest-drill-$RUN"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
W="$(mktemp -d -p "$HOME/.cache" digest-live.XXXXXX)"
cleanup() { sudo -n rm -rf "$DDIR"; rm -rf "$W" "$OPS"; }
since="$(date -u +%s)"
body() { sed 1d "$1"; } # dry-run output minus the title line
section() { # FILE HEADER-PREFIX: the lines after the header up to the next header-like line
  awk -v h="$2" 'index($0, h) == 1 { on = 1; next } on && /^[A-Z][^:]*:$|^[A-Z][A-Za-z -]*\(.*\):$|^\[/ { on = 0 } on' "$1"; }
state_v() { curl -s -m 10 -d '{"method":"server_info"}' "$RPC" | jq -r '.result.info.server_state // "?"'; }
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; }

echo "pft-digest acknowledgements live run $RUN - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD)"
for t in git jq curl sudo docker diff awk; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done

echo; echo "== 0. preflight (read-only)"
x "git status --short | wc -l; git fetch -q origin main && git rev-parse HEAD origin/main"
check "tree clean, HEAD == origin/main" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = 0 ] && [ "$(sed -n 2p <<<"$XOUT")" = "$(sed -n 3p <<<"$XOUT")" ] && echo 0)")"
hm="$(date -u +%H%M)"
check "not within 06:40-07:20 UTC (the 07:00 digest)" "$(ok "$( { [ "$hm" -lt 0640 ] || [ "$hm" -gt 0720 ]; } && echo 0)")" "now ${hm}Z"
x "state_v; started"
SA0="$(sed -n 2p <<<"$XOUT")"
check "validator server_state full" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = full ] && echo 0)")"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "integrity PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env /etc/pft-maint/ntfy.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env /etc/pft-maint/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null; sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$(ok "$([ -s "$OPS" ] && echo 0)")"
x "pft-digest version; sudo -n test -e $ACK && echo ack.tsv present || echo ack.tsv absent"
gate

echo; echo "== 1. BEFORE: installed pft-digest, send --dry-run"
x "sudo -n pft-digest send --dry-run > $W/before.txt; echo rc=\$?; cat $W/before.txt"
check "BEFORE dry run produced a digest" "$(ok "$(grep -q '^Daily digest ' "$W/before.txt" && echo 0)")"

echo; echo "== 2. install (validator)"
x "sudo -n bash digest/install.sh"
check "digest/install.sh" "$XRC"
x "pft-digest version; sha256sum digest/pft_digest.py | cut -c1-64; sha256sum /usr/local/bin/pft-digest | cut -c1-64; sudo -n stat -c '%a %U:%G %n' /etc/pft-digest /etc/pft-digest/page-set.txt $ACK $TF; cmp quiet-alerts/page-set.txt /etc/pft-digest/page-set.txt && echo page set == repo"
check "installed pft-digest == repo, page set == repo" "$(ok "$([ "$(sed -n 2p <<<"$XOUT")" = "$(sed -n 3p <<<"$XOUT")" ] && grep -q 'page set == repo' <<<"$XOUT" && echo 0)")"
x "sudo -n pft-fleet skew 2>&1 | grep -E '(^| )digest |^SUMMARY' | head -8"
gate

echo; echo "== 3. acknowledgements for the 4 chronic digest-only alerts"
E1="$(date -u -d '+14 days' +%F)T07:00Z"
E2="$(date -u -d '+21 days' +%F)T07:00Z"
{ echo "# $TASK live run $RUN: chronic digest-only alerts acknowledged (expiring)"
  printf 'PFTUpstreamFeedQuiet\tvalidator\t%s\tupstream go feed not republished; our copy is its latest\n' "$E1"
  printf 'PFTUpstreamFeedQuiet\tsentry\t%s\tupstream go feed not republished; our copy is its latest\n' "$E1"
  printf 'PFTImagescanFixableHighCritical\tvalidator\t%s\tupstream image, 30-day accept (operator decision), reported privately\n' "$E2"
  printf 'PFTImagescanFixableHighCritical\tsentry\t%s\tupstream image, 30-day accept (operator decision), reported privately\n' "$E2"
} > "$W/ack.tsv"
x "sudo -n install -m 644 -o root -g root $W/ack.tsv $ACK && sudo -n cat -A $ACK | sed 's/\\^I/<TAB>/g'"
check "ack.tsv written" "$XRC"
x "sudo -n pft-digest ack check"
check "ack check (root): valid, 4 active" "$(ok "$([ "$XRC" = 0 ] && grep -q 'OK (4 entries: 4 active, 0 expired)' <<<"$XOUT" && echo 0)")"
x "sudo -n pft-digest ack list"
check "ack list: 4 rows" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -cE '^(active|expiring) ' <<<"$XOUT")" = 4 ] && echo 0)")"
x "pft-digest ack check"
check "ack check as non-root: root-owned file refused (owner check, fail-open)" "$(ok "$([ "$XRC" = 1 ] && grep -q "ack file $ACK is not owned by uid" <<<"$XOUT" && echo 0)")"
x "sudo -n pft-digest metrics && sudo -n cat $TF"
check "textfile: valid 1, 4 active" "$(ok "$(grep -qx 'pft_digest_ack_file_valid 1' <<<"$XOUT" && grep -qx 'pft_digest_ack_entries{state="active"} 4' <<<"$XOUT" && echo 0)")"
gate

echo; echo "== 4. AFTER: send --dry-run with the acks; diff BEFORE AFTER"
x "sudo -n pft-digest send --dry-run > $W/after.txt; echo rc=\$?; cat $W/after.txt"
x "diff -u --label before --label after $W/before.txt $W/after.txt"
check "the digest changed" "$(ok "$([ "$XRC" = 1 ] && echo 0)")"
acked="$(section "$W/after.txt" 'Acknowledged chronic alerts (')"
printf '%s\n' "$acked" | sed 's/^/  acked: /'
check "4 acked lines, one per ack" "$(ok "$([ "$(grep -c ' - ack until ' <<<"$acked")" = 4 ] && echo 0)")"
lead="$(awk 'index($0, "Acknowledged chronic alerts (") == 1 { exit } { print }' "$W/after.txt")"
check "no acked alert above the Acknowledged section" "$(ok "$(! grep -qE '^(PFTUpstreamFeedQuiet|PFTImagescanFixableHighCritical) on (validator|sentry): ' <<<"$lead" && echo 0)")"
check "the acked alerts were in section 1 BEFORE" "$(ok "$([ "$(grep -cE '^(PFTUpstreamFeedQuiet|PFTImagescanFixableHighCritical) on (validator|sentry): ' "$W/before.txt")" = 4 ] && echo 0)")"
section "$W/before.txt" 'Paged alerts, last 24 h' > "$W/pb"; section "$W/after.txt" 'Paged alerts, last 24 h' > "$W/pa"
x "echo 'paged BEFORE:'; cat $W/pb; echo 'paged AFTER:'; cat $W/pa; diff $W/pb $W/pa && echo paged section identical"
check "paged section unchanged by the acks" "$XRC"
x "body $W/after.txt | wc -c"
check "AFTER body <= MAX_BYTES 3800" "$(ok "$([ "$XOUT" -le 3800 ] && echo 0)")"
# MAX_BYTES just above the lead (everything before the Acknowledged section): the lead must survive whole, the
# ack lines are the ones cut
LB="$(printf '%s\n' "$lead" | sed 1d | wc -c)"; CAP=$((LB + 150))
x "sudo -n env MAX_BYTES=$CAP pft-digest send --dry-run > $W/cap.txt; echo rc=\$?; cat $W/cap.txt; body $W/cap.txt | wc -c"
capb="$(body "$W/cap.txt" | wc -c)"
check "MAX_BYTES=$CAP (lead $LB bytes + 150): body <= $CAP bytes, cut marker last" "$(ok "$([ "$capb" -le "$CAP" ] && tail -1 "$W/cap.txt" | grep -qE "^\.\.\. [0-9]+ more line\(s\) cut \(limit $CAP bytes\)$" && echo 0)")" "$capb bytes"
check "MAX_BYTES=$CAP: lead kept line for line, only ack-section lines cut" "$(ok "$(diff <(printf '%s\n' "$lead") <(awk 'index($0, "Acknowledged chronic alerts (") == 1 { exit } { print }' "$W/cap.txt" | grep -v '^\.\.\. ') >/dev/null && [ "$(grep -c ' - ack until ' "$W/cap.txt")" -lt 4 ] && echo 0)")"
gate

echo; echo "== 5. fail-open: a scratch ack file with one page-set line (the real $ACK is not touched)"
x "sudo -n install -d -m 700 $DDIR && { sudo -n cat $ACK; printf 'PFTNodeNotFull\tvalidator\t%s\tpage alert: must be refused\n' '$E1'; } | sudo -n tee $DDIR/bad.tsv >/dev/null && sudo -n chmod 644 $DDIR/bad.tsv && sudo -n env ACK_FILE=$DDIR/bad.tsv pft-digest ack check"
check "bad file: check exit 1, page-set line refused" "$(ok "$([ "$XRC" = 1 ] && grep -q 'PFTNodeNotFull is in the page set' <<<"$XOUT" && echo 0)")"
x "sudo -n env ACK_FILE=$DDIR/bad.tsv pft-digest send --dry-run > $W/bad.txt; echo rc=\$?; cat $W/bad.txt"
check "bad file: first body line is the IGNORED notice" "$(ok "$(sed -n 2p "$W/bad.txt" | grep -q '^Acknowledgements IGNORED, ack file invalid (line 6: PFTNodeNotFull is in the page set' && echo 0)")"
check "bad file: no ack applied, the 4 chronic alerts listed in section 1" "$(ok "$([ "$(grep -cE '^(PFTUpstreamFeedQuiet|PFTImagescanFixableHighCritical) on (validator|sentry): ' "$W/bad.txt")" = 4 ] && ! grep -q '^Acknowledged chronic' "$W/bad.txt" && echo 0)")"
x "sudo -n env ACK_FILE=$DDIR/bad.tsv pft-digest metrics --stdout | grep -E '^pft_digest_ack_(file_valid|errors|entries)'"
check "bad file: metrics valid 0, 1 error, 0 active" "$(ok "$(grep -qx 'pft_digest_ack_file_valid 0' <<<"$XOUT" && grep -qx 'pft_digest_ack_errors 1' <<<"$XOUT" && grep -qx 'pft_digest_ack_entries{state="active"} 0' <<<"$XOUT" && echo 0)")"
x "sudo -n cat $TF | grep -E '^pft_digest_ack_file_valid'"
check "real textfile untouched by the fail-open drill" "$(ok "$(grep -qx 'pft_digest_ack_file_valid 1' <<<"$XOUT" && echo 0)")"
gate

echo; echo "== 6. throwaway send (scratch env/stamp/textfile/pft-push state, no peer spool)"
x "sudo -n cat /var/lib/pft-digest/digest-last"
STAMP0="$XOUT"
x "sudo -n install -d -m 700 $DDIR/state $DDIR/tf $DDIR/push && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $DDIR/t.env >/dev/null && sudo -n chmod 600 $DDIR/t.env && sudo -n env NTFY_ENV=$DDIR/t.env STATE_DIR=$DDIR/state TEXTFILE_DIR=$DDIR/tf PFT_PUSH_STATE=$DDIR/push SPOOL_PULL_SSH= pft-digest send --force"
check "throwaway send exit 0" "$XRC"
sleep 5
x "curl -s -m 20 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | \"title: \\(.title)\npriority: \\(.priority)\ntags: \\(.tags | join(\",\"))\n\\(.message)\n---\"'"
check "throwaway topic: exactly 1 message, today's title, 4 acked lines" "$(ok "$([ "$(grep -c '^title: ' <<<"$XOUT")" = 1 ] && grep -qx "title: Daily digest $(date -u +%F)" <<<"$XOUT" && grep -q '^Acknowledged chronic alerts (4, not listed above; ack.tsv):$' <<<"$XOUT" && [ "$(grep -c ' - ack until ' <<<"$XOUT")" = 4 ] && echo 0)")"
x "sudo -n cat /var/lib/pft-digest/digest-last"
check "real day stamp unchanged" "$(ok "$([ "$XOUT" = "$STAMP0" ] && echo 0)")"
gate

echo; echo "== 7. Prometheus reload (SIGHUP): rule loaded, metrics scraped"
x "curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data.lastConfigTime'"
T0="$XOUT"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && sleep 8 && curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\\(.reloadConfigSuccess) \\(.lastConfigTime)\"'"
check "SIGHUP reload succeeded" "$(ok "$(grep -q '^true ' <<<"$XOUT" && [ "${XOUT#true }" != "$T0" ] && echo 0)")"
# a rule reports health "unknown" until its group is evaluated once after the reload: wait for that (max 120 s)
for _ in $(seq 24); do
  h="$(curl -s -m 10 "$PROM/api/v1/rules" | jq -r '.data.groups[] | select(.name == "pft-digest") | .rules[0].health')"
  [ -n "$h" ] && [ "$h" != unknown ] && break; sleep 5
done
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-digest\") | .rules[] | \"\\(.name) health=\\(.health) state=\\(.state) labels=\\(.labels | tojson)\"'"
check "PFTDigestAckInvalid loaded, health ok, inactive, no page label" "$(ok "$(grep -q '^PFTDigestAckInvalid health=ok state=inactive ' <<<"$XOUT" && ! grep -q '"page"' <<<"$XOUT" && echo 0)")"
for _ in $(seq 12); do
  v="$(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_digest_ack_file_valid' | jq -r '.data.result[0].value[1] // ""')"
  [ -n "$v" ] && break; sleep 10
done
x "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query={__name__=~\"pft_digest_ack_file_valid|pft_digest_ack_entries\"}' | jq -r '.data.result[] | \"\\(.metric.__name__){state=\\(.metric.state // \"-\")} \\(.value[1])\"'"
check "scraped: valid 1, 4 active" "$(ok "$(grep -qx 'pft_digest_ack_file_valid{state=-} 1' <<<"$XOUT" && grep -qx 'pft_digest_ack_entries{state=active} 4' <<<"$XOUT" && echo 0)")"

echo; echo "== 8. rulecheck + integrity"
x "sudo -n pft-rulecheck check | grep -E 'digest|^RESULT'; R 'sudo -n pft-rulecheck check | grep -E \"^RESULT\"'"
check "rulecheck: PFTDigestAckInvalid not dead, RESULT ok on both hosts" "$(ok "$(grep -q 'PFTDigestAckInvalid' <<<"$XOUT" && ! grep -E 'PFTDigestAckInvalid' <<<"$XOUT" | grep -qi dead && [ "$(grep -c '^RESULT' <<<"$XOUT")" = 2 ] && ! grep '^RESULT' <<<"$XOUT" | grep -qvE 'RESULT(:)? (ok|OK|PASS)' && echo 0)")"
x "sudo -n pft-integrity verify | grep -E '\\[(WARN|FAIL)\\]'; R 'sudo -n pft-integrity verify | grep -E \"\\[(WARN|FAIL)\\]\"'; true"
x "sudo -n pft-integrity accept --reason '$TASK: pft-digest acknowledgements (pft-digest, pft-digest.service, /etc/pft-digest)' | tail -1; sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "integrity accepted (validator) + PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"

echo; echo "== 9. end"
x "state_v; started"
check "validator full, postfiatd not restarted" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = full ] && [ "$(sed -n 2p <<<"$XOUT")" = "$SA0" ] && echo 0)")"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == \"firing\") | .labels.alertname' | sort -u | grep -Fxf <(grep -v '^#' quiet-alerts/page-set.txt) | sed 's/^/page-set alert firing: /'"
check "no page-set alert firing" "$(ok "$([ -z "$XOUT" ] && echo 0)")"
n=0; i=0
while read -r t; do
  i=$((i + 1)); c="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .id' | grep -c .)"
  n=$((n + c))
done < "$OPS"
check "operator topics got no message during the run" "$(ok "$([ "$n" = 0 ] && echo 0)")" "$i topic(s), $n message(s)"
cleanup
echo "scratch $DDIR removed"
echo; echo "RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
