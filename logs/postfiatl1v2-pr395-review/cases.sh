#!/usr/bin/env bash
# argv cases for postfiatorg/postfiatl1v2 PR #395 (`upgrade --help` / `top --help`).
# Runs INSIDE a throwaway rust:1.95.0-bookworm container started with --network none,
# the postfiat-node binary mounted read-only and /tmp as tmpfs. Nothing here can reach a
# live node: there is no network, and every upgrade path points into a per-case temp tree.
# Usage: cases.sh <postfiat-node binary> <base|head> <expected.tsv>
# For each case it prints one row:
#   CASE id rev exit=N usage=0|1 mode=apply|check|- files=N conns=N first="..." -> ok|MISMATCH
# usage = stdout holds the `<command> [OPTIONS]` usage line; mode = the upgrade report's
# [apply]/[check] (human) or "check_only" (JSON); files = entries the run created in its temp
# tree; conns = TCP connections a loopback listener accepted (top cases).
set -uo pipefail
BIN=$1 REV=$2 EXPECTED=$3
PORT=27999
MISMATCH=0 N=0
# loopback listener: counts accepted connections in $1, closes each at once
listener() {
  python3 -u -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(16)
n = 0
open(sys.argv[2], "w").write("0")
while True:
    c, _ = s.accept(); n += 1
    open(sys.argv[2], "w").write(str(n)); c.close()
' "$PORT" "$1" &
  LPID=$!
  for _ in $(seq 50); do [ -s "$1" ] && return 0; sleep 0.1; done
  echo "listener did not start"; return 1
}
# the upgrade temp-tree paths (same set as the PR's own test helper upgrade_paths)
paths() {
  printf '%s\n' --data-dir "$1/data" --backup-dir "$1/backups" --signer-guard-dir "$1/signer-guard" \
    --binary-path "$1/postfiat-node" --keyset-file "$1/release-keyset.json" \
    --installed-manifest-file "$1/release-manifest.json" --service-units none
}
# run_case ID CMD WHERE ARGS...: WHERE = pre (case args before the temp paths), post (after)
run_case() {
  local id=$1 cmd=$2 where=$3; shift 3
  local t; t=$(mktemp -d /tmp/c.XXXXXX)
  local -a argv=("$cmd")
  if [ "$cmd" = upgrade ]; then
    mapfile -t p < <(paths "$t/tree")
    mkdir "$t/tree"
    if [ "$where" = pre ]; then argv+=("$@" "${p[@]}"); else argv+=("${p[@]}" "$@"); fi
  else
    mkdir "$t/tree"
    argv+=("$@" --rpc-port "$PORT" --timeout-ms 1000 --now-unix 1800000000 --no-color)
    listener "$t/conns" || return 1
  fi
  printf '$ postfiat-node'; printf ' %q' "${argv[@]:0:1}" "${argv[@]:1}" | sed "s|$t/tree|\$T|g"; printf '\n'
  (cd "$t/tree" && timeout -k 5 30 "$BIN" "${argv[@]}" </dev/null >"$t/out" 2>"$t/err"); local rc=$?
  local conns=-
  if [ "$cmd" = top ]; then sleep 0.3; conns=$(cat "$t/conns"); kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null; fi
  local usage=0 mode=-
  grep -qF "postfiat-node $cmd [OPTIONS]" "$t/out" && usage=1
  if grep -q '^postfiat-node upgrade \[apply\]' "$t/out" || grep -q '"check_only": false' "$t/out"; then mode=apply
  elif grep -q '^postfiat-node upgrade \[check\]' "$t/out" || grep -q '"check_only": true' "$t/out"; then mode=check; fi
  local files; files=$(find "$t/tree" -mindepth 1 | wc -l)
  local first; first=$( { head -n1 "$t/out"; head -n1 "$t/err"; } | grep -m1 . | cut -c1-110 | sed "s|$t/tree|\$T|g")
  local created; created=$(cd "$t/tree" && find . -mindepth 1 | sort | tr '\n' ' ')
  # expected row: id rev exit usage mode files conns   (exit may be "nz" = any non-zero)
  local exp; exp=$(awk -v i="$id" -v r="$REV" '$1==i && $2==r' "$EXPECTED")
  local verdict=ok
  if [ -z "$exp" ]; then verdict="MISMATCH(no expected row)"
  else
    read -r _ _ e_rc e_usage e_mode e_files e_conns <<<"$exp"
    if [ "$e_rc" = nz ]; then [ "$rc" != 0 ] || verdict=MISMATCH; else [ "$rc" = "$e_rc" ] || verdict=MISMATCH; fi
    [ "$usage" = "$e_usage" ] || verdict=MISMATCH
    [ "$mode" = "$e_mode" ] || verdict=MISMATCH
    if [ "$e_files" = nz ]; then [ "$files" != 0 ] || verdict=MISMATCH; else [ "$files" = "$e_files" ] || verdict=MISMATCH; fi
    if [ "$e_conns" = nz ]; then [ "$conns" != 0 ] && [ "$conns" != - ] || verdict=MISMATCH; else [ "$conns" = "$e_conns" ] || verdict=MISMATCH; fi
  fi
  N=$((N + 1)); [ "$verdict" = ok ] || MISMATCH=$((MISMATCH + 1))
  echo "  created: ${created:-(none)}"
  echo "CASE $id $REV exit=$rc usage=$usage mode=$mode files=$files conns=$conns first=\"$first\" -> $verdict${exp:+ (expected: ${exp#* * })}"
  rm -rf "$t"
}
echo "# cases.sh rev=$REV binary sha256 $(sha256sum "$BIN" | cut -c1-64)"
# --- upgrade: help spellings and help together with other arguments
run_case U01 upgrade pre --help
run_case U02 upgrade pre -h
run_case U03 upgrade pre help
run_case U04 upgrade pre --check --help
run_case U05 upgrade pre --json --help
run_case U06 upgrade pre --help --chek
run_case U07 upgrade pre -- --help
# --- upgrade: `help` as the value of a value flag (must stay a value)
run_case U08 upgrade pre --check --manifest-file help
run_case U09 upgrade pre --check --exclude-path help
run_case U10 upgrade pre --rotate-keyset help
run_case U11 upgrade pre --now-unix help
# --- upgrade: arguments the parser does not know
run_case U12 upgrade pre --chek
run_case U13 upgrade pre apply
run_case U14 upgrade pre --help=1
run_case U15 upgrade pre HELP
run_case U16 upgrade pre ""
run_case U17 upgrade post --backup-dir
run_case U18 upgrade post --check --data-dir=/nonexistent
# --- upgrade: controls (known flags only)
run_case U19 upgrade pre --check
run_case U20 upgrade pre --now-unix 5
run_case U21 upgrade pre --check --json
# --- top: help spellings, help-as-value, controls
run_case T01 top pre --help
run_case T02 top pre -h
run_case T03 top pre help
run_case T04 top pre --once --json --help
run_case T05 top pre --once --data-dir help
run_case T06 top pre --once --uptime-feed-file help
run_case T07 top pre --once --help=1
run_case T08 top pre --once
echo "SUMMARY rev=$REV cases=$N mismatches=$MISMATCH"
[ "$MISMATCH" = 0 ]
