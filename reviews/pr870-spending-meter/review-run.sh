#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #870 ("SpendingMeter::after_debit: the spending limit holds
# in the Rust", kwandoletcher): diff scope, source.sha256 and a merge onto main; the Lean package built with pinned,
# checksum-verified Lean 4.36.0 and Aeneas/Charon at head and on the merge, with the theorem statements and
# #print axioms; byte identity of a fresh Charon/Aeneas translation; the PR's 10 altered copies, 6 further Rust
# mutants and 2 Lean statement mutants with their kill lines; and the Rust caller lines cited in the review.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with >= 20 GiB free (Mathlib cache, Lean, Rust)
#   <out dir>             new or empty dir; receives the per-step logs
# Network: git fetch / ls-remote of the public repo, unauthenticated GitHub API reads (the PR, two release assets'
# digests), the Lean release tarball, and inside throwaway containers of the local image rust:1.95.0-bookworm (never
# pulled here): rustup's nightly-2026-11-25, crates.io, the Aeneas release (SHA-256 checked by the PR's
# translate.sh), Lake's git dependencies and the Mathlib cache. Nothing touches a running node; no keys, wallet or RPC.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=4b16ccca2c505d55ed748ffac43178656f941197   # PR head reviewed
BASE=85c307b1784b60bd532f203ed9c4a4119484ce99   # PR base (= merge base)
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # main when the review was requested
PR=870
PKG=formal/lean-extraction/spending-meter
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
LEAN_TAG=v4.36.0 LEAN_ASSET=lean-4.36.0-linux.tar.zst
LEAN_SHA=2b7ab1ed8b92d2e6abfaf41344823b510064dbc9c0260cac73eb496ab2dea6eb
AENEAS_TAG=nightly-2026.12.21-6aaefc2 AENEAS_ASSET=aeneas-linux-x86_64.tar.gz
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
for tool in git python3 curl grep sed sort awk sha256sum zstd tar docker; do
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
box() { # <log name> <inner.sh args...>: throwaway container, as this user, network on, scratch at the same path
  docker run --rm --network bridge --memory 4g --memory-swap 4g --cpus 2 --user "$(id -u):$(id -g)" \
    -v "$SCR:$SCR" -v "$HERE:/b:ro" -w "$SCR" "$IMG" bash /b/inner.sh "$SCR" "${@:2}" > "$OUT/$1.log" 2>&1 </dev/null
  red < "$OUT/$1.log"
}
st() { grep -oE "^STEP $2 rc=[0-9]+" "$OUT/$1.log" | tail -1 | sed 's/.*rc=//'; }
digest() { # <owner/repo> <tag> <asset>: sha256 of a release asset as GitHub reports it
  curl -fsS --retry 3 "https://api.github.com/repos/$1/releases/tags/$2" | python3 -I -c 'import json, sys
print(next((a.get("digest") or "") for a in json.load(sys.stdin)["assets"] if a["name"] == sys.argv[1]).removeprefix("sha256:"))' "$3"
}

echo "pr870 spending-meter review run - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "main $MAIN"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh review_mutants.py | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"

step "1. pins, diff scope, source.sha256, merge onto main"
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
git -C "$REPO" diff --name-status "$BASE" "$HEAD" | sed 's/^/diff /'
NFILES=$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | wc -l)
OUTSIDE=$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | grep -vc "^$PKG/")
echo "files changed=$NFILES; outside $PKG/: $OUTSIDE"
[ "$NFILES" -eq 18 ] && [ "$OUTSIDE" -eq 0 ]; check $? "18 files changed, all under $PKG/"
[ -z "$(git -C "$REPO" ls-tree -r --name-only "$BASE" -- "$PKG")" ]; check $? "$PKG/ does not exist at base (the PR adds the whole folder)"
for t in head base merge; do
  git clone -q --no-checkout "$REPO" "$SCR/$t"
  git -C "$SCR/$t" checkout -q "$(case $t in head) echo "$HEAD";; base) echo "$BASE";; merge) echo "$MAIN";; esac)"
