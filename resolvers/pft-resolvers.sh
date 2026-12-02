#!/usr/bin/env bash
# pft-resolvers: move a Post Fiat validator or sentry host (Ubuntu 22.04, systemd 249 networkd + resolved, netplan from
# cloud-init, postfiatd in Docker) from its provider's DNS resolvers to DNSSEC-validating public resolvers (Quad9 +
# Cloudflare), with a byte-identical rollback. Never restarts, execs into or reconfigures the node container.
#
# Usage: pft-resolvers plan                 read-only: current state, the files apply would write, what it would do
#        sudo pft-resolvers apply --yes     inside an active pft-maint window; auto-rollback if verify fails
#        sudo pft-resolvers verify [--expect new|old]
#        sudo pft-resolvers rollback --yes  inside an active pft-maint window; then verifies the old state
#        pft-resolvers version
#
#  What apply writes (every touched path is backed up first, with its sha256, mode and owner):
#    RESOLVED_DROPIN   [Resolve] DNS=<RESOLVERS>, FallbackDNS= (none), Domains=~., DNSSEC=no (validation is done by the
#                      upstreams; the local stub forwards their SERVFAIL for bogus answers)
#    NETWORKD_DROPIN   [Network] DNS= (empty: clears the per-link resolvers netplan generated for IFACE). A netplan
#                      override cannot do this: netplan appends nameserver lists from later files.
#    container         only when the node container uses DIRECT nameservers (default bridge network): its
#                      Docker-generated resolv.conf (.ResolvConfPath) is rewritten in place (same inode, the
#                      container's glibc reloads it on change), and the pft-egress allowlist for that container is
#                      moved to the new resolvers through pft-egress's own reapply path. A container on Docker's
#                      embedded DNS that forwards to the host stub (ExtServers host(127.0.0.53)) needs nothing.
#  Then `networkctl reload`, `systemctl restart systemd-resolved`, and verify --expect new.
#
#  verify --expect new (default), one line per check, PASS / FAIL / INFO; exit 0 only if no FAIL:
#    files            both drop-ins exist with exactly the rendered content
#    resolvers        the resolvers systemd-resolved knows (global + every link) are exactly RESOLVERS
#    fallback         no fallback DNS servers are configured
#    ad:N             resolver N answers DNSSEC_GOOD with the AD flag (DO set)
#    bogus:N          resolver N returns SERVFAIL for DNSSEC_BAD
#    stub:good        the host path (getent, i.e. glibc -> 127.0.0.53) resolves DNSSEC_GOOD
#    stub:bogus       the host path refuses DNSSEC_BAD
#    name:NAME        every required node/tooling name resolves on the host path (from `pft-dnsaudit names`
#                     plus EXTRA_NAMES)
#    container        container resolver config: embedded DNS via the host stub, or direct nameservers == RESOLVERS
#    cpath:good/bogus the container's own resolver path, from its network namespace with the host's dig (nsenter -n):
#                     DNSSEC_GOOD NOERROR, DNSSEC_BAD SERVFAIL
#    egress           the container egress chain (CHAIN) permits port 53 only to RESOLVERS (direct mode: exactly them;
#                     embedded mode: no DNS rule at all, the host stub does the lookups)
#    started          INFO: the node container's StartedAt (apply/rollback refuse to finish if it changes)
#  verify --expect old (against the live backup, or after a rollback the newest rolled-back-* copy of it): every
#    backed-up path is byte-identical to its backup (or absent if it was absent), the
#    resolvers are exactly the pre-apply set, stub:good, name:NAME and the container path still resolve.
#
# Exit codes: 0 ok/PASS, 1 FAIL (apply: rolled back), 2 rollback failed, 3 usage/config error, 4 refused.
# Config: /etc/pft-resolvers.env (KEY=VALUE, read, never sourced; PFT_RS_CONF overrides): RESOLVERS
#   ("9.9.9.9 149.112.112.112 1.1.1.1 1.0.0.1"), IFACE (eth0), CONTAINER (auto: postfiatd or postfiatd-sentry),
#   CHAIN (PFT-EGRESS), EXTRA_NAMES, DNSSEC_GOOD (ietf.org), DNSSEC_BAD (dnssec-failed.org), DIG_TIMEOUT (3),
#   DIG_ATTEMPTS (3: a query is re-sent only after a TIMEOUT; any answer, right or wrong, is final)
# Env: STATE_DIR (/var/lib/pft-resolvers)  EGRESS_STATE_DIR (/var/lib/pft-egress)
#   Test hooks: PFT_RS_ROOT (prefix for every host path)  PFT_RS_DIG PFT_RS_GETENT PFT_RS_RESOLVECTL PFT_RS_DOCKER
#     PFT_RS_NSENTER PFT_RS_IPT PFT_RS_MAINT PFT_RS_SYSTEMCTL PFT_RS_NETWORKCTL PFT_RS_EGRESS PFT_RS_DNSAUDIT
#     PFT_RS_TEST=1 (no root needed)
# "A && B || C" is intended where C dies, rolls back or records a failure.
# shellcheck disable=SC2015
set -uo pipefail
umask 022
VERSION=1.0.0

