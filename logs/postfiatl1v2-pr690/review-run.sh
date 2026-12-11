#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #690 ("Wave D: r9 testnet P1 hardening
# sweep", goodalexander), pinned head 2fc0b4c against base 5d522dc, scoped to two items:
#   A. validator signer guard: root-profile (ML-DSA-87) FastPay order votes and cancel
#      attestations capped at FASTPAY_COMPACT_INPUT_CAP = 64 inputs (was the legacy 16)
#   B. compact vs legacy recovery filing forms: rpc_sdk build_fastpay_recovery_confirmation_in_form
#      and wallet-web TxBuilder.recoverFastPay gating on the chain's compact activation height
# Steps:
#   1. anonymous clone; base, pinned head and current PR tip pinned; tip - head = 1 test-only commit
#   2. trees: head (+ scratch probe appended), RED = head with the 4 fix files reverted to base
#      (+ the same probe), base (untouched)
#   3. cargo fetch (network), then every build and test in throwaway rust:1.95.0-bookworm /
#      node:22-bookworm-slim containers with --network none, in EMPTY target dirs
#   4. the PR's 3 tests: GREEN on head; RED tree: signer-guard test fails at 17 inputs,
#      rpc_sdk test does not compile, wallet-web test fails on the legacy tag
#   5. scratch probes (probe/): 0/1/16/17/63/64/65 inputs (order + cancel attestation, refusals
#      leave the ledger and every byte of the guard dir unchanged), ML-DSA-65 cap 2048/2049;
#      wallet confirmation at activation h-1/h/h+1 and 7 status() fail-closed cases
#   6. suites on head vs base: node validator_signer_guard, rpc_sdk (all targets), wallet-web;
#      every failure classified pre-existing (fails on base too) or introduced
#   7. live-node guard: postfiatd (validator) and postfiatd-sentry are only read
#      (docker inspect, pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
BASE_SHA=5d522dc0f3a201e432d5efbc834754764f28c070
HEAD_SHA=2fc0b4cb35145bfec3388391155dc4f2ffec41db
TIP_SHA=7c8d59ec272ffe4be7e591099525b6b07e007303
FIX_FILES="crates/node/src/validator_signer_guard/fastpay.rs crates/rpc_sdk/src/fastpay_filing.rs crates/rpc_sdk/src/lib.rs wallet-web/src/lib/tx-builder.js"
GUARD_TESTS=crates/node/src/validator_signer_guard/tests.rs
NODE_PR_TEST=validator_signer_guard::tests::fastpay_rule::root_profile_signer_guard_allows_up_to_64_inputs_and_refuses_65
SDK_PR_TEST=recovery_filing_and_confirmation_gate_compact_vs_legacy_form
WEB_PR_TEST='root recovery gates reveal, cancel, and confirmation tags on compact activation height'
FEAT=new-devnet-accounts
NODE_IMG=node:22-bookworm-slim
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr690rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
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
tgt() { echo "pr690-rec-$1-$STAMP"; }
# build <label> <tree> <cargo args...>: offline, --network none, filtered output kept in build-<label>.txt
build() {
  local label=$1 tree=$2; shift 2
  local t0; t0=$(date +%s)
  printf '$ PF_NET=none pr690-cargo.sh %s %s' "$tree" "$(tgt "$tree")"; printf ' %q' "$@"; printf '\n'
  PF_NET=none "$HERE/pr690-cargo.sh" "$WORK/$tree" "$(tgt "$tree")" "$@" > "$WORK/build-$label.txt" 2>&1
  local rc=$?
  grep -vP '^ +(Compiling (?!postfiat-node |postfiat-rpc-sdk )|Downloaded |Downloading |Fresh )' "$WORK/build-$label.txt"
  echo "# $label exit=$rc seconds=$(( $(date +%s) - t0 ))"
  return $rc
}
node_exe() { grep -oP 'Executable unittests src/lib.rs \(/target/\Kdebug/deps/postfiat_node-[0-9a-f]+' "$WORK/build-$1.txt" | tail -1; }
# run_node <tree> <exe> <libtest args...>: the node lib test executable, --network none, 900 s cap
run_node() { local tree=$1 exe=$2; shift 2
  printf '$ [--network none] /target/%s' "$exe"; printf ' %q' "$@"; printf '\n'
  docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$HOME/.cache/$(tgt "$tree"):/target:ro" -v "$WORK/$tree:/src:ro" -w /src/crates/node rust:1.95.0-bookworm \
    timeout -k 10 900 "/target/$exe" "$@"; }
# web <tree> <cmd...>: node:22 container, --network none, repo mounted read-only
web() { local tree=$1; shift
  printf '$ [--network none %s, %s/wallet-web ro]' "$NODE_IMG" "$tree"; printf ' %q' "$@"; printf '\n'
  docker run --rm --network none --cpus 1 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$WORK/$tree:/src:ro" -w /src/wallet-web "$NODE_IMG" timeout -k 10 900 "$@"; }
summary() { grep -E '^test result:|^# (tests|pass|fail) ' "$1"; }
failing_rust() { grep -oP '^test \K\S+(?= \.\.\. FAILED$)' "$1" | sort -u; }
failing_web() { grep -oP '^ *not ok \d+ - \K.*' "$1" | sort -u; }

echo "# task_31dd PR #690 review run start $(date -u +%FT%TZ)"
for f in review-run.sh pr690-cargo.sh probe/pr690_probe.rs probe/pr690-probe.test.js; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
x docker image inspect -f '{{index .RepoDigests 0}}' rust:1.95.0-bookworm "$NODE_IMG"
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)

echo "# one build container at a time (7.9 GB host, no swap): no other rust/node container may be running"
check "no other rust:1.95.0-bookworm or $NODE_IMG container running" \
  [ -z "$(docker ps -q --filter ancestor=rust:1.95.0-bookworm)$(docker ps -q --filter ancestor="$NODE_IMG")" ]
[ "$FAILS" = 0 ] || { echo "# stop: preflight fails=$FAILS"; exit 1; }

echo "## 1. anonymous clone and pins"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/690/head
x git -C "$WORK/src" rev-parse FETCH_HEAD
check "pinned head $HEAD_SHA is in the PR's history" git -C "$WORK/src" merge-base --is-ancestor "$HEAD_SHA" FETCH_HEAD
check "merge-base(pinned head, origin/main) = base $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
x git -C "$WORK/src" log --format='%H %cI %s' "$BASE_SHA^!" "$HEAD_SHA^!" "$TIP_SHA^!"
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA" -- $FIX_FILES $GUARD_TESTS crates/rpc_sdk/tests wallet-web/src/lib/tx-builder.test.js
echo "# commits after the pinned head on the PR branch (at review time):"
x git -C "$WORK/src" log --format='%H %s' "$HEAD_SHA..$TIP_SHA"
check "pinned head .. $TIP_SHA changes only $GUARD_TESTS" [ "$(git -C "$WORK/src" diff --name-only "$HEAD_SHA" "$TIP_SHA")" = "$GUARD_TESTS" ]
x git -C "$WORK/src" diff "$HEAD_SHA" "$TIP_SHA"

echo "## 2. trees"
for t in head red base; do
  r=$HEAD_SHA; [ $t = base ] && r=$BASE_SHA
  x git -C "$WORK/src" worktree add -q --detach "$WORK/$t" "$r"
done
echo "# RED = pinned head with the PR's fix files reverted to base (tests stay at head)"
for f in $FIX_FILES; do x git -C "$WORK/red" checkout "$BASE_SHA" -- "$f"; done
x git -C "$WORK/red" diff --cached --stat
check "RED differs from head only in the 4 fix files" [ "$(git -C "$WORK/red" diff --cached --name-only "$HEAD_SHA" | tr '\n' ' ')" = "$(tr ' ' '\n' <<< "$FIX_FILES" | sort | tr '\n' ' ')" ]
echo "# scratch probe (unpushed): appended to $GUARD_TESTS and copied to wallet-web/src/lib/ in head and RED"
for t in head red; do
  cat "$HERE/probe/pr690_probe.rs" >> "$WORK/$t/$GUARD_TESTS"
  cp "$HERE/probe/pr690-probe.test.js" "$WORK/$t/wallet-web/src/lib/"
  x git -C "$WORK/$t" diff --numstat -- "$GUARD_TESTS"
done
check "probe is a pure append (deletions 0, additions = probe lines $(wc -l < "$HERE/probe/pr690_probe.rs"))" \
  [ "$(git -C "$WORK/head" diff --numstat -- "$GUARD_TESTS" | cut -f1,2)" = "$(wc -l < "$HERE/probe/pr690_probe.rs")	0" ]
x git -C "$WORK/head" status --short
x git -C "$WORK/red" status --short
x git -C "$WORK/base" status --short

echo "## 3. dependency fetch (network), then offline sealed builds in empty target dirs"
check "target dirs are new" [ ! -e "$HOME/.cache/$(tgt head)" ] && [ ! -e "$HOME/.cache/$(tgt red)" ] && [ ! -e "$HOME/.cache/$(tgt base)" ]
x docker run --rm --network none rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version'
for t in head base; do
  x "$HERE/pr690-cargo.sh" "$WORK/$t" "$(tgt "$t")" fetch --locked -q
done
for t in head red base; do
  build "$t-node" "$t" test --no-run --locked -p postfiat-node --lib --features "$FEAT"
  rc=$?; [ $rc = 0 ] || FAILS=$((FAILS + 1))
done
build head-sdk head test --no-run --locked -p postfiat-rpc-sdk --features "$FEAT"; [ $? = 0 ] || FAILS=$((FAILS + 1))
build base-sdk base test --no-run --locked -p postfiat-rpc-sdk --features "$FEAT"; [ $? = 0 ] || FAILS=$((FAILS + 1))
build red-sdk red test --no-run --locked -p postfiat-rpc-sdk --features "$FEAT" --test fastpay_compact_filing
rc=$?; echo "# RED rpc_sdk build exit=$rc (expected 101: the PR test imports the reverted builder)"
check "RED rpc_sdk test target does not compile: unresolved import build_fastpay_recovery_confirmation_in_form" \
  eval '[ "$rc" = 101 ] && grep -q "error\[E0432\]: unresolved import" "$WORK/build-red-sdk.txt" && grep -q "build_fastpay_recovery_confirmation_in_form" "$WORK/build-red-sdk.txt"'
HE=$(node_exe head-node); RE=$(node_exe red-node); BE=$(node_exe base-node)
echo "# node lib test executables: head $HE red $RE base $BE"
check "3 node test executables found" [ -n "$HE" ] && [ -n "$RE" ] && [ -n "$BE" ]
for t in head red base; do
  e=$HE; [ $t = red ] && e=$RE; [ $t = base ] && e=$BE
  echo "# sha256 $t $e $(sha256sum "$HOME/.cache/$(tgt "$t")/$e" | cut -c1-64)"
done
echo "# wallet-web dependencies (network, --ignore-scripts), per tree"
for t in head red base; do
  printf '$ [%s bridge] npm ci --no-audit --no-fund --ignore-scripts (%s/wallet-web)\n' "$NODE_IMG" "$t"
  docker run --rm --cpus 1 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e npm_config_cache=/tmp/.npm -e npm_config_update_notifier=false -v "$WORK/$t/wallet-web:/w" -w /w "$NODE_IMG" \
    npm ci --no-audit --no-fund --ignore-scripts > "$WORK/npm-$t.txt" 2>&1
  rc=$?; grep -E '^added ' "$WORK/npm-$t.txt"; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1))
