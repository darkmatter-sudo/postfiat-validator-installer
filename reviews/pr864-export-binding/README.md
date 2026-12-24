# Review of postfiatl1v2 PR #864: the 29 clauses that bind a mint packet to its export

Independent Linux review of [postfiatorg/postfiatl1v2#864](https://github.com/postfiatorg/postfiatl1v2/pull/864)
("pftl_uniswap_proofs: test the 29 clauses that bind a mint packet to its export", kwandoletcher), prepared by an
AI coding agent operated by darkmatter-sudo. The review posted on the PR is a COMMENT review and quotes the same
numbers as `logs/01-recorded-run.log` (called RUN below).

| Pin | SHA |
| --- | --- |
| PR head reviewed | `6526b8be13634440d2029f9d5172f512bc6b5478` |
| PR base (= merge base with main) | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for the merge tests | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |
| sibling PR #863 head | `5d4ec17ba6a901c7df8de26df79804f6a0485f35` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (`--rm`, memory-capped; builds and tests with
`--network none --offline`; only `cargo fetch --locked` in step 1 uses the network). No running node, key, wallet or
RPC is used; the live node container is only read with `docker inspect` before and after (RUN L7, L983-984).

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-5: pins, one-file test-only scope, merges (main; main + #863 in both orders), crate test counts at base/head/merges, 33 mutants, assertion review of every new test, live-node check. Prints `CHECK ok/FAIL`, ends with `RESULT fails=N`. |
| `mutants.py` | The 33 mutants of `crates/pftl_uniswap_proofs/src/lib.rs` (K01-K29 clause knock-outs, X01-X04 extra). The old text must occur exactly once at head. |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of this folder, anonymous clone of postfiatl1v2, rerun of the cloned `review-run.sh` (all steps), raw-URL check. |
| `logs/01-recorded-run.log` | The recorded run (`STEPS="1 2 3 4 5"`, all 33 mutants), 2026-12-24T10:18Z-10:57Z. |
| `logs/02-fresh-clone.log` | Anonymous fresh clone of the evidence commit and full rerun (added in the commit after it). |
| `SHA256SUMS` | SHA-256 of every file above except itself and `logs/02-fresh-clone.log`. |

## Run it

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer && cd postfiat-validator-installer
git clone https://github.com/postfiatorg/postfiatl1v2 ~/l1v2
bash reviews/pr864-export-binding/review-run.sh ~/l1v2 ~/pr864-scratch     # all steps, about 40 min on 3 cores
STEPS="1 4" bash reviews/pr864-export-binding/review-run.sh ~/l1v2 ~/pr864-quick   # pins, merges, assertion review (minutes)
```

Needs `git`, `docker`, `python3` and the `rust:1.95.0-bookworm` image present locally (the script never pulls it).

## Result

- **Scope.** The PR commit changes one file, `crates/pftl_uniswap_proofs/src/tests.rs` (+297/-1, RUN L19-21), which
  is compiled only under `#[cfg(test)]` (`lib.rs` L582-583, RUN L22-24). The one removed line is the old
  `resign_export` signature, now `pub(super)` so `mod bindings` can call it (RUN L25-28). `lib.rs` is the same blob
  at base, head, main and #863 (RUN L29-37), so the clauses under test did not move. `mod bindings` holds 30 tests,
  29 clause tests + 1 control (RUN L38-68).
- **Merges.** #864 merges onto main `81ce9a9f` with no conflict (RUN L74-79). Both orders with #863 merge with no
  conflict (#864 then #863: RUN L81-93; #863 then #864: RUN L95-107) and give the same tree `43d9c76b` (RUN L108,
  L112). Conflict hunks: none (`conflict_files=0` at RUN L78, L85, L92, L99, L106). The merge onto main changes only
  the PR file (RUN L113).
- **Test counts** (`cargo test --locked --offline -p postfiat-pftl-uniswap-proofs`): base 21, head 51, main + #864 51,
  main + #864 + #863 76, all `0 failed` (RUN L133, L140, L147, L154), matching the card's 21 / 51 / 76. All 30
  bindings tests ran and passed at head (RUN L185); #863's 25 refusal tests pass next to #864's (RUN L186); head adds
  exactly the 30 bindings tests to base (RUN L187-217).
- **Mutants.** 33 mutants, one at a time on head against the crate's 51 tests (baseline 51/51 first, RUN L224).
  All 29 knock-outs (condition -> `false`) are killed, each by exactly one failing test, and that test is the PR test
  written for the clause (50 passed / 1 failed each). Extra mutants: X01 and X02 killed; X03 and X04 survive as
  predicted before the run (RUN L902: `killed=31 not_killed=0 predicted_survivors_survived=2`).
- **Assertions.** Every refusal test asserts the exact refusal message: 26 via `refused()` (`tests.rs` L798-804,
  `assert_eq!(input.verify().unwrap_err(), message)` at L803) and 3 inline (`export_packet_digest`,
  `mint_source_receipt_hash`, `mint_source_receipt_root`); no `is_err()`-only test (RUN L978-979). Each test changes
  one binding; the extra edits in `receipt_height_above_block`, `export_status` and `export_amount` keep the other
  clauses consistent so only the target clause refuses (RUN L905-967). X02 confirms the exact-message assertions
  matter: returning the debit message for every mint-binding refusal is caught by 24 tests (RUN L755-882).

## Review findings (test strength; no production code changes)

1. **`export_amount` checks only one direction (X03).** The test lowers the export amount by one
   (`tests.rs` L914-916). With the clause at `lib.rs` L364 weakened from `!=` to `<` (an export amount ABOVE the
   mint amount accepted), all 51 tests still pass (RUN L884-891). A second case with `amount_atoms += 1` (and the
   route totals adjusted the same way) would pin both directions.
2. **`receipt_route_id` changes the length (X04).** The test appends a character (`tests.rs` L847). With the check at
   `lib.rs` L316 reduced to comparing lengths, all 51 tests still pass (RUN L893-900). A same-length different route
   id (e.g. replace the last character) would pin the comparison.

Observation, not measured by a mutant: `receipt_amount` (`tests.rs` L840) likewise only lowers the amount by one.

## Mutants (all on head; lib.rs and tests.rs lines at head `6526b8be`)

Each mutant's exact `-`/`+` line is printed before its build (`DIFF` lines in RUN). For K01-K29 the RUN range also
holds `KILL_REASON` (the export is ACCEPTED once the clause is gone, so no other clause refuses it).

| Mutant | lib.rs line @head | Change | Expected | PR test (tests.rs @head) | Result (RUN line) |
| --- | --- | --- | --- | --- | --- |
| K01 | L305 | condition -> `false` | kill | `receipt_transition` L816-L820 | KILLED by `receipt_transition`, 50 passed / 1 failed (RUN L226-236) |
| K02 | L306 | condition -> `false` | kill | `receipt_height_above_block` L823-L828 | KILLED by `receipt_height_above_block`, 50 passed / 1 failed (RUN L239-249) |
| K03 | L307-308 | condition -> `false` | kill | `receipt_packet_hash` L831-L835 | KILLED by `receipt_packet_hash`, 50 passed / 1 failed (RUN L252-263) |
| K04 | L309 | condition -> `false` | kill | `receipt_amount` L838-L842 | KILLED by `receipt_amount`, 50 passed / 1 failed (RUN L266-276) |
| K05 | L316 | condition -> `false` | kill | `receipt_route_id` L845-L849 | KILLED by `receipt_route_id`, 50 passed / 1 failed (RUN L279-289) |
| K06 | L356 | condition -> `false` | kill | `export_status` L852-L859 | KILLED by `export_status`, 50 passed / 1 failed (RUN L292-302) |
| K07 | L357 | condition -> `false` | kill | `export_packet_schema` L862-L866 | KILLED by `export_packet_schema`, 50 passed / 1 failed (RUN L305-315) |
| K08 | L358 | condition -> `false` | kill | `export_route_epoch` L869-L873 | KILLED by `export_route_epoch`, 50 passed / 1 failed (RUN L318-328) |
| K09 | L359 | condition -> `false` | kill | `export_policy_hash` L876-L880 | KILLED by `export_policy_hash`, 50 passed / 1 failed (RUN L331-341) |
| K10 | L360 | condition -> `false` | kill | `export_packet_digest` L883-L888 | KILLED by `export_packet_digest`, 50 passed / 1 failed (RUN L344-354) |
| K11 | L361 | condition -> `false` | kill | `export_reservation` L891-L895 | KILLED by `export_reservation`, 50 passed / 1 failed (RUN L357-367) |
| K12 | L362 | condition -> `false` | kill | `export_nonce` L898-L902 | KILLED by `export_nonce`, 50 passed / 1 failed (RUN L370-380) |
| K13 | L363 | condition -> `false` | kill | `export_recipient` L905-L909 | KILLED by `export_recipient`, 50 passed / 1 failed (RUN L383-393) |
| K14 | L364 | condition -> `false` | kill | `export_amount` L912-L918 | KILLED by `export_amount`, 50 passed / 1 failed (RUN L396-406) |
| K15 | L365 | condition -> `false` | kill | `export_settlement_value` L921-L925 | KILLED by `export_settlement_value`, 50 passed / 1 failed (RUN L409-419) |
| K16 | L366 | condition -> `false` | kill | `export_source_height` L928-L932 | KILLED by `export_source_height`, 50 passed / 1 failed (RUN L422-432) |
| K17 | L367 | condition -> `false` | kill | `export_deadline` L935-L939 | KILLED by `export_deadline`, 50 passed / 1 failed (RUN L435-445) |
| K18 | L368 | condition -> `false` | kill | `mint_route_config_digest` L942-L946 | KILLED by `mint_route_config_digest`, 50 passed / 1 failed (RUN L448-458) |
| K19 | L369 | condition -> `false` | kill | `mint_settlement_asset_id` L949-L953 | KILLED by `mint_settlement_asset_id`, 50 passed / 1 failed (RUN L461-471) |
| K20 | L370 | condition -> `false` | kill | `mint_native_nav_asset_id` L956-L960 | KILLED by `mint_native_nav_asset_id`, 50 passed / 1 failed (RUN L474-484) |
| K21 | L371 | condition -> `false` | kill | `mint_pricing_reserve_packet_hash` L963-L967 | KILLED by `mint_pricing_reserve_packet_hash`, 50 passed / 1 failed (RUN L487-497) |
| K22 | L372 | condition -> `false` | kill | `mint_policy_hash_commitment` L970-L974 | KILLED by `mint_policy_hash_commitment`, 50 passed / 1 failed (RUN L500-510) |
| K23 | L373 | condition -> `false` | kill | `mint_route_epoch` L977-L981 | KILLED by `mint_route_epoch`, 50 passed / 1 failed (RUN L513-523) |
| K24 | L374 | condition -> `false` | kill | `mint_pricing_nav_epoch` L984-L988 | KILLED by `mint_pricing_nav_epoch`, 50 passed / 1 failed (RUN L526-536) |
| K25 | L375 | condition -> `false` | kill | `mint_destination_chain_id` L991-L995 | KILLED by `mint_destination_chain_id`, 50 passed / 1 failed (RUN L539-549) |
| K26 | L376 | condition -> `false` | kill | `mint_destination_controller` L998-L1002 | KILLED by `mint_destination_controller`, 50 passed / 1 failed (RUN L552-562) |
| K27 | L377 | condition -> `false` | kill | `mint_wrapped_token` L1005-L1009 | KILLED by `mint_wrapped_token`, 50 passed / 1 failed (RUN L565-575) |
| K28 | L378 | condition -> `false` | kill | `mint_source_receipt_hash` L1015-L1020 | KILLED by `mint_source_receipt_hash`, 50 passed / 1 failed (RUN L578-588) |
| K29 | L379 | condition -> `false` | kill | `mint_source_receipt_root` L1023-L1028 | KILLED by `mint_source_receipt_root`, 50 passed / 1 failed (RUN L591-601) |
| X01 | L306 | receipt height check off by one (`>` -> `>=`) | kill | - | KILLED by 30 tests, 21 passed / 30 failed (RUN L604-752) |
| X02 | L381 | mint-binding refusal returns the debit message instead of its own | kill | - | KILLED by 24 tests, 27 passed / 24 failed (RUN L755-881) |
| X03 | L364 | export amount compared one way only (`!=` -> `<`, an export amount ABOVE the mint amount is accepted) | survive | `export_amount` L912-L918 | SURVIVED (predicted), 51 passed / 0 failed (RUN L884-889) |
| X04 | L316 | route id compared by length only | survive | `receipt_route_id` L845-L849 | SURVIVED (predicted), 51 passed / 0 failed (RUN L893-898) |

X01 (`>` -> `>=` at L306) is killed by 30 tests including the control `unchanged_export_is_accepted`, because the
fixture's receipt sits in the finalized block itself (receipt height = block height), so the boundary is exercised.

## Clause-to-evidence table (task card, Steps 1-5 and Verification)

| Card clause | Evidence |
| --- | --- |
| 1. fresh-clone, verify pinned base/head/main SHAs | RUN L11-17 (`ls-remote` of main, #863, #864; head tree; merge base = pinned base); anonymous fresh clone: `logs/02-fresh-clone.log` |
| 1. one-file, tests-only diff | RUN L19-28 (numstat, `#[cfg(test)]`, only removed line), L29-37 (`lib.rs` same blob) |
| 1. trial-merge onto main | RUN L74-79 `rc=0 conflict_files=0` |
| 1. with #863 in both orders, record conflicts | RUN L81-107 (both orders `rc=0 conflict_files=0`), L108/L112 same tree |
| 2. counts at base / head / merge / merge + #863 vs 21/51/76 | RUN L133 (21), L140 (51), L147 (51), L154 (76) |
| 3. each of the 29 conditions -> false | table above, K01-K29: 29/29 killed, each by its own clause test (RUN L226-602) |
| 3. at least three independent extra mutants | X01-X04 (RUN L604-900); summary RUN L902 |
| 3. killed tests, survivors, log:line | table above (`MUTANT_RESULT` lines) |
| 4. every added test by file:line, one changed binding, exact refusal assertion | RUN L904-979 (`TESTREVIEW` + `EDIT` lines, helper and assertion lines); findings above |
| 4. flag weak tests and all deviations | Review findings 1-2; Deviations below |
| 5. AI-disclosed COMMENT review | linked in the Task Node submission; numbers = this README |
| 5. runner, raw logs, mutant table, README, SHA-256 | this folder, `SHA256SUMS` |
| 5. passing anonymous fresh-clone rerun | `logs/02-fresh-clone.log` (`sha256sum -c SHA256SUMS`, rerun `RESULT fails=0`) |
| live node untouched | RUN L981-984 |

## Deviations

- **Recorded run on an existing local postfiatl1v2 clone.** RUN used a local clone fetched to the pins; every pin is
  checked against `git ls-remote` and the head tree (RUN L11-17). The card's fresh clone of the repository is
  `logs/02-fresh-clone.log`, which clones postfiatl1v2 anonymously and reruns every step.
- **Resource caps.** Containers run with `MEM=4500m CPUS=3 BUILD_JOBS=2` (RUN L8), next to the live node on the same
  host. This changes no code or test.
- **Merge-tree build.** Both #863 orders give the same tree (RUN L112), so the 76-test count is built once, from the
  `#864 then #863` merge commit `0a07f2c5` (RUN L154).
