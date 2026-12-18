#!/usr/bin/env bash
# One host's half of the vanished-container race drill (task_a8c87cd5): N `pft-rollbackgc collect` runs while CHURN
# loops start throwaway `docker run --rm --network none IMAGE true` containers, so containers keep vanishing between
# the collect's `docker ps` and `docker inspect`. Run as root on the host, from race-run.sh:
#   sudo bash race-collect.sh N CHURN IMAGE [HELPER]
# HELPER (optional) = PFT_RBGC_HELPER for the installed wrapper (DRY runs: the repo helper instead of the installed
# one). Every collect writes into a private scratch textfile dir (never the exporter's dir, so the live textfile and
# its alerts are not touched) and is graded on its exit code, the scratch file's mtime (fresh), up and
# vanished_containers. The churn containers carry the name prefix pft-race-<pid>- and must all be gone afterwards.
# Output: one COLLECT line per run, then RACE_SUMMARY. Exit 0 = ran (grading is the caller's job), 3 = usage/setup.
set -uo pipefail
N="${1:?N}"; CHURN="${2:?CHURN}"; IMAGE="${3:?IMAGE}"; HELPER="${4:-}"
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 3; }
[[ "$N" =~ ^[1-9][0-9]{0,2}$ && "$CHURN" =~ ^[1-8]$ ]] || { echo "bad N/CHURN" >&2; exit 3; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "image $IMAGE not present (pull nothing: use a baselined image)" >&2; exit 3; }
command -v pft-rollbackgc >/dev/null || { echo "pft-rollbackgc not installed" >&2; exit 3; }
D="$(mktemp -d /var/tmp/pft-rbgc-race.XXXXXX)" || exit 3
STOP="$D/stop"; CNT="$D/churn.count"; PFX="pft-race-$$-"
cleanup() { touch "$STOP"; wait; rm -rf "$D"; }
trap cleanup EXIT
churn() { # loop $1: start throwaway containers until $STOP exists; one line per started container in $CNT
  local k=0
  while [ ! -e "$STOP" ]; do
    k=$((k + 1))
    docker run --rm --network none --name "$PFX$1-$k" "$IMAGE" true >/dev/null 2>&1 && echo x >> "$CNT"
  done
}
for i in $(seq 1 "$CHURN"); do churn "$i" & done
sleep 3
fails=0; up0=0; stale=0; vcol=0; vtot=0
for i in $(seq 1 "$N"); do
  t0="$(date +%s)"
  if [ -n "$HELPER" ]; then err="$(PFT_RBGC_TEXTFILE_DIR="$D" PFT_RBGC_HELPER="$HELPER" pft-rollbackgc collect 2>&1 >/dev/null)"; rc=$?
  else err="$(PFT_RBGC_TEXTFILE_DIR="$D" pft-rollbackgc collect 2>&1 >/dev/null)"; rc=$?; fi
  f=""; for g in "$D"/pft_rollbackgc_*.prom; do [ -e "$g" ] && f="$g" && break; done
  up="$(sed -n 's/^pft_rollbackgc_up{[^}]*} //p' "$f" 2>/dev/null)"
  van="$(sed -n 's/^pft_rollbackgc_vanished_containers{[^}]*} //p' "$f" 2>/dev/null)"
  fresh=no; [ -n "$f" ] && [ "$(stat -c %Y "$f")" -ge "$t0" ] && fresh=yes
  [ "$rc" = 0 ] || fails=$((fails + 1))
  [ "${up:-x}" = 1 ] || up0=$((up0 + 1))
  [ "$fresh" = yes ] || stale=$((stale + 1))
  if [ "${van:-0}" -gt 0 ] 2>/dev/null; then vcol=$((vcol + 1)); vtot=$((vtot + van)); fi
  printf 'COLLECT %02d rc=%s up=%s vanished=%s fresh=%s%s\n' "$i" "$rc" "${up:-none}" "${van:-absent}" "$fresh" \
    "${err:+ err=$(printf '%s' "$err" | tr '\n' ' ' | cut -c1-160)}"
  rm -f "$D"/pft_rollbackgc_*.prom
done
touch "$STOP"; wait
started="$(wc -l < "$CNT" 2>/dev/null || echo 0)"
sleep 2
left="$(docker ps -a --filter "name=^$PFX" -q | wc -l)"
echo "RACE_SUMMARY collects=$N fails=$fails up0=$up0 stale=$stale vanished_collects=$vcol vanished_total=$vtot churn_started=$started leftover=$left"
