# Review of postfiatl1v2 PR #892: nav-credit-spread (venue-failure pricing, November 2022 replay)

Independent Linux review of [postfiatorg/postfiatl1v2#892](https://github.com/postfiatorg/postfiatl1v2/pull/892)
("nav-credit-spread: price the risk that a NAVCoin's venues fail", kwandoletcher), prepared by an AI coding agent
operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `0f050e7e32cf53f6e0684388b2f76f7498cf5966` |
| PR base (= main at review time, = merge base) | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

Everything after step 1 runs in throwaway `python:3.12-slim` containers with `--network none` and the trees mounted
read-only (CI runs this job on Python 3.12). Only step 1 uses the network: `git ls-remote`, `git fetch` of the pins and
two unauthenticated GitHub API reads. No key, no live market data: quotes use the PR's saved fixture
(`fixtures/snapshot-20261225.json`), the replay uses the committed `replay/inputs.csv.gz`, and `replay --refetch` is
not run. Live node containers are only read with `docker inspect`.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-6 (below). Prints `CHECK ok/FAIL`, one `CMP` line per replay field, one `EDGE` line per edge case, one `MUTANT_RESULT` per mutant, ends with `RESULT fails=N`. |
| `read_replay.py` | Independent stdlib reader of `replay/inputs.csv.gz`, written from the README's formulas and `methodology.json`, not from the tool: `csv` parsing, its own downside forecast (direct window sums), Black put via `statistics.NormalDist`, its own hazard and episode grouping. Prints hour coverage (`COVER`), every skipped replay hour with the reason (`SKIP`), a match/mismatch line for every field of `results.json` (`CMP`) and the README's prose figures (`CLAIM`). |
| `quote_check.py` | Recomputes the headline quote figures from the fixture and the tool's `--json` packets: the Hyperliquid line from the put's own bid/ask, whole-coin totals, venue concentration, the penalty (worst barrier put of every quoted coin and the model venue) and the README's rounded figures. |
| `edge.py` | 28 edge cases run against a tree's copy of the tool (gate boundaries, expiry window with a faked Deribit, index age, late last hour, input errors, overflow, impossible quotes, duplicate puts, expiry choice, replay summary rules on synthetic series, the volatility index scaled x3 and x10). `[green]` = behaves as documented, `[red]` = a finding. |
| `mutants.py` | 29 named mutants (14 gates `G`, 11 formulas `F`, 4 replay summary rules `R`), each an (id, old, new, intent) entry whose old text must occur exactly once at the head; `mutants.py list` prints them. |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of this folder, anonymous clone of postfiatl1v2, rerun of the cloned `review-run.sh`, raw-URL check, review API read. |

## Steps

1. **Pins and scope.** `ls-remote` main and `pull/892/head`, PR state from the API, one clone per tree: `base`,
   `head`, `merge` (main + head, `git merge --no-ff`), `mut` (head, one mutant at a time). Scope = the 14 files.
2. **Tests and byte-for-byte outputs.** CI's two `python -m unittest` lines of the job the PR edits
   (`tools/nav-proof-watch`, unchanged neighbour, and `tools/nav-credit-spread`) at base, head and merge. `replay` and
   `replay --out` at head and merge, twice each, compared with `cmp` to the committed `replay/output.txt` and
   `replay/results.json`; SHA-256 of every output. `quote` of the three examples from the fixture (text and `--json`,
   twice, and at merge), and the README's example block compared byte-for-byte with the a666 + binance-basis output.
3. **Independent reader.** `read_replay.py` against `results.json`; `quote_check.py` against the head's packets.
4. **Edge cases.** `edge.py` at head and at merge (outputs must be identical).
5. **Mutants.** Each mutant on the `mut` tree: the PR's 20 tests (killed = a test fails), then detection by this
   review: replay `--out` compared with the unmutated head, `read_replay.py` against the mutant's results, the three
   fixture quotes compared with the head, and `edge.py` rows compared with the head.
6. **Claims at head.** Every file:line cited below is printed from `git show 0f050e7e:<file>` and graded.

## Result

Filled in from the recorded run after it finished; see `logs/`.
