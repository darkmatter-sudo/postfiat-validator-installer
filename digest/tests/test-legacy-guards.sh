#!/usr/bin/env bash
# The three per-add-on digest installs must not bring their own timer back unless LEGACY_DIGEST=1.
# Runs each install.sh with PATH shims (id -u = 0; systemctl/install/sed... recorded, nothing touches the host).
#   bash digest/tests/test-legacy-guards.sh   (repo root; TMPDIR must allow exec)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SB="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}" digest-guard.XXXXXX)"; trap 'rm -rf "$SB"' EXIT
fails=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fails=$((fails + 1)); }
mkdir -p "$SB/bin"
for t in systemctl install journalctl chmod chown mkdir rm; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$t" "$SB" > "$SB/bin/$t"
done
# shellcheck disable=SC2016  # expands in the shim, not here
printf '#!/bin/bash\n[ "$1" = -u ] && { echo 0; exit 0; }\nexec /usr/bin/id "$@"\n' > "$SB/bin/id"
chmod 755 "$SB"/bin/*
# self-check: the shims are the ones found
[ "$(PATH="$SB/bin:$PATH" command -v systemctl)" = "$SB/bin/systemctl" ] || { echo "ERROR shim not used"; exit 2; }
[ "$(PATH="$SB/bin:$PATH" id -u)" = 0 ] || { echo "ERROR id shim not used"; exit 2; }

for a in valwatch upstreamwatch; do
  : > "$SB/calls"
  out="$(PATH="$SB/bin:$PATH" bash "$REPO/$a/install.sh" --digest 2>&1 </dev/null)"; rc=$?
  if [ "$rc" -eq 3 ] && grep -q 'the daily digest is pft-digest now' <<< "$out" && [ ! -s "$SB/calls" ]; then
    ok "$a --digest refused (exit 3, no systemctl/install call)"
  else bad "$a --digest: rc=$rc calls=$(tr '\n' ';' < "$SB/calls") out=$out"; fi
  # control: the uninstall path still works without LEGACY_DIGEST
  : > "$SB/calls"
  PATH="$SB/bin:$PATH" bash "$REPO/$a/install.sh" --digest --uninstall > /dev/null 2>&1 </dev/null; rc=$?
  if [ "$rc" -eq 0 ] && grep -q "systemctl disable --now pft-$a-digest.timer" "$SB/calls"; then
    ok "$a --digest --uninstall still disables the old timer"
  else bad "$a --digest --uninstall: rc=$rc calls=$(tr '\n' ';' < "$SB/calls")"; fi
done
# authwatch: the guard is inside --pull; check the source branch (the pull path needs a live peer)
src="$REPO/authwatch/install.sh"
n_enable="$(grep -c 'enable --now pft-authwatch-digest.timer' "$src")"
if [ "$n_enable" -eq 1 ] && grep -B1 'enable --now pft-authwatch-digest.timer' "$src" | grep -q 'LEGACY_DIGEST:-}" = 1'; then
  ok "authwatch: the only digest-timer enable sits under LEGACY_DIGEST=1"
else bad "authwatch: enable lines=$n_enable, guard not directly above"; fi
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
