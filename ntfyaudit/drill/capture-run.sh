#!/usr/bin/env bash
# capture-run: one recorded two-host ntfy payload capture + classification (task steps 2 and 4: BEFORE and AFTER).
# Usage (as the agent user on the validator, from the repo root; uses sudo -n and `ssh relay`):
#   bash ntfyaudit/drill/capture-run.sh PHASE PUBDIR 2>&1 | tee LOG      PHASE = before | after
# What it does (nothing is sent to ntfy: every pusher pushes into the capture shim, see capture_pushers):
#   1 context    context_ntfyaudit.sh on both hosts, merged (host names, login users, ntfy topics/tokens) -> PRIV
#   2 rules      render_rules_ntfyaudit.py: every loaded alert rule's bridge payload with live label values (the
#                validator's Prometheus evaluates the sentry's rules too, so one render covers both hosts)
#   3 items      one "FAIL <item> changed: sha256" integrity page line per pft-integrity manifest item, both hosts
#                (the drive in step 4 changes one item only; this covers every name a real FAIL page could carry)
#   4 pushers    capture_pushers_ntfyaudit.sh on the validator, and on the sentry from a scratch copy of ntfyaudit/
#   5 classify   classify_ntfyaudit.py over everything with the merged context -> counts per class and sender
#   6 publish    PUBDIR gets COUNTS only, never payload text: <PHASE>-summary.json = classify status/counts per
#                class, findings without their match text, and payloads per (sender, source, host). Rendered rule
#                text pairs live label values (image tags, file names) with what the alert claims, so even a
#                redacted copy could describe an open weakness; it stays in PRIV. The redacted copy (every field
#                through redact_ntfyaudit.redact()) is still built in PRIV and re-classified: it must find 0.
#   7 installed  the INSTALLED send paths, one synthetic line holding every class (TEST-NET addresses, the host's
#                own name and first login user, a /home path, a version next to a USN id, a 64-hex id, a KEY=token
#                and the host's own ntfy topic): /usr/local/bin/pft-push page in its NTFY_OUTBOX mode (the
#                pft-integrity env file both hosts page with, scratch state, nothing sent) on both hosts, and scrub() inside the running pft-alert-bridge
#                container (validator). Classified with the merged context; text is printed only if it is clean.
#                PHASE before: the installed paths are expected to leak (red); after: 0 findings and every
#                <redacted:CLASS> present (green).
# RAW payloads and the context stay in PRIV (default ~/work/private/ntfyaudit-raw/<PHASE>-<stamp>, mode 0700).
# Exit: 0 clean (PHASE after) or classified (PHASE before), 1 a step failed or PHASE after has findings.
set -uo pipefail
export LC_ALL=C TZ=UTC
PHASE="${1:-}"; PUB="${2:-}"
case "$PHASE" in before | after) ;; *) echo "usage: $0 before|after PUBDIR" >&2; exit 2 ;; esac
[ -n "$PUB" ] || { echo "usage: $0 before|after PUBDIR" >&2; exit 2; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
PRIV="${NTFYAUDIT_PRIV:-$HOME/work/private/ntfyaudit-raw/$PHASE-$STAMP}"
RELAY="${RELAY:-relay}"
umask 077
mkdir -p "$PRIV" "$PUB"
FAILS=0
ts() { date -u +%FT%TZ; }
step() { echo; echo "== $* ($(ts))"; }
ok() { echo "CHECK ok   $*"; }
bad() { echo "CHECK FAIL $*"; FAILS=$((FAILS + 1)); }
R() { ssh -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes "$RELAY" "$@"; }
# every line printed from a tool is passed through the redactor (with the merged context once it exists)
scrub() { NTFYAUDIT_CONTEXT="$PRIV/ctx.json" python3 -I "$HERE/redact_ntfyaudit.py" --field log 2>/dev/null || echo "[log withheld]"; }

echo "capture-run $PHASE start $(ts) repo HEAD $(git -C "$REPO" rev-parse HEAD) dirty=$(git -C "$REPO" status --porcelain | wc -l)"
echo "PRIV = private raw dir (not published); PUB = $(basename "$PUB")"
echo "installed: pft-push $(pft-push version 2>/dev/null | head -1) | redactor $( [ -x /usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py ] && sha256sum < /usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py | cut -c1-12 || echo absent)"
echo "sentry:    pft-push $(R 'pft-push version 2>/dev/null | head -1') | redactor $(R '[ -x /usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py ] && sha256sum < /usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py | cut -c1-12 || echo absent')"

step "0 scratch copy of ntfyaudit/ on the sentry"
# shellcheck disable=SC2016  # $HOME expands on the sentry
RD="$(R 'mktemp -d -p "$HOME" ntfyaudit.XXXXXX')" || RD=""
if [ -n "$RD" ] && tar -C "$HERE" -cf - --exclude=__pycache__ --exclude=tests --exclude=drill . | R "tar -C '$RD' -xf -"; then
  ok "copied ntfyaudit/ to a scratch dir on the sentry ($(R "ls '$RD' | wc -l") files)"
else
  bad "scratch copy on the sentry"
fi
cleanup() { [ -z "$RD" ] || R "sudo -n rm -rf '$RD'" || true; }
trap cleanup EXIT

step "1 context (both hosts, merged; values never printed)"
# shellcheck disable=SC2024  # the output files belong to the agent user on purpose (PRIV is 0700)
if sudo -n bash "$HERE/context_ntfyaudit.sh" > "$PRIV/ctx-v.json" 2> "$PRIV/ctx-v.err"; then
  ok "validator $(cat "$PRIV/ctx-v.err")"
else
  bad "validator context (stderr withheld, see PRIV)"
fi
if R "sudo -n bash '$RD/context_ntfyaudit.sh'" > "$PRIV/ctx-s.json" 2> "$PRIV/ctx-s.err"; then
  ok "sentry $(cat "$PRIV/ctx-s.err")"
else
  bad "sentry context (stderr withheld, see PRIV)"
fi
if bash "$HERE/context_ntfyaudit.sh" --merge "$PRIV/ctx-v.json" "$PRIV/ctx-s.json" > "$PRIV/ctx.json"; then
  ok "merged context: $(jq -c '{hostnames: (.hostnames | length), usernames: (.usernames | length), secrets: (.secrets | length)}' "$PRIV/ctx.json")"
else
  bad "merge"
fi

step "2 rules: render every loaded alert rule"
python3 -I "$HERE/render_rules_ntfyaudit.py" --repo "$REPO" "$PRIV/rules.jsonl" 2>&1 | scrub
rc=${PIPESTATUS[0]}
if [ "$rc" = 0 ]; then ok "render_rules rc=0 payloads=$(wc -l < "$PRIV/rules.jsonl")"; else bad "render_rules rc=$rc"; fi

step "3 items: every pft-integrity manifest item as a FAIL page line"
items() { # $1 host label; stdin = manifest
  awk -F'\t' '!/^#/ && NF { print $1 }' | jq -Rc --arg h "$1" \
    '{sender: "integrity-item", source: "integrity/pft-integrity.sh:343", host: $h, mode: "page",
      fields: {title: "items", message: ("FAIL " + . + " changed: sha256")}}'
}
sudo -n cat /var/lib/pft-integrity/manifest.tsv | items validator > "$PRIV/items.jsonl"
R 'sudo -n cat /var/lib/pft-integrity/manifest.tsv' | items sentry >> "$PRIV/items.jsonl"
n="$(wc -l < "$PRIV/items.jsonl")"
if [ "$n" -gt 100 ]; then
  ok "integrity item lines=$n (validator $(grep -c '"host":"validator"' "$PRIV/items.jsonl"), sentry $(grep -c '"host":"sentry"' "$PRIV/items.jsonl"))"