R="${PFT_RS_ROOT:-}"
DIG="${PFT_RS_DIG:-dig}"
GETENT="${PFT_RS_GETENT:-getent}"
RESOLVECTL="${PFT_RS_RESOLVECTL:-resolvectl}"
DOCKER="${PFT_RS_DOCKER:-docker}"
NSENTER="${PFT_RS_NSENTER:-nsenter}"
IPT="${PFT_RS_IPT:-iptables}"
MAINT="${PFT_RS_MAINT:-pft-maint}"
SYSTEMCTL="${PFT_RS_SYSTEMCTL:-systemctl}"
NETWORKCTL="${PFT_RS_NETWORKCTL:-networkctl}"
EGRESS="${PFT_RS_EGRESS:-pft-egress}"
DNSAUDIT="${PFT_RS_DNSAUDIT:-pft-dnsaudit}"
STATE_DIR="${STATE_DIR:-/var/lib/pft-resolvers}"
EGRESS_STATE_DIR="${EGRESS_STATE_DIR:-/var/lib/pft-egress}"
RESOLVERS="9.9.9.9 149.112.112.112 1.1.1.1 1.0.0.1"; IFACE=eth0; CONTAINER=""; CHAIN=PFT-EGRESS; EXTRA_NAMES=""
DNSSEC_GOOD=ietf.org; DNSSEC_BAD=dnssec-failed.org; DIG_TIMEOUT=3; DIG_ATTEMPTS=3
DIG_PAUSE="${PFT_RS_DIG_PAUSE:-1}"
CONF="${PFT_RS_CONF:-/etc/pft-resolvers.env}"
if [ -f "$R$CONF" ]; then
  while IFS='=' read -r k v; do
    case "$k" in
      RESOLVERS|IFACE|CONTAINER|CHAIN|EXTRA_NAMES|DNSSEC_GOOD|DNSSEC_BAD|DIG_TIMEOUT|DIG_ATTEMPTS)
        v="${v%\"}"; v="${v#\"}"; printf -v "$k" '%s' "$v" ;;
    esac
  done < <(grep -E '^[A-Z_]+=' "$R$CONF")
fi
RESOLVED_DROPIN=/etc/systemd/resolved.conf.d/90-pft-resolvers.conf
NETWORKD_DROPIN="/etc/systemd/network/10-netplan-$IFACE.network.d/90-pft-resolvers.conf"
BK="$STATE_DIR/backup"

