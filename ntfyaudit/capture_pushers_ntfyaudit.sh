#!/usr/bin/env bash
# capture_pushers_ntfyaudit: drive every script pusher installed on THIS host into its send paths and record the
# payloads it hands to pft-push, without sending anything (task step 2).
#
# Usage: sudo ./capture_pushers_ntfyaudit.sh OUTDIR
#   OUTDIR/capture.jsonl  one record per payload (format of classify_ntfyaudit.py); RAW, keep it private (0600)
#   stdout                one "PUSHER <name> <path> rc=<rc> records=+<n>" line per drive, then RESULT
#
# How nothing reaches ntfy:
#   - PFT_PUSH_BIN = capture_push_ntfyaudit.py (records, sends nothing) for every pusher that pushes;
#   - NTFY_OUTBOX = OUTDIR/outbox: if anything still ran the real pft-push, it would write here instead of sending;
#     the run fails if that file exists at the end;
#   - digest senders run with --dry-run (their own output is the payload; no stamp, spool trim or send).
# How nothing live changes: every pusher gets a scratch STATE_DIR / MAINT_DIR / SPOOL_DIR / LOG_FILE under OUTDIR;
# live spools are only copied (read), never consumed; pft-maint runs with a scratch WD_CONF_DIR without a relay
# target, so it never pushes a window to the sentry. Inputs are the host's REAL ones (postfiat-health output,
# the integrity manifest, heartbeat/snapshot spools, Prometheus), so the payloads carry real host values.
# Paths that need a live fault are reached by changing a threshold or a scratch copy, never the host:
#   postfiat-monitor  HEALTHY_STATES=proposing makes the real "full" state unhealthy (page, digest reminder),
#                     then the default makes it recover (resolve)
#   pft-integrity     verify --notify against a scratch copy of the manifest with ONE sha256 changed (FAIL page +
#                     digest), then against the untouched copy (PASS resolve)
#   pft-watchdog      check --notify on a copy of the live state with STALE_AFTER_SEC=1 (STALE page), then with the
#                     default limit (RECOVERED resolve); an empty scratch spool, so no live heartbeat is consumed
#   pft-alertpath     the same with SNAP_STALE_SEC=WD_STALE_SEC=1 (STALE page), then the defaults (RECOVERED resolve);
#                     the live sink state is only read
#   pft-maint         start --ttl 1 --no-sentry + tick after expiry (start + expired-end digests)
# Exit: 0 every drive produced its expected record(s), 1 a drive did not, 2 usage / not root / outbox written.

set -uo pipefail
export LC_ALL=C

