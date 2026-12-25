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
| `logs/01-recorded-run.log` | The recorded run: `fresh-clone.sh` at the freeze `307c93b3` (RUN below). |
| `logs/02-fresh-clone.log` | `FC_STEPS="1 6" fresh-clone.sh 318f29fc 6505519598` after the review was posted: checksums of the published folder (incl. log 01 and its out dir), steps 1 and 6 rerun, all 265 raw URLs 200 and byte-identical, review page and API 200 (state COMMENTED, commit_id 0f050e7e). `FRESH CLONE ... fails=0` (L683). |
| `logs/01-out/` | That run's out dir (`KEEP_OUT`): unit-test logs, replay outputs and SHA-256 inputs, fixture quotes, `reader.txt`, `quote-check.txt`, `edge-{head,merge}.txt`, and per mutant `mut-<id>-tests.log`, `-replay.txt`, `-results.json`, `-reader.txt`, `-quote-<example>.json`, `-edge.txt`. Copies of PR files (`committed-*`) and second identical runs (`*-b.*`) are left out; their SHA-256 values are in the log. |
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

Recorded run `logs/01-recorded-run.log` ("RUN Lnn" = its line nn): `fresh-clone.sh` at freeze
`307c93b3cfbd9e1757530443c44b3aabc43af8a9` (committed 07:09:02Z), started 07:09:16Z (RUN L1), cloned `review-run.sh`
started 07:09:56Z (RUN L18) with `REVIEW_DIRTY 0` (L25), image `python:3.12-slim` = Python 3.12.15 (L26).
`RERUN_RESULT fails=0` (L450), 25 `CHECK ok` and 0 `FAIL` in the cloned run (L453), `FRESH CLONE ... fails=0` (L466).

| Check | Result | RUN |
| --- | --- | --- |
| Pins | head `0f050e7e`, main = base `81ce9a9f`, PR open, mergeable, 0 reviews | L30-35 |
| Merge | head merges into main without conflicts; the tool folder at merge = head | L64, L83 |
| Unit tests (CI's command) | nav-credit-spread absent at base, 20 OK at head and merge; neighbour nav-proof-watch 30 OK at all three | L86-90 |
| Replay | stdout and `--out` JSON at head and merge, twice each, byte-identical to the committed `output.txt` (`cdf24e65...`) and `results.json` (`2cf79d00...`) | L96-101 |
| Inputs hash | `Inputs a1381234fe353630` in `output.txt` = SHA-256 of the decompressed committed CSV | L100, L102 |
| Fixture quotes | 3 examples, same bytes twice and at merge; README example block (26 lines) byte-identical | L103-109 |
| Independent reader | 68/68 fields of `results.json` match | L194, L199 |
| Coverage | 14184 hourly rows, 6 closes missing per coin (2021-08-13, 2021-09-29), index complete; 50 replay hours skipped by the 95% rule (2 runs of 26 and 24 h), 13390 kept | L112-119, L195-200 |
| README prose | 99% (reader 99.28% of 696 h), 191% -> 36%, -9.8% (closes of hour keys 14:00 and 15:00), 306% | L189-193, L201-207 |
| Headline quotes | 16/16 recomputed; the unknown-venue penalty 10.2% is SOL_USDC-26MAR27-30-P's ask | L218-230 |
| Edge cases | 28 cases: 21 green, 7 red (findings), identical at merge | L233-262 |
| Mutants | 29: 16 killed by the PR's tests, 13 survive, every survivor detected by this harness | L295-415 |
| Citations | 27 head lines graded | L418-445 |
| Live node | `postfiatd` same state, start time and restart count before and after | L27, L447-448 |

### Mutants

`MUTANT_RESULT` lines RUN L299-L411 (one per mutant, after its `MUTANT_APPLY`/`MUTANT_DIFF` lines); specs in
`mutants.py` and `python3 -I mutants.py list`. `edge_rows_changed` counts diff lines of `edge.py` output against the
unmutated head (a changed row counts twice).

| Id | Mutant | PR tests | Detected by this review |
| --- | --- | --- | --- |
| G01 | open interest `>=` -> `>` | survive | E01 (OI exactly 100000) |
| G03 | ask/bid `<=` -> `<` | survive | E02 (ask exactly 2x bid) |
| G06 | expiry window excludes 60 days (`take_snapshot`) | survive | E03 (faked Deribit, 59/60/130/131 days) |
| G07 | index may be 3 h old | survive | E04 (2 h 01 min refused) |
| G08 | keep the quieter duplicate put | survive | all 3 fixture packets change (Binance low 3.11% -> 2.98%), E11 |
| G12 | no grace for a late last hour | survive | E16 |
| G13 | quoted put strictly under the barrier | survive | E17 (strike exactly 50%) |
| F07 | quote the deepest put under the barrier | survive | binance-basis penalty 10.2% -> 6.2% |
| F09 | replay requires the index of hour `t` | survive | E21 (raises KeyError at the next hour) |
| F10 | index lift `min` instead of `max` | survive | printed Binance volatility/premium only (finding 1), E22 |
| R02 | alarm at exactly the level | survive | E18/E19 (synthetic 25% reading) |
| R03 | episode gap excludes 72 h | survive | E18/E19 |
| R04 | a tie counts as a new high | survive | E20 |

Killed (16): G02, G04, G05, G09, G10, G11, G14, F01-F06, F08, F11, R01; the killing tests are named in each line.
F09, R02, R03 and R04 do not change any output on the committed data (no index gap, no reading of exactly 25%, no
gap of exactly 72 h, no tie), so only synthetic cases reach them.

## Findings

None changes a published figure. Edge lines are RUN L233-L260; `[red]` rows are the findings.

1. **Index lift cancels in `quote`** (E22, RUN L259-260). `Market` divides the premium by `forecast x multiplier`
   (`nav_credit_spread.py` L230) and `model` multiplies by the same `forecast x multiplier` (L252-L254), so the Binance
   range is independent of the Deribit index: x3 and x10 leave the figures and the penalty identical, only the printed
   volatility/premium changes. README L76 reads as if the lift raised the figure. In `replay` the premium is fixed and
   the lift matters (L422); in `quote` the index can only refuse a run through the 2-hour age gate (L223).
2. **Overflowing total reads as 0%** (E09, RUN L245): two finite 1e308 holdings sum to `inf` (L283), every weight is
   0 and the coin prints 0.0%, against the README's "never zero" for a venue. `math.isfinite(total)` would refuse it.
3. **Impossible quote priced** (E10, RUN L246): a bid/ask above strike x DF hits the `1e-9` floor of `hazard` (L59)
   and reads 8304% a year as `quoted`; a gate `ask < strike x DF` would send it to the model.
4. **Expiry chosen before the gates** (E12, RUN L248): L176 picks the expiry nearest 90 days before the gates of
   L179-L182; if all its puts fail, the coin leaves the premium/crash set silently although 4 BTC 26FEB27 puts (63
   days, inside 60-130) pass.
5. **Misleading refusal** (E05, RUN L240): closes that never fall give zero downside variance, L93 `or None`, and the
   quote fails with "not enough hourly prices for BNB" (L219).
6. **Missing `kind`** (E06, RUN L241): `KeyError: 'kind'` from L288 instead of a `ValueError` naming the holding.
7. **Docs**: README L80 omits the 30%-62% strike-share gate (`methodology.json` L14-L15). On the fixture the
   unknown-venue penalty (README L63) is set by SOL's own 30-P (RUN L218), a token's crash risk rather than a venue's.

Not covered: live `quote` and `replay --refetch` (network), and the post's financial choices (premium, tenor, barrier).
