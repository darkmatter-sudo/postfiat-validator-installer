#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #921 (goodalexander, "CI: run the whole node suite with
# root accounts"): timed cargo test listings of the default and root-account builds, the PR's split check on both,
# reconciliation of the PR's numeric claims, red-green of base/head script x base/head workflow, four workflow
# mutants, a targeted local reproduction of the red test-node-root check, and the offline red-check triage.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir (git-archive workspace; Rust target unless TARGET_CACHE); >= 20 GiB free
#   <out dir>             new or empty dir; receives every listing, check output and test transcript
# Optional env: CARGO_CACHE=<dir> with subdirs cargo/ (registry) and rustup/ (toolchain) and TARGET_CACHE=<dir>
#   (cargo target dir; cargo rebuilds whatever differs from the sources under test). Both default to <scratch>.
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, crates.io via
# `cargo fetch --locked` in a throwaway container of the local image rust:1.95.0-bookworm (never pulled here).
# Every build, listing, check and test runs with --network none, offline and --locked. No live node, key, wallet or
# RPC is touched. Builds set CARGO_PROFILE_{DEV,TEST}_DEBUG=0 and CARGO_BUILD_JOBS=1: with debuginfo or two jobs the
# postfiat-node lib + lib-test compile is OOM-killed under the 4.5 GiB container cap this 8 GiB host allows.
# The split check needs PyYAML, which the image lacks: the host's python3 yaml package is mounted read-only.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

PR=921
HEAD=117759be7b313578e51b6c59d96272983aa22b2a # PR head reviewed
BASE=6172aadd5990f67fe3fbb4b19b2c57feba27d23b # stacked base: branch test-cut-main (= PR #920 head)
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
WF=.github/workflows/rust-ci.yml
SPLIT=scripts/check-rust-ci-test-split
ROOT_BUILD="-p postfiat-node --features new-devnet-accounts"
OTHERS_BUILD="-p postfiat-types -p postfiat-rpc-sdk -p postfiat-execution -p postfiat-wallet-wasm -p postfiat-ordering-fast -p postfiat-storage --features new-devnet-accounts,postfiat-types/keyed-ledger,postfiat-types/test-second-release,postfiat-storage/ledger-engine"
OVERFLOW=tests::fastpay_account_epoch::six_member_replay_and_restart_recovery
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
for tool in git curl python3 grep sed sort awk sha256sum docker tar cmp df diff; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
PYYAML=$(python3 -I -c 'import os, yaml; print(os.path.dirname(os.path.dirname(yaml.__file__)))' 2>/dev/null) ||
  { echo "missing host python3 yaml package (PyYAML)" >&2; exit 2; }
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
CC=${CARGO_CACHE:-$SCR/cargo-cache}; TGT=${TARGET_CACHE:-$SCR/target}
mkdir -p "$CC/cargo" "$CC/rustup" "$TGT" "$SCR/pylib" || exit 2
CC=$(cd "$CC" && pwd); TGT=$(cd "$TGT" && pwd)
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 20 ] || { echo "need >= 20 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }
cp -r "$PYYAML/yaml" "$SCR/pylib/" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed "s|$SCR|<scratch>|g; s|$OUT|<out>|g; s|$HERE|<bundle>|g; s|$REPO|<l1v2>|g; s|$TGT|<target>|g; s|$CC|<cargo-cache>|g; s|$HOME|<home>|g"; }
BOX_ENV=()
box() { # <net|none> <cmd...>: throwaway rust container as this user in the head workspace, 4.5 GiB, 1 job
  docker run --rm --network "$( [ "$1" = net ] && echo bridge || echo none )" --memory 4500m --memory-swap 4500m \
    --cpus 3 --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e CARGO_TARGET_DIR=/target -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never \
    -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 "${BOX_ENV[@]}" \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -e PYTHONPATH=/pylib -v "$SCR/pylib:/pylib:ro" \
    -v "$CC/rustup:/rustup" -v "$CC/cargo:/cargo" -v "$TGT:/target" -v "$SCR/head:/src" -v "$OUT:/out" \
    -w /src "$IMG" nice -n 15 "${@:2}"
}
listing() { # <label> <cargo build args> [--ignored]: timed `cargo test <args> -- --list` into <out>/<label>.txt
  local t0 rc
  t0=$(date +%s)
  echo "\$ cargo test --locked --offline $2 -- --list ${3:-}"
  # Redirect inside the container, as the workflow does: docker run delivers the container's stdout and stderr as two
  # streams, so a host-side 2>&1 can reorder cargo's "Running <binary>" lines (stderr) against the test names
  # (stdout) and the split check would then file tests under the wrong binary.
  box none bash -c "cargo test --locked --offline $2 -- --list ${3:-} > /out/$1.raw 2>&1"; rc=$?
  red < "$OUT/$1.raw" > "$OUT/$1.txt" && rm -f "$OUT/$1.raw"
  WALL=$(( $(date +%s) - t0 ))
  echo "  $1: rc=$rc wall=${WALL}s tests=$(grep -cE ': (test|bench)$' "$OUT/$1.txt") compiled=$(grep -c '^ *Compiling ' "$OUT/$1.txt")"
  grep -E '^error(\[|:)|SIGKILL' "$OUT/$1.txt" | head -3 | sed 's/^/  /'
  return $rc
}
split() { # <label> <script> <listing> <workflow> [build]: run a split check script in the container, <out>/<label>.txt
  local rc
  echo "\$ $2 --listing $3 --workflow $4${5:+ --build \"$5\"}"
  if [ -n "${5:-}" ]; then
    box none python3 "$2" --listing "$3" --workflow "$4" --build "$5" > "$OUT/$1.txt" 2>&1
  else
    box none python3 "$2" --listing "$3" --workflow "$4" > "$OUT/$1.txt" 2>&1
  fi
  rc=$?
  sed -i "s|$SCR|<scratch>|g" "$OUT/$1.txt"
  echo "  $1: rc=$rc"
  grep -E '^listed |^  run (nowhere|more than once): ' "$OUT/$1.txt" | sed 's/^/  | /'
  grep -E '^[a-z-]+: (unknown|not a|[a-z0-9-]+ loses)|^Traceback|Error' "$OUT/$1.txt" | head -3 | sed 's/^/  | /'
  return $rc
}
summary() { grep -E '^listed ' "$OUT/$1.txt"; }

