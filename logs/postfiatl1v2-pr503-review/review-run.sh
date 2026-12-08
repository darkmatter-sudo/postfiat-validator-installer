#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #503 (wallet: collect FastPay cancellation
# attestations after a recovery-v2 refusal, fixes #378, head 1a111d3) against base 719b949.
#   1. anonymous clone; head and base pinned; PR state read anonymously; changed-file list
#   2. npm ci + full `node --test src/lib/*.test.js` at base and at head (throwaway node containers;
#      npm ci with network, every test run with --network none)
#   3. RED = base + only the PR's test file; GREEN = head, the PR's 5-file "relevant suites" command
#   4. merge of the head onto current main in a scratch worktree: conflicts, the auto-merged
#      rpc-client.js, and the wallet-web suite on current main and on the merged tree
#   5. edge.test.js (expected results declared in its header) at head
#   6. protocol cross-check: the JS fields with line numbers next to the Rust types/handlers on main
#   7. live-node guard: postfiatd (validator) and postfiatd-sentry are only read before and after
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
export TZ=UTC
HEAD_SHA=1a111d32e8c09ca38cde4e401cb705cd32246a65
BASE_SHA=719b949adf682bc5675045b649af1031f095ab7f
IMG=node:22-bookworm-slim
PRT=src/lib/fastpay-cancel-recovery.test.js
REL="$PRT src/lib/tx-builder.test.js src/lib/rpc-client.test.js src/lib/fastpay.test.js src/lib/fastpay-recovery-store.test.js"
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr503rec.XXXXXX"); chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify" </dev/null
}
box() { # box <net> <tree> <cmd...>: throwaway node container in <tree>/wallet-web, 900 s cap
  local net=$1 tree=$2; shift 2
  docker run --rm --network "$net" --cpus 2 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -e npm_config_cache=/tmp/.npm -e npm_config_update_notifier=false \
    -v "$WORK/$tree:/w" -w /w/wallet-web "$IMG" timeout -k 10 900 "$@"; }
# counts <file>: the node --test summary
counts() { printf 'tests=%s pass=%s fail=%s' "$(grep -oP '^# tests \K\d+' "$1")" "$(grep -oP '^# pass \K\d+' "$1")" "$(grep -oP '^# fail \K\d+' "$1")"; }
suite() { # suite <label> <tree> <files...>: run node --test, print summary + not-ok lines
  local label=$1 tree=$2; shift 2
  echo "\$ box none $tree node --test $*"
  box none "$tree" node --test "$@" > "$WORK/t-$label.txt" 2>&1; local rc=$?
  echo "# $label exit=$rc $(counts "$WORK/t-$label.txt")"
  grep -E '^not ok ' "$WORK/t-$label.txt" | sed "s/^/# $label /"
  return 0; }
npmci() { echo "\$ box bridge $1 npm ci --no-audit --no-fund"
  box bridge "$1" npm ci --no-audit --no-fund > "$WORK/ci-$1.txt" 2>&1; local rc=$?
  grep -E '^added ' "$WORK/ci-$1.txt"; echo "# npm ci $1 exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); }

echo "# task_9851 PR #503 review run start $(date -u +%FT%TZ)"
for f in review-run.sh edge.test.js; do echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"; done
x uname -srm
x grep PRETTY_NAME /etc/os-release
x docker pull -q "$IMG"
x docker image inspect -f '{{.Id}}' "$IMG"
# shellcheck disable=SC2016  # expanded inside the container
x docker run --rm --network none "$IMG" sh -c 'echo node $(node --version) npm $(npm --version)'
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)
echo "# pinned before: postfiatd $L1"
echo "# pinned before: postfiatd-sentry $L2"

