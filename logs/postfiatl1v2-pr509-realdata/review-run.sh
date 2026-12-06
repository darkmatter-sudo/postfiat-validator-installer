#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #509 (offline ledger history
# consistency audit CLI, head 7f91bd6) against REAL node exports:
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins
#   2. build postfiat-node at the head in an EMPTY target dir in a throwaway
#      rust:1.95.0-bookworm container (l1v2-cargo.sh); rustc/cargo/python versions,
#      build time, binary sha256; the PR's unittest, verbose
#   3. devnet.sh: throwaway 2-validator loopback devnet (--network none), >= 12 blocks,
#      both validators stopped; export.sh: tip, checkpoint report and block log from
#      the same stopped data dir, plus a history-prune'd copy
#   4. the PR's scripts/ledger-history-audit on every real export variant (--network none)
#   5. neg.py: five single-value corruptions on copies, originals hashed before/after
#   6. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh <out-dir>   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=7f91bd6d903696b8157657c573c2dbb11440e1ec
BASE_SHA=bdf79d75df66c4943afe5bf71d52dcb8e1557914
HERE=$(cd "$(dirname "$0")" && pwd)
PUB=${1:?out dir}
WORK=$(mktemp -d "$HOME/.cache/pr509rec.XXXXXX"); chmod 755 "$WORK"
TGT=pr509-rec-$(date -u +%Y%m%dT%H%M%SZ)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
ctr() { timeout -k 10 "$1" docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$WORK/src:/src:ro" -v "$HERE:/h:ro" -v "$HOME/.cache/$TGT/debug:/bin509:ro" -v "$WORK/w:/w" \
  -w /w rust:1.95.0-bookworm "${@:2}"; }
# audit <name> <expect-rc> <history> <tip> <checkpoint>  (paths relative to /w/exp)
audit() { local name=$1 want=$2
  echo "## audit $name: --history $3 --tip $4 --checkpoint $5 (expect exit $want)"
  ctr 120 python3 /src/scripts/ledger-history-audit --history "/w/exp/$3" --tip "/w/exp/$4" --checkpoint "/w/exp/$5"
  rc=$?; echo "# exit=$rc (expected $want)"; [ "$rc" = "$want" ] || FAILS=$((FAILS + 1)); }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_4e7b PR #509 real-export review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh devnet.sh export.sh neg.py; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")

echo "## 1. anonymous clone, pins"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/509/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
x git -C "$WORK/src" -c advice.detachedHead=false checkout -q "$HEAD_SHA"
check "merge-base(head, origin/main) = $BASE_SHA" [ "$(git -C "$WORK/src" merge-base HEAD origin/main)" = "$BASE_SHA" ]
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"

echo "## 2. build (empty target dir $TGT) + versions + the PR's unittest"
check "target dir is new/empty" [ ! -e "$HOME/.cache/$TGT" ]
x "$HERE/l1v2-cargo.sh" "$WORK/src" "$TGT" --version
x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version; python3 --version'
t0=$(date +%s)
"$HERE/l1v2-cargo.sh" "$WORK/src" "$TGT" build --locked -p postfiat-node --bin postfiat-node 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )'
rc=${PIPESTATUS[0]}; echo "# cargo build exit=$rc build_seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
echo "# binary sha256 $(sha256sum "$HOME/.cache/$TGT/debug/postfiat-node" | cut -c1-64)"
mkdir -p "$WORK/w"
echo '$ [container, --network none] AUDIT_EVIDENCE_DIR=/w/author-evidence python3 -m unittest discover -s python/tests -p test_ledger_history_audit.py -v'
( cd "$WORK/src" && timeout -k 10 600 docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e PYTHONDONTWRITEBYTECODE=1 -e AUDIT_EVIDENCE_DIR=/w/author-evidence -v "$WORK/src:/src:ro" -v "$WORK/w:/w" -w /src \
    rust:1.95.0-bookworm python3 -m unittest discover -s python/tests -p test_ledger_history_audit.py -v ) 2>&1 | tee "$WORK/unittest.txt"
