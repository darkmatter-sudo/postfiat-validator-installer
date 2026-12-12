#!/usr/bin/env bash
# One postfiat-node binary through the REAL CLI on a throwaway one-validator devnet, for the PR #695 review.
# Runs INSIDE a throwaway `--network none` rust:1.95.0-bookworm container:
#   /b/postfiat-node = the binary under test (read-only), /w = empty scratch dir.
# Fresh devnet keys are made here and never published.
# Usage: devnet.sh <label base|head>
# Chain: plain `init` genesis + "ordered_history_v2_activation_height": 1, loaded with
# `init --genesis-file`; three transfer blocks (batch-transfer + apply-batch); archive handoff 1-2;
# history-can-prune and history-prune to height 2 (retention 1/1); then status, verify-blocks, metrics.
# Every call prints its exact exit code and the first stderr line; rows go to /w/rows.tsv.
set -uo pipefail
LABEL=$1
N=/b/postfiat-node; D=/w/v
R=(--retain-recent-blocks 1 --minimum-replay-window-blocks 1)
cd /w || exit 2
printf 'label\tcommand\texit\tfirst_stderr_line\n' > rows.tsv
run() { # run <name> <args...>: exit code + first stderr line, stdout kept in /w/<name>.out
  local name=$1 rc err; shift
  echo "\$ postfiat-node $*" | sed "s#$D#v#g; s#/w/##g"
  "$N" "$@" > "/w/$name.out" 2> "/w/$name.err"; rc=$?
  err=$(head -1 "/w/$name.err")
  echo "# exit=$rc${err:+  stderr: $err}"
  printf '%s\t%s\t%s\t%s\n' "$LABEL" "$name" "$rc" "${err:--}" >> rows.tsv
  return $rc
}
field() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"; }

echo "# devnet $LABEL start $(date -u +%FT%TZ)"
run init0 init --data-dir /w/seed --validators 1 --chain-id pr695-review --faucet-key-output /w/seed-faucet.json || exit 1
python3 -I - <<'EOF' || exit 1
import json
raw = open("/w/seed/genesis.json").read()
g, end = json.JSONDecoder().raw_decode(raw)
print("# seed genesis.json: JSON object + trailer line(s) dropped:", repr(raw[end:].strip()[:8]))
g["ordered_history_v2_activation_height"] = 1
json.dump(g, open("/w/genesis.json", "w"), indent=2)
print("# genesis.json: ordered_history_v2_activation_height =", g["ordered_history_v2_activation_height"])
EOF
run init init --data-dir "$D" --genesis-file /w/genesis.json --faucet-key-output /w/faucet.json || exit 1
for i in 1 2 3; do
  run "transfer$i" batch-transfer --data-dir "$D" --key-file /w/faucet.json --to "pfprunereview695x${i}000000000000000" \
    --amount 1000000 --batch-file "/w/b$i.json" || exit 1
  run "apply$i" apply-batch --data-dir "$D" --batch-file "/w/b$i.json" || exit 1
done
run status-pre status --data-dir "$D" || exit 1
echo "# before prune: block_height=$(field /w/status-pre.out 'd["block_height"]') backend=$(field /w/status-pre.out 'd["storage"]["backend"]') transactional_active=$(field /w/status-pre.out 'd["storage"]["transactional_active"]')"
run handoff history-archive-handoff-create --data-dir "$D" --from-height 1 --to-height 2 --output /w/handoff-1-2.json || exit 1
run can-prune history-can-prune --data-dir "$D" --up-to-height 2 --archive-handoff-file /w/handoff-1-2.json "${R[@]}"
echo "# prune_allowed=$(field /w/can-prune.out 'd["prune_allowed"]') eligible_block_count=$(field /w/can-prune.out 'd["eligible_block_count"]')"
run history-prune history-prune --data-dir "$D" --up-to-height 2 --archive-handoff-file /w/handoff-1-2.json "${R[@]}"
run status status --data-dir "$D"
run verify-blocks verify-blocks --data-dir "$D"
run metrics metrics --data-dir "$D"
if [ -s /w/status.out ]; then
  echo "# after prune: block_height=$(field /w/status.out 'd["block_height"]') state_root_equal_before=$(python3 -I -c 'import json; a=json.load(open("/w/status-pre.out")); b=json.load(open("/w/status.out")); print(a["state_root"]==b["state_root"])')"
fi
echo "# rows"
cat rows.tsv