echo "## 1. anonymous clone, pins, PR state, changed files"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/503/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, base) = base $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" "$BASE_SHA")" = "$BASE_SHA" ]
# main is pinned to the commit read when this review started so the merge, the main suite and the
# Rust line numbers below reproduce; the live origin/main is printed for comparison
MAIN=999cfb8218d44376be2cfd4036a4b66e70db5f46
echo "# pinned main = $MAIN; live origin/main = $(git -C "$WORK/src" rev-parse origin/main)"
check "pinned main is an ancestor of (or equal to) live origin/main" git -C "$WORK/src" merge-base --is-ancestor "$MAIN" origin/main
x git -C "$WORK/src" log -1 --date=iso-strict-local --format='%H %cd %s' "$MAIN"
curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/503 > "$WORK/pr.json"
echo "# anonymous api.github.com/repos/postfiatorg/postfiatl1v2/pulls/503:"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("PR", d["number"], "state="+d["state"], "merged="+str(d["merged"]), "head="+d["head"]["sha"], "base_ref="+d["base"]["ref"], "mergeable="+str(d.get("mergeable")), "mergeable_state="+str(d.get("mergeable_state")))' "$WORK/pr.json"
pr_open() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"]=="open" and not d["merged"] and d["head"]["sha"]==sys.argv[2]))' "$WORK/pr.json" "$HEAD_SHA"; }
check "PR #503 open, not merged, head unchanged" pr_open
echo "\$ git diff --name-status $BASE_SHA $HEAD_SHA"
git -C "$WORK/src" diff --name-status "$BASE_SHA" "$HEAD_SHA" | tee "$WORK/changed.txt"
check "changed files = A $PRT, M rpc-client.js, M tx-builder.js (wallet-web only)" \
  [ "$(cut -f1,2 "$WORK/changed.txt" | tr '\t\n' ' ')" = "A wallet-web/$PRT M wallet-web/src/lib/rpc-client.js M wallet-web/src/lib/tx-builder.js " ]
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
for t in base head; do sha=$BASE_SHA; [ $t = head ] && sha=$HEAD_SHA
  x git -C "$WORK/src" worktree add -q --detach "$WORK/$t" "$sha"; done
x git -C "$WORK/src" worktree add -q --detach "$WORK/red" "$BASE_SHA"
echo "# RED tree = base + only the PR's test file copied from head"
x cp "$WORK/head/wallet-web/$PRT" "$WORK/red/wallet-web/$PRT"
x git -C "$WORK/red" status --short
x git -C "$WORK/red" hash-object "wallet-web/$PRT"
x git -C "$WORK/src" rev-parse "$HEAD_SHA:wallet-web/$PRT"
check "RED test blob = head blob" [ "$(git -C "$WORK/red" hash-object "wallet-web/$PRT")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:wallet-web/$PRT")" ]
check "RED tree differs from base only by the new test file" [ "$(git -C "$WORK/red" status --short)" = "?? wallet-web/$PRT" ]
check "RED production code = base (rpc-client.js, tx-builder.js unchanged)" git -C "$WORK/red" diff --quiet "$BASE_SHA" -- wallet-web/src/lib/rpc-client.js wallet-web/src/lib/tx-builder.js

echo "## 2. npm ci and the full wallet-web suite at base and head"
for t in base head red; do npmci "$t"; done
suite base-full base 'src/lib/*.test.js'
suite head-full head 'src/lib/*.test.js'
nb=$(grep -oP '^# tests \K\d+' "$WORK/t-base-full.txt"); nh=$(grep -oP '^# tests \K\d+' "$WORK/t-head-full.txt")
check "base full suite: fail=0" grep -qx '# fail 0' "$WORK/t-base-full.txt"
check "head full suite: fail=0" grep -qx '# fail 0' "$WORK/t-head-full.txt"
check "head runs exactly 22 more tests than base ($nb -> $nh)" [ "$((nh - nb))" = 22 ]

echo "## 3. RED (base production code + PR test) and GREEN (head, the PR's 5-file command)"
suite red red $PRT
echo "# RED failing assertions (first error line per failing test):"
awk '/^not ok /{name=$0; cap=0} /^  error: /{cap=1; msg=substr($0,10); next}
  cap && /^  [a-zA-Z]+:/{cap=0; gsub(/ +/, " ", msg); print "#   " name " :: " msg}
  cap && !/^ *$/{msg=msg " " $0}' "$WORK/t-red.txt" | cut -c1-330
check "RED: tests=22 pass=9 fail=13 (PR claim: 13 failures)" [ "$(counts "$WORK/t-red.txt")" = "tests=22 pass=9 fail=13" ]
# shellcheck disable=SC2086  # $REL is a list of test files
suite green head $REL
check "GREEN: tests=103 pass=103 fail=0 (PR claim: 103/103)" [ "$(counts "$WORK/t-green.txt")" = "tests=103 pass=103 fail=0" ]

