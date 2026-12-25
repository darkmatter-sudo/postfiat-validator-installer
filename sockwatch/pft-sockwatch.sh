#!/usr/bin/env bash
# pft-sockwatch - listening-socket and outbound-connection drift between audits.
#
#   sudo pft-sockwatch snapshot [--reset]            record the current sockets as the baseline (root-owned JSON)
#   sudo pft-sockwatch check [--json] [--textfile] [--redact] [--notify]
#                                                    compare the current sockets with the baseline
#   sudo pft-sockwatch pull                          validator: copy the peer's textfile (PULL_SSH in the env file)
#   pft-sockwatch version
#
# Exit codes: 0 no drift (snapshot: written or unchanged), 1 drift findings, 2 preflight/usage error (missing
# ss/jq/nsenter/docker, no baseline, baseline or allowlist not root-owned / malformed, bad ISOLATED_NS, not root).
#
# What is collected (read-only): `ss -l` (TCP + UDP listeners) and `ss state established` (TCP) in the host network
# namespace and, through `nsenter -t PID -n`, in the namespace of every running container that has its own (bridge
# networks; host-network containers are the host namespace). Bind addresses are reduced to a scope - loopback
# (127/8, ::1, ::ffff:127/104, %lo) < address (one specific address) < wildcard (0.0.0.0, ::, *) - and are never
# stored or printed.
#
# Isolated namespaces (ISOLATED_NS=skip, the default): a container namespace whose only interface is lo (read from
# /proc/PID/net/dev; e.g. `docker run --network none`) cannot be reached from, or reach, anything outside it, so its
# listeners and outbound flows are left out of the comparison - on both sides, so baseline entries of that namespace
# are not reported GONE either - and each such namespace prints one INFO line with its listener count
# (pft_sockwatch_isolated_ns_skipped). The classification is made on every run: a namespace that gains any other
# interface is compared again from that check on. An unreadable interface list counts as "not isolated" (watched).
# The host namespace is always watched. ISOLATED_NS=watch compares every namespace, as version 1 did.
#
# Ownerless outbound re-sample (OUTBOUND_RESAMPLE_SECS, default 2, 0 = off): `ss -p` shows no owner (proc "-") for a
# connection whose process has already closed it while the kernel still lists it as established - a short-lived
# ssh/curl caught mid-teardown. Before comparing, check waits OUTBOUND_RESAMPLE_SECS once and re-reads `ss state
# established` in each namespace that has an ownerless outbound row whose class is not in the baseline. A flow
# (namespace + local port + remote address + remote port, kept in memory only) that is gone in the re-sample is
# dropped: one INFO line per class, pft_sockwatch_transient_outbound_dropped = dropped flows. A class is dropped only
# when every one of its flows is gone; a flow still present (any owner) stays an UNEXPECTED_OUTBOUND finding. Owned
# rows are never re-sampled. A failing re-sample drops nothing (WARN line, findings kept: fail closed).
#
#   listener key  ns|proto|port|proc      (proc = the socket owner's comm, "-" if none)
#   outbound key  ns|tcp|remote-port|proc (established, local port is not a listener in that ns, remote not loopback)
#
# Findings (one per key):
#   NEW_LISTENER         listener key not in the baseline
#   WIDENED_BIND         listener key in the baseline, scope now wider (loopback -> address/wildcard, address -> wildcard)
#   GONE_LISTENER        listener key in the baseline, not listening now
#   UNEXPECTED_OUTBOUND  outbound key not in the baseline
# A finding matched by the allowlist is counted as allowlisted, not reported. Finding IDs are sw-<12 hex> of
# sha256(host salt | class | key): stable across runs and re-snapshots on one host, not reversible to a port.
#
# snapshot is idempotent: the same sockets give a byte-identical baseline, which is then left untouched
# ("unchanged"). Outbound classes are merged into the existing baseline (an outbound class seen once stays expected
# when no such connection is open at snapshot time); --reset replaces them with only the current ones.
#
# Config: /etc/pft-sockwatch.env (KEY=VALUE, root-owned): HOST_LABEL (validator), STATE_DIR (/var/lib/pft-sockwatch),
#   ALLOW (/etc/pft-sockwatch.allow), ALLOW_D (ALLOW + ".d"), TEXTFILE_DIR (/var/lib/pft-exporter/textfile), CONTAINERS (auto|none),
#   ISOLATED_NS (skip|watch, default skip), OUTBOUND_RESAMPLE_SECS (0-30, default 2; 0 = no re-sample),
#   PUBLIC_PORTS ("22 2559": printed as-is by --redact, every other port prints as <port>),
#   NOTIFY_SERVER (https://ntfy.sh), NOTIFY_TOPIC (empty = --notify does nothing), NOTIFY_PREFIX (e.g. [DRILL]),
#   pull: PEER_LABEL (sentry), PULL_SSH (command line that runs `cat` on the peer), PULL_TIMEOUT (30),
#   REMOTE_DIR (/var/lib/pft-exporter/textfile).
# Allowlist lines (`*` matches anything; SCOPE = widest allowed scope, default wildcard; ns= limits to one namespace):
#   listen   PROTO PORT PROC [loopback|address|wildcard] [ns=NAME]
#   outbound tcp   PORT PROC [ns=NAME]
# Drop-ins: every ALLOW_D/*.allow file (same line format) is read after ALLOW, in C-locale name order, so an add-on
# can ship and remove its own lines without editing ALLOW. Other names (README, *.allow.bak, *.dpkg-old, dotfiles)
# are ignored; a missing or empty ALLOW_D is fine. The directory and every drop-in must be owned by root and not
# group/world-writable, and a drop-in must be a regular file (no symlink): anything else is exit 2, as is a malformed
# line in any file (reported as FILE:LINE: reason). Rules from all files are one set: order changes nothing but
# which error is reported first.
# shellcheck disable=SC2016 # jq programs are single-quoted on purpose
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C TZ=UTC
VERSION=1
CONF="${SW_CONF:-/etc/pft-sockwatch.env}"
OWNER_UID="${SW_OWNER_UID:-0}"   # tests run unprivileged with their own uid
PROC="${SW_PROC:-/proc}"          # tests point this at a fake tree of <pid>/ns/net links
SS="${SS:-ss}"; JQ="${JQ:-jq}"; NSENTER="${NSENTER:-nsenter}"; DOCKER="${DOCKER:-docker}"
SLEEP="${SLEEP:-sleep}"           # tests record the re-sample wait through a stub

