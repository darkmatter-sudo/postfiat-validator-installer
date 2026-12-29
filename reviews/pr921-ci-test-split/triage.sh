#!/usr/bin/env bash
# Red-check triage for postfiatorg/postfiatl1v2 PR #921 (head 117759be) against its stacked base 6172aadd and
# main e37fe961, from the exported GitHub Actions job logs in joblogs/ (gzipped raw text, sha256 of the raw text in
# joblogs/SHA256SUMS, job metadata from the unauthenticated jobs API in joblogs/JOBS.tsv).
# Usage: triage.sh            (offline; reads only files next to this script)
# Prints each failure signature with its raw log line number, CHECK ok/FAIL lines, and ends with
# "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HERE=$(cd "$(dirname "$0")" && pwd)
J=$HERE/joblogs
for tool in gzip sha256sum grep sed awk sort comm cut; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
log() { # <role> <check name>: raw log text (timestamps kept)
  local f
  for f in "$J/$1-$2-"[0-9]*.log.gz; do [ -f "$f" ] && gzip -dc "$f"; done
}
nots() { cut -c30-; } # drop the 29-char Actions timestamp prefix
concl() { awk -F'\t' -v r="$1" -v n="$2" '$1 == r && $5 == n {print $6}' "$J/JOBS.tsv"; }

step "1. raw log hashes and job conclusions"
bad=0
while read -r sum name; do
  got=$(gzip -dc "$J/$name.gz" | sha256sum | cut -d' ' -f1)
  echo "$got  $name"
  [ "$got" = "$sum" ] || bad=$((bad + 1))
done < "$J/SHA256SUMS"
check "$bad" "$(wc -l < "$J/SHA256SUMS") exported raw logs match joblogs/SHA256SUMS (mismatches=$bad)"
cut -f1,2,5,6 "$J/JOBS.tsv"
n_red=$(awk -F'\t' '$1 != "main" && $6 == "failure"' "$J/JOBS.tsv" | wc -l)
n_main=$(awk -F'\t' '$1 == "main" && $6 == "success"' "$J/JOBS.tsv" | wc -l)
[ "$n_red" -eq 7 ] && [ "$n_main" -eq 3 ]
check $? "JOBS.tsv: 4 head + 3 base jobs failure, 3 main jobs success (red=$n_red main_green=$n_main)"
[ -z "$(awk -F'\t' '$1 == "base" && $5 == "test-node-root"' "$J/JOBS.tsv")" ]
check $? "test-node-root exists only at head (job added by #921; no base job to compare)"

step "2. release-node: receipt/kind gate"
for r in head base main; do
  echo "-- $r ($(concl $r release-node))"
  log $r release-node | grep -nE 'UNVERIFIED|kind constants|##\[error\]' | sed -E 's/^([0-9]+):.{29}/\1: /'
done
kinds() { log "$1" release-node | nots | awk -F'\t' '$2 == "UNVERIFIED" {print $1}' | sort; }
h=$(kinds head); b=$(kinds base); m=$(kinds main)
[ -n "$h" ] && [ "$h" = "$b" ]
check $? "head and base fail on the same $(echo "$h" | grep -c .) UNVERIFIED kinds: $(tr '\n' ' ' <<< "$h")"
[ -z "$m" ] && [ "$(concl main release-node)" = success ]
check $? "main e37fe961: 0 UNVERIFIED kinds and release-node success (gate fixed on main after the stacked base)"
log main release-node | grep -nE 'six_member_replay_and_restart_recovery|keyed_root_profile_restart \.\.\.' | sed -E 's/^([0-9]+):.{29}/\1: /'
log main release-node | nots | grep -x 'test tests::fastpay_account_epoch::six_member_replay_and_restart_recovery ... ok' >/dev/null
check $? "main release-node runs six_member_replay_and_restart_recovery with --release --features new-devnet-accounts: ok"
log head release-node | grep 'six_member_replay_and_restart_recovery \.\.\.' >/dev/null
check $((1 - $?)) "head release-node stopped at the gate before its six_member step (no result line)"

step "3. open-reserve-proof-kit: candidate ELF hash"
for r in head base main; do
  echo "-- $r ($(concl $r open-reserve-proof-kit))"
  log $r open-reserve-proof-kit | grep -nE 'candidate ELF SHA|##\[error\]' | sed -E 's/^([0-9]+):.{29}/\1: /'
done
elf() { log "$1" open-reserve-proof-kit | nots | grep '^A666 candidate ELF SHA mismatch: '; }
h=$(elf head); b=$(elf base); m=$(elf main)
[ -n "$h" ] && [ "$h" = "$b" ]
check $? "head and base fail on the identical A666 ELF mismatch (same expected/got hashes)"
[ -z "$m" ] && [ "$(concl main open-reserve-proof-kit)" = success ]
check $? "main e37fe961: no ELF mismatch, job success"

step "4. test-node-validator-loop"
for r in head base main; do
  echo "-- $r ($(concl $r test-node-validator-loop))"
  log $r test-node-validator-loop | grep -nE 'fastpay_proxy_settlement|^.{29}test result:|##\[error\]' | sed -E 's/^([0-9]+):.{29}/\1: /'
done
failed() { log "$1" test-node-validator-loop | nots | awk '/^failures:$/ {f++; next} f == 2 && /^    / {print $1} /^test result:/ {f = 0}' | sort -u; }
h=$(failed head); b=$(failed base); m=$(failed main)
[ "$h" = "validator_loop::tests::race::fastpay_settlement::fastpay_proxy_settlement" ] && [ "$h" = "$b" ]
check $? "head and base fail on the same single test: $h"
p=$(log main test-node-validator-loop | grep -c "fastpay_proxy_settlement' ([0-9]*) panicked")
r=$(log main test-node-validator-loop | nots | grep -c '^test result: ok\. 65 passed; 0 failed;')
[ -z "$m" ] && [ "$p" -eq 0 ] && [ "$r" -eq 1 ] && [ "$(concl main test-node-validator-loop)" = success ]
check $? "main e37fe961: same race suite 65 passed 0 failed, fastpay_proxy_settlement panics=$p, no failures list"

step "5. test-node-root (new in #921)"
log head test-node-root | grep -nE 'test-node-root: [0-9]+ tests|overflowed its stack|stack overflow|test failed, to rerun|##\[error\]' | sed -E 's/^([0-9]+):.{29}/\1: /' | cut -c1-260
log head test-node-root | nots | grep -E "^thread 'tests::fastpay_account_epoch::six_member_replay_and_restart_recovery' \([0-9]+\) has overflowed its stack$" >/dev/null
check $? "head test-node-root aborts on a stack overflow in tests::fastpay_account_epoch::six_member_replay_and_restart_recovery (debug build)"
n=$(log head test-node-root | nots | grep -c 'overflowed its stack')
[ "$n" -eq 1 ]
check $? "exactly one overflowing test thread in the head log ($n)"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