else
  bad "integrity item lines=$n"
fi

step "4 pushers: drive every installed script pusher (capture shim, sends nothing)"
sudo -n bash "$HERE/capture_pushers_ntfyaudit.sh" "$PRIV/push-v" 2>&1 | scrub
rc=${PIPESTATUS[0]}
if [ "$rc" = 0 ]; then ok "validator capture_pushers rc=0"; else bad "validator capture_pushers rc=$rc"; fi
R "sudo -n bash '$RD/capture_pushers_ntfyaudit.sh' '$RD/out'" 2>&1 | scrub
rc=${PIPESTATUS[0]}
if [ "$rc" = 0 ]; then ok "sentry capture_pushers rc=0"; else bad "sentry capture_pushers rc=$rc"; fi
R "sudo -n cat '$RD/out/capture.jsonl'" > "$PRIV/push-s.jsonl" || bad "fetch sentry capture"
# shellcheck disable=SC2024  # read as root, written as the agent user into PRIV
sudo -n cat "$PRIV/push-v/capture.jsonl" > "$PRIV/push-v.jsonl" || bad "read validator capture"
for f in push-v push-s; do ok "$f records=$(wc -l < "$PRIV/$f.jsonl")"; done

step "5 classify (raw, merged context)"
ALL=("$PRIV/rules.jsonl" "$PRIV/items.jsonl" "$PRIV/push-v.jsonl" "$PRIV/push-s.jsonl")
python3 -I "$HERE/classify_ntfyaudit.py" --context "$PRIV/ctx.json" "${ALL[@]}" > "$PRIV/classify.json" 2> "$PRIV/classify.err"
crc=$?
echo "classify exit=$crc $(cat "$PRIV/classify.err")"
[ "$crc" != 2 ] || bad "classify execution error"
jq -r '"COUNT payloads " + (.counts.payloads | tostring)' "$PRIV/classify.json"
for c in ipv4-public ipv6-public hostname username home-path version-advisory container-id token; do
  echo "COUNT $c $(jq --arg c "$c" '.counts.by_class[$c] // 0' "$PRIV/classify.json")"
