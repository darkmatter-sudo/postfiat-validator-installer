#!/usr/bin/env bash
# Fresh anonymous clone check for the consensus add-on (task_8e6c): clone the public repo at PIN, clean tree, the
# published sampler/exporter bytes equal the ones the logs recorded (baseline sha256, installed exporter sha256), logs
# 02 + 03 end in fails=0 with no CHECK FAIL, both baseline JSONL files cover >= 2 h with 0 failed samples, the logs
# carry no public IP/home path/user/host name, shellcheck + ruff, the consensus pytest suite, every promtool check/test
# + the page-set assertion (quiet-alerts/tests/run-promtool.sh), the alertcov rows of the three consensus alerts
# (open=0), digest-only routing, the GitHub CI check runs at PIN (anonymous API), then an anonymous curl of every raw
# URL the submission cites (HTTP 200).
#   bash consensus/drill/fresh-clone.sh PIN 2>&1 | tee LOG
set -uo pipefail
PIN="${1:?usage: fresh-clone.sh PIN}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
RH="$(ssh -o BatchMode=yes -o ConnectTimeout=10 relay hostname 2>/dev/null || hostname)"
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g; s#$RH#<relay>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(bash -o pipefail -c "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
for t in git curl jq sha256sum shellcheck ruff python3 docker; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
echo "consensus fresh-clone check at $PIN - $(date -u +%FT%TZ) - $(lsb_release -ds) | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2) | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
cd "$W" || exit 3
x "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo && cd repo && git checkout -q $PIN && git rev-parse HEAD && git status --short | wc -l"
check "anonymous clone at PIN, clean tree" "$(ok "$([ "$XRC" = 0 ] && [ "$(sed -n 1p <<<"$XOUT")" = "$PIN" ] && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && echo 0)")"
cd repo || exit 3
x "sha256sum consensus/sampler.py exporter/pft_exporter.py consensus/baseline_margin.py alerts/consensus.rules.yml alerts/consensus.tests.yml"
s_sampler="$(sha256sum consensus/sampler.py | cut -c1-64)"; s_exp="$(sha256sum exporter/pft_exporter.py | cut -c1-64)"
x "grep -c '$s_sampler' consensus/logs/01-baseline-start.log consensus/logs/02-baseline-summary.log; grep -cx '  $s_exp' consensus/logs/03-deploy.log"
check "clone bytes = recorded bytes: sampler.py sha256 in logs 01 + 02, exporter sha256 = installed exporter in log 03 (HEAD and /opt copy)" \
  "$(ok "$([ "$XRC" = 0 ] && [ "$(sed -n 3p <<<"$XOUT")" = 2 ] && ! grep -q ':0$' <<<"$XOUT" && echo 0)")"
x "tail -1 consensus/logs/02-baseline-summary.log; tail -1 consensus/logs/03-deploy.log; grep -c '^CHECK ok' consensus/logs/03-deploy.log; grep -c 'CHECK FAIL' consensus/logs/0[123]-*.log"
check "log 02 RESULT fails=0, log 03 PASS fails=0, no CHECK FAIL in any published log" \
  "$(ok "$(grep -qx 'RESULT fails=0' <<<"$XOUT" && grep -q 'PASS fails=0$' <<<"$XOUT" && [ "$(grep -c ':0$' <<<"$XOUT")" = 3 ] && echo 0)")"
