#!/usr/bin/env bash
# shellcheck disable=SC2015 # ok() always returns 0, so `test && ok ... || bad ...` is an if/else
# limitwatch drill: prove on real netfilter that pft-limitwatch counts the 2559 limit rules when they drop, and only
# then. Everything runs in two throwaway network namespaces joined by a veth pair (lw-cli -> lw-srv); the host's own
# ruleset, interfaces and the nodes are never touched (the host's `iptables-save`/`ip6tables-save` without counters is
# hashed before and after and must be identical).
#
# lw-srv carries the production rule shapes (../../dockeruser, `ufw limit 2559/tcp`):
#   v4 INPUT -> DOCKER-USER: ESTABLISHED accept, connlimit-above 50/32 DROP, NEW limit 100/s burst 50 ACCEPT, NEW DROP
#      (+ a DOCKER chain ACCEPT for 2559, so limitwatch expects the docker_user layer on v4)
#   v6 INPUT -> ufw6-user-input: recent --set, recent --update 30 s hitcount 6 -> ufw6-user-limit (REJECT),
#      -> ufw6-user-limit-accept (ACCEPT)
# and a TCP listener on [::]:2559 (dual-stack). Phases, each followed by `pft-limitwatch collect` run INSIDE lw-srv:
#   0 control:   5 v4 + 3 v6 connections, 2 s apart -> exit 0, every drop counter 0, layer_ok 1
#   1 v4 burst:  600 v4 SYNs as fast as possible     -> docker_user new_drop > 0
#   2 v4 hold:   70 concurrent v4 connections held   -> docker_user connlimit_drop > 0
#   3 v6 burst:  20 v6 connections within 30 s       -> ufw recent_limit > 0
#   4 reset:     flush + re-add the v4 chain          -> counter_resets_total > 0 for the rules that had counted
# Usage: sudo bash limitwatch/drill/netns-drill.sh     exit 0 PASS, 1 FAIL, 2 setup error
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LW="$(dirname "$HERE")"
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
for t in ip iptables ip6tables iptables-save ip6tables-save python3 sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
SRV=lw-srv CLI=lw-cli
WORK="$(mktemp -d /run/lw-drill.XXXXXX)" || exit 2
fails=0
say() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
ok() { say "CHECK ok   $*"; }
bad() { say "CHECK FAIL $*"; fails=$((fails + 1)); }
# the host's rules without counters (chain headers carry [pkts:bytes] too) and without fail2ban's ban list, which
# changes on its own whenever an SSH scanner is banned/unbanned
host_rules() {
  { iptables-save; ip6tables-save; } 2>/dev/null | sed -E 's/\[[0-9]+:[0-9]+\]//g' | grep -vE '^#|^-A f2b-' \
    | sha256sum | cut -c1-64
}
stop_ns_procs() { # every process still inside lw-srv/lw-cli (the listener), so nothing outlives the drill
  local ns pid
  for ns in "$SRV" "$CLI"; do
    for pid in $(ip netns pids "$ns" 2>/dev/null); do kill "$pid" 2>/dev/null; done
  done
}
cleanup() {
  stop_ns_procs
  ip netns del "$SRV" 2>/dev/null
  ip netns del "$CLI" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
in_srv() { ip netns exec "$SRV" "$@"; }
in_cli() { ip netns exec "$CLI" "$@"; }

say "limitwatch netns drill; limitwatch sha256: $(sha256sum < "$LW/pft-limitwatch.sh" | cut -c1-64) (sh) $(sha256sum < "$LW/limitwatch_lib.py" | cut -c1-64) (lib)"
before="$(host_rules)"
say "host ruleset (no counters) sha256 before: $before"
ip netns list | grep -qE "^($SRV|$CLI)( |$)" && { echo "namespace $SRV/$CLI already exists" >&2; exit 2; }
ip netns add "$SRV" && ip netns add "$CLI" || exit 2
ip link add lw-s netns "$SRV" type veth peer name lw-c netns "$CLI" || exit 2
in_srv ip link set lo up; in_cli ip link set lo up
in_srv ip addr add 10.59.59.1/30 dev lw-s; in_cli ip addr add 10.59.59.2/30 dev lw-c
in_srv ip -6 addr add fd59::1/64 dev lw-s nodad; in_cli ip -6 addr add fd59::2/64 dev lw-c nodad
in_srv ip link set lw-s up; in_cli ip link set lw-c up

v4_rules() {
  in_srv iptables -N DOCKER 2>/dev/null; in_srv iptables -F DOCKER
  in_srv iptables -A DOCKER -d 10.59.59.1/32 -p tcp -m tcp --dport 2559 -j ACCEPT
  in_srv iptables -N DOCKER-USER 2>/dev/null; in_srv iptables -F DOCKER-USER
  in_srv iptables -A DOCKER-USER -p tcp -m tcp --dport 2559 -m state --state RELATED,ESTABLISHED -j ACCEPT
  in_srv iptables -A DOCKER-USER -p tcp -m tcp --dport 2559 -m connlimit --connlimit-above 50 --connlimit-mask 32 --connlimit-saddr -j DROP
  in_srv iptables -A DOCKER-USER -p tcp -m tcp --dport 2559 -m state --state NEW -m limit --limit 100/sec --limit-burst 50 -j ACCEPT
  in_srv iptables -A DOCKER-USER -p tcp -m tcp --dport 2559 -m state --state NEW -j DROP
  in_srv iptables -A DOCKER-USER -j RETURN
}
v4_rules
in_srv iptables -A INPUT -p tcp --dport 2559 -j DOCKER-USER
in_srv ip6tables -N ufw6-user-input; in_srv ip6tables -N ufw6-user-limit; in_srv ip6tables -N ufw6-user-limit-accept
in_srv ip6tables -A ufw6-user-input -p tcp -m tcp --dport 2559 -m conntrack --ctstate NEW -m recent --set --name DEFAULT --mask ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff --rsource
in_srv ip6tables -A ufw6-user-input -p tcp -m tcp --dport 2559 -m conntrack --ctstate NEW -m recent --update --seconds 30 --hitcount 6 --name DEFAULT --mask ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff --rsource -j ufw6-user-limit
in_srv ip6tables -A ufw6-user-input -p tcp -m tcp --dport 2559 -j ufw6-user-limit-accept
in_srv ip6tables -A ufw6-user-limit -j REJECT --reject-with icmp6-port-unreachable
in_srv ip6tables -A ufw6-user-limit-accept -j ACCEPT
in_srv ip6tables -A INPUT -p tcp --dport 2559 -m conntrack --ctstate NEW -j ufw6-user-input
say "lw-srv rules (2559 only):"
{ in_srv iptables-save -t filter; in_srv ip6tables-save -t filter; } | grep -E -- '--dport 2559|user-limit' | sed 's/^/    /'

# listener: one thread per connection that waits for the client's EOF, then closes. A connection the client holds
# stays ESTABLISHED (connlimit counts it); one the client closes is closed on both sides (connlimit does not).
ip netns exec "$SRV" python3 -I -c '
import socket, threading
def serve(c):
    try:
        while c.recv(4096):
            pass
    except OSError:
        pass
    c.close()
s = socket.socket(socket.AF_INET6); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0); s.bind(("::", 2559)); s.listen(1024)
while True:
    c, _ = s.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
