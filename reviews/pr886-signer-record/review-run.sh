#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #886 ("FastPay signer record: prove what pruning must
# keep (#384)", kwandoletcher): diff scope and merge onto main, the two named Rust tests with red/green mutants,
# the repository's Lean checker (pinned Lean 4.20.0 + lean4checker) at head, base and the merge, axioms of the new
# theorems, weakened copies of the safe rule and further Lean mutants, and the model-vs-code lines cited in the
# review.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with ~20 GB free (Rust target, Lean builds)
#   <out dir>             new or empty dir; receives the per-step logs
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, the Lean
# release tarball (SHA-256 from the repo's formal/lean/lean-release.sha256), and inside throwaway containers of
# the local image rust:1.95.0-bookworm (never pulled here): the lean4checker tarball (SHA-256 from
# formal/lean/lean4checker.sha256), crates.io and the toolchain components rust-toolchain.toml asks for.
# Nothing touches a running node; no keys, wallet or RPC.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=7b3cb39864ac9cb9ae15058296da769e11a956a2   # PR head reviewed
BASE=804fdb674699c5e39db2355158d9ca9dfe2c9676   # PR base (= merge base)
MAIN=ba4ad64f9ad29c300a3eb320a0e63c2c3fe22c1a   # main when the review was requested
PR=886
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
LEAN_URL=https://github.com/leanprover/lean4/releases/download/v4.20.0/lean-4.20.0-linux.tar.zst
NODE_TEST=input_entries_must_outlive_the_recovery_window
EXEC_TEST=a_second_certificate_after_the_close_voids_a_payable_first_one
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
for tool in git python3 curl grep sed sort awk sha256sum zstd docker; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 20 ] || { echo "need >= 20 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed "s|$SCR|<scratch>|g; s|$OUT|<out>|g; s|$HERE|<bundle>|g; s|$REPO|<l1v2>|g; s|$HOME|<home>|g"; }
box() { # <network: net|none> <memory> <cmd...>: throwaway container, as this user, scratch + out at the same paths
  docker run --rm --network "$( [ "$1" = net ] && echo bridge || echo none )" --memory "$2" --memory-swap "$2" \
    --cpus 2 --user "$(id -u):$(id -g)" -e HOME="$SCR/home" -v "$SCR:$SCR" -v "$OUT:$OUT" -v "$HERE:/b:ro" \
    -w "$SCR" "$IMG" "${@:3}"
}

echo "pr886 signer record review run - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "main $MAIN"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh mutants.py | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"

step "1. pins, diff scope, merge onto main"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" "$MAIN" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
LS=$(git -C "$REPO" ls-remote origin "refs/pull/$PR/head" refs/heads/main)
while read -r line; do echo "ls-remote $line"; done <<<"$LS"
grep -q "^$HEAD	refs/pull/$PR/head$" <<<"$LS"; check $? "PR #$PR head is still $HEAD"
grep -q "^$MAIN	refs/heads/main$" <<<"$LS" || echo "note: main has moved past $MAIN; the merge below uses the pinned $MAIN"
PRJ=$(curl -fsS --retry 3 "$API")
python3 -I -c 'import json, sys
p = json.load(sys.stdin)
print("api state=%s merged=%s head=%s base_ref=%s author=%s changed_files=%s additions=%s deletions=%s" % (p["state"],
      p["merged"], p["head"]["sha"], p["base"]["ref"], p["user"]["login"], p["changed_files"], p["additions"], p["deletions"]))' <<<"$PRJ" | tee "$SCR/api.txt"
grep -q "^api state=open merged=False head=$HEAD base_ref=main " "$SCR/api.txt"; check $? "API: PR open, unmerged, head $HEAD, base branch main"
[ "$(git -C "$REPO" merge-base "$HEAD" "$BASE")" = "$BASE" ]; check $? "merge-base(head, base) = base $BASE"
git -C "$REPO" diff --stat "$BASE" "$HEAD" | sed 's/^/diffstat /'
git -C "$REPO" diff --name-status "$BASE" "$HEAD" | sed 's/^/diff /'
NFILES=$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | wc -l)
RUST=$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" -- '*.rs')
NONTEST=$(grep -vcE '(_tests\.rs|/tests\.rs|/tests/)' <<<"$RUST")
echo "files changed=$NFILES; .rs files: $(tr '\n' ' ' <<<"$RUST"); non-test .rs=$NONTEST"
[ "$NFILES" -eq 8 ] && [ "$NONTEST" -eq 0 ]; check $? "8 files changed, no Rust outside test files"
for f in $RUST; do
  ADDED_NONTEST=$(git -C "$REPO" diff -U0 "$BASE" "$HEAD" -- "$f" | grep -cE '^\+.*#\[cfg\(not\(test\)\)\]')
  [ "$ADDED_NONTEST" -eq 0 ]; check $? "$f: no cfg(not(test)) code added"
