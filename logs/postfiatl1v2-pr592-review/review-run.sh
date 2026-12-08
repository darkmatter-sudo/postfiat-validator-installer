#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #592 (testnet-validator-doctor reads node_id
# from a pftmac1-tagged node_state.json, fixes #588, head 6f52015) against base 7cccb4c. Python only.
#   1. anonymous clone; head and base pinned; PR state read anonymously; two-file diff;
#      read-only docker inspect of the live validator/sentry containers (Id, StartedAt, RestartCount)
#   2. the PR's test file: GREEN at head, RED on base + only that test file (base assertion quoted)
#   3. full python/tests suite at head and at base (hash-locked requirements-test.txt), counts
#      and the failure list of each, compared
#   4. code under test, line-numbered at the pins: doctor fallback (base/head), the storage crate's
#      split_mac_trailer + from_hex, cobalt.py read_node_json
#   5. head-built debug postfiat-node (empty target dir) -> throwaway 1-validator devnet (e2e.sh,
#      --network none): status forced to fail; doctor base vs head (doctor_e2e.py EXPECT table)
#   6. edgecases.py: predeclared EXPECT table, 18 node_state.json bodies (one = the devnet's real
#      file from step 5) x 4 readers
#   7. cleanup; live containers re-read and compared (no exec, stop or restart of either)
# Test containers: pft-l1v2-py:592 = Dockerfile.py-git (python:3.12-slim + git), built/reused here.
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
export TZ=UTC
HEAD_SHA=6f52015f25ba401f48a286cf32f5910362614a84
BASE_SHA=7cccb4cc23ec222129bb63258c6141e85f767807
DOC=scripts/testnet-validator-doctor
TEST=python/tests/test_validator_doctor_node_state.py
IMG=pft-l1v2-py:592
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr592rec.XXXXXX"); chmod 755 "$WORK"
TH=pr592-rec-head-$(date -u +%Y%m%dT%H%M%SZ)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
live() {
  echo "# live node containers ($1): read-only docker inspect"
  x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null
}
# python test container: --network none, uid with a passwd entry (getpwuid), --init reaps zombies
PY=(docker run --rm --init --network none --cpus 2 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)"
    -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -e PYTHONPATH=python:/deps
    -v "$WORK/passwd:/etc/passwd:ro" -v "$WORK/group:/etc/group:ro"
    -v "$WORK:$WORK:ro" -v "$WORK/deps:/deps:ro")
numbered() { # numbered <rev> <path> <from> <to>: lines of a file at a pinned commit, with line numbers
  echo "\$ git show ${1:0:7}:$2 | grep -n '' | sed -n '$3,$4p'"
  git -C "$WORK/src" show "$1:$2" | grep -n '' | sed -n "$3,$4p"; }

echo "# task_0a4d PR #592 review run start $(date -u +%FT%TZ)"
for f in review-run.sh e2e.sh doctor_e2e.py edgecases.py l1v2-cargo.sh Dockerfile.py-git; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
x docker build -q -t "$IMG" -f "$HERE/Dockerfile.py-git" "$HERE"
x docker image inspect -f '{{.Id}}' "$IMG" python:3.12-slim rust:1.95.0-bookworm
x docker run --rm "$IMG" sh -c 'python3 --version; git --version'
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)
echo "# pinned before: postfiatd $L1"
echo "# pinned before: postfiatd-sentry $L2"