done
sed 's/^/source.sha256: /' "$SCR/head/$PKG/source.sha256"
echo "\$ (cd <base> && sha256sum -c <head>/$PKG/source.sha256)"
(cd "$SCR/base" && sha256sum -c "$SCR/head/$PKG/source.sha256") 2>&1 | red
check "${PIPESTATUS[0]}" "source.sha256 (root_accounts.rs + account-gov-v1 Types.lean) matches the base tree"
echo "$ git merge --no-ff --no-edit $HEAD   (on main $MAIN)"
git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD" 2>&1 | red
MRC=${PIPESTATUS[0]}
[ "$MRC" -eq 0 ] && [ -z "$(git -C "$SCR/merge" status --porcelain)" ]; check $? "PR merges onto main $MAIN without conflicts (rc=$MRC)"
[ "$(git -C "$SCR/merge" diff --name-only "$MAIN" HEAD | sort)" = "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | sort)" ]
check $? "merge commit changes exactly the PR's 18 files relative to main"
N=$(git -C "$REPO" diff --name-only "$BASE" "$MAIN" -- crates/types/src/root_accounts.rs formal/lean/account-gov-v1 | wc -l)
echo "base..main touches root_accounts.rs or account-gov-v1: $N files"
(cd "$SCR/merge" && sha256sum -c "$PKG/source.sha256") 2>&1 | red
check "${PIPESTATUS[0]}" "source.sha256 still matches on the merge"
[ -z "$(git -C "$SCR/merge" diff "$HEAD" HEAD -- "$PKG")" ]; check $? "$PKG/ on the merge is identical to head"
rm -rf "$SCR/base"

