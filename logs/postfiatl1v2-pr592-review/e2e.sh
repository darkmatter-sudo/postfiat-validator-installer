#!/usr/bin/env bash
# Throwaway 1-validator devnet + doctor base/head for postfiatl1v2 PR #592 (task_0a4d).
# Runs inside a --network none container; /w is an empty scratch dir, /pfbin holds the
# head-built debug postfiat-node. Usage: e2e.sh <base-tree> <head-tree>
set -uo pipefail
BASE=$1 HEAD=$2 N=/pfbin/postfiat-node
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# runs a command that must exit 1; prints only its first output line (the error; usage text follows)
expect_fail() { local out rc; printf '$'; printf ' %q' "$@"; printf '\n'; out=$("$@" 2>&1); rc=$?
  printf '%s\n' "${out%%$'\n'*}"; echo "# exit=$rc (expected 1)"; [ "$rc" = 1 ] || FAILS=$((FAILS + 1)); }
# runs a command, keeps its stdout in a file (not the log), prints the file's first N lines
keep() { local f=$1 n=$2 rc; shift 2; printf '$'; printf ' %q' "$@"; printf ' > %s\n' "$f"; "$@" > "$f"; rc=$?
  echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); [ "$n" = 0 ] || sed -n "1,${n}p" "$f"; }
cd /w || exit 2
keep init.txt 0 "$N" init --data-dir v0 --node-id validator-0 --validators 1 --faucet-key-output faucet.key
keep status-v0.txt 0 "$N" status --data-dir v0
x python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print({k: d[k] for k in ("node_id", "status", "height") if k in d})' status-v0.txt
echo "# v0r: cp v0/* v0r/ (the glob skips the hidden .integrity.key, as in the PR's repro)"
x mkdir v0r
x bash -c 'cp v0/* v0r/'
x bash -c 'echo "v0 hidden:"; ls -A v0 | grep "^\."; echo "v0r hidden:"; ls -A v0r | grep "^\." || echo "(none)"'
expect_fail "$N" status --data-dir v0r
echo "# v0t: v0r with node_state.json's trailer hex upper-cased"
x cp -r v0r v0t
x python3 -I -c 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); b,_,t=p.read_text().rstrip("\n").rpartition("\n"); p.write_text(b+"\n"+t[:8]+t[8:].upper()+"\n")' v0t/node_state.json
expect_fail "$N" status --data-dir v0t
for d in v0 v0r v0t; do
  echo "\$ cat -A $d/node_state.json   (sha256 $(sha256sum < $d/node_state.json | cut -c1-64))"
  cat -A "$d/node_state.json"
done
x cmp v0/node_state.json v0r/node_state.json
echo 'validator log line' > validator-0.log
echo "\$ python3 -u /h/doctor_e2e.py $BASE $HEAD $N /w /w/validator-0.log"
python3 -u /h/doctor_e2e.py "$BASE" "$HEAD" "$N" /w /w/validator-0.log; rc=$?
echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1))
echo "# e2e fails=$FAILS"
[ "$FAILS" = 0 ]
