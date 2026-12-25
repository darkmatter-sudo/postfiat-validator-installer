#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #890 (kwandoletcher, "Message readers: refuse unset
# visibility in Python and wrong cipher suites in both SDKs"): four new refusal clauses in the envelope openers
# (python/postfiat_rpc/message_protocol.py open_envelope, wallet-proxy/message-protocol.js openEnvelope), two new
# tests per SDK, a shared fixture (docs/fixtures/message-protocol/reader-labels-v1.json) and spec section 2.4.
# Scope: the two SDK openers only. No live network, no devnet, nothing pushed upstream; live postfiatd containers
# are only read (docker inspect), never exec'd. No wallets or real keys: every key comes from a fixed test seed.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; one private clone per tree is made there ($1 is never modified)
# Env: STEPS="1 2 3 4 5" (default), MUTANTS="all" (dev only: e.g. "P1 J5").
# Network: step 1 alone uses it (git ls-remote/fetch, GitHub API read, pip download of the hash-locked
# requirements-test.txt, npm ci of wallet-proxy/package-lock.json). Every test, generator and reader runs in a
# throwaway container with --network none (python:3.12-slim, node:20.20.2-bookworm = CI's 3.12 / 20.20.2).
# Trees: base = 81ce9a9f (PR base), head = 4ee4c0c1 (PR head), merge = main (ls-remote at run time) + head
#   (git merge --no-ff), cross = base + the head's two test files and fixture (new tests on base readers),
#   mut = head + one mutants.py mutant at a time (restored from git before each).
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0. One ROW line per message and
# reader, one MUTANT_RESULT line per mutant.
set -uo pipefail
export TZ=UTC LC_ALL=C

BASE=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # PR #890 base (card pin)
HEAD_=4ee4c0c1b18e2bc7612a587a7ac2f44b2bccb9fa  # PR #890 head (card pin)
UP=https://github.com/postfiatorg/postfiatl1v2.git
PYIMG=python:3.12-slim
NODEIMG=node:20.20.2-bookworm   # full image: the wallet-proxy suite calls openssl
HERE=$(cd "$(dirname "$0")" && pwd)
STEPS=${STEPS:-1 2 3 4 5}
MUTANTS=${MUTANTS:-all}
PYTESTS="python/tests/test_message_protocol.py python/tests/test_message_protocol_immutability.py"
PR_FILES="docs/fixtures/message-protocol/reader-labels-v1.json docs/specs/message-protocol-v1.md
python/postfiat_rpc/message_protocol.py python/tests/test_message_protocol.py wallet-proxy/message-protocol.js
wallet-proxy/test_message_protocol.js"

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 curl jq sha256sum grep awk sed sort join wc cmp timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
OUT=$SCR/out DEPS=$SCR/deps
mkdir -p "$OUT" "$DEPS/wheels" "$DEPS/npm"

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
want() { grep -qw "$1" <<<" $STEPS "; }
step() { echo; echo "## $*  ($(date -u +%FT%TZ))"; }
tree() { echo "$SCR/$1"; }
py_c() { # <tree> <cmd> : sh -c <cmd> in a fresh offline python container with the hash-locked test deps
  docker run --rm --network none --memory 2g --cpus 2 --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONPATH=python \
    -v "$DEPS:/deps:ro" -v "$(tree "$1"):/src:ro" -v "$HERE:/r:ro" -v "$OUT:/out:ro" -w /src "$PYIMG" sh -c \
    "python -m venv /tmp/v >/dev/null && /tmp/v/bin/pip install -q --no-index --find-links /deps/wheels \
     --require-hashes -r /deps/requirements-test.txt && $2"
}
node_c() { # <tree> <cmd...> : offline node container, tree writable (wallet-proxy tests write temp files)
  local t=$1; shift
  docker run --rm --network none --memory 2g --cpus 2 --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$(tree "$t"):/src" -v "$HERE:/r:ro" -v "$OUT:/out:ro" -w /src "$NODEIMG" nice -n 15 "$@"
}
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
clone_tree() { # <name> <commit>
  git clone -q --no-checkout "$REPO" "$(tree "$1")" &&
    { git -C "$(tree "$1")" cat-file -e "$2^{commit}" 2>/dev/null || git -C "$(tree "$1")" fetch -q "$UP" "$2" pull/890/head; } &&
    git -C "$(tree "$1")" checkout -q --detach "$2" &&
    cp -r "$DEPS/npm/node_modules" "$(tree "$1")/wallet-proxy/"
}
pytest_counts() { # <log> : "passed failed subtests_passed subtests_failed" from the pytest summary line
  local s; s=$(grep -E '^=*.* in [0-9.]+s' "$1" | tail -1)
  for k in passed failed; do grep -oE "[0-9]+ $k" <<<"${s/subtests $k/}" | head -1 | cut -d' ' -f1 | grep . || echo 0; done | paste -sd' '
}
cite() { # <commit> <file> <line> <expected substring> : print the pinned line, grade it
  local got; got=$(git -C "$(tree head)" show "$1:$2" | sed -n "$3p")
  echo "CITE ${1:0:8}:$2:$3: $got"
  grep -qF -- "$4" <<<"$got"
}

