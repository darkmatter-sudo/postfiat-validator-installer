#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #510 (offline RPC upgrade audit,
# head fcd1c9f) against REAL rpc-serve captures from throwaway devnets:
#   1. anonymous clone; PR head, merge-base and the earlier-main pin checked
#   2. postfiat-node built at base and at earlier main 99299bb in EMPTY target dirs in a
#      throwaway rust:1.95.0-bookworm container (l1v2-cargo.sh); the PR touches no Rust
#   3. the PR's unit tests (python:3.12-slim, hash-locked requirements-test.txt, then
#      --network none) and the CI fixture matrix
#   4. control: a 1-validator devnet is refused by the validator loop (why 2 validators)
#   5. base devnet: capture h1 at an ordinary tip, force view changes, capture h2 at a
#      view-change tip; audit h1->h2, h2->h1, h1->h1; capdiff oracle
#   6. earlier-main devnet: capture with the 99299bb rpc-serve, then with the base
#      rpc-serve on a copy of the same stopped data dir; audit both ways; capdiff
#   7. five targeted mutations of the real captures (expected exits 1/1/1/1/0)
#   8. the PR's capture-v1 JSON Schema against every real capture
#   9. live-node guard: postfiatd (validator) and postfiatd-sentry are only read
#      (docker inspect, pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh <out-dir>   (prints to stdout; the caller tees it to a log)
#        DRY_PREBUILT=1 review-run.sh <out-dir>   dry run: reuse dev binaries, skip step 2 builds
set -uo pipefail
HEAD_SHA=fcd1c9f939f12c836597df116cc12d74f6adfaf9
BASE_SHA=bdf79d75df66c4943afe5bf71d52dcb8e1557914
OLD_SHA=99299bbfd7a6d60d8abfd20b3f12d17ba4518961   # parent of 331e789 (#491)
CHANGE_SHA=331e789adaa2d61d34256ab5d434cba020b49f7f
HERE=$(cd "$(dirname "$0")" && pwd)
PUB=${1:?out dir}
WORK=$(mktemp -d "$HOME/.cache/pr510rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
TB=pr510-rec-base-$STAMP; TO=pr510-rec-old-$STAMP; C=pr510-rec-$STAMP
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
# E/EO: run in the throwaway devnet container with the base / earlier-main binary
E() { printf '$ [%s]' "$C"; printf ' %q' "$@"; printf '\n'; docker exec -e PFBIN=/pfbin "$C" "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
EO() { printf '$ [%s, PFBIN=/pfold]' "$C"; printf ' %q' "$@"; printf '\n'; docker exec -e PFBIN=/pfold "$C" "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
INV=/src/docs/runbooks/rpc-method-inventory.json
AUDIT=/src/scripts/rpc-upgrade-audit
# audit NAME BASELINE CANDIDATE WANT_RC WANT_CODE WANT_PATH_REGEX   (paths under /w)
audit() {
  local name=$1 b=$2 c=$3 want=$4 code=$5 pre=$6 out rc
  echo "## audit $name: $b -> $c (expect exit $want, code $code, path ~ ${pre:-<empty>})"
  printf '$ [%s] python3 %s %s %s\n' "$C" "$AUDIT" "/w/$b" "/w/$c"
  out=$(docker exec "$C" python3 "$AUDIT" "/w/$b" "/w/$c"); rc=$?
  echo "$out"; echo "# exit=$rc"
  local got_code got_path
  got_code=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])' 2>/dev/null)
  got_path=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])' 2>/dev/null)
  if [ "$rc" = "$want" ] && [ "$got_code" = "$code" ] && [[ "$got_path" =~ ^${pre}$ ]]; then
    echo "CHECK ok   $name exit=$rc code=$got_code path=$got_path"
  else
    echo "CHECK FAIL $name exit=$rc code=$got_code path=$got_path"; FAILS=$((FAILS + 1))
  fi
}
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_59e3 PR #510 real-capture review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh devnet.sh capture.py probes.py tipwait.py capdiff.py mutate.py; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")

