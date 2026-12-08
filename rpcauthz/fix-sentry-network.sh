#!/usr/bin/env bash
# Fix for the pft-rpcauthz `default_bridge` finding on a `docker run` node (the sentry): re-create the container
# on its own user-defined bridge network, so that unrelated containers on Docker's default bridge can no longer reach
# its RPC/WS ports. Docker isolates user-defined bridges from each other. Published host ports (the peer port behind
# nginx) are unchanged.
#
#   fix-sentry-network.sh plan      [--container NAME] [--network NET]    read-only: what apply would do
#   fix-sentry-network.sh apply --yes [--container NAME] [--network NET]
#   fix-sentry-network.sh rollback --yes [--container NAME]               back to the kept pre-fix container
#
# apply: refuses (exit 4) without an active pft-maint window (REQUIRE_MAINT=0 only for throwaway tests), when the
# image tag no longer resolves to the running image, or when the seccomp profile file differs from the running
# inline profile. Then: create NET -> stop (the container's own stop timeout) -> rename to NAME-prenet-<UTC> (kept,
# stopped) -> `docker run` with every option of the old container (seccomp/AppArmor/caps/read-only/tmpfs/limits/
# volumes/ports/env/log/restart) plus --network NET -> wait for server_state full (HEALTH_BUDGET s) -> compare the
# old and new run signatures: everything equal except the network. Any failure rolls back automatically.
# A recreate uses HostConfig.NetworkMode, so pft-seccomp/pft-apparmor/pft-coredump/pft-confine recreates keep NET.
# Egress filtering (pft-egress) is bound to the old network: re-apply it afterwards (see drill/fix-run.sh).
# Exit: 0 PASS / no change, 1 failed (rolled back), 2 rollback failed, 3 usage, 4 refused.
set -euo pipefail
DOCKER=${DOCKER:-docker}
CONTAINER=postfiatd-sentry
NET=pft-sentry-net
SECCOMP_FILE=${SECCOMP_FILE:-/etc/pft-seccomp/pft-postfiatd.json}
HEALTH_BUDGET=${HEALTH_BUDGET:-900}
REQUIRE_MAINT=${REQUIRE_MAINT:-1}
YES=0
log() { echo "$(date -u +%FT%TZ) $*"; }
die() { log "$1" >&2; exit "${2:-3}"; }

cmd=${1:-}
shift || true
while [ $# -gt 0 ]; do
	case "$1" in
	--container) CONTAINER=$2; shift 2 ;;
	--network) NET=$2; shift 2 ;;
	--yes) YES=1; shift ;;
	*) die "unknown argument $1" ;;
	esac
done
case "$cmd" in plan | apply | rollback) ;; *) sed -n '2,20p' "$0"; exit 3 ;; esac

