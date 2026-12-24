#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #861 ("formal: prove NAVCoin backing math on the translated
# market_policy.rs", kwandoletcher): diff scope, source.sha256 and a merge onto main; the Lean package built with
# pinned, checksum-verified Lean 4.36.0 and Aeneas/Charon at head and on the merge, with the theorem statements and
# #print axioms of all 14 printed theorems; byte identity of a fresh Charon/Aeneas translation; the PR's 9 altered
# copies (+ the unedited copy 0) and 6 review mutants with MUTANT_RESULT lines; concrete rustc 1.95.0 probes of every
# mutant and the boundary cases s' = s + capacity and s' = s + capacity + 1; and the lines cited in the review.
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

HEAD=fec632a0bcfc0c28c537fbca11d4f5d194c2f445   # PR head reviewed
BASE=85c307b1784b60bd532f203ed9c4a4119484ce99   # PR base (= merge base)
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # main when the review was requested
PR=861
PKG=formal/lean-extraction/market-policy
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

echo "pr861 market-policy review run - $(date -u +%FT%TZ)"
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
ADDED=$(git -C "$REPO" diff --name-status "$BASE" "$HEAD" | grep -c '^A')
echo "files changed=$NFILES (added=$ADDED); outside $PKG/: $OUTSIDE"
[ "$NFILES" -eq 16 ] && [ "$ADDED" -eq 16 ] && [ "$OUTSIDE" -eq 0 ]; check $? "16 files added, all under $PKG/, nothing else changed"
for t in head base merge; do
  git clone -q --no-checkout "$REPO" "$SCR/$t"
  git -C "$SCR/$t" checkout -q "$(case $t in head) echo "$HEAD";; base) echo "$BASE";; merge) echo "$MAIN";; esac)"
done
sed 's/^/source.sha256: /' "$SCR/head/$PKG/source.sha256"
echo "\$ (cd <base> && sha256sum -c <head>/$PKG/source.sha256)"
(cd "$SCR/base" && sha256sum -c "$SCR/head/$PKG/source.sha256") 2>&1 | red
check "${PIPESTATUS[0]}" "source.sha256 (market_policy.rs) matches the base tree"
[ -z "$(git -C "$REPO" diff "$BASE" "$HEAD" -- crates/execution/src/market_policy.rs)" ]
check $? "market_policy.rs identical at base and head (unedited, as the PR says)"
echo "$ git merge --no-ff --no-edit $HEAD   (on main $MAIN)"
git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD" 2>&1 | red
MRC=${PIPESTATUS[0]}
[ "$MRC" -eq 0 ] && [ -z "$(git -C "$SCR/merge" status --porcelain)" ]; check $? "PR merges onto main $MAIN without conflicts (rc=$MRC)"
[ "$(git -C "$SCR/merge" diff --name-only "$MAIN" HEAD | sort)" = "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | sort)" ]
check $? "merge commit changes exactly the PR's 16 files relative to main"
N=$(git -C "$REPO" diff --name-only "$BASE" "$MAIN" -- crates/execution/src/market_policy.rs | wc -l)
echo "base..main touches market_policy.rs: $N files"
(cd "$SCR/merge" && sha256sum -c "$PKG/source.sha256") 2>&1 | red
check "${PIPESTATUS[0]}" "source.sha256 still matches on the merge"
[ -z "$(git -C "$SCR/merge" diff "$HEAD" HEAD -- "$PKG")" ]; check $? "$PKG/ on the merge is identical to head"
rm -rf "${SCR:?}/base"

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
zstd -q -d "$SCR/$LEAN_ASSET" -o "$SCR/lean.tar" && tar -xf "$SCR/lean.tar" -C "$SCR" && rm -f "${SCR:?}/lean.tar" "${SCR:?}/${LEAN_ASSET:?}"
box tools head tools
[ "$(st tools rustup)" = 0 ]; check $? "rustup nightly-2026-11-25 installed (Charon's compiler)"
grep -q "^Lean (version 4.36.0, x86_64-unknown-linux-gnu, " "$OUT/tools.log"; check $? "lean --version is 4.36.0"
THEOREMS="mul_div_floor_exact mul_div_ceil_exact check_bps_exact invariant_exact invariant_default_scale capacity_values
  capacity_never_breaks_backing nav_floor_exact mint_cap_exact mint_cap_never_breaks_backing safe_reports_zero
  legacy_reports_1e10 legacy_two_refused safe_reports_one_unit"
