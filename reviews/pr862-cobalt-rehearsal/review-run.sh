#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #862 ("Cobalt authority 4/4: rehearse handover, membership
# and policy offline", goodalexander): pins, diff scope, git merge-tree onto main, the reproduction recipe in
# scripts/cobalt-authority-loopback step by step (baseline + fixture, candidate lib test, focused ignored Cobalt tests,
# patched candidate binary, six-member loopback rehearsal), six negative controls, the PR-claim -> script line map,
# and the live postfiatd server_state before and after.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir on an exec-capable path with ~20 GB free
#   <out dir>             new or empty dir; receives the per-step logs, report.json and verified-*.json
# Env: MODE=full (default) or MODE=focused (pins, builds up to the focused test only; used by fresh-clone.sh)
#      MODE=preflight (live state, pins/merge-tree, claim lines; no build, no rehearsal: a dry check of the recorder)
#      LIVE=<container> live postfiatd container whose server_state is logged (default postfiatd; not used by MODE=focused)
#      CPUS=<n> container CPU limit (default 4; the rehearsal failed round 1 at 2, see README)
# Network: git fetch / ls-remote of the public repo, one unauthenticated GitHub API read of the PR, and crates.io in
# ONE throwaway container phase (cargo fetch); every build, test and rehearsal container runs with --network none
# on 127.0.0.1 only, with disposable keys and data under the scratch dir. The live node is only read.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N = failed CHECK lines); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=9fb62a61a0f96e5d28bc6e58359d238a1f97ff3a   # PR head reviewed
BASE=c219dc4954f068c711ba6b43addea5f846365173   # PR base (#860, branch of the Cobalt stack)
MB=85c307b1784b60bd532f203ed9c4a4119484ce99     # merge base with main = the recipe's baseline commit
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # main when the review was requested
PR=862
API=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR
IMG=rust:1.95.0-bookworm
MEM=5500m
MODE=${MODE:-full} LIVE=${LIVE:-postfiatd} CPUS=${CPUS:-4}
S=scripts/cobalt-authority-loopback
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
case $MODE in full|focused|preflight) ;; *) echo "MODE must be full, focused or preflight" >&2; exit 2 ;; esac
for tool in git python3 curl grep sed sort awk sha256sum docker tar find; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 20 ] || { echo "need >= 20 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }
if [ "$MODE" != focused ]; then
  docker inspect -f '{{.State.Running}}' "$LIVE" 2>/dev/null | grep -qx true || { echo "live container $LIVE not running" >&2; exit 2; }
fi
T=$SCR/tmp

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s|$SCR|<scratch>|g; s|$OUT|<out>|g; s|$HERE|<bundle>|g; s|$REPO|<l1v2>|g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <network> <phase> [env...]: throwaway container as this user, scratch at the same path
  docker run --rm --network "$1" --memory "$MEM" --memory-swap "$MEM" --cpus "$CPUS" --user "$(id -u):$(id -g)" \
    "${@:3}" -v "$SCR:$SCR" -v "$HERE:/b:ro" -w "$SCR" "$IMG" bash /b/inner.sh "$SCR" "$2"
}
st() { grep -oE "^STEP $2 rc=[0-9]+" "$1" | tail -1 | sed 's/.*rc=//'; }
live() { # <label>: server_state of the live node, only non-identifying fields
  docker exec "$LIVE" postfiatd --conf /etc/postfiatd/postfiatd.cfg server_state 2>/dev/null | python3 -I -c 'import json, sys
s = json.load(sys.stdin)["result"]["state"]
print("LIVE %s server_state=%s build_version=%s validated_seq=%s peers=%s" % (sys.argv[1], s.get("server_state"),
      s.get("build_version"), s.get("validated_ledger", {}).get("seq"), s.get("peers")))' "$1"
}
phase() { # <network> <phase> <log> [env...]: run one inner.sh phase; the out-dir log is the redacted copy, printed
  box "$1" "$2" "${@:4}" > "$SCR/raw-${3##*/}" 2>&1
  red < "$SCR/raw-${3##*/}" > "$3"
  cat "$3"
}

echo "pr862 cobalt rehearsal review run - $(date -u +%FT%TZ) - MODE=$MODE CPUS=$CPUS"
echo "head $HEAD"
echo "base $BASE"
echo "merge-base/baseline $MB"
echo "main $MAIN"
echo "bundle files: $(cd "$HERE" && sha256sum review-run.sh inner.sh | awk '{printf "%s=%s ", $2, substr($1, 1, 16)}')"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"
T0=$SECONDS
if [ "$MODE" != focused ]; then
  live start | tee "$SCR/live-start.txt"
  grep -q ' server_state=full ' "$SCR/live-start.txt"; check $? "live postfiatd server_state full at start"
