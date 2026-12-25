#!/usr/bin/env bash
# Review run for postfiatorg/postfiatd PR #55 (pkg/transport/hybridtls, focus hybridkem.go).
# Usage: review-run.sh <postfiatd clone> <scratch dir> <out dir>    (stdout; tee it to a log)
# Steps: 1 pins (head/base/main, scope, merge of head into main, images); 2 gofmt/vet/go test -race at head and
# merge with per-test counts; 3 specification evidence (pinned draft-ietf-tls-ecdhe-mlkem-05 + RFC 7748 by sha256,
# Go 1.24 crypto/tls lines from the pinned image, PR lines); 4 review-only test (TestReviewOracle N=1000,
# TestReviewEdges) at head and merge + oracle.py (Python stdlib) on both oracle files; 5 mutants (PR tests per
# mutant, then the review checks on each, N=100; MUTANTS_ONLY="M01 ..." limits the set for dry runs); 6 pinned citations. All Go/Python runs: docker --network none,
# read-only source mounts, 2g memory, ephemeral keys only. Ends with RESULT fails=N.
set -uo pipefail
export TZ=UTC LC_ALL=C
SRC=${1:?postfiatd clone}; SCR=${2:?scratch}; OUT=${3:?out}
HERE=$(cd "$(dirname "$0")" && pwd)
HEAD_SHA=9c072f402c8e68d3092e6ed8201782a24433e9c9
BASE_SHA=0085a1ff885d6a446369cf73a4430f75af22be55
GO_IMG=golang@sha256:1a6d4452c65dea36aac2e2d606b01b4a029ec90cc1ae53890540ce6173ea77ac
PY_IMG=python@sha256:df5f432ededef71dda688441d1e57f631b2427541ac6cce5cf65da41745d3f76
DRAFT_URL=https://www.ietf.org/archive/id/draft-ietf-tls-ecdhe-mlkem-05.txt
DRAFT_SHA=56e71ec9ebb07d649ba7b9af17b9386156f273de93dcdeb6f27bd534c2aca3c2
RFC_URL=https://www.rfc-editor.org/rfc/rfc7748.txt
RFC_SHA=279ca0ecc5e92e2962e27b846986aeb74729d9dd34bd4a04a362f80dcb596ad3
PKG=pkg/transport/hybridtls
N=${REVIEW_N:-1000}
FAILS=0
mkdir -p "$SCR" "$OUT"
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
step() { echo; echo "## $* ($(date -u +%T)Z)"; }
gorun() { # gorun <pkg dir> <out dir> <cmd...>: Go in the pinned image, no network, source copy writable for go test
  local pkg=$1 o=$2; shift 2
  mkdir -p "$SCR/gocache"
  docker run --rm --network none --memory 2g --cpus 2 -u "$(id -u):$(id -g)" -v "$pkg":/src -v "$o":/out -v "$SCR/gocache":/gocache -w /src \
    -e HOME=/tmp -e GOCACHE=/gocache -e GOFLAGS=-mod=mod -e GOTOOLCHAIN=local -e REVIEW_OUT=/out -e REVIEW_N="$N" \
    "$GO_IMG" "$@"; }
pyrun() { docker run --rm --network none --memory 1g -u "$(id -u):$(id -g)" -v "$HERE":/r:ro -v "$1":/d:ro "$PY_IMG" \
    python3 -I /r/oracle.py "/d/oracle.jsonl" "$2"; }

echo "pr55 review run - $(date -u +%FT%TZ)"
echo "bundle sha256: $(cd "$HERE" && sha256sum review-run.sh review_kem_test.go oracle.py mutants.py | awk '{printf "%s=%s ", $2, substr($1,1,16)}')"

step "1. pins"
git -C "$SRC" fetch -q origin main "pull/55/head:refs/review/pr55" || { echo "fetch failed"; exit 1; }
H=$(git -C "$SRC" rev-parse refs/review/pr55); M=$(git -C "$SRC" rev-parse origin/main)
echo "head=$H main=$M"
check "PR head = $HEAD_SHA" [ "$H" = "$HEAD_SHA" ]
check "merge-base(head, main) = base $BASE_SHA" [ "$(git -C "$SRC" merge-base "$H" "$M")" = "$BASE_SHA" ]
echo "main = $M ($( [ "$M" = "$BASE_SHA" ] && echo 'equals base' || echo 'moved past base'))"
git -C "$SRC" diff --stat "$BASE_SHA" "$H" | tail -n 8
check "scope: 7 files, all under $PKG or the workflow" \
  [ "$(git -C "$SRC" diff --name-only "$BASE_SHA" "$H" | grep -cv -e "^$PKG/" -e '^.github/workflows/go-hybridtls.yml$')" = 0 ]