' </dev/null &
LPID=$!
sleep 1

# client helper: N connections to ADDR, SPACING seconds apart (0 = as fast as possible), HOLD = keep them open
connect() { # ADDR N SPACING HOLD
  in_cli python3 -I - "$@" <<'PY'
import socket, sys, time
addr, n, spacing, hold = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4] == "1"
fam = socket.AF_INET6 if ":" in addr else socket.AF_INET
ok = fail = 0
held = []
for _ in range(n):
    c = socket.socket(fam); c.settimeout(0.5 if spacing == 0 else 2)
    try:
        c.connect((addr, 2559)); ok += 1
        if hold: held.append(c)
        else: c.close()
    except OSError:
        fail += 1; c.close()
    if spacing: time.sleep(spacing)
print(f"connect {addr} n={n} spacing={spacing} hold={int(hold)}: ok={ok} failed={fail}")
if hold: time.sleep(2)
PY
}

STATE="$WORK/state"; mkdir -p "$STATE"
collect() { # PHASE -> $WORK/PHASE.prom, rc in $WORK/PHASE.rc
  in_srv env PFT_LW_CONF=/nonexistent PFT_LW_LIB="$LW/limitwatch_lib.py" HOST_LABEL=drill STATE_DIR="$STATE" \
    bash "$LW/pft-limitwatch.sh" collect >"$WORK/$1.prom" 2>"$WORK/$1.err"
  echo $? >"$WORK/$1.rc"
  say "collect after phase $1: exit $(cat "$WORK/$1.rc")"
  grep -E '^pft_limitwatch_(up|layer_expected|layer_ok|rule_packets_total|counter_resets_total)\{' "$WORK/$1.prom" \
    | grep -vE 'counter_resets_total.*\} 0$' | sed 's/^/    /'
}
get() { # PHASE METRIC LABEL-SUBSTRING -> value or "absent"
  local v; v="$(grep -E "^pft_limitwatch_$2\{[^}]*$3[^}]*\} " "$WORK/$1.prom" | awk '{print $2}')"; echo "${v:-absent}"
}

say "== phase 0 control: 5 v4 + 3 v6 connections, 2 s apart"
connect 10.59.59.1 5 2 0; connect fd59::1 3 2 0
collect 0
[ "$(cat "$WORK/0.rc")" = 0 ] && ok "control: collect exit 0" || bad "control: collect exit $(cat "$WORK/0.rc")"
for r in connlimit_drop new_drop; do
  v="$(get 0 rule_packets_total "family=\"v4\",layer=\"docker_user\",rule=\"$r\"")"
  [ "$v" = 0 ] && ok "control: v4 $r = 0" || bad "control: v4 $r = $v"