echo "pr921 CI test split review run - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh claims_pr921.py mutants_pr921.py triage.sh pr921-body.md | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19), host PyYAML $(python3 -I -c 'import yaml; print(yaml.__version__)')"
echo "container: --memory 4500m --cpus 3, CARGO_BUILD_JOBS=1, debuginfo 0 (CI: GitHub ubuntu runners, default profile)"
echo "caches: cargo $( [ "$CC" = "$SCR/cargo-cache" ] && echo fresh || echo reused) target $( [ "$TGT" = "$SCR/target" ] && echo fresh || echo reused)"

step "1. pins and diff scope"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
LS=$(git -C "$REPO" ls-remote origin "refs/pull/$PR/head" refs/heads/test-cut-main refs/heads/main)
while read -r line; do echo "ls-remote $line"; done <<<"$LS"
grep -q "^$HEAD	refs/pull/$PR/head$" <<<"$LS"; check $? "PR #$PR head is still $HEAD"
PRJ=$(curl -fsS --retry 3 --max-time 30 "$API")
python3 -I -c 'import json, sys
p = json.load(sys.stdin)
print("api state=%s merged=%s head=%s base=%s base_ref=%s author=%s changed_files=%s additions=%s deletions=%s" % (p["state"],
      p["merged"], p["head"]["sha"], p["base"]["sha"], p["base"]["ref"], p["user"]["login"], p["changed_files"], p["additions"], p["deletions"]))' <<<"$PRJ" | tee "$SCR/api.txt"
