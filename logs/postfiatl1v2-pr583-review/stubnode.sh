#!/bin/sh
# Negative-control node binary for the PR #583 review (task_3fd9).
# Every command is passed to the real node ($REAL_NODE) EXCEPT `rpc ... blocks`,
# which misbehaves according to $STUB_MODE:
#   fail     exit 3 with a message on stderr, nothing on stdout
#   sleep    sleep 30 s (longer than the doctor's --command-timeout-seconds)
#   okfalse  exit 0 with an {"ok": false, ...} envelope
#   notlist  exit 0 with {"ok": true, "result": {...}} (result is not a list)
real=${REAL_NODE:?REAL_NODE unset}
if [ "${1:-}" = rpc ]; then
  for a in "$@"; do
    [ "$a" = blocks ] || continue
    case ${STUB_MODE:-} in
      fail) echo "stub node: block store unreadable" >&2; exit 3 ;;
      sleep) sleep 30; exit 0 ;;
      okfalse) printf '%s\n' '{"version":"postfiat-local-rpc-v1","id":"local-1","ok":false,"result":null,"error":{"code":"rpc_error","message":"stub rpc error"},"events":[]}'; exit 0 ;;
      notlist) printf '%s\n' '{"version":"postfiat-local-rpc-v1","id":"local-1","ok":true,"result":{"height":1},"error":null,"events":[]}'; exit 0 ;;
      *) echo "stub node: unknown STUB_MODE" >&2; exit 64 ;;
    esac
  done
fi
exec "$real" "$@"