x "python3 -I -c 'import json,sys
from datetime import datetime as d
for f in sys.argv[1:]:
    r=[json.loads(l) for l in open(f)]; t=[d.strptime(x[\"ts\"],\"%Y-%m-%dT%H:%M:%SZ\") for x in r]
    print(f, \"samples\", len(r), \"hosts\", sorted({x[\"host\"] for x in r}), \"failed\", sum(not x[\"ok\"] for x in r), \"first\", min(t).isoformat()+\"Z\", \"last\", max(t).isoformat()+\"Z\", \"hours %.3f\" % ((max(t)-min(t)).total_seconds()/3600))' consensus/logs/baseline-validator.jsonl consensus/logs/baseline-sentry.jsonl"
check "both nodes sampled >= 2 h, one host per file, 0 failed samples" \
  "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -cE "hosts \['(validator|sentry)'\] failed 0 .* hours (2\.[0-9]+|[3-9]\.[0-9]+)$" <<<"$XOUT")" = 2 ] && echo 0)")"
x "grep -nE '([0-9]{1,3}\\.){3}[0-9]{1,3}' consensus/logs/* | grep -vE '\\b(127\\.0\\.0\\.1|0\\.0\\.0\\.0)\\b' | grep -cE '\\b([0-9]{1,3}\\.){3}[0-9]{1,3}\\b'; grep -cE '/home/|/root/|$(hostname)|$RH|ntfy\\.sh/[a-z]|$(id -un)|\\+0[12]:?00' consensus/logs/* | grep -v ':0$' | wc -l"
check "published logs redacted: no IPv4 other than loopback/any, no home paths, host names, user, ntfy topic, local-TZ stamps" \
  "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = 0 ] && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && echo 0)")"
x "shellcheck -S warning -x consensus/record-summary.sh consensus/drill/deploy-run.sh && ruff check --config consensus/ruff.toml consensus/sampler.py consensus/baseline_margin.py consensus/tests/test_consensus.py && ruff check --isolated --select E4,E7,E9,F,W exporter/pft_exporter.py && echo lint-clean"
check "shellcheck + ruff clean (consensus/ruff.toml on the new Python; ruff default rules E4,E7,E9,F + W on the exporter, which has no ruff config of its own)" "$(ok "$([ "$XRC" = 0 ] && echo 0)")"
export TEST_TMPDIR="$W"
x "python3 -m pytest -q -p no:cacheprovider consensus/tests | tail -1"
check "consensus unit tests (exporter gauges valid/missing/null/non-numeric, sampler, margin): 33 passed" "$(ok "$([ "$XRC" = 0 ] && grep -q '^33 passed' <<<"$XOUT" && echo 0)")"
x "bash quiet-alerts/tests/run-promtool.sh | grep -E 'files with SUCCESS|FAILED|page set|^RESULT'; echo; docker run --rm --network none --entrypoint promtool -v \"\$PWD/alerts\":/w:ro -w /w prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06 test rules consensus.tests.yml"
check "promtool: every rules file checked + tested SUCCESS, page set = page-set.txt (no consensus alert pages), consensus.tests.yml SUCCESS" \
  "$(ok "$([ "$XRC" = 0 ] && grep -q '^RESULT: PASS' <<<"$XOUT" && grep -q 'page set matches quiet-alerts/page-set.txt' <<<"$XOUT" && grep -q '^  SUCCESS' <<<"$XOUT" && echo 0)")"
x "python3 -I alertcov/check_alertcov.py --rows | grep -E '^PFTConsensus|^open='"
check "alertcov: 3 consensus rows (firing, quiet, held, routing ok), open=0" \
  "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -c '^PFTConsensus.*held.*set(s) ok' <<<"$XOUT")" = 3 ] && grep -q '^open=0 ' <<<"$XOUT" && echo 0)")"
x "grep -c 'notify: digest' alerts/consensus.rules.yml; grep -cE '^ *page:' alerts/consensus.rules.yml; grep -c PFTConsensus quiet-alerts/page-set.txt"
check "digest-only: 3 notify=digest labels, no page label, not in the page set" \
  "$(ok "$([ "$(sed -n 1p <<<"$XOUT")" = 3 ] && [ "$(sed -n 2p <<<"$XOUT")" = 0 ] && [ "$(sed -n 3p <<<"$XOUT")" = 0 ] && echo 0)")"
x "curl -s 'https://api.github.com/repos/darkmatter-sudo/postfiat-validator-installer/commits/$PIN/check-runs?per_page=100' | jq -r '.check_runs[] | [.name, .status, .conclusion] | @tsv' | sort"
check "GitHub CI at PIN: every check run completed success" \
  "$(ok "$([ "$XRC" = 0 ] && [ -n "$XOUT" ] && ! grep -v $'\tcompleted\tsuccess$' <<<"$XOUT" | grep -q . && echo 0)")"
B="https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/$PIN"
URLS="exporter/pft_exporter.py consensus/sampler.py consensus/baseline_margin.py consensus/record-summary.sh consensus/drill/deploy-run.sh consensus/tests/test_consensus.py consensus/README.md alerts/consensus.rules.yml alerts/consensus.tests.yml alerts/prometheus.yml quiet-alerts/page-set.txt consensus/logs/01-baseline-start.log consensus/logs/02-baseline-summary.log consensus/logs/03-deploy.log consensus/logs/baseline-validator.jsonl consensus/logs/baseline-sentry.jsonl"
x "for p in $URLS; do printf '%s %s\n' \$(curl -s -o /dev/null -w '%{http_code}' $B/\$p) \$p; done; printf '%s commit\n' \$(curl -s -o /dev/null -w '%{http_code}' https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/$PIN)"
n=$(( $(wc -w <<<"$URLS") + 1 ))
check "anonymous HTTP 200 for every cited URL ($n)" "$(ok "$([ "$(grep -c '^200 ' <<<"$XOUT")" = "$n" ] && echo 0)")"
echo; echo "RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
