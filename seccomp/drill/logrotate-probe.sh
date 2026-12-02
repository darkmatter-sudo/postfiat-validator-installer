#!/usr/bin/env bash
# logrotate-probe: reproduce the image's cron.daily/cron.monthly error paths in a THROWAWAY container (never execs
# into a live one). The container uses the running node's image ID and its live confinement (read with docker
# inspect: read-only rootfs, cap drop/add, no-new-privileges, AppArmor label, tmpfs, user, pids limit), --network
# none and no volumes. Before the jobs run, /var/lib/logrotate/status (a tmpfs, empty at every start) is seeded with
# last month's date, so logrotate attempts the monthly rotations it attempts live on the 1st; they fail on the
# read-only rootfs and the job's error path runs logger(1).
#   sudo bash seccomp/drill/logrotate-probe.sh MODE PROFILE [CONTAINER]
#   MODE errno: PROFILE as given (the shipped/installed one): prints the job output and every type=SECCOMP record
#               of the probe's processes (errno answers, code=0x50000).
#   MODE log:   PROFILE with defaultAction SCMP_ACT_LOG: every syscall the profile does not allow is allowed and
#               logged (code=0x7ffc0000), so one run enumerates all missing names of the error paths (census).
# Exit 0 when the jobs ran and the probe's records were read; the verdict lines say what was seen.
set -uo pipefail
MODE="${1:-}"; PROF="${2:-}"; CT="${3:-postfiatd}"
case "$MODE" in errno|log) ;; *) echo "usage: logrotate-probe.sh errno|log PROFILE [CONTAINER]" >&2; exit 3 ;; esac
[ -r "$PROF" ] || { echo "profile not readable: $PROF" >&2; exit 3; }
[ "$(id -u)" = 0 ] || { echo "run as root (docker + audit.log)" >&2; exit 3; }
AUDIT="${AUDIT_LOG:-/var/log/audit/audit.log}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

ins="$(docker inspect "$CT" 2>/dev/null)" || { echo "no container $CT" >&2; exit 2; }
img="$(jq -r '.[0].Image' <<<"$ins")"
# live confinement -> docker run flags (seccomp is replaced by PROF; mounts and networking are not copied)
mapfile -t conf < <(jq -r '.[0].HostConfig as $h | .[0].Config as $c |
  (if $h.ReadonlyRootfs then "--read-only" else empty end),
  ($h.CapDrop // [] | .[] | "--cap-drop=\(.)"), ($h.CapAdd // [] | .[] | "--cap-add=\(.)"),
  ($h.SecurityOpt // [] | .[] | select(startswith("seccomp=") | not) | "--security-opt=\(.)"),
  ($h.Tmpfs // {} | to_entries[] | "--tmpfs=\(.key):\(.value)"),
  (if ($c.User // "") != "" then "--user=\($c.User)" else empty end),
  (if ($h.PidsLimit // 0) > 0 then "--pids-limit=\($h.PidsLimit)" else empty end)' <<<"$ins")

if [ "$MODE" = log ]; then
  jq '.defaultAction = "SCMP_ACT_LOG" | del(.defaultErrnoRet)' "$PROF" > "$tmp/profile.json"
else
  cp "$PROF" "$tmp/profile.json"
fi
want_code=0x50000; [ "$MODE" = log ] && want_code=0x7ffc0000
name="pft-scprobe-$MODE-$$"

# job script run as the container's entrypoint: seed last month's rotation date, then the image's own crontab lines
cat > "$tmp/job.sh" <<'EOF'
last="$(date -u -d "$(date -u +%Y-%m-01) -1 day" +%Y-%-m-%-d)"
umask 077  # logrotate writes its state 0600 live (chmod is not allowed by the AppArmor profile)
{ echo 'logrotate state -- version 2'
  for f in /var/log/btmp /var/log/wtmp /var/log/dpkg.log /var/log/alternatives.log /var/log/apt/term.log /var/log/apt/history.log; do
    echo "\"$f\" $last-6:25:1"; done; } > /var/lib/logrotate/status
echo "seeded /var/lib/logrotate/status with $last"
cd / && run-parts --report /etc/cron.daily; echo "cron.daily run-parts exit $?"
cd / && run-parts --report /etc/cron.monthly; echo "cron.monthly run-parts exit $?"
/usr/bin/logger -t pft-scprobe "error-path check"; echo "logger (the error path's own call) exit $?"
EOF

echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | probe mode=$MODE (throwaway, --network none, --rm, no volumes)"
echo "# image $img (= running $CT)"
echo "# profile sha256 $(sha256sum < "$PROF" | cut -c1-64) as given; run with sha256 $(sha256sum < "$tmp/profile.json" | cut -c1-64) (defaultAction $(jq -r .defaultAction "$tmp/profile.json"))"
echo "# live confinement copied from $CT: ${conf[*]}"
t0="$(date +%s)"
# the job goes inline (sh -c): the AppArmor profile does not let the container read a bind-mounted script
echo "\$ docker run --rm --network none --name $name <confinement> --security-opt seccomp=profile.json --entrypoint /bin/sh IMAGE -c \"\$(cat job.sh)\""
sed 's/^/  > /' "$tmp/job.sh"
docker run --rm --network none --name "$name" "${conf[@]}" --security-opt "seccomp=$tmp/profile.json" \
  --entrypoint /bin/sh "$img" -c "$(cat "$tmp/job.sh")" > "$tmp/out" 2>&1
echo "(container exit $?)"; sed 's/^/  | /' "$tmp/out"
sleep 2; t1="$(date +%s)"
# records of the probe: in [t0, t1], wanted code, comm not the node itself (the live node shares the AppArmor label)
awk -v t0="$t0" -v t1="$t1" -v code="$want_code" '
  index($0, "type=SECCOMP ") && index($0, " code=" code) && match($0, /audit\([0-9]+/) {
    t = substr($0, RSTART + 6, RLENGTH - 6) + 0; if (t < t0 || t > t1) next
    if (index($0, "comm=\"postfiatd\"")) next
    s = "?"; if (match($0, /SYSCALL=[A-Za-z0-9_]+/)) s = substr($0, RSTART + 8, RLENGTH - 8)
    c = "?"; if (match($0, /comm="[^"]*"/)) c = substr($0, RSTART + 6, RLENGTH - 7)
    e = "?"; if (match($0, /exe="[^"]*"/)) e = substr($0, RSTART + 5, RLENGTH - 6)
    n[s "\t" c "\t" e]++ }
  END { for (k in n) print n[k] "\t" k }' "$AUDIT" | sort -k2 > "$tmp/rec.tsv"
echo "== type=SECCOMP code=$want_code records of the probe ($(wc -l < "$tmp/rec.tsv") distinct; count syscall comm exe)"
sed 's/^/  /' "$tmp/rec.tsv"
if [ "$MODE" = log ]; then
  echo "== census: syscalls the profile does not allow, used on these paths: $(cut -f2 "$tmp/rec.tsv" | sort -u | grep -v '^clone3$' | paste -sd' ')"
fi
grep -q '^cron.daily run-parts exit' "$tmp/out" || { echo "RESULT: FAIL - the jobs did not run"; exit 1; }
echo "RESULT: probe ran, $(awk '{s+=$1} END {print s+0}' "$tmp/rec.tsv") records ($MODE)"
