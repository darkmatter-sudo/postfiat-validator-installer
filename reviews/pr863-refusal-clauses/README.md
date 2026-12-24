# Review of postfiatl1v2 PR #863: 25 refusal clauses of the export proof witnesses

Independent Linux review of [postfiatorg/postfiatl1v2#863](https://github.com/postfiatorg/postfiatl1v2/pull/863)
("pftl_uniswap_proofs: test 25 refusal clauses of the export proof", kwandoletcher), prepared by an AI coding agent
operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `5d4ec17ba6a901c7df8de26df79804f6a0485f35` |
| PR base (= merge base with main) | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for the merge tests | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |
| sibling PR #864 head (merge count only) | `6526b8be13634440d2029f9d5172f512bc6b5478` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (`--rm`, memory-capped, one target dir per tree;
builds, lint and tests with `--network none --offline`; only the toolchain/`cargo fetch --locked` of step 1 uses the
network). No running node, key, wallet or RPC is used; live node containers are only read with `docker inspect`.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-5: pins and one-file scope, merges (main; main + #864), crate test counts at base/head/merges, `cargo fmt --check` and `cargo clippy -D warnings`, 39 mutants on head (+ the nine earlier-check mutants again on main + #863), pinned citations at head and main, live-node check. Prints `CHECK ok/FAIL`, ends with `RESULT fails=N`. |
| `mutants.py` | 39 mutant specs of `crates/pftl_uniswap_proofs/src/lib.rs`, each a separate (id, file, lines, expect, test, old, new) entry whose old text must occur exactly once; `mutants.py dry FILE` prints every changed line. K01-K25: the PR's covered clauses; E01-E09: the nine clauses the PR says an earlier check always refuses; X01-X05: my own. |
| `review_tests.rs` | 14 review-only tests appended to `tests.rs` in the runner's own tree (not proposed for the PR): `e*` witnesses for the nine earlier-check claims, `b1`-`b5` two-sided boundaries. |
| `review_tests_main.rs` | 2 review-only tests that need main (`NATIVE_ONLY`, added by main's R16 release `804fdb67`). |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of this folder, anonymous clone of postfiatl1v2, rerun of the cloned `review-run.sh`, raw-URL check. |

## Run it

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer && cd postfiat-validator-installer
git clone https://github.com/postfiatorg/postfiatl1v2 ~/l1v2
bash reviews/pr863-refusal-clauses/review-run.sh ~/l1v2 ~/pr863-scratch          # all steps
STEPS="1 4" bash reviews/pr863-refusal-clauses/review-run.sh ~/l1v2 ~/pr863-quick  # pins, merges, citations (minutes)
python3 reviews/pr863-refusal-clauses/mutants.py dry <(git -C ~/l1v2 show 5d4ec17b:crates/pftl_uniswap_proofs/src/lib.rs)
```

Needs `git`, `docker`, `python3` and the `rust:1.95.0-bookworm` image present locally (the script never pulls it).

## Result

Recorded run: `logs/01-recorded-run.log` (RUN below), `RESULT fails=0` (RUN L1017), 186 `CHECK ok`, 0 `CHECK FAIL`.
Code freeze: runner, `mutants.py` and both review test files were committed in `fd737634f9f1e21d4e7f5b8a1a689d21285e8328`
at 2026-12-24T21:52:36Z; RUN step 1 started 2026-12-24T21:52:50Z (RUN L2) and prints the SHA-256 of those four files
(RUN L6-9), which match the files at `fd737634`. Nothing in this folder except `logs/`, `SHA256SUMS` and this README
changed after the freeze.

- **Scope.** One file, `crates/pftl_uniswap_proofs/src/tests.rs` +257/-0 (RUN L18-19), compiled only under
  `#[cfg(test)]` (`lib.rs` L582-583, RUN L20): no production code changes. `lib.rs` is the same blob at base, head,
  main and #864 (RUN L22-26), so every cited clause line is the same on main. `mod refusals` holds 25 tests (RUN L27-52).
- **Merges.** #863 merges onto main `81ce9a9f` with no conflict and changes only `tests.rs` there (RUN L178-184);
  #864 (pinned head `6526b8be`) then merges onto main + #863 with no conflict (RUN L186-198).
- **Tests and lint** (`cargo test --locked --offline -p postfiat-pftl-uniswap-proofs`): base 21, head 46, main + #863
  46, main + #863 + #864 76, all `0 failed` (RUN L220, L227, L234, L241). All 25 refusals tests ran and passed at
  head (RUN L243-268); head adds exactly those 25 to base (RUN L270). `cargo fmt --check` and `cargo clippy
  --all-targets -D warnings` are clean at head and on main + #863 (RUN L271-282).
- **25 covered clauses.** Each knock-out K01-K25 (clause -> `false`) is killed by exactly one PR test, the one the PR
  names for that line (`by_pr=` in every `MUTANT_RESULT`, RUN L326-672). The PR's "each of the 25 fails its own
  test and no other" holds for the PR's tests. Five knock-outs are also killed by one of my boundary tests (K08, K16,
  K20, K21, K22: 58 passed / 2 failed).
- **Nine earlier-refusal claims.** Each of E01-E09 (clause -> `false`) leaves all 60 tests passing (RUN L675-755),
  and for each one a review test (`e*`, `review_tests.rs` L62-132) breaks exactly what the clause reads and gets the
  earlier check's message (RUN L305-313). The same nine survive on main + #863 with 62/62 passing (RUN L866-884) and
  the same earlier messages (RUN L854-862). The claims hold at head and at main.
- **Boundaries (my own, both sides).** b1-b5 (`review_tests.rs` L136-189) assert the last accepted value is `Ok` and
  the first refused value is the clause's message. Each passes at head (RUN L291-315) and on main + #863 (RUN
  L838-842), and each kills one extra mutant X01-X05 that every PR test lets through (RUN L758-827).