echo "## 1. anonymous clone, pins, PR state, diff"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/592/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = base $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/592 > "$WORK/pr.json"
echo "# anonymous api.github.com/repos/postfiatorg/postfiatl1v2/pulls/592:"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("PR", d["number"], "state="+d["state"], "merged="+str(d["merged"]), "head="+d["head"]["sha"], "base_ref="+d["base"]["ref"], "updated="+d["updated_at"])' "$WORK/pr.json"
check "PR #592 open, not merged, head unchanged" python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"] == "open" and not d["merged"] and d["head"]["sha"] == sys.argv[2]))' "$WORK/pr.json" "$HEAD_SHA"
x git -C "$WORK/src" log -1 --date=iso-strict-local --format='%H %cd %s' "$HEAD_SHA"
x git -C "$WORK/src" log -1 --format='%H %s' origin/main
echo "\$ git diff --name-status $BASE_SHA $HEAD_SHA"
git -C "$WORK/src" diff --name-status "$BASE_SHA" "$HEAD_SHA" | tee "$WORK/changed.txt"
check "changed files = A $TEST, M $DOC" [ "$(cat "$WORK/changed.txt")" = "$(printf 'A\t%s\nM\t%s' "$TEST" "$DOC")" ]
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
check "no Rust/Cargo file changed (base and head build the same node)" git -C "$WORK/src" diff --quiet "$BASE_SHA" "$HEAD_SHA" -- crates Cargo.toml Cargo.lock
x git -C "$WORK/src" diff "$BASE_SHA" "$HEAD_SHA" -- "$DOC"
echo "# $DOC changed on main since base (if any):"
x git -C "$WORK/src" diff --stat "$BASE_SHA" origin/main -- "$DOC"
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/red" "$BASE_SHA"
echo "# RED tree = base $BASE_SHA + only the PR's test file copied from head"
x cp "$WORK/head/$TEST" "$WORK/red/$TEST"
x git -C "$WORK/red" status --short
x git -C "$WORK/red" hash-object "$TEST"
x git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST"
check "RED test file blob = head blob" [ "$(git -C "$WORK/red" hash-object "$TEST")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST")" ]
check "RED tree differs from base only by $TEST" [ "$(git -C "$WORK/red" status --short)" = "?? $TEST" ]

echo "## 2. the PR's test file: GREEN at head, RED on base + test file"
docker run --rm "$IMG" cat /etc/passwd > "$WORK/passwd"; echo "review:x:$(id -u):$(id -g):review:/tmp:/bin/sh" >> "$WORK/passwd"
docker run --rm "$IMG" cat /etc/group > "$WORK/group"; echo "review:x:$(id -g):" >> "$WORK/group"
mkdir -p "$WORK/deps" "$WORK/out"; chmod 777 "$WORK/out"
check "requirements-test.txt identical at base and head" cmp -s "$WORK/head/requirements-test.txt" "$WORK/base/requirements-test.txt"
x docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$WORK/head:/src:ro" -v "$WORK/deps:/deps" -w /src "$IMG" \
  python3 -m pip install -q --no-cache-dir --disable-pip-version-check --require-hashes --target /deps -r requirements-test.txt
for t in head red; do
  echo "\$ [$t] python3 -m pytest -q -rA -p no:cacheprovider $TEST"
  "${PY[@]}" -w "$WORK/$t" "$IMG" timeout -k 10 300 python3 -m pytest -q -rA -p no:cacheprovider "$TEST" > "$WORK/pt-$t.txt" 2>&1; rc=$?
  sed "s|$WORK|\$W|g" "$WORK/pt-$t.txt"; echo "# exit=$rc"; echo "$rc" > "$WORK/pt-$t.rc"
done
green_ok() { [ "$(cat "$WORK/pt-head.rc")" = 0 ] && grep -qP '^2 passed in ' "$WORK/pt-head.txt"; }
check "GREEN: exit 0, 2 passed" green_ok
red_ok() { [ "$(cat "$WORK/pt-red.rc")" = 1 ] && grep -qP '^1 failed, 1 passed in ' "$WORK/pt-red.txt" \
  && grep -qx "FAILED $TEST::NodeStateFallbackTest::test_tagged_node_state_gives_the_node_id_when_status_fails" "$WORK/pt-red.txt" \
  && grep -qx "E       AssertionError: None != 'validator-3'" "$WORK/pt-red.txt" \
  && grep -qx "PASSED $TEST::NodeStateFallbackTest::test_untagged_node_state_still_gives_the_node_id" "$WORK/pt-red.txt"; }
