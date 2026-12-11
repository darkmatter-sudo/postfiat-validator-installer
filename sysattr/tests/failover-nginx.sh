#!/usr/bin/env bash
# Real-nginx test of the file fix/pft-sentry-upstream.sh renders: a separate nginx instance (own prefix, high
# loopback ports, stream module) proxies to two tiny TCP servers that answer DIRECT / BACKUP. It proves:
#   1. direct upstream up      -> clients reach DIRECT (the docker-proxy path is not used)
#   2. direct upstream stopped -> clients reach BACKUP (nginx fails over to the docker-proxy path)
#   3. stale address (container re-created on a new IP, nothing listens on the old one) -> BACKUP
# Nothing outside the scratch dir is touched; needs nginx with ngx_stream_module and python3.
# Usage: bash sysattr/tests/failover-nginx.sh [path/to/pft-sentry-upstream.sh]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="$(readlink -f "${1:-$HERE/../fix/pft-sentry-upstream.sh}")"
NGX="$(command -v nginx || echo /usr/sbin/nginx)"
MOD="${NGINX_STREAM_MODULE:-/usr/lib/nginx/modules/ngx_stream_module.so}"
if [ ! -x "$NGX" ] || [ ! -r "$MOD" ]; then echo "SKIP nginx or stream module missing"; exit 2; fi
W="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}")" || exit 2
chmod 755 "$W"
PIDS=()
cleanup() {
  [ -f "$W/nginx.pid" ] && kill "$(cat "$W/nginx.pid")" 2>/dev/null
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done
  sleep 0.3; rm -rf "$W"
}
trap cleanup EXIT
LP=$((32000 + RANDOM % 1000)); DP=$((LP + 1000)); BP=$((LP + 2000))

serve() { # PORT WORD -> pid
  python3 -I -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(16)
while True:
    c, _ = s.accept(); c.sendall(sys.argv[2].encode() + b"\n"); c.close()' "$1" "$2" </dev/null >/dev/null 2>&1 &
  PIDS+=("$!")
}
ask() { python3 -I -c '
import socket, sys
try:
    c = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=8); print(c.recv(64).decode().strip() or "EMPTY")
except OSError as e:
    print("ERR", e)' "$1"; }

start_nginx() { # IP
  mkdir -p "$W/logs" "$W/streams.d"
  STUB_IP="$1" DOCKER="$W/docker" PEER_PORT="$DP" FALLBACK="127.0.0.1:$BP" LISTEN_PORT="127.0.0.1:$LP" \
    "$TOOL" render >"$W/streams.d/peer.conf" || return 1
  [ -f "$W/nginx.pid" ] && { kill "$(cat "$W/nginx.pid")"; sleep 0.5; }
  # nginx < 1.19.5 has no -e: unprivileged start prints one alert about the default error log, then uses ours
  "$NGX" -p "$W/" -c "$W/nginx.conf" 2>>"$W/logs/start.err"
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$W/nginx.pid" ] && return 0; sleep 0.2; done
  cat "$W/logs/start.err" "$W/logs/error.log" 2>/dev/null; return 1
}
# shellcheck disable=SC2016  # $STUB_IP is expanded by the stub at run time
printf '#!/bin/sh\necho "$STUB_IP "\n' >"$W/docker"; chmod 755 "$W/docker"
cat >"$W/nginx.conf" <<EOF
load_module $MOD;
pid $W/nginx.pid;
error_log $W/logs/error.log warn;
daemon on;
events { worker_connections 64; }
stream { include $W/streams.d/*.conf; }
EOF

FAILS=0
check() { # NAME WANT GOT
  if [ "$3" = "$2" ]; then echo "ok $1 (got $3)"; else echo "FAIL $1: want $2, got $3"; FAILS=$((FAILS + 1)); fi
}
serve "$DP" DIRECT; serve "$BP" BACKUP; sleep 0.5
if [ "$(ask "$DP")" != DIRECT ] || [ "$(ask "$BP")" != BACKUP ]; then echo "FAIL stub servers did not answer"; exit 1; fi
start_nginx 127.0.0.1 || { echo "FAIL nginx did not start"; exit 1; }
echo "rendered upstream: $(grep -E '^ +server ' "$W/streams.d/peer.conf" | sed 's/^ *//' | paste -sd '|' -)"
check direct_upstream_used DIRECT "$(ask "$LP")"
check direct_upstream_used_again DIRECT "$(ask "$LP")"
kill "${PIDS[0]}"; sleep 0.5
check direct_down_fails_over_to_backup BACKUP "$(ask "$LP")"
serve "$DP" DIRECT; sleep 0.5
start_nginx 127.0.0.3 || { echo "FAIL nginx restart"; exit 1; }
check stale_address_fails_over_to_backup BACKUP "$(ask "$LP")"
echo "nginx error.log upstream lines: $(grep -c 'upstream' "$W/logs/error.log" 2>/dev/null || true)"
echo "RESULT $((4 - FAILS))/4 passed"
[ "$FAILS" -eq 0 ]