conf_get() { # KEY DEFAULT
  local v=""
  [ -f "$CONF" ] && v="$(sed -n "s/^$1=//p" "$CONF" | tail -1)"
  v="${v#\"}"; v="${v%\"}"
  printf '%s' "${v:-$2}"
}
HOST_LABEL="$(conf_get HOST_LABEL validator)"
STATE_DIR="$(conf_get STATE_DIR /var/lib/pft-sockwatch)"
ALLOW="$(conf_get ALLOW /etc/pft-sockwatch.allow)"
ALLOW_D="$(conf_get ALLOW_D "$ALLOW.d")"
TEXTFILE_DIR="$(conf_get TEXTFILE_DIR /var/lib/pft-exporter/textfile)"
CONTAINERS="$(conf_get CONTAINERS auto)"
ISOLATED_NS="$(conf_get ISOLATED_NS skip)"
RESAMPLE_SECS="$(conf_get OUTBOUND_RESAMPLE_SECS 2)"
PUBLIC_PORTS="$(conf_get PUBLIC_PORTS '22 2559')"
NOTIFY_SERVER="$(conf_get NOTIFY_SERVER https://ntfy.sh)"
NOTIFY_TOPIC="$(conf_get NOTIFY_TOPIC '')"
NOTIFY_PREFIX="$(conf_get NOTIFY_PREFIX '')"
PEER_LABEL="$(conf_get PEER_LABEL sentry)"
PULL_SSH="$(conf_get PULL_SSH '')"
PULL_TIMEOUT="$(conf_get PULL_TIMEOUT 30)"
REMOTE_DIR="$(conf_get REMOTE_DIR /var/lib/pft-exporter/textfile)"
BASELINE="$STATE_DIR/baseline.json"
SALT="$STATE_DIR/salt"
MAX_BYTES=65536
CLASSES="NEW_LISTENER WIDENED_BIND GONE_LISTENER UNEXPECTED_OUTBOUND"

TEXTFILE=false
die() { # MESSAGE [RC]
  echo "pft-sockwatch: $1" >&2
  if $TEXTFILE; then write_textfile_down || true; fi
  exit "${2:-2}"
}
valid_label() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; }