done
[ "$FAILS" = 0 ] || { echo "# stop: fails=$FAILS before the tests"; echo "# task_31dd PR #690 review run end $(date -u +%FT%TZ) fails=$FAILS"; exit 1; }

echo "## 4. the PR's tests: GREEN on head, RED with the fix reverted"
echo "### 4a node signer guard: $NODE_PR_TEST"
run_node head "$HE" --exact "$NODE_PR_TEST" --test-threads 1 > "$WORK/pr-node-head.txt" 2>&1; rc=$?
cat "$WORK/pr-node-head.txt"; echo "# exit=$rc"
check "GREEN node: exit 0, 1 passed" eval '[ $rc = 0 ] && grep -q "^test result: ok\. 1 passed; 0 failed" "$WORK/pr-node-head.txt"'
run_node red "$RE" --exact "$NODE_PR_TEST" --test-threads 1 > "$WORK/pr-node-red.txt" 2>&1; rc=$?
cat "$WORK/pr-node-red.txt"; echo "# exit=$rc (expected 101)"
check "RED node: exit 101, fails on the 17-input order vote (legacy cap 16) with validator_signer_message_invalid" \
  eval '[ $rc = 101 ] && grep -q "order vote 17 inputs: .*validator_signer_message_invalid" "$WORK/pr-node-red.txt"'
