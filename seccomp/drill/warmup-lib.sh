# warmup-lib.sh: what live-run.sh may read as pft-memtrend warm-up instead of a finding. Re-creating a node restarts
# its memtrend epoch; while EVERY node is "insufficient" (MIN_SPAN 6 h) there is no pft_memtrend_hours_to_limit series,
# so pft-rulecheck grades the two memtrend rules DEAD and PFTRuleDead{group="pft-memtrend"} fires (2026-12-02 repair).
# Sourced by live-run.sh and tests/run-tests.sh (env WARMUP_LIB).
# shellcheck shell=bash

# lines "CONTAINER STATE VALUE" of pft_memtrend_state -> rc 0 if at least one container is listed and every listed
# container is in state insufficient (no forecast anywhere). One container "ok" means the rules have a series: rc 1.
mt_warm() {
  awk 'NF == 3 { seen[$1] = 1; if ($2 == "insufficient" && $3 + 0 == 1) ins[$1] = 1 }
       END { n = 0; for (c in seen) { n++; if (!(c in ins)) exit 1 } exit (n > 0 ? 0 : 1) }' <<<"$1"
}

# pft-rulecheck journal output, WARM(0|1) -> rc 0 if RESULT OK, or WARM=1 and the only findings are DEAD rules of the
# pft-memtrend group (the RESULT line's DEAD count equals the pft-memtrend DEAD lines, so any other group's DEAD rule
# makes it differ; every other count 0). Anything else: rc 1. Only the LAST run is graded: `journalctl --since -1min`
# also returns the hourly timer's run when it fired just before (live-05 step 8, 18:17:22Z + 18:17:26Z: 4 DEAD lines
# against one RESULT's 2).
rulecheck_last() { awk '{ b = b $0 "\n" } /^RESULT / { last = b; b = "" } END { printf "%s", last }' <<<"$1"; }
rulecheck_ok() {
  local res n_mt n_dead
  set -- "$(rulecheck_last "$1")" "$2"
  res="$(grep -E '^RESULT ' <<<"$1" | tail -1)"
  case "$res" in "RESULT OK "*) return 0 ;; esac
  [ "$2" = 1 ] || return 1
  grep -qE '^DEAD +' <<<"$1" || return 1
  n_mt="$(grep -cE '^DEAD +pft-memtrend/' <<<"$1")"
  n_dead="$(sed -nE 's/.* DEAD ([0-9]+) .*/\1/p' <<<"$res")"
  [ -n "$n_dead" ] && [ "$n_dead" = "$n_mt" ] || return 1
  grep -qE 'LIVE [0-9]+ PARTIAL 0 DEAD [0-9]+ ERROR 0 IGNORED [0-9]+ \| textfiles: FRESH [0-9]+ STALE 0 MISSING 0 LEFTOVER 0 UNCONFIGURED 0 ' <<<"$res"
}

# drain lines "NAME{host=H,group=G} STATE" on stdin, WARM(0|1) -> the same lines without PFTRuleDead of the
# pft-memtrend group while WARM=1 (every other line, and every line while WARM=0, is kept)
drop_warm() {
  if [ "$1" = 1 ]; then grep -vE '^PFTRuleDead\{host=[^,}]*,group=pft-memtrend\} ' || true; else cat; fi
}
