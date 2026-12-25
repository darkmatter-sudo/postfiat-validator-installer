#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #891 ("postfiat-root-account: create and restore a wallet
# from 24 words", kwandoletcher): diff scope and merge onto main; rpc_sdk root_accounts + wallet_wasm tests and the
# wallet-web node suite at base, head and the merge; an independent Python-stdlib recompute of every published
# recovery-phrase vector (anchored on the trezor/python-mnemonic BIP-39 vectors) against the backups restore-phrase
# writes; a fail-safe edge matrix; derivation / refusal / partial-output mutants; pinned-head citations.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with ~15 GB free (four Rust targets of ~2 GB)
#   <out dir>             new or empty dir; receives the per-step logs
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, two raw files
# pinned to commits (BIP-39 english.txt from bitcoin/bips, vectors.json from trezor/python-mnemonic), and two
# network-on container phases: `cargo fetch --locked` and `npm ci` from the pinned lockfiles. Every build and test
# runs in a throwaway container (--network none, --memory capped, as this user). Only public test phrases are used;
# no real key, wallet, fund, account or RPC is touched.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
# MUTANTS_ONLY="ID ..." runs only those mutants (harness dry runs); unset = all 26, as in the recorded run.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=c9170258bc912032f09c6a9b2d7052120953346e   # PR head reviewed
BASE=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # PR base (= merge base)
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # main when the review was requested
PR=891
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
NODEIMG=node:20.20.2-bookworm    # the CI's node-version (rust-ci.yml: node-version "20.20.2")
WORDLIST_URL=https://raw.githubusercontent.com/bitcoin/bips/79c931ea252c154f3afee2e2ca2c174f329e97cc/bip-0039/english.txt
WORDLIST_SHA=2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda
TREZOR_URL=https://raw.githubusercontent.com/trezor/python-mnemonic/b57a5ad77a981e743f4167ab2f7927a55c1e82a8/vectors.json
TREZOR_SHA=fa3b937b7cff9c9b8ecd3aa011faeb8d6dd67993174b72326e83f4de8fdb30f8
VEC=docs/fixtures/wallets/recovery-phrase-vectors-v1.json
# PR tests that the predicted survivors are expected to pass, and the mutants the PR tests are predicted to miss
SURVIVORS="D07 D11 D12 R03 R04 R05 W01 W02"
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
for tool in git python3 curl grep sed sort awk sha256sum docker; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
for img in "$IMG" "$NODEIMG"; do
  docker image inspect "$img" >/dev/null 2>&1 || { echo "missing local docker image: $img" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 15 ] || { echo "need >= 15 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed "s|$SCR|<scratch>|g; s|$OUT|<out>|g; s|$HERE|<bundle>|g; s|$REPO|<l1v2>|g; s|$HOME|<home>|g"; }
box() { # <net|none> <memory> <image> <cmd...>: throwaway container (stdin passed), as this user, scratch at the same path
  docker run -i --rm --network "$( [ "$1" = net ] && echo bridge || echo none )" --memory "$2" --memory-swap "$2" \
    --cpus 2 --user "$(id -u):$(id -g)" -e HOME="$SCR/home" -v "$SCR:$SCR" -v "$HERE:/b:ro" -w "$SCR" "$3" "${@:4}"
}
st() { grep -oE "^STEP $2 rc=[0-9]+" "$1" | tail -1 | sed 's/.*rc=//'; }

echo "pr891 recovery-phrase review run - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "main $MAIN"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh vectors.py edge.py edge_wasm.rs mutants.py | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null)"
for img in "$IMG" "$NODEIMG"; do echo "image $img $(docker image inspect -f '{{.Id}}' "$img" | cut -c1-19)"; done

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
NFILES=$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | wc -l)
[ "$NFILES" -eq 17 ]; check $? "17 files changed (= the API's changed_files)"
for t in head base merge mut; do git clone -q --no-checkout "$REPO" "$SCR/$t"; done
git -C "$SCR/head" checkout -q "$HEAD"; git -C "$SCR/mut" checkout -q "$HEAD"
git -C "$SCR/base" checkout -q "$BASE"; git -C "$SCR/merge" checkout -q "$MAIN"
echo "$ git merge --no-ff --no-edit $HEAD   (on main $MAIN)"
git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD" 2>&1 | red
MRC=${PIPESTATUS[0]}
[ "$MRC" -eq 0 ] && [ -z "$(git -C "$SCR/merge" status --porcelain)" ]; check $? "PR merges onto main $MAIN without conflicts (rc=$MRC)"
[ "$(git -C "$SCR/merge" diff --name-only "$MAIN" HEAD | sort)" = "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | sort)" ]
check $? "merge commit changes exactly the PR's 17 files relative to main"
echo "tree head=$(git -C "$SCR/head" rev-parse 'HEAD^{tree}') merge=$(git -C "$SCR/merge" rev-parse 'HEAD^{tree}')"
git -C "$REPO" diff --name-only "$BASE" "$HEAD" -- wallet-web/src/wasm wallet-extension/wasm | sed 's/^/packaged wasm changed: /'
echo "packaged wallet-web wasm last changed in: $(git -C "$SCR/head" log -1 --format='%h %ad' --date=short -- wallet-web/src/wasm/postfiat_wallet_wasm_bg.wasm)"
[ -z "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" -- wallet-web/src/wasm)" ]
check $? "the PR does not rebuild wallet-web/src/wasm (the node vector test runs the packaged module as committed)"
grep -n 'pub mod root_account_signing;' -B1 "$SCR/head/crates/wallet_wasm/src/lib.rs" | sed 's/^/wallet_wasm lib.rs /'
grep -nE 'cfg\(feature = "new-devnet-accounts"\)' "$SCR/head/crates/wallet_wasm/src/lib.rs" | grep -q .
check $? "wallet_wasm compiles root_account_signing.rs (the file the PR edits) only with its new-devnet-accounts feature"
grep -rnE 'wallet[-_]wasm' "$SCR/head/.github/workflows" | sed 's/^/workflow mention: /'
! grep -rqE 'wallet[-_]wasm' "$SCR/head/.github/workflows"; check $? "no workflow under .github/workflows names wallet_wasm / postfiat-wallet-wasm"
[ "$(cd "$SCR/head" && git grep -l 'postfiat-wallet-wasm' -- '*Cargo.toml')" = "crates/wallet_wasm/Cargo.toml" ]
check $? "no other crate depends on postfiat-wallet-wasm (so no workspace build turns that feature on)"
grep -n 'features new-devnet-accounts' "$SCR/head/scripts/build-wallet-wasm-release" | sed 's/^/build-wallet-wasm-release:/'