check "base has no $PKG (package added by the PR)" [ -z "$(git -C "$SRC" ls-tree "$BASE_SHA" "$PKG")" ]
rm -rf "$SCR/head" "$SCR/merge"
git -C "$SRC" worktree prune
git -C "$SRC" worktree add -q --detach "$SCR/head" "$H"
git -C "$SRC" worktree add -q --detach "$SCR/merge" "$M"
git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge -q --no-edit "$H" >/dev/null; rc=$?
check "head merges into main without conflict" [ $rc = 0 ]
echo "tree head=$(git -C "$SCR/head" rev-parse 'HEAD^{tree}') merge=$(git -C "$SCR/merge" rev-parse 'HEAD^{tree}') pkg-tree head=$(git -C "$SCR/head" rev-parse "HEAD:$PKG") merge=$(git -C "$SCR/merge" rev-parse "HEAD:$PKG")"
check "package tree identical at head and merge" [ "$(git -C "$SCR/head" rev-parse "HEAD:$PKG")" = "$(git -C "$SCR/merge" rev-parse "HEAD:$PKG")" ]
echo "go image $GO_IMG: $(docker run --rm --network none "$GO_IMG" go version)"
echo "python image $PY_IMG: $(docker run --rm --network none "$PY_IMG" python3 -V)"
echo "go.mod: $(git -C "$SCR/head" show "HEAD:$PKG/go.mod" | tr '\n' ' ')"

for tree in head merge; do
  step "2. gofmt / vet / go test -race at $tree"
  P="$SCR/pkg-$tree"; rm -rf "$P"; cp -r "$SCR/$tree/$PKG" "$P"; mkdir -p "$OUT/$tree"
  # shellcheck disable=SC2016 # expanded inside the container
  gorun "$P" "$OUT/$tree" sh -c 'echo "gofmt -l: [$(gofmt -l .)]"; go vet ./... && echo "go vet rc=0"' > "$OUT/$tree/static.txt" 2>&1
  cat "$OUT/$tree/static.txt"
  check "$tree go vet rc=0" grep -qx 'go vet rc=0' "$OUT/$tree/static.txt"
  check "$tree gofmt -l empty" grep -qx 'gofmt -l: \[\]' "$OUT/$tree/static.txt"
  gorun "$P" "$OUT/$tree" go test -race -count=1 -json ./... > "$OUT/$tree/test.json" 2>"$OUT/$tree/test.err"; rc=$?
  python3 -I - "$OUT/$tree/test.json" "$tree" <<'PY'
import json, sys
c = {}
for line in open(sys.argv[1]):
    e = json.loads(line)
    if e.get("Test") and e["Action"] in ("pass", "fail", "skip"):
        c.setdefault(e["Action"], []).append(e["Test"])
kem = sorted(t for t in c.get("pass", []) if t.startswith("TestHybridKEM"))
print("COUNT %s pass=%d fail=%d skip=%d hybridkem_pass=%d %s" % (sys.argv[2], len(c.get("pass", [])),
      len(c.get("fail", [])), len(c.get("skip", [])), len(kem), ",".join(kem)))
for t in c.get("fail", []):
    print("FAILED", t)
PY
  check "$tree go test -race rc=0" [ $rc = 0 ]
done

step "3. specification evidence"
curl -sf -o "$SCR/draft05.txt" "$DRAFT_URL"; curl -sf -o "$SCR/rfc7748.txt" "$RFC_URL"
check "draft-ietf-tls-ecdhe-mlkem-05 sha256 = $DRAFT_SHA" [ "$(sha256sum < "$SCR/draft05.txt" | cut -c1-64)" = "$DRAFT_SHA" ]
check "rfc7748.txt sha256 = $RFC_SHA" [ "$(sha256sum < "$SCR/rfc7748.txt" | cut -c1-64)" = "$RFC_SHA" ]
for r in 192,196 231,235 251,254 256,259 261,263 267,269; do
  echo "--- draft-05 L${r/,/-}"; sed -n "${r}p" "$SCR/draft05.txt" | nl -ba -v "${r%,*}" -w4 -s': '
