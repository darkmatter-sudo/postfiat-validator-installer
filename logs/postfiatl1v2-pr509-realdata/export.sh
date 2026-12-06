#!/usr/bin/env bash
# Exports from ONE stopped validator data dir (same snapshot), inside the --network none
# container. Writes /w/exp/full/ and /w/exp/pruned/ (pruned = a copy, history-prune'd).
# Every input file the auditor reads is a node output, byte for byte, except
# chain_tip.json, whose trailing "pftmac1:" integrity line is cut by `sed '$d'`
# (chain_tip.raw.json is kept, and the split is proven by sha256 in review-run.sh).
set -uo pipefail
N=/bin509/postfiat-node; cd /w || exit 2
x() { { printf '$'; printf ' %q' "$@"; printf '\n'; } >&2; "$@"; }
one() { # one <data-dir> <out-dir>
  local d=$1 o=$2; mkdir -p "$o"
  x cp "$d/chain_tip.json" "$o/chain_tip.raw.json"
  sed '$d' "$o/chain_tip.raw.json" > "$o/chain_tip.json"
  tail -n 1 "$o/chain_tip.raw.json" > "$o/chain_tip.trailer"
  x "$N" verify-finalized-checkpoint --data-dir "$d" > "$o/checkpoint-report.json" || return 1
  x "$N" snapshot-export-finalized-checkpoint --data-dir "$d" --snapshot-dir "$o/snapshot" > "$o/snapshot-export.out" || return 1
  x cp "$o/snapshot/blocks.json" "$o/blocks.json"
  x cp "$o/snapshot/history_checkpoint.json" "$o/history_checkpoint.json"
  # format probe only (the CLI caps --limit at 512): a failure is recorded, not fatal
  x "$N" blocks --data-dir "$d" --limit 512 > "$o/blocks-cli.json" || echo "# blocks CLI exit=$? (probe only)"
  x cp "$d/blocks.append.jsonl" "$o/blocks.append.jsonl"
  rm -rf "$o/snapshot"
}
x cp -a n0 snap-n0                       # frozen copy of the stopped validator-0
one snap-n0 exp/full || exit 1
x cp -a snap-n0 prune-n0
H=$(python3 -c 'import json; print(json.load(open("exp/full/checkpoint-report.json"))["checkpoint_height"])')
UP=$((H / 2))
x "$N" archive-export-window --data-dir prune-n0 --from-height 1 --to-height "$UP" --output window.json > /dev/null || exit 1
python3 -c 'import json; json.dump(json.load(open("window.json"))["proof"], open("handoff.json", "w"), indent=2)'
x "$N" history-prune --data-dir prune-n0 --up-to-height "$UP" --archive-handoff-file handoff.json \
  --retain-recent-blocks 5 --minimum-replay-window-blocks 5 > prune.out || exit 1
python3 -c 'import json; r=json.load(open("prune.out")); print("history-prune pruned=%s" % r["pruned"])'
one prune-n0 exp/pruned || exit 1
