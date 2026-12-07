#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #495 (chain-watch: alert a new
# problem kind inside the cooldown of an older one, head d368b7f, base bcf8c08):
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins;
#      Python version; test_chain_watch.py at base and at head (+ head tests on base code)
#   2. build postfiat-node at the BASE in an EMPTY target dir in a throwaway
#      rust:1.95.0-bookworm container (l1v2-cargo.sh)
#   3. scenario.sh: throwaway 2-validator loopback devnet (--network none) with rpc-serve
#      per validator; base and head chain_watch.py --rpc-endpoints side by side
#   4. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
#   5. cleanup: target dir and scratch (devnet keys) removed
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=d368b7f3c8ea16f635fd1f5a49faec7ed9dd6921
BASE_SHA=bcf8c08f92b8741138270a51a19ac7df96d31ba0
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr495rec.XXXXXX"); chmod 755 "$WORK"
TGT=pr495-rec-$(date -u +%Y%m%dT%H%M%SZ)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
py() { timeout -k 10 300 docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -e PYTHONDONTWRITEBYTECODE=1 -v "$1:/cw:ro" -w /cw rust:1.95.0-bookworm "${@:2}"; }
# unit <label> <dir> <expect-rc>
unit() {
  echo "## unittest $1 (expect exit $3)"
  echo '$ [container, --network none] python3 -m unittest -v test_chain_watch'
  py "$2" python3 -m unittest -v test_chain_watch > "$WORK/unit-$1.txt" 2>&1
  rc=$?
  grep -E '^(test_|Ran |OK|FAILED)' "$WORK/unit-$1.txt"
  echo "# exit=$rc (expected $3); cases=$(grep -c '^test_' "$WORK/unit-$1.txt")"
  [ "$rc" = "$3" ] || FAILS=$((FAILS + 1))
}
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_e01a PR #495 live-devnet review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh scenario.sh; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")

echo "## 1. anonymous clone, pins, unit tests"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/495/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
for v in base head; do
  [ "$v" = base ] && s=$BASE_SHA || s=$HEAD_SHA
  mkdir -p "$WORK/cw/$v"
  for f in chain_watch.py test_chain_watch.py; do git -C "$WORK/src" show "$s:ops/chain-watch/$f" > "$WORK/cw/$v/$f"; done
  echo "# $v ($s) sha256 $(sha256sum "$WORK/cw/$v/chain_watch.py" | cut -c1-64) chain_watch.py"
done
mkdir -p "$WORK/cw/headtests-on-base"
cp "$WORK/cw/base/chain_watch.py" "$WORK/cw/head/test_chain_watch.py" "$WORK/cw/headtests-on-base/"
x py "$WORK/cw/base" python3 --version
unit base "$WORK/cw/base" 0
unit head "$WORK/cw/head" 0
unit headtests-on-base "$WORK/cw/headtests-on-base" 1
check "head tests on base code fail only in test_17 (the new-kind case)" \
  [ "$(grep -E '^test_.* \.\.\. (FAIL|ERROR)$' "$WORK/unit-headtests-on-base.txt" | cut -d' ' -f1)" = "test_17_new_problem_inside_cooldown_alerts" ]

echo "## 2. build postfiat-node at the base (empty target dir $TGT)"
check "target dir is new/empty" [ ! -e "$HOME/.cache/$TGT" ]
x git -C "$WORK/src" -c advice.detachedHead=false checkout -q "$BASE_SHA"
x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version'
t0=$(date +%s)
"$HERE/l1v2-cargo.sh" "$WORK/src" "$TGT" build --locked -p postfiat-node --bin postfiat-node 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )'
rc=${PIPESTATUS[0]}; echo "# cargo build exit=$rc build_seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
echo "# binary sha256 $(sha256sum "$HOME/.cache/$TGT/debug/postfiat-node" | cut -c1-64)"

echo "## 3. throwaway devnet: base vs head chain_watch.py over real TCP JSON-RPC"
mkdir -p "$WORK/w"
echo '$ [container rust:1.95.0-bookworm, --network none, /bin495 = base build, /cw = base+head chain_watch.py] /h/scenario.sh'
timeout -k 10 1800 docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$HERE:/h:ro" -v "$HOME/.cache/$TGT/debug:/bin495:ro" -v "$WORK/cw:/cw:ro" -v "$WORK/w:/w" \
  -w /w rust:1.95.0-bookworm /h/scenario.sh 2>&1
rc=$?; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))

echo "## 4. live guard"
live after
check "postfiatd StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]

echo "## 5. cleanup: target dir and scratch (throwaway devnet keys) removed"
rm -rf "$HOME/.cache/$TGT" "$WORK"
check "target dir gone" [ ! -e "$HOME/.cache/$TGT" ]
check "scratch gone" [ ! -e "$WORK" ]
echo "# task_e01a review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