done
echo "--- rfc7748 L577-601 + L768-777 (oracle.py self-test vectors)"
sed -n '577,578p;582,583p;587,588p;590,591p;595,596p;600,601p;768,777p' "$SCR/rfc7748.txt"
docker run --rm --network none "$GO_IMG" sh -c 'cd /usr/local/go/src/crypto/tls
  for s in handshake_client.go:162,178 handshake_server_tls13.go:278,289 handshake_client_tls13.go:477,504; do
    f=${s%%:*}; r=${s#*:}; echo "--- go1.24 crypto/tls/$f L${r%,*}-${r#*,}"; awk -v a="${r%,*}" -v b="${r#*,}" "NR>=a && NR<=b {printf \"%4d: %s\n\", NR, \$0}" "$f"; done'
echo "--- PR hybridkem.go key lines (grep -n at head)"
grep -n -e 'mlkem.GenerateKey768' -e 'ek.Encapsulate' -e 'kemDK.Decapsulate' -e 'h.Write(ss' -e 'h.Write(server' -e 'h.Write(client' \
  -e 'h.Write(ciphertext)' -e 'hybrid-tls key confirmation' -e 'switch tamper' -e 'case Truncate' -e 'return nil, fmt.Errorf' \
  -e 'False with a nil DecapsulationError' -e 'NewPublicKey(flight' -e 'share.x25519.ECDH' "$SCR/head/$PKG/hybridkem.go"

for tree in head merge; do
  step "4. review-only test (oracle N=$N + edges) at $tree"
  P="$SCR/rev-$tree"; rm -rf "$P"; cp -r "$SCR/$tree/$PKG" "$P"; cp "$HERE/review_kem_test.go" "$P/"
  O="$OUT/$tree/review"; mkdir -p "$O"
  gorun "$P" "$O" go test -count=1 -run '^TestReview' -v . > "$O/review.txt" 2>&1; rc=$?
  grep -E '^(ORACLE|EDGE|CLASS|--- |ok|FAIL)' "$O/review.txt"
  check "$tree review test rc=0" [ $rc = 0 ]
  check "$tree ORACLE go runs=$N mismatches=0" grep -q "^ORACLE go runs=$N mismatches=0 " "$O/review.txt"
  check "$tree RunHybridHandshake x$N all success decisions" grep -q "^ORACLE run_hybrid_handshake runs=$N failed=0 decisions=$N success_decisions=$N " "$O/review.txt"
  check "$tree EDGE rows 17, all match" [ "$(grep -c '^EDGE .*"match":true' "$O/review.txt")" = 17 ]
  check "$tree CLASS rows 7" [ "$(grep -c '^CLASS ' "$O/review.txt")" = 7 ]
  pyrun "$O" "$N" | tee "$O/oracle-py.txt"
  check "$tree oracle.py RESULT oracle fails=0" grep -qx 'RESULT oracle fails=0' "$O/oracle-py.txt"
  sha256sum "$O/oracle.jsonl" | sed "s|$OUT|<out>|"
done

step "5. mutants (hybridkem.go at head)"
python3 -I "$HERE/mutants.py" list
python3 -I "$HERE/mutants.py" check "$SCR/head/$PKG/hybridkem.go"; rc=$?
check "every mutant's old text occurs once at head" [ $rc = 0 ]
gorun "$SCR/pkg-head" "$OUT/head" go test -count=1 ./... > "$OUT/mutant-baseline.txt" 2>&1; rc=$?
tail -1 "$OUT/mutant-baseline.txt"
check "mutant baseline: PR tests pass unmutated (no -race)" [ $rc = 0 ]
MN=100; MDONE=0
for id in ${MUTANTS_ONLY:-$(python3 -I "$HERE/mutants.py" list | awk '{print $2}')}; do
  P="$SCR/mut-$id"; rm -rf "$P"; cp -r "$SCR/head/$PKG" "$P"; mo="$OUT/mutants/$id"; mkdir -p "$mo"
  python3 -I "$HERE/mutants.py" apply "$id" "$P/hybridkem.go"
  diff -u "$SCR/head/$PKG/hybridkem.go" "$P/hybridkem.go" | sed -n '3,$p' | grep '^[-+]' | sed "s/^/DIFF $id /"
  gorun "$P" "$mo" go test -count=1 -json ./... > "$mo/pr-tests.json" 2>&1; prc=$?
  killers=$(python3 -I -c '
import json, sys
f = set()
for l in open(sys.argv[1]):
    try: e = json.loads(l)
    except ValueError: continue
    if e.get("Test") and e.get("Action") == "fail": f.add(e["Test"].split("/")[0])
print(",".join(sorted(f)) or "-")' "$mo/pr-tests.json")
  cp "$HERE/review_kem_test.go" "$P/"
  N=$MN gorun "$P" "$mo" go test -count=1 -run '^TestReview' -v . > "$mo/review.txt" 2>&1; rrc=$?
  pyrun "$mo" "$MN" > "$mo/oracle-py.txt" 2>&1; orc=$?
  redges=$(python3 -I -c '
import json, sys
bad = [json.loads(l[5:])["id"] for l in open(sys.argv[1]) if l.startswith("EDGE ") and not json.loads(l[5:])["match"]]
print(",".join(bad))' "$mo/review.txt")
  pyc=$(grep -o 'by_check={[^}]*}' "$mo/oracle-py.txt" | head -1)
  result=$([ $prc != 0 ] && echo killed || echo survived)
  detected=$([ $prc != 0 ] || [ $rrc != 0 ] || [ $orc != 0 ] && echo yes || echo no)
  echo "MUTANT_RESULT $id pr_tests=$result killers=$killers review_test_rc=$rrc review_edge_mismatch=${redges:--} oracle_py_rc=$orc $pyc detected=$detected"
  pred=$(python3 -I "$HERE/mutants.py" list | awk -v i="$id" '$2==i {print $4}')
  check "$id prediction $pred (K=killed by PR tests, S=survives them)" [ "$pred" = "predict=$([ "$result" = killed ] && echo K || echo S)" ]
  check "$id detected by PR tests or review checks" [ "$detected" = yes ]
  chmod -R u+w "$P"; rm -rf "$P"; MDONE=$((MDONE + 1))
done

[ -n "${MUTANTS_ONLY:-}" ] && echo "# MUTANTS_ONLY set (dry run): $MDONE mutants run"
check "all 18 mutants run" [ "$MDONE" = 18 ]

step "6. pinned citations (hybridkem.go at head)"
cite() { local line=$1 text=$2; local got; got=$(sed -n "${line}p" "$SCR/head/$PKG/hybridkem.go")
  echo "L$line: $got"; check "hybridkem.go L$line contains: $text" grep -qF -- "$text" <<<"$got"; }
cite 103 'ConfirmationOK reports whether the key-confirmation tags'
cite 104 'matched. False with a nil DecapsulationError is the signature'
cite 105 'of a tampered flight detected at key confirmation.'
cite 133 'h.Write(ssX25519)'
cite 134 'h.Write(ssKEM)'
cite 154 'h.Write(clientX25519Pub)'
cite 189 'kemDK, err := mlkem.GenerateKey768()'
cite 191 'return nil, fmt.Errorf("generate ML-KEM-768 key: %w", err)'
cite 201 'ek := kemDK.EncapsulationKey()'
cite 202 'ssKEM, ct := ek.Encapsulate()'
cite 223 'switch tamper {'
cite 231 'flight.ciphertext = flight.ciphertext[:10]'
cite 248 'ssKEM, err := share.kemDK.Decapsulate(flight.ciphertext)'
cite 260 'ssX, err := share.x25519.ECDH(clientXPub)'
cite 262 'return fmt.Errorf("server X25519 agreement: %w", err)'
cite 6 'as used by X25519MLKEM768'
cite 142 'mac.Write([]byte("hybrid-tls key confirmation"))'
cite 152 'h.Write(serverEK)'
cite 155 'h.Write(ciphertext)'
cite 160 'and logs one'
cite 161 'structured decision event for the run'
cite 267 'if !hmac.Equal(want, flight.tag) {'
cite 270 'result.ConfirmationOK = true'

git -C "$SRC" worktree remove --force "$SCR/head"; git -C "$SRC" worktree remove --force "$SCR/merge"
chmod -R u+w "$SCR" 2>/dev/null; rm -rf "$SCR"/pkg-* "$SCR"/rev-*
echo
echo "RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
