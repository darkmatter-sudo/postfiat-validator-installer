#!/usr/bin/env bash
set -uo pipefail
export TZ=UTC
W="$1"; cd "$W" || exit 1
fails=0
x() { echo "\$ $*"; eval "$*"; rc=$?; echo "# exit=$rc"; return $rc; }
echo "# task_bda7 PR #594 changed-file list RE-RUN (post-review; the run-01 list at 01-review-run.log L53-L55 was recorded before the review) start $(date -u +%FT%TZ)"
echo "# review 6232633591 submitted_at per 04-review-post.log L10: 2026-12-08T01:27:43Z"
x "curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/594/reviews/6232633591 | jq -r '\"review id=\\(.id) user=\\(.user.login) state=\\(.state) commit_id=\\(.commit_id) submitted_at=\\(.submitted_at)\"'   # anonymous" || fails=$((fails+1))
x "curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/594 | jq -r '\"PR 594 state=\\(.state) merged=\\(.merged) head=\\(.head.sha) updated=\\(.updated_at)\"'   # anonymous" > pr.out; cat pr.out
grep -q 'head=4f7673018730ee13d576883dba60c19e9627a439' pr.out && echo "CHECK ok   PR head still 4f7673018730ee13d576883dba60c19e9627a439" || { echo "CHECK FAIL head changed"; fails=$((fails+1)); }
x "git clone -q https://github.com/postfiatorg/postfiatl1v2.git src" || fails=$((fails+1))
cd src || exit 1
x "git fetch -q origin 4f7673018730ee13d576883dba60c19e9627a439 7cccb4cc23ec222129bb63258c6141e85f767807" || fails=$((fails+1))
x "git cat-file -t 4f7673018730ee13d576883dba60c19e9627a439; git cat-file -t 7cccb4cc23ec222129bb63258c6141e85f767807" || fails=$((fails+1))
echo "# re-run at $(date -u +%FT%TZ) (after review submitted_at 2026-12-08T01:27:43Z)"
x "git diff --name-status 7cccb4c 4f76730" > diff.out; rc=$?; cat diff.out; [ $rc = 0 ] || fails=$((fails+1))
exp=$'M\tscripts/test-testnet-config-bundle\nM\tscripts/testnet-config-bundle'
got=$(grep -v '^\$\|^# exit' diff.out)
[ "$got" = "$exp" ] && echo "CHECK ok   re-run list == run-01 list (01-review-run.log L54-L55): M scripts/test-testnet-config-bundle, M scripts/testnet-config-bundle" || { echo "CHECK FAIL list differs"; fails=$((fails+1)); }
echo "# end $(date -u +%FT%TZ) fails=$fails"
