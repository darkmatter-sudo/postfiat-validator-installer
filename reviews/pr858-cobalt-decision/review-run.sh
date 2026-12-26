#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #858 ("Cobalt authority 1/4: validator decision binding",
# goodalexander): pins, diff scope and the merge onto main, the PR's tests at head (default features and
# new-devnet-accounts), tests::governance_bft_quorum and the check_transport_certificate_file tests
# (consensus_artifacts::compact::tests) at head and base, review-only edge tests that print every compared raw value,
# 10 single-site mutants of cobalt_authority.rs with the test that kills each, and the file:line Statement spec.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with ~25 GB free (two Rust target dirs)
#   <out dir>             new or empty dir; receives the per-step logs
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, and inside
# throwaway containers of the local image rust:1.95.0-bookworm (never pulled here): crates.io and the toolchain
# components rust-toolchain.toml asks for. Nothing touches a running node; no keys, wallet or RPC.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=0f5db28499ab1714d770df77f49bdd8c6f51a13c   # PR head reviewed
BASE=85c307b1784b60bd532f203ed9c4a4119484ce99   # PR base (= merge base)
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # main when the review was requested
R16=804fdb674699c5e39db2355158d9ca9dfe2c9676    # main commit that added a cobalt_authority.rs of its own (#883)
PR=858
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
F=crates/node/src/cobalt_authority.rs
C=crates/node/src/consensus_artifacts_compact.rs
PRT=(release_is_exact_and_disabled_by_default validator_decision_is_exact_and_role_bound)
EDT=(review_pr858_edges review_pr858_release_and_compact_threshold)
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
box() { # <memory> <cmd...>: throwaway container (network on for crates.io), as this user, scratch at the same path
  docker run --rm --memory "$1" --memory-swap "$1" --cpus 2 --user "$(id -u):$(id -g)" -e HOME="$SCR/home" \
    -v "$SCR:$SCR" -v "$HERE:/b:ro" -w "$SCR" "$IMG" "${@:2}"
}
st() { grep -oE "^STEP $2 rc=[0-9]+" "$1" | tail -1 | sed 's/.*rc=//'; }
results() { grep -E '^test result: ' "$1" | sed 's/; finished in .*//'; }
fsec() { # <log> <test prefix>: the captured-output sections of failed tests whose name starts with the prefix
  awk -v pre="---- $2" 'index($0, "---- ") == 1 {p = (index($0, pre) == 1 && $NF == "----")} /^failures:$/ {p = 0} p' "$1"
}

echo "pr858 cobalt decision review run - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "main $MAIN"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh mutants.py edge_pr858.rs | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
echo "mutants: $MUTANTS"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"

step "1. pins, diff scope, merge onto main"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" "$MAIN" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
for c in "$HEAD" "$BASE" "$MAIN" "$R16"; do git -C "$REPO" cat-file -e "$c^{commit}"; check $? "commit $c present"; done
LS=$(git -C "$REPO" ls-remote origin "refs/pull/$PR/head" refs/heads/main)
while read -r line; do echo "ls-remote $line"; done <<<"$LS"
grep -q "^$HEAD	refs/pull/$PR/head$" <<<"$LS"; check $? "PR #$PR head is still $HEAD"
grep -q "^$MAIN	refs/heads/main$" <<<"$LS" || echo "note: main has moved past $MAIN; the merge below uses the pinned $MAIN"
curl -fsS --retry 3 "$API" > "$SCR/api.json"
python3 -I -c 'import json, sys
p = json.load(open(sys.argv[1]))
print("api state=%s merged=%s head=%s base_ref=%s author=%s changed_files=%s additions=%s deletions=%s mergeable=%s mergeable_state=%s" % (
      p["state"], p["merged"], p["head"]["sha"], p["base"]["ref"], p["user"]["login"], p["changed_files"],
      p["additions"], p["deletions"], p["mergeable"], p["mergeable_state"]))' "$SCR/api.json" | tee "$SCR/api.txt"