done
git clone -q --no-checkout "$REPO" "$SCR/head" && git -C "$SCR/head" checkout -q "$HEAD"
git clone -q --no-checkout "$REPO" "$SCR/base" && git -C "$SCR/base" checkout -q "$BASE"
git clone -q --no-checkout "$REPO" "$SCR/merge" && git -C "$SCR/merge" checkout -q "$MAIN"
echo "$ git merge --no-ff --no-edit $HEAD   (on main $MAIN)"
git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD" 2>&1 | red
MRC=${PIPESTATUS[0]}
[ "$MRC" -eq 0 ] && [ -z "$(git -C "$SCR/merge" status --porcelain)" ]; check $? "PR merges onto main $MAIN without conflicts (rc=$MRC)"
git -C "$REPO" diff --name-only "$BASE" "$MAIN" > "$SCR/main-files.txt"
git -C "$REPO" diff --name-only "$BASE" "$HEAD" | grep -Fxf "$SCR/main-files.txt" | sed 's/^/also changed on main since base: /'
[ "$(git -C "$SCR/merge" diff --name-only "$MAIN" HEAD | sort)" = "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | sort)" ]
check $? "merge commit changes exactly the PR's 8 files relative to main"
PIN=$(git -C "$SCR/head" show "HEAD:formal/lean/fastpay-v3/lean-check.toml" | grep -F '"crates/node/src/validator_signer_guard/fastpay.rs"' | grep -oE '[0-9a-f]{64}')
for t in head merge; do
  [ "$(sha256sum < "$SCR/$t/crates/node/src/validator_signer_guard/fastpay.rs" | cut -c1-64)" = "$PIN" ]
  check $? "new [sources] pin for validator_signer_guard/fastpay.rs ($(cut -c1-16 <<<"$PIN")) matches the $t tree"
done

step "2. the two named Rust tests at head, review-only edge test, Rust mutants (throwaway container, network on)"
box net 4g bash /b/inner.sh "$SCR" rust > "$SCR/rust.log" 2>&1
red < "$SCR/rust.log"
st() { grep -oE "^STEP $2 rc=[0-9]+" "$1" | tail -1 | sed 's/.*rc=//'; }
[ "$(st "$SCR/rust.log" node)" = 0 ] && grep -qE "^test validator_signer_guard::tests::fastpay_rule::$NODE_TEST \.\.\. ok$" "$SCR/rust.log" \
  && grep -qE '^test result: ok\. 1 passed; 0 failed' "$SCR/rust.log"
check $? "$NODE_TEST passes at head (cargo test --locked -p postfiat-node --lib)"
[ "$(st "$SCR/rust.log" exec)" = 0 ] && grep -qE "^test owned_transfer_recovery_tests::recovery_v2::fastpay_pruning::$EXEC_TEST \.\.\. ok$" "$SCR/rust.log"
check $? "$EXEC_TEST passes at head (cargo test --locked -p postfiat-execution --lib)"
[ "$(grep -cE '^test result: ok\. 1 passed; 0 failed' "$SCR/rust.log")" -eq 3 ]; check $? "each of the 3 filtered runs ran exactly 1 test and it passed"
[ "$(st "$SCR/rust.log" edge)" = 0 ]; check $? "review-only edge test passes (its asserts are the claims below)"
for w in ack-other-digest re-vote-cancelled confirm-after-cancel; do
  grep -qE "^REVIEW886 before pruning $w: validator_signer_double_sign: " "$SCR/rust.log"; check $? "edge control: before pruning the signer refuses $w"
  grep -qx "REVIEW886 after pruning $w: SIGNED" "$SCR/rust.log"; check $? "edge: after close-pruning that keeps input entries the signer signs $w"
