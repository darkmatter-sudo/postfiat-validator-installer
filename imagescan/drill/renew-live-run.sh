#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq programs and remote commands are single-quoted on purpose
# Guarded accept renewal (task_6de7): recorded live run on the validator and the sentry. postfiatd is never touched;
# the real /etc/pft-imagescan.accept is only read (its sha256 must be the same at the end); every write drill runs on
# window-shifted copies in a scratch dir. Output is --public only (line keys, no advisory/image IDs, no packages).
#   0. preflight (read-only): tree clean, HEAD == origin/main, validator + sentry full, integrity PASS on both, the
#      next pft-integrity run on each host >= 40 min away, not 05:00-06:45 UTC (scan + renew timers), scan and
#      upstreamwatch inputs present, operator topics found (read back in step 9, never printed).
#   1. rollout silence (digest-only monitors that see new files/units: fleet, schedaudit, jobwatch, rulecheck).
#   2. install: imagescan/install.sh + --renew-timer on the sentry (files via git archive of HEAD; timer uninstalled
#      and reinstalled: clean uninstall), then on the validator (+ one pull of the sentry textfile).
#   3. real accept files, read-only: `accept status --public` (nothing due: not-due behaviour), real `accept renew`
#      through the sandboxed unit (0 due, exit 0, file sha256 unchanged), metrics in both textfiles.
#   4. guarded renewal on a window-shifted copy (dates = today + 5, both hosts): status, dry run (file unchanged),
#      renew (all due lines renewed to today + 30, only the date tokens changed, backup == old copy, re-run 0 due),
#      JSONL records, scratch textfile series, scratch digest spool line.
#   5. forced refusal on another shifted copy (both hosts): a scratch copy of the upstreamwatch report says a newer
#      registry tag exists -> every due line refused (tag_current), exit 1, copy unchanged, refused metric, spool line.
#   6. throwaway digest: pft-digest send --force with the validator's scratch spool, scratch state/textfile and a
#      throwaway topic; read the topic back (the renewal lines are in it).
#   7. Prometheus SIGHUP reload: 8 imagescan rules ok (2 new digest-only, inactive), alertstats digest list loaded,
#      pft_imagescan_accept_* scraped for validator and sentry.
#   8. schedaudit accept + collect, jobwatch inventory, rulecheck, fleet skew, aptrust, integrity accept -> PASS.
#   9. end: both nodes full (postfiatd StartedAt unchanged), real accept files unchanged, silence expired, no page-set
#      alert firing, operator topics read back: 0 messages since the start; scratch removed on both hosts.
#   RUN=01 bash imagescan/drill/renew-live-run.sh 2>&1 | tee LOG     (repo root, live checkout at the pushed commit)
#   PREFLIGHT_ONLY=1 stops after step 0. SKIP_INSTALL=1 (dev only: RESULT says DEV) skips steps 1-2 and the integrity
#   window check and runs 3-9 against what is installed.
set -uo pipefail
export TZ=UTC
cd "$(git rev-parse --show-toplevel)" || exit 3
TASK=task_6de792bd7bde80df2cee59866b2bf556
RUN="${RUN:?set RUN}"
PROM=http://127.0.0.1:9090; AM=http://127.0.0.1:9093; RPC=http://127.0.0.1:5005
ACC=/etc/pft-imagescan.accept; TF=/var/lib/pft-exporter/textfile
ME="$(id -un)"; HN="$(hostname)"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RI() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }   # stdin passed through (git archive | RI tar)
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"; RME="$(R id -un 2>/dev/null)"; RME="${RME:-$ME}"
rnd() { head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
TT="pft-drill-renew-$(rnd)"
red() { sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#/home/$RME#~#g; s#\b$ME\b#<user>#g; s#\b$RME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
DD="/var/lib/pft-imagescan-drill-$RUN"
SRC="/var/tmp/pft-imagescan-src-$RUN"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
W="$(mktemp -d -p "$HOME/.cache" renew-live.XXXXXX)"
SIL=""
cleanup() {
  [ -z "$SIL" ] || { curl -s -m 10 -X DELETE "$AM/api/v2/silence/$SIL" >/dev/null && echo "silence expired"; SIL=""; }
  sudo -n rm -rf "$DD"; R "sudo -n rm -rf $DD $SRC"; rm -rf "$W" "$OPS"
}
gate() { [ "$FAILS" = 0 ] || { echo "a step failed - stopping"; cleanup; echo "RESULT fails=$FAILS"; exit 1; }; }
since="$(date -u +%s)"
state_v() { curl -s -m 10 -d '{"method":"server_info"}' "$RPC" | jq -r '.result.info.server_state // "?"'; }
BOTH() { echo "[validator]"; bash -c "$1"; echo "[sentry]"; R "$1"; }   # one command on both hosts
# next-run epoch of a timer (0 if unknown)
NEXT='TZ=UTC systemctl show -p NextElapseUSecRealtime --value pft-integrity.timer | xargs -I{} date -u -d "{}" +%s 2>/dev/null || echo 0'
prom_q() { curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r 'if .status == "success" then (.data.result[] | "\(.metric.host // "-") \(.value[1])") else "query-error" end'; }

echo "pft-imagescan guarded accept renewal live run $RUN - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD)"
for t in git jq curl sudo docker awk sha256sum; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done

echo; echo "== 0. preflight (read-only)"
x "git status --short | wc -l; git fetch -q origin main && git rev-parse HEAD origin/main"
check "tree clean, HEAD == origin/main" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = 0 ] && [ "$(sed -n 2p <<<"$XOUT")" = "$(sed -n 3p <<<"$XOUT")" ] && echo 0)")"
HEADSHA="$(git rev-parse HEAD)"
hm="$(date -u +%H%M)"
check "not within 05:00-06:45 UTC (scan 05:10 + 30 min, renew timer 06:20 + 10 min)" "$(ok "$( { [ "$hm" -lt 0500 ] || [ "$hm" -gt 0645 ]; } && echo 0)")" "now ${hm}Z"
x "state_v; sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; R 'sudo -n docker exec postfiatd-sentry curl -s -m 10 -d \"{\\\"method\\\":\\\"server_info\\\"}\" http://127.0.0.1:5005 | jq -r .result.info.server_state; sudo -n docker inspect -f \"{{.State.StartedAt}}\" postfiatd-sentry'"
SA0="$(sed -n 2p <<<"$XOUT")"; SB0="$(sed -n 4p <<<"$XOUT")"
check "validator and sentry server_state full" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = full ] && [ "$(sed -n 3p <<<"$XOUT")" = full ] && echo 0)")"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "integrity PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"
x "now=\$(date -u +%s); for n in \$(bash -c '$NEXT') \$(R '$NEXT'); do echo \$(( (n - now) / 60 )); done"
[ "${SKIP_INSTALL:-0}" = 1 ] || check "next pft-integrity run >= 40 min away on both hosts (the install is accepted before it)" "$(ok "$([ "$(awk '$1 >= 40' <<<"$XOUT" | wc -l)" = 2 ] && echo 0)")"
x "BOTH 'now=\$(date -u +%s); s=\$(sudo -n jq -r .generated_at /var/cache/pft-imagescan/last-scan.json); echo scan_age_h \$(( (now - s) / 3600 )); u=\$(sudo -n jq -r .generated_epoch /var/lib/pft-upstreamwatch/last-report.json); echo upstream_age_h \$(( (now - u) / 3600 )); sudo -n jq -r \"[.release] | flatten | .[] | .digest_state\" /var/lib/pft-upstreamwatch/last-report.json | sort | uniq -c; sudo -n sha256sum $ACC | cut -c1-64; sudo -n grep -cE \"^[0-9a-f]{12}\" $ACC'"
check "both hosts: upstream report < 26 h old, release digest_state current" "$(ok "$([ "$(grep -c '^upstream_age_h [0-9]$\|^upstream_age_h 1[0-9]$\|^upstream_age_h 2[0-5]$' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^ +[0-9]+ current$' <<<"$XOUT")" = 2 ] && echo 0)")"
ACCV0="$(sed -n '/^\[validator\]/,/^\[sentry\]/p' <<<"$XOUT" | grep -xE '[0-9a-f]{64}')"; ACCS0="$(sed -n '/^\[sentry\]/,$p' <<<"$XOUT" | grep -xE '[0-9a-f]{64}')"
NL="$(sed -n '/^\[validator\]/,/^\[sentry\]/p' <<<"$XOUT" | grep -xE '[0-9]+' | tail -1)"
check "real accept files read (sha256 recorded for the end check), $NL accept lines on the validator" "$(ok "$([ -n "$ACCV0" ] && [ -n "$ACCS0" ] && [ "${NL:-0}" -gt 0 ] && echo 0)")"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env /etc/pft-maint/ntfy.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env /etc/pft-maint/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null; sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$(ok "$([ -s "$OPS" ] && echo 0)")"
x "pft-imagescan version; R 'pft-imagescan version'; grep -m1 '^VERSION=' imagescan/pft-imagescan.sh"
gate
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { cleanup; echo "PREFLIGHT_ONLY: stop"; echo "RESULT fails=$FAILS"; exit 0; }