BEFORE=$(live_nodes)
echo "# pr890 review-run.sh start $(date -u +%FT%TZ)"
echo "SCRIPT_SHA256 $(sha256sum "$0" | cut -c1-64)"
for f in gen54.js read_js.js read_py.py mutants.py jsharness.py; do echo "FILE_SHA256 $f $(sha256sum "$HERE/$f" | cut -c1-64)"; done
if git -C "$HERE" rev-parse --git-dir >/dev/null 2>&1; then
  echo "REVIEW_COMMIT $(git -C "$HERE" log -1 --format='%H %cI' -- .)"
  echo "REVIEW_DIRTY $(git -C "$HERE" status --porcelain -- . | grep -vc '^?? logs/')"
fi
echo "LIVE_BEFORE $BEFORE" | tr '\n' ' '; echo

if want 1; then
  step "1 pins, scope, mergeability, dependencies (network)"
  LS=$(git ls-remote "$UP" refs/heads/main refs/pull/890/head); echo "$LS" | sed 's/^/LS_REMOTE /'
  MAIN=$(awk '$2 == "refs/heads/main" {print $1}' <<<"$LS")
  check "$([ "$(awk '$2 == "refs/pull/890/head" {print $1}' <<<"$LS")" = "$HEAD_" ]; echo $?)" "PR head still $HEAD_"
  curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/890 >"$OUT/pr.json"
  jq -r '"PR state=\(.state) merged=\(.merged) mergeable=\(.mergeable) mergeable_state=\(.mergeable_state) head=\(.head.sha) base_ref=\(.base.ref) base=\(.base.sha) changed_files=\(.changed_files) additions=\(.additions) deletions=\(.deletions) author=\(.user.login)"' "$OUT/pr.json"
  curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/890/reviews | jq -r '"PR_REVIEWS count=\(length) \([.[] | "\(.user.login):\(.state)"] | join(" "))"'
  check "$(jq -e '.state == "open" and .head.sha == "'"$HEAD_"'" and .base.sha == "'"$BASE"'"' "$OUT/pr.json" >/dev/null; echo $?)" "PR open, head and base match the card pins"
  git -C "$REPO" show "$BASE:requirements-test.txt" >"$DEPS/requirements-test.txt"
  git -C "$REPO" show "$BASE:wallet-proxy/package.json" >"$DEPS/npm/package.json"
  git -C "$REPO" show "$BASE:wallet-proxy/package-lock.json" >"$DEPS/npm/package-lock.json"
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$DEPS:/deps" -w /deps "$PYIMG" pip download -q \
    --disable-pip-version-check --require-hashes -r requirements-test.txt -d wheels --only-binary=:all: \
    --python-version 3.12 --platform manylinux2014_x86_64 --platform manylinux_2_17_x86_64 \
    --platform manylinux_2_28_x86_64 --platform any >"$OUT/pip-download.log" 2>&1
  check $? "pip download of the hash-locked requirements-test.txt ($(ls "$DEPS/wheels" | wc -l) wheels)"
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$DEPS/npm:/w" -w /w "$NODEIMG" \
    npm ci --ignore-scripts --no-audit --no-fund >"$OUT/npm-ci.log" 2>&1
  check $? "npm ci of wallet-proxy/package-lock.json ($(ls "$DEPS/npm/node_modules" | paste -sd' '))"
  for t in "base $BASE" "head $HEAD_" "merge $MAIN" "cross $BASE" "mut $HEAD_"; do
    # shellcheck disable=SC2086
    clone_tree $t || check 1 "clone $t"
  done
  git -C "$(tree merge)" fetch -q "$UP" pull/890/head 2>/dev/null
  echo "\$ git merge --no-ff --no-edit $HEAD_   (into main ${MAIN:0:8})"
  git -C "$(tree merge)" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD_" 2>&1 | sed 's/^/MERGE /'
  check "$([ -z "$(git -C "$(tree merge)" diff --name-only --diff-filter=U)" ] && git -C "$(tree merge)" rev-parse -q --verify MERGE_HEAD >/dev/null; [ $? -ne 0 ]; echo $?)" "head merges into main ${MAIN:0:8} without conflicts"
  echo "TREES main=$MAIN merge_base(main,head)=$(git -C "$(tree head)" merge-base "$MAIN" "$HEAD_" 2>/dev/null || git -C "$(tree merge)" merge-base HEAD^1 HEAD^2)"
  echo "TREE_HASH head=$(git -C "$(tree head)" rev-parse "$HEAD_^{tree}") merge=$(git -C "$(tree merge)" rev-parse 'HEAD^{tree}')"
  echo "MAIN_SINCE_BASE commits=$(git -C "$(tree merge)" rev-list --count "$BASE..HEAD^1")"
  git -C "$(tree head)" diff --stat "$BASE" "$HEAD_" | sed 's/^/SCOPE /'
  check "$([ "$(git -C "$(tree head)" diff --name-only "$BASE" "$HEAD_" | paste -sd' ')" = "$(echo $PR_FILES)" ]; echo $?)" "PR changes exactly the 6 listed files"
  for f in python/tests/test_message_protocol.py wallet-proxy/test_message_protocol.js docs/fixtures/message-protocol/reader-labels-v1.json; do
    mkdir -p "$(dirname "$(tree cross)/$f")" && git -C "$(tree head)" show "$HEAD_:$f" >"$(tree cross)/$f"
  done
  echo "CROSS $(git -C "$(tree cross)" status --porcelain | paste -sd' ')"
  for t in head cross mut; do python3 -I "$HERE/jsharness.py" "$(tree "$t")"; done
  python3 -I "$HERE/jsharness.py" "$(tree base)"; python3 -I "$HERE/jsharness.py" "$(tree merge)"