echo "### 4b rpc_sdk: $SDK_PR_TEST"
printf '$ PF_NET=none pr690-cargo.sh head %s test --locked -p postfiat-rpc-sdk --features %s --test fastpay_compact_filing %s -- --exact\n' "$(tgt head)" "$FEAT" "$SDK_PR_TEST"
PF_NET=none "$HERE/pr690-cargo.sh" "$WORK/head" "$(tgt head)" test --locked -p postfiat-rpc-sdk --features "$FEAT" \
  --test fastpay_compact_filing "$SDK_PR_TEST" -- --exact > "$WORK/pr-sdk-head.txt" 2>&1; rc=$?
grep -vE '^ +(Compiling|Fresh|Finished|Running) ' "$WORK/pr-sdk-head.txt"; echo "# exit=$rc"
check "GREEN rpc_sdk: exit 0, 1 passed" eval '[ $rc = 0 ] && grep -q "^test result: ok\. 1 passed; 0 failed" "$WORK/pr-sdk-head.txt"'
echo "# RED rpc_sdk: see step 3 (does not compile)"
echo "### 4c wallet-web: $WEB_PR_TEST"
web head node --test --test-name-pattern "$WEB_PR_TEST" src/lib/tx-builder.test.js > "$WORK/pr-web-head.txt" 2>&1; rc=$?
grep -E '^ *(ok|not ok) |^# (tests|pass|fail) ' "$WORK/pr-web-head.txt" | grep -v '# SKIP'; echo "# exit=$rc"
check "GREEN wallet-web: exit 0, the PR test ok" eval '[ $rc = 0 ] && grep -qF "ok" "$WORK/pr-web-head.txt" && grep -qE "^ *ok [0-9]+ - $WEB_PR_TEST\$" "$WORK/pr-web-head.txt"'
web red node --test --test-name-pattern "$WEB_PR_TEST" src/lib/tx-builder.test.js > "$WORK/pr-web-red.txt" 2>&1; rc=$?
grep -E '^ *(ok|not ok) |^# (tests|pass|fail) |expected:|actual:' "$WORK/pr-web-red.txt" | grep -v '# SKIP'; echo "# exit=$rc (expected 1)"
check "RED wallet-web: the PR test fails, legacy tag where compact is expected" \
  eval '[ $rc = 1 ] && grep -qE "^ *not ok [0-9]+ - $WEB_PR_TEST\$" "$WORK/pr-web-red.txt" && grep -q "expected: .fast_pay_compact_recovery_reveal." "$WORK/pr-web-red.txt"'