check "RED: exit 1; tagged test fails with AssertionError: None != 'validator-3', untagged test passes" red_ok
echo "# base assertion (RED):"
grep -n -E "^>|^E  |test_validator_doctor_node_state.py:[0-9]+: AssertionError" "$WORK/pt-red.txt"

echo "## 3. full python/tests suite at head and at base"
for t in head base; do
  echo "\$ [$t] python3 -m pytest -q -rf -p no:cacheprovider python/tests"
  t0=$(date +%s)
  "${PY[@]}" -v "$WORK/out:/out" -w "$WORK/$t" "$IMG" timeout -k 10 2400 python3 -m pytest -q -rf -p no:cacheprovider --junitxml="/out/junit-$t.xml" python/tests > "$WORK/suite-$t.txt" 2>&1; rc=$?
  echo "# exit=$rc seconds=$(( $(date +%s) - t0 ))"
  grep -E '^FAILED ' "$WORK/suite-$t.txt" | sed 's/ - .*//' | sort > "$WORK/failed-$t.txt"
  echo "# $t failures from junit-$t.xml (test :: first line of the failure message):"
  python3 -I -c 'import sys, xml.etree.ElementTree as E
for c in E.parse(sys.argv[1]).iter("testcase"):
    for f in list(c.findall("failure")) + list(c.findall("error")):
        print("FAILURE", c.get("classname") + "::" + c.get("name"), "::", (f.get("message") or "").splitlines()[0][:150])' "$WORK/out/junit-$t.xml" | tee "$WORK/reasons-$t.txt"
  tail -n 1 "$WORK/suite-$t.txt"
done
counts() { tail -n 1 "$WORK/suite-$1.txt" | grep -oP '\d+ (passed|failed|skipped)' | tr '\n' ' '; }
echo "# head: $(counts head)"; echo "# base: $(counts base)"
check "same failing tests at head and base" cmp -s "$WORK/failed-head.txt" "$WORK/failed-base.txt"
pnum() { tail -n 1 "$WORK/suite-$1.txt" | grep -oP '\d+(?= passed)'; }
check "head passed = base passed + 2 (the PR's two new tests)" [ "$(pnum head)" = "$(( $(pnum base) + 2 ))" ]
env_only() { # every failure needs a tool this container does not have: cargo (Rust build) or gh
  local f=$1 n; n=$(wc -l < "$WORK/failed-$f.txt")
  [ "$n" -gt 0 ] && [ "$n" = "$(wc -l < "$WORK/reasons-$f.txt")" ] \
  && [ "$n" = "$(grep -cE ":: (FileNotFoundError: \[Errno 2\] No such file or directory: 'cargo'|AssertionError: .*needs the GitHub CLI \(gh\))" "$WORK/reasons-$f.txt")" ]; }
check "head: every failure is a missing cargo/gh in the test container" env_only head
check "base: every failure is a missing cargo/gh in the test container" env_only base
check "the PR's test file is not among the failures" bash -c "! grep -q test_validator_doctor_node_state '$WORK/failed-head.txt'"

echo "## 4. code under test at the pins (line-numbered)"
numbered "$BASE_SHA" "$DOC" 605 610
numbered "$HEAD_SHA" "$DOC" 92 100
numbered "$HEAD_SHA" "$DOC" 616 621
numbered "$HEAD_SHA" "$DOC" 741 741
numbered "$HEAD_SHA" "$DOC" 766 767
numbered "$HEAD_SHA" crates/storage/src/lib.rs 2451 2458
numbered "$HEAD_SHA" crates/storage/src/integrity.rs 47 47
numbered "$HEAD_SHA" crates/storage/src/integrity.rs 167 187
numbered "$HEAD_SHA" python/postfiat_rpc/cobalt.py 293 308

