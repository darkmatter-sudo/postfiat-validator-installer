#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #859 ("Cobalt authority 2/4 - Enforce signed policy
# decisions in proposal and replay", goodalexander): pins and diff scope, the PR's focused filters at base and head in
# separate trees and target dirs, review-only edge tests (zero-threshold batches, duplicate / out-of-support approvals,
# release-1 vs release height, permit reuse across batches, nonces and heights), single-line mutants of verify_at /
# Verified::matches with the test that kills each, and the file:line map of the claims in the review.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with ~25 GB free (two Rust target dirs)
#   <out dir>             new or empty dir; receives the per-step logs
# Env: MODE=full (default), MODE=focused (sections 1-3 and 6: pins, cargo fetch, the PR's focused filters at base
#      and head, claim lines; no edge tests or mutants; used by fresh-clone.sh) or MODE=preflight (pins, diff scope
#      and claim lines only; no container, no build)
#      MEM=<docker memory> (default 4500m), CPUS=<n> (default 3), MUTANTS="<names>" (default: the 6 in DEFMUT,
#      one per verify_at area the card names; mutants.py defines 9, the other 3 are runnable with MUTANTS=)
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, and ONE container
# phase (cargo fetch: crates.io + the toolchain components rust-toolchain.toml names). Every build and test container
# runs with --network none and cargo --offline. No running node, key, wallet or RPC is touched.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}   # systemd-run units start without HOME

