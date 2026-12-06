# postfiatd PR #44 — independent Linux build + test review

PR: <https://github.com/postfiatorg/postfiatd/pull/44> (retain last-good remote exclusions and pause consumers on a total source outage).
Head `36e1a080c651d812786791aa516d0de6fc7e5d23`, PR base `e395f28259ba8174c56fb2956683fb1ed4b952ba`, main `0085a1ff885d6a446369cf73a4430f75af22be55`,
GitHub test merge `91be25b71dba3670635b9a4daf3f20e700dbc82c` (parents = main + head). PR Check CI never ran, so everything here was built and run locally.

Review posted (COMMENT, AI-preparation disclosed):
- <https://github.com/postfiatorg/postfiatd/pull/44#pullrequestreview-6211736165>
- API twin: <https://api.github.com/repos/postfiatorg/postfiatd/pulls/44/reviews/6211736165>
  (`user.login` darkmatter-sudo, `state` COMMENTED, `commit_id` = head)

## Results

| # | Result | Log lines |
|---|---|---|
| 1 | Merge builds in `ubuntu:24.04`, gcc 13.3.0, CMake 3.28.3, Conan 2.35.0, Release, `-j1`, 4.5 GiB cap: `build_rc=0`, 24 918 s, postfiatd sha256 `8a95c355…` | `01-build.log` L10-L14, L215-L216, L1313-L1316 |
| 2 | New suite `ripple.app.RemoteExclusionListFetcher` at merge: 4 cases, 23 tests, 0 failures | `02-review-run.log` L133 |
| 3 | All 27 `pr-check.yml` suites pass at merge and at unchanged main content: 27/27 same-as-main, no pre-existing or new failures | `02` L143-L195, L404-L456, L458-L485 |
| 4 | Red control (main's `.cpp` + PR header/test): 1 failure, test L52 `BEAST_EXPECT(!fetcher.areAllSourcesAccessible())` in "success then complete outage" | `02` L234-L251 |
| 5 | Mutants M1-M4 CAUGHT (lines 52+60 / 53+61 / 54 / 52), M5 `combinedExclusions_.clear()` SURVIVED (test sources return empty lists) | `02` L277, L303, L328, L353, L376 |
| 6 | Consumers: only `ValidatorExclusionManager.cpp` L57/L63 (return nullopt) and L214/L224 (drain `pendingChanges_`) gate on the two accessors; `ExclusionManager.cpp` L305-L308 reads only `hasBeenModified`/`getExclusionReasons`. Last-good kept: `cachedLists_` written only L383/L404, `combinedExclusions_` L651/L405, `lastSuccessfulFetchTime_` only L385 | `03-consumers.log` L2-L13, L14-L86, L87-L167, L195-L201 |
| 7 | Live validator/sentry untouched: same image, `StartedAt`, `restarts=0` before and after; `pft-integrity verify` PASS on both hosts | `02` L32-L47, L490-L505 |

## Card step → evidence

1. **Build (step 1).** `01-build.log`: image `Dockerfile` (`ubuntu:24.04`, L7-L8), worktree = merge (L2, L15), toolchain + limits (L10-L14: `nproc=4 JOBS=1 mem_limit_bytes=4718592000`), Release `-Dxrpld=ON -Dtests=ON` (`build.sh` L16, L30), build time and result (L1313: `cmake_build_seconds=24918 build_rc=0`). Main's four commits since the PR base and the files they touch: `02` L69-L91; none touch the PR's files (L92), and merge-vs-main diff == head-vs-base diff (L59-L68, L93).
2. **Suites (step 2).** Merge: `02` L97-L195 (one `UT` line per suite with exit code and case/test/failure counts). Main content (worktree proven identical to `0085a1f`, L393): L380-L456. Per-suite classification by failures and failing cases: L457-L485. Raw outputs: `raw/review-run/ut-*.txt`.
3. **Red control and mutants (step 3).** Red tree: only the production `.cpp` differs from the merge and is byte-identical to main (L234-L238); failing assertion L244-L251. Mutants: L255-L379, each shows its exact patch (`g diff`), rebuild, `UT` line, verdict, and a restore check. Mutants were never committed.
4. **Consumers (step 4).** `03-consumers.log` (script `consumer-analysis.sh`), quoted with file:line in the review's section 1.
5. **Review and publication (step 5).** Review linked above. `SHA256SUMS` covers every file in this folder. `04-fresh-clone.log` is the anonymous fresh public-clone transcript that checks those sums.

## Notes (read before checking hashes)

- `02` L96 `# merge postfiatd sha256 5dd1ba97…` is the binary that was **already on disk** before step 2's incremental rebuild. It was left by the aborted run 02a, which stopped after building the red tree. Step 2 then rebuilt the merge (L101: `8a95c355…`, identical to the full build in `01-build.log` L1315), and all merge results use that binary. The red control (L242) and M4 (L349) both produce `5dd1ba97…`. That is expected: M4 restores main's condition, and a comment does not change the code.
- `superseded/02a-review-run-aborted.log`: the first recorded run (older `review-run.sh`, sha256 in its header). Its red control printed all 4 cases and then hung for 58 min in jtx teardown (`superseded/02a-red-hang-gdb-backtrace.txt`). I stopped it and added `timeout -k 10 300` to every suite run, plus a 30-run hang measurement (`02` L196-L198, L247-L249: 0/30 merge, 0/30 red). Run 02 is the complete re-record.
- `superseded/01a-build-aborted.log`: a 2-minute start that I stopped, because CMake embeds `git rev-parse HEAD` in every target's flags, so the merge commit needed a full rebuild. `01-build.log` is that full `-j1` build, in one invocation.
- `-Wl,--strip-debug` (link) and GCC `--param ggc-min-*` (garbage collector) were added only to fit the 4.5 GiB cap (`01` L215-L216). They do not change the generated code.

## Reproduce

```
# host: docker; worktree of postfiatd at 91be25b, Conan cache dir
EXTRA_LDFLAGS='-Wl,--strip-debug,--no-keep-memory,--reduce-memory-overheads' \
EXTRA_CXXFLAGS='--param ggc-min-expand=10 --param ggc-min-heapsize=65536' run-build.sh <worktree> <conan-cache> 1
review-run.sh <worktree> <conan-cache> 1 | tee 02-review-run.log
consumer-analysis.sh <postfiatd-clone> | tee 03-consumers.log
fresh-clone.sh <pinned-commit> | tee 04-fresh-clone.log
```
Redaction applied to published logs: home path → `~`. Nothing else was changed.
Prepared by an AI coding agent (Claude) operated by darkmatter-sudo.