rc=${PIPESTATUS[0]}; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
echo "# author case dirs: $(find "$WORK/w/author-evidence" -mindepth 1 -maxdepth 1 -type d | wc -l); CLI process lines: $(grep -c ' run [12]: ' "$WORK/unittest.txt")"

echo "## 3. throwaway devnet + exports (same stopped data dir)"
x ctr 1200 /h/devnet.sh 12
x ctr 600 /h/export.sh
( cd "$WORK/w/exp" && for v in full pruned; do
    check "$v: chain_tip.json + trailer == chain_tip.raw.json (sha256)" \
      [ "$(cat "$v/chain_tip.json" "$v/chain_tip.trailer" | sha256sum)" = "$(sha256sum < "$v/chain_tip.raw.json")" ]
    echo "# $v trailer: $(cut -c1-8 "$v/chain_tip.trailer")... ($(wc -c < "$v/chain_tip.trailer") bytes)"
  done )
x python3 - "$WORK/w/exp" <<'PY'
import json, sys, pathlib
for v in ("full", "pruned"):
    d = pathlib.Path(sys.argv[1]) / v
    tip = json.loads((d / "chain_tip.json").read_text())
    rep = json.loads((d / "checkpoint-report.json").read_text())
    b = json.loads((d / "blocks.json").read_text())["blocks"]
    hc = json.loads((d / "history_checkpoint.json").read_text())
    try:
        cli = json.loads((d / "blocks-cli.json").read_text())
    except ValueError:
        cli = None
    print(f"{v}: tip height={tip['height']} history_base_height={tip['history_base_height']} block_hash={tip['block_hash'][:16]}..")
    print(f"{v}: report verified={rep['verified']} checkpoint_height={rep['checkpoint_height']} basis={rep['verification_basis']}")
    print(f"{v}: snapshot blocks.json heights {b[0]['header']['height']}..{b[-1]['header']['height']} ({len(b)}), first parent={b[0]['header']['parent_hash'][:16]}")
    print(f"{v}: history_checkpoint.json pruned_up_to_height={(hc or {}).get('pruned_up_to_height')}")
    print(f"{v}: blocks CLI top-level type={type(cli).__name__} len={len(cli) if cli is not None else '-'}; blocks.append.jsonl lines={sum(1 for _ in open(d / 'blocks.append.jsonl'))}")
PY

echo "## 4. auditor on the real exports"
audit full-raw-tip 2 full/blocks.json full/chain_tip.raw.json full/checkpoint-report.json
audit full-blocks-cli 2 full/blocks-cli.json full/chain_tip.json full/checkpoint-report.json
audit full-append-jsonl 2 full/blocks.append.jsonl full/chain_tip.json full/checkpoint-report.json
audit full 0 full/blocks.json full/chain_tip.json full/checkpoint-report.json
audit full-repeat 0 full/blocks.json full/chain_tip.json full/checkpoint-report.json
audit pruned 1 pruned/blocks.json pruned/chain_tip.json pruned/checkpoint-report.json

echo "## 5. five negative controls on copies"
x ctr 300 python3 /h/neg.py /w/exp/full /w/neg /src/scripts/ledger-history-audit

echo "## 6. live guard + publish"
live after
check "postfiatd StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]
mkdir -p "$PUB"
for v in full pruned; do
  mkdir -p "$PUB/$v"
  cp "$WORK/w/exp/$v"/{blocks.json,chain_tip.raw.json,chain_tip.json,chain_tip.trailer,checkpoint-report.json,history_checkpoint.json} "$PUB/$v/"
done
( cd "$PUB" && sha256sum full/* pruned/* )
echo "# not published (size), hashes only:"; ( cd "$WORK/w/exp" && sha256sum full/blocks-cli.json full/blocks.append.jsonl pruned/blocks-cli.json pruned/blocks.append.jsonl )
check "no private key material in published exports" [ -z "$(grep -lE 'secret|private_key|seed' "$PUB"/full/* "$PUB"/pruned/* 2>/dev/null)" ]
echo "# cleanup: target dir and scratch (throwaway devnet keys) removed"
rm -rf "$HOME/.cache/$TGT" "$WORK"
echo "# task_4e7b review run end $(date -u +%FT%TZ) fails=$FAILS"
