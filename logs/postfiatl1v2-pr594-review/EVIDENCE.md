# postfiatl1v2 PR #594: config-bundle runbook setup, tested natively on Linux

This is an independent Linux review of [postfiatorg/postfiatl1v2 PR #594](https://github.com/postfiatorg/postfiatl1v2/pull/594)
("testnet-config-bundle: runbook setup that leaves a validator able to start", fixes #589, by bradsbots). It was prepared
by an AI coding agent operated by darkmatter-sudo.

- PR head: `4f7673018730ee13d576883dba60c19e9627a439`
- Base (merge-base with main): `7cccb4cc23ec222129bb63258c6141e85f767807`
- During the recorded run the PR was open, not merged, head unchanged (anonymous API read, L45-L46).

Every number below comes from `01-review-run.log`, one recorded run of `review-run.sh` started 2026-12-08T00:46:19Z (L1)
and ending with `fails=0` (L1017). It used the real debug `postfiat-node` (no stub). Builds ran in throwaway
`rust:1.95.0-bookworm` containers; the generator, the upstream test and every matrix case ran in throwaway
`--network none` containers (`pft-l1v2-repro:305` = `rust:1.95.0-bookworm` + `apt-get install jq`, L11-L16), with
temporary data and log roots. The live validator and sentry were only read.

## Files

| file | what |
|---|---|
| `review-run.sh` | the recorded runner: clone and pins, builds, RED/GREEN upstream test, matrix at head and base, live guard |
| `matrix.py` | the expected-result matrix; its `EXPECT` table (printed at L126-L142) was written before the recorded run |
| `l1v2-cargo.sh` | cargo in a throwaway rust container (2 CPUs, 4 GiB) |
| `suggestion-check.sh` | supplementary: checks the manifest step suggested in the review on a clean and a tampered bundle |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin, `sha256sum -c`, offline changed-file re-derivation, full rerun |
| `01-review-run.log` | the recorded run (redacted: home dir shown as `~`) |
| `03-suggestion-check.log` | the supplementary check (same head, same binary sha256) |

## Card clause -> evidence

| clause | evidence |
|---|---|
| pin base and head | L42 head = `4f76730…`, L43 merge-base = base `7cccb4c…` |
| debug `postfiat-node` at both revisions, SHA-256 | L99 base 406 s, L103 head 431 s, both exit 0; L104-L105 sha256; L106 byte-identical |
| live container Id/StartedAt/RestartCount before | L20, L23, L35-L36 |
| upstream test GREEN at head | L110-L115 (exit 0, `ok: runbook per-validator block …`) |
| upstream test RED against the base script, MAC assertion quoted | L118 (FAIL line), L122 exit 1, L123 CHECK |
| 2/12/25 validators | head L169/L192/L215 pass; base L834/L857/L880 fail (state files still tagged) |
| verbatim validator-0/1 runbook setup, state_root/genesis comparison | head L415-L417 and L566-L568; base L940/L943, L952/L955 |
| pftmac1 trailer edge cases | L571-L579 (generator's own function), native L634/L689/L694/L699 |
| untouched-file byte identity | size-2 sha lines L166-L168 (source == bundle); same check in every size case |
| manifest hashes | each size case re-derives every manifest record (`manifest-hash` / `manifest-file-list`), L155/L178/L201 counts |
| tamper negative control | L700-L701 (manifest detects), L800-L804 (runbook block accepts, `verify-state` refuses) |
| fresh public clone, fails=0 | `02-fresh-clone.log` (added in the next commit) |
| COMMENT review, API twin, final live state | added after the review is posted (next commits) |
| `git diff --name-status 7cccb4c 4f76730` | L53-L55, below |

## Changed files (`git diff --name-status 7cccb4cc23ec222129bb63258c6141e85f767807 4f7673018730ee13d576883dba60c19e9627a439`, L53-L55)

```
M	scripts/test-testnet-config-bundle
M	scripts/testnet-config-bundle
```

No file outside `scripts/` changed (L62), so no Rust changed.

## Card step 1: builds and live containers before

| artifact | sha256 (L104-L105) |
|---|---|
| base `postfiat-node` (debug) | `16a3ab348c1e5bfd184f63907a81b0d63c26eb0c1dc207bc17b16d3a5f55e8d7` |
| head `postfiat-node` (debug) | `16a3ab348c1e5bfd184f63907a81b0d63c26eb0c1dc207bc17b16d3a5f55e8d7` |

Both were built in empty target dirs (L91). They are byte-identical (L106), as expected for a scripts-only PR.

Live containers before (L35-L36): `postfiatd` `c28f9e6a…` StartedAt 2026-12-03T00:10:46Z RestartCount 0;
`postfiatd-sentry` `9a27e9fa…` StartedAt 2026-12-02T23:55:50Z RestartCount 0.

## Card step 2: upstream test, GREEN at head, RED on base

`scripts/test-testnet-config-bundle` with `POSTFIAT_NODE_BIN` = the debug binary.

- GREEN, head tree: exit 0. `ok: runbook per-validator block (validator-1 of 2): untagged public state, migrate, status, run, verify-state`
  plus the existing init/12/25 checks (L110-L115).
- RED, base tree + only the PR's test file (blob equal to head L88, only that file differs L89): exit 1 (L122). The native
  node refuses the bundle's state:

```
L118 FAIL: runbook: per-validator block exited 1: error: status failed: integrity MAC mismatch in genesis `/tmp/pf-bundle-runbook-195q8hpr/remote/validator-1/genesis.json`; refusing to load possibly tampered state
```

The existing 12 and 25 checks still pass on base (L120-L121), so only the new check fails.

## Card step 3: expected-result matrix

Expected results are in `matrix.py` `EXPECT` (L126-L142). Head: 20 cases, `unexpected=0 missing=0` (L805). Base: 6 cases,
`unexpected=0 missing=0` (L958).

| case | head | base | lines |
|---|---|---|---|
| size-2 / size-12 / size-25 | pass | fail (10/10 state files still end in `pftmac1:`) | L169, L192, L215 / L834, L857, L880 |
| runbook-v0 (verbatim block, validator-0) | pass: state_root and genesis_hash equal to the source node | fail: `status` MAC mismatch | L415-L417 / L940, L943 |
| runbook-v1 (verbatim block, validator-1) | pass: same state_root `b7d399d1…`, genesis_hash `aaace89e…` | fail: `status` MAC mismatch | L566-L568 / L952, L955 |
| trailer-lf, -extra-newlines, -blank-line-before | stripped | - | L571-L573 |
| trailer-crlf, -uppercase, -95-hex, -not-last, -only-line, -none | kept (byte-identical copy) | - | L574-L579 |
| native-lf, native-blank-line-before | migrate ok | - | L634, L689 |
| native-crlf, native-uppercase | refused: `storage integrity migration failed: integrity MAC mismatch` | - | L694, L699 |
| tamper-manifest (ledger.json balance +1) | detected: only `ledger.json` mismatches | detected | L701 / L957 |
| tamper-runbook (same tamper, runbook block) | accepted: block exit 0, `verify-state` exit 1 | - | L800-L804 |

Notes:

- Each size case checks: no bundle state file ends in a `pftmac1:` line; each tagged file in the bundle equals the source
  body (by the Rust `split_mac_trailer` rule) plus one newline; `faucet_account.json` and both registry files are
  byte-identical to the source; the manifest lists exactly the files on disk; every manifest sha256 and byte count
  matches the shipped file.
- The trailer cases run the generator's own `copy_public_artifact()`, cut out of the script under test (its sha256 is
  printed at L569). The CRLF and uppercase forms are not written by the canonical writer; with the native node they fail
  closed (the migrate line refuses), not silently.
- Tamper: `migrate` tags the tampered `ledger.json` with the validator's new key, and `status` and `run` succeed. Only
  `verify-state`, which the runbook does not run, refuses: `genesis state root b7d399d1… does not match current state root
  a8fcb6a1…` (L800). This is not a regression (on base every file fails anyway), but after this PR the shipped
  `bundle.json` hashes are the only integrity check for the public state, and the runbook does not check them.
  `03-suggestion-check.log` shows that a one-line manifest check run in the bundle dir passes on an untouched bundle
  (L26-L27) and fails on the tampered one, naming only `ledger.json` (L36, L48-L50).

## Live containers after (card step 5)

After the run (L1013-L1016): same container id, StartedAt and RestartCount for `postfiatd` and `postfiatd-sentry`;
`pft-integrity verify` PASS on both hosts before (L28, L33) and after (L1006, L1011).