if [ "${SKIP_INSTALL:-0}" = 1 ]; then echo "DEV: steps 1-2 skipped (SKIP_INSTALL=1); sentry source copy only"
  x "git archive --format=tar HEAD imagescan | RI 'rm -rf $SRC && mkdir -p $SRC && tar -xf - -C $SRC && ls $SRC/imagescan/drill/renew-scratch.sh'"
else
echo; echo "== 1. rollout silence (digest-only monitors that see the new files, units and timer)"
ends="$(date -u -d '+75 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK accept renewal rollout" \
  '{matchers: [{name: "alertname", value: "PFTRuleDead|PFTTextfileStale|PFTFleet.*|PFTSchedEntryUnexpected|PFTJob.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "imagescan-renew", comment: $c}')"
SIL="$(curl -s -m 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends" "$(ok "$([ -n "$SIL" ] && echo 0)")"
gate

echo; echo "== 2. install: sentry (files = git archive HEAD imagescan/), then validator"
x "git archive --format=tar HEAD imagescan | RI 'rm -rf $SRC && mkdir -p $SRC && tar -xf - -C $SRC && cd $SRC/imagescan && sha256sum pft-imagescan.sh accept_renew.py imagescan_lib.py systemd/pft-imagescan-accept-renew.service systemd/pft-imagescan-accept-renew.timer' && (cd imagescan && sha256sum pft-imagescan.sh accept_renew.py imagescan_lib.py systemd/pft-imagescan-accept-renew.service systemd/pft-imagescan-accept-renew.timer)"
check "sentry source == HEAD (5 files)" "$(ok "$([ "$(sed -n 1,5p <<<"$XOUT")" = "$(sed -n 6,10p <<<"$XOUT")" ] && [ "$(wc -l <<<"$XOUT")" = 10 ] && echo 0)")"
x "R 'sudo -n bash $SRC/imagescan/install.sh --host sentry'"
check "sentry install.sh exit 0, first scan up 1, accept_renew.py installed" "$(ok "$([ "$XRC" = 0 ] && grep -q 'pft_imagescan_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'installed /usr/local/lib/pft-imagescan/accept_renew.py' <<<"$XOUT" && echo 0)")"
x "R 'sudo -n bash $SRC/imagescan/install.sh --renew-timer'"
check "sentry --renew-timer: dry run exit 0/1, timer enabled" "$(ok "$([ "$XRC" = 0 ] && grep -q '^RESULT: .* (dry run, file unchanged) -> exit [01]$' <<<"$XOUT" && grep -q 'enabled pft-imagescan-accept-renew.timer' <<<"$XOUT" && echo 0)")"
x "R 'sudo -n bash $SRC/imagescan/install.sh --renew-timer --uninstall; ls /etc/systemd/system/pft-imagescan-accept-renew.* 2>/dev/null | wc -l; systemctl is-enabled pft-imagescan-accept-renew.timer 2>&1; sudo -n test -f /usr/local/lib/pft-imagescan/accept_renew.py && echo lib kept'"
check "sentry clean uninstall of the renewal units: 0 unit files, timer not found, library kept" "$(ok "$([ "$XRC" = 0 ] && grep -qx 0 <<<"$XOUT" && grep -q 'not-found\|No such file' <<<"$XOUT" && grep -qx 'lib kept' <<<"$XOUT" && echo 0)")"
x "R 'sudo -n bash $SRC/imagescan/install.sh --renew-timer | tail -2; systemctl is-enabled pft-imagescan-accept-renew.timer; TZ=UTC systemctl list-timers pft-imagescan-accept-renew.timer --no-legend | cut -c1-40'"
check "sentry reinstall: timer enabled again" "$(ok "$([ "$XRC" = 0 ] && grep -qx enabled <<<"$XOUT" && echo 0)")"
x "sudo -n bash imagescan/install.sh"
check "validator install.sh exit 0, first scan up 1, accept_renew.py installed" "$(ok "$([ "$XRC" = 0 ] && grep -q 'pft_imagescan_up{host="validator"} 1' <<<"$XOUT" && grep -q 'installed /usr/local/lib/pft-imagescan/accept_renew.py' <<<"$XOUT" && echo 0)")"
x "sudo -n bash imagescan/install.sh --renew-timer"
check "validator --renew-timer: dry run exit 0/1, timer enabled" "$(ok "$([ "$XRC" = 0 ] && grep -q '^RESULT: .* (dry run, file unchanged) -> exit [01]$' <<<"$XOUT" && grep -q 'enabled pft-imagescan-accept-renew.timer' <<<"$XOUT" && echo 0)")"
fi
x "BOTH 'pft-imagescan version; sha256sum /usr/local/bin/pft-imagescan /usr/local/lib/pft-imagescan/accept_renew.py | cut -c1-64'; sha256sum imagescan/pft-imagescan.sh imagescan/accept_renew.py | cut -c1-64"
check "installed script + helper == HEAD on both hosts" "$(ok "$([ "$(grep -cxF "$(sed -n 1p <(sha256sum imagescan/pft-imagescan.sh | cut -c1-64))" <<<"$XOUT")" = 3 ] && [ "$(grep -cxF "$(sha256sum imagescan/accept_renew.py | cut -c1-64)" <<<"$XOUT")" = 3 ] && echo 0)")"
gate

echo; echo "== 3. real accept files, read-only (nothing is due: not-due behaviour)"
x "BOTH 'sudo -n pft-imagescan accept status --public'"
check "status --public on both hosts: every line not_due, 0 due" "$(ok "$([ "$(grep -c 'RESULT: [0-9]* line(s), 0 due (window 7 d) -> exit 0' <<<"$XOUT")" = 2 ] && ! grep -qE ' (due_renewable|refused|no_extension) ' <<<"$XOUT" && echo 0)")"
check "status --public: no advisory ID or image ID printed" "$(ok "$(! grep -qE 'USN-|CVE-|GHSA-|GO-20|DSA-|sha256:|\b[0-9a-f]{16,}\b' <<<"$XOUT" && echo 0)")"
x "BOTH 'sudo -n systemctl start pft-imagescan-accept-renew.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-imagescan-accept-renew.service; sudo -n journalctl -u pft-imagescan-accept-renew.service -n 30 --no-pager -o cat | grep -E \"^RESULT\" | tail -1; sudo -n sha256sum $ACC | cut -c1-64; grep -E \"^pft_imagescan_accept_(min_days_left|lines|renew_renewed|renew_refused)\" $TF/pft_imagescan_\$(sudo -n sed -n \"s/^HOST_LABEL=//p\" /etc/pft-imagescan.env).prom'"
check "real renew through the sandboxed unit on both hosts: Result=success, exit 0, 0 due" "$(ok "$([ "$(grep -cx 'Result=success' <<<"$XOUT")" = 2 ] && [ "$(grep -cx 'ExecMainStatus=0' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^RESULT: 0 due, 0 renewed, 0 refused -> exit 0' <<<"$XOUT")" = 2 ] && echo 0)")"
check "real accept files unchanged (sha256 == preflight)" "$(ok "$(grep -qx "$ACCV0" <<<"$XOUT" && grep -qx "$ACCS0" <<<"$XOUT" && echo 0)")"
check "textfiles: accept_lines + min_days_left > 7 + renew_renewed 0 + renew_refused 0 on both hosts" "$(ok "$([ "$(grep -cE '^pft_imagescan_accept_lines\{' <<<"$XOUT")" = 2 ] && [ "$(awk '/^pft_imagescan_accept_min_days_left\{/ && $2 > 7' <<<"$XOUT" | wc -l)" = 2 ] && [ "$(grep -cE '^pft_imagescan_accept_renew_(renewed|refused)\{.*\} 0$' <<<"$XOUT")" = 4 ] && echo 0)")"
gate

# scratch fixtures: drill/renew-scratch.sh (the repo copy here, the git-archive copy on the sentry)
HV="$PWD/imagescan/drill/renew-scratch.sh"; HS="$SRC/imagescan/drill/renew-scratch.sh"
HB() { # ARGS: the helper on both hosts, as root
  echo "[validator]"; sudo -n bash "$HV" "$@"; local a=$?
  echo "[sentry]"; R "sudo -n bash $HS $*"; local b=$?
  return $((a | b)); }
IS() { printf 'sudo -n env PFT_IS_CONF=%s/env pft-imagescan accept %s' "$1" "$2"; }
part() { sed -n "/^\[$1\]/,/^\[/p" <<<"$XOUT"; }   # one host's part of a HB/BOTH output

echo; echo "== 4. guarded renewal on a window-shifted copy (every line due in 5 days), both hosts"
D5="$(date -u -d '+5 days' +%F)"; D30="$(date -u -d '+30 days' +%F)"
x "HB setup $DD/ok $D5 ok"
check "shifted copies made on both hosts (every line -> $D5)" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -c "^lines dated $D5: " <<<"$XOUT")" = 2 ] && [ "$(awk '/^lines [0-9]+$/ { n = $2 } /^lines dated / { if ($NF != n || n == 0) bad = 1 } END { print bad + 0 }' <<<"$XOUT")" = 0 ] && echo 0)")"
SHA_OKV="$(part validator | sed -n 's/^sha256 //p')"; SHA_OKS="$(part sentry | sed -n 's/^sha256 //p')"
x "BOTH '$(IS "$DD/ok" 'status --public')'"
check "status: every line due_renewable with guards ok (both hosts)" "$(ok "$([ "$(grep -c ' due_renewable (guards ok)$' <<<"$XOUT")" -ge 2 ] && ! grep -qE ' (not_due|refused|no_extension) ' <<<"$XOUT" && [ "$(grep -cE 'RESULT: ([0-9]+) line\(s\), \1 due \(window 7 d\) -> exit 0' <<<"$XOUT")" = 2 ] && echo 0)")"
x "BOTH '$(IS "$DD/ok" 'renew --dry-run --public'); sudo -n sha256sum $DD/ok/accept | cut -c1-64; sudo -n test -d $DD/ok/state/accept-backups && echo backup-dir || echo no-backup'"
check "dry run: would renew all, copy unchanged, no backup (both hosts)" "$(ok "$([ "$(grep -cE '^RESULT: ([0-9]+) due, \1 would renew, 0 refused \(dry run, file unchanged\) -> exit 0$' <<<"$XOUT")" = 2 ] && grep -qx "$SHA_OKV" <<<"$XOUT" && grep -qx "$SHA_OKS" <<<"$XOUT" && [ "$(grep -cx no-backup <<<"$XOUT")" = 2 ] && echo 0)")"
x "BOTH '$(IS "$DD/ok" 'renew --public')'"
check "renew: every due line renewed to $D30 with guards ok, exit 0, backup kept (both hosts)" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -cE '^RESULT: ([0-9]+) due, \1 renewed, 0 refused, backup kept -> exit 0$' <<<"$XOUT")" = 2 ] && [ "$(grep -c ' renew -> ' <<<"$XOUT")" = "$(grep -c " renew -> $D30 (guards ok)$" <<<"$XOUT")" ] && [ "$(grep -c " renew -> $D30 (guards ok)$" <<<"$XOUT")" -ge 2 ] && echo 0)")"
x "HB compare $DD/ok $D30"
check "only the date tokens changed, every line == $D30, backup == pre-renew copy, modes kept, no temp file (both hosts)" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -cx 'COMPARE ok' <<<"$XOUT")" = 2 ] && [ "$(part validator | sed -n 's/^backup_sha256 //p')" = "$SHA_OKV" ] && [ "$(part sentry | sed -n 's/^backup_sha256 //p')" = "$SHA_OKS" ] && echo 0)")"
x "HB records $DD/ok"
check "JSONL: dry-run and real renew records, all guards ok; no advisory/image IDs (both hosts)" "$(ok "$([ "$(grep -c '"decision":"renew","dry_run":false,"n":[0-9]*,"all_guards_ok":true\|"dry_run":false,"decision":"renew","n":[0-9]*,"all_guards_ok":true' <<<"$XOUT")" = 2 ] && [ "$(grep -c '"dry_run":true,"decision":"renew","n":[0-9]*,"all_guards_ok":true' <<<"$XOUT")" = 2 ] && ! grep -qE 'USN-|CVE-|GHSA-|DSA-|sha256:|\b[0-9a-f]{16,}\b' <<<"$XOUT" && echo 0)")"
x "HB series $DD/ok"
check "scratch textfile: renew_renewed == accept_lines, refused 0, min_days_left > 29; spool: one count-only line (both hosts)" "$(ok "$(for h in validator sentry; do part $h | awk '/^pft_imagescan_accept_lines\{/ { L = $2 } /^pft_imagescan_accept_renew_renewed\{/ { R = $2 } /^pft_imagescan_accept_renew_refused\{/ { F = $2 } /^pft_imagescan_accept_min_days_left\{/ { M = $2 } END { print (L > 0 && L == R && F == 0 && M > 29) ? "ok" : "bad" }'; done | grep -cx ok | grep -qx 2 && [ "$(grep -cE 'imagescan accept renew \((validator|sentry)\).*[0-9]+ renewed, 0 refused \(to today \+ 30 d' <<<"$XOUT")" = 2 ] && ! grep -qE 'USN-|CVE-' <<<"$XOUT" && echo 0)")"
x "BOTH '$(IS "$DD/ok" 'renew --public') | tail -1'"
check "second renew: 0 due, exit 0 (both hosts)" "$(ok "$([ "$(grep -cx 'RESULT: 0 due, 0 renewed, 0 refused -> exit 0' <<<"$XOUT")" = 2 ] && echo 0)")"
gate