step "2. BIP-39 inputs pinned to commits, anchor of the independent recompute, vector recompute without backups"
curl -fsS --retry 3 -o "$SCR/english.txt" "$WORDLIST_URL" && curl -fsS --retry 3 -o "$SCR/trezor-vectors.json" "$TREZOR_URL"
echo "$WORDLIST_SHA  $SCR/english.txt" | sha256sum -c - | red; check "${PIPESTATUS[1]}" "BIP-39 english.txt sha256 $WORDLIST_SHA"
echo "$TREZOR_SHA  $SCR/trezor-vectors.json" | sha256sum -c - | red; check "${PIPESTATUS[1]}" "trezor vectors.json sha256 $TREZOR_SHA"
python3 -I "$HERE/vectors.py" anchor "$SCR/trezor-vectors.json" "$SCR/english.txt" | tee "$OUT/anchor.txt"
grep -qx "ANCHOR vectors=8 fails=0" "$OUT/anchor.txt"; check $? "vectors.py checksum + PBKDF2 reproduce all 8 24-word trezor/python-mnemonic seeds"
python3 -I "$HERE/vectors.py" "$SCR/head/$VEC" "$SCR/english.txt" | tee "$OUT/vectors-dry.txt"
grep -qx "VECTORS cases=6 fails=0" "$OUT/vectors-dry.txt"; check $? "all 6 published phrases pass the independent checksum and derive"
grep '^VEC ' "$OUT/vectors-dry.txt" | awk '{for (i = 1; i <= NF; i++) {split($i, kv, "="); v[kv[1]] = kv[2]}; print $2, v["root_entropy"], v["everyday_seed"]}' > "$SCR/expected-wasm.txt"
[ "$(wc -l < "$SCR/expected-wasm.txt")" -eq 6 ]; check $? "expected root entropy / everyday seed written for 6 cases (input of the review-only wasm test)"