for t in head merge; do
  if [ "$t" = merge ]; then rm -rf "${SCR:?}/head/$PKG/.lake"; echo "(removed the head package's .lake before the merge build: disk)"; fi
  box "cache-$t" "$t" cache
  [ "$(st "cache-$t" cache)" = 0 ]; check $? "$t: lake exe cache get"
  box "build-$t" "$t" build
  [ "$(st "build-$t" build)" = 0 ] && grep -qE '^Build completed successfully \([0-9]+ jobs\)\.$' "$OUT/build-$t.log"
  check $? "$t: lake build --wfail succeeds"
  for th in $THEOREMS; do
    ax=$(grep -E "^info: MarketPolicy/Axioms\.lean:[0-9]+:0: 'postfiat_execution\.$th' (depends on axioms: \[.*\]|does not depend on any axioms)$" "$OUT/build-$t.log" | head -1)
    used=$(sed -nE 's/.*depends on axioms: \[(.*)\]$/\1/p' <<<"$ax" | tr -d ' ' | tr ',' '\n' | sort | tr '\n' ' ')
    extra=$(tr ' ' '\n' <<<"$used" | grep -vxE 'propext|Classical\.choice|Quot\.sound|' | tr '\n' ' ')
    [ -n "$ax" ] && [ -z "$extra" ]
    check $? "$t: #print axioms $th = [${used% }] (allowed: propext Classical.choice Quot.sound)"
  done
  [ "$(grep -cE "^info: MarketPolicy/Axioms\.lean:[0-9]+:0: '" "$OUT/build-$t.log")" -eq 14 ]; check $? "$t: Axioms.lean printed 14 axiom lines"
  ! grep -qiE "sorry|declaration uses|warning:" "$OUT/build-$t.log"; check $? "$t: no sorry and no warning in the build output"
  box "regen-$t" "$t" regen
  [ "$(st "regen-$t" regen)" = 0 ]; check $? "$t: ./regenerate.sh exit 0"
  grep -qE "^Generated\.lean is identical to a fresh translation: [0-9a-f]{64}$" "$OUT/regen-$t.log" \
    && ! grep -qE "^(\+\+\+|---) " "$OUT/regen-$t.log"
  check $? "$t: Generated.lean byte-identical to a fresh Charon/Aeneas translation (no diff hunk)"
  if [ "$t" = head ]; then
    echo "theorem statements (head):"
    for r in MulDiv.lean:7:10 MulDiv.lean:41:45 Backing.lean:13:16 Backing.lean:42:44 Backing.lean:47:51 \
             Backing.lean:95:99 Limits.lean:13:14 Limits.lean:20:28 Limits.lean:68:74 Limits.lean:95:103; do
      IFS=: read -r f a b <<<"$r"
      awk -v a="$a" -v b="$b" -v f="$f" 'NR >= a && NR <= b {printf "%s:%d  %s\n", f, NR, $0}' "$SCR/head/$PKG/MarketPolicy/$f"
    done
    sed -n 95,99p "$SCR/head/$PKG/MarketPolicy/Backing.lean" | tr -s ' \n' ' ' | grep -qF "theorem capacity_never_breaks_backing (a s f u s' : U128) (c : BackingCapacity) (h : compute_backing_capacity_with_rounding a s f u .VaultSafeV1 = ok (.Ok c)) (hlo : s.val < s'.val) (hhi : s'.val ≤ s.val + c.verified_capacity_remaining_atoms.val) : post_mint_backing_invariant_holds_with_unit_scale a s' f u = if U128.max < a.val * u.val then ok (.Err .Overflow) else ok (.Ok true) := by"
    check $? "Backing.lean:95-99 states capacity_never_breaks_backing exactly as the PR body quotes it"
    sed -n 97,103p "$SCR/head/$PKG/MarketPolicy/Limits.lean" | tr -s ' \n' ' ' | grep -qF "(hlo : s.val < s'.val) (hhi : s'.val ≤ s.val + m.mint_cap_atoms.val) : post_mint_backing_invariant_holds_with_unit_scale a s' f u = if U128.max < a.val * u.val then ok (.Err .Overflow) else ok (.Ok true) := by"
    check $? "Limits.lean:97-103 mint_cap_never_breaks_backing: same conclusion for s < s' <= s + mint_cap"
    grep -q '^MODULES = \["Generated", "MulDiv", "Backing", "Limits"\]$' "$SCR/head/$PKG/altered_copies.py"
    check $? "altered_copies.py compiles Generated, MulDiv, Backing, Limits (not Controls.lean)"

    step "3. mutants on the head package (PR's altered copies 0-9, review mutants M1-M6)"
    (cd "$SCR/head/$PKG" && python3 -I "$HERE/review_mutants.py" . list) | sed 's/^/mutant /'
    for m in 0 1 2 3 4 5 6 7 8 9 M1 M2 M3 M4 M5 M6; do
      box "copy-$m" head copies "$m"
      line=$(grep -E "^MUTANT_RESULT $m " "$OUT/copy-$m.log" | tail -1)
      [ "$(st "copy-$m" "copies-$m")" = 0 ] && grep -qE "^PASS  $m: " "$OUT/copy-$m.log"
      check $? "mutant $m as predicted: ${line:-no MUTANT_RESULT line}"
    done
    git -C "$SCR/head" status --porcelain | grep -v '^?? ' | sed 's/^/dirty /'
    [ -z "$(git -C "$SCR/head" status --porcelain --untracked-files=no)" ]; check $? "head tree unchanged after all mutants"
  fi
done

step "4. concrete Rust (rustc 1.95.0): every mutant's probe, boundary cases s + capacity and s + capacity + 1"
box probe head probe
[ "$(st probe probe)" = 0 ] && grep -qx 'PROBE_RESULT fails=0' "$OUT/probe.log"; check $? "probe: every mutant changes the Rust result on its input"
grep -q '^rustc 1\.95\.0 ' "$OUT/probe.log"; check $? "probe compiled with rustc 1.95.0 (the node's toolchain)"
[ "$(grep -c '^MUTANT_PROBE ' "$OUT/probe.log")" -eq 15 ]; check $? "15 MUTANT_PROBE lines (copies 1-9, M1-M6)"
bl() { grep -F -- "$2" "$OUT/probe.log" | grep -q "^BOUNDARY $1 "; }
bl B1 "invariant(s+capacity)=Ok(true) invariant(s+capacity+1)=Ok(false)"
check $? "B1 (no rounding): s + capacity accepted, s + capacity + 1 refused (the capacity is exact)"
bl B1 "invariant(s+mint_cap)=Ok(true) invariant(s+mint_cap+1)=Ok(false)"; check $? "B1: the same through compute_mint_cap"
bl B2 "invariant(s+capacity)=Ok(true)"; check $? "B2 (rounding): s + capacity accepted"
S2=$(sed -nE 's/^BOUNDARY B2 exact_max_supply=Some\([0-9]+\) slack_atoms=Some\(([0-9]+)\).*/\1/p' "$OUT/probe.log")
if [ "${S2:-0}" -ge 1 ]; then W="Ok(true)"; else W="Ok(false)"; fi
bl B2 "invariant(s+capacity+1)=$W"
check $? "B2: s + capacity + 1 = $W, consistent with a slack of ${S2:-?} atoms below the exact maximum (VaultSafeV1 rounds against the mint)"
bl B3 "capacity_atoms=0" && bl B3 "invariant(s)=Ok(false)"; check $? "B3 under-backed: capacity 0, so hlo and hhi cannot both hold"
bl B4 "invariant(s+capacity)=Err(Overflow)"; check $? "B4 assets x unit_scale > u128::MAX: a capacity is reported and the check returns Overflow (the theorem's Overflow branch)"

step "5. lines cited in the review (pinned head)"
cite() { # <file> <line> <fixed string expected on that line> <label>
  sed -n "${2}p" "$SCR/head/$1" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
MP=crates/execution/src/market_policy.rs NV=crates/execution/src/nav_vault_asset_execution.rs
cite "$MP" 406 "if product % z == 0 {" "M1 target"
cite "$MP" 485 "Self::Legacy => mul_div_floor(x, y, z)," "M5 target, Legacy requirement"
cite "$MP" 504 "RequirementRounding::VaultSafeV1," "M6 target, untranslated wrapper"
cite "$MP" 508 "pub fn compute_backing_capacity_with_rounding(" "capacity function"
cite "$MP" 568 ".checked_mul(nav_floor_usd_e8)" "M3 target, supply x floor"
cite "$NV" 10531 "let backing_capacity = crate::market_policy::compute_backing_capacity_with_rounding(" "production caller: capacity"
cite "$NV" 10536 "rounding," "production caller: rounding chosen by height"
cite "$NV" 10608 "backing_capacity.verified_capacity_remaining_atoms," "production caller: capacity fed into the mint cap"
cite crates/execution/src/navcoin_vault_safety_tests.rs 324 "fn capacity_never_breaks_the_backing_invariant_sweep() {" "existing Rust sweep test"
cite "$PKG/MarketPolicy/Limits.lean" 96 "to the cap is never refused by the real invariant check as under-backed. -/" "mint_cap_never_breaks_backing docstring"
N=$(cd "$SCR/head" && git grep -lE 'compute_backing_capacity_with_unit_scale\(' -- crates | grep -vc '^crates/execution/src/market_policy\.rs$')
echo "files outside market_policy.rs calling compute_backing_capacity_with_unit_scale(: $N"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