fi

step "1. pins, diff scope, merge-tree onto main"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" "$MB" "$MAIN" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
for c in "$HEAD" "$BASE" "$MB" "$MAIN"; do git -C "$REPO" cat-file -e "$c^{commit}"; check $? "commit $c present"; done
LS=$(git -C "$REPO" ls-remote origin "refs/pull/$PR/head" refs/heads/main)
while read -r line; do echo "ls-remote $line"; done <<<"$LS"
grep -q "^$HEAD	refs/pull/$PR/head$" <<<"$LS"; check $? "PR #$PR head is still $HEAD"
grep -q "^$MAIN	refs/heads/main$" <<<"$LS" || echo "note: main has moved past $MAIN; the merge-tree below uses the pinned $MAIN"
curl -fsS --retry 3 "$API" > "$SCR/api.json"
python3 -I -c 'import json, sys
p = json.load(open(sys.argv[1]))
print("api state=%s merged=%s head=%s base_ref=%s base_sha=%s author=%s changed_files=%s additions=%s deletions=%s mergeable=%s" % (
      p["state"], p["merged"], p["head"]["sha"], p["base"]["ref"], p["base"]["sha"], p["user"]["login"],
      p["changed_files"], p["additions"], p["deletions"], p["mergeable"]))' "$SCR/api.json" | tee "$SCR/api.txt"
grep -q "^api state=open merged=False head=$HEAD " "$SCR/api.txt"; check $? "API: PR open, unmerged, head $HEAD"
[ "$(git -C "$REPO" rev-parse "$HEAD^")" = "$BASE" ]; check $? "head's parent = base $BASE (one commit)"
[ "$(git -C "$REPO" merge-base "$HEAD" "$MAIN")" = "$MB" ]; check $? "merge-base(head, main) = $MB (the recipe's baseline)"
git -C "$REPO" diff --stat "$BASE" "$HEAD" | sed 's/^/diffstat /'
[ "$(git -C "$REPO" diff --name-only "$BASE" "$HEAD" | tr '\n' ' ')" = "crates/node/src/cobalt_authority.rs crates/node/src/cobalt_profile_tests.rs docs/plans/active/cobalt-authority-v1.md $S " ]
check $? "exactly 4 files changed vs base: cobalt_authority.rs, cobalt_profile_tests.rs, the plan doc, $S (new)"
git clone -q --bare "$REPO" "$SCR/mt.git" 2>&1 | red
echo "\$ git merge-tree --write-tree --name-only $MAIN $HEAD   (git $(docker run --rm --network none "$IMG" git --version | awk '{print $3}') in $IMG)"
docker run --rm --network none --user "$(id -u):$(id -g)" -v "$SCR/mt.git:/r" "$IMG" \
  git -c safe.directory='*' -C /r merge-tree --write-tree --name-only "$MAIN" "$HEAD" > "$SCR/mt.txt" 2>&1
MRC=$?; red < "$SCR/mt.txt" | sed 's/^/merge-tree /'
echo "merge-tree rc=$MRC (0 = clean, 1 = conflicts)"
[ "$MRC" -le 1 ]; check $? "merge-tree onto main $MAIN ran (rc 0 or 1)"
echo "MERGE_TREE main=$MAIN head=$HEAD result=$([ $MRC = 0 ] && echo clean || echo conflicts) conflicted_files=$(sed -n '2,/^$/p' "$SCR/mt.txt" | grep -v '^$' | tr '\n' ' ')"
git -C "$REPO" log --oneline "$MB..$HEAD" | sed 's/^/stack commit (merge-base..head) /'
R16=804fdb674699c5e39db2355158d9ca9dfe2c9676   # main commit (#883, R16 release) that added main's own copies
for f in "$S" crates/node/src/cobalt_authority.rs crates/node/src/cobalt_profile_tests.rs; do
  echo "lines $f: head $(git -C "$REPO" show "$HEAD:$f" | wc -l), main $(git -C "$REPO" show "$MAIN:$f" 2>/dev/null | wc -l), first main commit $(git -C "$REPO" log --format=%h --diff-filter=A "$MAIN" -- "$f" | tail -1)"
done
[ -z "$(git -C "$REPO" ls-tree "$MB" -- "$S")" ] && [ -n "$(git -C "$REPO" ls-tree "$R16" -- "$S")" ] && git -C "$REPO" merge-base --is-ancestor "$R16" "$MAIN"
check $? "$S is absent at the merge base and main already has its own copy since $R16 (an ancestor of main)"