step "3. Rust tests at base, head and merge (cargo fetch with network, then build + test with --network none)"
mkdir -p "$SCR/home" "$SCR/edge-tmp"
for t in base head merge; do
  box net 3g "$IMG" bash /b/inner.sh "$SCR" fetch "$t" > "$OUT/fetch-$t.log" 2>&1
  red < "$OUT/fetch-$t.log"
  [ "$(st "$OUT/fetch-$t.log" "fetch tree=$t")" = 0 ]; check $? "$t: cargo fetch --locked"
done
for t in base head merge; do
  box none 4g "$IMG" bash /b/inner.sh "$SCR" tests "$t" > "$OUT/tests-$t.log" 2>&1
  red < "$OUT/tests-$t.log" | grep -E '^(inner|==|STEP|test |test result:|running |error|warning: unused)' | sed "s/^/[$t] /"
  for s in rpc wasm; do
    [ "$(st "$OUT/tests-$t.log" "$s tree=$t")" = 0 ]; check $? "$t: $s tests exit 0"
  done
  grep -E '^test result:' "$OUT/tests-$t.log" | sed "s/^/[$t] /"
  echo "COUNT $t $(grep -E '^test result:' "$OUT/tests-$t.log" | awk '{p += $4; f += $6} END {print "passed=" p " failed=" f}')"
done
for t in head merge; do
  for n in phrases_restore_the_browser_wallet_byte_for_byte a_new_phrase_restores_its_own_wallet \
           bad_phrases_are_refused_without_a_file_or_a_leaked_word an_existing_output_is_kept_and_leaves_no_partial_wallet \
           a_phrase_gives_each_chain_its_own_wallet; do
    grep -qE "^test recovery_phrase::$n \.\.\. ok$" "$OUT/tests-$t.log"; check $? "$t: $n ok"
  done
  grep -qE "^test root_account_signing::option_d_enforces_mnemonic_entropy_and_separates_roles \.\.\. ok$" "$OUT/tests-$t.log"
  check $? "$t: wallet_wasm option_d_enforces_mnemonic_entropy_and_separates_roles ok"
done
! grep -q "recovery_phrase::" "$OUT/tests-base.log"; check $? "base has no recovery_phrase tests (new in the PR)"

step "4. wallet-web node suite at base, head and merge (npm ci from the pinned lockfile, tests with --network none)"
for t in base head merge; do
  mkdir -p "$SCR/npm-$t" && cp "$SCR/$t/wallet-web/package.json" "$SCR/$t/wallet-web/package-lock.json" "$SCR/npm-$t/"
done
cmp -s "$SCR/base/wallet-web/package-lock.json" "$SCR/head/wallet-web/package-lock.json"; check $? "package-lock.json unchanged by the PR"
box net 3g "$NODEIMG" sh -c "cd $SCR/npm-head && npm ci --ignore-scripts --no-audit --no-fund 2>&1 | tail -3; echo STEP npm rc=\$?" > "$OUT/npm.log" 2>&1
red < "$OUT/npm.log"; [ -d "$SCR/npm-head/node_modules" ]; check $? "npm ci --ignore-scripts (head lockfile) installed node_modules"
for t in base head merge; do
  docker run --rm --network none --memory 2g --memory-swap 2g --cpus 2 --user "$(id -u):$(id -g)" -e HOME="$SCR/home" \
    -v "$SCR/$t:/w" -v "$SCR/npm-head/node_modules:/w/wallet-web/node_modules:ro" -w /w/wallet-web "$NODEIMG" \
    sh -c 'node --version; node --test src/lib/*.test.js; echo "STEP js rc=$?"' > "$OUT/js-$t.log" 2>&1
  grep -E '^(v[0-9]|# (tests|pass|fail)|not ok|STEP)' "$OUT/js-$t.log" | sed "s/^/[$t] /"
  [ "$(st "$OUT/js-$t.log" js)" = 0 ] && grep -qx '# fail 0' "$OUT/js-$t.log"; check $? "$t: wallet-web node suite 0 failed"
  echo "COUNT js-$t $(grep -E '^# (tests|pass|fail) ' "$OUT/js-$t.log" | tr '\n' ' ')"