echo "## 4. merge head onto (pinned) current main $MAIN"
x git -C "$WORK/src" worktree add -q --detach "$WORK/merge" "$MAIN"
echo "\$ git merge --no-commit --no-ff $HEAD_SHA"
git -C "$WORK/merge" -c user.name=review -c user.email=review@example.invalid merge --no-commit --no-ff "$HEAD_SHA" 2>&1; mrc=$?
echo "# merge exit=$mrc"
x git -C "$WORK/merge" status --short
git -C "$WORK/merge" diff --name-only --diff-filter=U > "$WORK/conflicts.txt"
echo "# conflicted: $(tr '\n' ' ' < "$WORK/conflicts.txt") hunks=$(grep -c '^<<<<<<<' "$WORK/merge/wallet-web/src/lib/tx-builder.js")"
check "merge: exit 1, conflict only in wallet-web/src/lib/tx-builder.js (2 hunks)" \
  [ "$mrc $(cat "$WORK/conflicts.txt") $(grep -c '^<<<<<<<' "$WORK/merge/wallet-web/src/lib/tx-builder.js")" = "1 wallet-web/src/lib/tx-builder.js 2" ]
echo "# main's commits touching tx-builder.js / rpc-client.js since base:"
x git -C "$WORK/src" log --format='%h %s' "$BASE_SHA..$MAIN" -- wallet-web/src/lib/tx-builder.js wallet-web/src/lib/rpc-client.js
echo "# conflict hunk 1, main side (first 8 lines) - main already collects cancel attestations for root-profile orders:"
awk '/^<<<<<<< /{n++} n==1' "$WORK/merge/wallet-web/src/lib/tx-builder.js" | sed -n '1,8p;/ownedCancelAttestV3/p;/^=======/,/^>>>>>>>/p'
echo "# the auto-merged rpc-client.js now defines ownedCancelAttestV3 twice:"
x grep -n -A3 'async ownedCancelAttestV3' "$WORK/merge/wallet-web/src/lib/rpc-client.js"
check "auto-merged rpc-client.js has 2 ownedCancelAttestV3 definitions" [ "$(grep -c 'async ownedCancelAttestV3' "$WORK/merge/wallet-web/src/lib/rpc-client.js")" = 2 ]
echo "# which definition wins at runtime (class body: the later one) - probe in the merged tree:"
cat > "$WORK/merge/wallet-web/probe-dup.mjs" <<'EOF'
import { RpcClient } from './src/lib/rpc-client.js';
const c = new RpcClient('ws://127.0.0.1:1'); const calls = [];
c.call = async (...a) => { calls.push(a); return { ok: true }; };
await c.ownedCancelAttestV3('order', 'v1', 8);
console.log('PROBE merged ownedCancelAttestV3 params=' + JSON.stringify(calls[0][1]) + ' length=' + c.ownedCancelAttestV3.length);
EOF
echo "# merged tree: tx-builder.js taken from main (conflict resolved as 'ours'), rpc-client.js auto-merged, PR test added"
x git -C "$WORK/merge" checkout --ours -- wallet-web/src/lib/tx-builder.js
check "merged tx-builder.js == main" git -C "$WORK/merge" diff --quiet "$MAIN" -- wallet-web/src/lib/tx-builder.js
x box none merge node probe-dup.mjs
check "probe: the PR's 2-arg definition wins, attesting_epoch is dropped" [ "$(box none merge node probe-dup.mjs)" = 'PROBE merged ownedCancelAttestV3 params={"order_json":"order","validator_id":"v1"} length=2' ]
rm -f "$WORK/merge/wallet-web/probe-dup.mjs"
x git -C "$WORK/src" worktree add -q --detach "$WORK/main" "$MAIN"
for t in main merge; do npmci "$t"; done
suite main-full main 'src/lib/*.test.js'
suite merge-full merge 'src/lib/*.test.js'
check "current main full suite: fail=0" grep -qx '# fail 0' "$WORK/t-main-full.txt"
echo "# merged tree, PR test file only:"
suite merge-pr merge $PRT
names() { grep -E '^not ok ' "$1" | sed 's/^not ok [0-9]* - //' | sort; }
check "merged tree (main tx-builder + auto-merged rpc-client + PR test): main's tests all pass, the 21 failures are exactly the PR test failures" \
  [ "$(counts "$WORK/t-merge-full.txt") | $(names "$WORK/t-merge-full.txt" | md5sum)" = "tests=376 pass=355 fail=21 | $(names "$WORK/t-merge-pr.txt" | md5sum)" ]

