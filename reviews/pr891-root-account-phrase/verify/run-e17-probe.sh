#!/usr/bin/env bash
# Supplementary E17 probe for the task_b6f9 verification: clone PR #891 head, cargo fetch (network), build
# postfiat-root-account (--network none, 4g), run probe_e17.py (--network none) with the frozen edge.py at /b.
set -uo pipefail
export TZ=UTC
S=$HOME/.cache/pr891/va1; B=$HOME/.cache/pr891/va1-bundle; T=$HOME/.cache/pr891/va1-tools
HEAD=c9170258bc912032f09c6a9b2d7052120953346e; PIN=e9fba4865b8449a5c88e0a3c84753cde89fe99f7
IMG=rust:1.95.0-bookworm
red() { sed -u "s|$B|<bundle>|g; s|$T|<tools>|g; s|$S|<scratch>|g; s|$HOME|<home>|g"; }
x() { printf '$'; printf ' %q' "$@" | red; echo; "$@" 2>&1 | red; rc=${PIPESTATUS[0]}; echo "# exit=$rc"; return $rc; }
box() { docker run -i --rm --network "$( [ "$1" = net ] && echo bridge || echo none )" --memory "$2" --memory-swap "$2" \
  --cpus 2 --user "$(id -u):$(id -g)" -e HOME="$S/home" -e CARGO_HOME="$S/cargo" -e RUSTUP_HOME="$S/rustup" -e PATH="$S/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
  -e CARGO_BUILD_JOBS=2 -e CARGO_INCREMENTAL=0 -e CARGO_PROFILE_TEST_DEBUG=0 -e CARGO_PROFILE_DEV_DEBUG=0 \
  -v "$S:$S" -v "$B:/b:ro" -v "$T:/t:ro" -w "$S/head" "$IMG" "${@:3}"; }
echo "supplementary E17 probe - $(date -u +%FT%TZ) - PR head $HEAD - bundle $PIN"
rm -rf "$S" "$B"; mkdir -p "$S/home" "$B"; chmod 755 "$S" "$B"
x git clone -q --no-checkout https://github.com/postfiatorg/postfiatl1v2.git "$S/head" || exit 1
x git -C "$S/head" fetch -q origin "pull/891/head" || exit 1
x git -C "$S/head" checkout -q "$HEAD" || exit 1
x git -C "$S/head" rev-parse HEAD
(cd "$HOME/work/postfiat-validator-installer" && git archive "$PIN" reviews/pr891-root-account-phrase/edge.py) | tar -x -C "$B" --strip-components=2
x sha256sum "$B/edge.py" "$T/probe_e17.py"
echo "edge.py at $PIN: $(cd "$HOME/work/postfiat-validator-installer" && git show "$PIN:reviews/pr891-root-account-phrase/edge.py" | sha256sum | cut -c1-64)"
x box net 2g sh -c 'mkdir -p "$CARGO_HOME" "$RUSTUP_HOME" && cp -a /usr/local/cargo/. "$CARGO_HOME/" && cp -a /usr/local/rustup/. "$RUSTUP_HOME/" && cargo fetch --locked -q' || exit 1
x box none 4g sh -c 'cargo build --locked -q -p postfiat-rpc-sdk --features new-devnet-accounts --bin postfiat-root-account && ls -l target/debug/postfiat-root-account' || exit 1
x box none 2g sh -c 'cd "$HOME" && python3 -I /t/probe_e17.py '"$S"'/head/target/debug/postfiat-root-account '"$S"'/head/docs/fixtures/wallets/recovery-phrase-vectors-v1.json'
rc=$?
echo "PROBE exit=$rc"