echo "## 5. scratch probes"
echo "### 5a signer guard input edges (head GREEN, RED shows the old cap)"
run_node head "$HE" pr690_probe --test-threads 1 --nocapture > "$WORK/probe-node-head.txt" 2>&1; rc=$?
cat "$WORK/probe-node-head.txt"; echo "# exit=$rc"
check "probe head: exit 0, 2 passed" eval '[ $rc = 0 ] && grep -q "^test result: ok\. 2 passed; 0 failed" "$WORK/probe-node-head.txt"'
check "probe head: 14 root edge lines (7 counts x order/cancel) + 10 ML-DSA-65 lines" \
  eval '[ "$(grep -o "PROBE ok   root/ML-DSA-87 " "$WORK/probe-node-head.txt" | wc -l)" = 14 ] && [ "$(grep -o "PROBE ok   non-root/ML-DSA-65 " "$WORK/probe-node-head.txt" | wc -l)" = 10 ]'
check "probe head: inputs 65 refused for order and cancel with disk bytes unchanged" \
  eval '[ "$(grep -c "root/ML-DSA-87 .* inputs=65 refused validator_signer_message_invalid .* disk bytes unchanged" "$WORK/probe-node-head.txt")" = 2 ]'
run_node red "$RE" pr690_probe --test-threads 1 --nocapture > "$WORK/probe-node-red.txt" 2>&1; rc=$?
cat "$WORK/probe-node-red.txt"; echo "# exit=$rc (expected 101)"
check "probe RED: root edges fail at 17 inputs (old cap 16), ML-DSA-65 cap unchanged" \
  eval '[ $rc = 101 ] && grep -q "PROBE FAIL root/ML-DSA-87 order inputs=17" "$WORK/probe-node-red.txt" && [ "$(grep -o "PROBE ok   non-root/ML-DSA-65 " "$WORK/probe-node-red.txt" | wc -l)" = 10 ] && grep -q "^test result: FAILED. 1 passed; 1 failed" "$WORK/probe-node-red.txt" && [ "$(grep -c "^    validator_signer_guard::tests::pr690_probe::pr690_probe_root_profile_input_edges$" "$WORK/probe-node-red.txt")" = 1 ]'