grep -q "^api state=open merged=False head=$HEAD base=$BASE base_ref=test-cut-main author=goodalexander changed_files=3 additions=121 deletions=15$" "$SCR/api.txt"
check $? "API: PR open, head $HEAD on base test-cut-main $BASE, author goodalexander, 3 files +121 -15"
[ "$(git -C "$REPO" merge-base "$HEAD" "$BASE")" = "$BASE" ]; check $? "merge-base(head, base) = base $BASE"
git -C "$REPO" diff --numstat "$BASE" "$HEAD" | sed 's/^/diff /'
[ "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | tr '\n' ' ')" = "$WF docs/release-qualification.md $SPLIT " ]
check $? "diff base..head is exactly rust-ci.yml, release-qualification.md, check-rust-ci-test-split"
mkdir -p "$SCR/head" && git -C "$REPO" archive "$HEAD" | tar -x -C "$SCR/head" || exit 1
# crates/node/build.rs and crates/bench_harness/build.rs declare rerun-if-changed=../../.git/HEAD and
# ../../.git/refs/heads. A git-archive workspace has no .git, so cargo would rerun both build scripts and rebuild
# postfiat-node on every cargo call. A stub .git/HEAD and refs/heads, stamped with the commit time, keep them
# stable. The stub is not a repository: `git rev-parse` still fails, so the embedded revision stays "unknown".
CT=$(git -C "$REPO" show -s --format=%ct "$HEAD")
mkdir -p "$SCR/head/.git/refs/heads" && echo "ref: refs/heads/review" > "$SCR/head/.git/HEAD" &&
  touch -d "@$CT" "$SCR/head/.git/HEAD" "$SCR/head/.git/refs/heads" || exit 1
mkdir -p "$SCR/head/.review"
git -C "$REPO" show "$BASE:$SPLIT" > "$SCR/head/.review/base-check" && git -C "$REPO" show "$BASE:$WF" > "$SCR/head/.review/base-rust-ci.yml"
check $? "base script and workflow extracted beside the head workspace"
echo "\$ cargo fetch --locked (network on)"
box net cargo fetch --locked > "$SCR/fetch.txt" 2>&1; rc=$?
tail -2 "$SCR/fetch.txt" | red | sed 's/^/  /'
check $rc "cargo fetch --locked at head"

step "2. listings at head (timed; default build, root-account build, other packages with root-account features)"
listing list-ws "--workspace"; rc=$?; W_WS=$WALL
check $rc "default listing: cargo test --workspace -- --list (wall ${W_WS}s)"
listing list-root "$ROOT_BUILD"; rc=$?; W_ROOT=$WALL
check $rc "root listing: cargo test $ROOT_BUILD -- --list (wall ${W_ROOT}s)"
WF_JOINED=$(python3 -I -c 'import sys; print(sys.stdin.read().replace("\\\n", " "))' < "$SCR/head/$WF" | tr -s ' ')
grep -cF -- "cargo test --locked --no-fail-fast $OTHERS_BUILD" <<<"$WF_JOINED" | grep -qx 1
check $? "the other-packages build matches the workflow step in test-node-root-orchard"
listing list-others "$OTHERS_BUILD"; check $? "other-packages listing (wall ${WALL}s)"
# The same packages and features without new-devnet-accounts: which of their tests exist only with that feature.
listing list-others-noroot "${OTHERS_BUILD/new-devnet-accounts,/}"; check $? "other-packages listing without new-devnet-accounts (wall ${WALL}s)"
for b in ws root others; do
  case $b in ws) args=--workspace ;; root) args=$ROOT_BUILD ;; others) args=$OTHERS_BUILD ;; esac
  listing "list-$b-ignored" "$args" --ignored; check $? "ignored-only listing $b (wall ${WALL}s, reuses the build)"
done
echo "wall times: default ${W_WS}s, root ${W_ROOT}s"

