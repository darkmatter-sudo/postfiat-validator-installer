#!/usr/bin/env bash
# Fresh anonymous clone of the public repo at PIN, then every silencewatch test from the clone:
# sha256 of the key files, pytest, the 14 mutants, promtool check + test of the rules, shellcheck, ruff.
#   bash silencewatch/drill/fresh-clone.sh PIN 2>&1 | tee LOG        (no login, no host change; needs docker for promtool)
#   URL=file:///path/to/repo bash silencewatch/drill/fresh-clone.sh PIN   (dry run against a local commit)
set -uo pipefail
PIN="${1:?usage: fresh-clone.sh PIN}"
URL="${URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.16.0}"
export TZ=UTC GIT_TERMINAL_PROMPT=0
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
red() { sed -E "s#$W#<clone>#g; s#$HOME#~#g"; }
FAILS=0
x() { echo "\$ $*" | red; out="$(eval "$*" 2>&1)"; rc=$?; printf '%s\n' "$out" | red | sed 's/^/  /'; echo "  (exit $rc)"; return $rc; }
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
echo "silencewatch fresh clone - $(date -u +%FT%TZ) - pin $PIN - $(python3 --version) - $(shellcheck --version | sed -n 2p) - ruff $(ruff --version | cut -d' ' -f2)"
x "git -c credential.helper= clone -q '$URL' '$W/repo' && git -C '$W/repo' -c advice.detachedHead=false checkout -q '$PIN' && git -C '$W/repo' rev-parse HEAD"
check "anonymous clone + checkout of the pin" "$([ "$(tail -1 <<<"$out")" = "$PIN" ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "fresh clone done: clone failed -> FAIL"; exit 1; }
cd "$W/repo" || exit 1
x "git log -1 --format='%H %ad %an' --date=iso-strict"
x "sha256sum silencewatch/silencewatch.py silencewatch/install.sh silencewatch/systemd/* silencewatch/tests/*.py silencewatch/drill/*.sh alerts/silencewatch.rules.yml alerts/silencewatch.tests.yml"
x "python3 -m pytest -q -p no:cacheprovider silencewatch/tests"
check "pytest known-answer suite (rc 0, 0 failed)" "$([ "$rc" = 0 ] && grep -qE '^[0-9]+ passed' <<<"$(tail -1 <<<"$out")" && echo 0 || echo 1)"
x "python3 -I silencewatch/tests/mutants.py"
check "every mutant killed by its named test (rc 0, 0 SURVIVED/STALE)" "$([ "$rc" = 0 ] && ! grep -qE 'SURVIVED|STALE' <<<"$out" && echo 0 || echo 1)"
x "docker run --rm -v '$W/repo/alerts:/w:ro' -w /w --entrypoint promtool '$PROM_IMAGE' check rules silencewatch.rules.yml"
check "promtool check rules" "$rc"
x "docker run --rm -v '$W/repo/alerts:/w:ro' -w /w --entrypoint promtool '$PROM_IMAGE' test rules silencewatch.tests.yml"
check "promtool test rules (SUCCESS)" "$([ "$rc" = 0 ] && grep -q SUCCESS <<<"$out" && echo 0 || echo 1)"
x "shellcheck silencewatch/install.sh silencewatch/drill/*.sh"
check "shellcheck clean" "$rc"
x "cd silencewatch && ruff check . && ruff format --check ."
check "ruff check + format clean" "$rc"
echo; echo "fresh clone done $(date -u +%FT%TZ): fails=$FAILS -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