done
jq -r '.findings | group_by(.sender + " " + .host + " " + .field + " " + .class)[]
       | "FINDING " + (.[0] | .class + " " + .sender + " " + .host + " " + .field + " " + .source) + " x" + (length | tostring)' \
  "$PRIV/classify.json"
echo "SENDERS $(jq -rs '[.[] | .sender] | group_by(.) | map(.[0] + "=" + (length | tostring)) | join(" ")' "${ALL[@]}")"

step "6 publish counts (no payload text) to PUB; redacted copy built and re-classified in PRIV"
python3 -I - "$HERE" "$PRIV/ctx.json" "$PRIV/redacted.jsonl" "${ALL[@]}" <<'EOF' || bad "redacted copy"
import json, sys
sys.path.insert(0, sys.argv[1])
import redact_ntfyaudit as rd
ctx = rd.load_context(sys.argv[2])
with open(sys.argv[3], "w") as out:
    for path in sys.argv[4:]:
        for line in open(path):
            r = json.loads(line)
            r["fields"] = {k: rd.redact(v, ctx) if isinstance(v, str) else v for k, v in r["fields"].items()}
            out.write(json.dumps(r, sort_keys=True) + "\n")
EOF
python3 -I "$HERE/classify_ntfyaudit.py" --context "$PRIV/ctx.json" "$PRIV/redacted.jsonl" > "$PRIV/classify-red.json" 2> "$PRIV/classify-red.err"
prc=$?
if [ "$prc" = 0 ]; then
  ok "redacted copy re-classified: exit 0, $(jq -r '.counts | "payloads=\(.payloads) findings=\(.findings)"' "$PRIV/classify-red.json")"
else
  bad "redacted copy re-classify exit=$prc"
fi
jq -s '.' "${ALL[@]}" | jq --arg phase "$PHASE" --slurpfile c "$PRIV/classify.json" --slurpfile r "$PRIV/classify-red.json" '
  {phase: $phase, status: $c[0].status, counts: $c[0].counts, errors: $c[0].errors,
   findings: [$c[0].findings[] | del(.match)],
   redacted_copy: {status: $r[0].status, counts: $r[0].counts},
   payloads_by_source: (group_by([.sender, .source, .host]) | map({sender: .[0].sender, source: .[0].source,
                        host: .[0].host, payloads: length}))}' > "$PUB/$PHASE-summary.json" || bad "summary"
ok "published $PHASE-summary.json: $(jq -c '{status, payloads: .counts.payloads, findings: .counts.findings, sources: (.payloads_by_source | length)}' "$PUB/$PHASE-summary.json")"
(cd "$PUB" && sha256sum "$PHASE-summary.json")

step "7 installed send paths: one synthetic all-class line (nothing sent)"
# shellcheck disable=SC2016  # expands on the target host
PROBE='u="$(getent passwd | awk -F: '"'"'$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $1; exit }'"'"')"
e=/etc/pft-integrity.env; t="$(sed -n "s/^NTFY_TOPIC=//p" "$e" | tail -n 1)"
d="$(mktemp -d)"; trap "rm -rf $d" EXIT
txt="peer 203.0.113.9 / 2001:db8::7 on $(hostname -s) user $u file /home/$u/x.log openssl 3.0.2-0ubuntu1.10 USN-6457-1 id '"$(printf '3f%.0s' $(seq 32))"' NTFY_TOKEN=tk_abcdefghijklmnopqrstuvwxyz12 topic $t"
PFT_PUSH_ENV="$e" PFT_PUSH_STATE="$d/state" NTFY_OUTBOX="$d/outbox" PFT_PUSH_HOST=probe /usr/local/bin/pft-push page --key ntfyaudit-probe \
  --priority high "[DRILL] ntfyaudit probe: $txt" "$txt" >/dev/null 2>&1