step "3. split check at head, both builds"
split check-head-ws "$SPLIT" /out/list-ws.txt "$WF"; check $? "head script, head workflow, default listing: exit 0"
split check-head-root "$SPLIT" /out/list-root.txt "$WF" "$ROOT_BUILD"; check $? "head script, head workflow, root listing: exit 0"
grep -E '^test-node-root(-orchard)?: [0-9]+ tests: ' "$OUT/check-head-root.txt" | cut -c1-120 | sed 's/^/  /'
summary check-head-ws | grep -qE '^listed [0-9]+ tests .*; 0 run nowhere, 0 run more than once$'; check $? "default: 0 run nowhere, 0 more than once"
summary check-head-root | grep -qE '^listed [0-9]+ tests .*; 0 run nowhere, 0 run more than once$'; check $? "root: 0 run nowhere, 0 more than once"

step "4. numeric claims (PR body) vs this run"
echo "\$ claims_pr921.py (head workspace, PR's own parser loaded as a module)"
cp "$HERE/claims_pr921.py" "$HERE/pr921-body.md" "$SCR/head/.review/"
echo "  PR body: bundled pr921-body.md sha256 $(sha256sum < "$HERE/pr921-body.md" | cut -c1-16), live API body sha256 $(python3 -I -c 'import json, sys; sys.stdout.write(json.load(sys.stdin)["body"])' <<<"$PRJ" | sha256sum | cut -c1-16) (info)"
# no -I here: -I ignores PYTHONPATH, which carries the mounted PyYAML the PR parser imports
box none python3 .review/claims_pr921.py --ws /out/list-ws.txt --root /out/list-root.txt --others /out/list-others.txt \
  --ws-ignored /out/list-ws-ignored.txt --root-ignored /out/list-root-ignored.txt --others-ignored /out/list-others-ignored.txt \
  --others-noroot /out/list-others-noroot.txt --others-build "$OTHERS_BUILD" --root-build "$ROOT_BUILD" \
  --base-workflow .review/base-rust-ci.yml --pr-body .review/pr921-body.md --extra-workflow .github/workflows/release-build.yml \
  --workflow "$WF" > "$OUT/claims.txt" 2>&1
check $? "claims_pr921.py exit 0"
sed 's/^/  /' "$OUT/claims.txt"
claim() { sed -nE "s/^CLAIM $1 ([0-9]+).*/\1/p" "$OUT/claims.txt"; }
root_job=$(grep -E '^test-node-root: [0-9]+ tests: ' "$OUT/check-head-root.txt" | awk '{s += $2} END {print s + 0}')
orch_job=$(grep -E '^test-node-root-orchard: [0-9]+ tests: ' "$OUT/check-head-root.txt" | awk '{s += $2} END {print s + 0}')
listed_root=$(summary check-head-root | awk '{print $2}'); listed_ws=$(summary check-head-ws | awk '{print $2}')
printf '  %-66s %-8s %s\n' "claim" "PR body" "this run" \
  "test-node-root runs" 1826 "$root_job" \
  "test-node-root-orchard runs" 89 "$orch_job" \
  "root build: tests listed" 1915 "$listed_root" \
  "root build, base workflow: tests run nowhere" 1832 "$(claim root_nowhere_before)" \
  "  of them absent from the default build (\"exist only in it\")" 178 "$(claim root_only_nowhere_before)" \
  "default build: tests listed (PR: listing at cc965154e)" 3264 "$listed_ws" \
  "other packages: root-only tests no base command ran in that build" 16 "$(claim others_root_only_nowhere_before)" \
  "other packages, head workflow: tests run nowhere" "-" "$(claim others_nowhere_after)" \
  "#[ignore] tests in no job" 121 "$(claim ignored_in_no_job)" \
  "  with a reason" 120 "$(claim ignored_with_reason)" \
  "  without a reason" 1 "$(claim ignored_without_reason)"