echo; echo "== 5. forced refusal: shifted copy + a report copy that says the registry tag names a newer image"
x "HB setup $DD/bad $D5 newer"
check "refusal copies + report copies (digest_state newer) on both hosts" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -cx 'report copy digest_state: newer' <<<"$XOUT")" = 2 ] && echo 0)")"
SHA_BV="$(part validator | sed -n 's/^sha256 //p')"; SHA_BS="$(part sentry | sed -n 's/^sha256 //p')"
x "BOTH '$(IS "$DD/bad" 'renew --public'); echo rc=\$?; sudo -n sha256sum $DD/bad/accept | cut -c1-64; sudo -n test -d $DD/bad/state/accept-backups && echo backup-dir || echo no-backup'"
check "refusal: every due line refused, only tag_current failing, exit 1, copy unchanged, no backup (both hosts)" "$(ok "$([ "$(grep -cx 'rc=1' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^RESULT: ([0-9]+) due, 0 renewed, \1 refused -> exit 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -c ' refused (' <<<"$XOUT")" = "$(grep -c ' refused (guards FAIL tag_current)$' <<<"$XOUT")" ] && grep -qx "$SHA_BV" <<<"$XOUT" && grep -qx "$SHA_BS" <<<"$XOUT" && [ "$(grep -cx no-backup <<<"$XOUT")" = 2 ] && echo 0)")"
x "HB records $DD/bad; HB series $DD/bad"
check "refusal record (only tag_current false: digest_state newer), renew_refused > 0, spool '0 renewed, N refused' (both hosts)" "$(ok "$([ "$(grep -c '"guards":{"finding_present":true,"image_in_use":true,"not_critical":true,"scan_fresh":true,"tag_current":false},"tag_current_why":"digest_state newer"' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^pft_imagescan_accept_renew_refused\{.*\} [1-9][0-9]*$' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '0 renewed, [1-9][0-9]* refused \(to today \+ 30 d' <<<"$XOUT")" = 2 ] && echo 0)")"
gate

