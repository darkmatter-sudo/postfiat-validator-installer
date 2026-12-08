#!/usr/bin/env bash
# Card step 5 tail for the PR #592 review (task_0a4d), in the card's order: recheck PR state,
# post the COMMENT review, then record the final container and PR state.
#   1. PR state read anonymously; stop unless open, unmerged and head unchanged
#   2. post review-body.md as a COMMENT review on the pinned head (gh api, token from the env)
#   3. the review read back anonymously from api.github.com (id, user, state, commit, body sha256)
#   4. final PR state (anonymous) and final live container lines (read-only docker inspect)
# Usage: review-post.sh <review-body.md>   (GH_TOKEN must be set by the caller; never printed)
set -uo pipefail
export TZ=UTC
HEAD_SHA=6f52015f25ba401f48a286cf32f5910362614a84
API=https://api.github.com/repos/postfiatorg/postfiatl1v2
BODY=$1
WORK=$(mktemp -d "$HOME/.cache/pr592post.XXXXXX")
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
pr_state() {
  echo "\$ curl -s $API/pulls/592   # anonymous, no token"
  curl -s "$API/pulls/592" > "$WORK/pr.json"
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("PR", d["number"], "state="+d["state"], "merged="+str(d["merged"]), "head="+d["head"]["sha"], "updated="+d["updated_at"])' "$WORK/pr.json"; }
pr_open_same_head() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"] == "open" and not d["merged"] and d["head"]["sha"] == sys.argv[2]))' "$WORK/pr.json" "$HEAD_SHA"; }
live() {
  echo "# live node containers ($1): read-only docker inspect"
  x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null
}
echo "# task_0a4d PR #592 review post start $(date -u +%FT%TZ)"
echo "# review body sha256 $(sha256sum < "$BODY" | cut -c1-64) ($(wc -l < "$BODY") lines)"
echo "## 1. PR state before posting"
pr_state
check "PR #592 open, not merged, head = $HEAD_SHA" pr_open_same_head
[ "$FAILS" = 0 ] || { echo "# stop: PR state changed, not posting"; exit 1; }
echo "## 2. post the COMMENT review on $HEAD_SHA"
echo "\$ gh api -X POST repos/postfiatorg/postfiatl1v2/pulls/592/reviews -f event=COMMENT -f commit_id=$HEAD_SHA -F body=@review-body.md"
gh api -X POST repos/postfiatorg/postfiatl1v2/pulls/592/reviews -f event=COMMENT -f commit_id="$HEAD_SHA" -F body=@"$BODY" > "$WORK/posted.json"
rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || { echo "# stop: post failed"; exit 1; }
RID=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$WORK/posted.json")
echo "## 3. the review read back anonymously"
echo "\$ curl -s $API/pulls/592/reviews/$RID   # anonymous, no token"
code=$(curl -s -o "$WORK/review.json" -w '%{http_code}' "$API/pulls/592/reviews/$RID"); echo "http_code=$code"
check "review API twin returns 200 anonymously" [ "$code" = 200 ]
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps({k: d[k] for k in ("id", "state", "commit_id", "submitted_at", "html_url")} | {"user": d["user"]["login"]}, indent=1))' "$WORK/review.json"
python3 -I -c 'import json,sys; sys.stdout.write(json.load(open(sys.argv[1]))["body"])' "$WORK/review.json" > "$WORK/body-api.md"
echo "# review body sha256 (API .body) $(sha256sum < "$WORK/body-api.md" | cut -c1-64)"
echo "# review body sha256 (posted file) $(sha256sum < "$BODY" | cut -c1-64)"
check "API body == posted file (byte-identical)" cmp -s "$WORK/body-api.md" "$BODY"
review_ok() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"] == "COMMENTED" and d["commit_id"] == sys.argv[2] and d["user"]["login"] == "darkmatter-sudo"))' "$WORK/review.json" "$HEAD_SHA"; }
check "review is COMMENTED by darkmatter-sudo on $HEAD_SHA" review_ok
echo "## 4. final PR state and live containers"
pr_state
check "PR #592 still open, not merged, head = $HEAD_SHA after the review" pr_open_same_head
live final
rm -rf "$WORK"
echo "# task_0a4d PR #592 review post end $(date -u +%FT%TZ) fails=$FAILS review_id=$RID"
[ "$FAILS" = 0 ]
