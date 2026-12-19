#!/usr/bin/env bash
# pft-push: the one way a script on this host may reach the operator's phone (quiet-alerts part 2).
# Policy (quiet-alerts/README.md): page only for emergencies, everything else goes into the one daily digest,
# a RESOLVED push only for an event whose page was sent, and a state that clears inside its hold is never pushed.
#
# Usage:
#   pft-push page --key KEY [--hold SEC] [--priority P] [--tags T] [--env FILE] TITLE MESSAGE
#       Call it on EVERY run while the condition is active. KEY's incident starts on the first call; the page is
#       sent once KEY has been active for SEC (default 0 = at once), and only once per incident.
#   pft-push page --resolve KEY [--priority P] [--tags T] [--env FILE] TITLE MESSAGE
#       The condition cleared. Sends TITLE/MESSAGE only if KEY's page was sent; a clear inside the hold (a blip)
#       or for a key that never paged sends nothing and spools nothing. Ends KEY's incident either way.
#   pft-push digest --source NAME TITLE MESSAGE
#       Append one line to the digest spool (no push). pft-digest prints it in the next daily message.
#   pft-push deliver [--priority P] [--tags T] [--env FILE] TITLE MESSAGE
#       Send now, no key and no hold (default priority low). Only for the one daily digest message (pft-digest).
#   pft-push spool show [--until EPOCH]      print spooled lines with time <= EPOCH (default now), TSV
#   pft-push spool trim --until EPOCH        drop spooled lines with time <= EPOCH (after the digest was sent)
#   pft-push status                          active keys (age, paged) and spool size
#   pft-push version
#
# Exit codes: 0 done (sent, held, already paged, suppressed, spooled); 1 the ntfy send failed (the incident stays
# active and unpaged, so the next call retries); 2 usage, config or preflight error (missing tool), nothing done.
#
# Environment:
#   PFT_PUSH_ENV    ntfy settings file, KEY=VALUE lines, read without sourcing (default /etc/postfiat-monitor.env):
#                   NTFY_SERVER, NTFY_TOPIC, optional NTFY_TOKEN. --env FILE overrides it per call.
#   PFT_PUSH_STATE  state dir (default /var/lib/pft-push): keys/<KEY>, spool.tsv, lock
#   PFT_PUSH_HOST   host label written into spool lines (default: HOST_LABEL, else "local")
#   PFT_PUSH_GAP    seconds without a call after which an UNPAGED incident starts over (default 1800): a host that
#                   was down or a script that stopped calling does not turn an old first-seen time into a page
#   PFT_PUSH_SPOOL_MAX  spool line cap, oldest dropped first (default 2000)
#   PFT_REDACT_BIN  redactor every title and message passes through before it leaves (../ntfyaudit; default: the
#                   repo copy ../ntfyaudit/redact_ntfyaudit.py if this script runs from a checkout, else
#                   /usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py; reads /etc/pft-ntfyaudit/context.json, and gets
#                   this call's NTFY_TOPIC/NTFY_TOKEN as NTFYAUDIT_SECRETS). Fail closed: if it is missing or fails,
#                   the field is replaced by a fixed "[... withheld: redactor unavailable]" text, never sent raw;
#                   priority and the page/resolve/hold logic are unchanged, so the page itself still arrives.
#   NTFY_OUTBOX     tests/drills: append "priority<TAB>title<TAB>message" to this file instead of sending
#   PFT_PUSH_NOW    tests: epoch seconds used as "now"
set -uo pipefail

VERSION="1.2.0"
STATE="${PFT_PUSH_STATE:-/var/lib/pft-push}"
ENV_FILE="${PFT_PUSH_ENV:-/etc/postfiat-monitor.env}"
HOST="${PFT_PUSH_HOST:-${HOST_LABEL:-local}}"
GAP="${PFT_PUSH_GAP:-1800}"
SPOOL_MAX="${PFT_PUSH_SPOOL_MAX:-2000}"
MSG_MAX=600
TOOLS="curl flock date mktemp tr awk sed head tail cut wc mv rm mkdir"
umask 027

die() { echo "pft-push: $*" >&2; exit 2; }
say() { echo "pft-push: $*"; }
usage() { sed -n '5,20p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

preflight() {
  local t
  for t in $TOOLS; do
    command -v "$t" >/dev/null 2>&1 || die "preflight: missing tool: $t"
  done
}

now() {
  if [ -n "${PFT_PUSH_NOW:-}" ]; then
    is_uint "$PFT_PUSH_NOW" || die "PFT_PUSH_NOW is not an epoch: $PFT_PUSH_NOW"
    echo "$PFT_PUSH_NOW"
  else
    date -u +%s
  fi
}
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
valid_key() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:@-]{0,127}$ ]]; }
one_line() { tr '\t\r\n' '   '; }   # spool/outbox fields are tab-separated, one record per line