if [ "$MODE" != preflight ]; then
step "2. trees exactly as the recipe makes them (git archive), cargo fetch (the only networked phase)"
mkdir -p "$T/base" "$T/candidate"
git -C "$REPO" archive "$MB" | tar -x -C "$T/base"
git -C "$REPO" archive "$HEAD" | tar -x -C "$T/candidate"
echo "candidate $S sha256 $(sha256sum "$T/candidate/$S" | cut -c1-64)"
cmp -s "$T/candidate/$S" <(git -C "$REPO" show "$HEAD:$S"); check $? "candidate tree carries the head's $S"
phase bridge fetch "$OUT/00-fetch.log"
[ "$(grep -c '^fetch .* rc=0$' "$OUT/00-fetch.log")" = 2 ]; check $? "cargo fetch --locked rc=0 for base and candidate"

step "3. baseline bin + validator_profile_network fixture (recipe L16-19)"
phase none base "$OUT/01-base.log"
[ "$(st "$OUT/01-base.log" base)" = 0 ] && [ -x "$T/baseline" ] && [ -f "$T/fixture/genesis.json" ]
check $? "baseline built, fixture written (genesis.json present)"

step "4. candidate lib test executable (recipe L20-22)"
if [ "$MODE" = full ]; then
  echo "# 4a. recipe as written: shared CARGO_TARGET_DIR, git-archive mtimes (finding F1)"
  phase none cand-lib "$OUT/02a-cand-lib-as-written.log"
  echo "F1_OBSERVED as_written_rc=$(st "$OUT/02a-cand-lib-as-written.log" cand-lib) reused_candidate_crates=$(grep -c '^FRESH_REUSED ' "$OUT/02a-cand-lib-as-written.log") compile_errors=$(grep -cE '^error(\[E[0-9]+\])?: ' "$OUT/02a-cand-lib-as-written.log")"
fi
echo "# 4b. STALE_FIX=1: candidate tree touched first"
phase none cand-lib "$OUT/02b-cand-lib.log" -e STALE_FIX=1
[ "$(st "$OUT/02b-cand-lib.log" cand-lib)" = 0 ] && grep -qx 'lib test executables: 1' "$OUT/02b-cand-lib.log" \
  && grep -qx 'candidate workspace crates reused as fresh: 0' "$OUT/02b-cand-lib.log"
check $? "STALE_FIX=1: candidate lib test built, 1 executable, 0 candidate crates reused"

step "5. focused ignored Cobalt tests (recipe L23)"
phase none focused "$OUT/03-focused.log"
[ "$(st "$OUT/03-focused.log" focused)" = 0 ] && grep -qE '^test result: ok\. 4 passed; 0 failed' "$OUT/03-focused.log"
check $? "focused: 4 passed, 0 failed ($(grep -E '^test result: ' "$OUT/03-focused.log" | sed 's/; finished in .*//'))"
grep -E '^test .* \.\.\. (ok|FAILED|ignored)$' "$OUT/03-focused.log" | sed 's/^/focused /'

if [ "$MODE" = focused ]; then
  echo; echo "MODE=focused: stopping after the focused test, wall $((SECONDS - T0))s"
  echo; echo "RESULT fails=$fails"; [ "$fails" -eq 0 ]; exit
fi

step "6. topology, genesis hash, RELEASE/genesis sed, patched candidate binary (recipe L24-28)"
phase none patch-bin "$OUT/04-patch-bin.log"
[ "$(st "$OUT/04-patch-bin.log" patch-bin)" = 0 ] && grep -qx 'changed lines: 2' "$OUT/04-patch-bin.log"
check $? "patched candidate built; the recipe's sed changed exactly 2 lines"

step "7. six-member loopback rehearsal (recipe L29); retried only for the F3 store-lock race, max 3 attempts"
pass=0
for a in 1 2 3; do
  L=$OUT/05-rehearsal-$a.log
  phase none rehearsal "$L"
  rc=$(st "$L" rehearsal)
  if [ "$rc" = 0 ] && grep -qx 'all stored prefixes verified after shutdown' "$L"; then pass=$a; break; fi
  if grep -q 'Database already open' "$L"; then echo "ATTEMPT $a: F3 store-lock race (prepare_loopback_batch opened a running node's store), retrying"
  else echo "ATTEMPT $a: failed for a reason other than F3, not retried"; break; fi