die() { echo "capture_pushers_ntfyaudit: $*" >&2; exit 2; }
[ "$(id -u)" = 0 ] || die "run as root (the pushers read root-only state)"
[ $# -eq 1 ] || die "usage: sudo $0 OUTDIR"
OUT="$1"
HERE="$(cd "$(dirname "$0")" && pwd)"
SHIM="$HERE/capture_push_ntfyaudit.py"
[ -x "$SHIM" ] || die "missing $SHIM"
umask 077
mkdir -p "$OUT" || die "cannot create $OUT"
CAP="$OUT/capture.jsonl"
: >"$CAP"
SCR="$(mktemp -d "$OUT/scratch.XXXXXX")" || die "mktemp failed"
export NTFYAUDIT_CAPTURE="$CAP" NTFY_OUTBOX="$OUT/outbox" PFT_PUSH_BIN="$SHIM"
rm -f "$NTFY_OUTBOX"
FAILS=0 DRIVES=0

count() { wc -l <"$CAP" | tr -d ' '; }

# drive NAME SOURCE WANT_MIN CMD...: run CMD, report how many records it added; WANT_MIN records are required
drive() {
  local name="$1" src="$2" want="$3" before after rc
  shift 3
  before="$(count)"
  NTFYAUDIT_SOURCE="$src" "$@" >"$SCR/last.out" 2>&1
  rc=$?
  after="$(count)"
  DRIVES=$((DRIVES + 1))
  if [ $((after - before)) -ge "$want" ]; then
    echo "PUSHER $name $src rc=$rc records=+$((after - before))"
  else
    echo "PUSHER $name $src rc=$rc records=+$((after - before)) FAIL want>=$want"
    sed 's/^/  | /' "$SCR/last.out" | tail -5
    FAILS=$((FAILS + 1))
  fi
}

# dry SOURCE NAME MODE CMD...: run a --dry-run digest sender, record its output as one payload
dry() {
  local src="$1" name="$2" mode="$3"
  shift 3
  local rc
  "$@" >"$SCR/dry.out" 2>"$SCR/dry.err"
  rc=$?
  # pft-digest exits 1 when a section was unavailable; the printed message is still the payload
  if [ "$rc" -gt 1 ] || [ ! -s "$SCR/dry.out" ]; then
    echo "PUSHER $name $src rc=$rc records=+0 FAIL dry-run failed"
    sed 's/^/  | /' "$SCR/dry.err" | tail -5
    FAILS=$((FAILS + 1)) DRIVES=$((DRIVES + 1))
    return
  fi
  drive "$name" "$src" 1 "$SHIM" dryrun --source "$name" --mode "$mode" <"$SCR/dry.out"
}

have() { command -v "$1" >/dev/null 2>&1; }
skip() { echo "SKIP $1 ($2)"; }
label_from() { sed -n 's/^NODE_LABEL=//p' "$1" 2>/dev/null | tr -d '"' | tail -n1; }

# ---- postfiat-monitor (validator) ----
if have postfiat-monitor; then
  m="$SCR/monitor"
  mkdir -p "$m/state"
  printf 'NODE_LABEL=%s\n' "$(label_from /etc/postfiat-monitor.env)" >"$m/env"
  menv=(env POSTFIAT_MONITOR_ENV="$m/env" STATE_DIR="$m/state" LOG_FILE="$m/log" PFT_MAINT_BIN=/nonexistent)
  drive monitor monitor/postfiat-monitor.sh:128 1 "${menv[@]}" HEALTHY_STATES=proposing postfiat-monitor
  echo 0 >"$m/state/last_alert"
  drive monitor monitor/postfiat-monitor.sh:121 2 "${menv[@]}" HEALTHY_STATES=proposing REMIND_MINUTES=1 postfiat-monitor
  drive monitor monitor/postfiat-monitor.sh:101 1 "${menv[@]}" postfiat-monitor
else
  skip monitor "postfiat-monitor not installed on this host"
fi

# ---- pft-integrity (both) ----
if have pft-integrity && [ -r /var/lib/pft-integrity/manifest.tsv ]; then
  i="$SCR/integrity"
  mkdir -p "$i/fail" "$i/pass"
  cp /var/lib/pft-integrity/manifest.tsv "$i/pass/manifest.tsv"
  # change the sha256 of the first bin: item (a FAIL finding naming a real installed file)
  awk -F'\t' -v OFS='\t' '!done && $1 ~ /^bin:/ && $2 == "sha256" { $3 = sprintf("%064d", 0); done = 1 } { print }' \
    "$i/pass/manifest.tsv" >"$i/fail/manifest.tsv"
  cmp -s "$i/pass/manifest.tsv" "$i/fail/manifest.tsv" && { echo "integrity: no bin: sha256 row to change"; FAILS=$((FAILS + 1)); }
  drive integrity integrity/pft-integrity.sh:347 2 env STATE_DIR="$i/fail" pft-integrity verify --notify
  echo FAIL >"$i/pass/last-notify"
  drive integrity integrity/pft-integrity.sh:349 1 env STATE_DIR="$i/pass" pft-integrity verify --notify
else
  skip integrity "pft-integrity or its manifest not installed on this host"
fi

# ---- pft-watchdog (sentry) ----
if have pft-watchdog && [ -r /var/lib/pft-watchdog/state.json ]; then
  w="$SCR/watchdog"
  mkdir -p "$w/state" "$w/spool"
  cp /var/lib/pft-watchdog/state.json "$w/state/"
  wenv=(env STATE_DIR="$w/state" SPOOL_DIR="$w/spool" PFT_MAINT_BIN=/nonexistent)
  sleep 2   # the copied last heartbeat is now older than the 1 s limit below
  drive watchdog watchdog/pft-watchdog.sh:244 1 "${wenv[@]}" STALE_AFTER_SEC=1 pft-watchdog check --notify
  drive watchdog watchdog/pft-watchdog.sh:221 1 "${wenv[@]}" pft-watchdog check --notify
else
  skip watchdog "pft-watchdog not installed on this host"
fi

# ---- pft-alertpath check (sentry) ----
if have pft-alertpath && [ -r /var/lib/pft-alertpath/state.json ]; then
  a="$SCR/alertpath"
  mkdir -p "$a/state" "$a/spool"
  cp /var/lib/pft-alertpath/state.json /var/lib/pft-alertpath/history.jsonl "$a/state/"
  aenv=(env STATE_DIR="$a/state" SPOOL_DIR="$a/spool" SINK_STATE=/var/lib/pft-alertpath/last.json PFT_MAINT_BIN=/nonexistent)
  sleep 2
  drive alertpath alertpath/pft-alertpath.sh:321 1 "${aenv[@]}" SNAP_STALE_SEC=1 WD_STALE_SEC=1 pft-alertpath check --notify
  drive alertpath alertpath/pft-alertpath.sh:310 1 "${aenv[@]}" pft-alertpath check --notify
else
  skip alertpath "pft-alertpath check runs on the sentry only (no state here)"
fi

# ---- pft-maint (both) ----
if have pft-maint; then
  mt="$SCR/maint"
  mkdir -p "$mt/dir" "$mt/wd"
  l="$(label_from /etc/pft-maint/maint.conf)"
  [ -n "$l" ] || l="$(label_from /etc/pft-watchdog/heartbeat.conf)"
  [ -n "$l" ] && printf 'NODE_LABEL=%s\n' "$l" >"$mt/wd/heartbeat.conf"
  mtenv=(env MAINT_DIR="$mt/dir" WD_CONF_DIR="$mt/wd")
  drive maint maint/pft-maint.sh:237 1 "${mtenv[@]}" pft-maint start --ttl 1 --reason "ntfyaudit capture" --no-sentry
  sleep 2
  drive maint maint/pft-maint.sh:266 1 "${mtenv[@]}" pft-maint tick
else
  skip maint "pft-maint not installed on this host"
fi

# ---- digest senders (host running ../alerts: Prometheus) ----
if curl -s -m 5 -o /dev/null http://127.0.0.1:9090/-/ready; then
  have pft-authwatch && dry authwatch/pft-authwatch.sh:256 authwatch digest pft-authwatch digest --dry-run --force
  have pft-valwatch && dry valwatch/pft-valwatch.sh:283 valwatch digest pft-valwatch digest --dry-run --force
  have pft-upstreamwatch && dry upstreamwatch/pft-upstreamwatch.sh:319 upstreamwatch digest \
    pft-upstreamwatch digest --dry-run --force
  if have pft-digest && [ -r /etc/pft-digest.env ]; then
    # the real pft-push reads the spools (read only); --dry-run never delivers or trims
    dry digest/pft_digest.py:305 digest deliver \
      bash -c 'set -a; . /etc/pft-digest.env; set +a; PFT_PUSH_BIN=/usr/local/bin/pft-push exec pft-digest send --dry-run --force'
  else
    skip digest "pft-digest not installed on this host"
  fi
else
  skip digest-senders "no Prometheus on this host (digests are built on the validator)"
fi

if [ -e "$NTFY_OUTBOX" ]; then
  echo "OUTBOX written: something ran the real pft-push ($(wc -l <"$NTFY_OUTBOX") lines)"
  FAILS=$((FAILS + 1))
  rc=2
fi
rm -rf "$SCR"
echo "RESULT drives=$DRIVES records=$(count) fails=$FAILS"
[ "${rc:-0}" = 2 ] && exit 2
[ "$FAILS" = 0 ]
