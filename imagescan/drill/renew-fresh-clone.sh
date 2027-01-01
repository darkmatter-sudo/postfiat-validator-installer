#!/usr/bin/env bash
# Fresh anonymous clone check for the guarded accept renewal (task_6de7): clone the public repo at PIN, clean tree,
# logs/SHA256SUMS-task_6de7 validates, every install line (both hosts, install + --renew-timer) that live run 45 recorded for
# the three files carries the sha256 of the clone, the published logs end in RESULT fails=0 (45, 46) and hold no advisory IDs, shellcheck +
# ruff, the renewal tests and every imagescan test, the renewal mutants, promtool check + test (pinned image, no
# network), then an anonymous curl of every raw URL the submission cites (HTTP 200).
#   bash imagescan/drill/renew-fresh-clone.sh PIN 2>&1 | tee LOG
set -uo pipefail
PIN="${1:?usage: renew-fresh-clone.sh PIN}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(bash -o pipefail -c "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
for t in git curl sha256sum shellcheck ruff python3 docker; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
echo "imagescan accept renewal fresh-clone check at $PIN - $(date -u +%FT%TZ) - $(lsb_release -ds) | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2) | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
cd "$W" || exit 3
x "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo && cd repo && git checkout -q $PIN && git rev-parse HEAD && git status --short | wc -l"
check "anonymous clone at PIN, clean tree" "$(ok "$([ "$XRC" = 0 ] && [ "$(sed -n 1p <<<"$XOUT")" = "$PIN" ] && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && echo 0)")"
cd repo/imagescan || exit 3
x "cd logs && sha256sum -c SHA256SUMS-task_6de7"
check "SHA256SUMS-task_6de7: every log OK" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -c ': OK$' <<<"$XOUT")" = 7 ] && echo 0)")"
x "grep -oE 'installed /usr/local/(bin|lib/pft-imagescan)/[a-z_.-]+ \\(sha256 [0-9a-f]{64}\\)' logs/45-renew-live.log | sort | uniq -c; sha256sum pft-imagescan.sh imagescan_lib.py accept_renew.py"
ok3=0; for f in pft-imagescan.sh:bin/pft-imagescan imagescan_lib.py:lib/pft-imagescan/imagescan_lib.py accept_renew.py:lib/pft-imagescan/accept_renew.py; do
  s="$(sha256sum "${f%%:*}" | cut -c1-64)"; all="$(grep -c "installed /usr/local/${f#*:} (sha256 " logs/45-renew-live.log)"
  n="$(grep -c "installed /usr/local/${f#*:} (sha256 $s)" logs/45-renew-live.log)"
  echo "  ${f%%:*}: install lines $all, with the clone's sha256 $n"; { [ "$n" -ge 2 ] && [ "$n" = "$all" ]; } || ok3=1; done
check "clone == installed on both hosts: every install line of the 3 files in log 45 has the clone's sha256" "$ok3"
x "tail -1 logs/45-renew-live.log; tail -1 logs/46-renew-offline.log; grep -c '^CHECK ok' logs/45-renew-live.log; grep -c '^CHECK FAIL' logs/45-renew-live.log logs/46-renew-offline.log"
check "logs 45 + 46 end in RESULT fails=0, no CHECK FAIL" "$(ok "$([ "$(grep -cx 'RESULT fails=0' <<<"$XOUT")" = 2 ] && [ "$(grep -c ':0$' <<<"$XOUT")" = 2 ] && echo 0)")"
x "grep -cE '(CVE|DSA|DLA|GHSA|USN|OSV)-[0-9]' logs/4[0-6]*.log | grep -v ':0$' | wc -l; grep -c 'image=\"' logs/4[0-6]*.log | grep -v ':0$' | wc -l"
check "published logs: no advisory IDs, no per-image scan lines" "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = 0 ] && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && echo 0)")"
x "shellcheck -S warning -x pft-imagescan.sh install.sh drill/renew-live-run.sh drill/renew-offline.sh drill/renew-scratch.sh drill/renew-publish.sh && ruff check accept_renew.py imagescan_lib.py tests/test_accept_renew.py tests/mutate_renew.py && echo lint-clean"
check "shellcheck + ruff clean" "$(ok "$([ "$XRC" = 0 ] && echo 0)")"
export TEST_TMPDIR="$W"
x "python3 -m pytest -q -p no:cacheprovider tests/test_accept_renew.py | tail -1; python3 -m pytest -q -p no:cacheprovider tests | tail -1"
check "renewal tests 38 passed, every imagescan test 123 passed" "$(ok "$([ "$XRC" = 0 ] && grep -q '^38 passed' <<<"$XOUT" && grep -q '^123 passed' <<<"$XOUT" && echo 0)")"
x "python3 -u tests/mutate_renew.py | grep -E 'CONTROL|^RESULT'"
check "renewal mutants: all caught" "$(ok "$([ "$XRC" = 0 ] && grep -qE '^RESULT: PASS - 26/26 mutants caught, 0 missed, 0 not applied$' <<<"$XOUT" && echo 0)")"
x "cd ../alerts && docker run --rm --network none --entrypoint promtool -v \"\$PWD\":/w:ro -w /w prom/prometheus:v3.5.0 check rules imagescan.rules.yml && docker run --rm --network none --entrypoint promtool -v \"\$PWD\":/w:ro -w /w prom/prometheus:v3.5.0 test rules imagescan.tests.yml"
check "promtool check + test imagescan rules" "$(ok "$([ "$XRC" = 0 ] && grep -q SUCCESS <<<"$XOUT" && echo 0)")"
B="https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/$PIN"
x "for p in imagescan/accept_renew.py imagescan/README.md alerts/imagescan.rules.yml alerts/imagescan.tests.yml imagescan/tests/test_accept_renew.py imagescan/tests/mutate_renew.py imagescan/logs/45-renew-live.log imagescan/logs/46-renew-offline.log imagescan/logs/SHA256SUMS-task_6de7; do printf '%s %s\n' \$(curl -s -o /dev/null -w '%{http_code}' $B/\$p) \$p; done; printf '%s commit\n' \$(curl -s -o /dev/null -w '%{http_code}' https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/$PIN)"
check "anonymous HTTP 200 for every cited URL (10)" "$(ok "$([ "$(grep -c '^200 ' <<<"$XOUT")" = 10 ] && echo 0)")"
echo; echo "RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