die() { printf 'pft-resolvers: %s\n' "$1" >&2; exit "${2:-3}"; }
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
is_ip4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
need_root() { [ "${PFT_RS_TEST:-0}" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root" 3; }
sorted() { tr ' ' '\n' <<<"$*" | grep . | sort -u | tr '\n' ' ' | sed 's/ $//'; }

for r in $RESOLVERS; do is_ip4 "$r" || die "RESOLVERS: '$r' is not an IPv4 address" 3; done
[ "$(wc -w <<<"$RESOLVERS")" -ge 2 ] || die "RESOLVERS: need at least 2" 3
[[ "$IFACE" =~ ^[a-z0-9]{1,15}$ ]] || die "IFACE: bad name '$IFACE'" 3

render_resolved() {
  printf '%s\n' "# pft-resolvers $VERSION: DNSSEC-validating upstreams (validation happens there; rollback: pft-resolvers rollback)" \
    "[Resolve]" "DNS=$RESOLVERS" "FallbackDNS=" "Domains=~." "DNSSEC=no"
}
render_networkd() {
  printf '%s\n' "# pft-resolvers $VERSION: drop the per-link resolvers netplan generated for $IFACE (global DNS= applies)" \
    "[Network]" "DNS="
}

# ---------- live state readers ----------
upstreams() { # distinct resolver addresses known to systemd-resolved (global + every link)
  "$RESOLVECTL" dns 2>/dev/null | sed -E 's/^[^:]*:[[:space:]]*//' | tr ' ' '\n' |
    sed -E 's/#.*$//; s/%.*$//' | grep -E '^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|[0-9a-fA-F:]*:[0-9a-fA-F:]+)$' | sort -u
}
fallbacks() { "$RESOLVECTL" status 2>/dev/null | awk '/^Global/ { g = 1; next } /^Link / { g = 0 } g && /Fallback DNS/'; }
dig_q() { # [pid|-] SERVER NAME FLAGS... -> "STATUS FLAGS TRIES" (FLAGS "-" when none; only a TIMEOUT is re-sent)
  local pid="$1" srv="$2" name="$3" out st fl n=0; shift 3
  while :; do
    n=$((n + 1))
    if [ "$pid" = - ]; then out="$("$DIG" +time="$DIG_TIMEOUT" +tries=1 "$@" "@$srv" "$name" A 2>/dev/null)"
    else out="$("$NSENTER" -t "$pid" -n -- "$DIG" +time="$DIG_TIMEOUT" +tries=1 "$@" "@$srv" "$name" A 2>/dev/null)"; fi
    st="$(sed -n -E 's/.*status: ([A-Z]+),.*/\1/p' <<<"$out" | head -1)"
    fl="$(sed -n -E 's/^;; flags: ([a-z ]*);.*/\1/p' <<<"$out" | head -1)"
    [ -z "$st" ] && [ "$n" -lt "$DIG_ATTEMPTS" ] && { sleep "$DIG_PAUSE"; continue; }
    break
  done
  fl="${fl// /,}"; printf '%s %s %s\n' "${st:-TIMEOUT}" "${fl:--}" "$n"
}
tries_note() { [ "$1" -gt 1 ] && printf ' (try %s of %s)' "$1" "$DIG_ATTEMPTS"; }
has_flag() { [[ ",$2," == *",$1,"* ]]; }
host_resolves() { timeout 15 "$GETENT" ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u | grep -c .; }
CPID=""; CRESOLV=""; CSTART=""; CMODE=""; C_NS=()
container_load() { # sets CONTAINER CPID CRESOLV (host path) CSTART CMODE (embedded|direct|other|none) C_NS
  local c i
  if [ -z "$CONTAINER" ]; then
    for c in postfiatd postfiatd-sentry; do
      [ "$("$DOCKER" inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] && { CONTAINER="$c"; break; }
    done
  fi
  CMODE=none; C_NS=()
  [ -n "$CONTAINER" ] || return 1
  i="$("$DOCKER" inspect -f '{{.State.Pid}}|{{.ResolvConfPath}}|{{.State.StartedAt}}' "$CONTAINER" 2>/dev/null)" || return 1
  IFS='|' read -r CPID CRESOLV CSTART <<<"$i"
  [ -n "$CRESOLV" ] && [ -r "$R$CRESOLV" ] || { CMODE=other; return 1; }
  mapfile -t C_NS < <(awk '$1 == "nameserver" { print $2 }' "$R$CRESOLV")
  if [ "${C_NS[*]}" = 127.0.0.11 ]; then
    if grep -Eq '^# ExtServers: \[host\(127\.0\.0\.53\)\]$' "$R$CRESOLV"; then CMODE=embedded; else CMODE=other; fi
  elif [ "${#C_NS[@]}" -gt 0 ] && ! printf '%s\n' "${C_NS[@]}" | grep -q '^127\.'; then CMODE=direct
  else CMODE=other; fi
  return 0
}
egress_dns() { "$IPT" -S "$CHAIN" 2>/dev/null | awk '/--dport 53( |$)/ { for (i = 1; i <= NF; i++) if ($i == "-d") { sub(/\/32$/, "", $(i + 1)); print $(i + 1) } }' | sort -u; }
egress_chain() { "$IPT" -S "$CHAIN" >/dev/null 2>&1; }
required_names() {
  { "$DNSAUDIT" names 2>/dev/null | awk 'NF == 2 { print $2 }'; tr ' ' '\n' <<<"$EXTRA_NAMES"; } | grep . | sort -u
}

# ---------- verify ----------
ROWS=()
row() { ROWS+=("$(printf '%s\t%s\t%s' "$1" "$2" "$3")"); }
names_rows() {
  local n cnt k=0
  while read -r n; do
    k=$((k + 1)); cnt="$(host_resolves "$n")"
    if [ "${cnt:-0}" -gt 0 ]; then row PASS "name:$n" "host path: $cnt address(es)"
    else row FAIL "name:$n" "host path: no address"; fi
  done < <(required_names)
  [ "$k" -gt 0 ] || row FAIL names "no required name derived (pft-dnsaudit names and EXTRA_NAMES both empty)"
}
cpath_rows() { # container path through its own nameservers
  local ns a="TIMEOUT -" b="TIMEOUT -" f=()
  [ "${#C_NS[@]}" -gt 0 ] && [ -n "$CPID" ] || { row FAIL cpath "node container not running or its resolv.conf is unreadable"; return; }
  grep -Eq '^options([[:space:]].*)?[[:space:]]trust-ad([[:space:]]|$)' "$R$CRESOLV" || f=(+noadflag)
  for ns in "${C_NS[@]}"; do a="$(dig_q "$CPID" "$ns" "$DNSSEC_GOOD" "${f[@]}")"; [ "${a%% *}" = TIMEOUT ] || break; done
  if [ "${a%% *}" = NOERROR ]; then row PASS cpath:good "container path: $DNSSEC_GOOD NOERROR"
  else row FAIL cpath:good "container path: $DNSSEC_GOOD ${a%% *}"; fi
  [ "${1:-new}" = old ] && return
  for ns in "${C_NS[@]}"; do b="$(dig_q "$CPID" "$ns" "$DNSSEC_BAD" "${f[@]}")"; [ "${b%% *}" = TIMEOUT ] || break; done
  if [ "${b%% *}" = SERVFAIL ]; then row PASS cpath:bogus "container path: $DNSSEC_BAD SERVFAIL"
  else row FAIL cpath:bogus "container path: $DNSSEC_BAD ${b%% *} (expected SERVFAIL)"; fi
}
verify_new() {
  local want have extra missing i r st fl n bad e
  want="$(sorted "$RESOLVERS")"
  if [ "$(cat "$R$RESOLVED_DROPIN" 2>/dev/null)" = "$(render_resolved)" ] && [ "$(cat "$R$NETWORKD_DROPIN" 2>/dev/null)" = "$(render_networkd)" ]; then
    row PASS files "$RESOLVED_DROPIN and $NETWORKD_DROPIN match the rendered content"
  else row FAIL files "a drop-in is missing or differs from the rendered content"; fi
  have="$(sorted "$(upstreams)")"
  extra="$(comm -13 <(tr ' ' '\n' <<<"$want") <(tr ' ' '\n' <<<"$have") | grep -c .)"
  missing="$(comm -23 <(tr ' ' '\n' <<<"$want") <(tr ' ' '\n' <<<"$have") | grep -c .)"
  if [ "$have" = "$want" ]; then row PASS resolvers "exactly the $(wc -w <<<"$want") configured resolvers: $want"
  else row FAIL resolvers "$extra unexpected and $missing missing resolver(s) (want: $want)"; fi
  if [ -z "$(fallbacks)" ]; then row PASS fallback "no fallback DNS servers"
  else row FAIL fallback "fallback DNS servers configured: $(fallbacks | sed -E 's/^[[:space:]]*//')"; fi
  i=0
  for r in $RESOLVERS; do
    i=$((i + 1))
    read -r st fl n <<<"$(dig_q - "$r" "$DNSSEC_GOOD" +dnssec)"
    if [ "$st" = NOERROR ] && has_flag ad "$fl"; then row PASS "ad:$i" "$r: AD on $DNSSEC_GOOD$(tries_note "$n")"
    else row FAIL "ad:$i" "$r: $DNSSEC_GOOD $st flags=$fl (expected NOERROR with ad)$(tries_note "$n")"; fi
    read -r bad fl n <<<"$(dig_q - "$r" "$DNSSEC_BAD" +dnssec)"
    if [ "$bad" = SERVFAIL ]; then row PASS "bogus:$i" "$r: SERVFAIL for $DNSSEC_BAD$(tries_note "$n")"
    else row FAIL "bogus:$i" "$r: $bad for $DNSSEC_BAD (expected SERVFAIL)$(tries_note "$n")"; fi
  done
  if [ "$(host_resolves "$DNSSEC_GOOD")" -gt 0 ] 2>/dev/null; then row PASS stub:good "host path resolves $DNSSEC_GOOD"
  else row FAIL stub:good "host path cannot resolve $DNSSEC_GOOD"; fi
  if [ "$(host_resolves "$DNSSEC_BAD")" -gt 0 ] 2>/dev/null; then row FAIL stub:bogus "host path returned an address for $DNSSEC_BAD"
  else row PASS stub:bogus "host path refuses $DNSSEC_BAD"; fi
  names_rows
  container_load
  case "$CMODE" in
    embedded) row PASS container "$CONTAINER: Docker embedded DNS forwarding to the host stub (ExtServers host(127.0.0.53))" ;;
    direct) if [ "$(sorted "${C_NS[*]}")" = "$want" ]; then row PASS container "$CONTAINER: direct nameservers are exactly the configured resolvers"
            else row FAIL container "$CONTAINER: ${#C_NS[@]} direct nameserver(s), not the configured resolvers"; fi ;;
    none) row FAIL container "node container not found or not running" ;;
    *) row FAIL container "$CONTAINER: resolver configuration not understood (${C_NS[*]:-no nameserver})" ;;
  esac
  cpath_rows new
  if ! egress_chain; then
    row FAIL egress "chain $CHAIN not present: container egress is not restricted"
  else
    e="$(sorted "$(egress_dns)")"
    if [ "$CMODE" = direct ] && [ "$e" = "$want" ]; then row PASS egress "$CHAIN permits 53 only to the configured resolvers"
    elif [ "$CMODE" = embedded ] && [ -z "$e" ]; then row PASS egress "$CHAIN permits no DNS: the container resolves through the host stub"
    else row FAIL egress "$CHAIN permits 53 to $(wc -w <<<"$e") address(es) that are not exactly the expected set"; fi
  fi
  row INFO started "$CONTAINER StartedAt ${CSTART:-unknown}"
}
verify_old() {
  local path present sha mode own cur pre
  [ -f "$R$1/manifest.tsv" ] || { row FAIL backup "no backup manifest in $1"; return; }
  while IFS=$'\t' read -r path present sha mode own; do
    if [ "$present" = 0 ]; then
      if [ -e "$R$path" ]; then row FAIL "restored:$path" "exists but was absent before apply"
      else row PASS "restored:$path" "absent, as before apply"; fi
    elif [ "$sha" = dir ]; then
      if [ -d "$R$path" ]; then row PASS "restored:$path" "directory present, as before apply"
      else row FAIL "restored:$path" "directory was present before apply and is gone"; fi
    else
      cur="$(sha256sum "$R$path" 2>/dev/null | cut -d' ' -f1)"
      if [ "$cur" = "$sha" ] && [ "$(stat -c '%a %U:%G' "$R$path")" = "$mode $own" ]; then
        row PASS "restored:$path" "byte-identical to the pre-apply copy (sha256 ${sha:0:16}...)"
      else row FAIL "restored:$path" "differs from the pre-apply copy"; fi
    fi
  done < "$R$1/manifest.tsv"
  pre="$(cat "$R$1/resolvers.pre" 2>/dev/null)"
  if [ -n "$pre" ] && [ "$(sorted "$(upstreams)")" = "$pre" ]; then row PASS resolvers "the $(wc -w <<<"$pre") pre-apply resolvers are back"
  else row FAIL resolvers "resolver set differs from the pre-apply set"; fi
  if [ "$(host_resolves "$DNSSEC_GOOD")" -gt 0 ] 2>/dev/null; then row PASS stub:good "host path resolves $DNSSEC_GOOD"
  else row FAIL stub:good "host path cannot resolve $DNSSEC_GOOD"; fi
  names_rows
  container_load
  cpath_rows old
  row INFO started "$CONTAINER StartedAt ${CSTART:-unknown}"
}
report() { # prints ROWS, returns 1 on any FAIL
  local r st ck nt nf=0 np=0
  for r in "${ROWS[@]}"; do
    IFS=$'\t' read -r st ck nt <<<"$r"; printf '[%s] %-28s %s\n' "$st" "$ck" "$nt"
    case "$st" in FAIL) nf=$((nf + 1)) ;; PASS) np=$((np + 1)) ;; esac
  done
  if [ "$nf" = 0 ]; then echo "RESULT: PASS - $np checks passed, 0 failed"; return 0; fi
  echo "RESULT: FAIL - $nf of $((np + nf)) checks failed"; return 1
}
old_backup() { # the live backup if one exists, else the newest rolled-back-* (verify --expect old after a rollback)
  local d
  if [ -f "$R$BK/manifest.tsv" ]; then echo "$BK"; return; fi
  d="$(find "$R$STATE_DIR" -maxdepth 1 -type d -name 'rolled-back-*' 2>/dev/null | sort | tail -1)"
  if [ -n "$d" ]; then echo "${d#"$R"}"; else echo "$BK"; fi
}
do_verify() {
  local b
  ROWS=()
  if [ "$1" = old ]; then b="${2:-$(old_backup)}"; row INFO backup "$b"; verify_old "$b"; else verify_new; fi
  report
}