# ---- preflight --------------------------------------------------------------------------------------------
owned_ok() { # FILE MODE-MASK-DESC: owner OWNER_UID, not group/other writable
  local f="$1" st
  st="$(stat -c '%u %a' "$f" 2>/dev/null)" || return 1
  [ "${st% *}" = "$OWNER_UID" ] || return 1
  (( (8#${st#* } & 8#022) == 0 ))
}
preflight() { # NEED_BASELINE(true|false)
  [ "$(id -u)" = "$OWNER_UID" ] || die "run as root"
  valid_label "$HOST_LABEL" || die "bad HOST_LABEL"
  local t
  for t in "$SS" "$JQ"; do command -v "$t" >/dev/null 2>&1 || die "required tool missing: $t"; done
  if [ "$CONTAINERS" = auto ]; then
    for t in "$NSENTER" "$DOCKER"; do
      command -v "$t" >/dev/null 2>&1 || die "required tool missing: $t (or set CONTAINERS=none)"
    done
  elif [ "$CONTAINERS" != none ]; then
    die "bad CONTAINERS (auto|none)"
  fi
  case "$ISOLATED_NS" in skip|watch) ;; *) die "bad ISOLATED_NS (skip|watch)" ;; esac
  if ! [[ "$RESAMPLE_SECS" =~ ^[0-9]{1,2}$ ]] || [ "$RESAMPLE_SECS" -gt 30 ]; then die "bad OUTBOUND_RESAMPLE_SECS (0-30)"; fi
  if [ -e "$ALLOW" ]; then owned_ok "$ALLOW" || die "allowlist $ALLOW is not owned by uid $OWNER_UID or is group/world-writable"; fi
  if [ "$1" = true ]; then
    [ -f "$BASELINE" ] || die "no baseline ($BASELINE): run 'pft-sockwatch snapshot' first"
    [ -f "$SALT" ] || die "no salt ($SALT): run 'pft-sockwatch snapshot' first"
    for t in "$BASELINE" "$SALT"; do
      [ "$(stat -c '%u %a' "$t")" = "$OWNER_UID 600" ] || die "$t must be mode 600, owned by uid $OWNER_UID"
    done
    "$JQ" -e '.version == 1 and (.listeners | type) == "array" and (.outbound | type) == "array"' "$BASELINE" >/dev/null 2>&1 \
      || die "baseline $BASELINE is not a version-1 sockwatch baseline"
  fi
}

# ---- collection -------------------------------------------------------------------------------------------
# One namespace -> TSV lines: "L ns proto port proc scope" and "E ns lport rscope rport proc flow"
# (flow = lport|raddr|rport identifies one connection for the re-sample; it never leaves the process).
ss_ns() { # LABEL [PID]
  local label="$1" pid="${2:-}" pre=()
  [ -z "$pid" ] || pre=("$NSENTER" -t "$pid" -n)
  "${pre[@]}" "$SS" -H -l -n -p -t -u | awk -v ns="$label" -v kind=L -f <(awk_parse) \
    || die "ss (listeners) failed in namespace $label"
  ss_estab "$label" "$pid" || die "ss (established) failed in namespace $label"
}
ss_estab() { # LABEL [PID] -> E lines; rc != 0 if ss fails
  local pre=()
  [ -z "${2:-}" ] || pre=("$NSENTER" -t "$2" -n)
  "${pre[@]}" "$SS" -H -n -p -t state established | awk -v ns="$1" -v kind=E -f <(awk_parse)
}
awk_parse() {
  cat <<'AWK'
function split_ep(ep, r,   port, addr, iface) {   # r["addr"], r["port"], r["scope"]
  port = ep; sub(/.*:/, "", port); addr = substr(ep, 1, length(ep) - length(port) - 1)
  gsub(/^\[|\]$/, "", addr); iface = ""
  if (index(addr, "%") > 0) { iface = substr(addr, index(addr, "%") + 1); addr = substr(addr, 1, index(addr, "%") - 1) }
  gsub(/^\[|\]$/, "", addr)
  if (addr ~ /^127\./ || addr == "::1" || addr ~ /^::ffff:127\./ || iface == "lo") r["scope"] = "loopback"
  else if (addr == "0.0.0.0" || addr == "*" || addr == "::") r["scope"] = "wildcard"
  else r["scope"] = "address"
  r["port"] = port; r["addr"] = addr
}
function proc_of(s,   p) {
  if (match(s, /users:\(\("[^"]+"/) == 0) return "-"
  p = substr(s, RSTART + 9, RLENGTH - 10); gsub(/[^A-Za-z0-9._:-]/, "_", p); return p
}
NF == 0 { next }
kind == "L" {
  if (NF < 6) next
  split_ep($5, a); pr = ""
  for (i = 7; i <= NF; i++) pr = pr $i " "
  if (a["port"] !~ /^[0-9]+$/) next
  printf "L\t%s\t%s\t%s\t%s\t%s\n", ns, $1, a["port"], proc_of(pr), a["scope"]
}
kind == "E" {
  if (NF < 4) next
  split_ep($3, l); split_ep($4, r); pr = ""
  for (i = 5; i <= NF; i++) pr = pr $i " "
  if (l["port"] !~ /^[0-9]+$/ || r["port"] !~ /^[0-9]+$/) next
  printf "E\t%s\t%s\t%s\t%s\t%s\t%s|%s|%s\n", ns, l["port"], r["scope"], r["port"], proc_of(pr), l["port"], r["addr"], r["port"]
}
AWK
}

ns_isolated() { # PID -> rc 0 if lo is the namespace's only interface (unreadable list -> rc 1, i.e. watched)
  local ifs
  ifs="$(awk -F: 'NR > 2 { gsub(/[ \t]/, "", $1); print $1 }' "$PROC/$1/net/dev" 2>/dev/null)" || return 1
  [ "$ifs" = lo ]
}

collect() { # -> current-state JSON on stdout (.skipped: isolated namespaces left out; .flows: ownerless outbound
             #    connections and .nspid: namespace -> PID for the re-sample; none of the three is stored in a baseline)
  local raw hostns id ids name pid mode ns rows seen=" " skipped="" nspids=""
  raw="$(ss_ns host)"
  if [ "$CONTAINERS" = auto ]; then
    ids="$("$DOCKER" ps -q)" || die "docker ps failed (or set CONTAINERS=none)"
    hostns="$(readlink "$PROC/1/ns/net" 2>/dev/null || echo host)"
    while read -r id; do
      [ -n "$id" ] || continue
      read -r name pid mode < <("$DOCKER" inspect -f '{{.Name}} {{.State.Pid}} {{.HostConfig.NetworkMode}}' "$id" 2>/dev/null) || continue
      name="${name#/}"
      if [ "$mode" = host ] || ! [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then continue; fi
      ns="$(readlink "$PROC/$pid/ns/net" 2>/dev/null)" || continue
      [ "$ns" != "$hostns" ] || continue
      case "$seen" in *" $ns "*) continue ;; esac   # several containers sharing one namespace: once
      seen="$seen$ns "
      [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || name="container-$id"
      rows="$(ss_ns "$name" "$pid")"
      if [ "$ISOLATED_NS" = skip ] && ns_isolated "$pid"; then
        skipped="$skipped$name"$'\t'"$(awk -F'\t' '$1 == "L" { n++ } END { print n + 0 }' <<<"$rows")"$'\n'
        continue
      fi
      raw="$raw"$'\n'"$rows"
      nspids="$nspids$name"$'\t'"$pid"$'\n'
    done <<<"$ids"
  fi
  printf '%s\n' "$raw" | "$JQ" -R -s --arg host "$HOST_LABEL" --arg sk "$skipped" --arg np "$nspids" '
    def rank: {"loopback":0, "address":1, "wildcard":2}[.];
    [split("\n")[] | select(length > 0) | split("\t")] as $rows
    | ([$rows[] | select(.[0] == "L") | {ns: .[1], proto: .[2], port: (.[3] | tonumber), proc: .[4], scope: .[5]}]
       | group_by([.ns, .proto, .port, .proc])
       | map(.[0] + {scope: (max_by(.scope | rank) | .scope)})) as $listeners
    | ($listeners | map(select(.proto == "tcp") | "\(.ns)|\(.port)")) as $lports
    | [$rows[] | select(.[0] == "E")
       | select(.[3] != "loopback")
       | select(("\(.[1])|\(.[2])") as $k | any($lports[]; . == $k) | not)] as $out
    | {version: 1, host: $host, listeners: $listeners,
       outbound: ([$out[] | {ns: .[1], proto: "tcp", port: (.[4] | tonumber), proc: .[5]}] | unique),
       skipped: [$sk | split("\n")[] | select(length > 0) | split("\t") | {ns: .[0], listeners: (.[1] | tonumber)}],
       flows: ([$out[] | select(.[5] == "-") | {ns: .[1], port: (.[4] | tonumber), flow: .[6]}] | unique),
       nspid: ([$np | split("\n")[] | select(length > 0) | split("\t") | {key: .[0], value: .[1]}] | from_entries)}'
}

# Ownerless outbound re-sample: CURRENT-JSON -> the same JSON with vanished ownerless classes removed from .outbound
# and .transient_dropped = [{ns, proto, port, proc: "-", flows}], .resample_failed = [ns...]. Only ownerless classes
# not in the baseline are candidates; no candidate (or OUTBOUND_RESAMPLE_SECS=0) -> no wait, no second ss call.
resample_outbound() {
  local cur="$1" cand ns pid rows now="" failed=""
  cand="$("$JQ" -c --slurpfile b "$BASELINE" '($b[0].outbound | map("\(.ns)|\(.port)|\(.proc)")) as $bo
    | [.flows[] | select("\(.ns)|\(.port)|-" as $k | any($bo[]; . == $k) | not)]' <<<"$cur")"
  if [ "$RESAMPLE_SECS" = 0 ] || [ "$cand" = "[]" ]; then
    "$JQ" '. + {transient_dropped: [], resample_failed: []}' <<<"$cur"; return 0
  fi
  "$SLEEP" "$RESAMPLE_SECS"
  while IFS= read -r ns; do
    [ -n "$ns" ] || continue
    pid=""
    if [ "$ns" != host ]; then pid="$("$JQ" -r --arg n "$ns" '.nspid[$n] // ""' <<<"$cur")"; fi
    if [ "$ns" != host ] && [ -z "$pid" ]; then failed="$failed$ns"$'\n'; continue; fi
    if rows="$(ss_estab "$ns" "$pid")"; then now="$now$rows"$'\n'; else failed="$failed$ns"$'\n'; fi
  done < <("$JQ" -r '[.[].ns] | unique[]' <<<"$cand")
  printf '%s' "$now" | "$JQ" -R -s --argjson c "$cur" --argjson cand "$cand" --arg failed "$failed" '
    [split("\n")[] | select(length > 0) | split("\t") | select(.[0] == "E") | "\(.[1])|\(.[6])"] as $still
    | [$failed | split("\n")[] | select(length > 0)] as $fns
    | [$cand[] | select(.ns as $n | any($fns[]; . == $n) | not)
       | select("\(.ns)|\(.flow)" as $k | any($still[]; . == $k) | not)] as $gone
    | [$c.flows[] | "\(.ns)|\(.port)"] as $all
    | ([$gone[] | "\(.ns)|\(.port)"]) as $gk
    | ([$gk | group_by(.)[] | {k: .[0], n: length}]
       | map(select(.k as $k | ([$all[] | select(. == $k)] | length) == ([$gk[] | select(. == $k)] | length)))) as $drop
    | $c + {outbound: [$c.outbound[] | select(.proc != "-" or ("\(.ns)|\(.port)" as $k | any($drop[]; .k == $k) | not))],
            transient_dropped: [$drop[] | (.k | split("|")) as $p | {ns: $p[0], proto: "tcp", port: ($p[1] | tonumber), proc: "-", flows: .n}],
            resample_failed: $fns}'
}

# ---- allowlist --------------------------------------------------------------------------------------------
allow_dropins() { # -> ALLOW_D/*.allow, one path per line, in C-locale order; die 2 on an unsafe dir or file
  [ -e "$ALLOW_D" ] || [ -L "$ALLOW_D" ] || return 0
  { [ -d "$ALLOW_D" ] && [ ! -L "$ALLOW_D" ]; } || die "allowlist drop-in dir $ALLOW_D is not a directory"
  owned_ok "$ALLOW_D" || die "allowlist drop-in dir $ALLOW_D is not owned by uid $OWNER_UID or is group/world-writable"
  local f
  for f in "$ALLOW_D"/*.allow; do
    [ -e "$f" ] || [ -L "$f" ] || continue   # no drop-ins: the pattern stays unexpanded
    { [ -f "$f" ] && [ ! -L "$f" ]; } || die "$f: drop-in is not a regular file"
    owned_ok "$f" || die "$f: drop-in is not owned by uid $OWNER_UID or is group/world-writable"
    printf '%s\n' "$f"
  done
}
allow_json() { # -> JSON array of rules from ALLOW, then each drop-in; die 2 on a malformed line (FILE:LINE: reason)
  local out="" files=() f rows list
  [ ! -f "$ALLOW" ] || files+=("$ALLOW")
  list="$(allow_dropins)" || exit 2   # allow_dropins died (its message is already on stderr)
  while IFS= read -r f; do [ -z "$f" ] || files+=("$f"); done <<<"$list"
  for f in ${files[@]+"${files[@]}"}; do
    rows="$(awk -v file="$f" '
      function err(msg) { printf "%s:%d: %s\n", file, FNR, msg > "/dev/stderr"; bad = 1; exit }
      { sub(/#.*/, "") } NF == 0 { next }
      {
        t = $1; ns = "*"; sc = "wildcard"; n = 0
        for (i = 2; i <= NF; i++) { if ($i ~ /^ns=/) ns = substr($i, 4); else f[++n] = $i }
        if (t == "listen" && (n == 3 || n == 4)) { if (n == 4) sc = f[4] }
        else if (t == "outbound" && n == 3) { sc = "" }
        else err("expected listen PROTO PORT PROC [SCOPE] [ns=NAME] or outbound tcp PORT PROC [ns=NAME]")
        if (f[1] !~ /^(tcp|udp|\*)$/ || (t == "outbound" && f[1] == "udp")) err("bad proto " f[1])
        if (f[2] !~ /^([0-9]+|\*)$/ || (f[2] != "*" && (f[2] < 1 || f[2] > 65535))) err("bad port " f[2])
        if (f[3] !~ /^[A-Za-z0-9._:*-]+$/) err("bad proc " f[3])
        if (t == "listen" && sc !~ /^(loopback|address|wildcard)$/) err("bad scope " sc)
        if (ns !~ /^[A-Za-z0-9*][A-Za-z0-9_.-]*$/) err("bad ns " ns)
        printf "%s\t%s\t%s\t%s\t%s\t%s\n", t, f[1], f[2], f[3], sc, ns
      }
      END { if (bad) exit 1 }' "$f")" || die "allowlist $f is malformed"
    out="$out$rows"$'\n'
  done
  printf '%s' "$out" | "$JQ" -R -s '[split("\n")[] | select(length > 0) | split("\t")
    | {type: .[0], proto: .[1], port: .[2], proc: .[3], scope: .[4], ns: .[5]}]'
}

# ---- compare ----------------------------------------------------------------------------------------------
# baseline current allow -> {findings: [{class, key, ns, proto, port, proc, from, to}], allowlisted: N, ...}
compare() {
  "$JQ" -n --slurpfile b "$BASELINE" --argjson c "$1" --argjson a "$2" '
    def rank: {"loopback":0, "address":1, "wildcard":2}[.];
    def lkey: "\(.ns)|\(.proto)|\(.port)|\(.proc)";
    def m($pat; $v): $pat == "*" or $pat == ($v | tostring);
    def allowed($t; $x): any($a[]; .type == $t and m(.ns; $x.ns) and m(.proto; $x.proto) and m(.port; $x.port)
                                  and m(.proc; $x.proc) and ($t == "outbound" or (($x.scope // "loopback") | rank) <= (.scope | rank)));
    def live($sk): select(.ns as $n | any($sk[]; . == $n) | not);
    ($c.skipped // [] | map(.ns)) as $sk
    | $b[0] as $b
    | ($b.listeners | map(live($sk))) as $blist
    | ($blist | map({key: lkey, value: .}) | from_entries) as $bl
    | ($c.listeners | map({key: lkey, value: .}) | from_entries) as $cl
    | ($b.outbound | map(live($sk) | lkey)) as $bo
    | [ ($c.listeners[] | select($bl[lkey] == null)
          | {class: "NEW_LISTENER", ns, proto, port, proc, from: "none", to: .scope}),
        ($c.listeners[] | select($bl[lkey] != null) | . as $x | select((.scope | rank) > ($bl[lkey].scope | rank))
          | {class: "WIDENED_BIND", ns, proto, port, proc, from: $bl[($x | lkey)].scope, to: .scope}),
        ($blist[] | select($cl[lkey] == null)
          | {class: "GONE_LISTENER", ns, proto, port, proc, from: .scope, to: "none"}),
        ($c.outbound[] | select(lkey as $k | any($bo[]; . == $k) | not)
          | {class: "UNEXPECTED_OUTBOUND", ns, proto, port, proc, from: "none", to: "remote"}) ] as $all
    | ($all | map(. + {key: "\(.class)|\(.ns)|\(.proto)|\(.port)|\(.proc)",
                       allow: (if .class == "UNEXPECTED_OUTBOUND" then allowed("outbound"; .)
                               elif .class == "GONE_LISTENER" then allowed("listen"; . + {scope: "loopback"})
                               else allowed("listen"; . + {scope: .to}) end)})) as $tagged
    | {findings: ($tagged | map(select(.allow | not) | del(.allow))),
       allowlisted: ($tagged | map(select(.allow)) | length),
       listeners: ($c.listeners | length), outbound_classes: ($c.outbound | length),
       namespaces: ([$c.listeners[].ns, $c.outbound[].ns] | unique), isolated_ns_skipped: ($c.skipped // []),
       transient_outbound_dropped: ($c.transient_dropped // []), resample_failed: ($c.resample_failed // [])}'
}

finding_id() { # KEY -> sw-<12 hex>
  printf 'sw-%s' "$(printf '%s|%s' "$(cat "$SALT")" "$1" | sha256sum | cut -c1-12)"
}

# ---- outputs ----------------------------------------------------------------------------------------------
write_textfile() { # RESULT-JSON
  local tmp
  [ -d "$TEXTFILE_DIR" ] || return 0
  tmp="$(mktemp "$TEXTFILE_DIR/.pft_sockwatch_$HOST_LABEL.XXXXXX")" || return 1
  {
    echo "# HELP pft_sockwatch_up 1 if the last check ran (0: preflight or collection error)"
    echo "# TYPE pft_sockwatch_up gauge"
    echo "pft_sockwatch_up{host=\"$HOST_LABEL\"} 1"
    echo "# HELP pft_sockwatch_findings drift findings by class in the last check (allowlisted ones excluded)"
    echo "# TYPE pft_sockwatch_findings gauge"
    for c in $CLASSES; do
      echo "pft_sockwatch_findings{host=\"$HOST_LABEL\",class=\"$c\"} $("$JQ" --arg c "$c" '[.findings[] | select(.class == $c)] | length' <<<"$1")"
    done
    echo "# TYPE pft_sockwatch_allowlisted gauge"
    echo "pft_sockwatch_allowlisted{host=\"$HOST_LABEL\"} $("$JQ" .allowlisted <<<"$1")"
    echo "# HELP pft_sockwatch_isolated_ns_skipped container namespaces with only lo, left out of the last check (ISOLATED_NS=skip)"
    echo "# TYPE pft_sockwatch_isolated_ns_skipped gauge"
    echo "pft_sockwatch_isolated_ns_skipped{host=\"$HOST_LABEL\"} $("$JQ" '.isolated_ns_skipped | length' <<<"$1")"
    echo "# HELP pft_sockwatch_transient_outbound_dropped ownerless outbound flows gone in the re-sample, dropped from the last check"
    echo "# TYPE pft_sockwatch_transient_outbound_dropped gauge"
    echo "pft_sockwatch_transient_outbound_dropped{host=\"$HOST_LABEL\"} $("$JQ" '[.transient_outbound_dropped[].flows] | add // 0' <<<"$1")"
    echo "# TYPE pft_sockwatch_listeners gauge"
    echo "pft_sockwatch_listeners{host=\"$HOST_LABEL\"} $("$JQ" .listeners <<<"$1")"
    echo "# TYPE pft_sockwatch_outbound_classes gauge"
    echo "pft_sockwatch_outbound_classes{host=\"$HOST_LABEL\"} $("$JQ" .outbound_classes <<<"$1")"
    echo "# TYPE pft_sockwatch_baseline_timestamp_seconds gauge"
    echo "pft_sockwatch_baseline_timestamp_seconds{host=\"$HOST_LABEL\"} $(stat -c %Y "$BASELINE")"
    echo "# TYPE pft_sockwatch_last_run_timestamp_seconds gauge"
    echo "pft_sockwatch_last_run_timestamp_seconds{host=\"$HOST_LABEL\"} $(date +%s)"
  } > "$tmp"
  chmod 644 "$tmp"; mv -f "$tmp" "$TEXTFILE_DIR/pft_sockwatch_$HOST_LABEL.prom"
}
write_textfile_down() {
  local tmp
  [ -d "$TEXTFILE_DIR" ] && valid_label "$HOST_LABEL" || return 0
  tmp="$(mktemp "$TEXTFILE_DIR/.pft_sockwatch_$HOST_LABEL.XXXXXX")" || return 1
  printf 'pft_sockwatch_up{host="%s"} 0\npft_sockwatch_last_run_timestamp_seconds{host="%s"} %s\n' \
    "$HOST_LABEL" "$HOST_LABEL" "$(date +%s)" > "$tmp"
  chmod 644 "$tmp"; mv -f "$tmp" "$TEXTFILE_DIR/pft_sockwatch_$HOST_LABEL.prom"
}

notify() { # TEXT-LINES COUNT
  [ -n "$NOTIFY_TOPIC" ] || { echo "notify: NOTIFY_TOPIC not set, nothing sent"; return 0; }
  command -v curl >/dev/null 2>&1 || { echo "notify: curl missing, nothing sent" >&2; return 0; }
  local title="${NOTIFY_PREFIX:+$NOTIFY_PREFIX }sockwatch $HOST_LABEL: $2 drift finding(s)"
  if curl -fsS -m 20 -o /dev/null -H "Title: $title" -H "Tags: sockwatch" --data-binary "$1" "$NOTIFY_SERVER/$NOTIFY_TOPIC"; then
    echo "notify: sent \"$title\""
  else
    echo "notify: push failed" >&2
  fi
}

# ---- commands ---------------------------------------------------------------------------------------------
cmd_snapshot() {
  local reset=false cur new tmp old_sha new_sha
  while [ $# -gt 0 ]; do case "$1" in --reset) reset=true ;; *) die "unknown snapshot option: $1" ;; esac; shift; done
  preflight false
  allow_json >/dev/null
  install -d -m 700 "$STATE_DIR"
  if [ ! -f "$SALT" ]; then
    (umask 077; od -An -N16 -tx1 /dev/urandom | tr -d ' \n' > "$SALT")
  fi
  chmod 600 "$SALT"
  cur="$(collect)"
  if ! $reset && [ -f "$BASELINE" ] && "$JQ" -e '.version == 1' "$BASELINE" >/dev/null 2>&1; then
    new="$("$JQ" -S --slurpfile b "$BASELINE" 'del(.skipped, .flows, .nspid) | .outbound = ((.outbound + $b[0].outbound) | unique)' <<<"$cur")"
  else
    new="$("$JQ" -S 'del(.skipped, .flows, .nspid)' <<<"$cur")"
  fi
  "$JQ" -r '.skipped[] | "INFO isolated-ns skipped ns=\(.ns) listeners=\(.listeners) (only lo; not recorded, ISOLATED_NS=skip)"' <<<"$cur"
  new_sha="$(printf '%s\n' "$new" | sha256sum | cut -c1-64)"
  old_sha="$( [ -f "$BASELINE" ] && sha256sum < "$BASELINE" | cut -c1-64 || echo none)"
  if [ "$new_sha" = "$old_sha" ]; then
    echo "snapshot: unchanged (sha256 $new_sha)"
  else
    tmp="$(mktemp "$STATE_DIR/.baseline.XXXXXX")"
    printf '%s\n' "$new" > "$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$BASELINE"
    echo "snapshot: written (sha256 $new_sha)"
  fi
  "$JQ" -r '"snapshot: listeners=\(.listeners | length) outbound_classes=\(.outbound | length) namespaces=\([.listeners[].ns, .outbound[].ns] | unique | length)"' "$BASELINE"
}

cmd_check() {
  local json=false redact=false notify_on=false cur allow res n line id k lines="" dropins
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=true ;; --textfile) TEXTFILE=true ;; --redact) redact=true ;; --notify) notify_on=true ;;
      *) die "unknown check option: $1" ;;
    esac
    shift
  done
  preflight true
  allow="$(allow_json)"
  dropins="$(allow_dropins | sed 's|.*/||')"
  cur="$(collect)"
  cur="$(resample_outbound "$cur")" || die "re-sample failed"
  res="$(compare "$cur" "$allow")" || die "compare failed"
  n="$("$JQ" '.findings | length' <<<"$res")"
  # IDs, in a stable order
  res="$("$JQ" '.findings |= sort_by(.class, .ns, .proto, .port, .proc)' <<<"$res")"
  local ids=()
  while IFS= read -r k; do [ -n "$k" ] && ids+=("$(finding_id "$k")"); done < <("$JQ" -r '.findings[].key' <<<"$res")
  res="$("$JQ" --args '.findings |= [to_entries[] | .value + {id: $ARGS.positional[.key]} | del(.key)]' "${ids[@]}" <<<"$res" 2>/dev/null \
    || "$JQ" '.findings |= map(del(.key))' <<<"$res")"
  if $redact; then
    res="$("$JQ" --arg pub "$PUBLIC_PORTS" '($pub | split(" ") | map(select(length > 0) | tonumber)) as $p
      | def red: map(if (.port as $x | any($p[]; . == $x)) then . else .port = "<port>" end);
      .findings |= red | .transient_outbound_dropped |= red' <<<"$res")"
  fi
  if $TEXTFILE; then write_textfile "$res" || echo "pft-sockwatch: textfile write failed" >&2; fi
  if $json; then
    "$JQ" --arg host "$HOST_LABEL" '{host: $host} + .' <<<"$res"
  else
    "$JQ" -r --arg host "$HOST_LABEL" '"pft-sockwatch check host=\($host) listeners=\(.listeners) outbound_classes=\(.outbound_classes) namespaces=\(.namespaces | length) allowlisted=\(.allowlisted)"' <<<"$res"
    [ -z "$dropins" ] || echo "INFO allowlist drop-ins=$(grep -c '' <<<"$dropins") ($(paste -sd ' ' - <<<"$dropins")) in ${ALLOW_D##*/}"
    "$JQ" -r '.isolated_ns_skipped[] | "INFO isolated-ns skipped ns=\(.ns) listeners=\(.listeners) (only lo; ISOLATED_NS=skip)"' <<<"$res"
    "$JQ" -r --arg s "$RESAMPLE_SECS" '.transient_outbound_dropped[] | "INFO transient-outbound dropped ns=\(.ns) proto=\(.proto) port=\(.port) proc=\(.proc) flows=\(.flows) (ownerless, gone after a \($s) s re-sample)"' <<<"$res"
    "$JQ" -r '.resample_failed[] | "WARN re-sample failed ns=\(.): ownerless outbound findings kept"' <<<"$res"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      echo "$line"; lines="$lines$line"$'\n'
    done < <("$JQ" -r '.findings[] | "FINDING \(.id) \(.class) ns=\(.ns) proto=\(.proto) port=\(.port) proc=\(.proc) scope=\(.from)->\(.to)"' <<<"$res")
    "$JQ" -r '(.findings | group_by(.class) | map({key: .[0].class, value: length}) | from_entries) as $g
      | "RESULT: \(if (.findings | length) == 0 then "OK" else "DRIFT" end) findings=\(.findings | length) (new \($g.NEW_LISTENER // 0) widened \($g.WIDENED_BIND // 0) gone \($g.GONE_LISTENER // 0) outbound \($g.UNEXPECTED_OUTBOUND // 0)) allowlisted=\(.allowlisted) -> exit \(if (.findings | length) == 0 then 0 else 1 end)"' <<<"$res"
  fi
  if $notify_on && [ "$n" -gt 0 ]; then
    # the push body is always port-redacted: it leaves the host
    notify "$("$JQ" -r --arg pub "$PUBLIC_PORTS" '($pub | split(" ") | map(select(length > 0) | tonumber)) as $p
      | .findings[] | "\(.id) \(.class) ns=\(.ns) proto=\(.proto) port=\(.port as $x | if any($p[]; . == $x) then $x else "<port>" end) proc=\(.proc) \(.from)->\(.to)"' <<<"$res")" "$n" >&2
  fi
  [ "$n" -eq 0 ]  || exit 1
}

validate() { # FILE HOST -> rc 0, or rc 1 with the first reason on stdout
  local f="$1" h="$2" size
  [ -f "$f" ] || { echo "not a file"; return 1; }
  size="$(stat -c %s "$f")"; [ "$size" -le "$MAX_BYTES" ] || { echo "too big ($size bytes)"; return 1; }
  awk -v h="$h" '
    BEGIN { pre = "host=\"" h "\"" }
    /^# (HELP|TYPE) pft_sockwatch_[a-z_]+ / || /^$/ { next }
    {
      if (match($0, /^pft_sockwatch_[a-z_]+\{/) == 0) { printf "line %d: not a pft_sockwatch_ sample\n", NR; bad = 1; exit }
      rest = substr($0, RLENGTH + 1)
      if (index(rest, pre) != 1) { printf "line %d: first label is not %s\n", NR, pre; bad = 1; exit }
      if (rest !~ /^[^{}]*\} -?[0-9]+(\.[0-9]+)?$/) { printf "line %d: malformed sample\n", NR; bad = 1; exit }
      if ($0 ~ /^pft_sockwatch_up\{/) up = 1
      if ($0 ~ /^pft_sockwatch_last_run_timestamp_seconds\{/) ts = 1
    }
    END {
      if (bad) exit 1
      if (!up) { print "no pft_sockwatch_up sample"; exit 1 }
      if (!ts) { print "no pft_sockwatch_last_run_timestamp_seconds sample"; exit 1 }
    }' "$f"
}

cmd_pull() {
  local tmp why
  [ "$(id -u)" = "$OWNER_UID" ] || die "run as root"
  valid_label "$PEER_LABEL" || die "bad PEER_LABEL"
  [ "$PEER_LABEL" != "$HOST_LABEL" ] || die "refusing to pull over this host's own textfile ($PEER_LABEL)"
  [ -n "$PULL_SSH" ] || die "PULL_SSH not set (see $CONF)"
  [[ "$PULL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "bad PULL_TIMEOUT"
  tmp="$(mktemp "$TEXTFILE_DIR/.pull-sockwatch-$PEER_LABEL.XXXXXX")" || die "cannot create a temp file in $TEXTFILE_DIR" 1
  # shellcheck disable=SC2086 # PULL_SSH is a command line from the root-owned env file
  if ! timeout "$PULL_TIMEOUT" $PULL_SSH cat -- "$REMOTE_DIR/pft_sockwatch_$PEER_LABEL.prom" >"$tmp" 2>/dev/null </dev/null; then
    rm -f "$tmp"; die "fetch of pft_sockwatch_$PEER_LABEL.prom failed" 1
  fi
  if ! why="$(validate "$tmp" "$PEER_LABEL")"; then rm -f "$tmp"; die "validation failed: $why" 1; fi
  chmod 644 "$tmp"; mv -f "$tmp" "$TEXTFILE_DIR/pft_sockwatch_$PEER_LABEL.prom"
  echo "pull: pft_sockwatch_$PEER_LABEL.prom copied and validated"
}

case "${1:-}" in
  snapshot) shift; cmd_snapshot "$@" ;;
  check) shift; cmd_check "$@" ;;
  pull) shift; cmd_pull ;;
  version) echo "pft-sockwatch $VERSION" ;;
  *) echo "usage: pft-sockwatch snapshot [--reset] | check [--json] [--textfile] [--redact] [--notify] | pull | version" >&2; exit 2 ;;
esac