echo; echo "== 6. throwaway digest (validator scratch spool with the two renewal lines; scratch state/textfile; throwaway topic)"
x "sudo -n sh -c 'cat $DD/ok/push/spool.tsv $DD/bad/push/spool.tsv > $DD/push-all.tsv' && sudo -n install -d -m 700 $DD/dig/state $DD/dig/tf $DD/dig/push && sudo -n cp $DD/push-all.tsv $DD/dig/push/spool.tsv && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $DD/dig/t.env >/dev/null && sudo -n chmod 600 $DD/dig/t.env && sudo -n env NTFY_ENV=$DD/dig/t.env STATE_DIR=$DD/dig/state TEXTFILE_DIR=$DD/dig/tf PFT_PUSH_STATE=$DD/dig/push SPOOL_PULL_SSH= pft-digest send --force"
check "throwaway digest send exit 0" "$XRC"
sleep 5
x "curl -s -m 20 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | \"title: \\(.title)\n\\(.message)\n---\"' | grep -E '^title: |imagescan accept renew'"
check "throwaway topic: 1 message, both renewal lines in it, no advisory IDs" "$(ok "$([ "$(grep -c '^title: ' <<<"$XOUT")" = 1 ] && grep -q 'renewed, 0 refused' <<<"$XOUT" && grep -q '0 renewed, [1-9][0-9]* refused' <<<"$XOUT" && ! grep -qE 'USN-|CVE-' <<<"$XOUT" && echo 0)")"
x "sudo -n cat /var/lib/pft-push/spool.tsv 2>/dev/null | grep -c 'imagescan accept renew'; R 'sudo -n cat /var/lib/pft-push/spool.tsv 2>/dev/null | grep -c \"imagescan accept renew\"'; true"
check "real pft-push spools hold no drill line (both hosts)" "$(ok "$([ "$(grep -cx 0 <<<"$XOUT")" = 2 ] && echo 0)")"
gate