done
echo "REHEARSAL attempts=$a passed_attempt=${pass:-0}"
[ "$pass" -gt 0 ]; check $? "rehearsal passed (attempt $pass of max 3)"
L=$OUT/05-rehearsal-$a.log
[ "$(grep -cE '^round [1-6] (transparent|governance) [0-5]$' "$L")" = 6 ]; check $? "6 round lines (round h kind proposer)"
grep -qx 'peer 5 caught up from genesis across H' "$L"; check $? "peer 5 catch-up line present"
mkdir -p "$OUT/run"
cp "$SCR"/out/report.json "$SCR"/out/verified-*.json "$OUT/run/" 2>/dev/null
python3 -I -c 'import json, sys, glob, os
d = sys.argv[1]; r = json.load(open(os.path.join(d, "report.json")))
assert len(r) == 6 and all(x["verified"] for x in r) and [x["block_count"] for x in r] == list(range(1, 7)), "report"
for i in range(6):
    v = json.load(open(os.path.join(d, "verified-%d.json" % i)))
    a = v["authority"]; s = v["state"]
    print("VERIFIED node-%d state.verified=%s authority.verified=%s mode=%s registry_updates=%s amendments=%s active=%s" % (
          i, s["verified"], a["verified"], a["authority_mode"], a["validator_registry_update_count"], a["amendment_count"],
          ",".join(a["active_validators"])))
print("REPORT heights=%s tips=%s" % (len(r), " ".join(x["tip_hash"][:12] for x in r)))' "$OUT/run"
check $? "report.json has 6 verified records (block_count 1..6) and verified-0..5.json parse"

step "8. negative controls (each once; verdict from the mutated run; one re-run only if the F3 race hit it)"
for c in C1 C2 C3 C4 C5 C6; do
  L=$OUT/06-control-$c.log
  phase none "$c" "$L"
  if grep -qE "^CONTROL $c .* verdict=INVALID_F3 " "$L"; then   # the F3 race, not the mutation: one re-run, both kept
    mv "$L" "${L%.log}-invalid-f3.log"; echo "control $c hit the F3 store-lock race; re-running once"; phase none "$c" "$L"
  fi
  grep -qE "^CONTROL $c rc=[0-9]+ verdict=(KILLED|SURVIVED) " "$L"; check $? "control $c ran to a verdict"
done
grep -h '^CONTROL ' "$OUT"/06-control-C*.log | sed 's/^/SUMMARY /'
fi

step "9. PR claims -> pinned head lines"
cite() { # <file> <line> <fixed string expected on that line> <label>
  git -C "$REPO" show "$HEAD:$1" | sed -n "${2}p" | grep -qF -- "$3"; check $? "$4: $1:$2 contains '$3'"
}
cite crates/node/src/cobalt_authority.rs 9 "const RELEASE: Option<u64> = None;" "release height stays unset"
cite "$S" 60 'dirs = [run_dir / f"node-{i}" for i in range(6)]' "six members"
cite "$S" 183 "start(i, baseline if i == 0 else binary)" "mixes baseline (node 0) and candidate processes"
cite "$S" 189 "start(0)" "node 0 restarts on the candidate at height 2 (before the test height)"
cite "$S" 221 "assert report(0, baseline) == report(0) == root" "baseline and candidate verify the same height-1 store"
cite "$S" 192 "start(5)" "peer 5 starts from genesis at height 3"
cite "$S" 195 "assert report(5) == records[-1]" "catch-up compared with the finalized height-2 record"
cite crates/node/src/cobalt_profile_tests.rs 651 "2 => handover(" "handover at height 2"
cite crates/node/src/cobalt_profile_tests.rs 652 '"rotate_key", "validator-0"' "rotation at height 3"
cite "$S" 199 'install(0, "new", "validator_keys.json")' "node 0 switches to its rotated key at height 4"
cite crates/node/src/cobalt_profile_tests.rs 653 '"remove", "validator-5"' "removal at height 4"
cite crates/node/src/cobalt_profile_tests.rs 654 '"admit", "validator-6"' "admission at height 5"
cite crates/node/src/cobalt_profile_tests.rs 655 "6 => {" "policy block (3 amendments) at height 6"
cite "$S" 217 'assert len({(v["state_root"], v["block_tip_hash"]) for v in tips}) == 1' "compares finalized tips"
cite "$S" 244 "list(pool.map(check_store, range(6)))" "verifies every retained store after shutdown"
cite "$S" 236 'assert authority["validator_registry_update_count"] == (2 if i == 5 else 3)' "registry-count rule"
cite crates/node/src/cobalt_authority.rs 796 "// No payout, refund or burn is executed by this fixture." "no settlement executed by the bridge signature cases"

step "10. live node after the run"
live end | tee "$SCR/live-end.txt"
grep -q ' server_state=full ' "$SCR/live-end.txt"; check $? "live postfiatd server_state full at end"
echo "WALL total=$((SECONDS - T0))s"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
