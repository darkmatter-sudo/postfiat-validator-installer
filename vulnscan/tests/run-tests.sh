#!/usr/bin/env bash
# Offline tests for pft-vulnscan.sh + vulnscan_parse.py: stub curl, stub oscap (writes a results file built by
# make_fixture.py), stub dpkg-query, fake clock, temp cache/textfile dirs. No root; nothing on the host changes.
# Section 9 additionally runs the REAL oscap (if installed) on a fixture feed that points at the installed `bash`
# package: known-old positive control (true) and fixed-package / absent-package controls (false).
#   bash vulnscan/tests/run-tests.sh [SCRIPT [PARSER]]   (defaults ../pft-vulnscan.sh ../vulnscan_parse.py)
# Prints one PASS/FAIL line per assertion and "RESULT: N/M passed"; exit 0 only if all passed.
# shellcheck disable=SC2016,SC2034  # check() eval()s its single-quoted condition; L/J are read there
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="${1:-$HERE/../pft-vulnscan.sh}"
P="${2:-$HERE/../vulnscan_parse.py}"
MK="$HERE/make_fixture.py"
T="$(mktemp -d -p "${TEST_TMPDIR:-$HOME/.cache}")"; trap 'rm -rf "${T:?}"' EXIT
pass=0; total=0
ok()  { total=$((total + 1)); pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { total=$((total + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }   # NAME CONDITION (subshell: an exit in it is a FAIL)
has()   { grep -qxF -- "$2" "$1"; }                              # FILE LINE (exact)
NOW=4070908800    # 2099-01-01T00:00:00Z = the fixture feed's default <oval:timestamp>
L='host="validator"'
mkdir -p "$T/bin" "$T/tf" "$T/cache" "$T/srv"

# stub curl: mode in $T/curl_mode (200 | 304 | fail | 304stale | 304fail | cache | cache304); serves
# $T/srv/feed.xml.bz2; records its args in $T/curl_args (last call) and appends them to $T/curl_calls.
# 304stale/304fail: 304 to a request with an ETag (a content cache holding an old copy), 200 / network failure to one
# without. cache/cache304: a content cache that answers every URL without a query string from its old copy
# ($T/srv/feed.xml.bz2: 200, or 304 if the request has an ETag) and only a URL with a query from the origin
# ($T/srv/origin.xml.bz2: 200).
cat > "$T/bin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" > "$T/curl_args"; printf '%s\n' "\$*" >> "$T/curl_calls"
out=""; esave=""; cond=0; url=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift ;; --etag-save) esave="\$2"; shift ;; --etag-compare) cond=1; shift ;; -w|--max-time|-H) shift ;; -*) ;; *) url="\$1" ;; esac
  shift
done
mode="\$(cat "$T/curl_mode")"
case "\$mode" in 304stale) [ \$cond = 1 ] && mode=304 || mode=200 ;; 304fail) [ \$cond = 1 ] && mode=304 || mode=fail ;; esac
case "\$mode" in cache|cache304)
  case "\$url" in *\\?*) mode=origin ;; *) [ "\$mode" = cache304 ] && [ \$cond = 1 ] && mode=304 || mode=200 ;; esac ;; esac
case "\$mode" in
  origin) cp "$T/srv/origin.xml.bz2" "\$out"; echo '"etag-2"' > "\$esave"; printf 200 ;;
  200) cp "$T/srv/feed.xml.bz2" "\$out"; echo '"etag-1"' > "\$esave"; printf 200 ;;
  304) : > "\$esave"; printf 304 ;;
  fail) echo "curl: (6) Could not resolve host: security-metadata.canonical.com" >&2; printf 000; exit 6 ;;
esac
EOF
# stub oscap: `oscap oval eval --results R FEED`; extra make_fixture args in $T/oscap_args; fails if $T/oscap_fail
cat > "$T/bin/oscap" <<EOF
#!/bin/bash
[ -e "$T/oscap_fail" ] && { echo "OpenSCAP Error: Unable to open file" >&2; exit 1; }
[ "\$1 \$2 \$3" = "oval eval --results" ] || exit 9
# shellcheck disable=SC2046
python3 -I "$MK" results "\$5" "\$4" \$(cat "$T/oscap_args" 2>/dev/null) || exit 1
echo "Evaluation done."
EOF
# stub dpkg-query: prints $T/kernels
cat > "$T/bin/dpkg-query" <<EOF
#!/bin/sh
cat "$T/kernels"
EOF
chmod +x "$T/bin/"*
printf 'linux-image-5.15.0-198-generic ii \nlinux-image-5.15.0-202-generic ii \nlinux-image-5.15.0-99-generic rc \n' > "$T/kernels"
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"