done
grep -q "acknowledges an order this key did not vote for" "$SCR/rust.log"; check $? "edge control refusal for ack-other-digest is the ord| digest check"
grep -qx "REVIEW886 entries after pruning = 1" "$SCR/rust.log"; check $? "edge: only the input entry survives the compaction"
[ "$(st "$SCR/rust.log" restored)" = 0 ]; check $? "head tree clean again after the edge test"
python3 -I "$HERE/mutants.py" list | grep '^R' | while IFS=$'\t' read -r name files expect; do echo "mutant $name ($files): expect $expect"; done
for m in R1-copy-drops-input-entries R2-copy-drops-inputs-count-relaxed R3-signer-ignores-input-conflict R4-no-redemption-v1; do
  box net 4g bash /b/inner.sh "$SCR" rustmut "$m" > "$SCR/$m.log" 2>&1
  grep -E '^(APPLIED|  [-+] |STEP |test .*(ok|FAILED)$|test result:|thread .* panicked)' "$SCR/$m.log" | red
  sed -n '/^---- .* stdout ----$/,/^$/p' "$SCR/$m.log" | grep -vE '^note:' | head -8 | red
  [ "$(st "$SCR/$m.log" apply)" = 0 ] && [ "$(st "$SCR/$m.log" test)" != 0 ] && grep -qE '^test result: FAILED\. 0 passed; 1 failed' "$SCR/$m.log"
  check $? "mutant $m killed (1 test, 1 failed)"
  [ "$(st "$SCR/$m.log" restored)" = 0 ]; check $? "head tree clean again after $m"
done
grep -qE "assertion .*left: 2.*right: 3|left: 2$" "$SCR/R1-copy-drops-input-entries.log" || grep -A3 "panicked" "$SCR/R1-copy-drops-input-entries.log" | grep -qE 'left: 2'
check $? "R1 dies on the entry count (2 kept, 3 expected)"
grep -qE "unwrap_err\(\)\` on an \`Ok\` value|called \`Result::unwrap_err\(\)\` on an \`Ok\`" "$SCR/R2-copy-drops-inputs-count-relaxed.log"
check $? "R2 dies because the key signed the second order (unwrap_err on Ok)"

step "3. Lean: pinned 4.20.0, repo checker at head/base/merge, axioms, weakened copies and Lean mutants"
curl -fsSL --retry 3 -o "$SCR/lean-4.20.0-linux.tar.zst" "$LEAN_URL"
(cd "$SCR" && sha256sum -c "$SCR/head/formal/lean/lean-release.sha256"); check $? "Lean 4.20.0 release tarball matches formal/lean/lean-release.sha256"
zstd -q -d "$SCR/lean-4.20.0-linux.tar.zst" -o "$SCR/lean-4.20.0-linux.tar"   # the container has no zstd
box net 3g bash /b/inner.sh "$SCR" lean > "$SCR/lean.log" 2>&1
red < "$SCR/lean.log"
grep -qx "Lean (version 4.20.0, x86_64-unknown-linux-gnu, commit 77cfc4d1a4f6, Release)" "$SCR/lean.log"; check $? "lean --version is 4.20.0"
grep -qE '^lean4checker-[0-9a-f]{40}\.tar\.gz: OK$' "$SCR/lean.log" && [ "$(st "$SCR/lean.log" lean4checker)" = 0 ]
check $? "lean4checker tarball matches formal/lean/lean4checker.sha256 and builds"
for t in head base merge; do
  box none 3g bash /b/inner.sh "$SCR" check "$t" > "$SCR/check-$t.log" 2>&1
  red < "$SCR/check-$t.log" | sed "s/^/[$t] /"
  [ "$(st "$SCR/check-$t.log" "check-$t")" = 0 ]; check $? "$t: scripts/check-lean-formal-proofs exit 0"
  sed -n '/^=== formal\/lean\/fastpay-v3 ===$/,/^=== /p' "$SCR/check-$t.log" > "$SCR/fp-$t.txt"
  grep -q "kernel replay: lean4checker v4.20.0 re-checked all" "$SCR/fp-$t.txt" && grep -q "no sorryAx; no package axioms" "$SCR/fp-$t.txt"
  check $? "$t: fastpay-v3 axiom audit clean and lean4checker kernel replay done"