fi

if want 2; then
  step "2 PR tests at base, head, merge (offline); new tests on base readers (cross)"
  declare -A PYP PYF NPMRC NPMN
  for t in base head merge cross; do
    py_c "$t" "/tmp/v/bin/python -m pytest -p no:cacheprovider -q -rf $PYTESTS" >"$OUT/py-$t.log" 2>&1; rc=$?
    read -r p f <<<"$(pytest_counts "$OUT/py-$t.log")"
    grep -qE '[0-9]+ errors? in' "$OUT/py-$t.log" && f=error
    echo "PYTEST $t rc=$rc passed=$p failed=$f :: $(grep -E ' in [0-9.]+s' "$OUT/py-$t.log" | tail -1)"
    grep -E '^(FAILED|SUBFAILED)' "$OUT/py-$t.log" | sed "s/^/PYTEST_FAIL $t /" | cut -c1-230 | sort -u
    node_c "$t" node wallet-proxy/review_pr890_harness.js >"$OUT/js-$t.log" 2>&1; rc=$?
    sed "s/^/JS $t rc=$rc /" "$OUT/js-$t.log" | grep -E 'JSTEST' | cut -c1-230
    PYP[$t]=$p PYF[$t]=$f
  done
  check "$([ "${PYF[base]}${PYF[head]}${PYF[merge]}" = 000 ] && [ "${PYP[head]}" -gt "${PYP[base]}" ]; echo $?)" "pytest: 0 failed, 0 errors at base (${PYP[base]} passed), head (${PYP[head]}), merge (${PYP[merge]})"
  check "$(grep -q 'JSTEST_SUMMARY total=9 failed=0' "$OUT/js-base.log" && grep -q 'JSTEST_SUMMARY total=11 failed=0' "$OUT/js-head.log" && grep -q 'JSTEST_SUMMARY total=11 failed=0' "$OUT/js-merge.log"; echo $?)" "JS message tests: base 9/9, head 11/11, merge 11/11 ok"
  newpy=$(grep -E '^(FAILED|SUBFAILED)' "$OUT/py-cross.log" | grep -oE 'test_[a-z_]+$|::test_[a-z_]+' | sed 's/^:://' | sort -u | paste -sd' ')
  echo "CROSS_PY_FAILED $newpy"
  check "$([ "$newpy" = "test_reader_refuses_unset_visibility_and_wrong_cipher_suite test_shared_reader_labels" ]; echo $?)" "cross: exactly the 2 new Python tests fail on base readers"
  check "$([ "$(grep -c '^JSTEST FAIL' "$OUT/js-cross.log")" = 2 ] && grep -q '^JSTEST FAIL testReaderRefusesWrongCipherSuite' "$OUT/js-cross.log" && grep -q '^JSTEST FAIL testSharedReaderLabels' "$OUT/js-cross.log"; echo $?)" "cross: exactly the 2 new JS tests fail on base readers"
  for t in base head merge; do
    node_c "$t" sh -c 'cd wallet-proxy && timeout 1800 npm test' >"$OUT/npm-$t.log" 2>&1; rc=$?
    echo "NPM_TEST $t rc=$rc PASS_files=$(grep -c '^PASS ' "$OUT/npm-$t.log") last=$(tail -1 "$OUT/npm-$t.log" | cut -c1-120)"
    NPMRC[$t]=$rc NPMN[$t]=$(grep -c '^PASS ' "$OUT/npm-$t.log")
  done
  check "$([ "${NPMRC[base]}${NPMRC[head]}${NPMRC[merge]}" = 000 ] && [ "${NPMN[head]}" = 78 ] && [ "${NPMN[merge]}" = 78 ]; echo $?)" "whole wallet-proxy suite: rc 0 at base/head/merge, 78 test files at head and merge"