serve() { # [make_fixture feed args] -> $T/srv/feed.xml.bz2
  python3 -I "$MK" feed "$T/srv/feed.xml" "$@" && python3 -I -c 'import bz2, sys
open(sys.argv[2], "wb").write(bz2.compress(open(sys.argv[1], "rb").read()))' "$T/srv/feed.xml" "$T/srv/feed.xml.bz2"
}
run() { # [scan args] -> $T/out, $T/err, $T/rc  (env: UNAME, NOWV)
  PFT_VS_CONF="$T/conf" PFT_VS_CURL="$T/bin/curl" PFT_VS_OSCAP="${OSCAP_CMD:-$T/bin/oscap}" PFT_VS_DPKG_QUERY="$T/bin/dpkg-query" \
  PFT_VS_PARSER="$P" PFT_VS_NOW="${NOWV:-$NOW}" PFT_VS_UNAME_R="${UNAME:-5.15.0-202-generic}" PFT_VS_ROOT="$T/root" \
    bash "$S" scan "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
OUT="$T/tf/pft_vulnscan_validator.prom"
rc() { [ "$(cat "$T/rc")" = "$1" ]; }
up0() { has "$OUT" "pft_vulnscan_up{$L} 0" && ! grep -q '^pft_vulnscan_affected_usns' "$OUT"; }

echo "== 1. first scan: fetch (200), stub oscap, two affected USNs"
serve; echo 200 > "$T/curl_mode"; rm -f "$T/oscap_args"
run
check "rc 1 (findings)" 'rc 1'
check "fetch: fetched" 'grep -q "fetch: fetched" "$T/out"'
check "no --etag-compare without a cache" '! grep -q -- "--etag-compare" "$T/curl_args"'
check "row USN-9001-1 high archive, 2 CVEs, both binaries" 'grep -Eq "^USN-9001-1 +high +archive +2 +liboldpkg1 0:1.0-1 -> 2.0-1ubuntu0.1, oldpkg 0:1.0-1 -> 2.0-1ubuntu0.1$" "$T/out"'
check "row USN-9002-1 medium esm" 'grep -Eq "^USN-9002-1 +medium +esm +1 +esmpkg " "$T/out"'
check "fixed-package USN-9003-1 not reported" '! grep -q "USN-9003-1" "$T/out"'
check "RESULT line" 'grep -qx "RESULT: 2 affected USNs (0 critical, 1 high, 1 medium, 0 low, 0 negligible, 0 none, 0 unknown; 1 fixable only via Ubuntu Pro/ESM), 3 CVEs; reboot owed: no -> exit 1" "$T/out"'
check "metric up 1" 'has "$OUT" "pft_vulnscan_up{$L} 1"'
check "metric high/archive 1" 'has "$OUT" "pft_vulnscan_affected_usns{$L,severity=\"high\",fix=\"archive\"} 1"'
check "metric medium/esm 1" 'has "$OUT" "pft_vulnscan_affected_usns{$L,severity=\"medium\",fix=\"esm\"} 1"'
check "metric critical/archive 0" 'has "$OUT" "pft_vulnscan_affected_usns{$L,severity=\"critical\",fix=\"archive\"} 0"'
check "21 affected_usns series (7 severities x 3)" '[ "$(grep -c "^pft_vulnscan_affected_usns{" "$OUT")" = 21 ]'
check "metric cves 3" 'has "$OUT" "pft_vulnscan_affected_cves{$L} 3"'
check "last_success = now" 'has "$OUT" "pft_vulnscan_last_success_timestamp_seconds{$L} $NOW"'
check "feed timestamp = fixture <oval:timestamp>" 'has "$OUT" "pft_vulnscan_feed_timestamp_seconds{$L} $NOW"'
check "feed.meta sha256 = served file" 'grep -qx "sha256=$(sha256sum < "$T/srv/feed.xml.bz2" | cut -c1-64)" "$T/cache/feed.meta"'
check "textfile validates" 'PFT_VS_CONF=/nonexistent bash "$S" validate "$OUT" validator'
check "no temp files left (only the cache lock file)" '[ "$(find "$T/tf" "$T/cache" -name ".*" ! -name .lock -newer "$T/conf" | wc -l)" = 0 ] && [ -f "$T/cache/.lock" ]'

echo "== 2. --json (findings-producing)"
echo 304 > "$T/curl_mode"
run --json
check "rc 1" 'rc 1'
check "JSON: ok, exit_code 1, 2 findings, fix fields, versions, kernel" 'python3 -I -c "import json, sys
d = json.load(open(sys.argv[1]))
assert d[\"ok\"] is True and d[\"exit_code\"] == 1 and d[\"affected_usns\"] == 2 and d[\"host\"] == \"validator\"
f = {x[\"usn\"]: x for x in d[\"findings\"]}
assert f[\"USN-9001-1\"][\"fix\"] == \"archive\" and f[\"USN-9002-1\"][\"fix\"] == \"esm\"
assert f[\"USN-9001-1\"][\"cves\"] == [\"CVE-2099-0001\", \"CVE-2099-0002\"]
p = f[\"USN-9001-1\"][\"packages\"][1]
assert p == {\"binary\": \"oldpkg\", \"installed\": \"0:1.0-1\", \"fixed\": \"2.0-1ubuntu0.1\", \"pocket\": \"jammy\", \"source\": \"oldpkg\"}, p
assert d[\"kernel\"][\"reboot_owed\"] is False and len(d[\"feed_sha256\"]) == 64
" "$T/out"'
check "JSON output is one line, nothing else on stdout" '[ "$(wc -l < "$T/out")" = 1 ]'

echo "== 3. ETag caching: 304 keeps the cache"
run
check "rc 1" 'rc 1'
check "--etag-compare sent" 'grep -q -- "--etag-compare $T/cache/feed.etag" "$T/curl_args"'
check "fetch: not modified" 'grep -q "fetch: not modified" "$T/out"'

echo "== 4. clean host (fixed-package controls only)"
echo "--odd 900010000000=false --odd 900020000000=false" > "$T/oscap_args"
run
check "rc 0" 'rc 0'
check "RESULT 0 affected, exit 0" 'grep -qx "RESULT: 0 affected USNs (0 critical, 0 high, 0 medium, 0 low, 0 negligible, 0 none, 0 unknown; 0 fixable only via Ubuntu Pro/ESM), 0 CVEs; reboot owed: no -> exit 0" "$T/out"'
check "no table header" '! grep -q "^USN " "$T/out"'
check "metric cves 0" 'has "$OUT" "pft_vulnscan_affected_cves{$L} 0"'

echo "== 5. kernel / reboot owed"
UNAME=5.15.0-198-generic run
check "older running kernel: rc 1 with 0 USNs" 'rc 1'
check "kernel line" 'grep -qx "kernel   running 5.15.0-198-generic, newest installed 5.15.0-202-generic, reboot-required flag absent -> reboot owed: YES" "$T/out"'
check "kernel_outdated 1, reboot_owed 1" 'has "$OUT" "pft_vulnscan_kernel_outdated{$L} 1" && has "$OUT" "pft_vulnscan_reboot_owed{$L} 1"'
check "removed (rc) kernel ignored: 5.15.0-99 is not newest by sort -V" 'grep -q "newest installed 5.15.0-202-generic" "$T/out"'
UNAME=5.15.0-210-generic run
check "running NEWER than installed (e.g. a removed package): not outdated" 'rc 0 && has "$OUT" "pft_vulnscan_kernel_outdated{$L} 0"'
mkdir -p "$T/root/var/run"; touch "$T/root/var/run/reboot-required"
run
check "reboot-required flag: rc 1, owed 1, outdated 0" 'rc 1 && has "$OUT" "pft_vulnscan_reboot_owed{$L} 1" && has "$OUT" "pft_vulnscan_kernel_outdated{$L} 0"'
rm -f "$T/root/var/run/reboot-required"
run
check "flag removed: rc 0, owed 0" 'rc 0 && has "$OUT" "pft_vulnscan_reboot_owed{$L} 0"'
rm -f "$T/oscap_args"

echo "== 6. negative controls: every scan error is exit 2 + up 0, last_success carried over"
neg() { # NAME EXPECTED-MESSAGE (check() evals in its own frame: copy the message to a local first)
  local msg="$2"
  check "$1: rc 2" 'rc 2'
  check "$1: message '$2'" 'grep -qF -- "$msg" "$T/err" && grep -qF -- "RESULT: ERROR - " "$T/out"'
  check "$1: up 0, no affected series" 'up0'
  check "$1: last_success carried ($NOW)" 'has "$OUT" "pft_vulnscan_last_success_timestamp_seconds{$L} $NOW"'
  check "$1: last_run = this run" 'has "$OUT" "pft_vulnscan_last_run_timestamp_seconds{$L} ${NOWV:-$NOW}"'
}
NOWV=$((NOW + 8 * 86400)) run
NOWV=$((NOW + 8 * 86400)) neg "stale feed (8 days)" "feed is stale: timestamp 2099-01-01T00:00:00 is 8 days old (limit 7)"
check "stale feed: feed timestamp still exported" 'has "$OUT" "pft_vulnscan_feed_timestamp_seconds{$L} $NOW"'
NOWV=$((NOW + 7 * 86400)) run
check "feed exactly 7 days old: accepted (rc 1)" 'rc 1'
run   # back to a success at NOW, so every negative below must carry last_success = NOW
check "reset: success at NOW" 'rc 1 && has "$OUT" "pft_vulnscan_last_success_timestamp_seconds{$L} $NOW"'
echo "--omit 900030000000" > "$T/oscap_args"; run
neg "results missing a definition" "results do not match the feed: 1 definitions without a result"
echo "--odd 900030000000=error" > "$T/oscap_args"; run
neg "definition evaluated to error" "1 definitions evaluated to 'error'"
echo "--odd 900040000000=unknown" > "$T/oscap_args"; run
neg "definition evaluated to unknown" "1 definitions evaluated to 'unknown'"
echo "--inventory false" > "$T/oscap_args"; run
neg "inventory false (wrong release feed)" "inventory definition is 'false'"
echo "--dup 900010000000" > "$T/oscap_args"; run
neg "duplicate result" "results hold oval:com.ubuntu.jammy:def:900010000000 twice"
rm -f "$T/oscap_args"; touch "$T/oscap_fail"; run
neg "oscap fails" "oscap oval eval failed (rc 1: OpenSCAP Error: Unable to open file"
rm -f "$T/oscap_fail"
OSCAP_CMD=/nonexistent/oscap run
neg "oscap not installed" "/nonexistent/oscap not installed"
OSCAP_CMD=/nonexistent/oscap run --json
check "--json on error: one JSON line, ok false, exit 2" 'rc 2 && [ "$(wc -l < "$T/out")" = 1 ] && python3 -I -c "import json, sys
d = json.load(open(sys.argv[1])); assert d[\"ok\"] is False and d[\"exit_code\"] == 2 and d[\"error\"] == \"/nonexistent/oscap not installed\"" "$T/out"'

echo "== 7. corrupt / truncated / tampered feeds"
cp "$T/cache/feed.xml.bz2" "$T/good.bz2"; cp "$T/cache/feed.meta" "$T/good.meta"
head -c 300 "$T/good.bz2" > "$T/srv/feed.xml.bz2"; echo 200 > "$T/curl_mode"; run
check "truncated download refused, cache kept: rc 1 on the cached feed" 'rc 1 && grep -q "fetch: FAILED: downloaded file is not a complete bzip2 stream (cache kept)" "$T/out"'
check "cache unchanged after the bad download" 'cmp -s "$T/good.bz2" "$T/cache/feed.xml.bz2" && cmp -s "$T/good.meta" "$T/cache/feed.meta"'
echo fail > "$T/curl_mode"; run
check "network failure, cache kept: rc 1, reason shown" 'rc 1 && grep -q "fetch: FAILED: download failed (curl rc 6" "$T/out"'
printf 'X' | dd of="$T/cache/feed.xml.bz2" bs=1 seek=100 conv=notrunc 2>/dev/null; run
neg "cached feed tampered (1 byte)" "does not match feed.meta"
cp "$T/good.bz2" "$T/cache/feed.xml.bz2"
python3 -I "$MK" feed "$T/srv/full.xml"; head -c 4000 "$T/srv/full.xml" > "$T/srv/feed.xml"
python3 -I -c 'import bz2, sys; open(sys.argv[2], "wb").write(bz2.compress(open(sys.argv[1], "rb").read()))' "$T/srv/feed.xml" "$T/srv/feed.xml.bz2"
echo 200 > "$T/curl_mode"; run
neg "valid bz2 of a truncated XML" "feed does not parse"
serve --ts ""; run
neg "feed without <oval:timestamp>" "feed has no <oval:timestamp>"
check "no timestamp: feed timestamp metric 0" 'has "$OUT" "pft_vulnscan_feed_timestamp_seconds{$L} 0"'
rm -rf "$T/cache"; mkdir "$T/cache"; echo fail > "$T/curl_mode"; run
neg "no cache and no network" "no cached feed in $T/cache"
echo "garbage" > "$T/srv/feed.xml.bz2"; echo 200 > "$T/curl_mode"; run
neg "first download not bzip2" "no cached feed in $T/cache (fetch: FAILED: downloaded file is not a complete bzip2 stream"

echo "== 8. validate + pull"
printf 'pft_vulnscan_up{host="sentry"} 1\npft_vulnscan_last_run_timestamp_seconds{host="sentry"} 5\n' > "$T/ok.prom"
check "validate: good sentry file" 'bash "$S" validate "$T/ok.prom" sentry'
check "validate: wrong host label -> exit 2 + reason" '! bash "$S" validate "$T/ok.prom" validator > "$T/v" && grep -qx "line 1: first label is not host=\"validator\"" "$T/v"'
printf 'node_cpu{host="sentry"} 1\n' >> "$T/ok2.prom"; cat "$T/ok.prom" >> "$T/ok2.prom"
check "validate: foreign metric" '! bash "$S" validate "$T/ok2.prom" sentry > "$T/v" && grep -q "not a pft_vulnscan_ sample" "$T/v"'
printf 'pft_vulnscan_up{host="sentry"} 1\npft_vulnscan_last_run_timestamp_seconds{host="sentry"} abc\n' > "$T/bad.prom"
check "validate: malformed value" '! bash "$S" validate "$T/bad.prom" sentry > "$T/v" && grep -q "malformed sample" "$T/v"'
printf 'pft_vulnscan_last_run_timestamp_seconds{host="sentry"} 5\n' > "$T/noup.prom"
check "validate: no up sample" '! bash "$S" validate "$T/noup.prom" sentry > "$T/v" && grep -q "no pft_vulnscan_up sample" "$T/v"'
mkdir -p "$T/remote"; cp "$T/ok.prom" "$T/remote/pft_vulnscan_sentry.prom"
printf '#!/bin/sh\n# fake ssh: "cat -- FILE" on the remote = local cat\nshift; cat "$@"\n' > "$T/bin/fakessh"; chmod +x "$T/bin/fakessh"
printf 'TEXTFILE_DIR=%s\nREMOTE_DIR=%s\nPULL_SSH=%s\n' "$T/tf" "$T/remote" "$T/bin/fakessh" > "$T/pconf"
PFT_VS_CONF="$T/pconf" bash "$S" pull; echo $? > "$T/rc"
check "pull: rc 0, file copied" 'rc 0 && cmp -s "$T/ok.prom" "$T/tf/pft_vulnscan_sentry.prom"'
cp "$T/bad.prom" "$T/remote/pft_vulnscan_sentry.prom"
PFT_VS_CONF="$T/pconf" bash "$S" pull 2> "$T/err"; echo $? > "$T/rc"
check "pull: invalid remote file -> rc 2, old file kept" 'rc 2 && grep -q "validation failed: line 2: malformed sample" "$T/err" && cmp -s "$T/ok.prom" "$T/tf/pft_vulnscan_sentry.prom"'
rm -f "$T/remote/pft_vulnscan_sentry.prom"
PFT_VS_CONF="$T/pconf" bash "$S" pull 2> "$T/err"; echo $? > "$T/rc"
check "pull: fetch failure -> rc 1, old file kept, no temp left" 'rc 1 && cmp -s "$T/ok.prom" "$T/tf/pft_vulnscan_sentry.prom" && [ -z "$(find "$T/tf" -name ".pull-*")" ]'

echo "== 9. real oscap on a fixture feed (known-old / fixed-package / absent-package controls on the installed bash)"
if command -v oscap >/dev/null; then
  rm -rf "$T/cache"; mkdir "$T/cache"
  serve --real --ts "$(date -u +%FT%T)"; echo 200 > "$T/curl_mode"
  OSCAP_CMD=oscap NOWV="$(date -u +%s)" UNAME="$(uname -r)" run --json
  check "real oscap: rc 1" 'rc 1'
  check "real oscap: known-old USN-9001-1 (bash < 99:1.0) true with binary bash, archive" 'python3 -I -c "import json, sys
d = json.load(open(sys.argv[1])); f = {x[\"usn\"]: x for x in d[\"findings\"]}
assert set(f) == {\"USN-9001-1\", \"USN-9002-1\"}, set(f)
assert [p[\"binary\"] for p in f[\"USN-9001-1\"][\"packages\"]] == [\"bash\"] and f[\"USN-9001-1\"][\"fix\"] == \"archive\"
assert f[\"USN-9002-1\"][\"fix\"] == \"esm\" and f[\"USN-9001-1\"][\"packages\"][0][\"installed\"].startswith(\"0:5.1\")
" "$T/out"'
  check "real oscap: fixed-package USN-9003-1 (bash >= 0:1.0) and absent package USN-9004-1 not reported" '! grep -q "USN-900[34]-1" "$T/out"'
else
  bad "real oscap: oscap not installed (section 9 needs it)"
fi

echo "== 10. stale 304: a cache answers 304 for an old copy -> one unconditional GET (REFETCH_AGE_HOURS, default 24)"
rm -rf "$T/cache"; mkdir "$T/cache"; rm -f "$T/oscap_args"
serve; echo 200 > "$T/curl_mode"; run                                   # cache: feed with <oval:timestamp> = NOW
check "seed: fetched" 'rc 1 && grep -q "fetch: fetched" "$T/out"'
cp "$T/srv/feed.xml.bz2" "$T/old.bz2"
serve --ts 2099-01-02T01:00:00                                          # the origin now has a newer feed
echo 304stale > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$((NOW + 23 * 3600)) run
check "cached feed 23 h old: 304 accepted, one request, cache kept" 'rc 1 && grep -q "fetch: not modified$" "$T/out" && [ "$(wc -l < "$T/curl_calls")" = 1 ] && cmp -s "$T/old.bz2" "$T/cache/feed.xml.bz2"'
: > "$T/curl_calls"; NOWV=$((NOW + 25 * 3600)) run
check "cached feed 25 h old: message names the age and the refetch" 'grep -q "fetch: not modified, but cached feed is 25 h old (> 24 h) -> unconditional GET: fetched$" "$T/out"'
check "two requests: first with the ETag, second without it and with Cache-Control: no-cache" '[ "$(wc -l < "$T/curl_calls")" = 2 ] && sed -n 1p "$T/curl_calls" | grep -q -- "--etag-compare" && sed -n 2p "$T/curl_calls" | grep -v -q -- "--etag-compare" && sed -n 2p "$T/curl_calls" | grep -q -- "-H Cache-Control: no-cache"'
check "cache replaced by the newer feed, meta sha256 matches" 'cmp -s "$T/srv/feed.xml.bz2" "$T/cache/feed.xml.bz2" && grep -qx "sha256=$(sha256sum < "$T/srv/feed.xml.bz2" | cut -c1-64)" "$T/cache/feed.meta"'
check "feed timestamp metric = the newer feed" 'has "$OUT" "pft_vulnscan_feed_timestamp_seconds{$L} $((NOW + 25 * 3600))"'
check "scan still succeeds (up 1, rc 1 findings)" 'rc 1 && has "$OUT" "pft_vulnscan_up{$L} 1"'
cp "$T/old.bz2" "$T/srv/feed.xml.bz2"; echo 200 > "$T/curl_mode"; run    # back to the old cached copy
echo 304fail > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$((NOW + 30 * 3600)) run
check "stale 304 + unconditional GET fails: FAILED with both reasons, cached feed still used" 'rc 1 && grep -q "fetch: FAILED: not modified, but cached feed is 30 h old (> 24 h) -> unconditional GET: download failed (curl rc 6" "$T/out" && cmp -s "$T/old.bz2" "$T/cache/feed.xml.bz2" && has "$OUT" "pft_vulnscan_up{$L} 1"'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\nREFETCH_AGE_HOURS=48\n' "$T/cache" "$T/tf" > "$T/conf"
echo 304stale > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$((NOW + 30 * 3600)) run
check "REFETCH_AGE_HOURS=48 from the config: 30 h old copy accepted on 304" 'grep -q "fetch: not modified$" "$T/out" && [ "$(wc -l < "$T/curl_calls")" = 1 ]'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"
python3 -I "$MK" feed "$T/nots.xml" --ts ""; python3 -I -c 'import bz2, sys; open(sys.argv[2], "wb").write(bz2.compress(open(sys.argv[1], "rb").read()))' "$T/nots.xml" "$T/cache/feed.xml.bz2"
printf 'sha256=%s\n' "$(sha256sum < "$T/cache/feed.xml.bz2" | cut -c1-64)" > "$T/cache/feed.meta"
: > "$T/curl_calls"; run
check "cached feed without a timestamp: 304 is not trusted, unconditional GET" 'grep -q "fetch: not modified, but cached feed timestamp unreadable -> unconditional GET: fetched$" "$T/out" && [ "$(wc -l < "$T/curl_calls")" = 2 ]'

echo "== 11. stale content cache: only a URL with a query reaches the origin (2026-11-09: a plain no-cache GET got a 3-day-old copy)"
rm -rf "$T/cache"; mkdir "$T/cache"; rm -f "$T/oscap_args"
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"
serve; echo 200 > "$T/curl_mode"; : > "$T/curl_calls"; run              # cache: feed with <oval:timestamp> = NOW
check "fresh 200: fetched, exactly one request, no query string" 'rc 1 && grep -q "fetch: fetched$" "$T/out" && [ "$(wc -l < "$T/curl_calls")" = 1 ] && ! grep -q "nocache" "$T/curl_calls"'
cp "$T/srv/feed.xml.bz2" "$T/old.bz2"
serve --ts 2099-01-02T05:00:00; cp "$T/srv/feed.xml.bz2" "$T/srv/origin.xml.bz2"; cp "$T/old.bz2" "$T/srv/feed.xml.bz2"
NOWB=$((NOW + 30 * 3600))
echo cache304 > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWB run
check "stale 304: unconditional GET reaches the origin, fetched" 'rc 1 && grep -q "fetch: not modified, but cached feed is 30 h old (> 24 h) -> unconditional GET: fetched$" "$T/out"'
check "stale 304: 2nd request = FEED_URL?pft-vulnscan-nocache=NOW, no ETag, no-cache header" '[ "$(wc -l < "$T/curl_calls")" = 2 ] && sed -n 2p "$T/curl_calls" | grep -q -- "com.ubuntu.jammy.usn.oval.xml.bz2?pft-vulnscan-nocache=$NOWB$" && sed -n 2p "$T/curl_calls" | grep -v -q -- "--etag-compare" && sed -n 2p "$T/curl_calls" | grep -q -- "-H Cache-Control: no-cache"'
check "stale 304: cache = origin feed, meta sha256 matches, url= is FEED_URL without the query" 'cmp -s "$T/srv/origin.xml.bz2" "$T/cache/feed.xml.bz2" && grep -qx "sha256=$(sha256sum < "$T/srv/origin.xml.bz2" | cut -c1-64)" "$T/cache/feed.meta" && grep -qx "url=https://security-metadata.canonical.com/oval/com.ubuntu.jammy.usn.oval.xml.bz2" "$T/cache/feed.meta"'
check "stale 304: feed timestamp metric = origin feed" 'has "$OUT" "pft_vulnscan_feed_timestamp_seconds{$L} $((NOW + 29 * 3600))"'
rm -f "$T/cache/"*                                                      # no cache, no ETag: the cache's 200 is old
echo cache > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWB run
check "old 200 (no ETag): message names the age, unconditional GET fetched" 'rc 1 && grep -q "fetch: fetched, but downloaded feed is 30 h old (> 24 h) -> unconditional GET: fetched$" "$T/out"'
check "old 200: two requests, the 2nd with the query" '[ "$(wc -l < "$T/curl_calls")" = 2 ] && ! sed -n 1p "$T/curl_calls" | grep -q nocache && sed -n 2p "$T/curl_calls" | grep -q "?pft-vulnscan-nocache=$NOWB$"'
check "old 200: cache = origin feed" 'cmp -s "$T/srv/origin.xml.bz2" "$T/cache/feed.xml.bz2"'
cp "$T/old.bz2" "$T/srv/origin.xml.bz2"; rm -f "$T/cache/"*                # the origin has nothing newer either
echo cache > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWB run
check "origin also old: no recursion (exactly 2 requests), says so, scan still runs" 'rc 1 && [ "$(wc -l < "$T/curl_calls")" = 2 ] && grep -q "fetch: fetched, but downloaded feed is 30 h old (> 24 h) -> unconditional GET: fetched, but downloaded feed is 30 h old (> 24 h)$" "$T/out" && has "$OUT" "pft_vulnscan_up{$L} 1"'
echo 304stale > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWB run       # 304 + origin old: still 2 requests
check "stale 304 + origin old: 2 requests, says the downloaded feed is still old" '[ "$(wc -l < "$T/curl_calls")" = 2 ] && grep -q "fetch: not modified, but cached feed is 30 h old (> 24 h) -> unconditional GET: fetched, but downloaded feed is 30 h old (> 24 h)$" "$T/out"'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\nFEED_URL=https://mirror.example/f.xml.bz2?k=v\n' "$T/cache" "$T/tf" > "$T/conf"
echo cache304 > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWB run
check "FEED_URL with a query: cache-buster appended with &" 'sed -n 2p "$T/curl_calls" | grep -q -- "f.xml.bz2?k=v&pft-vulnscan-nocache=$NOWB$"'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"
check "no temp dirs left in the cache" '[ "$(find "$T/cache" -name ".fetch.*" | wc -l)" = 0 ]'

echo "== 12. forced refetch (../upstreamwatch heal: pft-vulnscan-heal.service = scan --force-fetch) and the cache lock"
rm -rf "$T/cache"; mkdir "$T/cache"; rm -f "$T/oscap_args"
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"
serve; echo 200 > "$T/curl_mode"; run                                   # seed: young copy (<oval:timestamp> = NOW)
cp "$T/srv/feed.xml.bz2" "$T/old.bz2"
serve --ts 2099-01-01T02:00:00; cp "$T/srv/feed.xml.bz2" "$T/srv/origin.xml.bz2"; cp "$T/old.bz2" "$T/srv/feed.xml.bz2"
NOWF=$((NOW + 3 * 3600))
echo cache304 > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWF run
check "control: copy 3 h old, a stale cache answers 304 -> kept (below REFETCH_AGE_HOURS: the 11-27 blind spot)" 'rc 1 && grep -q "fetch: not modified$" "$T/out" && [ "$(wc -l < "$T/curl_calls")" = 1 ] && cmp -s "$T/old.bz2" "$T/cache/feed.xml.bz2"'
: > "$T/curl_calls"; NOWV=$NOWF run --force-fetch
check "--force-fetch: exactly one request, no ETag, Cache-Control: no-cache, ?pft-vulnscan-nocache=NOW" 'rc 1 && [ "$(wc -l < "$T/curl_calls")" = 1 ] && ! grep -q -- "--etag-compare" "$T/curl_calls" && grep -q -- "-H Cache-Control: no-cache" "$T/curl_calls" && grep -q "?pft-vulnscan-nocache=$NOWF$" "$T/curl_calls"'
check "--force-fetch: says so, cache = origin feed, feed timestamp metric updated" 'grep -q "fetch: forced unconditional GET: fetched$" "$T/out" && cmp -s "$T/srv/origin.xml.bz2" "$T/cache/feed.xml.bz2" && has "$OUT" "pft_vulnscan_feed_timestamp_seconds{$L} $((NOW + 2 * 3600))"'
cp "$T/old.bz2" "$T/srv/origin.xml.bz2"; cp "$T/old.bz2" "$T/srv/feed.xml.bz2"; rm -f "$T/cache/"*
echo 200 > "$T/curl_mode"; run; echo cache > "$T/curl_mode"; : > "$T/curl_calls"; NOWV=$NOWF run --force-fetch
check "--force-fetch when the origin is old too: one request, no recursion, scan still up 1" 'rc 1 && [ "$(wc -l < "$T/curl_calls")" = 1 ] && grep -q "fetch: forced unconditional GET: fetched$" "$T/out" && has "$OUT" "pft_vulnscan_up{$L} 1"'
echo fail > "$T/curl_mode"; NOWV=$NOWF run --force-fetch
check "--force-fetch network failure: FAILED reason, cached feed still used" 'rc 1 && grep -q "fetch: forced unconditional GET: FAILED: download failed (curl rc 6" "$T/out" && has "$OUT" "pft_vulnscan_up{$L} 1"'
run --no-fetch --force-fetch
check "--no-fetch --force-fetch refused (rc 2, nothing written)" 'rc 2 && grep -q "exclude each other" "$T/err"'
echo cache > "$T/curl_mode"; : > "$T/curl_calls"
PFT_VS_CONF="$T/conf" PFT_VS_CURL="$T/bin/curl" PFT_VS_NOW=$NOWF bash "$S" fetch --force > "$T/out" 2> "$T/err"; echo $? > "$T/rc"
check "fetch --force: one cache-busting request, rc 0" 'rc 0 && [ "$(wc -l < "$T/curl_calls")" = 1 ] && grep -q "?pft-vulnscan-nocache=$NOWF$" "$T/curl_calls" && grep -q "^fetched" "$T/out"'
PFT_VS_CONF="$T/conf" PFT_VS_CURL="$T/bin/curl" bash "$S" fetch --bogus > "$T/out" 2> "$T/err"; echo $? > "$T/rc"
check "fetch --bogus refused (rc 2)" 'rc 2 && grep -q "usage: pft-vulnscan fetch" "$T/err"'
cp "$T/cache/feed.xml.bz2" "$T/locked.bz2"; cp "$T/tf/pft_vulnscan_validator.prom" "$T/locked.prom"
flock "$T/cache/.lock" sleep 6 & holder=$!; sleep 1
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\nLOCK_WAIT=1\n' "$T/cache" "$T/tf" > "$T/conf"
: > "$T/curl_calls"; s0=$(date +%s); run --force-fetch; s1=$(date +%s)
check "lock held by another run: scan --force-fetch waits LOCK_WAIT (1 s), exit 2, no request, cache + textfile untouched" 'rc 2 && grep -q "holds $T/cache/.lock (waited 1 s)" "$T/err" && [ ! -s "$T/curl_calls" ] && cmp -s "$T/locked.bz2" "$T/cache/feed.xml.bz2" && cmp -s "$T/locked.prom" "$OUT" && [ $((s1 - s0)) -ge 1 ]'
PFT_VS_CONF="$T/conf" PFT_VS_CURL="$T/bin/curl" bash "$S" fetch > "$T/out" 2> "$T/err"; echo $? > "$T/rc"
check "lock held: fetch exits 2 too" 'rc 2 && grep -q "holds" "$T/err"'
wait "$holder"
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\nLOCK_WAIT=30\n' "$T/cache" "$T/tf" > "$T/conf"
flock "$T/cache/.lock" sleep 2 & holder=$!; sleep 0.5
: > "$T/curl_calls"; s0=$(date +%s); NOWV=$NOWF run --force-fetch; s1=$(date +%s); wait "$holder"
check "lock released within LOCK_WAIT: the run waits, then fetches (one request)" 'rc 1 && [ "$(wc -l < "$T/curl_calls")" = 1 ] && [ $((s1 - s0)) -ge 1 ]'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\nLOCK_WAIT=x\n' "$T/cache" "$T/tf" > "$T/conf"
run
check "bad LOCK_WAIT refused" 'rc 2 && grep -q "LOCK_WAIT must be" "$T/err"'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"

echo "== 13. default FEED_URL follows the host's Ubuntu release (VERSION_CODENAME of PFT_VS_ROOT/etc/os-release)"
mkdir -p "$T/root/etc"; serve
feedurl() { # [os-release text] -> URL of the one fetch request (a missing os-release when no argument)
  rm -rf "$T/cache"; mkdir "$T/cache"; : > "$T/curl_calls"; echo 200 > "$T/curl_mode"; rm -f "$T/root/etc/os-release"
  [ $# = 0 ] || printf '%s\n' "$1" > "$T/root/etc/os-release"
  PFT_VS_CONF="$T/conf" PFT_VS_CURL="$T/bin/curl" PFT_VS_NOW=$NOW PFT_VS_ROOT="$T/root" bash "$S" fetch > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"; awk '{print $NF}' "$T/curl_calls"
}
O=https://security-metadata.canonical.com/oval/com.ubuntu
check "noble host (24.04): one request for the noble feed" '[ "$(feedurl "$(printf "ID=ubuntu\nVERSION_ID=\"24.04\"\nVERSION_CODENAME=noble")")" = "$O.noble.usn.oval.xml.bz2" ] && rc 0'
check "jammy host (22.04): the jammy feed (unchanged default)" '[ "$(feedurl "$(printf "ID=ubuntu\nVERSION_CODENAME=jammy")")" = "$O.jammy.usn.oval.xml.bz2" ] && rc 0'
check "control: no os-release -> jammy fallback" '[ "$(feedurl)" = "$O.jammy.usn.oval.xml.bz2" ]'
check "control: os-release without VERSION_CODENAME -> jammy fallback" '[ "$(feedurl "ID=ubuntu")" = "$O.jammy.usn.oval.xml.bz2" ]'
check "control: a codename that is not a plain word (../x) -> jammy, never spliced into the URL" '[ "$(feedurl "VERSION_CODENAME=../x")" = "$O.jammy.usn.oval.xml.bz2" ]'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\nFEED_URL=https://mirror.example/f.xml.bz2\n' "$T/cache" "$T/tf" > "$T/conf"
check "FEED_URL in the config still wins on a noble host" '[ "$(feedurl "VERSION_CODENAME=noble")" = "https://mirror.example/f.xml.bz2" ]'
printf 'CACHE_DIR=%s\nTEXTFILE_DIR=%s\n' "$T/cache" "$T/tf" > "$T/conf"; rm -f "$T/root/etc/os-release"

echo "RESULT: $pass/$total passed"
[ "$pass" = "$total" ]
