#!/usr/bin/env bash
# Hits the new names produce WITHOUT the new allowlist entries, on a fresh full
# clone (fork PR branch + every upstream branch): the base scanner with only the
# secret-field regex line taken from the PR head. Prints rule, path and a count
# per path, never a value or a line's content.
# Usage: inspect-hits.sh <expected-pr-head-sha>
set -uo pipefail
EXPECT=$1
BASE=f6fd31608933bd58c95a4b2d659e0c48d71531ca
SCAN=scripts/public-secret-scan
WORK=$(mktemp -d -p "$HOME/.cache" l1v2-sechits.XXXXXX)
chmod 755 "$WORK"
exec > >(sed -u "s#$HOME#~#g") 2>&1
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
echo "# l1v2-secret-scan-fields hit inspection $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q --branch secret-scan-seed-fields https://github.com/darkmatter-sudo/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git remote add upstream https://github.com/postfiatorg/postfiatl1v2.git
x git fetch -q upstream
echo "# upstream branches fetched: $(git branch -r --list 'upstream/*' | wc -l)"
HEAD_SHA=$(git rev-parse HEAD)
echo "# HEAD=$HEAD_SHA expected=$EXPECT match=$([ "$HEAD_SHA" = "$EXPECT" ] && echo yes || echo NO)"
git show "$BASE:$SCAN" > ../base-scan
git show "HEAD:$SCAN" > ../head-scan
python3 - ../base-scan ../head-scan ../rule-only-scan <<'EOF'
import sys
base, head, out = sys.argv[1:]
b = open(base).read().splitlines(keepends=True)
h = open(head).read().splitlines(keepends=True)
bi = [i for i, l in enumerate(b) if "master_seed_hex|spending_key_hex" in l]
hi = [i for i, l in enumerate(h) if "master_seed_hex|spending_key_hex" in l]
assert len(bi) == 1 and len(hi) == 1, (bi, hi)
b[bi[0]] = h[hi[0]]
open(out, "w").write("".join(b))
print(f"# rule-only-scan = base with base L{bi[0] + 1} replaced by head L{hi[0] + 1}")
EOF
chmod 755 ../rule-only-scan
x diff ../base-scan ../rule-only-scan
for args in "" "--history"; do
  echo "# --- rule-only-scan ${args:-(tracked tree)}: hits per rule and path"
  # shellcheck disable=SC2086
  POSTFIAT_SECRET_SCAN_ROOT=$PWD nice -n 15 ../rule-only-scan $args > ../out 2>&1
  echo "# exit=$?"
  sed -nE 's/^SECRET_SCAN finding rule=([^ ]+) location=(.*):[0-9]+$/\1 \2/p' ../out | sort | uniq -c
  grep -E 'mode=' ../out
done
echo "# done $(date -u +%FT%TZ)"
cd / && rm -rf "$WORK"