done
for t in head merge; do
  grep -qE '^ok [0-9]+ - packaged wallet restores the published recovery phrase vectors$' "$OUT/js-$t.log"
  check $? "$t: wasm-recovery-phrase.test.js (packaged module) ok"
done

step "5. byte-exact restore: restore-phrase per vector (head and merge binaries) vs the independent recompute"
for t in head merge; do
  box none 2g "$IMG" python3 -I - "$SCR/$t/$VEC" "$SCR/target-$t/debug/postfiat-root-account" "$SCR/backups-$t" <<'PY' > "$OUT/restore-$t.log" 2>&1
import json, os, subprocess, sys
vec, binary, d = sys.argv[1:]
os.makedirs(d)
for i, c in enumerate(json.load(open(vec, encoding="utf-8"))["cases"]):
    w = os.path.join(d, "words-%d" % i)
    open(w, "w", encoding="utf-8").write(c["phrase"])
    args = [binary, "restore-phrase", c["chain_id"], c["genesis_hash"], str(c["protocol_version"]), w,
            os.path.join(d, "root-%d.json" % i), os.path.join(d, "day-%d.json" % i), "--account-index", str(c["account_index"])]
    if c["passphrase"]:
        p = os.path.join(d, "pass-%d" % i)
        open(p, "w", encoding="utf-8").write(c["passphrase"] + "\n")
        args += ["--passphrase-file", p]
    r = subprocess.run(args, capture_output=True, text=True)
    print("RESTORE case=%d rc=%d address=%s expected=%s" % (i, r.returncode, r.stdout.strip(), c["address"]))
PY
  red < "$OUT/restore-$t.log" | sed "s/^/[$t] /"
  [ "$(grep -c ' rc=0 ' "$OUT/restore-$t.log")" -eq 6 ]; check $? "$t: restore-phrase rc 0 for all 6 cases"
  python3 -I "$HERE/vectors.py" "$SCR/$t/$VEC" "$SCR/english.txt" "$SCR/backups-$t" > "$OUT/vectors-$t.txt"
  red < "$OUT/vectors-$t.txt" | sed "s/^/[$t] /"
  grep -qx "VECTORS cases=6 fails=0" "$OUT/vectors-$t.txt" && [ "$(grep -c ' match=all$' "$OUT/vectors-$t.txt")" -eq 6 ]
  check $? "$t: every backup's entropy/seed = independent recompute, address and both backup SHA-256 = the vector"
done

step "6. fail-safe edge matrix (edge.py) on the head and merge binaries"
for t in head merge; do
  box none 2g "$IMG" sh -c "cd $SCR/edge-tmp && TMPDIR=$SCR/edge-tmp python3 -I /b/edge.py $SCR/target-$t/debug/postfiat-root-account $SCR/$t/$VEC $SCR/english.txt" > "$OUT/edge-$t.log" 2>&1
  red < "$OUT/edge-$t.log" | sed "s/^/[$t] /"
  grep -qE '^EDGE rows=[0-9]+ fails=0$' "$OUT/edge-$t.log"; check $? "$t: edge matrix $(grep -oE 'rows=[0-9]+ fails=[0-9]+' "$OUT/edge-$t.log")"
done
cmp -s <(grep '^EDGE E' "$OUT/edge-head.log" | sed 's/ | .*//') <(grep '^EDGE E' "$OUT/edge-merge.log" | sed 's/ | .*//')
check $? "head and merge edge verdicts identical row by row"

step "7. review-only wallet_wasm test: option_d_inputs (the browser path) = independent recompute for every vector"
box none 4g "$IMG" bash /b/inner.sh "$SCR" wasmrev > "$OUT/wasmrev.log" 2>&1
red < "$OUT/wasmrev.log" | grep -E '^(review wasm|REVIEW_WASM|test |test result|STEP)'
[ "$(st "$OUT/wasmrev.log" wasmrev)" = 0 ] && [ "$(grep -c '^REVIEW_WASM case=' "$OUT/wasmrev.log")" -eq 6 ] \
  && grep -qE '^test root_account_signing::review_pr891_wasm_inputs_match_the_independent_recompute \.\.\. ok$' "$OUT/wasmrev.log"
check $? "review-only wasm test ran and passed for 6 cases"
grep -qx 'STEP restored dirty=0' "$OUT/wasmrev.log"; check $? "head tree clean again"