echo "## 1. anonymous clone, pins"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/510/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
check "PR changes no Rust or Cargo file (base binary = head binary)" [ -z "$(git -C "$WORK/src" diff --name-only "$BASE_SHA" "$HEAD_SHA" -- crates Cargo.toml Cargo.lock)" ]
echo "# earlier main: $OLD_SHA = parent of $CHANGE_SHA, which re-sourced status/server_info/fastpay_recovery_committee answers"
x git -C "$WORK/src" log -1 --format='%H parent=%P %s' "$CHANGE_SHA"
check "$OLD_SHA is the parent of $CHANGE_SHA" [ "$(git -C "$WORK/src" rev-parse "$CHANGE_SHA^")" = "$OLD_SHA" ]
check "$CHANGE_SHA is an ancestor of base" git -C "$WORK/src" merge-base --is-ancestor "$CHANGE_SHA" "$BASE_SHA"
x git -C "$WORK/src" log --format='%h %s' "$OLD_SHA..$BASE_SHA"
x git -C "$WORK/src" diff --stat "$OLD_SHA" "$BASE_SHA" -- docs/rpc crates/node/src/rpc_read_summary.rs crates/node/src/lifecycle_queries.rs
for t in head:$HEAD_SHA base:$BASE_SHA old:$OLD_SHA; do
  x git -C "$WORK/src" worktree add -q --detach "$WORK/${t%%:*}" "${t#*:}"
done

echo "## 2. builds (empty target dirs $TB, $TO)"
if [ -n "${DRY_PREBUILT:-}" ]; then
  TB=pr510dev-base; TO=pr510dev-old; echo "# DRY RUN: reusing $TB/$TO binaries, no build"
else
check "target dirs are new/empty" [ ! -e "$HOME/.cache/$TB" ] && [ ! -e "$HOME/.cache/$TO" ]
x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version; python3 --version'
for t in base:$TB old:$TO; do
  n=${t%%:*}; tgt=${t#*:}; t0=$(date +%s)
  printf '$ %q %q %q build --locked -p postfiat-node --bin postfiat-node\n' "$HERE/l1v2-cargo.sh" "$WORK/$n" "$tgt"
  "$HERE/l1v2-cargo.sh" "$WORK/$n" "$tgt" build --locked -p postfiat-node --bin postfiat-node 2>&1 \
    | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )'
  rc=${PIPESTATUS[0]}; echo "# $n cargo build exit=$rc build_seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  echo "# $n binary sha256 $(sha256sum "$HOME/.cache/$tgt/debug/postfiat-node" | cut -c1-64)"
done
fi
[ "$FAILS" = 0 ] || { echo "# stop: build failed, fails=$FAILS"; rm -rf "$HOME/.cache/$TB" "$HOME/.cache/$TO" "$WORK"; exit 1; }

echo "## 3. the PR's unit tests + CI fixture matrix (python:3.12-slim)"
mkdir -p "$WORK/deps"
x docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$WORK/head:/src:ro" -v "$WORK/deps:/deps" -w /src python:3.12-slim \
  python3 -m pip install -q --no-cache-dir --disable-pip-version-check --require-hashes --target /deps -r requirements-test.txt
PY=(docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -e PYTHONPATH=python:/deps
    -v "$WORK/head:/src:ro" -v "$WORK/deps:/deps:ro" -w /src python:3.12-slim)
