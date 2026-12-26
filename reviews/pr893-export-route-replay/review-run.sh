#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #893 (export receipts after the route moves on:
# archive replay up to the export, settled-export refusal): pins and diff scope, the PR's lib test
# keeps_what_the_block_runs_up_to_the_named_transaction, its ignored export-receipt command and the export-rotation
# tests at head, the PR's tests applied onto base (red), review-only edge rows that print every compared raw value,
# 11 single-site mutants with the tests that kill each, and the file:line clause table.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with ~25 GB free (two Rust target dirs)
#   <out dir>             new or empty dir; receives the per-step logs
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, and inside
# throwaway containers of the local image rust:1.95.0-bookworm (never pulled here): crates.io and the toolchain
# components rust-toolchain.toml asks for. The PR's tests start local test networks on loopback inside the
# container. Nothing touches a running node; no real key, wallet or RPC. The test chain the receipt test leaves
# (it holds throwaway devnet keys) stays in the scratch dir and is never copied to the out dir.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=b3a75913b5d400e30c7643b7aa563b0b709dfcd6   # PR head reviewed
BASE=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # PR base (= merge base)
PR=893
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
MEM=${MEM:-5500m}
T4=crates/node/src/pfusdc_tier4.rs
EA=crates/node/src/execution_actions.rs
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
for tool in git python3 curl grep sed sort awk sha256sum docker; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 25 ] || { echo "need >= 25 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }
MUTANTS=${MUTANTS:-$(python3 -I "$HERE/mutants.py" list | cut -f1 | tr '\n' ' ')}

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed "s|$SCR|<scratch>|g; s|$OUT|<out>|g; s|$HERE|<bundle>|g; s|$REPO|<l1v2>|g; s|$HOME|<home>|g"; }
box() { # <cmd...>: throwaway container (network on for crates.io), as this user, scratch at the same path
  docker run --rm --memory "$MEM" --memory-swap "$MEM" --cpus 2 --user "$(id -u):$(id -g)" -e HOME="$SCR/home" \
    -v "$SCR:$SCR" -v "$HERE:/b:ro" -w "$SCR" "$IMG" "$@"
}
st() { grep -oE "^STEP $2 rc=[0-9]+" "$1" | tail -1 | sed 's/.*rc=//'; }
results() { grep -E '^test result: ' "$1" | sed 's/; finished in .*//' | tr '\n' ' '; }
fsec() { # <log> <test prefix>: the captured-output sections of failed tests whose name starts with the prefix
  awk -v pre="---- $2" 'index($0, "---- ") == 1 {p = (index($0, pre) == 1 && $NF == "----")} /^failures:$/ {p = 0} p' "$1"
}
timed() { local t0=$SECONDS; "$@"; echo "# elapsed $((SECONDS - t0)) s"; }

echo "pr893 export route replay review run - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh mutants.py edge_pr893.rs | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
echo "mutants: $MUTANTS"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19), container memory $MEM"

step "1. pins and diff scope"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
for c in "$HEAD" "$BASE"; do git -C "$REPO" cat-file -e "$c^{commit}"; check $? "commit $c present"; done
LS=$(git -C "$REPO" ls-remote origin "refs/pull/$PR/head")
echo "ls-remote $LS"
if grep -q "^$HEAD	refs/pull/$PR/head$" <<<"$LS"; then echo "PR #$PR head is still $HEAD"
else echo "note: PR #$PR head has moved past $HEAD; this run reviews the pinned $HEAD only"; fi
curl -fsS --retry 3 "$API" > "$SCR/api.json"
python3 -I -c 'import json, sys
p = json.load(open(sys.argv[1]))
print("api state=%s merged=%s head=%s base_ref=%s author=%s changed_files=%s additions=%s deletions=%s" % (
      p["state"], p["merged"], p["head"]["sha"], p["base"]["ref"], p["user"]["login"], p["changed_files"],
      p["additions"], p["deletions"]))' "$SCR/api.json" | tee "$SCR/api.txt"
[ "$(git -C "$REPO" merge-base "$HEAD" "$BASE")" = "$BASE" ]; check $? "merge-base(head, base) = base $BASE"
git -C "$REPO" diff --stat "$BASE" "$HEAD" | sed 's/^/diffstat /'
[ "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | wc -l)" -eq 13 ]; check $? "13 files changed base..head"
git clone -q --no-checkout "$REPO" "$SCR/head" && git -C "$SCR/head" checkout -q "$HEAD"
git clone -q --no-checkout "$REPO" "$SCR/base" && git -C "$SCR/base" checkout -q "$BASE"
[ "$(git -C "$SCR/head" rev-parse HEAD)" = "$HEAD" ] && [ "$(git -C "$SCR/base" rev-parse HEAD)" = "$BASE" ]
check $? "scratch trees checked out at head and base"
git -C "$REPO" show "$BASE:$EA" | grep -c 'fn transparent_batch_through(' | sed 's/^/base: definitions of transparent_batch_through = /'
git -C "$REPO" show "$BASE:crates/node/src/main_parts/cli_dispatch.rs" | grep -c 'pftl_uniswap_export_proof_input' | sed 's/^/base: cli_dispatch.rs mentions of pftl_uniswap_export_proof_input = /'

