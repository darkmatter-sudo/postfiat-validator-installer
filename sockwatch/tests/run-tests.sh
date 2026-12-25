#!/usr/bin/env bash
# Offline test suite for pft-sockwatch: no root, no network, no host sockets. `ss`, `nsenter`, `docker` and `curl`
# are stubs that replay fixture files from a temp dir; /proc/<pid>/ns/net is a fake tree (SW_PROC). Covers every
# finding class, every exit code, the missing-tool / missing-baseline / ownership preflights, allowlisting,
# repeated and merging snapshots, stable IDs, --redact / --notify, the textfile, pull validation, and isolated
# (lo-only) container namespaces under ISOLATED_NS=skip|watch, and the ownerless-outbound re-sample (vanished,
# persistent ownerless, owned unknown, owned baselined, re-sample failure, knob, metric).
# Ends with "RESULT: fails=N checks=M"; exit 0 only if fails=0.
# Usage: bash sockwatch/tests/run-tests.sh   (stubs are executed: TMPDIR must not be noexec; default ~/.cache)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SW="${SW_UNDER_TEST:-$HERE/pft-sockwatch.sh}"   # tests/mutants.sh points this at a mutant copy
export TMPDIR="${TMPDIR:-$HOME/.cache}"
mkdir -p "$TMPDIR"
T="$(mktemp -d -p "$TMPDIR" sockwatch-test.XXXXXX)"
trap 'rm -rf "$T"' EXIT
FAILS=0; CHECKS=0
check() { # NAME RC(0=ok) [DETAIL]
  CHECKS=$((CHECKS + 1))
  if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else FAILS=$((FAILS + 1)); echo "CHECK FAIL $1${3:+ ($3)}"; fi
}
is() { [ "$1" = "$2" ] && echo 0 || echo 1; }       # "$(is A B)" -> 0 if equal
has() { grep -qE -- "$2" <<<"$1" && echo 0 || echo 1; }
hasnt() { grep -qE -- "$2" <<<"$1" && echo 1 || echo 0; }

# ---- stubs + fixtures -------------------------------------------------------------------------------------
B="$T/bin"; F="$T/fix"; mkdir -p "$B" "$F" "$T/proc/1/ns" "$T/proc/4242/ns" "$T/proc/4343/ns" "$T/proc/4444/ns" "$T/proc/4545/ns" "$T/proc/4646/ns" \
  "$T/proc/4242/net" "$T/proc/4343/net" "$T/proc/4545/net" "$T/proc/4646/net" "$T/state" "$T/tf" "$T/remote"
ln -s 'net:[1000]' "$T/proc/1/ns/net"        # host
ln -s 'net:[2000]' "$T/proc/4242/ns/net"     # node container (bridge)
ln -s 'net:[2000]' "$T/proc/4343/ns/net"     # sidecar sharing the node's namespace -> collected once
ln -s 'net:[1000]' "$T/proc/4444/ns/net"     # host-network container -> skipped
ln -s 'net:[3000]' "$T/proc/4545/ns/net"     # --network none container (only lo) -> isolated
ln -s 'net:[4000]' "$T/proc/4646/ns/net"     # bridge control container (eth0)
netdev() { # PID IFACE... -> fake /proc/PID/net/dev
  { printf 'Inter-|   Receive                            |  Transmit\n'
    printf ' face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n'
    for i in "${@:2}"; do printf '%6s:       0       0    0    0    0     0          0         0        0       0    0    0    0     0       0          0\n' "$i"; done
  } > "$T/proc/$1/net/dev"
}
netdev 4242 lo eth0; netdev 4343 lo eth0; netdev 4545 lo; netdev 4646 lo eth0
cat > "$B/ss" <<'EOF'
#!/usr/bin/env bash
ns="${SW_STUB_NS:-host}"
# established: call N of one check is counted in calls.NS; calls >= 2 (the re-sample) read estab.NS.re if present
# and fail if ss.refail exists
case " $* " in
  *" -l "*) f="$SW_FIX/listen.$ns" ;;
  *) n=$(( $(cat "$SW_FIX/calls.$ns" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$SW_FIX/calls.$ns"; f="$SW_FIX/estab.$ns"
     if [ "$n" -ge 2 ]; then [ -f "$SW_FIX/ss.refail" ] && exit 1; [ -f "$f.re" ] && f="$f.re"; fi ;;
esac
[ -f "$SW_FIX/ss.fail" ] && exit 1
[ -f "$f" ] && cat "$f"; exit 0
EOF
cat > "$B/nsenter" <<'EOF'
#!/usr/bin/env bash
# nsenter -t PID -n CMD...
[ "$1" = -t ] && [ "$3" = -n ] || exit 9
case "$2" in 4242|4343) export SW_STUB_NS=node ;; 4545) export SW_STUB_NS=iso ;; 4646) export SW_STUB_NS=ctl ;; *) exit 9 ;; esac
shift 3; exec "$@"
EOF
cat > "$B/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps) cat "$SW_FIX/docker.ps" ;;
  inspect) awk -v id="${!#}" '$1 == id { print $2, $3, $4 }' "$SW_FIX/docker.inspect" ;;
  *) exit 9 ;;
esac
EOF
cat > "$B/curl" <<'EOF'
#!/usr/bin/env bash
# records the push: the URL and the body (--data-binary BODY)
while [ $# -gt 0 ]; do
  case "$1" in --data-binary) printf '%s\n' "$2" > "$SW_FIX/curl.body"; shift ;; http*) echo "$1" > "$SW_FIX/curl.url" ;; -H) echo "$2" >> "$SW_FIX/curl.hdr"; shift ;; esac
  shift