- **Live node untouched.** The postfiatd container has the same state, start time and restart count before and after
  (RUN L3-4, L1013-1015). Every build, lint and test ran in `--rm` containers with `--network none`.

## Mutants (all on head `5d4ec17b`; `lib.rs` lines at head = main)

Specs: `mutants.py` (K01 at L34, then one entry every 8 lines up to E09 at L298; X01-X05 at L306, L315, L324, L333,
L342), each with separate `old` / `new` strings whose `old` must occur exactly once (dry run: RUN L53-174). The
`DIFF` lines in RUN show the exact `-`/`+` lines of every mutant before its build. PR test lines are `tests.rs` at head.

| Mutant | lib.rs | New code | Killed by PR test | Killed by review test | Result | MUTANT_RESULT (RUN range) |
| --- | --- | --- | --- | --- | --- | --- |
| K01 | L469 | `if false {` | `receipt_wrong_schema` L960 | - | KILLED, 59 passed / 1 failed | L326 (L317-326) |
| K02 | L472 | `if false` | `receipt_empty_chain_id` L967 | - | KILLED, 59 passed / 1 failed | L340 (L329-340) |
| K03 | L473 | `\|\| false` | `receipt_empty_genesis_hash` L974 | - | KILLED, 59 passed / 1 failed | L354 (L343-354) |
| K04 | L474 | `\|\| false` | `receipt_zero_protocol_version` L981 | - | KILLED, 59 passed / 1 failed | L368 (L357-368) |
| K05 | L475 | `\|\| false` | `receipt_empty_prior_checkpoint` L988 | - | KILLED, 59 passed / 1 failed | L382 (L371-382) |
| K06 | L476 | `\|\| false` | `receipt_zero_committee_epoch` L995 | - | KILLED, 59 passed / 1 failed | L396 (L385-396) |
| K07 | L477 | `\|\| false` | `receipt_empty_committee` L1002 | - | KILLED, 59 passed / 1 failed | L410 (L399-410) |
| K08 | L478 | `\|\| false` | `receipt_oversized_committee` L1009 | `b1_receipt_committee_max_ok_max_plus_one_refused` | KILLED, 58 passed / 2 failed | L427 (L413-427) |
| K09 | L479 | `\|\| false` | `receipt_too_many_ancestry_steps` L1017 | - | KILLED, 59 passed / 1 failed | L441 (L430-441) |
| K10 | L490 | `if false {` | `checkpoint_wrong_schema` L1025 | - | KILLED, 59 passed / 1 failed | L453 (L444-453) |
| K11 | L498 | `if false` | `checkpoint_empty_chain_id` L1032 | - | KILLED, 59 passed / 1 failed | L467 (L456-467) |
| K12 | L499 | `\|\| false` | `checkpoint_zero_protocol_version` L1039 | - | KILLED, 59 passed / 1 failed | L481 (L470-481) |
| K13 | L500 | `\|\| false` | `checkpoint_zero_committee_epoch` L1046 | - | KILLED, 59 passed / 1 failed | L495 (L484-495) |
| K14 | L501 | `\|\| false` | `checkpoint_empty_committee` L1053 | - | KILLED, 59 passed / 1 failed | L509 (L498-509) |
| K15 | L502 | `\|\| false` | `checkpoint_oversized_committee` L1060 | - | KILLED, 59 passed / 1 failed | L523 (L512-523) |
| K16 | L503 | `\|\| false` | `checkpoint_too_many_ancestry_steps` L1068 | `b2_checkpoint_ancestry_max_ok_max_plus_one_refused` | KILLED, 58 passed / 2 failed | L540 (L526-540) |
| K17 | L514 | `if false` | `ancestry_zero_committee_epoch` L1076 | - | KILLED, 59 passed / 1 failed | L554 (L543-554) |
| K18 | L515 | `\|\| false` | `ancestry_empty_committee` L1083 | - | KILLED, 59 passed / 1 failed | L568 (L557-568) |
| K19 | L516 | `\|\| false` | `ancestry_oversized_committee` L1090 | - | KILLED, 59 passed / 1 failed | L582 (L571-582) |
| K20 | L517 | `\|\| false` | `ancestry_oversized_next_committee` L1099 | `b4_next_committee_max_ok_max_plus_one_refused` | KILLED, 58 passed / 2 failed | L599 (L585-599) |
| K21 | L518 | `\|\| false` | `ancestry_oversized_governance_payload` L1110 | `b3_governance_payload_1mib_ok_one_byte_more_refused` | KILLED, 58 passed / 2 failed | L614 (L602-614) |
| K22 | L519 | `\|\| false` | `ancestry_next_epoch_without_next_committee` L1117 | `b5_next_committee_needs_its_epoch_both_directions` | KILLED, 58 passed / 2 failed | L629 (L617-629) |
| K23 | L520 | `\|\| false` | `ancestry_next_committee_without_payload` L1126 | - | KILLED, 59 passed / 1 failed | L643 (L632-643) |
| K24 | L295-296 | `if false` | `receipt_hash_not_recomputed` L1136 | - | KILLED, 59 passed / 1 failed | L658 (L646-658) |
| K25 | L317 | `\|\| false` | `route_state_changed_after_receipt` L1144 | - | KILLED, 59 passed / 1 failed | L672 (L661-672) |
| E01 | L290 | `if false {` | - | - | SURVIVED, 60 passed / 0 failed | L680 (L675-680) |
| E02 | L326 | `if false` | - | - | SURVIVED, 60 passed / 0 failed | L689 (L684-689) |
| E03 | L327 | `\|\| false` | - | - | SURVIVED, 60 passed / 0 failed | L698 (L693-698) |
| E04 | L328 | `\|\| false` | - | - | SURVIVED, 60 passed / 0 failed | L707 (L702-707) |
| E05 | L340 | `if false` | - | - | SURVIVED, 60 passed / 0 failed | L716 (L711-716) |
| E06 | L341 | `\|\| false` | - | - | SURVIVED, 60 passed / 0 failed | L725 (L720-725) |
| E07 | L342 | `\|\| false` | - | - | SURVIVED, 60 passed / 0 failed | L734 (L729-734) |
| E08 | L343-344 | `\|\| false` | - | - | SURVIVED, 60 passed / 0 failed | L744 (L738-744) |
| E09 | L345-346 | `\|\| false` | - | - | SURVIVED, 60 passed / 0 failed | L754 (L748-754) |
| X01 | L519 | `\|\| (step.next_committee.is_empty() && step.next_committee_epoch != 0)` | - | `b5_next_committee_needs_its_epoch_both_directions` | KILLED, 59 passed / 1 failed | L767 (L758-767) |
| X02 | L478 | `\|\| witness.committee.len() >= MAX_COMMITTEE_MEMBERS` | - | `b1_receipt_committee_max_ok_max_plus_one_refused` | KILLED, 59 passed / 1 failed | L782 (L771-782) |
| X03 | L503 | `\|\| witness.finality_ancestry.len() >= MAX_FINALITY_ANCESTRY_STEPS` | - | `b2_checkpoint_ancestry_max_ok_max_plus_one_refused` | KILLED, 59 passed / 1 failed | L797 (L786-797) |
| X04 | L518 | `\|\| step.governance_payload_json.len() >= 1_048_576` | - | `b3_governance_payload_1mib_ok_one_byte_more_refused` | KILLED, 59 passed / 1 failed | L812 (L801-812) |
| X05 | L517 | `\|\| step.next_committee.len() >= MAX_COMMITTEE_MEMBERS` | - | `b4_next_committee_max_ok_max_plus_one_refused` | KILLED, 59 passed / 1 failed | L827 (L816-827) |

