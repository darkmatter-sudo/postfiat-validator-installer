#!/usr/bin/env bash
# Base/head behaviour matrix for postfiatorg/postfiatl1v2 PR #583 (task_3fd9).
# Runs INSIDE the throwaway --network none container: /src = PR head checkout,
# /base = base checkout, /pfbin/postfiat-node = node built at head, /h = these
# scripts (ro), /w = scratch. Throwaway devnet keys only, never published.
# Every case: run the doctor of each revision with --no-build on one data dir,
# then grade its latest_committed_block (grade.py) against the expectation in
# /h/matrix.tsv, written before the run. Ground truth per state: truth.py.
set -uo pipefail
N=/pfbin/postfiat-node
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# expect STATE REV -> expectation column of matrix.tsv
expect() { awk -F'\t' -v s="$1" -v r="$2" '$1 == s && $2 == r { print $3 }' /h/matrix.tsv; }
# doctor STATE REV DATADIR [ENV=VAL ...] : run one revision's doctor, then grade it
doctor() {
  local state=$1 rev=$2 d=$3; shift 3
  local src=/src; [ "$rev" = base ] && src=/base
  local out=/w/out/$state-$rev want; want=$(expect "$state" "$rev")
  [ -n "$want" ] || { echo "CHECK FAIL no expectation for $state $rev"; FAILS=$((FAILS + 1)); return; }
  local t0 t1 rc
  printf '$'; [ $# = 0 ] || { printf ' env'; printf ' %q' "$@"; }; printf ' python3 %q --no-build --node-bin %q --data-dir %q --command-timeout-seconds %q --log-dir %q --output %q\n' \
    "$src/scripts/testnet-validator-doctor" "${NODE_BIN:-$N}" "$d" "${TMO:-30}" "$out.logs" "$out.json"
  t0=$(date +%s.%N)
  env "$@" python3 "$src/scripts/testnet-validator-doctor" --no-build --node-bin "${NODE_BIN:-$N}" --data-dir "$d" \
    --command-timeout-seconds "${TMO:-30}" --log-dir "$out.logs" --output "$out.json" > "$out.stdout" 2> "$out.stderr"
  rc=$?; t1=$(date +%s.%N)
  echo "# doctor exit=$rc seconds=$(python3 -c "print(round($t1 - $t0, 2))") stdout: $(cat "$out.stdout")"
  [ -s "$out.stderr" ] && sed 's/^/# stderr: /' "$out.stderr" | tail -3
  [ "$rev" = head ] && [ -s "$out.logs/validator-0/rpc-blocks.stdout.log" ] && \
    echo "# head rpc-blocks.stdout.log: $(wc -c < "$out.logs/validator-0/rpc-blocks.stdout.log") bytes, rpc-blocks.stderr.log: $(wc -c < "$out.logs/validator-0/rpc-blocks.stderr.log") bytes"
  LAST_SECONDS=$(python3 -c "print(round($t1 - $t0, 2))")
  [ -n "${DEFER:-}" ] && { echo "# graded after the stop (truth is read from the stopped data dir)"; return; }
  grade "$state" "$rev"
}
grade() {
  python3 /h/grade.py "$1" "$2" "/w/out/$1-$2.json" "/w/truth/${TRUTH_OF:-$1}.json" "$(expect "$1" "$2")" || FAILS=$((FAILS + 1))
}
both() { doctor "$1" base "$2"; doctor "$1" head "$2"; }
truth() { x python3 /h/truth.py "$N" "$2" "/w/truth/$1.json"; }
# run_to DIR MIN FROM: build DIR (FROM=init: fresh devnet; copy-pc: copy of the pruned S3 dir),
# run it to height >= MIN and stop it. A stop can land between the two validators' commits of one
# block (validator-0 at N, validator-1 at N-1); such a pair does not resume, so the state is
# rebuilt from scratch, up to 3 tries. Each try is printed; only a 3rd uneven stop counts as FAIL.
run_to() {
  local dir=$1 min=$2 from=$3 try rc
  for try in 1 2 3; do
    echo "# run_to $dir: try $try"
    x rm -rf "/w/$dir"
    if [ "$from" = init ]; then x /h/devnet.sh init "$dir" pr583-devnet; else x cp -a /w/pc "/w/$dir"; fi
    x /h/devnet.sh start "$dir"
    x /h/devnet.sh wait "$dir" "$min"
    printf '$ /h/devnet.sh stop %s\n' "$dir"; /h/devnet.sh stop "$dir"; rc=$?; echo "# exit=$rc"
    [ "$rc" = 0 ] && { echo "CHECK ok   $dir stopped with both validators at the same height (try $try)"; return 0; }
    [ "$rc" = 3 ] || { FAILS=$((FAILS + 1)); return 1; }
    echo "# run_to $dir: uneven stop on try $try, rebuilding"
  done
  echo "CHECK FAIL $dir: uneven stop on 3 tries"; FAILS=$((FAILS + 1)); return 1
}
# shape STATE PYEXPR WHAT: assert the file layout of a state from its truth JSON (t = the JSON)
shape() {
  if python3 -c "import json,sys; t=json.load(open(sys.argv[1])); sys.exit(0 if ($2) else 1)" "/w/truth/$1.json"; then
    echo "CHECK ok   $1 shape: $3"
  else echo "CHECK FAIL $1 shape: $3"; FAILS=$((FAILS + 1)); fi
}

mkdir -p /w/out /w/truth
echo "# matrix start $(date -u +%FT%TZ)"
x sha256sum "$N"
x python3 --version
echo "# note: every doctor run below exits 1 ('attention'): this loopback devnet has no remote-topology.json"
echo "# and no services; only validators[0].latest_committed_block is graded (grade.py)"
echo "## expectations (matrix.tsv, written before the run)"
cat /h/matrix.tsv

echo "## S0 empty-dir: the data dir exists but holds no state files"
x mkdir -p /w/empty
truth empty /w/empty
both empty /w/empty

echo "## S1 genesis: init-consensus-v2, never started"
x /h/devnet.sh init g pr583-devnet
truth genesis /w/g/n0
x sh -c 'cat /w/g/n0/blocks.json | sed "s/^pftmac1:.*/pftmac1:<96 hex>/"'
both genesis /w/g/n0

echo "## S2 append-log: 2-validator devnet, 4+ blocks, stopped (blocks only in blocks.append.jsonl)"
run_to a 4 init
truth append-log /w/a/n0
shape append-log 't["files_blocks_json"]["count"] == 0 and t["files_append"]["count"] >= 4' "blocks.json holds 0 blocks, blocks.append.jsonl >= 4"
both append-log /w/a/n0

echo "## S3 blocks-json: copy of S2 after an offline history-prune (blocks moved into tagged blocks.json)"
x cp -a /w/a /w/pc
x /h/devnet.sh prune pc 2 2
truth blocks-json /w/pc/n0
shape blocks-json 't["files_blocks_json"]["count"] >= 1 and not t["files_append"]["present"]' "blocks in tagged blocks.json, no blocks.append.jsonl"
both blocks-json /w/pc/n0

echo "## S4 newer-append: copy of S3 restarted; newer blocks in blocks.append.jsonl on top of blocks.json"
run_to p 7 copy-pc
truth newer-append /w/p/n0
shape newer-append 't["files_blocks_json"]["count"] >= 1 and t["files_append"]["count"] >= 1 and t["rpc"]["height"] >= 7' "blocks in blocks.json AND newer ones in blocks.append.jsonl, tip >= 7"
both newer-append /w/p/n0

echo "## S5 untagged: copy of S3 with the pftmac1 line removed (legacy untagged blocks.json)"
x cp -a /w/pc /w/u
x python3 -c 'import sys; p=sys.argv[1]; L=open(p).read().split("\n"); assert L[-2].startswith("pftmac1:"); open(p,"w").write("\n".join(L[:-2]) + "\n")' /w/u/n0/blocks.json
x sh -c 'tail -c 60 /w/u/n0/blocks.json; grep -c pftmac1 /w/u/n0/blocks.json || true'
truth untagged /w/u/n0
both untagged /w/u/n0

echo "## S6 tampered: copy of S3 with one hex digit of the pftmac1 tag changed"
x cp -a /w/pc /w/t
x python3 -c 'import sys; p=sys.argv[1]; s=open(p).read(); i=s.rindex("pftmac1:")+8; s=s[:i]+("0" if s[i]!="0" else "1")+s[i+1:]; open(p,"w").write(s)' /w/t/n0/blocks.json
x sh -c 'cmp -l /w/pc/n0/blocks.json /w/t/n0/blocks.json | wc -l'
truth tampered /w/t/n0
both tampered /w/t/n0

echo "## S7 running: S4 devnet restarted; doctor runs while both validators commit blocks"
x /h/devnet.sh start p
x /h/devnet.sh wait p 9
DEFER=1 doctor running base /w/p/n0
DEFER=1 doctor running head /w/p/n0
# nothing restarts p after this stop, so an uneven stop (exit 3) is fine here; truth is read from n0
printf '$ /h/devnet.sh stop p\n'; /h/devnet.sh stop p; rc=$?; echo "# exit=$rc (0 or 3 accepted)"
case $rc in 0|3) ;; *) FAILS=$((FAILS + 1)) ;; esac
truth running /w/p/n0
grade running base
grade running head