done
EOF
cat > "$B/sleep" <<'EOF'
#!/usr/bin/env bash
# records each wait of the tool (sleep.args), then really waits
echo "$*" >> "$SW_FIX/sleep.args"; exec /bin/sleep "$@"
EOF
chmod 755 "$B"/*
printf 'aaa\nbbb\nccc\n' > "$F/docker.ps"
printf 'aaa /postfiatd 4242 node_default\nbbb /sidecar 4343 container:aaa\nccc /pft-prometheus 4444 host\n' > "$F/docker.inspect"
base_fixtures() {
  cat > "$F/listen.host" <<'EOF'
udp   UNCONN 0      0      127.0.0.53%lo:53         0.0.0.0:*    users:(("systemd-resolve",pid=10,fd=13))
tcp   LISTEN 0      128          0.0.0.0:22         0.0.0.0:*    users:(("sshd",pid=11,fd=3))
tcp   LISTEN 0      128             [::]:22            [::]:*    users:(("sshd",pid=11,fd=4))
tcp   LISTEN 0      4096         0.0.0.0:2559       0.0.0.0:*    users:(("docker-proxy",pid=12,fd=4))
tcp   LISTEN 0      4096       127.0.0.1:9090       0.0.0.0:*    users:(("prometheus",pid=13,fd=7))
tcp   LISTEN 0      4096       127.0.0.1:41234      0.0.0.0:*    users:(("containerd",pid=14,fd=9))
tcp   LISTEN 0      4096               *:19532            *:*    users:(("systemd-journal",pid=15,fd=3),("systemd",pid=1,fd=50))
tcp   LISTEN 0      100        127.0.0.1:9877       0.0.0.0:*    users:(("python3",pid=16,fd=3))
tcp   LISTEN 0      10      198.51.100.7:8443       0.0.0.0:*    users:(("nginx",pid=17,fd=6))
tcp   LISTEN 0      10         127.0.0.1:631        0.0.0.0:*
EOF
  cat > "$F/estab.host" <<'EOF'
0      0          198.51.100.7:22        203.0.113.9:51515 users:(("sshd",pid=20,fd=4))
0      0          198.51.100.7:40000     203.0.113.5:443   users:(("curl",pid=21,fd=5))
0      0             127.0.0.1:45520       127.0.0.1:9090  users:(("python3",pid=16,fd=8))
0      0          172.18.0.1:39000        172.18.0.2:2559  users:(("docker-proxy",pid=12,fd=9))
EOF
  cat > "$F/listen.node" <<'EOF'
tcp   LISTEN 0      4096         0.0.0.0:2559       0.0.0.0:*    users:(("postfiatd",pid=1,fd=40))
tcp   LISTEN 0      4096       127.0.0.1:6006       0.0.0.0:*    users:(("postfiatd",pid=1,fd=41))
tcp   LISTEN 0      4096 [::ffff:127.0.0.1]:50051         *:*    users:(("postfiatd",pid=1,fd=42))
tcp   LISTEN 0      4096      127.0.0.11:42981      0.0.0.0:*    users:(("dockerd",pid=30,fd=11))
udp   UNCONN 0      0         127.0.0.11:45081      0.0.0.0:*    users:(("dockerd",pid=30,fd=12))
EOF
  cat > "$F/estab.node" <<'EOF'
0      0          172.18.0.2:2559         192.0.2.50:47000 users:(("postfiatd",pid=1,fd=50))
0      0          172.18.0.2:51000        192.0.2.60:2559  users:(("postfiatd",pid=1,fd=51))
EOF
  rm -f "$F/ss.fail" "$F/ss.refail" "$F"/curl.* "$F"/*.re
}
base_fixtures
mkconf() { # extra KEY=VALUE lines
  { echo "HOST_LABEL=validator"; echo "STATE_DIR=$T/state"; echo "TEXTFILE_DIR=$T/tf"; echo "ALLOW=$T/allow"
    printf '%s\n' "$@"; } > "$T/env"
}
mkconf
SW_OWNER_UID="$(id -u)"
export SW_CONF="$T/env" SW_OWNER_UID SW_PROC="$T/proc" SW_FIX="$F"
DOCKER_CLI="${DOCKER_CLI:-$(command -v docker || echo docker)}" # the real CLI for promtool: PATH gets a docker stub next
export SS="$B/ss" NSENTER="$B/nsenter" DOCKER="$B/docker" SLEEP="$B/sleep" PATH="$B:$PATH"
run() { rm -f "$F"/calls.* "$F/sleep.args"; OUT="$(bash "$SW" "$@" 2>&1)"; RC=$?; }
calls() { cat "$F/calls.$1" 2>/dev/null || echo 0; }   # established ss calls in namespace stub NS during the last run
base_sha() { sha256sum < "$T/state/baseline.json" | cut -c1-64; }
tf() { grep -E "^pft_sockwatch_$1" "$T/tf/pft_sockwatch_validator.prom" 2>/dev/null; }
fid() { grep -E "$1" <<<"$OUT" | awk '{print $2}' | head -1; }

echo "== shellcheck"
if command -v shellcheck >/dev/null; then
  shopt -s nullglob; DRILLS=("$HERE"/drill/*.sh); shopt -u nullglob
  shellcheck -x "$SW" "$HERE/install.sh" "$HERE/tests/run-tests.sh" "$HERE/tests/mutants.sh" "${DRILLS[@]}" >/dev/null 2>&1; check "shellcheck clean (tool, install.sh, tests, drills)" $?
else
  echo "shellcheck not installed: skipped (CI runs it)"
fi

echo "== usage and preflight (exit 2)"
run;                 check "no command -> exit 2" "$(is $RC 2)"
run bogus;           check "unknown command -> exit 2" "$(is $RC 2)"
run check --bogus;   check "unknown check option -> exit 2" "$(is $RC 2)"
run check;           check "missing baseline -> exit 2" "$(is $RC 2)" "$(head -1 <<<"$OUT")"
run check --textfile; check "missing baseline with --textfile -> exit 2 and up 0 written" "$( [ $RC = 2 ] && tf up | grep -q '} 0$' && echo 0 || echo 1)"
SW_OWNER_UID=0 run snapshot
[ "$(id -u)" = 0 ] || check "not root -> exit 2" "$(is $RC 2)"
SS=/nonexistent/ss run snapshot;          check "missing ss -> exit 2" "$( [ $RC = 2 ] && has "$OUT" 'missing: /nonexistent/ss' | grep -q 0 && echo 0 || echo 1)"
JQ=/nonexistent/jq run snapshot;          check "missing jq -> exit 2" "$(is $RC 2)"
NSENTER=/nonexistent/nsenter run snapshot; check "missing nsenter (CONTAINERS=auto) -> exit 2" "$( [ $RC = 2 ] && has "$OUT" 'nsenter' | grep -q 0 && echo 0 || echo 1)"
DOCKER=/nonexistent/docker run snapshot;  check "missing docker (CONTAINERS=auto) -> exit 2" "$(is $RC 2)"
mkconf CONTAINERS=bogus; run snapshot;    check "bad CONTAINERS -> exit 2" "$(is $RC 2)"
mkconf HOST_LABEL=Bad/Label; run snapshot; check "bad HOST_LABEL -> exit 2" "$(is $RC 2)"
mkconf
touch "$F/ss.fail"; run snapshot;         check "ss failing -> exit 2, no baseline written" "$( [ $RC = 2 ] && [ ! -f "$T/state/baseline.json" ] && echo 0 || echo 1)"
rm -f "$F/ss.fail"

echo "== snapshot: root-owned JSON, idempotent"
run snapshot; check "first snapshot -> exit 0, written" "$( [ $RC = 0 ] && has "$OUT" '^snapshot: written' | grep -q 0 && echo 0 || echo 1)"
check "baseline mode 600 / state dir 700 / salt 600" "$(is "$(stat -c %a "$T/state/baseline.json") $(stat -c %a "$T/state") $(stat -c %a "$T/state/salt")" "600 700 600")"
check "baseline counts: 14 listeners (dual-stack sshd merged), 3 outbound classes, 2 namespaces" \
  "$(is "$(jq -c '[(.listeners | length), (.outbound | length), ([.listeners[].ns] | unique)]' "$T/state/baseline.json")" '[14,3,["host","postfiatd"]]')"
check "no bind address stored in the baseline" "$(hasnt "$(cat "$T/state/baseline.json")" '198\.51|127\.0|172\.18|203\.0|192\.0')"
check "host-network container skipped, shared namespace collected once" "$(is "$(jq '[.listeners[] | select(.ns != "host" and .ns != "postfiatd")] | length' "$T/state/baseline.json")" 0)"
check "socket without an owner -> proc \"-\"" "$(is "$(jq -r '.listeners[] | select(.port == 631) | .proc' "$T/state/baseline.json")" "-")"
check "scopes: %lo, v4-mapped 127, 127.0.0.11 loopback; *, :: wildcard; specific address" \
  "$(is "$(jq -r '[.listeners[] | select(.port == 53 or .port == 50051 or .port == 42981 or .port == 19532 or .port == 22 or .port == 8443) | "\(.port)=\(.scope)"] | sort | join(",")' "$T/state/baseline.json")" "19532=wildcard,22=wildcard,42981=loopback,50051=loopback,53=loopback,8443=address")"
check "outbound: inbound sshd and loopback flows excluded" "$(is "$(jq -c '[.outbound[] | "\(.ns)|\(.port)|\(.proc)"]' "$T/state/baseline.json")" '["host|443|curl","host|2559|docker-proxy","postfiatd|2559|postfiatd"]')"
S1="$(base_sha)"; M1="$(stat -c %Y "$T/state/baseline.json")"; SALT1="$(cat "$T/state/salt")"
sleep 1
run snapshot; check "repeated snapshot -> unchanged, same sha256 and mtime" "$( [ $RC = 0 ] && has "$OUT" '^snapshot: unchanged' | grep -q 0 && [ "$(base_sha)" = "$S1" ] && [ "$(stat -c %Y "$T/state/baseline.json")" = "$M1" ] && echo 0 || echo 1)"
run snapshot; check "third snapshot -> unchanged" "$(is "$(base_sha)" "$S1")"
check "salt kept across snapshots" "$(is "$(cat "$T/state/salt")" "$SALT1")"

echo "== check: clean"
run check --textfile; check "no drift -> exit 0, RESULT: OK" "$( [ $RC = 0 ] && has "$OUT" '^RESULT: OK findings=0' | grep -q 0 && echo 0 || echo 1)"
check "textfile: up 1, all four classes 0" "$( tf up | grep -q '} 1$' && [ "$(tf findings | grep -c '} 0$')" = 4 ] && echo 0 || echo 1)"
check "textfile mode 644, no temp files left" "$( [ "$(stat -c %a "$T/tf/pft_sockwatch_validator.prom")" = 644 ] && [ "$(find "$T/tf" -name '.*' -type f | wc -l)" = 0 ] && echo 0 || echo 1)"

echo "== findings, one class at a time"
cp "$F/listen.host" "$T/listen.host.orig"
echo 'tcp   LISTEN 0      5          127.0.0.1:47321      0.0.0.0:*    users:(("sw-drill",pid=99,fd=3))' >> "$F/listen.host"
run check --textfile; check "NEW_LISTENER loopback -> exit 1" "$( [ $RC = 1 ] && has "$OUT" '^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=host proto=tcp port=47321 proc=sw-drill scope=none->loopback$' | grep -q 0 && echo 0 || echo 1)"
check "textfile NEW_LISTENER 1, others 0" "$( tf 'findings.*NEW_LISTENER' | grep -q '} 1$' && [ "$(tf findings | grep -c '} 0$')" = 3 ] && echo 0 || echo 1)"
ID_NEW="$(fid NEW_LISTENER)"
run check; check "finding ID stable across checks" "$(is "$(fid NEW_LISTENER)" "$ID_NEW")"
cp "$T/listen.host.orig" "$F/listen.host"
echo 'tcp   LISTEN 0      5            0.0.0.0:47322      0.0.0.0:*    users:(("sw-drill",pid=98,fd=3))' >> "$F/listen.host"
run check; check "NEW_LISTENER 0.0.0.0 -> wildcard" "$( [ $RC = 1 ] && has "$OUT" 'NEW_LISTENER ns=host proto=tcp port=47322 proc=sw-drill scope=none->wildcard' | grep -q 0 && echo 0 || echo 1)"
cp "$T/listen.host.orig" "$F/listen.host"
sed -i 's/127.0.0.1:9090 /0.0.0.0:9090   /' "$F/listen.host"
run check --textfile; check "WIDENED_BIND loopback->wildcard -> exit 1" "$( [ $RC = 1 ] && has "$OUT" 'WIDENED_BIND ns=host proto=tcp port=9090 proc=prometheus scope=loopback->wildcard' | grep -q 0 && echo 0 || echo 1)"
check "textfile WIDENED_BIND 1" "$(tf 'findings.*WIDENED_BIND' | grep -q '} 1$' && echo 0 || echo 1)"
cp "$T/listen.host.orig" "$F/listen.host"
sed -i 's/198.51.100.7:8443 /0.0.0.0:8443      /' "$F/listen.host"
run check; check "WIDENED_BIND address->wildcard" "$(has "$OUT" 'WIDENED_BIND .*port=8443 proc=nginx scope=address->wildcard')"
cp "$T/listen.host.orig" "$F/listen.host"
sed -i 's/0.0.0.0:22         0.0.0.0/127.0.0.1:22       0.0.0.0/; s/\[::\]:22 /[::1]:22 /' "$F/listen.host"
run check; check "narrowed bind (wildcard->loopback) is not a finding" "$(is $RC 0)"
cp "$T/listen.host.orig" "$F/listen.host"
sed -i '/:9877 /d' "$F/listen.host"
run check --textfile; check "GONE_LISTENER -> exit 1" "$( [ $RC = 1 ] && has "$OUT" 'GONE_LISTENER ns=host proto=tcp port=9877 proc=python3 scope=loopback->none' | grep -q 0 && echo 0 || echo 1)"
check "textfile GONE_LISTENER 1" "$(tf 'findings.*GONE_LISTENER' | grep -q '} 1$' && echo 0 || echo 1)"
cp "$T/listen.host.orig" "$F/listen.host"
sed -i '/:6006 /d' "$F/listen.node"
run check; check "GONE_LISTENER in a container namespace (ns=postfiatd)" "$(has "$OUT" 'GONE_LISTENER ns=postfiatd proto=tcp port=6006 proc=postfiatd')"
base_fixtures
echo '0      0          198.51.100.7:40100     203.0.113.77:22    users:(("sw-drill",pid=97,fd=3))' >> "$F/estab.host"
run check --textfile; check "UNEXPECTED_OUTBOUND -> exit 1" "$( [ $RC = 1 ] && has "$OUT" 'UNEXPECTED_OUTBOUND ns=host proto=tcp port=22 proc=sw-drill scope=none->remote' | grep -q 0 && echo 0 || echo 1)"
check "textfile UNEXPECTED_OUTBOUND 1" "$(tf 'findings.*UNEXPECTED_OUTBOUND' | grep -q '} 1$' && echo 0 || echo 1)"
check "remote address never printed" "$(hasnt "$OUT" '203\.0\.113|198\.51')"
base_fixtures
echo '0      0          198.51.100.7:22        203.0.113.78:40999 users:(("sshd",pid=96,fd=4))' >> "$F/estab.host"
echo '0      0             127.0.0.1:40200        127.0.0.1:5005  users:(("sw-drill",pid=95,fd=3))' >> "$F/estab.host"
run check; check "new inbound session and loopback flow are not outbound findings" "$(is $RC 0)"
base_fixtures
echo 'tcp   LISTEN 0      5            0.0.0.0:5005       0.0.0.0:*    users:(("postfiatd",pid=1,fd=43))' >> "$F/listen.node"
run check; check "NEW_LISTENER in a container namespace (ns=postfiatd)" "$(has "$OUT" 'NEW_LISTENER ns=postfiatd proto=tcp port=5005 proc=postfiatd scope=none->wildcard')"
base_fixtures

echo "== all four classes at once, JSON, redaction"
echo 'tcp   LISTEN 0      5          127.0.0.1:47321      0.0.0.0:*    users:(("sw-drill",pid=99,fd=3))' >> "$F/listen.host"
sed -i 's/127.0.0.1:9090 /0.0.0.0:9090   /; /:9877 /d' "$F/listen.host"
echo '0      0          198.51.100.7:40100     203.0.113.77:22    users:(("sw-drill",pid=97,fd=3))' >> "$F/estab.host"
run check --json; check "--json: 4 findings, one per class, exit 1" "$( [ $RC = 1 ] && [ "$(jq -r '[.findings[].class] | sort | join(",")' <<<"$OUT")" = GONE_LISTENER,NEW_LISTENER,UNEXPECTED_OUTBOUND,WIDENED_BIND ] && echo 0 || echo 1)"
check "--json: every id is sw-<12 hex>, all distinct" "$(is "$(jq '[.findings[].id | select(test("^sw-[0-9a-f]{12}$"))] | unique | length' <<<"$OUT")" 4)"
ID_NEW2="$(jq -r '.findings[] | select(.class == "NEW_LISTENER") | .id' <<<"$OUT")"
check "same finding -> same ID when other findings change" "$(is "$ID_NEW2" "$ID_NEW")"
run check --redact; check "--redact: other ports -> <port>, 22 kept" "$( has "$OUT" 'NEW_LISTENER .*port=<port> proc=sw-drill' | grep -q 0 && has "$OUT" 'UNEXPECTED_OUTBOUND .*port=22 ' | grep -q 0 && hasnt "$OUT" '47321|9090|9877' | grep -q 0 && echo 0 || echo 1)"
check "RESULT line counts each class" "$(has "$OUT" '^RESULT: DRIFT findings=4 \(new 1 widened 1 gone 1 outbound 1\) allowlisted=0 -> exit 1$')"
run check --notify; check "--notify without NOTIFY_TOPIC sends nothing" "$( [ ! -f "$F/curl.url" ] && has "$OUT" 'NOTIFY_TOPIC not set' | grep -q 0 && echo 0 || echo 1)"
mkconf NOTIFY_TOPIC=sw-test-topic NOTIFY_PREFIX='[DRILL]' NOTIFY_SERVER=https://ntfy.invalid
run check --notify; check "--notify: one push to the configured topic, [DRILL] title" "$( [ "$(cat "$F/curl.url" 2>/dev/null)" = https://ntfy.invalid/sw-test-topic ] && grep -q '^Title: \[DRILL\] sockwatch validator: 4 drift finding(s)$' "$F/curl.hdr" && echo 0 || echo 1)"
check "--notify body is port-redacted and lists 4 findings" "$( [ "$(grep -c '^sw-' "$F/curl.body")" = 4 ] && ! grep -qE '47321|9090|9877' "$F/curl.body" && echo 0 || echo 1)"
mkconf
base_fixtures
run check --notify; check "--notify with no findings sends nothing" "$( [ $RC = 0 ] && [ ! -f "$F/curl.url" ] && echo 0 || echo 1)"

echo "== allowlist"
echo 'tcp   LISTEN 0      4096       127.0.0.1:41999      0.0.0.0:*    users:(("containerd",pid=14,fd=9))' > "$T/c.line"
sed -i '/:41234 /d' "$F/listen.host"; cat "$T/c.line" >> "$F/listen.host"     # containerd restarted on a new port
run check; check "ephemeral port change without allowlist -> NEW + GONE" "$( [ $RC = 1 ] && has "$OUT" 'new 1 widened 0 gone 1' | grep -q 0 && echo 0 || echo 1)"
printf '# test allowlist\nlisten tcp * containerd loopback   # CRI streaming port, new on every restart\n' > "$T/allow"; chmod 644 "$T/allow"
run check; check "allow 'listen tcp * containerd loopback' -> exit 0, allowlisted=2" "$( [ $RC = 0 ] && has "$OUT" 'allowlisted=2 -> exit 0' | grep -q 0 && echo 0 || echo 1)"
sed -i 's/127.0.0.1:41999 /0.0.0.0:41999   /' "$F/listen.host"
run check; check "allowlisted loopback scope does not cover a wildcard bind" "$( [ $RC = 1 ] && has "$OUT" 'NEW_LISTENER .*proc=containerd scope=none->wildcard' | grep -q 0 && echo 0 || echo 1)"
base_fixtures
sed -i 's/127.0.0.1:9090 /0.0.0.0:9090   /' "$F/listen.host"
printf 'listen tcp 9090 prometheus wildcard\n' > "$T/allow"
run check; check "allowlisted WIDENED_BIND" "$(is $RC 0)"
printf 'listen tcp 9090 prometheus ns=node\n' > "$T/allow"
run check; check "ns= limits a rule to one namespace" "$(is $RC 1)"
base_fixtures
echo '0      0          198.51.100.7:40100     203.0.113.77:22    users:(("sw-drill",pid=97,fd=3))' >> "$F/estab.host"
printf 'outbound tcp 22 *\n' > "$T/allow"
run check; check "allowlisted UNEXPECTED_OUTBOUND" "$( [ $RC = 0 ] && has "$OUT" 'allowlisted=1' | grep -q 0 && echo 0 || echo 1)"
base_fixtures
sed -i '/:9877 /d' "$F/listen.host"
printf 'listen tcp 9877 python3 loopback\n' > "$T/allow"
run check; check "allowlisted GONE_LISTENER" "$(is $RC 0)"
base_fixtures
for bad in 'listen tcp 70000 x' 'listen tcp 22' 'outbound udp 53 x' 'listen tcp 22 sshd everywhere' 'permit tcp 22 sshd' 'listen tcp 22 ss%hd'; do
  printf '%s\n' "$bad" > "$T/allow"
  run check; check "malformed allowlist '$bad' -> exit 2" "$(is $RC 2)"
done
printf 'listen tcp 22 sshd\n' > "$T/allow"; chmod 666 "$T/allow"
run check; check "world-writable allowlist -> exit 2" "$(is $RC 2)"
chmod 620 "$T/allow"; run check; check "group-writable allowlist -> exit 2" "$(is $RC 2)"
rm -f "$T/allow"

echo "== allowlist drop-ins (ALLOW_D = ALLOW.d)"
# the base code (no ALLOW_D) snapshots where this code refuses: keep the baseline so later sections see the same state
cp -p "$T/state/baseline.json" "$T/baseline.pre-dropin"
D="$T/allow.d"; FXC="$HERE/tests/fixtures/estab-logship-curl.ss"
# the drop-in body exactly as ../logship renders it (plan prints it under its path)
LSDROP="$(PFT_LS_CONF=/nonexistent bash "$HERE/../logship/pft-logship.sh" plan 2>/dev/null \
  | awk '/^== \/etc\/pft-sockwatch.allow.d\/pft-logship.allow$/ { on = 1; next } on && /^$/ { exit } on')"
check "logship plan renders its drop-in (outbound tcp 19532 curl)" "$(has "$LSDROP" '^outbound tcp 19532 curl$')"
base_fixtures; rm -rf "$D" "$T/allow"
cat "$FXC" >> "$F/estab.host"     # real ss row of pft-logship-check's curl probe (validator, redacted addresses)
run check; check "replay: logship curl probe without drop-in -> UNEXPECTED_OUTBOUND port=19532 proc=curl, exit 1" \
  "$( [ $RC = 1 ] && has "$OUT" '^FINDING sw-[0-9a-f]{12} UNEXPECTED_OUTBOUND ns=host proto=tcp port=19532 proc=curl ' | grep -q 0 \
      && has "$OUT" '^RESULT: DRIFT findings=1 \(new 0 widened 0 gone 0 outbound 1\) allowlisted=0 -> exit 1$' | grep -q 0 && echo 0 || echo 1)"
mkdir -m 755 "$D"
run check; check "empty drop-in dir -> same finding, no INFO line, no error" "$( [ $RC = 1 ] && hasnt "$OUT" '^INFO allowlist' | grep -q 0 && echo 0 || echo 1)"
printf '%s\n' "$LSDROP" > "$D/pft-logship.allow"; chmod 644 "$D/pft-logship.allow"
run check; check "replay: with logship's drop-in -> findings=0 allowlisted=1, exit 0" \
  "$( [ $RC = 0 ] && has "$OUT" '^RESULT: OK findings=0 \(new 0 widened 0 gone 0 outbound 0\) allowlisted=1 -> exit 0$' | grep -q 0 && echo 0 || echo 1)"
check "INFO line names the loaded drop-in" "$(has "$OUT" '^INFO allowlist drop-ins=1 \(pft-logship.allow\) in allow.d$')"
run check --json; check "--json: no finding, allowlisted 1" "$(jq -e '(.findings | length) == 0 and .allowlisted == 1' <<<"$OUT" >/dev/null 2>&1; echo $?)"
mkconf "ALLOW_D=$T/elsewhere.d"
run check; check "ALLOW_D in the env file overrides ALLOW.d (drop-in there is not read)" "$( [ $RC = 1 ] && has "$OUT" 'port=19532 proc=curl' | grep -q 0 && echo 0 || echo 1)"
mkconf
echo '0      0          198.51.100.7:40100     203.0.113.77:22    users:(("sw-drill",pid=97,fd=3))' >> "$F/estab.host"
printf 'outbound tcp 22 *\n' > "$T/allow"; chmod 644 "$T/allow"
run check; check "main allowlist + drop-in are one set -> allowlisted=2, exit 0" "$( [ $RC = 0 ] && has "$OUT" 'allowlisted=2 -> exit 0' | grep -q 0 && echo 0 || echo 1)"
rm -f "$T/allow"
run check; check "drop-in alone still applies without a main allowlist (22 now reported)" \
  "$( [ $RC = 1 ] && has "$OUT" 'port=22 proc=sw-drill' | grep -q 0 && hasnt "$OUT" 'port=19532' | grep -q 0 && echo 0 || echo 1)"
sed -i '/sw-drill/d' "$F/estab.host"

echo "== drop-in names and order"
mv "$D/pft-logship.allow" "$D/pft-logship.allow.bak"
printf 'this is not an allowlist line\n' > "$D/README"; printf 'garbage\n' > "$D/.pft-logship.allow.swp"
printf 'garbage\n' > "$D/x.allow~"; printf 'garbage\n' > "$D/y.allow.dpkg-old"; printf 'garbage\n' > "$D/.hidden.allow"
chmod 666 "$D/README" "$D/x.allow~"   # ignored files are not ownership-checked either
run check; check "other suffixes / dotfiles ignored (malformed + world-writable ones too) -> finding back, exit 1" \
  "$( [ $RC = 1 ] && has "$OUT" 'port=19532 proc=curl' | grep -q 0 && hasnt "$OUT" '^INFO allowlist' | grep -q 0 && echo 0 || echo 1)"
rm -f "$D"/*; rm -f "$D"/.[!.]*
printf 'outbound tcp 19532 curl\n' > "$D/b.allow"; printf '# nothing yet\n' > "$D/a.allow"; printf 'listen tcp 9 x\n' > "$D/Z.allow"
chmod 644 "$D"/*.allow
run check; check "drop-ins load in C-locale order (Z < a < b), comment-only file counts" \
  "$( [ $RC = 0 ] && has "$OUT" '^INFO allowlist drop-ins=3 \(Z.allow a.allow b.allow\) in allow.d$' | grep -q 0 && echo 0 || echo 1)"
printf '# header\n\nlisten tcp 70000 x\n' > "$D/a.allow"; printf 'outbound udp 53 x\n' > "$D/b.allow"
run check; check "two malformed drop-ins -> exit 2, the first in order is reported with FILE:LINE (a.allow:3)" \
  "$( [ $RC = 2 ] && has "$OUT" 'allow\.d/a\.allow:3: bad port 70000$' | grep -q 0 && hasnt "$OUT" 'b\.allow:1' | grep -q 0 && echo 0 || echo 1)"
printf 'permit tcp 22 sshd\n' > "$T/allow"; chmod 644 "$T/allow"
run check; check "main allowlist is read before the drop-ins (its error wins: allow:1)" "$( [ $RC = 2 ] && has "$OUT" '/allow:1: expected listen' | grep -q 0 && echo 0 || echo 1)"
rm -f "$T/allow"; printf '# ok\n' > "$D/a.allow"
run check; check "malformed line in a later drop-in -> exit 2 b.allow:1 bad proto" "$( [ $RC = 2 ] && has "$OUT" 'b\.allow:1: bad proto udp$' | grep -q 0 && echo 0 || echo 1)"
run snapshot; check "snapshot also refuses a malformed drop-in -> exit 2" "$(is $RC 2)"
rm -f "$D"/*.allow

echo "== drop-in safety (exit 2)"
printf 'outbound tcp 19532 curl\n' > "$D/pft-logship.allow"; chmod 666 "$D/pft-logship.allow"
run check; check "world-writable drop-in -> exit 2 naming it" "$( [ $RC = 2 ] && has "$OUT" 'pft-logship\.allow: drop-in is not owned by uid [0-9]+ or is group/world-writable' | grep -q 0 && echo 0 || echo 1)"
chmod 620 "$D/pft-logship.allow"; run check; check "group-writable drop-in -> exit 2" "$(is $RC 2)"
chmod 644 "$D/pft-logship.allow"; run check; check "control: same drop-in at 644 -> exit 0" "$(is $RC 0)"
run check --textfile; chmod 664 "$D/pft-logship.allow"; run check --textfile
check "unsafe drop-in with --textfile -> exit 2 and up 0 written" "$( [ $RC = 2 ] && tf up | grep -q '} 0$' && echo 0 || echo 1)"
chmod 644 "$D/pft-logship.allow"
printf 'outbound tcp 19532 curl\n' > "$T/target.txt"; chmod 644 "$T/target.txt"; ln -s "$T/target.txt" "$D/link.allow"
run check; check "symlinked drop-in -> exit 2 (not a regular file)" "$( [ $RC = 2 ] && has "$OUT" 'link\.allow: drop-in is not a regular file' | grep -q 0 && echo 0 || echo 1)"
rm -f "$D/link.allow"; ln -s "$T/nonexistent" "$D/dangling.allow"
run check; check "dangling symlink drop-in -> exit 2" "$(is $RC 2)"
rm -f "$D/dangling.allow"; mkdir "$D/sub.allow"
run check; check "directory named *.allow -> exit 2" "$(is $RC 2)"
rmdir "$D/sub.allow"
chmod 775 "$D"; run check; check "group-writable drop-in dir -> exit 2" "$( [ $RC = 2 ] && has "$OUT" 'drop-in dir .* is not owned by uid' | grep -q 0 && echo 0 || echo 1)"
chmod 757 "$D"; run check; check "world-writable drop-in dir -> exit 2" "$(is $RC 2)"
chmod 755 "$D"; run check; check "control: dir back to 755 -> exit 0" "$(is $RC 0)"
if [ "$(id -u)" != 0 ]; then   # a dir owned by another uid: root-owned /usr/share (the suite runs unprivileged)
  mkconf "ALLOW_D=/usr/share"; run check
  check "drop-in dir owned by another uid -> exit 2" "$( [ $RC = 2 ] && has "$OUT" 'drop-in dir /usr/share is not owned' | grep -q 0 && echo 0 || echo 1)"
fi
mkconf "ALLOW_D=$T/target.txt"; run check; check "ALLOW_D is a file -> exit 2" "$( [ $RC = 2 ] && has "$OUT" 'is not a directory' | grep -q 0 && echo 0 || echo 1)"
ln -s "$D" "$T/dirlink"; mkconf "ALLOW_D=$T/dirlink"; run check; check "ALLOW_D is a symlink -> exit 2" "$(is $RC 2)"
mkconf "ALLOW_D=$T/missing.d"; run check; check "ALLOW_D missing -> no error (finding reported, exit 1)" "$(is $RC 1)" "rc=$RC $(grep -E "^(RESULT|pft-sockwatch:)" <<<"$OUT" | head -2 | tr "\n" " ")"
mkconf; rm -rf "$D" "$T/dirlink" "$T/target.txt"; base_fixtures
cp -p "$T/baseline.pre-dropin" "$T/state/baseline.json"; rm -f "$T/baseline.pre-dropin"

echo "== baseline integrity preflights"
chmod 644 "$T/state/baseline.json"; run check; check "baseline mode 644 -> exit 2" "$(is $RC 2)"
chmod 600 "$T/state/baseline.json"
cp -p "$T/state/baseline.json" "$T/b.save"
echo '{"version": 2}' > "$T/state/baseline.json"; chmod 600 "$T/state/baseline.json"
run check; check "foreign/corrupt baseline -> exit 2" "$(is $RC 2)"
cp -p "$T/b.save" "$T/state/baseline.json"
mv "$T/state/salt" "$T/salt.save"; run check; check "missing salt -> exit 2" "$(is $RC 2)"
mv "$T/salt.save" "$T/state/salt"
run check; check "restored baseline -> exit 0" "$(is $RC 0)"

echo "== snapshot merges outbound classes; --reset replaces them"
sed -i '/"curl"/d' "$F/estab.host"
run snapshot; check "snapshot without the curl flow keeps the curl class (unchanged)" "$( has "$OUT" 'unchanged' | grep -q 0 && [ "$(jq '[.outbound[] | select(.proc == "curl")] | length' "$T/state/baseline.json")" = 1 ] && echo 0 || echo 1)"
run snapshot --reset; check "snapshot --reset drops it" "$(is "$(jq '[.outbound[] | select(.proc == "curl")] | length' "$T/state/baseline.json")" 0)"
base_fixtures
run check; check "curl flow after --reset -> UNEXPECTED_OUTBOUND" "$(has "$OUT" 'UNEXPECTED_OUTBOUND .*port=443 proc=curl')"
run snapshot; run check; check "re-snapshot accepts it -> exit 0" "$(is $RC 0)"
echo 'tcp   LISTEN 0      5          127.0.0.1:47321      0.0.0.0:*    users:(("sw-drill",pid=99,fd=3))' >> "$F/listen.host"
run snapshot; run check; check "snapshot accepts a new listener -> exit 0" "$(is $RC 0)"
base_fixtures
run check; check "...and reports it GONE once it stops" "$(has "$OUT" 'GONE_LISTENER .*proc=sw-drill')"
run snapshot; run check; check "snapshot after it stopped -> exit 0" "$(is $RC 0)"

echo "== IDs depend on the host salt"
echo 'tcp   LISTEN 0      5          127.0.0.1:47321      0.0.0.0:*    users:(("sw-drill",pid=99,fd=3))' >> "$F/listen.host"
run check; check "ID unchanged after unrelated re-snapshots" "$(is "$(fid NEW_LISTENER)" "$ID_NEW")"
cp -p "$T/state/salt" "$T/salt.save"; printf 'otherhostsalt' > "$T/state/salt"
run check; check "another salt -> another ID (not derivable from the port)" "$( [ "$(fid NEW_LISTENER)" != "$ID_NEW" ] && echo 0 || echo 1)"
cp -p "$T/salt.save" "$T/state/salt"
base_fixtures

echo "== CONTAINERS=none"
mkconf CONTAINERS=none
NSENTER=/nonexistent/nsenter DOCKER=/nonexistent/docker run check
check "CONTAINERS=none needs no nsenter/docker; node namespace listeners reported GONE" "$( [ $RC = 1 ] && [ "$(grep -c 'GONE_LISTENER ns=postfiatd' <<<"$OUT")" = 5 ] && echo 0 || echo 1)"
mkconf

echo "== pull (validator copies the peer's textfile)"
mkconf "PEER_LABEL=sentry" "PULL_SSH=env" "REMOTE_DIR=$T/remote"
printf 'pft_sockwatch_up{host="sentry"} 1\npft_sockwatch_findings{host="sentry",class="NEW_LISTENER"} 0\npft_sockwatch_last_run_timestamp_seconds{host="sentry"} 1797984823\n' > "$T/remote/pft_sockwatch_sentry.prom"
run pull; check "pull: valid peer textfile copied" "$( [ $RC = 0 ] && cmp -s "$T/remote/pft_sockwatch_sentry.prom" "$T/tf/pft_sockwatch_sentry.prom" && echo 0 || echo 1)"
sed -i 's/host="sentry"/host="validator"/' "$T/remote/pft_sockwatch_sentry.prom"; cp "$T/tf/pft_sockwatch_sentry.prom" "$T/keep.prom"
run pull; check "pull: wrong host label rejected, old copy kept" "$( [ $RC = 1 ] && cmp -s "$T/keep.prom" "$T/tf/pft_sockwatch_sentry.prom" && echo 0 || echo 1)"
printf 'node_evil{host="sentry"} 1\n' > "$T/remote/pft_sockwatch_sentry.prom"
run pull; check "pull: foreign metric rejected" "$(is $RC 1)"
mkconf "PEER_LABEL=validator" "PULL_SSH=env" "REMOTE_DIR=$T/remote"
run pull; check "pull: refuses to overwrite its own textfile" "$(is $RC 2)"
mkconf
run pull; check "pull: no PULL_SSH -> exit 2" "$(is $RC 2)"
check "no temp files left in the textfile dir" "$(is "$(find "$T/tf" -name '.*' -type f | wc -l)" 0)"

echo "== isolated (lo-only) container namespaces: ISOLATED_NS=skip (default) | watch"
cp "$F/docker.ps" "$T/ps.orig"; cp "$F/docker.inspect" "$T/inspect.orig"
add_ctr() { # ID NAME PID
  echo "$1" >> "$F/docker.ps"; echo "$1 /$2 $3 ${4:-none}" >> "$F/docker.inspect"
}
cat > "$F/listen.iso" <<'EOF'
tcp   LISTEN 0      5          127.0.0.1:8545       0.0.0.0:*    users:(("python3",pid=7,fd=3))
tcp   LISTEN 0      5            0.0.0.0:8546       0.0.0.0:*    users:(("python3",pid=7,fd=4))
EOF
printf '0      0             127.0.0.1:40300        127.0.0.1:8545  users:(("curl",pid=8,fd=3))\n' > "$F/estab.iso"
cat > "$F/listen.ctl" <<'EOF'
tcp   LISTEN 0      5          127.0.0.1:8545       0.0.0.0:*    users:(("python3",pid=7,fd=3))
EOF
: > "$F/estab.ctl"
S0="$(base_sha)"
# (a) isolated namespace beside the clean baseline: skipped, INFO line, metric 1, exit 0
add_ctr ddd sw-iso 4545
run check --textfile
check "(a) lo-only namespace skipped -> exit 0, RESULT: OK" "$( [ $RC = 0 ] && has "$OUT" '^RESULT: OK findings=0' | grep -q 0 && echo 0 || echo 1)"
check "(a) one INFO line with name and listener count" "$( [ "$(grep -c '^INFO isolated-ns' <<<"$OUT")" = 1 ] && has "$OUT" '^INFO isolated-ns skipped ns=sw-iso listeners=2 ' | grep -q 0 && echo 0 || echo 1)"
check "(a) textfile pft_sockwatch_isolated_ns_skipped 1, findings all 0" "$( tf 'isolated_ns_skipped\{host="validator"\} 1$' >/dev/null && [ "$(tf findings | grep -c '} 0$')" = 4 ] && echo 0 || echo 1)"
run check --json
check "(a) --json lists the skipped namespace, sw-iso in no finding" "$(is "$(jq -c '[.isolated_ns_skipped, ([.findings[] | select(.ns == "sw-iso")] | length)]' <<<"$OUT")" '[[{"ns":"sw-iso","listeners":2}],0]')"
run snapshot
check "(a) snapshot with it running -> unchanged (not recorded), INFO line" "$( [ $RC = 0 ] && has "$OUT" '^snapshot: unchanged' | grep -q 0 && has "$OUT" '^INFO isolated-ns skipped ns=sw-iso listeners=2' | grep -q 0 && [ "$(base_sha)" = "$S0" ] && echo 0 || echo 1)"
# (b) control: same listener in a namespace with eth0 -> NEW_LISTENER
add_ctr eee sw-ctl 4646 sw_drill_net
run check --textfile
check "(b) eth0 control namespace -> NEW_LISTENER, exit 1, still 1 skipped" "$( [ $RC = 1 ] && has "$OUT" '^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=sw-ctl proto=tcp port=8545 proc=python3 scope=none->loopback$' | grep -q 0 && has "$OUT" '^RESULT: DRIFT findings=1 ' | grep -q 0 && tf 'isolated_ns_skipped.* 1$' >/dev/null && echo 0 || echo 1)"
cp "$T/ps.orig" "$F/docker.ps"; cp "$T/inspect.orig" "$F/docker.inspect"; add_ctr ddd sw-iso 4545
# (c) watch mode compares it like any namespace
mkconf ISOLATED_NS=watch; run check --textfile
check "(c) ISOLATED_NS=watch -> 2 NEW_LISTENER in sw-iso, exit 1, metric 0, no INFO" "$( [ $RC = 1 ] && [ "$(grep -c 'NEW_LISTENER ns=sw-iso ' <<<"$OUT")" = 2 ] && tf 'isolated_ns_skipped.* 0$' >/dev/null && hasnt "$OUT" '^INFO' | grep -q 0 && echo 0 || echo 1)"
mkconf
# (d) the namespace gains eth0 -> watched again from that check on
netdev 4545 lo eth0; run check --textfile
check "(d) namespace gains eth0 -> 2 NEW_LISTENER (loopback + wildcard), metric 0" "$( [ $RC = 1 ] && has "$OUT" 'NEW_LISTENER ns=sw-iso proto=tcp port=8546 proc=python3 scope=none->wildcard' | grep -q 0 && has "$OUT" 'NEW_LISTENER ns=sw-iso proto=tcp port=8545 proc=python3 scope=none->loopback' | grep -q 0 && tf 'isolated_ns_skipped.* 0$' >/dev/null && echo 0 || echo 1)"
netdev 4545 lo; run check
check "(d) back to lo only -> skipped again, exit 0" "$(is $RC 0)"
netdev 4545; run check
check "(d) empty interface list is not 'isolated' -> watched" "$( [ $RC = 1 ] && has "$OUT" 'NEW_LISTENER ns=sw-iso' | grep -q 0 && echo 0 || echo 1)"
rm -f "$T/proc/4545/net/dev"; run check
check "(d) unreadable interface list -> watched (fail safe)" "$(is $RC 1)"
netdev 4545 lo
# (e) host and node namespace drift is still found beside a skipped namespace
echo 'tcp   LISTEN 0      5          127.0.0.1:47321      0.0.0.0:*    users:(("sw-drill",pid=99,fd=3))' >> "$F/listen.host"
sed -i '/:6006 /d' "$F/listen.node"
run check --textfile
check "(e) host NEW_LISTENER + node GONE_LISTENER beside a skipped namespace, exit 1" "$( [ $RC = 1 ] && has "$OUT" 'NEW_LISTENER ns=host proto=tcp port=47321 proc=sw-drill' | grep -q 0 && has "$OUT" 'GONE_LISTENER ns=postfiatd proto=tcp port=6006' | grep -q 0 && has "$OUT" '^RESULT: DRIFT findings=2 ' | grep -q 0 && has "$OUT" '^INFO isolated-ns skipped ns=sw-iso' | grep -q 0 && tf 'isolated_ns_skipped.* 1$' >/dev/null && echo 0 || echo 1)"
base_fixtures
# a namespace recorded while watched, then isolated: its baseline entries are excluded, not GONE
mkconf ISOLATED_NS=watch; run snapshot; mkconf
run check
check "baseline entries of a now-isolated namespace are not reported GONE" "$( [ $RC = 0 ] && has "$OUT" '^INFO isolated-ns skipped ns=sw-iso listeners=2' | grep -q 0 && echo 0 || echo 1)"
cp "$T/ps.orig" "$F/docker.ps"; cp "$T/inspect.orig" "$F/docker.inspect"
run check
check "...and GONE once that container is removed" "$( [ $RC = 1 ] && [ "$(grep -c 'GONE_LISTENER ns=sw-iso' <<<"$OUT")" = 2 ] && echo 0 || echo 1)"
run snapshot --reset; run check
check "re-snapshot without it -> exit 0, baseline back to the original sha256" "$( [ $RC = 0 ] && [ "$(base_sha)" = "$S0" ] && echo 0 || echo 1)"
# (f) invalid configuration -> exit 2 (check and snapshot), with or without --textfile
for bad in bogus SKIP '' ; do
  [ -n "$bad" ] || continue
  mkconf "ISOLATED_NS=$bad"; run check; check "(f) ISOLATED_NS=$bad -> check exit 2" "$( [ $RC = 2 ] && has "$OUT" 'bad ISOLATED_NS' | grep -q 0 && echo 0 || echo 1)"
done
mkconf ISOLATED_NS=bogus; run snapshot; check "(f) ISOLATED_NS=bogus -> snapshot exit 2, baseline untouched" "$( [ $RC = 2 ] && [ "$(base_sha)" = "$S0" ] && echo 0 || echo 1)"
run check --textfile; check "(f) ISOLATED_NS=bogus with --textfile -> up 0" "$( [ $RC = 2 ] && tf up | grep -q '} 0$' && echo 0 || echo 1)"
mkconf ISOLATED_NS=; run check; check "(f) empty ISOLATED_NS= -> default skip, exit 0" "$(is $RC 0)"
mkconf
base_fixtures

echo "== ownerless outbound re-sample (OUTBOUND_RESAMPLE_SECS, default 2)"
# An ssh to the peer that closes mid-scan: ss lists the established socket but no owner (proc "-").
OWNERLESS='0      0          198.51.100.7:40500     192.0.2.80:22'
S0="$(base_sha)"
# (1) vanished: gone in the re-sample -> dropped, INFO line, metric 1, exit 0; the re-sample waited >= 2 s
base_fixtures; echo "$OWNERLESS" >> "$F/estab.host"; cp "$F/estab.host" "$T/estab.host.with"
grep -v '192.0.2.80' "$T/estab.host.with" > "$F/estab.host.re"
t0="$(date +%s%N)"; run check --textfile; dt=$(( ($(date +%s%N) - t0) / 1000000 ))
check "(1) vanished ownerless flow -> exit 0, RESULT: OK" "$( [ $RC = 0 ] && has "$OUT" '^RESULT: OK findings=0' | grep -q 0 && echo 0 || echo 1)" "rc=$RC"
check "(1) one INFO transient-outbound line for it" "$( [ "$(grep -c '^INFO transient-outbound' <<<"$OUT")" = 1 ] && has "$OUT" '^INFO transient-outbound dropped ns=host proto=tcp port=22 proc=- flows=1 \(ownerless, gone after a 2 s re-sample\)$' | grep -q 0 && echo 0 || echo 1)"
check "(1) textfile pft_sockwatch_transient_outbound_dropped 1, findings all 0" "$( tf 'transient_outbound_dropped\{host="validator"\} 1$' >/dev/null && [ "$(tf findings | grep -c '} 0$')" = 4 ] && echo 0 || echo 1)"
check "(1) re-sampled once (2 established reads on host) after one 2 s wait (sleep 2 recorded, >= 2000 ms)" "$( [ "$(calls host)" = 2 ] && [ "$(cat "$F/sleep.args" 2>/dev/null)" = 2 ] && [ "$dt" -ge 2000 ] && echo 0 || echo 1)" "calls=$(calls host) sleep=$(paste -sd, "$F/sleep.args" 2>/dev/null) ms=$dt"
check "(1) remote address never printed" "$(hasnt "$OUT" '192\.0\.2\.80|198\.51')"
run check --json
check "(1) --json: transient_outbound_dropped listed, no address, no flow key" "$( [ "$(jq -c '.transient_outbound_dropped' <<<"$OUT")" = '[{"ns":"host","proto":"tcp","port":22,"proc":"-","flows":1}]' ] && hasnt "$OUT" '192\.0\.2|40500|flow"' | grep -q 0 && echo 0 || echo 1)"
# (2) persistent ownerless: still there in the re-sample -> UNEXPECTED_OUTBOUND proc=- kept, metric 0
cp "$T/estab.host.with" "$F/estab.host.re"
run check --textfile
check "(2) persistent ownerless flow -> UNEXPECTED_OUTBOUND proc=-, exit 1" "$( [ $RC = 1 ] && has "$OUT" '^FINDING sw-[0-9a-f]{12} UNEXPECTED_OUTBOUND ns=host proto=tcp port=22 proc=- scope=none->remote$' | grep -q 0 && has "$OUT" '^RESULT: DRIFT findings=1 ' | grep -q 0 && echo 0 || echo 1)"
check "(2) no INFO line, metric 0, re-sampled once" "$( hasnt "$OUT" '^INFO transient' | grep -q 0 && tf 'transient_outbound_dropped.* 0$' >/dev/null && [ "$(calls host)" = 2 ] && echo 0 || echo 1)"
sed 's/192.0.2.80:22$/192.0.2.80:22    users:(("ssh",pid=31,fd=3))/' "$T/estab.host.with" > "$F/estab.host.re"
run check; check "(2) same flow owned in the re-sample (any owner) -> still present, kept" "$( [ $RC = 1 ] && has "$OUT" 'UNEXPECTED_OUTBOUND ns=host proto=tcp port=22 proc=-' | grep -q 0 && echo 0 || echo 1)"
{ grep -v '192.0.2.80' "$T/estab.host.with"; echo '0      0          198.51.100.7:40500     192.0.2.81:22'; } > "$F/estab.host.re"
run check; check "(2) same local+remote port, other remote address -> another flow: dropped" "$( [ $RC = 0 ] && has "$OUT" 'INFO transient-outbound dropped ns=host .*port=22 proc=- flows=1' | grep -q 0 && echo 0 || echo 1)"
{ grep -v '192.0.2.80' "$T/estab.host.with"; echo '0      0          198.51.100.7:40501     192.0.2.80:22'; } > "$F/estab.host.re"
run check; check "(2) same remote, other local port -> another flow: dropped" "$(is $RC 0)"
echo '0      0          198.51.100.7:40600     192.0.2.82:22' >> "$F/estab.host"
cp "$T/estab.host.with" "$F/estab.host.re"
run check --textfile; check "(2) two ownerless flows of one class, one gone -> class kept, exit 1, metric 0" "$( [ $RC = 1 ] && has "$OUT" 'UNEXPECTED_OUTBOUND ns=host proto=tcp port=22 proc=-' | grep -q 0 && hasnt "$OUT" '^INFO transient' | grep -q 0 && tf 'transient_outbound_dropped.* 0$' >/dev/null && echo 0 || echo 1)"
grep -v '192.0.2.8[02]' "$T/estab.host.with" > "$F/estab.host.re"
run check --textfile; check "(2) ...both gone -> class dropped, flows=2, metric 2" "$( [ $RC = 0 ] && has "$OUT" 'INFO transient-outbound dropped ns=host .*port=22 proc=- flows=2 ' | grep -q 0 && tf 'transient_outbound_dropped.* 2$' >/dev/null && echo 0 || echo 1)"
# (3) owned, not in the baseline: never re-sampled, reported even if gone a moment later
base_fixtures; echo '0      0          198.51.100.7:40100     203.0.113.77:22    users:(("sw-drill",pid=97,fd=3))' >> "$F/estab.host"
grep -v sw-drill "$F/estab.host" > "$F/estab.host.re"
run check --textfile; check "(3) owned unexpected flow -> UNEXPECTED_OUTBOUND proc=sw-drill, no re-sample, metric 0" "$( [ $RC = 1 ] && has "$OUT" 'UNEXPECTED_OUTBOUND ns=host proto=tcp port=22 proc=sw-drill' | grep -q 0 && [ "$(calls host)" = 1 ] && tf 'transient_outbound_dropped.* 0$' >/dev/null && echo 0 || echo 1)" "calls=$(calls host)"
echo "$OWNERLESS" >> "$F/estab.host"; grep -v '192.0.2.80' "$F/estab.host" > "$F/estab.host.re"
run check; check "(3) owned unexpected + vanished ownerless -> only the owned one reported" "$( [ $RC = 1 ] && has "$OUT" '^RESULT: DRIFT findings=1 ' | grep -q 0 && has "$OUT" 'proc=sw-drill' | grep -q 0 && has "$OUT" '^INFO transient-outbound dropped .*proc=-' | grep -q 0 && echo 0 || echo 1)"
# (4) owned + baselined: no finding, no re-sample (no wait)
base_fixtures; grep -v curl "$F/estab.host" > "$F/estab.host.re"
run check --textfile; check "(4) owned baselined flows only -> exit 0, no re-sample, no wait, metric 0" "$( [ $RC = 0 ] && [ "$(calls host)" = 1 ] && [ "$(calls node)" = 1 ] && [ ! -e "$F/sleep.args" ] && tf 'transient_outbound_dropped.* 0$' >/dev/null && echo 0 || echo 1)" "calls host=$(calls host) node=$(calls node)"
cp -p "$T/state/baseline.json" "$T/b.rs"
echo "$OWNERLESS" >> "$F/estab.host"; run snapshot
check "(4) snapshot stores the ownerless class, never flows/nspid/addresses" "$( [ "$(jq -c 'keys' "$T/state/baseline.json")" = '["host","listeners","outbound","version"]' ] && [ "$(jq '[.outbound[] | select(.proc == "-")] | length' "$T/state/baseline.json")" = 1 ] && ! grep -q '192\.0\.2' "$T/state/baseline.json" && echo 0 || echo 1)"
grep -v '192.0.2.80' "$F/estab.host" > "$F/estab.host.re"
run check; check "(4) baselined ownerless class -> no finding, not re-sampled" "$( [ $RC = 0 ] && [ "$(calls host)" = 1 ] && hasnt "$OUT" '^INFO transient' | grep -q 0 && echo 0 || echo 1)"
cp -p "$T/b.rs" "$T/state/baseline.json"
# (5) re-sample failure: fail closed (findings kept, WARN), exit 1 - not 0, not 2
base_fixtures; echo "$OWNERLESS" >> "$F/estab.host"; grep -v '192.0.2.80' "$F/estab.host" > "$F/estab.host.re"; touch "$F/ss.refail"
run check --textfile; check "(5) re-sample ss error -> finding kept, WARN line, exit 1, up 1, metric 0" "$( [ $RC = 1 ] && has "$OUT" 'UNEXPECTED_OUTBOUND ns=host proto=tcp port=22 proc=-' | grep -q 0 && has "$OUT" '^WARN re-sample failed ns=host: ownerless outbound findings kept$' | grep -q 0 && tf up | grep -q '} 1$' && tf 'transient_outbound_dropped.* 0$' >/dev/null && echo 0 || echo 1)" "rc=$RC"
# container namespace (through nsenter), failure in one namespace keeps only that namespace's flows
base_fixtures; echo '0      0          172.18.0.2:51900        192.0.2.61:5005' >> "$F/estab.node"; grep -v 192.0.2.61 "$F/estab.node" > "$F/estab.node.re"
run check --textfile; check "(6) container namespace: vanished ownerless flow dropped via nsenter re-sample" "$( [ $RC = 0 ] && has "$OUT" '^INFO transient-outbound dropped ns=postfiatd proto=tcp port=5005 proc=- flows=1 ' | grep -q 0 && [ "$(calls node)" = 2 ] && [ "$(calls host)" = 1 ] && echo 0 || echo 1)"
run check --redact; check "(6) --redact: dropped non-public port prints as <port>" "$( has "$OUT" '^INFO transient-outbound dropped ns=postfiatd proto=tcp port=<port> proc=- ' | grep -q 0 && hasnt "$OUT" '5005' | grep -q 0 && echo 0 || echo 1)"
echo "$OWNERLESS" >> "$F/estab.host"; touch "$F/ss.refail"
run check; check "(6) re-sample failing in both namespaces -> both kept, 2 WARN lines" "$( [ $RC = 1 ] && [ "$(grep -c '^WARN re-sample failed' <<<"$OUT")" = 2 ] && has "$OUT" '^RESULT: DRIFT findings=2 ' | grep -q 0 && echo 0 || echo 1)"
# knob
base_fixtures; echo "$OWNERLESS" >> "$F/estab.host"; grep -v '192.0.2.80' "$F/estab.host" > "$F/estab.host.re"
mkconf OUTBOUND_RESAMPLE_SECS=0; run check
check "(7) OUTBOUND_RESAMPLE_SECS=0 -> no re-sample, no wait, ownerless flow reported (version-1 behaviour)" "$( [ $RC = 1 ] && [ "$(calls host)" = 1 ] && [ ! -e "$F/sleep.args" ] && has "$OUT" 'UNEXPECTED_OUTBOUND .*proc=-' | grep -q 0 && echo 0 || echo 1)"
mkconf OUTBOUND_RESAMPLE_SECS=1; t0="$(date +%s%N)"; run check; dt=$(( ($(date +%s%N) - t0) / 1000000 ))
check "(7) OUTBOUND_RESAMPLE_SECS=1 -> dropped after a 1 s re-sample (sleep 1 recorded)" "$( [ $RC = 0 ] && has "$OUT" 'gone after a 1 s re-sample' | grep -q 0 && [ "$(cat "$F/sleep.args" 2>/dev/null)" = 1 ] && [ "$dt" -ge 1000 ] && echo 0 || echo 1)" "ms=$dt"
for bad in 31 abc -1 1.5; do
  mkconf "OUTBOUND_RESAMPLE_SECS=$bad"; run check; check "(7) OUTBOUND_RESAMPLE_SECS=$bad -> exit 2" "$( [ $RC = 2 ] && has "$OUT" 'bad OUTBOUND_RESAMPLE_SECS' | grep -q 0 && echo 0 || echo 1)"
done
mkconf
base_fixtures
check "baseline unchanged by the re-sample block" "$(is "$(base_sha)" "$S0")"

echo "== promtool: ../alerts/sockwatch.rules.yml + tests, red control"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.16.0}"
if [ "${SKIP_PROMTOOL:-0}" = 1 ]; then
  echo "SKIP_PROMTOOL=1: skipped (ci/run-local.sh rules runs them)"
else
  A="$HERE/../alerts"
  ${DOCKER_CLI:-docker} run --rm --network none -v "$A:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules sockwatch.rules.yml >/dev/null 2>&1
  check "promtool check rules sockwatch.rules.yml" $?
  ${DOCKER_CLI:-docker} run --rm --network none -v "$A:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules sockwatch.tests.yml >/dev/null 2>&1
  check "promtool test rules sockwatch.tests.yml" $?
  check "the rule carries no page label (digest-only)" "$(grep -vE '^\s*#' "$A/sockwatch.rules.yml" | grep -q 'page' && echo 1 || echo 0)"
  check "prometheus.yml lists the rule file" "$(grep -q '^  - /etc/pft-alerts/sockwatch.rules.yml' "$A/prometheus.yml" && echo 0 || echo 1)"
  R="$T/red"; mkdir -p "$R"; cp "$A/sockwatch.rules.yml" "$A/sockwatch.tests.yml" "$R/"
  sed -i 's/^        for: 25m$/        for: 5m/' "$R/sockwatch.rules.yml"
  chmod 755 "$R"; chmod 644 "$R"/*
  if grep -q 'for: 5m' "$R/sockwatch.rules.yml" && ! ${DOCKER_CLI:-docker} run --rm --network none -v "$R:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules sockwatch.tests.yml >"$R/out" 2>&1 \
     && grep -q PFTSockwatchDrift "$R/out"; then rc=0; else rc=1; fi
  check "red control: hold 25m -> 5m makes the one-check-blip case fail" "$rc"
fi

run version; check "version" "$(is "$OUT" "pft-sockwatch 1")"
echo "RESULT: fails=$FAILS checks=$CHECKS"
[ "$FAILS" = 0 ]