echo; echo "== 7. Prometheus reload (SIGHUP): rules loaded, accept series scraped"
x "curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data.lastConfigTime'"
T0="$XOUT"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && sleep 8 && curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\\(.reloadConfigSuccess) \\(.lastConfigTime)\"'"
check "SIGHUP reload succeeded" "$(ok "$(grep -q '^true ' <<<"$XOUT" && [ "${XOUT#true }" != "$T0" ] && echo 0)")"
for _ in $(seq 24); do   # rules report health "unknown" until their group has been evaluated once after the reload
  h="$(curl -s -m 10 "$PROM/api/v1/rules" | jq -r '[.data.groups[] | select(.name == "pft-imagescan" or .name == "pft-alertstats") | .rules[].health] | map(select(. == "unknown")) | length')"
  [ "$h" = 0 ] && break; sleep 5
done
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-imagescan\") | .rules[] | \"\\(.name) health=\\(.health) state=\\(.state) notify=\\(.labels.notify // \"-\")\"'"
check "8 imagescan rules health ok; the 2 new ones inactive, notify=digest" "$(ok "$([ "$(grep -c ' health=ok ' <<<"$XOUT")" = 8 ] && grep -qx 'PFTImagescanAcceptExpiring health=ok state=inactive notify=digest' <<<"$XOUT" && grep -qx 'PFTImagescanAcceptRenewRefused health=ok state=inactive notify=digest' <<<"$XOUT" && echo 0)")"
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-alertstats\") | .rules[] | select(.name == \"PFTAlertFlapping\") | \"health=\\(.health)\", .query' | grep -oE 'health=[a-z]+|PFTDigestAckInvalid|PFTImagescanAcceptExpiring|PFTImagescanAcceptRenewRefused' | sort -u"
check "PFTAlertFlapping loaded (health ok) with the 3 added digest-only names" "$(ok "$([ "$(grep -cxE 'health=ok|PFTDigestAckInvalid|PFTImagescanAcceptExpiring|PFTImagescanAcceptRenewRefused' <<<"$XOUT")" = 4 ] && echo 0)")"
x "sudo -n systemctl start pft-imagescan-pull.service; sleep 40; prom_q 'pft_imagescan_accept_min_days_left'; prom_q 'pft_imagescan_accept_renew_refused'; prom_q 'count by (host) (pft_imagescan_accept_days_left)'"
check "scraped for validator and sentry: min_days_left > 7, renew_refused 0, one days_left series per line" "$(ok "$(! grep -q query-error <<<"$XOUT" && [ "$(awk '$1 ~ /^(validator|sentry)$/ && $2 > 7' <<<"$XOUT" | wc -l)" -ge 4 ] && [ "$(grep -cE '^(validator|sentry) 0$' <<<"$XOUT")" = 2 ] && echo 0)")"