fi

if want 3; then
  step "3 independent 54-message matrix, read at base, head, merge"
  node_c base node /r/gen54.js /src >"$OUT/matrix.json" 2>"$OUT/gen.err"; check $? "gen54.js wrote $(jq '.messages | length' "$OUT/matrix.json") messages"
  node_c head node /r/gen54.js /src >"$OUT/matrix-head.json" 2>>"$OUT/gen.err"
  check "$(cmp -s "$OUT/matrix.json" "$OUT/matrix-head.json"; echo $?)" "generator is deterministic and the base/head encoders write identical bytes (cmp)"
  node_c base node /r/gen54.js /src boundary >"$OUT/boundary.json" 2>>"$OUT/gen.err"
  echo "MATRIX_SHA256 $(sha256sum "$OUT/matrix.json" | cut -c1-64) BOUNDARY_SHA256 $(sha256sum "$OUT/boundary.json" | cut -c1-64)"
  for t in base head merge; do
    node_c "$t" node /r/read_js.js /src /out/matrix.json >"$OUT/rows-js-$t.txt" 2>&1
    py_c "$t" "/tmp/v/bin/python -I /r/read_py.py /src /out/matrix.json" >"$OUT/rows-py-$t.txt" 2>&1
    node_c "$t" node /r/read_js.js /src /out/boundary.json >"$OUT/bnd-js-$t.txt" 2>&1
    py_c "$t" "/tmp/v/bin/python -I /r/read_py.py /src /out/boundary.json" >"$OUT/bnd-py-$t.txt" 2>&1
  done
  python3 -I - "$OUT" >"$OUT/step3.txt" 2>&1 <<'EOF'
import sys
out = sys.argv[1]
def rows(name):
    return {l.split()[1]: l.split(None, 7) for l in open(f"{out}/{name}") if l.startswith("ROW ")}
R = {k: rows(f"rows-{k}.txt") for k in ("js-base", "py-base", "js-head", "py-head", "js-merge", "py-merge")}
ids = sorted(R["js-base"])
def res(k, i): return R[k][i][7].split()[0]
cnt = {k: sum(res(k, i) == "opens" for i in ids) for k in R}
bad = 0
for i in ids:
    _, _, vis, hs, es, wrap, _, _ = R["js-base"][i]
    vis, hs = int(vis), int(hs)
    # Expected outcomes from the code at each pin, written independently of the PR's table:
    unbound_private = vis == 2 and wrap == "legacy-unbound"
    exp_js = "opens" if vis in (1, 2, 3) and not unbound_private else "refuses"   # base JS: #460 allowlist
    exp_py = "refuses" if unbound_private else "opens"                           # base Python: no visibility/suite check
    conform = (vis == 1 and hs == 1) or (vis in (2, 3) and hs == 2 and es == "2" and not unbound_private)
    exp_head = "opens" if conform else "refuses"
    got = [res(k, i) for k in ("js-base", "py-base", "js-head", "py-head", "js-merge", "py-merge")]
    exp = [exp_js, exp_py, exp_head, exp_head, exp_head, exp_head]
    ok = got == exp
    bad += not ok
    print(f"MATRIX {i} vis={vis} hs={hs} es={es} wrap={wrap} | base {got[0]} {got[1]} | head {got[2]} {got[3]} | merge {got[4]} {got[5]} | {'ok' if ok else 'UNEXPECTED'}")