grep -q "^api state=open merged=False head=$HEAD base_ref=main " "$SCR/api.txt"; check $? "API: PR open, unmerged, head $HEAD, base branch main"
[ "$(git -C "$REPO" merge-base "$HEAD" "$BASE")" = "$BASE" ]; check $? "merge-base(head, base) = base $BASE"
git -C "$REPO" diff --stat "$BASE" "$HEAD" | sed 's/^/diffstat /'
git -C "$REPO" diff --name-status "$BASE" "$HEAD" | sed 's/^/diff /'
[ "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | tr '\n' ' ')" = "$F $C crates/node/src/lib.rs docs/plans/active/cobalt-authority-v1.md " ]
check $? "exactly 4 files changed: cobalt_authority.rs (new), consensus_artifacts_compact.rs, lib.rs, the plan doc"
git -C "$REPO" diff -U0 "$BASE" "$HEAD" -- "$C" crates/node/src/lib.rs | grep -E '^[-+][^-+]' | sed 's/^/diff-line /'
git clone -q --no-checkout "$REPO" "$SCR/head" && git -C "$SCR/head" checkout -q "$HEAD"
git clone -q --no-checkout "$REPO" "$SCR/base" && git -C "$SCR/base" checkout -q "$BASE"
git clone -q --no-checkout "$REPO" "$SCR/merge" && git -C "$SCR/merge" checkout -q "$MAIN"
echo "$ git merge --no-ff --no-edit $HEAD   (on main $MAIN)"
git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD" 2>&1 | red
MRC=${PIPESTATUS[0]}
CONFL=$(git -C "$SCR/merge" diff --name-only --diff-filter=U | tr '\n' ' ')
echo "merge rc=$MRC; conflicted files: $CONFL"
[ "$MRC" -ne 0 ] && [ "$CONFL" = "$F docs/plans/active/cobalt-authority-v1.md " ]
check $? "merge onto main $MAIN stops with add/add conflicts in exactly cobalt_authority.rs and the plan doc"
git -C "$SCR/merge" merge --abort
echo "main commits since base touching the two files: "
git -C "$REPO" log --date=format-local:%FT%TZ --format='  %H %cd %s' "$BASE..$MAIN" -- "$F" docs/plans/active/cobalt-authority-v1.md
[ -z "$(git -C "$REPO" ls-tree "$BASE" -- "$F")" ] && [ -n "$(git -C "$REPO" ls-tree "$R16" -- "$F")" ] \
  && git -C "$REPO" merge-base --is-ancestor "$R16" "$MAIN"
check $? "cobalt_authority.rs is absent at base and was added on main by $R16 (an ancestor of main)"
echo "cobalt_authority.rs lines: head $(git -C "$REPO" show "$HEAD:$F" | wc -l), main $(git -C "$REPO" show "$MAIN:$F" | wc -l)"
for t in "${PRT[@]}"; do
  git -C "$REPO" show "$MAIN:$F" | grep -nE "fn $t\(\)" | sed "s|^|main $F:|"
  [ "$(git -C "$REPO" show "$MAIN:$F" | grep -cE "fn $t\(\)")" -eq 1 ]; check $? "main already has a test named $t"
done
for c in "$HEAD" "$MAIN"; do git -C "$REPO" show "$c:$C" | grep -nF 'file.certificate.quorum !=' | sed "s|^|$(cut -c1-8 <<<"$c") $C:|"; done
git -C "$REPO" show "$MAIN:$C" | grep -qF '|| file.certificate.quorum != bft_quorum_threshold(names.len()).map_err(invalid_data)?'
check $? "main already carries the PR's compact-certificate quorum line"

step "2. PR tests at head (default features, then new-devnet-accounts)"
box 4g bash /b/inner.sh "$SCR" pr-default > "$OUT/pr-default.log" 2>&1
red < "$OUT/pr-default.log"
[ "$(st "$OUT/pr-default.log" pr-default)" = 0 ] && grep -qx "test cobalt_authority::tests::${PRT[0]} ... ok" "$OUT/pr-default.log" \
  && grep -qE '^test result: ok\. 1 passed; 0 failed' "$OUT/pr-default.log"
check $? "default features: 1 passed, 0 failed (${PRT[0]}; the other PR test is new-devnet-accounts only)"
box 4g bash /b/inner.sh "$SCR" pr-devnet > "$OUT/pr-devnet.log" 2>&1
red < "$OUT/pr-devnet.log"
ok=0; for t in "${PRT[@]}"; do grep -qx "test cobalt_authority::tests::$t ... ok" "$OUT/pr-devnet.log" || ok=1; done
[ "$(st "$OUT/pr-devnet.log" pr-devnet)" = 0 ] && [ $ok = 0 ] && grep -qE '^test result: ok\. 2 passed; 0 failed' "$OUT/pr-devnet.log"
check $? "new-devnet-accounts: 2 passed, 0 failed (both PR tests)"