`MUTANT_SUMMARY knockouts_killed_as_claimed=25 earlier_survived=9 extra_killed_by_review=5 unexpected=0` (RUN L831);
on main + #863: `MUTANT_SUMMARY_MAIN earlier_survived=9` (RUN L884).

## The nine earlier-refusal claims at head and at main

| PR line | PR's earlier check (at base = head) | Same check at main `81ce9a9f` | Witness (`review_tests.rs`) and message at head / main |
| --- | --- | --- | --- |
| 290 | `pfusdc_proofs/src/lib.rs` 734 via `lib.rs` 273 (RUN L937-939, L959) | 734, unchanged (RUN L981) | `e290` L63: `consensus-v2 commit does not exactly bind block header` (RUN L305 / L854) |
| 326 | `market_nav_asset_types.rs` 3006 via `route.validate()` at 315 (RUN L941-943, L961) | 3010 (RUN L983) | `e326` L75: `... schema version must be 2 and route epoch must be nonzero` (RUN L306 / L855) |
| 327 | 3012 (RUN L963) | 3020, after a new `NATIVE_ONLY` branch at 3016-3019 (RUN L985-989) | `e327` L81: `... requires TRUSTLESS_FINALITY outbound and BFT_CHECKPOINT return verification` (RUN L307 / L856) |
| 328 | 3013 (RUN L965) | 3021 (RUN L991) | `e328` L90: same message (RUN L308 / L857) |
| 340, 341, 342 | 2541, 2542, 2543 (RUN L967-971) | 2542, 2543, 2544 (RUN L993-997) | `e340` L99, `e341` L105, `e342` L111: `... issue must be at or above NAV and redemption must be in (0, NAV]` (RUN L309-311 / L858-860) |
| 343, 345 | 2550, 2552 (RUN L973-975) | 2551, 2553 (RUN L999-1001) | `e343` L117, `e345` L126: `... spread exceeds the protocol guardrail` (RUN L312-313 / L861-862) |

