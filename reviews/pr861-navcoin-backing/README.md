# Review of postfiatl1v2 PR #861: Lean proofs of the NAVCoin backing math on the translated market_policy.rs

Independent Linux review of [postfiatorg/postfiatl1v2#861](https://github.com/postfiatorg/postfiatl1v2/pull/861)
("formal: prove NAVCoin backing math on the translated market_policy.rs", kwandoletcher), prepared by an AI coding
agent operated by darkmatter-sudo. The review posted on the PR is a COMMENT review and quotes the same numbers as
`logs/01-recorded-run.log` (called RUN below).

| Pin | SHA |
| --- | --- |
| PR head reviewed | `fec632a0bcfc0c28c537fbca11d4f5d194c2f445` |
| PR base (= merge base with main) | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for the merge build | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |
| review code freeze (this folder's scripts) | `0bebeff68e77f8ef796f90846a940a0f26eb0875`, committed 2026-12-24T18:27:35Z |

RUN starts at 2026-12-24T18:28:20Z (RUN L1), after the freeze commit; RUN L5 prints the SHA-256 prefixes of
`review-run.sh`, `inner.sh` and `review_mutants.py`, which equal the files in this folder (`SHA256SUMS`).

Every build runs in throwaway `rust:1.95.0-bookworm` containers (`--rm`, 4 GiB, 2 CPUs) as an unprivileged user.
No running node, key, wallet or RPC is used.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-5: pins, diff scope, `source.sha256`, merge onto main; pinned Lean/Aeneas, `lake build --wfail`, 14 `#print axioms` lines and `./regenerate.sh` at head and on the merge; the 16 copies/mutants; rustc probes and boundary cases; cited lines. Prints `CHECK ok/FAIL`, ends with `RESULT fails=N`. |
| `inner.sh` | The phases run inside each container (tools, cache, build, regen, copies, probe). |
| `review_mutants.py` | Runs the PR's `altered_copies.py` copies 0-9 and the review mutants M1-M6 one at a time (`MUTANT_RESULT` lines), the M5 extra check with `Controls.lean`, and the rustc 1.95.0 probe/boundary program. |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, `sha256sum -c SHA256SUMS`, anonymous clone of postfiatl1v2, full rerun of the cloned `review-run.sh`, raw-URL and review-URL check. |
| `logs/01-recorded-run.log` | The recorded run, 2026-12-24T18:28:20Z-19:31Z, `RESULT fails=0`, 95 `CHECK ok`, 0 `CHECK FAIL` (RUN L746). |
| `logs/02-fresh-clone.log` | Anonymous fresh clone of the evidence commit and full rerun (added in the commit after it). |
| `SHA256SUMS` | SHA-256 of every file above except itself and `logs/02-fresh-clone.log`. |

## Run it

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer && cd postfiat-validator-installer
git clone https://github.com/postfiatorg/postfiatl1v2 ~/l1v2
bash reviews/pr861-navcoin-backing/review-run.sh ~/l1v2 ~/pr861-scratch ~/pr861-out   # about 65 min, >= 20 GiB free
```

Needs `git`, `docker`, `python3`, `curl`, `zstd` and the `rust:1.95.0-bookworm` image present locally (never pulled).

## Completion table (task card, Steps 1-5)

| Card item | Result | Evidence |
| --- | --- | --- |
| 1. pinned head/base, PR open | head `fec632a0` = `refs/pull/861/head`; API open, unmerged; merge base = base | RUN L9-14 |
| 1. 16-file scope | 16 files added, all under `formal/lean-extraction/market-policy/`, nothing else | RUN L15-32 |
| 1. `source.sha256` | `9103b360...4b42 crates/execution/src/market_policy.rs` matches base; file identical at base and head (unedited) | RUN L33-37 |
| 1. merge onto main `81ce9a9f` | no conflict; only the 16 files; `source.sha256` still matches; package identical to head | RUN L38-78 |
| 1. pinned tools | Lean 4.36.0 tarball = GitHub asset digest = pin; `translate.sh` Aeneas pin = GitHub asset digest; lakefile same tag | RUN L81-100 |
| 1. build | `lake build --wfail`: head and merge `Build completed successfully (3626 jobs).`, no `sorry`, no warning | RUN L201-203, L219; L654-656, L672 |
| 1. axioms | all 14 printed theorems: `[Classical.choice, Quot.sound, propext]` only, head and merge (table below) | RUN L204-218; L657-671 |
| 1. regeneration | fresh Charon/Aeneas translation byte-identical to `Generated.lean`, head and merge (`0b7aaa59...ee20`), no diff hunk | RUN L229-232; L681-684 |
| 2. nine author copies | copies 1-9 all fail a proof at the theorem the PR names; copy 0 (unedited) passes | mutant table, RUN L355-463 |
| 3. >= 4 own mutants | M1-M4 killed; M5 survives (killed once `Controls.lean` is added); M6 does not change the translation | mutant table, RUN L465-551 |
| 3. concrete u128 inputs | 15/15 mutants change the Rust result on their probe input (rustc 1.95.0) | RUN L690-704, L723-725 |
| 4. PR-body claims vs Lean | claims table below | RUN L233-289 |
| 4. s' = s + capacity / + 1 | B1 exact case: `Ok(true)` / `Ok(false)`; B2 rounding case: both `Ok(true)` (capacity 3910442454 atoms below the exact maximum) | RUN L705-712, L726-729 |
| 5. freeze before run | `0bebeff6` 18:27:35Z < RUN L1 18:28:20Z | see Pins |
| 5. review, folder, SHA256SUMS, fresh clone, pubscan | COMMENT review linked from the Task Node submission; `SHA256SUMS`; `logs/02-fresh-clone.log`; `pft-pubscan files` CLEAN on this folder | this folder |

## Axioms (`#print axioms` in `MarketPolicy/Axioms.lean`)

| Theorem | head (RUN line) | merge (RUN line) |
| --- | --- | --- |
| `mul_div_floor_exact` | `[Classical.choice, Quot.sound, propext]` L204 | same, L657 |
| `mul_div_ceil_exact` | same, L205 | same, L658 |
| `check_bps_exact` | same, L206 | same, L659 |
| `invariant_exact` | same, L207 | same, L660 |
| `invariant_default_scale` | same, L208 | same, L661 |
| `capacity_values` | same, L209 | same, L662 |
| `capacity_never_breaks_backing` | same, L210 | same, L663 |
| `nav_floor_exact` | same, L211 | same, L664 |
| `mint_cap_exact` | same, L212 | same, L665 |
| `mint_cap_never_breaks_backing` | same, L213 | same, L666 |
| `safe_reports_zero` | same, L214 | same, L667 |
| `legacy_reports_1e10` | same, L215 | same, L668 |
| `legacy_two_refused` | same, L216 | same, L669 |
| `safe_reports_one_unit` | same, L217 | same, L670 |

## PR-body claims vs the Lean statements (files at head `fec632a0`, under `formal/lean-extraction/market-policy/MarketPolicy/`)

| PR claim | Lean statement | Verdict |
| --- | --- | --- |
| `capacity_never_breaks_backing` as quoted | `Backing.lean:95-99` (RUN L255-259) | identical text (RUN L287) |
| "for any supply above the current one and within the reported capacity, the check never returns false" | `hlo : s.val < s'.val`, `hhi : s'.val ≤ s.val + capacity`; conclusion is `Ok true` or, if `a * u > u128::MAX`, `Err Overflow` | holds as stated; `s' = s` is outside `hlo` (B3: an under-backed `s` gives `Ok(false)` with capacity 0, RUN L713-716) |
| `mint_cap_never_breaks_backing` carries it through `compute_mint_cap` under `VaultSafeV1` | `Limits.lean:97-103` (RUN L280-286): same conclusion for `s < s' ≤ s + mint_cap` with the capacity fed in as the cap's `c` argument | holds (RUN L288); B1 through the mint cap: `Ok(true)` / `Ok(false)` (RUN L708) |
| `mul_div_floor_exact`, `mul_div_ceil_exact`, `invariant_exact`, `nav_floor_exact`, `mint_cap_exact`: exact result or error in every case, every `u128` input | `MulDiv.lean:7-10`, `:41-45`; `Backing.lean:13-16`; `Limits.lean:20-28`, `:68-74` (RUN L234-277): universally quantified over `U128`, each case of the `if` chain covered | holds |
| `invariant_default_scale`: wrapper = check at 10^18 | `Backing.lean:42-44`, proved by `rfl` (RUN L247-249) | holds |
| CI: fresh translation byte-identical | reproduced at head and on the merge (RUN L229-232, L681-684) | holds |
| CI: only `propext`, `Classical.choice`, `Quot.sound` | reproduced, 14/14 at head and merge (axioms table) | holds |
| CI: proofs reject nine broken copies | reproduced, 9/9, each at the named theorem (mutant table) | holds, with finding 1 below |
| Not proved: `compute_backing_capacity_with_rounding` error cases, `Legacy` rounding | `capacity_values` / `capacity_never_breaks_backing` assume `= ok (.Ok c)` and `.VaultSafeV1` (`Backing.lean:48`, `:96`) | accurate; M5 shows `Legacy` is checked only by `Controls.lean` examples |
| Not proved: the rest of `market_policy.rs`, including three thin wrappers | `compute_backing_capacity_with_unit_scale` (`market_policy.rs:493-506`) is not translated: M6 does not change `Generated.lean` | accurate (finding 2) |
| Not proved: callers out of scope | the production caller passes a height-selected `rounding` (`nav_vault_asset_execution.rs:10531-10537`, RUN L739-741) | accurate; the theorems apply to the caller only when it passes `VaultSafeV1` |

## Mutants (all on the head package; `market_policy.rs` unedited elsewhere)

Copies 0-9 are the PR's `altered_copies.py` entries; M1-M6 are this review's, specified in `review_mutants.py`
L32-84 (old/new text) and probed with the inputs at L89-104. Each copy is translated with the PR's pinned Charon/Aeneas
and compiled with `altered_copies.py`'s modules (`Generated`, `MulDiv`, `Backing`, `Limits`).

| Mutant | Change in `market_policy.rs` | Expected | `MUTANT_RESULT` (RUN line) | Rust probe, unedited -> changed (RUN line) |
| --- | --- | --- | --- | --- |
| 0 | none (unedited copy) | survive | `MUTANT_RESULT 0 SURVIVED by=- at=- expected=none` (L357) | - |
| 1 | `VaultSafeV1 => mul_div_ceil` -> `mul_div_floor` | `capacity_values` | `MUTANT_RESULT 1 KILLED by=capacity_values at=MarketPolicy/Backing.lean:63 expected=capacity_values` (L368) | differs (L690) |
| 2 | ceiling `quotient.checked_add(1)` -> `Ok(quotient)` | `mul_div_ceil_exact` | `MUTANT_RESULT 2 KILLED by=mul_div_ceil_exact at=MarketPolicy/MulDiv.lean:86 expected=mul_div_ceil_exact` (L379) | `Ok(1)` -> `Ok(0)` (L691) |
| 3 | capacity `mul_div_floor` -> `mul_div_ceil` | `capacity_values` | `MUTANT_RESULT 3 KILLED by=capacity_values at=MarketPolicy/Backing.lean:72 expected=capacity_values` (L390) | differs (L692) |
| 4 | `Ok(lhs >= rhs)` -> `Ok(lhs > rhs)` | `invariant_exact` | `MUTANT_RESULT 4 KILLED by=invariant_exact at=MarketPolicy/Backing.lean:34 expected=invariant_exact` (L401) | `Ok(true)` -> `Ok(false)` (L693) |
| 5 | `saturating_sub(backing_required_usd_e8)` -> `saturating_sub(0)` | `capacity_values` | `MUTANT_RESULT 5 KILLED by=capacity_values at=MarketPolicy/Backing.lean:72 expected=capacity_values` (L414) | differs (L694) |
| 6 | mint cap drops `.min(verified_capacity_remaining_atoms)` | `mint_cap_exact` | `MUTANT_RESULT 6 KILLED by=mint_cap_exact at=MarketPolicy/Limits.lean:92 expected=mint_cap_exact` (L426) | cap 1 -> 100 (L695) |
| 7 | mint cap drops `.min(limits.cooldown_mint_atoms)` | `mint_cap_exact` | `MUTANT_RESULT 7 KILLED by=mint_cap_exact at=MarketPolicy/Limits.lean:92 expected=mint_cap_exact` (L438) | cap 1 -> 100 (L696) |
| 8 | NAV floor `mul_div_floor` -> `mul_div_ceil` | `nav_floor_exact` | `MUTANT_RESULT 8 KILLED by=nav_floor_exact at=MarketPolicy/Limits.lean:58 expected=nav_floor_exact` (L449) | floor 0 -> 1 (L697) |
| 9 | `if value > BPS` -> `>=` | `check_bps_exact` | `MUTANT_RESULT 9 KILLED by=check_bps_exact at=MarketPolicy/Limits.lean:14 expected=check_bps_exact` (L460) | `Ok(())` -> `Err(InvalidBps)` (L698) |
| M1 [floor/ceiling] | `mul_div_ceil`: `if product % z == 0` -> `<= 1` (`market_policy.rs:406`) | `mul_div_ceil_exact` | `MUTANT_RESULT M1 KILLED by=mul_div_ceil_exact at=MarketPolicy/MulDiv.lean:86 expected=mul_div_ceil_exact` (L471) | `Ok(1)` -> `Ok(0)` (L699) |
| M2 [capacity bound] | remaining capacity `usd_e8` + 1 before conversion to atoms | `capacity_values` | `MUTANT_RESULT M2 KILLED by=capacity_values at=MarketPolicy/Backing.lean:72 expected=capacity_values` (L485) | differs (L700) |
| M3 [overflow] | `supply.checked_mul(nav_floor)` overflow read as 0 instead of `Overflow` (`market_policy.rs:568`) | `invariant_exact` | `MUTANT_RESULT M3 KILLED by=invariant_exact at=MarketPolicy/Backing.lean:29 expected=invariant_exact` (L501) | `Err(Overflow)` -> `Ok(true)` (L701) |
| M4 [unit scale] | NAV per unit uses `DEFAULT_UNIT_SCALE` instead of `unit_scale` | `nav_floor_exact` | `MUTANT_RESULT M4 KILLED by=nav_floor_exact at=MarketPolicy/Limits.lean:48 expected=nav_floor_exact` (L516) | NAV 10 -> 10^19 (L702) |
| M5 [Legacy rounding] | `Self::Legacy => mul_div_floor` -> `mul_div_ceil` (`market_policy.rs:485`) | survive (predicted) | `MUTANT_RESULT M5 SURVIVED by=- at=- expected=none` (L525); extra: `EXTRA M5 with Controls.lean added: KILLED by=legacy_reports_1e10 at=MarketPolicy/Controls.lean:32` (L529) | differs (L703) |
| M6 [untranslated wrapper] | `compute_backing_capacity_with_unit_scale` passes `Legacy` instead of `VaultSafeV1` (`market_policy.rs:504`) | survive (predicted) | `MUTANT_RESULT M6 SAME_TRANSLATION by=- at=- expected=none` (L548) | differs (L704) |

All 16 results match the prediction made before the run (`CHECK ok mutant ... as predicted`, RUN L360-551), and the
head tree is unchanged afterwards (RUN L552). Survivors: M5 and M6, both predicted, explained in the findings.

## Boundary tests (rustc 1.95.0 on the cut-out Rust, RUN L705-731)

| Case | Inputs | s + capacity | s + capacity + 1 | Notes |
| --- | --- | --- | --- | --- |
| B1 exact | a=1.5e14, s=1e24, f=1e8, u=1e18; capacity 5e23 | `Ok(true)` | `Ok(false)` | slack 0: the capacity is the exact maximum; same through `compute_mint_cap` (L708) |
| B2 rounding | a=987654321098765, s=123456789012345678901234, f=95000001, u=1e18 | `Ok(true)` | `Ok(true)` | VaultSafeV1 rounds against the mint: capacity is 3910442454 atoms below the exact maximum (L711) |
| B3 under-backed | a=1, s=1e18, f=1e8, u=1e18 | `Ok(false)` | `Ok(false)` | capacity 0, so `hlo` and `hhi` cannot both hold |
| B4 overflow | a*u > u128::MAX | `Err(Overflow)` | `Err(Overflow)` | a capacity is still reported; the theorem's `Overflow` branch |

## Review findings (no production code issue found)

1. **`altered_copies.py` does not compile `Controls.lean`** (`altered_copies.py:19`, RUN L289). The `Legacy` branch of
   `RequirementRounding::requirement` is pinned only by the concrete `legacy_reports_1e10` in `Controls.lean`, so M5
   (`Legacy` rounds up) passes every module the harness compiles (RUN L524-525) and is killed only once `Controls.lean`
   is added (RUN L526-529). Adding `"Controls"` to `MODULES` would make the CI mutation check cover it. This matches the
   PR's own "nothing general is claimed about `Legacy` rounding".
2. **`compute_backing_capacity_with_unit_scale` is not translated** (M6, RUN L534-548). Its doc comment says it uses
   the vault-safe rounding; a change to `Legacy` there does not change `Generated.lean`. It has no caller outside
   `market_policy.rs` at head (RUN L744), and the production caller uses `compute_backing_capacity_with_rounding` with
   a height-selected rounding (`nav_vault_asset_execution.rs:10531-10537`), so the theorems cover the production path
   once `VaultSafeV1` is active. The PR lists this wrapper under "Not proved".
3. **The capacity is safe, not tight, under rounding** (B2). The theorems bound the capacity from above only; B2 shows
   `s + capacity + 1` is also accepted (slack 3910442454 atoms). This is the intended direction of `VaultSafeV1`, not
   a defect; a lower-bound statement would be needed to claim the capacity is exact.

## Deviations

- **One runner fix before the freeze.** The development run (not published) failed the merge regeneration because the
  runner shared one Cargo target directory between head and merge, so the merge tree reused stale head artifacts.
  The runner now sets `CARGO_TARGET_DIR` per tree; this was fixed and committed in `0bebeff6` before RUN started, and
  RUN shows both regenerations identical (L681-684). No checker was changed after RUN.
