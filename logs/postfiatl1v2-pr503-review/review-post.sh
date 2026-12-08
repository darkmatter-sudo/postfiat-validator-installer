#!/usr/bin/env bash
# Step 5 of task_9851: re-check PR #503 head/state, post ONE COMMENT review with 04-review-body.md,
# save the API response, read the review back anonymously, record final live-container state.
set -uo pipefail
export TZ=UTC
HEAD_SHA=1a111d32e8c09ca38cde4e401cb705cd32246a65
HERE=$(cd "$(dirname "$0")" && pwd)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "# task_9851 review post start $(date -u +%FT%TZ)"
curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/503 > "$T/pr.json"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("PR", d["number"], "state="+d["state"], "merged="+str(d["merged"]), "head="+d["head"]["sha"], "updated="+d["updated_at"])' "$T/pr.json"
check "before posting: PR open, not merged, head = $HEAD_SHA" python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"]=="open" and not d["merged"] and d["head"]["sha"]==sys.argv[2]))' "$T/pr.json" "$HEAD_SHA"
[ "$FAILS" = 0 ] || { echo "# stop: PR changed, not posting"; exit 1; }
echo "# review body sha256 $(sha256sum < "$HERE/04-review-body.md" | cut -c1-64)"
python3 -I -c 'import json,sys; print(json.dumps({"commit_id": sys.argv[1], "event": "COMMENT", "body": open(sys.argv[2]).read()}))' "$HEAD_SHA" "$HERE/04-review-body.md" > "$T/req.json"
echo "\$ gh api -X POST repos/postfiatorg/postfiatl1v2/pulls/503/reviews --input req.json"
gh api -X POST repos/postfiatorg/postfiatl1v2/pulls/503/reviews --input "$T/req.json" > "$T/resp.json"; echo "# exit=$?"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("REVIEW id=%s state=%s commit_id=%s user=%s submitted_at=%s" % (d["id"], d["state"], d["commit_id"], d["user"]["login"], d["submitted_at"])); print("REVIEW html_url=" + d["html_url"])' "$T/resp.json"
RID=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$T/resp.json")
TWIN=https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/503/reviews/$RID
echo "# anonymous API twin: $TWIN"
curl -s -o "$T/twin.json" -w '# twin http=%{http_code}\n' "$TWIN"
python3 -I -c 'import hashlib,json,sys; d=json.load(open(sys.argv[1])); print("TWIN state=%s commit_id=%s body_sha256=%s" % (d["state"], d["commit_id"], hashlib.sha256(d["body"].encode()).hexdigest()))' "$T/twin.json"
check "twin: COMMENT at head, body == 04-review-body.md" python3 -I -c 'import hashlib,json,sys; d=json.load(open(sys.argv[1])); b=open(sys.argv[2]).read(); sys.exit(not (d["state"]=="COMMENTED" and d["commit_id"]==sys.argv[3] and d["body"]==b))' "$T/twin.json" "$HERE/04-review-body.md" "$HEAD_SHA"
curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/503 > "$T/pr2.json"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("PR", d["number"], "state="+d["state"], "merged="+str(d["merged"]), "head="+d["head"]["sha"], "updated="+d["updated_at"])' "$T/pr2.json"
check "after posting: PR still open, not merged, head unchanged (no merge or head change during the review)" python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"]=="open" and not d["merged"] and d["head"]["sha"]==sys.argv[2]))' "$T/pr2.json" "$HEAD_SHA"
echo "# final live node containers: read-only"
x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null
check "postfiatd unchanged vs 01 L36" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "c28f9e6ae7176a1281614251c30b74d0c0f5ed292bd0a361e2c6c708ab7a03fe 2026-12-03T00:10:46.403186101Z 0" ]
check "postfiatd-sentry unchanged vs 01 L37" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)" = "9a27e9fa973aaa8cd9c7a49ed31fbbd9560b0cdc09399ab1586d4dfb44fef15b 2026-12-02T23:55:50.164145377Z 0" ]
echo "# task_9851 review post end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