echo "## C1-C4 node-binary controls on the stopped S4 data dir (stubnode.sh passes every other command to the real node)"
for m in fail:stub-fail sleep:stub-timeout okfalse:stub-okfalse notlist:stub-notlist; do
  mode=${m%%:*}; st=${m#*:}
  TMO=3 NODE_BIN=/h/stubnode.sh TRUTH_OF=running doctor "$st" base /w/p/n0 REAL_NODE=$N STUB_MODE=$mode
  TMO=3 NODE_BIN=/h/stubnode.sh TRUTH_OF=running doctor "$st" head /w/p/n0 REAL_NODE=$N STUB_MODE=$mode
  if [ "$mode" = sleep ]; then
    if python3 -c "import sys; sys.exit(0 if float('$LAST_SECONDS') < 25 else 1)"; then
      echo "CHECK ok   stub-timeout head doctor finished in ${LAST_SECONDS}s < 25 s (the stub sleeps 30 s; timeout 3 s)"
    else echo "CHECK FAIL stub-timeout head doctor took ${LAST_SECONDS}s"; FAILS=$((FAILS + 1)); fi
  fi
done
echo "## C5 missing binary: --node-bin does not exist"
NODE_BIN=/w/no-such-postfiat-node TRUTH_OF=running doctor missing-bin base /w/p/n0
NODE_BIN=/w/no-such-postfiat-node TRUTH_OF=running doctor missing-bin head /w/p/n0

echo "## ground-truth summary"
for f in /w/truth/*.json; do
  python3 -c 'import json,sys; t=json.load(open(sys.argv[1])); print("GT", sys.argv[1].rsplit("/",1)[1][:-5], "rpc=", json.dumps(t["rpc"], sort_keys=True), "status=", json.dumps(t["status"], sort_keys=True), "files=", json.dumps(t["files"], sort_keys=True))' "$f"
done
echo "# matrix end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