step "2. the PR's tests at head (debug, CARGO_BUILD_JOBS=1)"
box bash /b/inner.sh "$SCR" head-lib > "$OUT/head-lib.log" 2>&1
red < "$OUT/head-lib.log"
[ "$(st "$OUT/head-lib.log" head-lib)" = 0 ] \
  && grep -qx 'test execution_actions::transparent_batch_through_tests::keeps_what_the_block_runs_up_to_the_named_transaction ... ok' "$OUT/head-lib.log" \
  && grep -qE '^test result: ok\. 1 passed; 0 failed; 0 ignored' "$OUT/head-lib.log"
check $? "head lib: keeps_what_the_block_runs_up_to_the_named_transaction ok ($(results "$OUT/head-lib.log"))"
timed box bash /b/inner.sh "$SCR" head-receipt > "$OUT/head-receipt.log" 2>&1
red < "$OUT/head-receipt.log"
[ "$(st "$OUT/head-receipt.log" head-receipt)" = 0 ] \
  && grep -q '^test pftl_uniswap_export_receipt_tests::queued_exports_verify_in_the_export_guests_after_the_route_moves_on \.\.\. ' "$OUT/head-receipt.log" \
  && grep -qE '^test result: ok\. 1 passed; 0 failed; 0 ignored' "$OUT/head-receipt.log"
check $? "head bin: the PR's ignored export-receipt command ran and passed ($(results "$OUT/head-receipt.log")); --nocapture as documented, so its output follows the test name line"
grep -q '^fixture files: chain exports.json receipt.json $' "$OUT/head-receipt.log"
check $? "the receipt test left chain, exports.json and receipt.json in <scratch>/fixture"
timed box bash /b/inner.sh "$SCR" head-rotation > "$OUT/head-rotation.log" 2>&1
red < "$OUT/head-rotation.log"
[ "$(st "$OUT/head-rotation.log" head-rotation)" = 0 ] && grep -qE '^test result: ok\. [1-9][0-9]* passed; 0 failed' "$OUT/head-rotation.log"
check $? "head bin: pftl_uniswap_export_rotation_tests:: rc=0, 0 failed ($(results "$OUT/head-rotation.log"))"
grep -E '^test pftl_uniswap_export_rotation_tests::.* \.\.\. (ok|FAILED|ignored)$' "$OUT/head-rotation.log" | sed 's/^/rotation /'

step "3. the PR's tests applied onto base (red)"
box bash /b/inner.sh "$SCR" base-red > "$OUT/base-red.log" 2>&1
grep -E '^(base |== |STEP |test result:|error(\[E[0-9]+\])?: |  --> |test .* \.\.\. (ok|FAILED)$)' "$OUT/base-red.log" | red
# shellcheck disable=SC2016  # the backticks are rustc's, not a command substitution
[ "$(st "$OUT/base-red.log" base-lib)" != 0 ] \
  && grep -qE '^error\[E0425\]: cannot find function `transparent_batch_through`' "$OUT/base-red.log"
check $? "base + PR lib test: red, the lib test build fails (E0425: no transparent_batch_through at base)"
[ "$(st "$OUT/base-red.log" base-bin)" != 0 ] && grep -q 'pftl_uniswap_export_proof_input' "$OUT/base-red.log" \
  && ! grep -qE '^test pftl_uniswap_export_receipt_tests::.* \.\.\. ok$' "$OUT/base-red.log"
check $? "base + PR bin tests: red, the receipt test does not build (base has no pftl_uniswap_export_proof_input)"

step "4. review-only edge rows at head (every row prints the compared raw values)"
timed box bash /b/inner.sh "$SCR" edge > "$OUT/edge.log" 2>&1
red < "$OUT/edge.log"
[ "$(st "$OUT/edge.log" edge)" = 0 ] && grep -qE '^test result: ok\. 1 passed; 0 failed' "$OUT/edge.log" && grep -qx 'EDGE DONE' "$OUT/edge.log"
check $? "edge rows: 1 passed, 0 failed, EDGE DONE (their asserts are the claims in the README)"
echo "EDGE lines: $(grep -c '^EDGE ' "$OUT/edge.log"); rows: $(grep -oE '^EDGE E[0-9]+' "$OUT/edge.log" | sort -u | tr '\n' ' ' | sed 's/EDGE //g')"
[ "$(st "$OUT/edge.log" restored)" = 0 ]; check $? "head tree clean again after the edge rows"