# ---------- apply / rollback ----------
backup_one() { # PATH -> manifest line + copy
  local p="$1" d="$R$BK/files"
  if [ -e "$R$p" ]; then
    mkdir -p "$d$(dirname "$p")" && cp -p "$R$p" "$d$p" || return 1
    printf '%s\t1\t%s\t%s\t%s\n' "$p" "$(sha256sum "$R$p" | cut -d' ' -f1)" "$(stat -c '%a' "$R$p")" "$(stat -c '%U:%G' "$R$p")"
  else printf '%s\t0\t-\t-\t-\n' "$p"; fi
}
backup_dir() { # DIR -> manifest line: restored by presence only (created by apply -> removed by rollback)
  if [ -d "$R$1" ]; then printf '%s\t1\tdir\t-\t-\n' "$1"; else printf '%s\t0\tdir\t-\t-\n' "$1"; fi
}
write_file() { # PATH CONTENT (creates the parent directory, 0644)
  mkdir -p "$R$(dirname "$1")" && printf '%s\n' "$2" > "$R$1.pft-new" && chmod 644 "$R$1.pft-new" && mv -f "$R$1.pft-new" "$R$1"
}
container_resolv_render() { # rewrite the nameserver lines of the Docker file, keep everything else
  awk -v ns="$RESOLVERS" 'BEGIN { n = split(ns, a, " ") }
    $1 == "nameserver" { if (!done) { for (i = 1; i <= n; i++) print "nameserver " a[i]; done = 1 }; next } { print }' "$R$CRESOLV"
}
egress_state() { echo "$EGRESS_STATE_DIR/$CONTAINER.json"; }
reload_dns() {
  "$NETWORKCTL" reload >/dev/null 2>&1 || { log "networkctl reload failed"; return 1; }
  "$SYSTEMCTL" restart systemd-resolved || { log "restart systemd-resolved failed"; return 1; }
  sleep "${PFT_RS_SETTLE:-3}"
}
refuse_unless_window() {
  "$MAINT" active >/dev/null 2>&1 || die "REFUSED: no active pft-maint window (sudo pft-maint start --ttl 30m --reason ...)" 4
}
do_apply() {
  local m s0 s1 es
  need_root; refuse_unless_window
  container_load || die "REFUSED: node container not found or its resolv.conf is unreadable" 4
  if [ -f "$R$BK/manifest.tsv" ]; then
    ROWS=(); verify_new >/dev/null
    if report >/dev/null; then log "apply: already applied and verify passes - no change"; return 0; fi
    die "REFUSED: a backup from an earlier apply exists ($BK); run rollback first" 4
  fi
  [ "$CMODE" = embedded ] || [ "$CMODE" = direct ] || die "REFUSED: container resolver mode '$CMODE' not supported" 4
  if [ "$CMODE" = direct ] && egress_chain && [ ! -f "$R$(egress_state)" ]; then
    die "REFUSED: $CHAIN exists but $(egress_state) does not" 4
  fi
  s0="$CSTART"
  mkdir -p "$R$BK/files" || die "cannot create $BK" 3
  m="$R$BK/manifest.tsv"
  { backup_dir "$(dirname "$RESOLVED_DROPIN")" && backup_dir "$(dirname "$NETWORKD_DROPIN")" \
      && backup_one "$RESOLVED_DROPIN" && backup_one "$NETWORKD_DROPIN"; } > "$m.tmp" || die "backup failed" 3
  if [ "$CMODE" = direct ]; then
    { backup_one "$CRESOLV" && { [ -f "$R$(egress_state)" ] && backup_one "$(egress_state)" || true; }; } >> "$m.tmp" || die "backup failed" 3
  fi
  mv "$m.tmp" "$m"
  sorted "$(upstreams)" > "$R$BK/resolvers.pre"
  printf '%s\n' "$CONTAINER" "$CMODE" "$s0" > "$R$BK/container.pre"
  log "apply: backup of $(wc -l < "$m") path(s) in $BK; pre-apply resolvers: $(wc -w < "$R$BK/resolvers.pre")"
  write_file "$RESOLVED_DROPIN" "$(render_resolved)" && write_file "$NETWORKD_DROPIN" "$(render_networkd)" \
    || { log "apply: write failed"; do_rollback; return 1; }
  log "apply: wrote $RESOLVED_DROPIN and $NETWORKD_DROPIN"
  reload_dns || { do_rollback; return 1; }
  log "apply: networkd reloaded, systemd-resolved restarted"
  if [ "$CMODE" = direct ]; then
    es="$(egress_state)"
    container_resolv_render > "$R$BK/container-resolv.new" && cat "$R$BK/container-resolv.new" > "$R$CRESOLV" \
      || { log "apply: container resolv.conf rewrite failed"; do_rollback; return 1; }
    log "apply: $CONTAINER resolv.conf nameservers rewritten in place (same file, no restart)"
    if [ -f "$R$es" ]; then
      jq --arg r "$RESOLVERS" '.policy.resolvers = ($r | split(" ")) | .live_rules = []' "$R$es" > "$R$es.pft-new" \
        && mv -f "$R$es.pft-new" "$R$es" && "$EGRESS" reapply --container "$CONTAINER" \
        || { log "apply: pft-egress reapply failed"; do_rollback; return 1; }
      log "apply: pft-egress allowlist for $CONTAINER moved to the new resolvers (pft-egress reapply)"
    fi
  fi
  container_load; s1="$CSTART"
  if [ "$s1" != "$s0" ]; then log "apply: $CONTAINER StartedAt changed ($s0 -> $s1) - rolling back"; do_rollback; return 1; fi
  log "apply: verify --expect new"
  if do_verify new; then log "apply RESULT: PASS ($CONTAINER StartedAt unchanged: $s1)"; return 0; fi
  log "apply: verify FAILED - rolling back"; do_rollback; return 1
}
do_rollback() {
  local m path present sha mode own rc=0 cname cmode s0 ts es
  need_root
  m="$R$BK/manifest.tsv"
  [ -f "$m" ] || { log "rollback: no backup in $BK - nothing to restore"; return 2; }
  { read -r cname; read -r cmode; read -r s0; } < "$R$BK/container.pre"
  CONTAINER="$cname"
  # files first (deepest paths first so directories created by apply are empty when we get to them)
  while IFS=$'\t' read -r path present sha mode own; do
    if [ "$present" = 0 ]; then
      if [ -d "$R$path" ]; then rmdir "$R$path" 2>/dev/null || { log "rollback: $path not empty"; rc=2; }
      else rm -f "$R$path" || rc=2; fi
    elif [ "$sha" = dir ]; then :
    else
      # in place (keeps the inode: the container resolv.conf is a bind mount)
      cat "$R$BK/files$path" > "$R$path" && chmod "$mode" "$R$path" && chown "$own" "$R$path" 2>/dev/null \
        || [ "${PFT_RS_TEST:-0}" = 1 ] || { log "rollback: restore $path failed"; rc=2; }
    fi
  done < <(sort -t$'\t' -k1,1r "$m")
  reload_dns || rc=2
  if [ "$cmode" = direct ] && grep -q "^$EGRESS_STATE_DIR/$cname.json"$'\t1' "$m"; then
    es="$EGRESS_STATE_DIR/$cname.json"
    "$EGRESS" reapply --container "$cname" || { log "rollback: pft-egress reapply failed"; rc=2; }
    # reapply rewrites its state file; the chain is back on the old policy, so put the original bytes back too
    cmp -s "$R$BK/files$es" "$R$es" || { cat "$R$BK/files$es" > "$R$es" && log "rollback: $es re-restored after reapply"; }
    chmod "$(stat -c %a "$R$BK/files$es")" "$R$es"; chown "$(stat -c %U:%G "$R$BK/files$es")" "$R$es" 2>/dev/null || true
  fi
  log "rollback: restored $(wc -l < "$m") path(s); verify --expect old"
  do_verify old || rc=2
  container_load
  [ "$CSTART" = "$s0" ] || { log "rollback: $CONTAINER StartedAt changed ($s0 -> $CSTART)"; rc=2; }
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  mv "$R$BK" "$R$STATE_DIR/rolled-back-$ts" || rc=2
  if [ "$rc" = 0 ]; then log "rollback RESULT: PASS (backup kept as $STATE_DIR/rolled-back-$ts)"
  else log "rollback RESULT: FAIL"; fi
  return "$rc"
}