inspect() { "$DOCKER" inspect "$1" | jq -c '.[0]'; }
# Everything that defines how the node runs, except name/network/start state. Seccomp compared as compact JSON.
sig() {
	jq -cS '{image: .Image, cmd: .Config.Cmd, entrypoint: .Config.Entrypoint, user: .Config.User, env: .Config.Env,
	  stop_timeout: .Config.StopTimeout, restart: .HostConfig.RestartPolicy, log: .HostConfig.LogConfig,
	  ports: .HostConfig.PortBindings, mounts: ([.Mounts[] | {Type, Name, Source, Destination, RW}] | sort_by(.Destination)),
	  cap_add: .HostConfig.CapAdd, cap_drop: .HostConfig.CapDrop, read_only: .HostConfig.ReadonlyRootfs,
	  tmpfs: .HostConfig.Tmpfs, pids: .HostConfig.PidsLimit, memory: .HostConfig.Memory, memory_swap: .HostConfig.MemorySwap,
	  cpu_shares: .HostConfig.CpuShares, memory_reservation: .HostConfig.MemoryReservation, nano_cpus: .HostConfig.NanoCpus,
	  ulimits: .HostConfig.Ulimits, shm: .HostConfig.ShmSize, init: .HostConfig.Init, privileged: .HostConfig.Privileged,
	  security_opt: ([.HostConfig.SecurityOpt[]? | if startswith("seccomp=") then "seccomp=" + (.[8:] | fromjson | tojson) else . end] | sort)}' <<<"$1"
}
inline_seccomp() { jq -r '.HostConfig.SecurityOpt[]? | select(startswith("seccomp=")) | .[8:]' <<<"$1"; }
# docker run args that re-create the container exactly (the recreate set of seccomp/pft-seccomp.sh run_args) with
# seccomp=FILE for an inline profile and --network NET. Image + cmd last.
run_args() { # INSPECT IMAGE_ENV_JSON SECCOMP_ARG
	jq -r --argjson ienv "$2" --arg sc "$3" --arg net "$NET" '
	"--name=\(.Name[1:])",
	"--restart=\(.HostConfig.RestartPolicy.Name)\(if .HostConfig.RestartPolicy.Name == "on-failure" then ":\(.HostConfig.RestartPolicy.MaximumRetryCount)" else "" end)",
	(if (.Config.StopTimeout // null) != null then "--stop-timeout=\(.Config.StopTimeout)" else empty end),
	(if (.Config.User // "") != "" then "--user=\(.Config.User)" else empty end),
	"--log-driver=\(.HostConfig.LogConfig.Type)",
	((.HostConfig.LogConfig.Config // {}) | to_entries[] | "--log-opt=\(.key)=\(.value)"),
	"--network=\($net)",
	((.HostConfig.PortBindings // {}) | to_entries[] | .key as $k | .value[]
	  | "--publish=\(if (.HostIp // "") != "" then .HostIp + ":" else "" end)\(.HostPort):\($k | sub("/tcp$"; ""))"),
	(.Mounts // [] | .[] | if .Type == "volume" then "--volume=\(.Name):\(.Destination)\(if .RW then "" else ":ro" end)"
	                       elif .Type == "bind" then "--volume=\(.Source):\(.Destination)\(if .RW then "" else ":ro" end)"
	                       else empty end),
	(.Config.Env // [] | map(select(. as $e | $ienv | index($e) | not)) | .[] | "--env=\(.)"),
	(.HostConfig.CapDrop // [] | .[] | "--cap-drop=\(.)"),
	(.HostConfig.CapAdd // [] | .[] | "--cap-add=\(.)"),
	(if .HostConfig.ReadonlyRootfs then "--read-only" else empty end),
	(.HostConfig.Tmpfs // {} | to_entries[] | "--tmpfs=\(.key):\(.value)"),
	(if (.HostConfig.PidsLimit // 0) > 0 then "--pids-limit=\(.HostConfig.PidsLimit)" else empty end),
	(if (.HostConfig.Memory // 0) > 0 then "--memory=\(.HostConfig.Memory)" else empty end),
	(if (.HostConfig.MemorySwap // 0) != 0 then "--memory-swap=\(.HostConfig.MemorySwap)" else empty end),
	(if (.HostConfig.CpuShares // 0) > 0 then "--cpu-shares=\(.HostConfig.CpuShares)" else empty end),
	(if (.HostConfig.MemoryReservation // 0) > 0 then "--memory-reservation=\(.HostConfig.MemoryReservation)" else empty end),
	(if (.HostConfig.NanoCpus // 0) > 0 then "--cpus=\(.HostConfig.NanoCpus / 1e9)" else empty end),
	(if (.HostConfig.ShmSize // 67108864) != 67108864 then "--shm-size=\(.HostConfig.ShmSize)" else empty end),
	(if .HostConfig.Init == true then "--init" else empty end),
	(.HostConfig.Ulimits // [] | .[] | "--ulimit=\(.Name)=\(.Soft):\(.Hard)"),
	(.HostConfig.SecurityOpt // [] | map(select(startswith("seccomp=") | not))[] | "--security-opt=\(.)"),
	(if $sc != "" then "--security-opt=seccomp=\($sc)" else empty end),
	.Config.Image, (.Config.Cmd // [])[]' <<<"$1"
}
state() { "$DOCKER" exec "$1" curl -s -m 5 -d '{"method":"server_info"}' http://127.0.0.1:5005 2>/dev/null | jq -r '.result.info.server_state // "?"' 2>/dev/null || echo "?"; }
wait_full() { # NAME -> 0 when full/proposing within HEALTH_BUDGET
	local t=0 s
	while [ "$t" -lt "$HEALTH_BUDGET" ]; do
		s=$(state "$1")
		case "$s" in full | proposing) log "$1 server_state=$s after ${t}s"; return 0 ;; esac
		sleep 10
		t=$((t + 10))
	done
	log "$1 not full after ${HEALTH_BUDGET}s (last state $s)"
	return 1
}
kept() { "$DOCKER" ps -a --format '{{.Names}}' | grep -E "^$CONTAINER-prenet-[0-9TZ]+\$" | sort | tail -1; }

do_rollback() {
	local old
	old=$(kept)
	[ -n "$old" ] || die "no kept $CONTAINER-prenet-* container" 2
	log "rollback: remove the new $CONTAINER, rename $old back, start it"
	"$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
	"$DOCKER" rename "$old" "$CONTAINER" || die "rename back failed" 2
	"$DOCKER" start "$CONTAINER" >/dev/null || die "start failed" 2
	wait_full "$CONTAINER" || die "rollback: not full" 2
	log "rollback RESULT: PASS ($CONTAINER on $(inspect "$CONTAINER" | jq -r '.HostConfig.NetworkMode'))"
}

case "$cmd" in
rollback)
	[ "$YES" = 1 ] || die "rollback needs --yes" 3
	do_rollback
	exit 0
	;;
esac

I=$(inspect "$CONTAINER") || die "container $CONTAINER not found" 3
[ "$(jq -r .State.Running <<<"$I")" = true ] || die "$CONTAINER is not running" 3
MODE=$(jq -r .HostConfig.NetworkMode <<<"$I")
log "$CONTAINER: network mode $MODE, networks $(jq -r '.NetworkSettings.Networks | keys | join(",")' <<<"$I")"
if [ "$MODE" = "$NET" ]; then
	log "$CONTAINER already on $NET - no change"
	exit 0
fi
case "$MODE" in bridge | default) ;; *) die "network mode $MODE is not the default bridge - not handled" 4 ;; esac
[ -z "$(jq -r '.Config.Labels["com.docker.compose.project"] // ""' <<<"$I")" ] || die "compose container: change the compose file instead" 4
TAG=$(jq -r .Config.Image <<<"$I")
[ "$("$DOCKER" image inspect -f '{{.Id}}' "$TAG" 2>/dev/null)" = "$(jq -r .Image <<<"$I")" ] \
	|| die "image tag $TAG no longer resolves to the running image - refusing (would change the image)" 4
SC=""
INL=$(inline_seccomp "$I")
if [ -n "$INL" ]; then
	if [ ! -f "$SECCOMP_FILE" ] || [ "$(jq -cS . "$SECCOMP_FILE")" != "$(jq -cS . <<<"$INL")" ]; then
		die "running inline seccomp profile != $SECCOMP_FILE - refusing" 4
	fi
	SC=$SECCOMP_FILE
fi
IENV=$("$DOCKER" image inspect "$TAG" | jq -c '.[0].Config.Env // []')
mapfile -t ARGS < <(run_args "$I" "$IENV" "$SC")
log "recreate: docker run -d $(printf '%s\n' "${ARGS[@]}" | sed -E 's/^(--env=[^=]*)=.*/\1=<value>/' | paste -sd' ')"
if [ "$cmd" = plan ]; then
	log "plan only - nothing changed"
	exit 0
fi
[ "$YES" = 1 ] || die "apply needs --yes" 3
if [ "$REQUIRE_MAINT" = 1 ]; then
	pft-maint active >/dev/null 2>&1 || die "no active pft-maint window - refusing" 4
fi
SIG0=$(sig "$I")
"$DOCKER" network inspect "$NET" >/dev/null 2>&1 \
	|| "$DOCKER" network create --driver bridge --label pft.purpose=rpcauthz-isolation "$NET" >/dev/null
log "network $NET: $("$DOCKER" network inspect -f '{{.Driver}} internal={{.Internal}}' "$NET")"
OLD="$CONTAINER-prenet-$(date -u +%Y%m%dT%H%M%SZ)"
log "stop $CONTAINER (stop timeout $(jq -r '.Config.StopTimeout // 10' <<<"$I")s), keep it as $OLD"
"$DOCKER" stop "$CONTAINER" >/dev/null
"$DOCKER" rename "$CONTAINER" "$OLD"
if ! "$DOCKER" run -d "${ARGS[@]}" >/dev/null; then
	log "docker run failed - rolling back"
	do_rollback || exit 2
	exit 1
fi
if ! wait_full "$CONTAINER"; then
	do_rollback || exit 2
	exit 1
fi
N=$(inspect "$CONTAINER")
SIG1=$(sig "$N")
if [ "$SIG0" != "$SIG1" ]; then
	log "signature differs in: $(jq -rn --argjson a "$SIG0" --argjson b "$SIG1" '[($a + $b) | keys[] | select($a[.] != $b[.])] | join(",")') - rolling back"
	do_rollback || exit 2
	exit 1
fi
log "signature: old == new ($(jq 'keys | length' <<<"$SIG1") fields incl. security_opt, mounts, ports, limits)"
log "new: network mode $(jq -r .HostConfig.NetworkMode <<<"$N"), networks $(jq -r '.NetworkSettings.Networks | keys | join(",")' <<<"$N"), ports $(jq -c '.HostConfig.PortBindings' <<<"$N")"
log "apply RESULT: PASS (pre-fix container kept stopped as $OLD for rollback)"