HEAD=2292aef328319e68de97a1ff82153156208da020   # PR head reviewed
BASE=0f5db28499ab1714d770df77f49bdd8c6f51a13c   # PR base (branch feat/cobalt-authority-v1-1 = PR #858 head)
MB=85c307b1784b60bd532f203ed9c4a4119484ce99     # merge base of head and main
PR=859
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
MODE=${MODE:-full} MEM=${MEM:-4500m} CPUS=${CPUS:-3}
F=crates/node/src/cobalt_authority.rs
X=crates/node/src/execution_actions.rs
CA=crates/node/src/consensus_artifacts.rs
PRT=(release_is_exact_and_disabled_by_default validator_decision_is_exact_and_role_bound policy_thresholds_and_execution)
EDT=(review_pr859_thresholds_support_duplicates review_pr859_release_scope_roster review_pr859_permit_reuse)
DEFMUT="M01-scope-authority-mode-allowed M02-declared-support-ignored M03-approval-minimum-ignored M04-roster-check-off M05-permit-nonce-unmatched M08-release-off-by-one"
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
case $MODE in full|focused|preflight) ;; *) echo "MODE must be full, focused or preflight" >&2; exit 2 ;; esac
for tool in git python3 curl grep sed sort awk sha256sum docker comm; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 25 ] || { echo "need >= 25 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }
MUTANTS=${MUTANTS:-$DEFMUT}

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s|$SCR|<scratch>|g; s|$OUT|<out>|g; s|$HERE|<bundle>|g; s|$REPO|<l1v2>|g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
phase() { # <network> <log> <inner args...>: one throwaway container; the out-dir log is the redacted copy, printed
  local t0=$SECONDS
  docker run --rm --network "$1" --memory "$MEM" --memory-swap "$MEM" --cpus "$CPUS" --user "$(id -u):$(id -g)" \
    -v "$SCR:$SCR" -v "$HERE:/b:ro" -w "$SCR" "$IMG" bash /b/inner.sh "$SCR" "${@:3}" > "$SCR/raw-${2##*/}" 2>&1
  red < "$SCR/raw-${2##*/}" > "$2"
  echo "PHASE ${3}${4:+ $4} took $(( SECONDS - t0 ))s (run elapsed ${SECONDS}s)" | tee -a "$2"
}
st() { grep -oE "^STEP $2 rc=[0-9]+" "$1" | tail -1 | sed 's/.*rc=//'; }
results() { grep -E '^test result: ' "$1" | sed 's/; finished in .*//'; }
tests_of() { grep -E '^test [a-z0-9_:]+ \.\.\. (ok|FAILED|ignored)$' "$1" | sort; }

echo "pr859 cobalt policy review run - $(date -u +%FT%TZ) - MODE=$MODE MEM=$MEM CPUS=$CPUS"
echo "head $HEAD"
echo "base $BASE"
echo "merge-base(head, main) $MB"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh mutants.py edge_pr859.rs | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
echo "mutants: $MUTANTS"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"
T0=$SECONDS

step "1. pins and diff scope"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" "$MB" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
for c in "$HEAD" "$BASE" "$MB"; do git -C "$REPO" cat-file -e "$c^{commit}"; check $? "commit $c present"; done
LS=$(git -C "$REPO" ls-remote origin "refs/pull/$PR/head")
echo "ls-remote $LS"
grep -q "^$HEAD	refs/pull/$PR/head$" <<<"$LS"; check $? "PR #$PR head is still $HEAD"
curl -fsS --retry 3 "$API" > "$SCR/api.json"
python3 -I -c 'import json, sys
p = json.load(open(sys.argv[1]))
print("api state=%s merged=%s draft=%s head=%s base_ref=%s base_sha=%s author=%s changed_files=%s additions=%s deletions=%s" % (
      p["state"], p["merged"], p["draft"], p["head"]["sha"], p["base"]["ref"], p["base"]["sha"], p["user"]["login"],
      p["changed_files"], p["additions"], p["deletions"]))' "$SCR/api.json" | tee "$SCR/api.txt"
grep -q "^api state=open merged=False draft=True head=$HEAD base_ref=feat/cobalt-authority-v1-1 base_sha=$BASE " "$SCR/api.txt"
check $? "API: PR open, unmerged, draft, head $HEAD, base feat/cobalt-authority-v1-1 at $BASE"
git -C "$REPO" log --format='commit %H %s' "$BASE..$HEAD"
[ "$(git -C "$REPO" rev-list --count "$BASE..$HEAD")" = 2 ] && [ "$(git -C "$REPO" merge-base "$HEAD" "$BASE")" = "$BASE" ]
check $? "head is 2 commits on top of base $BASE"
[ "$(git -C "$REPO" merge-base "$HEAD" "$MB")" = "$MB" ]; check $? "merge base with main $MB is an ancestor of head"
git -C "$REPO" diff --stat "$BASE" "$HEAD" | sed 's/^/diffstat /'
[ "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | wc -l)" = 14 ]; check $? "14 files changed vs base"
git -C "$REPO" diff --quiet "$BASE" "$HEAD" -- Cargo.lock rust-toolchain.toml; check $? "Cargo.lock and rust-toolchain.toml unchanged vs base"
for c in "$BASE" "$HEAD"; do
  echo "tests in focused files at $(cut -c1-8 <<<"$c"): cobalt_authority=$(git -C "$REPO" show "$c:$F" | grep -c '#\[test\]') governance_bft_quorum=$(git -C "$REPO" show "$c:crates/node/src/tests/governance_bft_quorum.rs" | grep -c '#\[test\]') solana_exit_testnet=$(git -C "$REPO" show "$c:crates/node/src/tests/solana_exit.rs" | grep -c '^fn solana_exit_testnet')"
done

if [ "$MODE" != preflight ]; then
step "2. trees and cargo fetch (the only networked container phase)"
for t in head base; do
  c=$HEAD; [ $t = base ] && c=$BASE
  git clone -q --no-checkout "$REPO" "$SCR/$t" && git -C "$SCR/$t" checkout -q "$c"
  [ "$(git -C "$SCR/$t" rev-parse HEAD)" = "$c" ] && [ -z "$(git -C "$SCR/$t" status --porcelain)" ]
  check $? "$t tree at $c, clean"
done
phase bridge "$OUT/00-fetch.log" fetch; cat "$OUT/00-fetch.log"
[ "$(st "$OUT/00-fetch.log" fetch-head)" = 0 ] && [ "$(st "$OUT/00-fetch.log" fetch-base)" = 0 ]
check $? "cargo fetch --locked rc=0 in head and base"

step "3. the PR's focused filters at base and head (cobalt_authority::tests:: tests::governance_bft_quorum:: solana_exit_testnet)"
for t in base head; do
  L=$OUT/01-focus-$t.log
  phase none "$L" focus "$t"
  grep -E '^(inner:|==|running |test result:|STEP |error(\[E[0-9]+\])?: )' "$L" | sed "s/^/[$t] /"
  tests_of "$L" > "$SCR/focus-$t.set"
  echo "[$t] results: ok=$(grep -c ' ok$' "$SCR/focus-$t.set") FAILED=$(grep -c ' FAILED$' "$SCR/focus-$t.set") ignored=$(grep -c ' ignored$' "$SCR/focus-$t.set")"
done
[ "$(st "$OUT/01-focus-base.log" focus-base)" = 0 ] && grep -qE '^test result: ok\. 28 passed; 0 failed; 0 ignored' "$OUT/01-focus-base.log"
check $? "base: 28 passed, 0 failed, 0 ignored ($(results "$OUT/01-focus-base.log"))"
[ "$(st "$OUT/01-focus-head.log" focus-head)" = 0 ] && grep -qE '^test result: ok\. 29 passed; 0 failed; 0 ignored' "$OUT/01-focus-head.log"
check $? "head: 29 passed, 0 failed, 0 ignored ($(results "$OUT/01-focus-head.log")) = the PR's '29 tests'"
comm -13 <(sed 's/ \.\.\. .*//' "$SCR/focus-base.set") <(sed 's/ \.\.\. .*//' "$SCR/focus-head.set") | sed 's/^/new at head: /'
comm -23 <(sed 's/ \.\.\. .*//' "$SCR/focus-base.set") <(sed 's/ \.\.\. .*//' "$SCR/focus-head.set") | sed 's/^/gone at head: /'
[ "$(comm -3 <(sed 's/ \.\.\. .*//' "$SCR/focus-base.set") <(sed 's/ \.\.\. .*//' "$SCR/focus-head.set") | tr -d '\t ')" = "testcobalt_authority::tests::${PRT[2]}" ]
check $? "the only test added or removed is cobalt_authority::tests::${PRT[2]} (new at head)"
fi

if [ "$MODE" = full ]; then

step "4. review-only edge tests at head = unmutated control of the mutant filter (EDGE rows: expect / got / verdict)"
L=$OUT/02-edge.log
phase none "$L" edge
grep -E '^(edge module|==|running |test |test result:|STEP |EDGE |error(\[E[0-9]+\])?: |thread .* panicked)' "$L"
n=0; for t in "${EDT[@]}"; do grep -qE "^test cobalt_authority::tests::review_pr859::$t \.\.\. (ok|FAILED)$" "$L" && n=$((n + 1)); done
[ $n = 3 ]; check $? "edge: all 3 edge tests ran to a result"
echo "EDGE_SUMMARY rows=$(grep -cE '^EDGE E[0-9]+[a-z]? ' "$L") as_expected=$(grep -c ' verdict=as-expected$' "$L") unexpected=$(grep -c ' verdict=UNEXPECTED$' "$L") info=$(grep -cE '^EDGE E[0-9]+[a-z]? info' "$L") ($(results "$L"))"
[ "$(st "$L" edge)" = 0 ] && [ "$(grep -c ' verdict=UNEXPECTED$' "$L")" = 0 ]
check $? "edge: every asserted row as expected"
tests_of "$L" > "$SCR/edge.set"
[ "$(grep -c ' ok$' "$SCR/edge.set")" = 6 ] && [ "$(grep -cvE ' ok$' "$SCR/edge.set")" = 0 ]
check $? "control: all 6 tests of the mutant filter pass unmutated (3 PR cobalt tests + 3 edge tests)"
[ "$(st "$L" restored)" = 0 ]; check $? "head tree clean again after the edge tests"

step "5. mutants of $F (each: apply, append edge tests, run cobalt_authority::tests:: = 3 PR + 3 edge tests, restore)"
python3 -I "$HERE/mutants.py" list | sed 's/^/mutant /; s/\t/: /'
nm=0; killed=0
for m in $MUTANTS; do
  L=$OUT/03-mut-$m.log
  phase none "$L" mut "$m"
  grep -E '^(APPLIED|  [-+] |STEP |test .* \.\.\. FAILED$|test result:|error(\[E[0-9]+\])?: )' "$L"
  [ "$(st "$L" apply)" = 0 ]; check $? "$m applied exactly once"
  errs=$(grep -E '^error(\[E[0-9]+\])?: |could not compile' "$L" | grep -v '^error: test failed, to rerun pass ')
  [ -z "$errs" ]; check $? "$m compiles (a build failure is not a kill)"
  tests_of "$L" > "$SCR/mut.set"
  n=$(grep -cE ' (ok|FAILED)$' "$SCR/mut.set")
  [ "$n" = 6 ]; check $? "$m: all 6 tests (3 PR cobalt + 3 edge) ran to a result (got $n)"
  pr=$(grep -E ' FAILED$' "$SCR/mut.set" | grep -v '::review_pr859::' | awk '{print $2}' | sed 's/.*:://' | tr '\n' ',' | sed 's/,$//')
  ed=$(grep -E '::review_pr859::.* FAILED$' "$SCR/mut.set" | awk '{print $2}' | sed 's/.*:://' | tr '\n' ',' | sed 's/,$//')
  rows=$(grep -E '^EDGE .* verdict=UNEXPECTED$' "$L" | awk '{print $2}' | tr '\n' ',' | sed 's/,$//')
  verdict=SURVIVED; [ -n "$pr$ed" ] && verdict=KILLED
  line="MUTANT_RESULT $m verdict=$verdict pr_tests_failed=${pr:-none} edge_tests_failed=${ed:-none} unexpected_edge_rows=${rows:-none}"
  echo "$line"; echo "$line" >> "$L"
  nm=$((nm + 1)); [ $verdict = KILLED ] && killed=$((killed + 1))
  [ "$(st "$L" restored)" = 0 ]; check $? "head tree clean again after $m"
done
echo "MUTANT_SUMMARY mutants=$nm killed=$killed survived=$((nm - killed))"
fi

step "6. claim lines in the review (pinned head)"
cite() { # <file> <line> <fixed string expected on that line> <label>
  git -C "$REPO" show "$HEAD:$1" | sed -n "${2}p" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
cite "$F" 9 "const RELEASE: Option<u64> = None;" "no release height is selected"
cite "$F" 20 "if let Some(h) = TEST_RELEASE.get() {" "test-only release hook in active()"
cite "$F" 152 "self.height == height" "permit matches height"
cite "$F" 153 "&& self.nonce == state.profile_governance_nonce" "permit matches nonce"
cite "$F" 154 "&& std::ptr::eq(self.batch, batch)" "permit matches the exact batch (pointer)"
cite "$F" 166 "if !active(g, height) {" "release gate in verify_at"
cite "$F" 174 "if batch.profile_approval.is_some()" "policy scope check starts"
cite "$F" 180 "a.kind == GOVERNANCE_KIND_AUTHORITY_MODE || a.kind == GOVERNANCE_KIND_VALIDATOR_SET" "scope: authority mode / validator set kinds"
cite "$F" 195 "if ids != active_validator_ids(state)? {" "roster equals effective epoch"
cite "$F" 218 "minimum = minimum.max(action.quorum);" "stronger amendment quorum preserved"
cite "$F" 221 ".is_none_or(|id| !action.support.contains(id))" "signers inside declared support"
cite "$F" 237 ".verify(&witness.approvals, minimum)?;" "statement verify with the minimum"
cite "$F" 242 "consensus_artifacts::verify_policy(g, state, &registry, batch, height, true)?;" "policy checks on the decision path"
cite "$X" "$(git -C "$REPO" show "$HEAD:$X" | grep -nF 'if active != decision.is_some()' | cut -d: -f1)" "if active != decision.is_some()" "executor refuses a missing/stale permit"
cite "$CA" "$(git -C "$REPO" show "$HEAD:$CA" | grep -nF 'if batch.validator_decision_v1.is_some()' | head -1 | cut -d: -f1)" "if batch.validator_decision_v1.is_some()" "legacy path refuses a batch carrying a decision"

echo
echo "WALL total=$((SECONDS - T0))s"
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
