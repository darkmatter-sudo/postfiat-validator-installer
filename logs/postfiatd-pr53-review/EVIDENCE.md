# postfiatd PR #53 — independent Linux build + test review

PR: <https://github.com/postfiatorg/postfiatd/pull/53> ("Test amendment vote replay with reordered validations").
Head `4f7187114ae6c27ef61feddad5cd4ce8c9cfda48`, base `0085a1ff885d6a446369cf73a4430f75af22be55`.
PR CI never ran (`action_required`), so everything here was built and run locally.

Review posted (COMMENT, AI-preparation disclosed):
- <https://github.com/postfiatorg/postfiatd/pull/53#pullrequestreview-6208756546>
- API twin: <https://api.github.com/repos/postfiatorg/postfiatd/pulls/53/reviews/6208756546>
  (`user.login` darkmatter-sudo, `state` COMMENTED, `commit_id` = head)

## Results

| # | Result | Log lines |
|---|---|---|
| F1 | **`ripple.app.AmendmentTable`, which the PR adds to `pr-check.yml`, fails at head: 19 cases, 1445 tests, 51 failures, all in the unchanged `testValidatorFlapping`** (test file L1387, L1396). It still assumes the 80% threshold. | `02-review-run.log` L205-L220 |
| F2 | Test-only candidate fix (10 validators, `size() - 3`) makes the whole suite pass: 19 cases, 1445 tests, 0 failures. Restoring the head brings back exactly `validatorFlapping:51`. | `03-flapfix-run.log` L7-L43, L126-L128 |
| 2 | The other 27 `pr-check.yml` suites at head: all `result=pass`, 0 failures. | `02-review-run.log` L100-L152 |
| 3 | Boundary tests. Base with its own test file: 64 failures (detectMajority 8, lostMajority 2, changedUNL 3, validatorFlapping 51). Base with only the PR test file: validatorFlapping:51 only. | `02` L325-L380 (before), L498-L500 (after) |
| 4 | Mutants M1 67→80, M2 order-dependent tally, M3 `>`→`>=`: all CAUGHT (baseline = `validatorFlapping:51`). With M1, validatorFlapping passes, which confirms the cause of F1. | `02` L575, L714, L800 |
| 5 | Byte identity of `AmendmentTable.cpp`/`.h` vs rippled 2.5.0 = `1e01cd34f7a216092ed779f291b43324c167167a`: **identical** at rippled, base and head. | `02` L871-L877 |
| 6 | Live validator/sentry untouched: same image, `StartedAt` and `restarts=0` before and after; `pft-integrity verify` PASS on both hosts. | `02` L32-L47, L895-L910 |

## Card step → evidence

1. **Build (step 1).** `01-build.log` contains the toolchain (L10-L13: gcc 13.3.0, cmake 3.28.3, Conan 2.35.0), limits (L14: nproc 4, `JOBS=1`, memory cap 4718592000 bytes), Release `-Dxrpld=ON -Dtests=ON` (`build.sh`), and the final link (L585-L588: `build_rc=0`, binary sha256 `6e8895bd…`). The image is `Dockerfile` (`ubuntu:24.04`).
   Wall time across all invocations was 17 605 s, of which 2 126 s were Conan dependency builds (`total_seconds` lines). The table below adds them up.
2. **Head suites (step 2).** `02` L67-L220, with one `UT` line per suite showing exit code and case/test/failure counts. Raw per-suite outputs are in `raw/review-run/ut-head-*.txt`.
3. **Base before/after (step 3).** `02` L229-L500. Base assertion lines L239-L250 (`i < 13`, `i < 15`, `i == 15`, `i < 4`, `size() - 2`). The base include value is L251-L254: `SystemParameters.h:85 std::ratio<67, 100>`. Failing base lines L326-L337, case→line map L357-L380. PR lines L429-L440 (`majorityWeek = fixOn ? 11 : 13`, `lostWeek = fixOn ? 6 : 4`, `size() - 4`). Only the test file differs (L428).
4. **Mutants and byte identity (step 4).** `02` L502-L865. Each mutant applies exactly once and is restored (L581, L721, L807). Mutants are never committed. Byte identity is at L866-L888.
5. **Review and publication (step 5).** The review is linked above. Scripts, logs and raw outputs are in this folder, `SHA256SUMS` covers every file, and `04-fresh-clone.log` is the anonymous fresh-clone transcript of the pinned commit.

## Build invocations (found → fixed)

The full build runs on an 8 GiB host next to the live node. Each failed attempt resumed the same `.build` directory, so no compiled object was rebuilt.

| Log | Jobs / cap | Outcome | total_seconds |
|---|---|---|---|
| `build-attempts/01a-full-build-j3.log` | -j3 / 5 GiB | deps + 49 %; cc1plus OOM-killed (L6293) | 4418 |
| `build-attempts/01b-resume-j2.log` | -j2 / 5 GiB | cc1plus OOM-killed (L617) | 627 |
| `build-attempts/01c-resume-j1.log` | -j1 / 5 GiB | cc1plus OOM-killed (L920), host-wide OOM | 11495 |
| `build-attempts/01d-resume-j1-cap4500m.log` | -j1 / 4.5 GiB + GCC ggc params | all objects built; `ld` OOM-killed (L580) | 945 |
| `build-attempts/01e-relink-no-keep-memory.log` | + `--no-keep-memory` | `ld` OOM-killed (L575) | 67 |
| `01-build.log` | + `-Wl,--strip-debug` | **link OK, rc 0** (L585) | 53 |

Notes:
- `--param ggc-min-*` tunes only the GCC garbage collector, and `--strip-debug` drops only debug sections, so the generated code is unchanged.
- The 01c host-wide OOM made the live validator briefly drop out of `full` at 04:31Z. The container was not entered, changed or restarted (`02` L34: `started=2026-12-03…`, `restarts=0`). The cap was then lowered to 4.5 GiB.

## Reproduce

```
# host: docker; worktree of postfiatd at the head, Conan cache dir
run-build.sh <worktree> <conan-cache> 1          # EXTRA_LDFLAGS='-Wl,--strip-debug,--no-keep-memory,--reduce-memory-overheads' MEM=4500m
review-run.sh <worktree> <conan-cache> 1 | tee 02-review-run.log
flapfix-run.sh <worktree> <conan-cache> 1 | tee 03-flapfix-run.log
fresh-clone.sh <pinned-commit> | tee 04-fresh-clone.log
```
Redaction applied to published logs: home path → `~` (a user-name and IP rule ran too, with no hits). Nothing else was changed.
Prepared by an AI coding agent (Claude) operated by darkmatter-sudo.