[ "$root_job" = 1826 ] && [ "$orch_job" = 89 ] && [ "$listed_root" = 1915 ]; check $? "job counts 1826 / 89 and root listing 1915 reproduce"
[ "$(claim root_nowhere_before)" = 1832 ]; check $? "1832 of 1915 root-build tests ran nowhere under the base workflow (reproduces)"
[ "$(claim others_nowhere_after)" = 0 ]; check $? "other packages: 0 tests run nowhere in their root build under the head workflow"
[ "$(claim pr_list_names)" -gt 0 ]; check $? "the PR body's ignored list parses ($(claim pr_list_names) test names; its heading says 121)"
[ "$(claim ignored_ambiguous)" = 0 ]; check $? "every #[ignore] test in no job resolves to one attribute (0 ambiguous)"
[ "$(claim ignored_without_reason)" = 1 ] && grep -q '^  no-reason: crates/node/tests/validator_loop_crash_restart_recovery.rs validator_loop_crash_restart_extended_soak$' "$OUT/claims.txt"
check $? "exactly 1 #[ignore] test in no job lacks a reason: validator_loop_crash_restart_extended_soak (reproduces)"
for c in "178 root_only_nowhere_before" "16 others_root_only_nowhere_before" "121 ignored_in_no_job" "120 ignored_with_reason" "121 pr_list_names" "0 list_diff"; do
  read -r want name <<<"$c"
  if [ "$(claim "$name")" = "$want" ]; then echo "  SAME $name: PR $want, this run $want"; else echo "  DIFF $name: PR $want, this run $(claim "$name") (exact list above)"; fi
done
echo "  default listing size: PR body 3,264 at cc965154e; this run $listed_ws at head (reported, not a pass/fail claim)"

step "5. red-green: base/head script x base/head workflow"
split rg-headscript-baseworkflow-root "$SPLIT" /out/list-root.txt .review/base-rust-ci.yml "$ROOT_BUILD"; rc=$?
[ "$rc" -eq 1 ]; check $? "RED  head script + base workflow, root listing: exit 1 ($(summary rg-headscript-baseworkflow-root | cut -d';' -f2))"
[ "$(summary rg-headscript-baseworkflow-root | sed -nE 's/.*; ([0-9]+) run nowhere.*/\1/p')" = "$(claim root_nowhere_before)" ]
check $? "the PR's script and claims_pr921.py agree on the base-workflow run-nowhere count ($(claim root_nowhere_before))"
split rg-headscript-baseworkflow-ws "$SPLIT" /out/list-ws.txt .review/base-rust-ci.yml; rc=$?
echo "  (default build at base workflow: rc=$rc, reported for completeness)"
split rg-basescript-headworkflow-ws .review/base-check /out/list-ws.txt "$WF"; rc=$?
grep -E '^[a-z-]+: ' "$OUT/rg-basescript-headworkflow-ws.txt" | cut -c1-160 | sed 's/^/  | /'
[ "$rc" -eq 1 ] && grep -q '^test-node-root-orchard: postfiat-storage loses features ' "$OUT/rg-basescript-headworkflow-ws.txt"
check $? "RED  base script + head workflow, default listing: exit 1 on test-node-root-orchard's new other-packages command (the old script has no 'another build' rule, so script and workflow must land together)"
echo "  base script has no --build option, so it cannot read the root listing at all:"
box none python3 .review/base-check --listing /out/list-root.txt --workflow "$WF" --build "$ROOT_BUILD" > "$OUT/rg-basescript-root.txt" 2>&1; rc=$?
sed 's/^/  | /' "$OUT/rg-basescript-root.txt" | tail -2
[ "$rc" -eq 2 ] && grep -q 'unrecognized arguments: --build' "$OUT/rg-basescript-root.txt"; check $? "base script rejects --build (argparse exit 2)"