dis = {t: sum(res(f"js-{t}", i) != res(f"py-{t}", i) for i in ids) for t in ("base", "head", "merge")}
print(f"COUNTS messages={len(ids)} base_js_opens={cnt['js-base']} base_py_opens={cnt['py-base']} base_disagree={dis['base']} "
      f"head_js_opens={cnt['js-head']} head_py_opens={cnt['py-head']} head_disagree={dis['head']} "
      f"merge_js_opens={cnt['js-merge']} merge_py_opens={cnt['py-merge']} merge_disagree={dis['merge']} unexpected_rows={bad}")
EOF
  cat "$OUT/step3.txt"
  C=$(grep '^COUNTS' "$OUT/step3.txt")
  check "$(grep -q 'messages=54 base_js_opens=36 base_py_opens=53 base_disagree=17 head_js_opens=3 head_py_opens=3 head_disagree=0 merge_js_opens=3 merge_py_opens=3 merge_disagree=0 unexpected_rows=0' <<<"$C"; echo $?)" "matrix reconciles with the PR's claim: base 36/53/17, head 3/3/0, merge 3/3/0, every row as derived"
  python3 -I - "$OUT" <<'EOF'
import sys
out = sys.argv[1]
groups = {}  # the PR body's 9-row table, keyed as the PR groups them
for l in open(f"{out}/step3.txt"):
    if not l.startswith("MATRIX "): continue
    f = l.split()
    vis, hs, es, wrap = (f[2].split("=")[1], f[3].split("=")[1], f[4].split("=")[1], f[5].split("=")[1])
    names = {"0": "unset", "1": "PUBLIC", "2": "PRIVATE", "3": "SEALED"}
    if wrap == "legacy-unbound": key = f"{names[vis]}, unbound wrap 2,2"
    elif vis == "1": key = "PUBLIC 1,none" if hs == "1" else "PUBLIC 0/2/3,none"
    elif vis in ("2", "3"): key = f"{names[vis]} 2,2" if (hs, es) == ("2", "2") else f"{names[vis]} other pair"
    else: key = "unset any pair"
    g = groups.setdefault(key, [0, set(), set(), set()])
    g[0] += 1; g[1].add(f[8]); g[2].add(f[9]); g[3].add(f[12] + "/" + f[13])
for k, (n, js, py, hd) in groups.items():
    print(f"PR_TABLE_ROW {k}: messages={n} base_js={'/'.join(sorted(js))} base_py={'/'.join(sorted(py))} head={'/'.join(sorted(hd))}")
EOF
  for t in base head; do sed "s/^/BOUNDARY $t /" "$OUT/bnd-js-$t.txt" "$OUT/bnd-py-$t.txt" | cut -c1-200; done
  check "$(! grep -q ' opens ' "$OUT/bnd-js-head.txt" "$OUT/bnd-py-head.txt"; echo $?)" "boundary labels outside the enums (suite 4/9, visibility 4/7): both head readers refuse all 8"
fi