Main's R16 release `804fdb67` changed both cited files after the PR's base (RUN L977-979). On main, a route whose two
v2 classes are both `NATIVE_ONLY` with no export entitlements passes the v2 class check (types L3016-3019 at main),
so lib.rs L327 is no longer guarded by the line the PR cites. Two main-only witnesses (`review_tests_main.rs` L33,
L47) show such a route is still refused earlier by `route.validate()`: by the trust-class mirror check (types
L3271-3272 at main, RUN L1007-1009: `pftl_uniswap_route v2 legacy trust class must mirror return verification
class`, RUN L864) or, with the legacy class also `NATIVE_ONLY`, by the native-only branch (L3189-3203, RUN
L1003-1005: `native-only route has invalid supply or bridge state`, RUN L863). E03 still survives on main (RUN L870).

## Review findings (tests only; no production code issue found)

1. **The size bounds are pinned on the refused side only.** `receipt_oversized_committee` (`tests.rs` L1012),
   `checkpoint_too_many_ancestry_steps` (L1071), `ancestry_oversized_next_committee` (L1103) and
   `ancestry_oversized_governance_payload` (L1112) use exactly max + 1 and assert the refusal, but no test asserts
   that max itself is accepted. Changing `>` to `>=` at lib.rs L478, L503, L517 or L518 (X02-X05) passes every PR
   test (RUN L771-827). An `Ok(())` assertion at max next to each refusal (b1-b4 in `review_tests.rs` L136-175) pins it.
   Not measured by a mutant: L479, L502 and L516 have the same shape.