step "8. mutants: each applied alone to a head copy; PR tests (rpc_sdk or wallet_wasm) and the review checks"
python3 -I "$HERE/mutants.py" list
python3 -I "$HERE/mutants.py" check "$SCR/mut"; check $? "every mutant's old text occurs exactly once at head"
ALL_MUTANTS=$(python3 -I "$HERE/mutants.py" list | awk '{print $2}' | tr '\n' ' ')
echo "mutants run: ${MUTANTS_ONLY:-all $(wc -w <<<"$ALL_MUTANTS")}"
for m in ${MUTANTS_ONLY:-$ALL_MUTANTS}; do
  box none 4g "$IMG" bash /b/inner.sh "$SCR" mut "$m" > "$OUT/mut-$m.log" 2>&1
  red < "$OUT/mut-$m.log" | grep -E '^(MUTANT_|STEP |test .*FAILED$|---- |EDGE .* FAIL |EDGE rows|VECTORS|VEC .*FAIL|REVIEW_WASM|test result)' | head -40
  case $m in
    W*) pr=$(st "$OUT/mut-$m.log" "pr-wasm-tests id=$m"); rv=$(st "$OUT/mut-$m.log" "review-wasm id=$m") ;;
    *) pr=$(st "$OUT/mut-$m.log" "pr-rpc-tests id=$m")
       rv=$(( $(st "$OUT/mut-$m.log" "review-vectors id=$m") + $(st "$OUT/mut-$m.log" "review-edge id=$m") )) ;;
  esac
  killed=$([ "${pr:-0}" != 0 ] && echo killed || echo survived)
  detected=$([ "${rv:-0}" != 0 ] && echo detected || echo missed)
  echo "MUTANT_RESULT $m pr_tests=$killed review=$detected" | tee -a "$SCR/mutant-results.txt"
  [ "$(st "$OUT/mut-$m.log" apply)" = 0 ]; check $? "$m applied"
  if grep -qw "$m" <<<"$SURVIVORS"; then
    [ "$killed" = survived ] && [ "$detected" = detected ]; check $? "$m: predicted PR-test survivor, caught by the review checks"
  else
    [ "$killed" = killed ]; check $? "$m: killed by the PR's tests"
  fi
  grep -qx 'STEP restored dirty=0' "$OUT/mut-$m.log"; check $? "$m: head copy clean again"
done

step "9. pinned-head lines cited in the review"
cite() { # <file> <line> <fixed string expected on that line> <label>
  sed -n "${2}p" "$SCR/head/$1" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
PH=crates/rpc_sdk/src/root_accounts/phrase.rs CLI=crates/rpc_sdk/src/bin/root_account.rs
WS=crates/wallet_wasm/src/root_account_signing.rs TS=crates/rpc_sdk/tests/root_accounts/recovery_phrase.rs
cite "$PH" 75 "words.make_ascii_lowercase();" "words lowercased before checksum and PBKDF2"
cite "$PH" 71 "if passphrase.len() > MAX_PASSPHRASE_BYTES {" "4096-byte cap after NFKD"
cite "$PH" 87 "if words.len() > key.len() {" "HMAC key over 128 bytes hashed first"
cite "$PH" 128 "&(account_index | HARDENED).to_be_bytes()," "hardened account index in the HKDF info"
cite "$CLI" 118 "let _ = std::fs::remove_file(path);" "rollback of files already created"
cite "$CLI" 192 "if bytes.len() > LIMIT {" "16 KiB secret input limit"
cite "$CLI" 206 "let line = line.strip_suffix('\\r').unwrap_or(line);" "CRLF passphrase line accepted"
cite "$CLI" 208 "line.contains(|c: char| c.is_control() || c == '\\u{feff}')" "control characters and BOM refused"
cite "$CLI" 213 '"--account-index" => account_index = number(value)?,' "a repeated option overwrites the earlier one"
cite "$WS" 164 "phrase::inputs(phrase, passphrase, chain, account)" "wasm path delegates to phrase::inputs"
cite "$WS" 196 'let (other, next) = option_d_inputs(&strong, "", "test", 1).unwrap();' "wasm test checks inequality only"
cite "$TS" 80 "fn phrases_restore_the_browser_wallet_byte_for_byte() {" "vector test"
echo
cat "$SCR/mutant-results.txt" 2>/dev/null
echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