lock() {
  mkdir -p "$STATE/keys" 2>/dev/null || die "cannot create state dir $STATE"
  exec 9>>"$STATE/lock" || die "cannot open $STATE/lock"
  flock -w 30 9 || die "state lock busy (30 s)"
}

read_env() {  # sets NTFY_SERVER NTFY_TOPIC NTFY_TOKEN from $ENV_FILE without executing it
  NTFY_SERVER=""; NTFY_TOPIC=""; NTFY_TOKEN=""
  [ -r "$ENV_FILE" ] || { echo "pft-push: ntfy env not readable: $ENV_FILE" >&2; return 2; }
  local k v
  while IFS='=' read -r k v; do
    k="${k#"${k%%[![:space:]]*}"}"; k="${k#export }"
    v="${v%$'\r'}"; v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    case "$k" in
      NTFY_SERVER) NTFY_SERVER="$v" ;;
      NTFY_TOPIC) NTFY_TOPIC="$v" ;;
      NTFY_TOKEN) NTFY_TOKEN="$v" ;;
    esac
  done < "$ENV_FILE"
  if [ -z "$NTFY_SERVER" ] || [ -z "$NTFY_TOPIC" ]; then
    echo "pft-push: NTFY_SERVER/NTFY_TOPIC not set in $ENV_FILE" >&2; return 2
  fi
}

# the repo copy next to this script (tests, a checkout) wins over the installed one only when PFT_REDACT_BIN is unset
REDACT_BIN="${PFT_REDACT_BIN:-}"
if [ -z "$REDACT_BIN" ]; then
  REDACT_BIN=/usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py
  _here="${BASH_SOURCE[0]%/*}"; [ "$_here" = "${BASH_SOURCE[0]}" ] && _here=.
  _repo_redact="$_here/../ntfyaudit/redact_ntfyaudit.py"
  [ -x "$_repo_redact" ] && REDACT_BIN="$_repo_redact"
fi
redact() {  # field text secrets -> stdout: text with sensitive values replaced; fail closed (never the raw text)
  local out
  if [ -x "$REDACT_BIN" ] && out="$(printf '%s' "$2" | NTFYAUDIT_SECRETS="$3" "$REDACT_BIN" --field "$1")"; then
    printf '%s' "$out"
  else
    echo "pft-push: redactor $REDACT_BIN missing or failed - $1 withheld" >&2
    printf '[%s withheld: redactor unavailable]' "$1"
  fi
}

send() {  # priority tags title message -> 0 sent, 1 send failed, 2 config error
  local prio="$1" tags="$2" title msg secrets=""
  # the topic and token of this call are secrets too; in outbox mode a missing env file only means none
  if read_env 2>/dev/null; then secrets="$NTFY_TOPIC"$'\n'"$NTFY_TOKEN"; fi
  title="$(redact title "$(printf '%s' "$3" | one_line)" "$secrets")"; msg="$(redact message "$4" "$secrets")"
  if [ -n "${NTFY_OUTBOX:-}" ]; then
    printf '%s\t%s\t%s\n' "$prio" "$title" "$(printf '%s' "$msg" | one_line)" >> "$NTFY_OUTBOX" || return 1
    return 0
  fi
  read_env || return 2
  local args=(-fsS -o /dev/null --max-time 15 -H "Title: $title" -H "Priority: $prio")
  [ -n "$tags" ] && args+=(-H "Tags: $tags")
  [ -n "$NTFY_TOKEN" ] && args+=(-H "Authorization: Bearer $NTFY_TOKEN")
  printf '%s' "$msg" | curl "${args[@]}" --data-binary @- "${NTFY_SERVER%/}/$NTFY_TOPIC" || return 1
}

# key state file: "first=<epoch> last=<epoch> paged=<0|1>"
load_key() {
  K_FIRST=""; K_LAST=""; K_PAGED=0
  local f="$STATE/keys/$1" w
  [ -f "$f" ] || return 1
  for w in $(head -n1 "$f"); do
    case "$w" in
      first=*) K_FIRST="${w#first=}" ;;
      last=*) K_LAST="${w#last=}" ;;
      paged=1) K_PAGED=1 ;;
    esac
  done
  if ! is_uint "$K_FIRST" || ! is_uint "$K_LAST"; then
    echo "pft-push: corrupt state for $1 (starting a new incident)" >&2
    K_FIRST=""; K_LAST=""; K_PAGED=0; return 1
  fi
}
save_key() {  # key first last paged
  local tmp
  tmp="$(mktemp "$STATE/keys/.$1.XXXXXX")" || die "cannot write state for $1"
  if ! { printf 'first=%s last=%s paged=%s\n' "$2" "$3" "$4" > "$tmp" && mv -f "$tmp" "$STATE/keys/$1"; }; then
    rm -f "$tmp"; die "cannot write state for $1"
  fi
}