step "3. governance_bft_quorum + check_transport_certificate_file tests at head and base (new-devnet-accounts)"
for t in head base; do
  box 4g bash /b/inner.sh "$SCR" related "$t" > "$OUT/related-$t.log" 2>&1
  red < "$OUT/related-$t.log" | grep -vE '^test .* has been running for over' | sed "s/^/[$t] /"
  [ "$(st "$OUT/related-$t.log" "related-$t")" = 0 ] && grep -qE '^test result: ok\. [1-9][0-9]* passed; 0 failed' "$OUT/related-$t.log"
  check $? "$t: related tests rc=0, 0 failed ($(results "$OUT/related-$t.log"))"
  grep -E '^test .* \.\.\. (ok|FAILED|ignored)$' "$OUT/related-$t.log" | sort > "$SCR/related-$t.set"
  echo "$t: governance_bft_quorum ok=$(grep -c '^test tests::governance_bft_quorum::.* ok$' "$SCR/related-$t.set") compact ok=$(grep -c '^test consensus_artifacts::compact::tests::.* ok$' "$SCR/related-$t.set")"
done
grep -q '^test consensus_artifacts::compact::tests::compact_relay_check_refuses_a_bad_vote_set_before_the_commit ... ok$' "$SCR/related-head.set"
check $? "head: compact_relay_check_refuses_a_bad_vote_set_before_the_commit (calls check_transport_certificate_file) ok"
diff "$SCR/related-base.set" "$SCR/related-head.set" | sed 's/^/related diff base->head /'
cmp -s "$SCR/related-base.set" "$SCR/related-head.set"; check $? "base and head run the same related tests with the same results"

step "4. review-only edge tests at head (new-devnet-accounts; every row prints the compared raw values)"
box 4g bash /b/inner.sh "$SCR" edge > "$OUT/edge.log" 2>&1
red < "$OUT/edge.log"
[ "$(st "$OUT/edge.log" edge)" = 0 ] && grep -qE '^test result: ok\. 2 passed; 0 failed' "$OUT/edge.log"
check $? "edge tests: 2 passed, 0 failed (their asserts are the claims in the README)"
echo "EDGE lines: $(grep -c '^EDGE ' "$OUT/edge.log"); rows: $(grep -oE '^EDGE E[0-9]+[a-z]?' "$OUT/edge.log" | sort -u | tr '\n' ' ' | sed 's/EDGE //g')"
[ "$(st "$OUT/edge.log" restored)" = 0 ]; check $? "head tree clean again after the edge tests"

step "5. mutants of $F (each: apply, append edge tests, run all 4 cobalt_authority::tests::, restore)"
python3 -I "$HERE/mutants.py" list | sed 's/^/mutant /; s/\t/: /'
nm=0; prk=0; edk=0; both=0
for m in $MUTANTS; do
  L=$OUT/mut-$m.log
  box 4g bash /b/inner.sh "$SCR" mut "$m" > "$L" 2>&1
  grep -E '^(APPLIED|  [-+] |STEP |test cobalt_authority::tests::.* \.\.\. (ok|FAILED)$|test result:|error(\[E[0-9]+\])?: )' "$L" | red
  fsec "$L" cobalt_authority::tests:: | grep -E '^----|^EDGE |panicked|left:|right:|assertion' | red
  [ "$(st "$L" apply)" = 0 ]; check $? "$m applied exactly once"
  errs=$(grep -E '^error(\[E[0-9]+\])?: |could not compile' "$L" | grep -v '^error: test failed, to rerun pass ')
  [ -n "$errs" ] && echo "$errs" | red
  [ -z "$errs" ]; check $? "$m compiles (a build failure is not a kill; cargo's 'error: test failed' line is not one)"
  n=0; for t in "${PRT[@]}" "review_pr858_edges::${EDT[0]}" "review_pr858_edges::${EDT[1]}"; do
    grep -qE "^test cobalt_authority::tests::$t \.\.\. (ok|FAILED)$" "$L" && n=$((n + 1)); done
  [ $n = 4 ]; check $? "$m: all 4 tests ran to a result"
  pr=$(grep -oE "^test cobalt_authority::tests::(${PRT[0]}|${PRT[1]}) \.\.\. FAILED$" "$L" | awk '{print $2}' | sed 's/.*:://' | tr '\n' ',' | sed 's/,$//')
  ed=$(grep -oE '^test cobalt_authority::tests::review_pr858_edges::[a-z0-9_]+ \.\.\. FAILED$' "$L" | awk '{print $2}' | sed 's/.*:://' | tr '\n' ',' | sed 's/,$//')
  rows=$(fsec "$L" cobalt_authority::tests::review_pr858_edges:: | awk '/^---- /{last="none"} /^EDGE /{last=$2} /panicked/{print last}' | sort -u | tr '\n' ',' | sed 's/,$//')
  echo "MUTANT_RESULT $m pr_tests_failed=${pr:-none} edge_tests_failed=${ed:-none} last_edge_row_before_panic=${rows:-none}"
  nm=$((nm + 1)); [ -n "$pr" ] && prk=$((prk + 1)); [ -n "$ed" ] && edk=$((edk + 1)); [ -n "$pr$ed" ] && both=$((both + 1))
  [ "$(st "$L" restored)" = 0 ]; check $? "head tree clean again after $m"