2. **L519 is tested in one direction.** `ancestry_next_epoch_without_next_committee` (`tests.rs` L1117) covers "epoch
   without committee"; the other direction, "committee without epoch", is not tested. X01 (L519 reduced to
   `next_committee.is_empty() && next_committee_epoch != 0`) passes every PR test (RUN L758-767); b5 (L181) catches it.
3. **The earlier-check table drifts on main** (see above): the claims still hold on main + #863, but the cited
   `market_nav_asset_types.rs` lines moved, and for L327 the effective earlier check on main is the trust-class mirror
   / native-only check in `route.validate()`, not L3012. Citing the checks by function and message instead of line
   number would keep the table correct.

## Completion table (task card)

| Card item | Result | Evidence |
| --- | --- | --- |
| 1. pinned trees | head `5d4ec17b` = `refs/pull/863/head`, main `81ce9a9f`, merge base = base `85c307b1` | RUN L10-16 |
| 1. one-file scope +257/-0 | `tests.rs` only, test-only | RUN L18-20 |
| 1. clean head-into-main merge | `rc=0 conflict_files=0`, only `tests.rs` | RUN L178-184 |
| 1. base/head/merge counts | 21 / 46 / 46, and 76 with #864 | RUN L220, L227, L234, L241 |
| 1. fmt and clippy | clean at head and main + #863 | RUN L271-282 |
| 2. frozen runner and separate specs, old text exactly once, dry run | `fd737634` 21:52:36Z < RUN L2 21:52:50Z; dry run 39/39 | RUN L6-9, L53-174 |
| 3. 25 clauses removed individually | 25/25 killed, each by its own PR test | mutant table, RUN L317-672 |
| 3. nine earlier-refusal claims | 9/9 confirmed with witnesses at head and main + #863 | RUN L305-313, L675-755, L854-884, L937-1009 |
| 4. >= 3 original edge cases, both sides | b1-b5, each `Ok` at the bound and refused one past it; X01-X05 killed only by them | RUN L291-315, L758-827 |
| 4. frozen run, SHA256SUMS, fresh clone, pubscan | `logs/01-recorded-run.log`, `SHA256SUMS`, `logs/02-fresh-clone.log`; `pft_pubscan.py files` CLEAN on this folder | this folder |
| 5. AI-disclosed COMMENT review crediting kwandoletcher | linked in the Task Node submission | - |
| live hosts untouched | same container state before/after | RUN L3-4, L1013-1015 |

## Deviations

- **Recorded run on an existing local postfiatl1v2 clone.** RUN used a local clone fetched to the pins, each pin
  checked against `git ls-remote` (RUN L10-16). The card's fresh clone is `logs/02-fresh-clone.log`, which clones
  postfiatl1v2 anonymously and reruns every step.
- **#864 head moved.** `ls-remote` shows #864 at `07f3a55c` (RUN L12); the 76-test merge count uses the pinned
  `6526b8be` from the card, as before.