if want 4; then
  step "4 mutants of the 4 new refusal clauses (one at a time, head tree), tests + matrix + boundary"
  python3 -I "$HERE/mutants.py" list
  M=$(tree mut)
  node_c head node /r/read_js.js /src /out/boundary.json >"$OUT/bnd-js-headref.txt" 2>&1
  ids=$(python3 -I "$HERE/mutants.py" list | awk '/^MUTANT_SPEC/ {print $2}')
  [ "$MUTANTS" = all ] || ids=$MUTANTS
  for id in $ids; do
    git -C "$M" checkout -q -- python/postfiat_rpc/message_protocol.py wallet-proxy/message-protocol.js
    python3 -I "$HERE/mutants.py" apply "$M" "$id" || { check 1 "mutant $id applies"; continue; }
    if [ "${id:0:1}" = P ]; then
      py_c mut "/tmp/v/bin/python -m pytest -p no:cacheprovider -q -rf $PYTESTS" >"$OUT/mut-$id-tests.log" 2>&1
      killers=$(grep -E '^(FAILED|SUBFAILED)' "$OUT/mut-$id-tests.log" | grep -oE '::test_[a-z_0-9]+(\[[0-9]+\])?' | sed 's/^:://' | sort -u | paste -sd,)
      nfail=$(pytest_counts "$OUT/mut-$id-tests.log" | cut -d' ' -f2)
      py_c mut "/tmp/v/bin/python -I /r/read_py.py /src /out/matrix.json" >"$OUT/mut-$id-rows.txt" 2>&1
      py_c mut "/tmp/v/bin/python -I /r/read_py.py /src /out/boundary.json" >"$OUT/mut-$id-bnd.txt" 2>&1
      ref="py-head"; bref=$OUT/bnd-py-head.txt
    else
      node_c mut node wallet-proxy/review_pr890_harness.js >"$OUT/mut-$id-tests.log" 2>&1
      killers=$(grep '^JSTEST FAIL' "$OUT/mut-$id-tests.log" | awk '{print $3}' | tr -d : | paste -sd,)
      nfail=$(grep -c '^JSTEST FAIL' "$OUT/mut-$id-tests.log")
      node_c mut node /r/read_js.js /src /out/matrix.json >"$OUT/mut-$id-rows.txt" 2>&1
      node_c mut node /r/read_js.js /src /out/boundary.json >"$OUT/mut-$id-bnd.txt" 2>&1
      ref="js-head"; bref=$OUT/bnd-js-head.txt
    fi
    grep -E '^(JSTEST FAIL|FAILED|SUBFAILED)' "$OUT/mut-$id-tests.log" | cut -c1-200 | sed "s/^/MUTANT_TEST_FAIL $id /" | head -14
    rows=$(join <(awk '{print $2, $8}' "$OUT/rows-$ref.txt") <(awk '{print $2, $8}' "$OUT/mut-$id-rows.txt") | awk '$2 != $3 {print $1}' | paste -sd,)
    brows=$(join <(awk '{print $2, $8}' "$bref") <(awk '{print $2, $8}' "$OUT/mut-$id-bnd.txt") | awk '$2 != $3 {print $1}' | paste -sd,)
    status=killed; [ "${nfail:-0}" -gt 0 ] || status=survived
    if grep -qE '(^ERROR|[0-9]+ errors? in)' "$OUT/mut-$id-tests.log" || grep -q '^HARNESS_ERROR' "$OUT/mut-$id-tests.log"; then status=error; fi
    echo "MUTANT_RESULT $id $status tests_failed=${nfail:-0} killers=${killers:--} matrix_opens=$(grep -c ' opens ' "$OUT/mut-$id-rows.txt") matrix_rows_changed=${rows:--} boundary_rows_changed=${brows:--}"
    case $id in
      P2|P9) check "$([ "$status" = survived ] && [ -z "$rows" ] && [ -z "$brows" ]; echo $?)" "$id survives and changes no matrix or boundary row (equivalent mutant, see README)" ;;
      *) check "$([ "$status" = killed ]; echo $?)" "$id killed by the PR's tests (not a collection error)" ;;
    esac
  done
  git -C "$M" checkout -q -- python/postfiat_rpc/message_protocol.py wallet-proxy/message-protocol.js
  check "$([ -z "$(git -C "$M" status --porcelain -- python wallet-proxy/message-protocol.js)" ]; echo $?)" "mutant tree restored"
fi