done
v="$(get 0 rule_packets_total 'family="v6",layer="ufw",rule="recent_limit"')"
[ "$v" = 0 ] && ok "control: v6 recent_limit = 0" || bad "control: v6 recent_limit = $v"
v="$(get 0 rule_packets_total 'family="v4",layer="docker_user",rule="new_accept"')"
[ "$v" = 5 ] && ok "control: v4 new_accept = 5 (each control SYN counted once)" || bad "control: v4 new_accept = $v (want 5)"
for fl in 'family="v4",layer="docker_user"' 'family="v6",layer="ufw"'; do
  [ "$(get 0 layer_expected "$fl")" = 1 ] && [ "$(get 0 layer_ok "$fl")" = 1 ] && ok "control: $fl expected 1 ok 1" || bad "control: $fl not expected+ok"
done
sleep 31 # let the v6 recent window of the control connections expire

say "== phase 1 v4 burst: 600 SYNs as fast as possible"
connect 10.59.59.1 600 0 0
collect 1
v="$(get 1 rule_packets_total 'family="v4",layer="docker_user",rule="new_drop"')"
[ "$v" != absent ] && [ "$v" -gt 0 ] && ok "burst: v4 new_drop = $v > 0" || bad "burst: v4 new_drop = $v"
v="$(get 1 rule_packets_total 'family="v6",layer="ufw",rule="recent_limit"')"
[ "$v" = 0 ] && ok "burst: v6 recent_limit still 0 (v4-only burst)" || bad "burst: v6 recent_limit = $v"
sleep 2

say "== phase 2 v4 hold: 70 concurrent connections, 0.05 s apart (under the NEW rate)"
before_cl="$(get 1 rule_packets_total 'family="v4",layer="docker_user",rule="connlimit_drop"')"
connect 10.59.59.1 70 0.05 1
collect 2
v="$(get 2 rule_packets_total 'family="v4",layer="docker_user",rule="connlimit_drop"')"
[ "$v" != absent ] && [ "$v" -gt "$before_cl" ] && ok "hold: v4 connlimit_drop $before_cl -> $v" || bad "hold: v4 connlimit_drop $before_cl -> $v"

say "== phase 3 v6 burst: 20 connections 0.2 s apart (within 30 s, hitcount 6)"
connect fd59::1 20 0.2 0
collect 3
v="$(get 3 rule_packets_total 'family="v6",layer="ufw",rule="recent_limit"')"
[ "$v" != absent ] && [ "$v" -gt 0 ] && ok "v6 burst: ufw recent_limit = $v > 0" || bad "v6 burst: ufw recent_limit = $v"
[ "$(cat "$WORK/3.rc")" = 0 ] && ok "v6 burst: collect exit 0 (all rules still present)" || bad "v6 burst: collect exit $(cat "$WORK/3.rc")"

say "== phase 4 reset: flush and re-add the v4 DOCKER-USER chain (counters restart at 0)"
v4_rules
collect 4
for r in new_accept new_drop connlimit_drop; do
  v="$(get 4 counter_resets_total "family=\"v4\",layer=\"docker_user\",rule=\"$r\"")"
  [ "$v" = 1 ] && ok "reset: v4 $r counter_resets_total = 1" || bad "reset: v4 $r counter_resets_total = $v"
done
v="$(get 4 counter_resets_total 'family="v6",layer="ufw",rule="recent_limit"')"
[ "$v" = 0 ] && ok "reset: v6 recent_limit counter_resets_total = 0 (not flushed)" || bad "reset: v6 recent_limit resets = $v"

leak=0
for p in 0 1 2 3 4; do
  if grep -qE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|fd59|lw-[sc]' "$WORK/$p.prom"; then bad "phase $p textfile has an address/interface"; leak=1; fi
done
[ "$leak" = 0 ] && ok "no address or interface text in any of the 5 textfiles"
kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null
stop_ns_procs; sleep 1
left="$(ip netns pids "$SRV" 2>/dev/null | wc -l)"
ip netns del "$SRV"; ip netns del "$CLI"
after="$(host_rules)"
say "host ruleset (no counters) sha256 after:  $after"
[ "$before" = "$after" ] && ok "host ruleset unchanged" || bad "host ruleset changed"
ip netns list | grep -qE "^($SRV|$CLI)( |$)" && bad "namespaces left behind" || ok "namespaces removed"
[ "$left" = 0 ] && ok "no process left in the namespaces" || bad "$left process(es) left in $SRV"
pgrep -f 'bind\(\("::", 2559\)\)' >/dev/null && bad "drill listener still running" || ok "drill listener gone"
if [ "$fails" = 0 ]; then say "RESULT: PASS"; exit 0; fi
say "RESULT: FAIL ($fails check(s))"; exit 1
