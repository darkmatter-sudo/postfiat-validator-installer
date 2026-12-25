#!/usr/bin/env bash
# Host-side helper of drill/dropin-migrate.sh (task_94a2), run as root on each host:
#   bash dropin-probe.sh scan          pft-sockwatch check --redact while a held logship-style probe is open
#   bash dropin-probe.sh scan-no-dropin  the same check with ALLOW_D pointed at an empty dir (live negative control;
#                                      a temporary copy of /etc/pft-sockwatch.env, nothing installed is changed;
#                                      PUBLIC_PORTS adds 19532 so --redact prints the finding's port)
#   bash dropin-probe.sh migrate-main  remove the hand-added 'outbound tcp 19532 curl' line (and its comment line
#                                      and the blank lines left at the end) from /etc/pft-sockwatch.allow; prints diff -u
# The held probe is the check timer's curl (same certs, same peer journal-remote, TCP 19532) requesting 2000 URLs in
# a row (journal-remote closes each connection after its reply, so a new curl flow opens every ~70 ms
# for up to 2 min) instead of the ~0.2 s of one 'pft-logship check'. The check reads ss through SS=<wrapper> that
# keeps the real ss output, and is repeated (max 5) until that output holds the probe row.
# The peer address is read from /etc/pft-logship.env and never printed by this script.
set -uo pipefail
export LC_ALL=C
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 3; }
MODE="${1:-}"
ALLOW="${SW_ALLOW:-/etc/pft-sockwatch.allow}"   # SW_ALLOW: dry-test migrate-main on a copy
W="$(mktemp -d -p /root sw-dropin-probe.XXXXXX)"   # /run and /tmp are noexec; the ss hook must run
CP=""
cleanup() { [ -z "$CP" ] || kill "$CP" 2>/dev/null; wait 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT

scan() { # [SW_CONF] -> held probe open; up to 5 checks until the check's own ss output holds the probe row
  local peer a seen=0 rc=0 out t=/etc/pft-logship/tls
  peer="$(sed -n 's/^PEER_ADDR=//p' /etc/pft-logship.env | tail -1 | tr -d "\"'")"
  [ -n "$peer" ] || { echo "PEER_ADDR missing in /etc/pft-logship.env" >&2; return 3; }
  # SS hook: the real ss, its output kept, so the transcript shows what this very check read
  printf '#!/bin/bash\nset -o pipefail\nss "$@" | tee -a %q\n' "$W/ss.out" > "$W/ss-tee"; chmod 700 "$W/ss-tee"
  curl -s -o /dev/null --max-time 120 --cacert "$t/ca.crt" --cert "$t/host.crt" --key "$t/host.key" \
    "https://$peer:19532/?[1-2000]" & CP=$!
  sleep 1
  for a in 1 2 3 4 5; do
    : > "$W/ss.out"
    if [ -n "${1:-}" ]; then out="$(SS="$W/ss-tee" SW_CONF="$1" pft-sockwatch check --redact 2>&1)"; rc=$?
    else out="$(SS="$W/ss-tee" pft-sockwatch check --redact 2>&1)"; rc=$?; fi
    seen="$(grep -c ':19532 .*"curl"' "$W/ss.out")"
    echo "attempt $a: probe rows in this check's own ss output: $seen"
    grep ':19532 .*"curl"' "$W/ss.out" | sed -E 's/  +/ /g; s/^/  ss: /'
    printf '%s\n' "$out" | sed 's/^/  /'; echo "  check rc=$rc"
    [ "$seen" -ge 1 ] && break
  done
  kill "$CP" 2>/dev/null; wait "$CP" 2>/dev/null; CP=""
  echo "SCAN attempts=$a seen=$seen rc=$rc"
}

case "$MODE" in
  scan) scan ;;
  scan-no-dropin)
    # PUBLIC_PORTS only changes --redact's display, so the finding shows port=19532 instead of <port>
    cp /etc/pft-sockwatch.env "$W/env"; mkdir -m 755 "$W/empty.d"
    printf 'ALLOW_D=%s\nPUBLIC_PORTS="22 2559 19532"\n' "$W/empty.d" >> "$W/env"; chmod 600 "$W/env"
    echo "temporary env = /etc/pft-sockwatch.env + ALLOW_D=<empty dir> + PUBLIC_PORTS=\"22 2559 19532\" (installed files unchanged)"
    scan "$W/env" ;;
  migrate-main)
    n="$(grep -cx 'outbound tcp 19532 curl' "$ALLOW")"
    if [ "$n" = 0 ]; then echo "no hand-added line in $ALLOW (already migrated)"; exit 0; fi
    [ "$n" = 1 ] || { echo "$n matching lines in $ALLOW - stopping" >&2; exit 3; }
    # drop the rule, the comment line right above it if it names pft-logship, then trailing blank lines
    awk '{ l[NR] = $0 } END {
           for (i = 1; i <= NR; i++) if (l[i] == "outbound tcp 19532 curl") { drop[i] = 1; if (i > 1 && l[i-1] ~ /^#.*pft-logship/) drop[i-1] = 1 }
           last = NR; while (last > 0 && (drop[last] || l[last] ~ /^[[:space:]]*$/)) last--
           for (i = 1; i <= last; i++) if (!drop[i]) print l[i] }' "$ALLOW" > "$W/new"
    diff -U1 --label "$ALLOW (before)" --label "$ALLOW (after)" "$ALLOW" "$W/new"
    cat "$W/new" > "$ALLOW"   # same inode, owner and mode
    echo "migrated: $(grep -cx 'outbound tcp 19532 curl' "$ALLOW") rule line(s) left; $(stat -c '%a %U:%G' "$ALLOW")" ;;
  *) echo "usage: dropin-probe.sh scan|scan-no-dropin|migrate-main" >&2; exit 3 ;;
esac