cmd_page() {
  local key="" resolve="" hold=0 prio="" tags="" t
  while [ $# -gt 0 ]; do
    case "$1" in
      --key) [ $# -ge 2 ] || usage; key="$2"; shift 2 ;;
      --resolve) [ $# -ge 2 ] || usage; resolve="$2"; shift 2 ;;
      --hold) [ $# -ge 2 ] || usage; hold="$2"; shift 2 ;;
      --priority) [ $# -ge 2 ] || usage; prio="$2"; shift 2 ;;
      --tags) [ $# -ge 2 ] || usage; tags="$2"; shift 2 ;;
      --env) [ $# -ge 2 ] || usage; ENV_FILE="$2"; shift 2 ;;
      --) shift; break ;;
      -*) die "unknown option: $1" ;;
      *) break ;;
    esac
  done
  [ $# -eq 2 ] || die "page needs TITLE and MESSAGE"
  [ -n "$key" ] && [ -n "$resolve" ] && die "--key and --resolve are exclusive"
  [ -n "$key$resolve" ] || die "page needs --key KEY or --resolve KEY"
  valid_key "$key$resolve" || die "invalid key: $key$resolve (A-Z a-z 0-9 . _ : @ -, max 128)"
  is_uint "$hold" || die "--hold must be whole seconds: $hold"
  is_uint "$GAP" || die "PFT_PUSH_GAP must be whole seconds: $GAP"
  case "${prio:-x}" in x|min|low|default|high|urgent|[1-5]) ;; *) die "invalid --priority: $prio" ;; esac
  t="$(now)" || exit 2
  lock
  if [ -n "$resolve" ]; then
    if ! load_key "$resolve"; then
      rm -f "$STATE/keys/$resolve"
      say "resolve $resolve: no active incident, nothing sent"; return 0
    fi
    if [ "$K_PAGED" != 1 ]; then
      rm -f "$STATE/keys/$resolve"
      say "resolve $resolve: cleared after $((t - K_FIRST)) s without a page (blip), nothing sent"; return 0
    fi
    send "${prio:-default}" "${tags:-white_check_mark}" "$1" "$2"; local rc=$?
    [ $rc -eq 0 ] || { echo "pft-push: resolve $resolve: send failed (rc $rc), will retry" >&2; return $rc; }
    rm -f "$STATE/keys/$resolve"
    say "resolve $resolve: RESOLVED sent (page was sent)"; return 0
  fi
  if ! load_key "$key"; then
    K_FIRST="$t"; K_LAST="$t"; K_PAGED=0
  elif [ "$K_PAGED" != 1 ] && [ $((t - K_LAST)) -gt "$GAP" ]; then
    say "page $key: last call $((t - K_LAST)) s ago > gap $GAP s, new incident"
    K_FIRST="$t"; K_PAGED=0
  fi
  if [ "$K_PAGED" = 1 ]; then
    save_key "$key" "$K_FIRST" "$t" 1
    say "page $key: already paged $((t - K_FIRST)) s into the incident, nothing sent"; return 0
  fi
  local age=$((t - K_FIRST))
  if [ "$age" -lt "$hold" ]; then
    save_key "$key" "$K_FIRST" "$t" 0
    say "page $key: held ($age s of $hold s), nothing sent"; return 0
  fi
  send "${prio:-high}" "${tags:-rotating_light}" "$1" "$2"; local rc=$?
  if [ $rc -ne 0 ]; then
    save_key "$key" "$K_FIRST" "$t" 0
    echo "pft-push: page $key: send failed (rc $rc), will retry on the next call" >&2; return $rc
  fi
  save_key "$key" "$K_FIRST" "$t" 1
  say "page $key: PAGE sent after $age s"
}