done
grep -q "manifest: exact match, 158 theorems, 661 definitions" "$SCR/fp-head.txt"; check $? "head: fastpay-v3 manifest exact match, 158 theorems, 661 definitions"
grep -q "manifest: exact match, 150 theorems, 615 definitions" "$SCR/fp-base.txt"; check $? "base: fastpay-v3 manifest exact match, 150 theorems, 615 definitions"
grep -q "manifest: exact match, 158 theorems, 661 definitions" "$SCR/fp-merge.txt"; check $? "merge: fastpay-v3 manifest exact match, 158 theorems, 661 definitions"
grep -c "DRIFTED" "$SCR/fp-head.txt" | sed 's/^/head fastpay-v3 drifted source pins: /'
box none 3g bash /b/inner.sh "$SCR" axioms > "$SCR/axioms.log" 2>&1
red < "$SCR/axioms.log"
[ "$(st "$SCR/axioms.log" axioms)" = 0 ] && [ "$(grep -cE "^'FastPayV3\.[A-Za-z_.]+' (depends on axioms: \[[a-zA-Z., ]+\]|does not depend on any axioms)$" "$SCR/axioms.log")" -eq 8 ]
check $? "#print axioms answered for all 8 new theorems"
! grep -E "^'FastPayV3" "$SCR/axioms.log" | grep -oE '\[.*\]' | tr -d '[]' | tr ',' '\n' | sed 's/ //g' | grep -vxE 'propext|Classical\.choice|Quot\.sound|'
check $? "no axiom outside propext, Classical.choice, Quot.sound (no sorryAx)"
python3 -I "$HERE/mutants.py" list | grep -E '^(W|L)' | while IFS=$'\t' read -r name files expect; do echo "mutant $name: expect $expect"; done
for m in $(python3 -I "$HERE/mutants.py" list | grep -E '^(W|L)' | cut -f1); do
  want=$(python3 -I "$HERE/mutants.py" list | awk -F'\t' -v m="$m" '$1 == m {sub(/.* in /, "", $3); print $3}')
  box none 3g bash /b/inner.sh "$SCR" leanmut "$m" > "$SCR/$m.log" 2>&1
  red < "$SCR/$m.log"
  [ "$(st "$SCR/$m.log" apply)" = 0 ] && [ "$(st "$SCR/$m.log" build)" = 1 ] && grep -qE "^ERROR SignerRecord\.lean:[0-9]+ in $want: " "$SCR/$m.log"
  check $? "mutant $m rejected: lake build --wfail fails, first errors in $want"
done

step "4. model-vs-code lines cited in the review (pinned head)"
cite() { # <file> <line> <fixed string expected on that line> <label>
  sed -n "${2}p" "$SCR/head/$1" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
FS=crates/node/src/validator_signer_guard/fastpay.rs SR=formal/lean/fastpay-v3/FastPayV3/SignerRecord.lean
GT=crates/node/src/validator_signer_guard/tests.rs
cite "$SR" 41 "decide (r.prunedThrough < c.lock.recovery.recoveryClosesAtHeight)" "G1 model P rule"
cite "$FS" 552 "pub(crate) fn reserve_fastpay(" "G1 signer entry point"
N=$(grep -cE 'recovery_closes_at_height|prune' "$SCR/head/$FS"); echo "G1: 'recovery_closes_at_height|prune' in $FS: $N"
[ "$N" -eq 0 ]; check $? "G1: the signer has no close-height or pruning code"
cite "$SR" 61 "tombstones := (r.entries.filter fun e =>" "G2 model tombstone"
cite "$SR" 42 "!r.tombstones.contains i" "G2 tombstone refuses any claim on the input"
cite "$GT" 2197 '!of_closed_lock || (keep_inputs && key.starts_with("input|"))' "G2/G4 test compaction filter"
cite "$FS" 647 "Some(existing) if *existing != identity => {" "G2 input conflict check"
cite "$FS" 652 "Some(_) => {}" "G2 same lock re-accepted"
cite "$FS" 410 "identity: order.recovery.lock_id.clone()," "G3 v3 transfer entry value = lock id"
cite "$FS" 427 "identity: order.recovery.lock_id.clone()," "G3 v3 unwrap entry value = lock id"
cite "$FS" 761 "Some(existing) if *existing != lock_id => {" "G3 cancel attestation entry value = lock id"
cite "$FS" 385 'identity: order_hash("postfiat.owned-order-hash.v2"),' "G3 v2 entry value = order hash"
cite "$FS" 628 "if cancelled(&ledger, lock_id) {" "G4 vote refused after a signed cancel"
cite "$FS" 676 'if let Some(voted) = ledger.get(&format!("ord|{key}|{lock_id}")) {' "G4 ack digest check"
cite "$FS" 700 "Some(existing) if *existing != encoded => {" "G4 one terminal answer"
cite "$FS" 201 '"conflicting owned input votes in lane history",' "G5 WAL history conflict check"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