step "2. pinned tools, build head and merge, theorem statements, #print axioms, regeneration"
echo "$ curl -fsSL -o <scratch>/$LEAN_ASSET https://github.com/leanprover/lean4/releases/download/$LEAN_TAG/$LEAN_ASSET"
curl -fsSL --retry 3 -o "$SCR/$LEAN_ASSET" "https://github.com/leanprover/lean4/releases/download/$LEAN_TAG/$LEAN_ASSET"
GOT=$(sha256sum < "$SCR/$LEAN_ASSET" | cut -c1-64) GH=$(digest leanprover/lean4 "$LEAN_TAG" "$LEAN_ASSET")
echo "lean tarball sha256 $GOT; GitHub asset digest $GH; pinned here $LEAN_SHA"
[ "$GOT" = "$LEAN_SHA" ] && [ "$GH" = "$LEAN_SHA" ]; check $? "Lean $LEAN_TAG tarball = GitHub release asset digest = pinned SHA-256"
grep -qx "leanprover/lean4:$LEAN_TAG" "$SCR/head/$PKG/lean-toolchain"; check $? "package lean-toolchain is leanprover/lean4:$LEAN_TAG"
AE_PIN=$(grep -oE '^sum="[0-9a-f]{64}"' "$SCR/head/$PKG/translate.sh" | cut -d'"' -f2) AE_GH=$(digest AeneasVerif/aeneas "$AENEAS_TAG" "$AENEAS_ASSET")
echo "aeneas: translate.sh pin $AE_PIN; GitHub asset digest $AE_GH"
[ -n "$AE_PIN" ] && [ "$AE_PIN" = "$AE_GH" ]; check $? "translate.sh Aeneas pin = GitHub release asset digest ($AENEAS_TAG)"
grep -q "rev = \"$AENEAS_TAG\"" "$SCR/head/$PKG/lakefile.toml"; check $? "lakefile requires the same Aeneas tag ($AENEAS_TAG)"
zstd -q -d "$SCR/$LEAN_ASSET" -o "$SCR/lean.tar" && tar -xf "$SCR/lean.tar" -C "$SCR" && rm -f "$SCR/lean.tar" "$SCR/$LEAN_ASSET"
box tools head tools
[ "$(st tools rustup)" = 0 ]; check $? "rustup nightly-2026-11-25 installed (Charon's compiler)"
grep -q "^Lean (version 4.36.0, x86_64-unknown-linux-gnu, " "$OUT/tools.log"; check $? "lean --version is 4.36.0"
for t in head merge; do
  if [ "$t" = merge ]; then rm -rf "$SCR/head/$PKG/.lake"; echo "(removed the head package's .lake before the merge build: disk)"; fi
  box "cache-$t" "$t" cache
  [ "$(st "cache-$t" cache)" = 0 ]; check $? "$t: lake exe cache get"
  box "build-$t" "$t" build
  [ "$(st "build-$t" build)" = 0 ] && grep -qE '^Build completed successfully \([0-9]+ jobs\)\.$' "$OUT/build-$t.log"
  check $? "$t: lake build --wfail succeeds"
  for th in after_debit_exact spending_limit_holds; do
    grep -qE "^info: SpendExtraction/Axioms\.lean:[0-9]+:0: 'postfiat_types\.$th' depends on axioms: \[propext, Classical\.choice, Quot\.sound\]$" "$OUT/build-$t.log"
    check $? "$t: #print axioms $th = [propext, Classical.choice, Quot.sound]"
  done
  ! grep -qiE "sorry|declaration uses|warning:" "$OUT/build-$t.log"; check $? "$t: no sorry and no warning in the build output"
  box "regen-$t" "$t" regen
  [ "$(st "regen-$t" regen)" = 0 ]; check $? "$t: ./regenerate.sh exit 0"
  for f in Types Funs FunsExternal_Template; do
    grep -qE "^$f\.lean is identical to a fresh translation: [0-9a-f]{64}$" "$OUT/regen-$t.log" \
      && ! grep -qE "^(\+\+\+|---) .*$f\.lean" "$OUT/regen-$t.log"
    check $? "$t: $f.lean byte-identical to a fresh Charon/Aeneas translation (no diff hunk)"
  done
  if [ "$t" = head ]; then
    echo "theorem statements (head):"
    for r in Exact.lean:21:30 Limit.lean:62:70 Limit.lean:92:94; do
      IFS=: read -r f a b <<<"$r"
      awk -v a="$a" -v b="$b" -v f="$f" 'NR >= a && NR <= b {printf "%s:%d  %s\n", f, NR, $0}' "$SCR/head/$PKG/SpendExtraction/$f"
    done
    sed -n 23p "$SCR/head/$PKG/SpendExtraction/Exact.lean" | grep -qF "theorem after_debit_exact (m : SpendingMeter) (h w : U64) (d : U128) :"
    check $? "Exact.lean:23 states after_debit_exact over every meter, height, width and debit"
    sed -n 93,94p "$SCR/head/$PKG/SpendExtraction/Limit.lean" | tr -s ' \n' ' ' | grep -qF "theorem spending_limit_holds (w L : U64) (m : SpendingMeter) (ds : List (U64 × U128)) (k : Nat) (hl : m.limit = some L) (ha : Accepts w m ds) : spent w k ds ≤ L.val := by"
    check $? "Limit.lean:93-94 states spending_limit_holds as in the PR README"

    step "3. mutants on the head package (PR's altered copies 0-10, review Rust mutants M1-M6, Lean statement mutants L1-L2)"
    (cd "$SCR/head/$PKG" && python3 -I "$HERE/review_mutants.py" . list) | sed 's/^/mutant /'
    for m in 0 1 2 3 4 5 6 7 8 9 10 M1 M2 M3 M4 M5 M6; do
      box "copy-$m" head copies "$m"
      if [ "$m" = 0 ]; then
        [ "$(st "copy-$m" "copies-$m")" = 0 ] && grep -qE "^PASS  copy 0: .*: all proofs pass$" "$OUT/copy-$m.log"
        check $? "copy 0 (unedited Rust, re-translated): all proofs pass"
      else
        [ "$(st "copy-$m" "copies-$m")" = 0 ] && grep -qE "^PASS  copy $m: .*: proof fails at after_debit_exact" "$OUT/copy-$m.log" \
          && grep -qE "^KILL SpendExtraction/Exact\.lean:[0-9]+ in after_debit_exact: " "$OUT/copy-$m.log"
        check $? "copy $m killed in after_debit_exact, kill line: $(grep -oE '^KILL [^:]+:[0-9]+' "$OUT/copy-$m.log" | head -1 | cut -c6-)"
      fi
    done
    for m in L1 L2; do
      box "lean-$m" head lean "$m"
      [ "$(st "lean-$m" "lean-$m")" = 0 ] && grep -qE "^PASS  $m: " "$OUT/lean-$m.log"
      check $? "Lean mutant $m rejected in the expected theorem, kill line: $(grep -oE '^KILL [^:]+:[0-9]+ in [a-z_]+' "$OUT/lean-$m.log" | head -1 | cut -c6-)"
    done
    git -C "$SCR/head" status --porcelain | grep -v '^?? ' | sed 's/^/dirty /'
    [ -z "$(git -C "$SCR/head" status --porcelain --untracked-files=no)" ]; check $? "head tree unchanged after all mutants"
  fi