step "6. workflow mutants (head script must fail each; base script shown beside it)"
python3 -I "$HERE/mutants_pr921.py" "$SCR/head/$WF" "$SCR/head/.review/mut" | tee "$OUT/mutants.diff"
check "${PIPESTATUS[0]}" "four mutants written, each anchor matched exactly once"
mut() { # <mutant> <listing> <build or ''> <expected head-check line regex>
  local lbl rc
  lbl="mut-$1-$(basename "$2" .txt)"
  split "$lbl" "$SPLIT" "$2" ".review/mut/$1.yml" "$3"; rc=$?
  echo "  --- head-check failure output ($lbl):"; tail -n 4 "$OUT/$lbl.txt" | cut -c1-200 | sed 's/^/  | /'
  [ "$rc" -eq 1 ] && grep -qE "$4" "$OUT/$lbl.txt"; check $? "$1 killed: head check exit 1 with /$4/"
}
mut M1 /out/list-root.txt "$ROOT_BUILD" '^  run nowhere: tests::fastpay_account_epoch::owned_deposit_settlement_window_boundary '
mut M2 /out/list-root.txt "$ROOT_BUILD" '^  run more than once: tests::fastpay_account_epoch::owned_deposit_settlement_window_boundary '
mut M3 /out/list-ws.txt "" '^  run nowhere: storage_migration::storage_migration_tests::missing_manifest_keeps_its_reason '
split mut-M3-root-still-green "$SPLIT" /out/list-root.txt .review/mut/M3.yml "$ROOT_BUILD"
check $? "M3 control: the root listing still passes (the root job runs the test), so only the default-build check catches M3"
mut M4 /out/list-root.txt "$ROOT_BUILD" '^listed [0-9]+ tests .*; 2 run nowhere, 0 run more than once$'
grep -cE '^  run nowhere: transport_batch_payload_tests::' "$OUT/mut-M4-list-root.txt" | grep -qx 2
check $? "M4: the two transport timing tests run nowhere in the root build"
echo "  base script on the same mutants (default listing):"
for m in M1 M2 M3 M4; do
  box none python3 .review/base-check --listing /out/list-ws.txt --workflow ".review/mut/$m.yml" > "$OUT/base-$m.txt" 2>&1
  echo "  base script $m: rc=$? $(tail -n 1 "$OUT/base-$m.txt" | cut -c1-140)"
done

step "7. test-node-root: targeted local reproduction (debug root build)"
nl -ba "$SCR/head/crates/node/src/tests/fastpay_account_epoch.rs" | sed -n '145,158p;317,327p'
echo "\$ cargo test --locked --offline $ROOT_BUILD --lib -- --exact $OVERFLOW"
# shellcheck disable=SC2086
box none cargo test --locked --offline $ROOT_BUILD --lib -- --exact "$OVERFLOW" > "$SCR/repro.raw" 2>&1; rc=$?
red < "$SCR/repro.raw" > "$OUT/repro-default-stack.txt"
grep -E "^thread '.*' \([0-9]+\) has overflowed its stack|stack overflow|^test result|^error" "$OUT/repro-default-stack.txt" | sed 's/^/  | /'
[ "$rc" -ne 0 ] && grep -qE "^thread '$OVERFLOW' \([0-9]+\) has overflowed its stack$" "$OUT/repro-default-stack.txt"
check $? "default 2 MiB test thread: $OVERFLOW overflows its stack (rc=$rc), as in CI job 162074228228"
echo "\$ RUST_MIN_STACK=1073741824 cargo test --locked --offline $ROOT_BUILD --lib -- --exact $OVERFLOW"
BOX_ENV=(-e RUST_MIN_STACK=1073741824)
# shellcheck disable=SC2086
box none cargo test --locked --offline $ROOT_BUILD --lib -- --exact "$OVERFLOW" > "$SCR/repro2.raw" 2>&1; rc=$?
BOX_ENV=()
red < "$SCR/repro2.raw" > "$OUT/repro-1gib-stack.txt"
grep -E "^test $OVERFLOW|has overflowed|^test result" "$OUT/repro-1gib-stack.txt" | sed 's/^/  | /'
[ "$rc" -eq 0 ] && grep -q '^test result: ok. 1 passed; 0 failed' "$OUT/repro-1gib-stack.txt"
check $? "same test with a 1 GiB thread stack (the size on_large_stack uses): 1 passed (rc=$rc)"

step "8. red-check triage (offline, exported CI job logs)"
bash "$HERE/triage.sh" > "$OUT/triage.txt" 2>&1; rc=$?
grep -E '^CHECK|^RESULT' "$OUT/triage.txt" | sed 's/^/  /'
check $rc "triage.sh RESULT fails=0"

step "9. outputs"
(cd "$OUT" && sha256sum -- *.txt *.diff) | sed 's/^/  /'
echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
