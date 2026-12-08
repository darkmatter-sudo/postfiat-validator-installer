#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose
# Recorded pft-rpcauthz run on both hosts (validator = this host, sentry = `ssh relay`). Read-only.
#   0. clean pushed HEAD; run copies on the sentry = HEAD bytes; offline tests
#   1. validator check: 4 vantages, other_host = probes sent FROM the sentry to this host's address
#   2. sentry check: other_host probes sent from this host to the sentry's address, then the check on the sentry
#   3. NC=1: the planted admin=0.0.0.0 negative control (throwaway standalone container on this host)
# Addresses, host names, the user name and home paths are redacted in the output.
#   RUN=01 LABEL=before NC=1 bash rpcauthz/drill/check-run.sh 2>&1 | tee ~/work/runlogs/<task>-01.log   (repo root)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
RUN="${RUN:?set RUN}"; LABEL="${LABEL:?set LABEL}"; NC="${NC:-0}"
ME="$(id -un)"; HN="$(hostname)"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { # home/user/host names; public IPv4 -> <redacted-ip> (loopback, 0.0.0.0 and private ranges stay readable)
  sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" \
    | perl -pe 's/\b(\d{1,3}(?:\.\d{1,3}){3})\b/(do { my $ip = $1; $ip =~ m{^(?:127\.|0\.0\.0\.0$|10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)} ? $ip : "<redacted-ip>" })/ge'
}
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
RD=".cache/rpcauthz-run-$RUN"
SELF="$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')"
PEER="$(ssh -G relay | awk '$1 == "hostname" {print $2}')"

echo "pft-rpcauthz recorded run $RUN ($LABEL) - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin; [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }

echo; echo "== 0. run copies + offline tests"
x "R 'rm -rf ~/$RD && mkdir -p ~/$RD' && tar -cf - rpcauthz/pft-rpcauthz.sh rpcauthz/pft_rpcauthz.py rpcauthz/policy | ssh -o LogLevel=ERROR -o BatchMode=yes relay \"tar -C ~/$RD -xf -\" ; sha256sum rpcauthz/pft-rpcauthz.sh rpcauthz/pft_rpcauthz.py rpcauthz/policy/expected.yaml | cut -c1-64; R 'cd ~/$RD && sha256sum rpcauthz/pft-rpcauthz.sh rpcauthz/pft_rpcauthz.py rpcauthz/policy/expected.yaml | cut -c1-64'"
check "sentry run copy = HEAD bytes (3 files)" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 2' | wc -l)" = 3 ] && echo 0 || echo 1)"
x "bash rpcauthz/tests/run-tests.sh 2>&1 | tail -3"
check "offline tests (shellcheck + ruff + pytest) pass" "$XRC"
x "sudo -n postfiat-health | grep -E 'server_state|RESULT'; R 'sudo -n docker exec postfiatd-sentry curl -s -m 10 -d \"{\\\"method\\\":\\\"server_info\\\"}\" http://127.0.0.1:5005 | jq -r .result.info.server_state'"
check "validator HEALTHY, sentry full" "$(grep -q 'RESULT: HEALTHY' <<<"$XOUT" && grep -qE '^(full|proposing)$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 1. validator: $LABEL"
x "sudo -n rpcauthz/pft-rpcauthz.sh check --other-exec 'sudo -u $ME ssh -o LogLevel=ERROR relay' --self-addr $SELF"
VRC=$XRC
complete() { # RC: the checker's own RESULT line exists and reports the same exit, and that exit is 0 or 1
  [ "$1" -le 1 ] && grep -qE "^RESULT probes=60 findings=[0-9]+ errors=0 -> exit $1\$" <<<"$XOUT" && echo 0 || echo 1
}
check "validator: complete run (RESULT line, 60 probes, 0 errors, exit 0 or 1)" "$(complete "$VRC")"
x "sudo -n rpcauthz/pft-rpcauthz.sh check --other-exec 'sudo -u $ME ssh -o LogLevel=ERROR relay' --self-addr $SELF --json | jq -c '{findings: (.findings | length), errors: (.errors | length), probes, vantages: ([.results[].vantage] | unique)}'"

echo; echo "== 2. sentry: $LABEL"
x "R 'sudo -n ~/$RD/rpcauthz/pft-rpcauthz.sh endpoints --container postfiatd-sentry'"
EPS="$XOUT"
check "sentry endpoints discovered" "$(grep -qE '^([0-9]+:(http|https|ws|wss) ?)+$' <<<"$EPS" && echo 0 || echo 1)"
x "rpcauthz/pft-rpcauthz.sh probe-other --target $PEER --endpoints '$EPS' > ~/.cache/rpcauthz-other-$RUN.jsonl; wc -l < ~/.cache/rpcauthz-other-$RUN.jsonl; scp -q -o BatchMode=yes ~/.cache/rpcauthz-other-$RUN.jsonl relay:$RD/other.jsonl"
x "R 'sudo -n ~/$RD/rpcauthz/pft-rpcauthz.sh check --container postfiatd-sentry --other-results ~/$RD/other.jsonl'"
SRC=$XRC
check "sentry: complete run (RESULT line, 60 probes, 0 errors, exit 0 or 1)" "$(complete "$SRC")"

if [ "$NC" = 1 ]; then
  echo; echo "== 3. negative control (planted admin = 0.0.0.0, throwaway standalone container)"
  x "sudo -n rpcauthz/negative-control.sh --other-exec 'sudo -u $ME ssh -o LogLevel=ERROR relay' --self-addr $SELF"
  check "negative control flagged (exit 0 = FLAGGED)" "$XRC"
  x "sudo -n docker ps -a --filter name=pft-rpcauthz-negctl -q | wc -l; sudo -n docker network ls --filter name=pft-rpcauthz-negctl -q | wc -l"
  check "throwaway control container + network removed" "$([ "$(tr -d ' \n' <<<"$XOUT")" = 00 ] && echo 0 || echo 1)"
fi

x "R 'rm -rf ~/$RD'; rm -f ~/.cache/rpcauthz-other-$RUN.jsonl"
echo; echo "SUMMARY $LABEL: validator exit=$VRC sentry exit=$SRC (0 = no findings, 1 = findings)"
echo "pft-rpcauthz recorded run $RUN done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