do_plan() {
  local have
  have="$(sorted "$(upstreams)")"
  container_load
  echo "host resolvers now: $(wc -w <<<"$have") ($([ "$have" = "$(sorted "$RESOLVERS")" ] && echo "already the configured set" || echo "not the configured set"))"
  echo "configured resolvers: $RESOLVERS"
  echo "container: ${CONTAINER:-none} mode=$CMODE StartedAt=${CSTART:-unknown}"
  echo "applied: $([ -f "$R$BK/manifest.tsv" ] && echo "yes (backup in $BK)" || echo no)"
  echo "--- would write $RESOLVED_DROPIN"; render_resolved
  echo "--- would write $NETWORKD_DROPIN"; render_networkd
  case "$CMODE" in
    direct) echo "--- container: rewrite the ${#C_NS[@]} nameserver line(s) of $CONTAINER's resolv.conf in place; move the $CHAIN DNS allowlist via pft-egress reapply" ;;
    embedded) echo "--- container: embedded DNS via the host stub - no container change" ;;
    *) echo "--- container: mode '$CMODE' - apply would refuse" ;;
  esac
  echo "then: networkctl reload; systemctl restart systemd-resolved; verify --expect new (auto-rollback on FAIL)"
}

cmd="${1:-}"; shift || true
YES=0; EXPECT=new
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=1 ;;
    --expect) EXPECT="${2:-}"; shift ;;
    *) die "unknown argument '$1'" 3 ;;
  esac
  shift
done
case "$cmd" in
  plan) do_plan ;;
  verify) case "$EXPECT" in new) do_verify new ;; old) need_root; do_verify old ;; *) die "--expect new|old" 3 ;; esac ;;
  apply) [ "$YES" = 1 ] || die "REFUSED: apply changes DNS on this host; add --yes" 4; do_apply ;;
  rollback) [ "$YES" = 1 ] || die "REFUSED: add --yes" 4; refuse_unless_window; do_rollback ;;
  version) echo "pft-resolvers $VERSION" ;;
  *) die "usage: pft-resolvers plan | apply --yes | verify [--expect new|old] | rollback --yes | version" 3 ;;
esac