cmd_digest() {
  local src=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --source) [ $# -ge 2 ] || usage; src="$2"; shift 2 ;;
      --) shift; break ;;
      -*) die "unknown option: $1" ;;
      *) break ;;
    esac
  done
  [ $# -eq 2 ] || die "digest needs TITLE and MESSAGE"
  valid_key "$src" || die "digest needs --source NAME (A-Z a-z 0-9 . _ : @ -)"
  if ! is_uint "$SPOOL_MAX" || [ "$SPOOL_MAX" -eq 0 ]; then die "PFT_PUSH_SPOOL_MAX must be > 0: $SPOOL_MAX"; fi
  local t title msg host
  t="$(now)" || exit 2
  title="$(printf '%s' "$1" | one_line)"
  msg="$(printf '%s' "$2" | one_line | cut -c1-"$MSG_MAX")"
  host="$(printf '%s' "$HOST" | one_line)"
  lock
  printf '%s\t%s\t%s\t%s\t%s\n' "$t" "$host" "$src" "$title" "$msg" >> "$STATE/spool.tsv" \
    || die "cannot append to $STATE/spool.tsv"
  local n
  n="$(wc -l < "$STATE/spool.tsv")"
  if [ "$n" -gt "$SPOOL_MAX" ]; then
    local tmp
    tmp="$(mktemp "$STATE/.spool.XXXXXX")" || die "cannot trim spool"
    if ! { tail -n "$SPOOL_MAX" "$STATE/spool.tsv" > "$tmp" && mv -f "$tmp" "$STATE/spool.tsv"; }; then
      rm -f "$tmp"; die "cannot trim spool"
    fi
    echo "pft-push: spool over $SPOOL_MAX lines, dropped the oldest $((n - SPOOL_MAX))" >&2
  fi
  say "digest $src: spooled for the next daily digest, nothing sent"
}

cmd_deliver() {
  local prio="" tags=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --priority) [ $# -ge 2 ] || usage; prio="$2"; shift 2 ;;
      --tags) [ $# -ge 2 ] || usage; tags="$2"; shift 2 ;;
      --env) [ $# -ge 2 ] || usage; ENV_FILE="$2"; shift 2 ;;
      --) shift; break ;;
      -*) die "unknown option: $1" ;;
      *) break ;;
    esac
  done
  [ $# -eq 2 ] || die "deliver needs TITLE and MESSAGE"
  case "${prio:-x}" in x|min|low|default|high|urgent|[1-5]) ;; *) die "invalid --priority: $prio" ;; esac
  send "${prio:-low}" "${tags:-newspaper}" "$1" "$2"; local rc=$?
  [ $rc -eq 0 ] || { echo "pft-push: deliver: send failed (rc $rc)" >&2; return $rc; }
  say "deliver: sent"
}

cmd_spool() {
  local sub="${1:-}" until=""
  [ $# -gt 0 ] && shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --until) [ $# -ge 2 ] || usage; until="$2"; shift 2 ;;
      *) die "unknown spool argument: $1" ;;
    esac
  done
  case "$sub" in
    show) [ -n "$until" ] || until="$(now)" || exit 2 ;;
    trim) [ -n "$until" ] || die "spool trim needs --until EPOCH" ;;
    *) usage ;;
  esac
  is_uint "$until" || die "--until must be an epoch: $until"
  lock
  local f="$STATE/spool.tsv"
  [ -f "$f" ] || { [ "$sub" = trim ] && say "spool trim: spool empty"; return 0; }
  if [ "$sub" = show ]; then
    awk -F'\t' -v u="$until" '
      NF == 5 && $1 ~ /^[0-9]+$/ { if ($1 + 0 <= u + 0) print; next }
      { bad++ }
      END { if (bad) printf "pft-push: spool: %d malformed line(s) skipped\n", bad > "/dev/stderr" }' "$f"
    return 0
  fi
  local tmp kept
  tmp="$(mktemp "$STATE/.spool.XXXXXX")" || die "cannot rewrite spool"
  awk -F'\t' -v u="$until" 'NF == 5 && $1 ~ /^[0-9]+$/ && $1 + 0 > u + 0' "$f" > "$tmp" \
    || { rm -f "$tmp"; die "cannot rewrite spool"; }
  kept="$(wc -l < "$tmp")"
  local before
  before="$(wc -l < "$f")"
  mv -f "$tmp" "$f" || { rm -f "$tmp"; die "cannot rewrite spool"; }
  say "spool trim: removed $((before - kept)) line(s) up to $until, kept $kept"
}

cmd_status() {
  local t f n=0
  t="$(now)" || exit 2
  lock
  for f in "$STATE"/keys/*; do
    [ -f "$f" ] || continue
    if load_key "${f##*/}"; then
      echo "key ${f##*/} age=$((t - K_FIRST))s last=$((t - K_LAST))s paged=$K_PAGED"
    fi
    n=$((n + 1))
  done
  echo "active keys: $n"
  echo "spool lines: $( [ -f "$STATE/spool.tsv" ] && wc -l < "$STATE/spool.tsv" || echo 0)"
}

main() {
  local cmd="${1:-}"
  [ $# -gt 0 ] && shift
  case "$cmd" in
    version|--version) echo "pft-push $VERSION"; return 0 ;;
    -h|--help|help|"") usage ;;
  esac
  preflight
  case "$cmd" in
    page) cmd_page "$@" ;;
    digest) cmd_digest "$@" ;;
    deliver) cmd_deliver "$@" ;;
    spool) cmd_spool "$@" ;;
    status) cmd_status ;;
    *) usage ;;
  esac
}

main "$@"