echo "### 5b wallet recovery confirmation at activation h-1/h/h+1 and status() fail-closed"
web head node --test src/lib/pr690-probe.test.js > "$WORK/probe-web-head.txt" 2>&1; rc=$?
grep -E '^ *(ok|not ok) |PROBE|^# (tests|pass|fail) ' "$WORK/probe-web-head.txt"; echo "# exit=$rc"
check "probe wallet head: exit 0, 10 pass" eval '[ $rc = 0 ] && grep -q "^# pass 10$" "$WORK/probe-web-head.txt" && grep -q "^# fail 0$" "$WORK/probe-web-head.txt"'
web red node --test src/lib/pr690-probe.test.js > "$WORK/probe-web-red.txt" 2>&1; rc=$?
grep -E '^ *(ok|not ok) |^# (tests|pass|fail) ' "$WORK/probe-web-red.txt"; echo "# exit=$rc (expected 1)"
check "probe wallet RED: all 10 fail (no confirmation gating, no status() gate)" \
  eval '[ $rc = 1 ] && grep -q "^# fail 10$" "$WORK/probe-web-red.txt"'

echo "## 6. touched suites, head vs base (probe tests skipped on head)"
echo "### 6a node validator_signer_guard"
run_node head "$HE" validator_signer_guard --skip pr690_probe --test-threads 2 > "$WORK/s-node-head.txt" 2>&1; rc_h=$?
run_node base "$BE" validator_signer_guard --test-threads 2 > "$WORK/s-node-base.txt" 2>&1; rc_b=$?
for t in head base; do echo "# $t:"; summary "$WORK/s-node-$t.txt"; grep -E '\.\.\. FAILED$' "$WORK/s-node-$t.txt"; done
echo "# exit head=$rc_h base=$rc_b"
echo "### 6b rpc_sdk (all targets)"
rc_s_head=-; rc_s_base=-
for t in head base; do
  printf '$ PF_NET=none pr690-cargo.sh %s %s test --locked -p postfiat-rpc-sdk --features %s --no-fail-fast\n' "$t" "$(tgt "$t")" "$FEAT"
  PF_NET=none "$HERE/pr690-cargo.sh" "$WORK/$t" "$(tgt "$t")" test --locked -p postfiat-rpc-sdk --features "$FEAT" --no-fail-fast > "$WORK/s-sdk-$t.txt" 2>&1
  rc=$?; if [ "$t" = head ]; then rc_s_head=$rc; else rc_s_base=$rc; fi
  echo "# $t:"; grep -E '^ +Running |^test result:' "$WORK/s-sdk-$t.txt"; grep -E '\.\.\. FAILED$' "$WORK/s-sdk-$t.txt"
