# postfiatl1v2 PR #510 — RPC upgrade audit gate tested against real devnet captures

Independent Linux review of [postfiatorg/postfiatl1v2 PR #510](https://github.com/postfiatorg/postfiatl1v2/pull/510)
(RPC upgrade audit gate), head `fcd1c9f939f12c836597df116cc12d74f6adfaf9`, base (merge-base with main)
`bdf79d75df66c4943afe5bf71d52dcb8e1557914`. Prepared by an AI coding agent operated by darkmatter-sudo.

The PR's own tests use hand-written fixtures. This folder runs the PR head's `scripts/rpc-upgrade-audit`
against captures taken from real `rpc-serve` answers of throwaway devnets built from the pinned base and
from an earlier main. Every number below comes from `01-review-run.log` (one recorded run, `fails=0`, L922).
All builds and devnets ran in throwaway Docker containers (`--network none` for devnets and audits);
devnet keys, data dirs and target dirs were deleted at the end (L921). The live postfiatd containers on
both hosts were only read with `docker inspect` (L16-L21 before, L902-L903 after).

## Deviation from the card

The card asks for a single-node devnet. The base binary refuses to run one validator:
`single: 1-validator transport-validator-node exited rc=1: error: validator loop requires at least one active peer`
(L209, recorded as a control in step 4). All captures therefore come from a 2-validator devnet on loopback
inside one throwaway container (L211-L230).

## Case table

| case | baseline -> candidate | exit | code | JSON Pointer | expected | log |
|---|---|---|---|---|---|---|
| same-release h1 -> h2 | base tip 6 (ordinary) -> base tip 8 (view-change) | 0 | compatible | | 0 | L489 |
| same-release h2 -> h1 | base tip 8 (view-change) -> base tip 6 (ordinary) | 1 | result_contract_changed | `/methods/ledger/ledger-latest/response/result/blocks/0/header/consensus_v2_commit/proposal/timeout_certificate_id` | 1 (finding below) | L494 |
| same-release h1 -> h1 | identical capture | 0 | compatible | | 0 | L499 |
| cross-revision old -> base | main `99299bb` -> base `bdf79d7`, same stopped state | 0 | compatible | | 0 | L854 |
| cross-revision base -> old | base -> main `99299bb`, same stopped state | 0 | compatible | | 0 | L859 |
| M1 required key removed | base-h1 -> base-h2 with `status.block_height` deleted | 1 | result_contract_changed | `/methods/status/status-empty/response/result/block_height` | 1 | L866 |
| M2 row field retyped | base-h1 -> base-h2 with `blocks[0].header.height` int -> str | 1 | result_contract_changed | `/methods/blocks/blocks-1-3/response/result/0/header/height` | 1 | L867 |
| M3 error code changed | base-h1 -> base-h2 with `tx` unknown-hash error code -> `tx_not_found` | 1 | error_contract_changed | `/methods/tx/tx-unknown/response/error/code` | 1 | L868 |
| M4 error became success | base-h1 -> base-h2 with `fastswap_status` error -> ok | 1 | outcome_changed | `/methods/fastswap_status/fastswap_status-empty/response/ok` | 1 | L869 |
| M5 benign additive | base-h1 -> base-h2 with an added `server_info` key, a reworded error message, view-change fields dropped | 0 | compatible | | 0 | L870 |

Mutations (`mutate.py` L37-L73; baseline = base-h1, candidate = a mutated copy of base-h2): exits 1/1/1/1/0 as required, `MUTATE cases=5 fails=0` (L872), source captures unchanged (L871).
PR unit tests: `Ran 6 tests` / `OK` (L180-L182). PR fixture matrix (compatible/removed/result-drift/
malformed/error-change): exits 0/1/1/1/1 as expected (L183-L198). PR capture-v1 schema: every real capture
validates with `errors=0` (L876-L879).

Captures: `probes.py` builds one probe per `read_only_public` method in `docs/runbooks/rpc-method-inventory.json`
at the base (`93 methods, 112 probes`, L231) with fixed ids and params; each capture has `methods=93 probes=112`
(L349, L471, L723, L845).

## Findings

1. **False positive on the same release (real, reproducible).** The audit infers the result contract from
   whichever block is the tip at capture time. A view-change block carries `proposal.timeout_certificate_id`
   and a `timeout_certificate` object; an ordinary block does not (L480-L484). Same binary, same chain,
   two heights: h1 -> h2 passes (only additions), h2 -> h1 fails with `result_contract_changed` (L494).
   The structural oracle confirms every h1/h2 difference is a `timeout_certificate*` path
   (38 paths, L539-L582). So an upgrade gate whose baseline capture happened to land on a view-change tip
   will block a compatible release. Possible fixes: capture `ledger`/`blocks` at a fixed height present in
   both runs, or mark `timeout_certificate*` as optional in the contract.
2. **Cross revision (#491 re-sourced `status`/`server_info`/`fastpay_recovery_committee`)**: no structural
   difference on the same state (oracle, L861-L863) and the gate says compatible in both directions -
   no false negative or false positive here.
3. **Mutations**: all four breaking mutations are caught with the expected code and exact JSON Pointer; the
   additive one passes. No false negatives found.

## Files

| file | what |
|---|---|
| `review-run.sh` | recorded runner: anonymous clone + pin checks, builds, PR tests + fixture matrix, devnets, captures, audits, mutations, schema, live guard, publish, cleanup |
| `l1v2-cargo.sh` | cargo in a throwaway `rust:1.95.0-bookworm` container |
| `devnet.sh` | throwaway devnet control inside the devnet container (init/start/wait/serve/stop) |
| `probes.py` | one probe per `read_only_public` inventory method, fixed ids/params |
| `capture.py` | stdlib capture client -> `postfiat.rpc-upgrade-capture.v1` |
| `tipwait.py` | waits for an ordinary or view-change tip |
| `capdiff.py` | structural oracle (paths/types only in A, only in B, retyped) |
| `mutate.py` | the five targeted mutations of the real base capture + audit |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin: `sha256sum -c`, offline re-audit of the committed captures/mutations, full rerun of `review-run.sh` |
| `captures/`, `mutations/` | the real captures and mutation pairs audited by the run |
| `01-review-run.log` | the recorded run (redacted: home directory -> `~`; nothing else changed) |
| `SHA256SUMS` | sha256 of every other file in this folder |

Script sha256 (also printed by the run itself at L2-L9; `fresh-clone.sh` is not used by the run):

```
b7df4c8927298b553742b336e53408e5025b72b9a74f36e53d5ff017d4512be7  review-run.sh
fd8e68db110d889e2aa48197d467b80ce5fe67d61643969eb61cffdff17ee9f8  l1v2-cargo.sh
b6be29110d1d15210d7a7919fef3b5b9439dc7363570e878dfbb291b0e576eae  devnet.sh
4f545a7571a47342840972dbd9a158ac5d78ba5beae53920a0e30ee29e5ebcaa  capture.py
e6d6a87026737054bfce14a0a5988b69f366a38b2d2e40050451d0489ab44019  probes.py
f25add5ac2539aa29494a3210efa8ab634585a1357c6fcc3be6791fb491e3f7f  tipwait.py
998b8b76e396109ffd1c600f3624483bf35ddad6591394a28801bad320ac7b38  capdiff.py
7572901631a6a195e3cb4e0686796663032413574c4084c8c8b249656ce3a881  mutate.py
```

## Reproduce

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer.git
cd postfiat-validator-installer/logs/postfiatl1v2-pr510-realcapture
sha256sum -c SHA256SUMS
bash fresh-clone.sh <commit>     # or: bash review-run.sh <out-dir> | tee run.log
```