done
echo "MUTANT_SUMMARY mutants=$nm killed_by_pr_tests=$prk killed_by_edge_tests=$edk killed_by_either=$both survived_all=$((nm - both))"

step "6. Statement spec lines cited in the review (pinned head)"
H=$SCR/head
cite() { # <file> <line> <fixed string expected on that line> <label>
  sed -n "${2}p" "$H/$1" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
cite "$F" 13 "release.is_some_and(|h| h != 0 && height >= h)" "release pin 0 never selects"
cite "$F" 19 "RELEASE.is_some_and(|h| height >= h && selected(" "active() gated by RELEASE (None)"
cite "$F" 48 '.ok_or_else(|| invalid_data("missing chain hash"))?;' "missing root hash refused"
cite "$F" 51 ".checked_add(1)" "nonce = finalized nonce + 1"
cite "$F" 53 "if height == 0" "height 0 refused"
cite "$F" 54 "|| parent.len() != 96" "parent is 96 hex chars"
cite "$F" 55 "|| bytes_to_hex(&hex_to_bytes(parent).map_err(invalid_data)?) != parent" "parent canonical lowercase hex"
cite "$F" 60 '"postfiat.validator.decision.v1",' "field 1 domain tag"
cite "$F" 61 "purpose," "field 2 purpose"
cite "$F" 62 "&g.chain_id," "field 3 chain id"
cite "$F" 63 "genesis_hash(g)," "field 4 genesis hash"
cite "$F" 64 "g.protocol_version," "field 5 protocol version"
cite "$F" 65 "height," "field 6 height"
cite "$F" 66 "parent," "field 7 parent"
cite "$F" 67 "nonce," "field 8 nonce"
cite "$F" 68 "state.authority_mode," "field 9 authority mode"
cite "$F" 69 "epoch.number," "field 10 epoch number"
cite "$F" 70 "bytes_to_hex(&epoch.digest(hash).map_err(invalid_data)?)," "field 11 roster digest"
cite "$F" 71 "epoch.scheme.algorithm_id()," "field 12 scheme"
cite "$F" 72 "unsigned," "field 13 unsigned batch"
cite "$F" 76 "digest: hash.digest(&[&bytes])," "digest = chain hash of the JSON tuple"
cite "$F" 87 "msg.extend(position.to_be_bytes());" "message binds position (u16 BE)"
cite "$F" 88 "msg.extend(member.validator_id.as_bytes());" "message binds validator id"
cite "$F" 94 "let q = bft_quorum_threshold(n).map_err(invalid_data)?.max(minimum);" "q = max(bft threshold, minimum)"
cite "$F" 96 "|| signatures.len() > n" "at most n signatures"
cite "$F" 99 ".any(|p| p[0].position >= p[1].position)" "positions strictly increase"
cite "$F" 107 "if proof.signature.len() != 2 * scheme.signature_len() {" "signature hex length"
cite "$F" 111 "if bytes_to_hex(&signature) != proof.signature {" "signature canonical hex"
cite "$F" 117 "CONTEXT," "signature context"
cite "$C" 420 "|| file.certificate.quorum != bft_quorum_threshold(names.len()).map_err(invalid_data)?" "compact transport quorum"
git -C "$REPO" show "$BASE:$C" | sed -n 420p | grep -qF '|| file.certificate.quorum != names.len() * 2 / 3 + 1'
check $? "base $C:420 was names.len() * 2 / 3 + 1"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