if want 5; then
  step "5 spec/code agreement and callers (head and main)"
  MAIN=$(git -C "$(tree merge)" rev-parse HEAD^1)
  ok=0
  cite "$HEAD_" wallet-proxy/message-protocol.js 1777 "readers MUST refuse VISIBILITY_UNSPECIFIED" || ok=1
  cite "$HEAD_" wallet-proxy/message-protocol.js 1784 "}" || ok=1
  cite "$HEAD_" wallet-proxy/message-protocol.js 1785 "each visibility has one cipher suite" || ok=1
  cite "$HEAD_" wallet-proxy/message-protocol.js 1788 "if (header.cipher_suite !== requiredSuite)" || ok=1
  cite "$HEAD_" wallet-proxy/message-protocol.js 1811 "if (encryptionHeader.cipher_suite !== requiredSuite)" || ok=1
  cite "$HEAD_" wallet-proxy/test_message_protocol.js 647 "mp.Visibility.UNSPECIFIED, 7" || ok=1
  cite "$HEAD_" wallet-proxy/test_message_protocol.js 776 "async function testReaderRefusesWrongCipherSuite" || ok=1
  cite "$HEAD_" python/postfiat_rpc/message_protocol.py 2297 "if header.visibility not in (Visibility.PUBLIC, Visibility.PRIVATE, Visibility.SEALED)" || ok=1
  cite "$HEAD_" python/postfiat_rpc/message_protocol.py 2302 "if header.cipher_suite != required_suite" || ok=1
  cite "$HEAD_" python/postfiat_rpc/message_protocol.py 2324 "if enc_header.cipher_suite != required_suite" || ok=1
  cite "$HEAD_" python/tests/test_message_protocol.py 801 "def test_reader_refuses_unset_visibility_and_wrong_cipher_suite" || ok=1
  cite "$HEAD_" crates/wallet_wasm/src/root_account_signing.rs 1000 "if sender_key_epoch == 0" || ok=1
  check $ok "every file:line the PR adds to spec section 2.4 and the Reader parity row points at the cited code at head"
  echo "SPEC_L119 $(git -C "$(tree head)" show "$HEAD_:docs/specs/message-protocol-v1.md" | sed -n 119p | cut -c1-220)"
  stale=0
  cite "$HEAD_" wallet-proxy/message-protocol.js 1548 "" ; cite "$HEAD_" wallet-proxy/message-protocol.js 1551 "mlDsa65.verify(asBuf(binding.signature)" || stale=1
  cite "$HEAD_" python/postfiat_rpc/message_protocol.py 2044 "binding.signature_algorithm != SignatureAlgorithm.ML_DSA_65" || stale=1
  for c in "$BASE" "$HEAD_" "$MAIN"; do
    js=$(git -C "$(tree merge)" show "$c:wallet-proxy/message-protocol.js" | grep -n 'requires CIPHER_SUITE' | cut -d: -f1 | paste -sd,)
    py=$(git -C "$(tree merge)" show "$c:python/postfiat_rpc/message_protocol.py" | grep -n 'requires CIPHER_SUITE' | cut -d: -f1 | paste -sd,)
    echo "SEALER_SUITE_LINES ${c:0:8} js=$js py=$py"
    for n in ${js//,/ }; do [ "$n" -lt 1548 ] || [ "$n" -gt 1565 ] || stale=1; done
    for n in ${py//,/ }; do [ "$n" -lt 2044 ] || [ "$n" -gt 2066 ] || stale=1; done
  done
  check $stale "finding: spec L119 (unchanged by the PR) cites js:1548-1565 / py:2044-2066 for the sealer suites, which point at MessageKeyBinding verification; the sealer suite checks are js:1604,1612 / py:2130,2138"
  for c in "$HEAD_" "$MAIN"; do
    git -C "$(tree merge)" grep -n -w -e openEnvelope -e open_envelope "$c" -- . ':!docs' | sed "s/^/CALLER ${c:0:8} /" | cut -c1-200
  done
  callers=$(git -C "$(tree merge)" grep -l -w -e openEnvelope -e open_envelope "$HEAD_" -- . ':!docs' | sed "s/^$HEAD_://" | paste -sd' ')
  echo "CALLER_FILES $callers"
  check "$([ "$callers" = "python/postfiat_rpc/__init__.py python/postfiat_rpc/message_protocol.py python/tests/test_message_protocol.py python/tests/test_message_protocol_immutability.py wallet-proxy/message-protocol.js wallet-proxy/test_message_protocol.js" ]; echo $?)" "callers at head: only the SDK modules, the package export and tests (no production reader to break)"
  echo "OBS python: MessageProtocolError subclasses ValueError at head: $(git -C "$(tree head)" show "$HEAD_:python/postfiat_rpc/message_protocol.py" | grep -n '^class MessageProtocolError')"
fi

AFTER=$(live_nodes)
echo "LIVE_AFTER $AFTER" | tr '\n' ' '; echo
check "$([ "$BEFORE" = "$AFTER" ]; echo $?)" "live postfiatd containers unchanged (same state, start time, restart count)"
echo "# end $(date -u +%FT%TZ)"
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
