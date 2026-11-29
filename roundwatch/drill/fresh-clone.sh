#!/usr/bin/env bash
# fresh-clone.sh: anonymous public clone of this repo at a commit, then the sha256 of every installed roundwatch file
# on BOTH hosts (read live: validator 6 files, sentry 4) against the clone, and the full test set from the clone:
# pytest (collector, wrapper, endpoint policy, install.sh), all mutants caught, generated promtool tests in sync,
# promtool check + test rules (local image, nothing pulled), ruff check + format, shellcheck. No host config is
# changed; the only network use is the clone.
#   bash roundwatch/drill/fresh-clone.sh SHA 2>&1 | tee LOG     (validator, agent user)
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache" rwclone.XXXXXX)"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
PROM_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-prometheus)"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$W#<clonedir>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | roundwatch fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}') | promtool image $PROM_IMAGE"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 3
must "git checkout -q $SHA && git rev-parse HEAD && git status --short | wc -l"

echo "== installed files on both hosts vs the clone (sha256)"
K="roundwatch/pft-roundwatch.sh roundwatch/roundwatch.py roundwatch/wsclient.py roundwatch/systemd/pft-roundwatch@.service roundwatch/systemd/pft-roundwatch-pull@.service roundwatch/systemd/pft-roundwatch-pull@.timer"
I="/usr/local/bin/pft-roundwatch /usr/local/lib/pft-roundwatch/roundwatch.py /usr/local/lib/pft-roundwatch/wsclient.py /etc/systemd/system/pft-roundwatch@.service /etc/systemd/system/pft-roundwatch-pull@.service /etc/systemd/system/pft-roundwatch-pull@.timer"
must "sha256sum $K | tee $W/clone.txt"
must "sudo -n sha256sum $I | tee $W/validator.txt"
must "R 'sha256sum $(echo "$I" | cut -d' ' -f1-4)' | tee $W/sentry.txt"
must "paste -d' ' <(cut -c1-64 $W/clone.txt) <(cut -c1-64 $W/validator.txt) <(awk '{print \$2}' $W/clone.txt) | awk '{print (\$1 == \$2 ? \"equal \" : \"DIFFERENT \") \$3}' | tee $W/v.cmp; ! grep -q DIFFERENT $W/v.cmp && echo 'validator: 6/6 installed files == clone'"
must "paste -d' ' <(head -4 $W/clone.txt | cut -c1-64) <(cut -c1-64 $W/sentry.txt) <(head -4 $W/clone.txt | awk '{print \$2}') | awk '{print (\$1 == \$2 ? \"equal \" : \"DIFFERENT \") \$3}' | tee $W/s.cmp; ! grep -q DIFFERENT $W/s.cmp && [ \$(wc -l < $W/s.cmp) = 4 ] && echo 'sentry: 4/4 installed files == clone'"

echo "== tests from the clone"
cd roundwatch || exit 3
must "TMPDIR=$W python3 -m pytest -q -p no:cacheprovider tests"
must "TEST_TMPDIR=$W python3 -I tests/mutate.py"
must "python3 tests/gen_rule_tests.py | cmp - ../alerts/roundwatch.tests.yml && echo 'roundwatch.tests.yml == generated'"
must "sudo -n docker run --rm -v \"\$PWD/../alerts:/w:ro\" -w /w --entrypoint promtool $PROM_IMAGE check rules roundwatch.rules.yml"
must "sudo -n docker run --rm -v \"\$PWD/../alerts:/w:ro\" -w /w --entrypoint promtool $PROM_IMAGE test rules roundwatch.tests.yml"
must "ruff check . && ruff format --check ."
must "shellcheck pft-roundwatch.sh install.sh drill/*.sh && echo 'shellcheck: clean'"
echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