x "${PY[@]}" python3 --version
x "${PY[@]}" python3 -m unittest discover -s python/tests -p test_rpc_upgrade_audit.py -v
for t in compatible:0 removed:1 result-drift:1 malformed:1 error-change:1; do
  f=${t%%:*}; want=${t#*:}
  printf '$ [--network none] scripts/rpc-upgrade-audit python/tests/fixtures/rpc_upgrade/baseline.json python/tests/fixtures/rpc_upgrade/%s.json\n' "$f"
  "${PY[@]}" scripts/rpc-upgrade-audit python/tests/fixtures/rpc_upgrade/baseline.json "python/tests/fixtures/rpc_upgrade/$f.json"
  rc=$?; echo "# exit=$rc (expected $want)"; [ "$rc" = "$want" ] || FAILS=$((FAILS + 1))
done

echo "## devnet container (throwaway, --init, --network none)"
mkdir -p "$WORK/w"; chmod 777 "$WORK/w"
x docker run -d --init --name "$C" --network none --cpus 2 --memory 2g --memory-swap 2g --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -v "$HERE:/h:ro" -v "$WORK/head:/src:ro" \
  -v "$HOME/.cache/$TB/debug:/pfbin:ro" -v "$HOME/.cache/$TO/debug:/pfold:ro" -v "$WORK/w:/w" -w /w \
  rust:1.95.0-bookworm sleep 14400

echo "## 4. control: a 1-validator devnet"
E /h/devnet.sh single s1 pr510-devnet

echo "## 5. same release (base $BASE_SHA): h1 ordinary tip, h2 view-change tip"
E /h/devnet.sh init b pr510-devnet
E /h/devnet.sh start b
E /h/devnet.sh wait b 6
E /h/devnet.sh serve b 27700
E python3 /h/probes.py "$INV" /w/b/n0/faucet_account.json /w/b/probes.json
E python3 /h/tipwait.py 127.0.0.1:27700 plain 300
E python3 /h/capture.py --endpoint 127.0.0.1:27700 --inventory "$INV" --probes /w/b/probes.json --release "base-${BASE_SHA:0:7}" --out /w/base-h1.json
E /h/devnet.sh stall b 40 1
E python3 /h/tipwait.py 127.0.0.1:27700 tc 300
E python3 /h/capture.py --endpoint 127.0.0.1:27700 --inventory "$INV" --probes /w/b/probes.json --release "base-${BASE_SHA:0:7}" --out /w/base-h2.json
E /h/devnet.sh unserve b
E /h/devnet.sh stop b
x python3 - "$WORK/w" <<'PY'
import json, os, sys
for f in ("base-h1", "base-h2"):
    p = os.path.join(sys.argv[1], f + ".json")
    d = json.load(open(p))
    st = d["methods"]["status"]["status-empty"]["response"]["result"]
    tip = d["methods"]["ledger"]["ledger-latest"]["response"]["result"]["blocks"][-1]["header"]
    print(f"{f}: release={d['release']} status.block_height={st['block_height']} ledger-latest tip={tip['height']} "
          f"timeout_certificate={'present' if 'timeout_certificate' in tip['consensus_v2_commit'] else 'absent'} bytes={os.path.getsize(p)}")
PY
tipkind() { python3 -c 'import json,sys; b=json.load(open(sys.argv[1]))["methods"]["ledger"]["ledger-latest"]["response"]["result"]["blocks"][-1]; print("tc" if "timeout_certificate" in b["header"]["consensus_v2_commit"] else "plain")' "$1"; }
check "h1 ledger-latest tip is an ordinary block (no timeout_certificate)" [ "$(tipkind "$WORK/w/base-h1.json")" = plain ]
check "h2 ledger-latest tip is a view-change block (timeout_certificate)" [ "$(tipkind "$WORK/w/base-h2.json")" = tc ]
TCP='/methods/[a-z_]+/[a-z_0-9-]+/response/result(/[a-z_]+)?/[0-9]+/header/consensus_v2_commit/(proposal/timeout_certificate_id|timeout_certificate)'
audit same-release-h1-to-h2 base-h1.json base-h2.json 0 compatible ''
audit same-release-h2-to-h1 base-h2.json base-h1.json 1 result_contract_changed "$TCP"
audit same-release-h1-to-h1 base-h1.json base-h1.json 0 compatible ''
x docker exec "$C" python3 /h/capdiff.py /w/base-h1.json /w/base-h2.json
x docker exec "$C" python3 /h/capdiff.py /w/base-h2.json /w/base-h1.json
check "oracle: every structural difference h1<->h2 is a view-change field (timeout_certificate*)" \
  [ -z "$(docker exec "$C" python3 /h/capdiff.py /w/base-h1.json /w/base-h2.json | grep -E '^(ONLY|TYPE|PROBE)' | grep -v timeout_certificate)" ]

echo "## 6. cross revision: earlier main ${OLD_SHA:0:7} -> base ${BASE_SHA:0:7} on the same stopped state"
EO /h/devnet.sh init o pr510-devnet
EO /h/devnet.sh start o
EO /h/devnet.sh wait o 10
EO /h/devnet.sh stop o
E python3 /h/probes.py "$INV" /w/o/n0/faucet_account.json /w/o/probes.json
E cp -a /w/o /w/o-up
EO /h/devnet.sh serve o 27701
E python3 /h/capture.py --endpoint 127.0.0.1:27701 --inventory "$INV" --probes /w/o/probes.json --release "main-${OLD_SHA:0:7}" --out /w/old-main.json
EO /h/devnet.sh unserve o
E /h/devnet.sh serve o-up 27702
E python3 /h/capture.py --endpoint 127.0.0.1:27702 --inventory "$INV" --probes /w/o/probes.json --release "base-${BASE_SHA:0:7}" --out /w/old-state-on-base.json
E /h/devnet.sh unserve o-up
audit cross-revision-old-to-base old-main.json old-state-on-base.json 0 compatible ''
audit cross-revision-base-to-old old-state-on-base.json old-main.json 0 compatible ''
x docker exec "$C" python3 /h/capdiff.py /w/old-main.json /w/old-state-on-base.json
check "oracle: no structural difference between the two releases on the same state" \
  docker exec "$C" sh -c 'python3 /h/capdiff.py /w/old-main.json /w/old-state-on-base.json | grep -q "^CAPDIFF only_in_baseline=0 only_in_candidate=0 type_changed=0 "'

echo "## 7. five targeted mutations of the real base captures"
x docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$HERE:/h:ro" -v "$WORK/head:/src:ro" -v "$WORK/w:/w" -w /w python:3.12-slim \
  python3 /h/mutate.py /w/base-h1.json /w/base-h2.json /w/mutations "$AUDIT"

echo "## 8. the PR's capture-v1 schema against every real capture"
x docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -e PYTHONPATH=/deps \
  -v "$WORK/head:/src:ro" -v "$WORK/deps:/deps:ro" -v "$WORK/w:/w:ro" -w /src python:3.12-slim python3 -c '
import json, sys
from jsonschema import Draft202012Validator
v = Draft202012Validator(json.load(open("python/postfiat_ops/rpc_audit_schemas/capture-v1.json")))
bad = 0
for f in ("base-h1", "base-h2", "old-main", "old-state-on-base"):
    n = len(list(v.iter_errors(json.load(open("/w/" + f + ".json")))))
    bad += n
    print(f"schema capture-v1 {f}.json errors={n}")
sys.exit(1 if bad else 0)'

echo "## 9. live guard + publish"
x docker rm -f "$C"
live after
check "postfiatd Id/StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry Id/StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]
mkdir -p "$PUB/captures" "$PUB/mutations"
cp "$WORK/w"/{base-h1,base-h2,old-main,old-state-on-base}.json "$PUB/captures/"
cp "$WORK/w/b/probes.json" "$PUB/captures/probes-base.json"; cp "$WORK/w/o/probes.json" "$PUB/captures/probes-old.json"
cp -r "$WORK/w/mutations/." "$PUB/mutations/"
check "no key material or host paths in published captures" \
  [ -z "$(grep -rlE "secret|private_key|seed_hex|/home/|$(id -un)" "$PUB/captures" "$PUB/mutations" 2>/dev/null)" ]
( cd "$PUB" && find captures mutations -type f | sort | xargs sha256sum )
echo "# cleanup: target dirs and scratch (throwaway devnet keys) removed"
[ -n "${DRY_PREBUILT:-}" ] || rm -rf "$HOME/.cache/$TB" "$HOME/.cache/$TO"
rm -rf "$WORK"
echo "# task_59e3 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
