#!/usr/bin/env bash
# Mutation check for alerts/evalwatch.tests.yml: the unmutated rule file must pass `promtool test rules`, and every
# mutant below (a threshold one step off, >= for >, a shorter/longer hold, a dropped guard, a changed function or
# template) must apply exactly once and make promtool report FAILED. Offline: pinned promtool image, --network none.
#   bash evalwatch/tests/mutants.sh              (from the repo root; exit 0 = all caught, 1 = a survivor, 2 = usage)
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
PROM_IMAGE="$(sed -n 's/^PROM_IMAGE="\(.*\)"$/\1/p' ci/run-local.sh)"
[ -n "$PROM_IMAGE" ] || { echo "no PROM_IMAGE in ci/run-local.sh" >&2; exit 2; }
read -ra DOCKER <<<"${CI_DOCKER:-docker}"  # e.g. CI_DOCKER="sudo docker"
for f in alerts/evalwatch.rules.yml alerts/evalwatch.tests.yml; do [ -f "$f" ] || { echo "missing $f" >&2; exit 2; }; done
W="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}")"; trap 'rm -rf "$W"' EXIT; chmod 755 "$W"
cp alerts/evalwatch.rules.yml alerts/evalwatch.tests.yml "$W/"; chmod 644 "$W"/*.yml
orig="$W/orig.yml"; cp "$W/evalwatch.rules.yml" "$orig"
pt() { "${DOCKER[@]}" run --rm --network none --entrypoint promtool -v "$W:/w:ro" -w /w "$PROM_IMAGE" test rules evalwatch.tests.yml 2>&1; }
# thresholds are read from the rule file itself, so the mutants follow a re-derived baseline
thr() { grep -oE "$1 > [0-9.]+\$" "$orig" | head -1 | sed -E 's/.* > //'; }
S="$(thr 'interval_seconds\{job="pft-prometheus"\}')"; K="$(grep -oE '/ prometheus_rule_group_interval_seconds\{job="pft-prometheus"\} > [0-9]+$' "$orig" | head -1 | sed -E 's/.* > //')"
M="$(thr '\[1h\]\)')"
if [ -z "$S" ] || [ -z "$K" ] || [ -z "$M" ]; then echo "could not read thresholds (S=$S K=$K M=$M)" >&2; exit 2; fi
mut=(
  "slow: >= instead of >|s/interval_seconds{job=\"pft-prometheus\"} > $S\$/interval_seconds{job=\"pft-prometheus\"} >= $S/"
  "slow: threshold +0.01|s/interval_seconds{job=\"pft-prometheus\"} > $S\$/interval_seconds{job=\"pft-prometheus\"} > $(awk -v s="$S" 'BEGIN { printf "%g", s + 0.01 }')/"
  "slow: hold 14m|/alert: PFTRuleGroupSlow/,/for:/s/for: 15m/for: 14m/"
  "slow: humanize for humanizePercentage|s/humanizePercentage/humanize/"
  "missed: >= instead of >|s/\[1h\]) > $M\$/[1h]) >= $M/"
  "missed: threshold +1|s/\[1h\]) > $M\$/[1h]) > $((M + 1))/"
  "missed: delta for increase|s/increase(/delta(/"
  "missed: 2h window|s/\[1h\]/[2h]/"
  "stale: threshold -1|s/interval_seconds{job=\"pft-prometheus\"} > $K\$/interval_seconds{job=\"pft-prometheus\"} > $((K - 1))/"
  "stale: threshold +1|s/interval_seconds{job=\"pft-prometheus\"} > $K\$/interval_seconds{job=\"pft-prometheus\"} > $((K + 1))/"
  "stale: guard >= 0|s/timestamp_seconds{job=\"pft-prometheus\"} > 0\$/timestamp_seconds{job=\"pft-prometheus\"} >= 0/"
  "stale: hold 9m|s/for: 10m/for: 9m/"
  "scrape slow: hold 16m|/alert: PFTScrapeSlow/,/for:/s/for: 15m/for: 16m/"
  "scrape slow: first job threshold +0.01|0,/^          scrape_duration_seconds{job=/s/^\(          scrape_duration_seconds{job=.*\) > \([0-9.]*\)\$/\1 > \2 + 0.01/"
  "scrape slow: catch-all disabled (> 999)|s/^\(          scrape_duration_seconds\) > [0-9.]*\$/\1 > 999/"
  "samples: >= for the first job|0,/^          scrape_samples_scraped{job=/s/^\(          scrape_samples_scraped{job=.*\) > /\1 >= /"
  "samples: hold 29m|s/for: 30m/for: 29m/"
  "samples: catch-all +1|/^          scrape_samples_scraped > /s/> \([0-9]*\)\$/> \1 + 1/"
)
fails=0
echo "mutants.sh - $(date -u +%FT%TZ) - promtool $PROM_IMAGE - rule file sha256 $(sha256sum "$orig" | cut -c1-64)"
out="$(pt)"; rc=$?
if [ "$rc" = 0 ] && grep -q SUCCESS <<<"$out"; then echo "CHECK ok   baseline: unmutated rule file passes (exit 0)"; else
  echo "CHECK FAIL baseline: unmutated rule file (exit $rc)"; printf '%s\n' "$out"; echo "RESULT FAIL fails=1"; exit 1; fi
for m in "${mut[@]}"; do
  name="${m%%|*}"; expr="${m#*|}"
  cp "$orig" "$W/evalwatch.rules.yml"; sed -i "$expr" "$W/evalwatch.rules.yml"
  n="$(diff "$orig" "$W/evalwatch.rules.yml" | grep -c '^>')"
  if [ "$n" != 1 ]; then echo "CHECK FAIL $name: applied to $n lines (must be exactly 1)"; fails=$((fails + 1)); continue; fi
  out="$(pt)"; rc=$?
  k="$(grep -c 'FAILED' <<<"$out")"
  if [ "$rc" != 0 ] && [ "$k" -ge 1 ]; then echo "CHECK ok   CAUGHT $name (exit $rc, $k FAILED: $(grep -m1 -oE 'alertname: [A-Za-z]+|[A-Za-z]+ rule' <<<"$out" | head -1))"
  else echo "CHECK FAIL SURVIVED $name (exit $rc)"; fails=$((fails + 1)); fi
done
echo "mutants: ${#mut[@]} defined"
echo "RESULT $([ "$fails" = 0 ] && echo PASS || echo FAIL) fails=$fails"
[ "$fails" = 0 ]