done
echo "# exit head=$rc_s_head base=$rc_s_base"
echo "### 6c wallet-web (npm test = node --test src/lib/*.test.js; probe file excluded on head)"
web head sh -c 'node --test $(ls src/lib/*.test.js | grep -v pr690-probe)' > "$WORK/s-web-head.txt" 2>&1; rc_wh=$?
web base sh -c 'node --test src/lib/*.test.js' > "$WORK/s-web-base.txt" 2>&1; rc_wb=$?
for t in head base; do echo "# $t:"; grep -E '^# (tests|pass|fail) ' "$WORK/s-web-$t.txt"; grep -E '^ *not ok ' "$WORK/s-web-$t.txt"; done
echo "# exit head=$rc_wh base=$rc_wb"
echo "### 6d classification"
classify() { # classify <suite> <head-file> <base-file> <failing-fn>
  local h b; h=$($4 "$2"); b=$($4 "$3")
  local intro pre fixed
  intro=$(comm -23 <(echo "$h" | sed '/^$/d') <(echo "$b" | sed '/^$/d'))
  pre=$(comm -12 <(echo "$h" | sed '/^$/d') <(echo "$b" | sed '/^$/d'))
  fixed=$(comm -13 <(echo "$h" | sed '/^$/d') <(echo "$b" | sed '/^$/d'))
  echo "CLASSIFY $1 head_failures=$(echo "$h" | sed '/^$/d' | wc -l) base_failures=$(echo "$b" | sed '/^$/d' | wc -l) introduced=$(echo "$intro" | sed '/^$/d' | wc -l) pre_existing=$(echo "$pre" | sed '/^$/d' | wc -l) fixed_by_pr=$(echo "$fixed" | sed '/^$/d' | wc -l)"
  echo "$intro" | sed '/^$/d; s/^/  INTRODUCED /'; echo "$pre" | sed '/^$/d; s/^/  PRE-EXISTING /'; echo "$fixed" | sed '/^$/d; s/^/  FIXED-BY-PR /'
  [ -z "$(echo "$intro" | sed '/^$/d')" ]; }
check "node validator_signer_guard: no failure introduced by the PR" classify node-signer-guard "$WORK/s-node-head.txt" "$WORK/s-node-base.txt" failing_rust
check "rpc_sdk: no failure introduced by the PR" classify rpc_sdk "$WORK/s-sdk-head.txt" "$WORK/s-sdk-base.txt" failing_rust
check "wallet-web: no failure introduced by the PR" classify wallet-web "$WORK/s-web-head.txt" "$WORK/s-web-base.txt" failing_web
check "every suite produced a result line on head and base" eval '[ -n "$(summary "$WORK/s-node-head.txt")" ] && [ -n "$(summary "$WORK/s-node-base.txt")" ] && grep -q "^test result:" "$WORK/s-sdk-head.txt" && grep -q "^test result:" "$WORK/s-sdk-base.txt" && grep -q "^# tests " "$WORK/s-web-head.txt" && grep -q "^# tests " "$WORK/s-web-base.txt"'

echo "## 7. live node guard"
live after
check "postfiatd not restarted/recreated during the run" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry not restarted/recreated during the run" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)" = "$L2" ]
for t in head red base; do rm -rf "${HOME:?}/.cache/$(tgt "$t")"; done
rm -rf "$WORK"
echo "# task_31dd PR #690 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