step "5. mutants (each: apply, add the edge rows, run the PR's lib test + the edge rows, restore)"
python3 -I "$HERE/mutants.py" list | sed 's/^/mutant /; s/\t/: /'
nm=0; prk=0; edk=0; both=0
for m in $MUTANTS; do
  L=$OUT/mut-$m.log
  box bash /b/inner.sh "$SCR" mut "$m" > "$L" 2>&1
  grep -E '^(APPLIED|  [-+] |STEP |test .*(transparent_batch_through_tests|review_pr893_edges)::.* \.\.\. (ok|FAILED)$|test result:|error(\[E[0-9]+\])?: )' "$L" | red
  fsec "$L" "" | grep -E '^----|panicked|left:|right:|want ' | red
  [ "$(st "$L" apply)" = 0 ]; check $? "$m applied exactly once"
  errs=$(grep -E '^error(\[E[0-9]+\])?: |could not compile' "$L" | grep -v '^error: test failed, to rerun pass ')
  [ -n "$errs" ] && echo "$errs" | red
  [ -z "$errs" ]; check $? "$m compiles (a build failure is not a kill; cargo's 'error: test failed' line is not one)"
  n=0; for t in execution_actions::transparent_batch_through_tests::keeps_what_the_block_runs_up_to_the_named_transaction \
                pfusdc_tier4::review_pr893_edges::review_pr893_edge_rows; do
    grep -qE "^test $t \.\.\. (ok|FAILED)$" "$L" && n=$((n + 1)); done
  [ $n = 2 ]; check $? "$m: both tests ran to a result"
  pr=$(grep -qE '^test execution_actions::transparent_batch_through_tests::.* \.\.\. FAILED$' "$L" && echo keeps_what_the_block_runs_up_to_the_named_transaction)
  ed=$(grep -qE '^test pfusdc_tier4::review_pr893_edges::review_pr893_edge_rows \.\.\. FAILED$' "$L" && echo review_pr893_edge_rows)
  row=$(fsec "$L" pfusdc_tier4::review_pr893_edges:: | awk '/^EDGE E[0-9]/{last=$2} /panicked/{print last}' | sort -u | tr '\n' ',' | sed 's/,$//')
  echo "MUTANT_RESULT $m pr_test_failed=${pr:-none} edge_test_failed=${ed:-none} last_edge_row_before_panic=${row:-none}"
  nm=$((nm + 1)); [ -n "$pr" ] && prk=$((prk + 1)); [ -n "$ed" ] && edk=$((edk + 1)); [ -n "$pr$ed" ] && both=$((both + 1))
  [ "$(st "$L" restored)" = 0 ]; check $? "head tree clean again after $m"
done
echo "MUTANT_SUMMARY mutants=$nm killed_by_pr_lib_test=$prk killed_by_edge_rows=$edk killed_by_either=$both survived_all=$((nm - both))"

step "6. clause table lines cited in the review (pinned head)"
H=$SCR/head
cite() { # <file> <line> <fixed string expected on that line> <label>
  sed -n "${2}p" "$H/$1" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
cite "$T4" 384 '"block {} batch payload is not archived",' "missing archive message"
cite "$T4" 391 "step.governance_payload_json = archived(&step.block)?;" "every interior step needs its archived payload"
cite "$T4" 407 "if pftl_uniswap_route_state_hash(&stored) == receipt.state_after_hash {" "stored route fast path (receipt hash)"
cite "$T4" 420 "if block.header.height != receipt.block_height {" "replay acts only on the export's block"
cite "$T4" 431 "if operation.route_id == receipt.route_id" "candidate: same route"
cite "$T4" 432 "&& Some(&operation.packet_hash) == receipt.packet_hash.as_ref()" "candidate: same packet"
cite "$T4" 453 "pftl_uniswap_route_state_hash(route) == receipt.state_after_hash" "replayed route must hash to the receipt"
cite "$T4" 456 "if matching.is_some() {" "first matching candidate wins"
cite "$T4" 462 'Err(io::Error::other("the replay reached the export"))' "replay stops at the export's block"
cite "$T4" 469 '"the archive replay does not reproduce the route state of the export receipt",' "no candidate matched"
cite "$T4" 479 '"the route has changed since the export and the archive replay failed ({error}); ' "replay failed message"
cite "$T4" 511 ".find(|route| route.export_packets.contains_key(&options.packet_hash))" "stored route = first route holding the packet"
cite "$T4" 522 "if status != PFTL_UNISWAP_EXPORT_STATUS_SOURCE_DEBITED {" "settled refusal"
cite "$T4" 525 'format!("the export is already settled: {status}"),' "settled message"
cite "$T4" 533 "&& receipt.route_id == stored_route.route_id" "receipt must be on the stored route"
cite "$T4" 540 '"finalized export-debit receipt is unavailable",' "receipt unavailable message"
cite "$EA" 512 "pub(super) fn transparent_batch_through(" "transparent_batch_through"
cite "$EA" 521 "inputs.sort_by_key(|(_, input)| input.phase(ledger));" "phase order on root-account chains"
cite "$EA" 535 "if index == last {" "cut after the named transaction"
cite "$EA" 1506 "fn keeps_what_the_block_runs_up_to_the_named_transaction() {" "the PR's lib test"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
