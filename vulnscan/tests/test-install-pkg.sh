#!/usr/bin/env bash
# Offline test for install.sh --oscap-package (which package ships oscap on this release): a stub apt-cache answers
# `policy PKG` like Ubuntu 22.04 (libopenscap8 only) or 24.04 (openscap-scanner only; libopenscap8 is gone).
# No root; nothing on the host changes.   bash vulnscan/tests/test-install-pkg.sh [INSTALL_SH]
# Prints one PASS/FAIL line per assertion and "RESULT: N/M passed"; exit 0 only if all passed.
# shellcheck disable=SC2016  # check() eval()s its single-quoted condition
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
I="${1:-$HERE/../install.sh}"
T="$(mktemp -d -p "${TEST_TMPDIR:-$HOME/.cache}")"; trap 'rm -rf "${T:?}"' EXIT
pass=0; total=0
check() { total=$((total + 1)); if (eval "$2"); then pass=$((pass + 1)); printf 'PASS %s\n' "$1"; else printf 'FAIL %s\n' "$1"; fi; }
# stub apt-cache: `policy PKG` prints a candidate for each package listed in $T/have (real apt-cache output shapes)
cat > "$T/apt-cache" <<STUB
#!/bin/bash
[ "\$1" = policy ] || exit 9
if grep -qx "\$2" "$T/have"; then printf '%s:\n  Installed: (none)\n  Candidate: 1.0-1\n  Version table:\n' "\$2"
  [ -e "$T/long" ] && for i in \$(seq 1 4000); do printf '     1.0-%s 500\n        500 http://archive.example/ubuntu x/universe amd64 Packages\n' "\$i"; done
elif grep -qx "\$2:none" "$T/have"; then printf '%s:\n  Installed: (none)\n  Candidate: (none)\n' "\$2"; fi
exit 0
STUB
chmod 755 "$T/apt-cache"
pkg() { printf '%s\n' "$@" > "$T/have"; PFT_VS_APT_CACHE="$T/apt-cache" bash "$I" --oscap-package > "$T/out" 2> "$T/err"; echo $? > "$T/rc"; }
rc() { [ "$(cat "$T/rc")" = "$1" ]; }
out() { [ "$(cat "$T/out")" = "$1" ]; }
pkg libopenscap8
check "22.04 (libopenscap8 only): libopenscap8" 'rc 0 && out libopenscap8'
pkg openscap-scanner
check "24.04 (openscap-scanner only): openscap-scanner" 'rc 0 && out openscap-scanner'
pkg libopenscap8:none openscap-scanner
check "libopenscap8 listed with Candidate: (none): openscap-scanner" 'rc 0 && out openscap-scanner'
pkg libopenscap8 openscap-scanner
check "both available: libopenscap8 first (the 22.04 package, unchanged)" 'rc 0 && out libopenscap8'
touch "$T/long"; pkg libopenscap8
check "long version table after Candidate (real apt-cache shape, > 64 KiB): still libopenscap8 (no SIGPIPE under pipefail)" 'rc 0 && out libopenscap8'
rm -f "$T/long"
pkg nothing
check "control: neither available -> exit 4 with the reason, nothing on stdout" 'rc 4 && out "" && grep -q "no OpenSCAP package" "$T/err"'
PFT_VS_APT_CACHE="$T/apt-cache" bash "$I" --oscap-package --host x > "$T/out" 2> "$T/err"; echo $? > "$T/rc"
check "control: --oscap-package with other arguments is not the query mode (refused before any change: not root)" '[ "$(id -u)" = 0 ] || { rc 3 && grep -q "run as root" "$T/err"; }'
echo "RESULT: $pass/$total passed"
[ "$pass" = "$total" ]
