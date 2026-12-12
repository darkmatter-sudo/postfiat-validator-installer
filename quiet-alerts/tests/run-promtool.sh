#!/usr/bin/env bash
# run-promtool.sh: recorded promtool run for the quiet-alerts page set (step 1). Run from anywhere in the checkout.
# Usage: bash quiet-alerts/tests/run-promtool.sh [BASE_COMMIT]
#   1. promtool check rules on every alerts/*.rules.yml + slo/slo.rules.yml
#   2. promtool test rules on every alerts/*tests.yml (one container) and slo (if it has tests)
#   3. page-set assertion: the alertnames that can carry page="yes" (static label or label_replace) must equal
#      quiet-alerts/page-set.txt exactly
#   4. RED: the changed tests files run against BASE_COMMIT's rules (default 94ec991f, main before quiet-alerts);
#      they must FAIL there (the new holds, thresholds and page labels did not exist)
# Only throwaway containers (--rm --network none, read-only mounts) run; no live Prometheus/Alertmanager is touched.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
PROM_IMAGE="prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"
BASE="${1:-94ec991f7d2517f2cdd0554aa499f4196c56af29}"
CHANGED=(tests.yml aptrust.tests.yml authwatch.tests.yml dockerdisk.tests.yml fwaudit.tests.yml statewatch.tests.yml vulnscan.tests.yml)
for t in docker git python3 awk sort comm; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
rc=0
step() { echo; echo "\$ $*" | sed "s|$PWD|.|g"; "$@"; local r=$?; echo "(exit $r)"; return "$r"; }
prom() { docker run --rm --network none --entrypoint promtool -v "$1:/w:ro" -w /w "$PROM_IMAGE" "${@:2}"; }

echo "quiet-alerts promtool run - $(date -u +%FT%TZ)"
echo "HEAD $(git rev-parse HEAD) | working tree: $(git status --porcelain | wc -l) changed/untracked path(s)"
git status --porcelain | sed 's/^/    /'
echo "image: $PROM_IMAGE"

cd alerts || exit 2
RULES=(*.rules.yml)
TESTS=(*tests.yml)
echo; echo "alerts/: ${#RULES[@]} rules file(s), ${#TESTS[@]} tests file(s)"
step prom "$PWD" check rules "${RULES[@]}" >/tmp/qa-check.$$ 2>&1; r=$?
grep -E '^(Checking|  SUCCESS|  FAILED)|rules found|error' /tmp/qa-check.$$ | grep -c 'SUCCESS' | sed 's/^/  files with SUCCESS: /'
grep -E 'FAILED|error' /tmp/qa-check.$$; rm -f /tmp/qa-check.$$
echo "(check rules exit $r)"; [ "$r" = 0 ] || rc=1
step prom "$PWD" test rules "${TESTS[@]}" || rc=1
cd .. || exit 2
step prom "$PWD/slo" check rules slo.rules.yml || rc=1
[ -f slo/slo.tests.yml ] && { step prom "$PWD/slo" test rules slo.tests.yml || rc=1; }

echo; echo "== page set: alertnames that can carry page=\"yes\" (rules files) vs quiet-alerts/page-set.txt"
python3 -I - <<'PY' >/tmp/qa-pages.$$
import glob, yaml
for f in sorted(glob.glob("alerts/*.rules.yml") + ["slo/slo.rules.yml"]):
    for g in yaml.safe_load(open(f))["groups"]:
        for r in g["rules"]:
            if "alert" not in r:
                continue
            static = (r.get("labels") or {}).get("page") == "yes"
            dyn = '"page", "yes"' in r["expr"]
            if static or dyn:
                print("%s\t%s\t%s" % (r["alert"], f, "static" if static else "label_replace branch"))
PY
sed 's/^/  /' /tmp/qa-pages.$$
if diff <(cut -f1 /tmp/qa-pages.$$ | sort -u) <(grep -v '^#' quiet-alerts/page-set.txt | sort -u); then
  echo "  page set matches quiet-alerts/page-set.txt ($(cut -f1 /tmp/qa-pages.$$ | sort -u | wc -l) alertnames)"
else echo "  PAGE SET MISMATCH"; rc=1; fi
rm -f /tmp/qa-pages.$$

echo; echo "== RED: changed tests files against the rules at $BASE (must FAIL)"
red="$(mktemp -d /tmp/qa-red-XXXXXX)"; chmod 755 "$red"   # promtool runs as nobody in the container
for t in "${CHANGED[@]}"; do
  cp "alerts/$t" "$red/$t"
  rf="$(awk '/^rule_files:/{f=1;next} f&&/^ *- /{sub(/^ *- */,""); print; exit}' "alerts/$t")"
  [ -n "$rf" ] || { echo "  RED ERROR $t: no rule_files entry found"; rc=1; continue; }
  git show "$BASE:alerts/$rf" > "$red/$rf"
  out="$(prom "$red" test rules "$t" 2>&1)"; r=$?
  n="$(grep -c 'alertname:' <<<"$out")"
  # a RED only counts when promtool ran the tests and named failing evals (not a load/permission error)
  if [ "$r" != 0 ] && [ "$n" -gt 0 ]; then echo "  RED ok   $t vs $BASE:alerts/$rf -> exit $r, $n failing eval(s)"
  elif [ "$r" != 0 ]; then echo "  RED ERROR $t: exit $r without failing evals: $(head -1 <<<"$out")"; rc=1
  else echo "  RED MISS $t passes against $BASE (the change is not tested)"; rc=1; fi
done
# grader control: an UNCHANGED tests file must pass against the base rules (proves the RED setup itself can pass)
cp alerts/budget.tests.yml "$red/"; git show "$BASE:alerts/budget.rules.yml" > "$red/budget.rules.yml"
if prom "$red" test rules budget.tests.yml >/dev/null 2>&1; then echo "  CONTROL ok budget.tests.yml (unchanged) passes against $BASE"
else echo "  CONTROL FAIL: unchanged budget.tests.yml does not pass against $BASE - the RED harness is broken"; rc=1; fi
rm -rf "$red"
echo; echo "RESULT: $([ "$rc" = 0 ] && echo PASS || echo FAIL) (exit $rc)"
exit "$rc"