echo "rc=$?" >&2
cat "$d/outbox" 2>/dev/null'
BPROBE='import os, sys, urllib.parse
sys.path.insert(0, "/app")
import ntfy_bridge as b
topic = urllib.parse.urlsplit(b.NTFY_URL).path.strip("/")
h, u = os.environ["PROBE_HOST"], os.environ["PROBE_USER"]
txt = ("peer 203.0.113.9 / 2001:db8::7 on %s user %s file /home/%s/x.log openssl 3.0.2-0ubuntu1.10 USN-6457-1 id %s "
       "NTFY_TOKEN=tk_abcdefghijklmnopqrstuvwxyz12 topic %s") % (h, u, u, "3f" * 32, topic)
# a bridge without scrub() (before the fix) POSTs the body unchanged
scrub = getattr(b, "scrub", lambda field, text: text)
print("high\t[FIRING] PFTDrill\t" + scrub("body", txt))'
probe_record() { # $1 sender $2 host; stdin = "prio<TAB>title<TAB>message" lines -> capture records
  jq -Rc --arg s "$1" --arg h "$2" 'split("\t") | {sender: $s, source: "installed", host: $h, mode: "page",
    fields: {priority: .[0], title: .[1], message: .[2]}}'
}
: > "$PRIV/installed.jsonl"
sudo -n bash -c "$PROBE" 2> "$PRIV/probe-v.err" | probe_record pft-push validator >> "$PRIV/installed.jsonl"
echo "pft-push validator $(cat "$PRIV/probe-v.err")"
R "sudo -n bash -c $(printf '%q' "$PROBE")" 2> "$PRIV/probe-s.err" | probe_record pft-push sentry >> "$PRIV/installed.jsonl"
echo "pft-push sentry $(cat "$PRIV/probe-s.err")"
pu="$(getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $1; exit }')"
sudo -n docker exec -e PROBE_HOST="$(hostname -s)" -e PROBE_USER="$pu" pft-alert-bridge python3 -c "$BPROBE" 2> "$PRIV/probe-b.err" | probe_record bridge validator >> "$PRIV/installed.jsonl"
echo "bridge scrub() exit=${PIPESTATUS[0]}"
n="$(wc -l < "$PRIV/installed.jsonl")"
if [ "$n" = 3 ]; then ok "installed probes: 3 records (pft-push validator + sentry, bridge)"; else bad "installed probes: $n of 3 records"; fi
python3 -I "$HERE/classify_ntfyaudit.py" --context "$PRIV/ctx.json" "$PRIV/installed.jsonl" > "$PRIV/classify-inst.json" 2>/dev/null
irc=$?
jq -r '.findings | group_by(.sender + " " + .host)[] | "INSTALLED " + .[0].sender + " " + .[0].host + " findings=" + (length | tostring) + " classes=" + ([.[].class] | unique | join(","))' "$PRIV/classify-inst.json"
while IFS= read -r line; do
  who="$(jq -r '.sender + " " + .host' <<<"$line")"
  if jq -e --slurpfile c "$PRIV/classify-inst.json" --arg w "$who" '[$c[0].findings[] | select(.sender + " " + .host == $w)] | length == 0' >/dev/null <<<"$line"; then
    echo "INSTALLED $who clean: $(jq -r '.fields.message' <<<"$line")"
    missing="$(for c in ipv4-public ipv6-public hostname username home-path version-advisory container-id token; do
      jq -e --arg c "<redacted:$c>" '.fields.message | contains($c)' >/dev/null <<<"$line" || printf '%s ' "$c"; done)"
    if [ "$PHASE" = after ]; then
      if [ -z "$missing" ]; then ok "AFTER installed $who: 0 findings, all 8 <redacted:CLASS> present"; else bad "AFTER installed $who: missing $missing"; fi
    fi
  else
    echo "INSTALLED $who has findings: text withheld"
    [ "$PHASE" = before ] || bad "AFTER installed $who still leaks"
  fi
done < "$PRIV/installed.jsonl"
echo "installed-path classify exit=$irc"

if [ "$PHASE" = after ]; then
  if [ "$crc" = 0 ]; then ok "AFTER: raw payloads classify clean (exit 0)"; else bad "AFTER: raw payloads still have findings (exit $crc)"; fi
fi
echo
echo "RESULT phase=$PHASE classify_exit=$crc fails=$FAILS ($(ts))"
[ "$FAILS" = 0 ]