echo "## 5. pre-declared edge cases (edge.test.js header) at head"
x sed -n '1,12p' "$HERE/edge.test.js"
x cp "$HERE/edge.test.js" "$WORK/head/wallet-web/src/lib/zz-edge.test.js"
suite edge head src/lib/zz-edge.test.js
grep -E '^# EDGE' "$WORK/t-edge.txt"
check "edge: tests=7 pass=7 fail=0" [ "$(counts "$WORK/t-edge.txt")" = "tests=7 pass=7 fail=0" ]
edge_ok() { local t=$WORK/t-edge.txt
  grep -q '^# EDGE E1 submissions=1 attestCalls=2 retryAttestations=null$' "$t" \
  && grep -q '^# EDGE-ERROR fastpay_recovery_pending FastPay cancellation has 2/3 attestations' "$t" \
  && grep -q '^# EDGE E2a submissions=1 attestCalls=0 retryAttestations=null$' "$t" \
  && grep -q '^# EDGE E2b submissions=2 attestCalls=4 retryAttestations=\["v0","v1","v3"\]$' "$t" \
  && [ "$(grep -c '^# EDGE E3 .* submissions=1 attestCalls=4 retryAttestations=null$' "$t")" = 2 ] \
  && grep -q '^# EDGE E4a submissions=1 attestCalls=0 retryAttestations=null$' "$t" \
  && grep -q '^# EDGE E4b submissions=2 attestCalls=4 ' "$t"; }
check "edge: every EDGE line as declared (E1 2/3 pending, E2a 0 calls, E2b distinct v0,v1,v3, E3 x2 pending, E4a/E4b 1/2 submissions)" edge_ok

echo "## 6. protocol cross-check: wallet JS at head vs Rust on main $MAIN"
js() { echo "# $1 @head"; git -C "$WORK/src" show "$HEAD_SHA:wallet-web/src/lib/$1" | grep -nE "$2"; }
rs() { echo "# $1 @main"; git -C "$WORK/src" show "$MAIN:$1" | grep -nE "$2"; }
js rpc-client.js "ownedCancelAttestV3|'owned_cancel_attest_v3'"
js tx-builder.js "postfiat-fastpay-cancel-attestation-v1|attestation\.(validator_id|domain|committee_epoch|lock_id|inputs|signature_hex)|InsufficientQuorum|fastpay_recovery_decision_rejected|cancel_attestations =|submitted_at_height ="
rsl() { echo "# $1 @main L$2-L$3"; git -C "$WORK/src" show "$MAIN:$1" | sed -n "$2,$3{=;p}" | paste -d' ' - -; }
rsl crates/node/src/rpc_cli.rs 1605 1625
rsl crates/types/src/fastpay_recovery_types.rs 1217 1226
rsl crates/types/src/fastpay_recovery_types.rs 1271 1271
rsl crates/types/src/fastpay_recovery_types.rs 1296 1309
rsl crates/types/src/fastpay_recovery_types.rs 90 98
rsl crates/execution/src/owned_transfer.rs 38 38
rsl crates/execution/src/owned_transfer_recovery.rs 1726 1752
rsl crates/execution/src/fastlane_primary.rs 366 386
rsl crates/execution/src/fastlane_primary.rs 446 450
echo "# Rust references to the attesting_epoch param that main's wallet sends (git grep on main, *.rs):"
echo "\$ git grep -c attesting_epoch $MAIN -- '*.rs'"
n=$(git -C "$WORK/src" grep -c attesting_epoch "$MAIN" -- '*.rs' | wc -l); echo "# files with a match: $n"

echo "## 7. cleanup + live-node guard"
x git -C "$WORK/src" worktree prune
rm -rf "$WORK"; echo "# removed run scratch (clone, worktrees, node_modules)"
live after
A1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
A2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)
echo "# pinned after: postfiatd $A1"
echo "# pinned after: postfiatd-sentry $A2"
check "postfiatd: same container id, StartedAt and RestartCount before/after" [ "$L1" = "$A1" ]
check "postfiatd-sentry: same container id, StartedAt and RestartCount before/after" [ "$L2" = "$A2" ]
echo "# task_9851 PR #503 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