done

step "4. Rust lines cited in the review (pinned head)"
cite() { # <file> <line> <fixed string expected on that line> <label>
  sed -n "${2}p" "$SCR/head/$1" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
RA=crates/types/src/root_accounts.rs EP=crates/execution/src/entrypoints.rs ER=crates/execution/src/root_accounts.rs
cite "$RA" 116 "pub fn after_debit(&self, height: u64, width: u64, debit: u128) -> Result<Self> {" "proved function"
cite "$RA" 126 "if self.limit.is_some_and(|limit| used > u128::from(limit)) && debit != 0 {" "limit check"
cite "$EP" 418 ".map_or(100, |width| width.get());" "C1 transfer: width from genesis"
cite "$EP" 421 "Some(h) if h != 0 => h," "C1 transfer: block height"
cite "$EP" 425 ".checked_mul(width)" "C1 heightless projection: first block of the meter's window"
cite "$EP" 429 "auth.spending = auth.spending.after_debit(height, width, amount)?;" "C1 transfer: result stored"
cite "$EP" 2423 ".after_debit(block_height, width, u128::from(leg.fee))" "C2 swap fee: computed in prepare"
cite "$EP" 2457 "auth.spending = spending;" "C2 swap fee: stored in apply"
cite crates/types/src/transactions_mempool_receipts.rs 5486 "if self.leg_0.owner == self.leg_1.owner {" "C2 the two legs have different owners"
cite crates/execution/src/fastswap_bridge.rs 800 "finalized_height," "C3 FastPay bridge deposit: finalized height"
cite crates/execution/src/owned_transfer.rs 1656 "auth.spending = auth.spending.after_debit(finalized_height, compatibility.account_window_blocks, debit.into())" "C4 owned deposit: finalized height"
cite crates/execution/src/owned_transfer.rs 1559 "let first_spend = finalized_height" "C4 first spend height = finalized + 1"
cite crates/execution/src/owned_transfer.rs 1655 "if !source_guarded {" "C4 guarded source (root approval) not metered"
cite crates/execution/src/nft_escrow_asset_execution.rs 1058 "self.account_window_blocks = genesis.account_window_blocks.map_or(100, |w| w.get());" "C3/C4 width from genesis"
cite crates/node/src/execution_actions.rs 2023 ".after_debit(" "C5 governance fee"
cite crates/types/src/core_chain.rs 402 "pub account_window_blocks: Option<std::num::NonZeroU64>," "width is NonZeroU64 in genesis"
cite "$ER" 104 "spending.limit = op.initial_limit;" "G1 limit set at first appointment"
cite "$ER" 273 "auth.spending.limit = edit.spending_limit();" "G1 limit replaced by a guard edit, window and used kept"
N=$(grep -c "after_debit(" "$SCR/head/$EP" "$SCR/head/crates/execution/src/fastswap_bridge.rs" "$SCR/head/crates/execution/src/owned_transfer.rs" "$SCR/head/crates/node/src/execution_actions.rs" | awk -F: '{s += $2} END {print s}')
ALL=$(cd "$SCR/head" && grep -rln "after_debit(" crates --include='*.rs' | sort | tr '\n' ' ')
echo "files calling after_debit( at head: $ALL"
[ "$N" -eq 5 ]; check $? "5 production call sites in the 4 files above"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