echo; echo "== 8. schedaudit, jobwatch, rulecheck, fleet, aptrust, integrity"
x "sudo -n pft-schedaudit audit | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160; R 'sudo -n pft-schedaudit audit' | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-imagescan-accept-renew.timer installed' | tail -1; sudo -n pft-schedaudit collect | tail -1; R \"sudo -n pft-schedaudit accept --reason '$TASK: pft-imagescan-accept-renew.timer installed' | tail -1; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$(ok "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n systemctl start pft-schedaudit-pull.service; grep -h '^pft_schedaudit_unexpected' $TF/pft_schedaudit_*.prom | grep -vc ' 0$'"
check "schedaudit textfiles: every pft_schedaudit_unexpected series 0" "$(ok "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0)")"
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'accept-renew|SUMMARY' | cut -c1-200; R 'sudo -n pft-jobwatch inventory 2>&1' | grep -E 'accept-renew|SUMMARY' | cut -c1-200"
check "jobwatch learns 86400 s for pft-imagescan-accept-renew.timer on both hosts" "$(ok "$([ "$(grep -E '^pft-imagescan-accept-renew\.timer' <<<"$XOUT" | grep -cw 86400)" = 2 ] && echo 0)")"
x "sudo -n pft-fleet skew | grep -E ' imagescan |^ *SUMMARY'"
check "pft-fleet skew: imagescan CURRENT on both hosts" "$(ok "$([ "$(grep -cE '^ *(validator|sentry) +imagescan +CURRENT' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n pft-rulecheck check | grep -E 'Imagescan|^RESULT'; R 'sudo -n pft-rulecheck check | grep -E \"^RESULT\"'"
check "rulecheck: no imagescan rule DEAD, RESULT ok on both hosts" "$(ok "$(! grep -E 'Imagescan' <<<"$XOUT" | grep -qi dead && [ "$(grep -c '^RESULT' <<<"$XOUT")" = 2 ] && ! grep '^RESULT' <<<"$XOUT" | grep -qvE 'RESULT(:)? (ok|OK|PASS)' && echo 0)")"
x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL) |^RESULT'; R 'sudo -n pft-aptrust audit' | grep -E '^(WARN|FAIL) |^RESULT'"
check "aptrust audit on both hosts: 0 warn, 0 fail" "$(ok "$([ "$(grep -c ' 0 warn, 0 fail -> exit 0' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL) ' | sed -E 's/ +sha256.*//' | cut -c1-140; R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL) ' | sed -E 's/ +sha256.*//' | cut -c1-140; true"
x "sudo -n pft-integrity accept --reason '$TASK: imagescan 1.2.0 (accept_renew.py, pft-imagescan, accept-renew unit+timer, sched items)' | tail -1; R \"sudo -n pft-integrity accept --reason '$TASK: imagescan 1.2.0 (accept_renew.py, pft-imagescan, accept-renew unit+timer, sched items)' | tail -1\""
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "integrity accepted + PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"

echo; echo "== 9. end"
x "state_v; sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; R 'sudo -n docker exec postfiatd-sentry curl -s -m 10 -d \"{\\\"method\\\":\\\"server_info\\\"}\" http://127.0.0.1:5005 | jq -r .result.info.server_state; sudo -n docker inspect -f \"{{.State.StartedAt}}\" postfiatd-sentry'"
check "both nodes full, postfiatd containers not restarted" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = full ] && [ "$(sed -n 2p <<<"$XOUT")" = "$SA0" ] && [ "$(sed -n 3p <<<"$XOUT")" = full ] && [ "$(sed -n 4p <<<"$XOUT")" = "$SB0" ] && echo 0)")"
x "sudo -n sha256sum $ACC | cut -c1-64; R 'sudo -n sha256sum $ACC | cut -c1-64'"
check "real accept files unchanged since the preflight (both hosts)" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = "$ACCV0" ] && [ "$(sed -n 2p <<<"$XOUT")" = "$ACCS0" ] && echo 0)")"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == \"firing\") | .labels.alertname' | sort -u | grep -Fxf <(grep -v '^#' quiet-alerts/page-set.txt) | sed 's/^/page-set alert firing: /'"
check "no page-set alert firing" "$(ok "$([ -z "$XOUT" ] && echo 0)")"
n=0; i=0
while read -r t; do
  i=$((i + 1)); c="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .id' | grep -c .)"
  n=$((n + c))
done < "$OPS"
check "operator topics got no message during the run" "$(ok "$([ "$n" = 0 ] && echo 0)")" "$i topic(s), $n message(s)"
cleanup
x "sudo -n test -e $DD && echo left || echo gone; R 'test -e $DD || test -e $SRC && echo left || echo gone'"
check "scratch removed on both hosts, silence expired" "$(ok "$([ "$(grep -cx gone <<<"$XOUT")" = 2 ] && echo 0)")"
echo "HEAD $HEADSHA"
echo; echo "RESULT${SKIP_INSTALL:+ DEV} fails=$FAILS"
[ "$FAILS" = 0 ]