echo "## 5. throwaway devnet with a head-built postfiat-node"
check "target dir is new" [ ! -e "$HOME/.cache/$TH" ]
x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version'
t0=$(date +%s)
echo "\$ l1v2-cargo.sh \$W/head $TH build --locked -p postfiat-node --bin postfiat-node"
"$HERE/l1v2-cargo.sh" "$WORK/head" "$TH" build --locked -p postfiat-node --bin postfiat-node 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat-node)|Downloaded |Downloading )'
rc=${PIPESTATUS[0]}; echo "# head build exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
( cd "$HOME/.cache/$TH" && sha256sum debug/postfiat-node | sed "s|^|# sha256 $TH |" )
mkdir -p "$WORK/w"; chmod 777 "$WORK/w"
echo "\$ [--network none] e2e.sh \$W/base \$W/head"
docker run --rm --init --network none --cpus 2 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -v "$WORK/passwd:/etc/passwd:ro" -v "$WORK/group:/etc/group:ro" \
  -v "$WORK:$WORK:ro" -v "$WORK/w:/w" -v "$HOME/.cache/$TH/debug:/pfbin:ro" -v "$HERE:/h:ro" "$IMG" \
  timeout -k 10 900 bash /h/e2e.sh "$WORK/base" "$WORK/head" > "$WORK/e2e.txt" 2>&1; rc=$?
sed "s|$WORK|\$W|g" "$WORK/e2e.txt"; echo "# exit=$rc"
e2e_ok() { [ "$1" = 0 ] && grep -qx '# e2e fails=0' "$WORK/e2e.txt"; }
check "e2e: exit 0, e2e fails=0" e2e_ok "$rc"
check "e2e: 6 doctor reports as declared (unexpected=0)" grep -qx 'E2E reports=6 unexpected=0' "$WORK/e2e.txt"
# shellcheck disable=SC2016  # the backticks are literal text in the node's error message
check "e2e: status on v0r failed with the integrity MAC mismatch" grep -q '^error: status failed: integrity MAC mismatch in genesis `v0r/genesis.json`' "$WORK/e2e.txt"
check "e2e: base v0r node_id None + false local_validator_not_in_active_registry" \
  bash -c "grep -A1 '^DOCTOR base v0r node_id=None ' '$WORK/e2e.txt' | grep -q \"'local_validator_not_in_active_registry'\""
check "e2e: head v0r node_id 'validator-0', no local_validator_not_in_active_registry" \
  bash -c "grep -A1 \"^DOCTOR head v0r node_id='validator-0' \" '$WORK/e2e.txt' | tail -n 1 | grep -v -q local_validator_not_in_active_registry"

echo "## 6. predeclared edge cases: base/head doctor readers vs cobalt read_node_json vs the Rust rule"
x sed -n '/^CASES = {/,/^}/p' "$HERE/edgecases.py"
echo "\$ [--network none] python3 -u /h/edgecases.py \$W/base \$W/head \$W/w/v0/node_state.json"
"${PY[@]}" -v "$HERE:/h:ro" -v "$WORK/w:/w:ro" "$IMG" timeout -k 10 300 python3 -u /h/edgecases.py "$WORK/base" "$WORK/head" /w/v0/node_state.json > "$WORK/edge.txt" 2>&1; rc=$?
sed "s|$WORK|\$W|g" "$WORK/edge.txt"; echo "# exit=$rc"
edge_ok() { [ "$1" = 0 ] && grep -qx 'EDGE cases=18 readers=4 unexpected=0' "$WORK/edge.txt"; }
check "edge cases: exit 0, 18 cases x 4 readers, unexpected=0" edge_ok "$rc"

echo "## 7. cleanup + live-node guard"
x rm -rf "$HOME/.cache/$TH"
x git -C "$WORK/src" worktree prune
rm -rf "$WORK"; echo "# removed run scratch (clone, worktrees, devnet, deps)"
live after
A1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
A2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)
echo "# pinned after: postfiatd $A1"
echo "# pinned after: postfiatd-sentry $A2"
check "postfiatd: same container id, StartedAt and RestartCount before/after" [ "$L1" = "$A1" ]
check "postfiatd-sentry: same container id, StartedAt and RestartCount before/after" [ "$L2" = "$A2" ]
echo "# task_0a4d PR #592 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
