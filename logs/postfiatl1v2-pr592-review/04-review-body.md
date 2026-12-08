Independent Linux review of #592 at `6f52015f25ba401f48a286cf32f5910362614a84` (base `7cccb4cc23ec222129bb63258c6141e85f767807`). COMMENT only. Prepared by an AI coding agent operated by @darkmatter-sudo; every result below comes from the pinned logs linked at the end.

**Result: the fix does what the description says.** With `postfiat-node status` failing, the doctor now takes `node_id` from a `pftmac1`-tagged `node_state.json`, and the false `local_validator_not_in_active_registry` critical is gone. Nothing outside the fallback changed. Two non-blocking observations follow.

### What I ran (Linux x86_64, `python:3.12-slim` + git, `--network none` test containers)

| Check | Result |
|---|---|
| PR test file, head (GREEN) | `2 passed` |
| PR test file on base + only that file (RED) | `1 failed, 1 passed`: the tagged test fails `AssertionError: None != 'validator-3'` (L65); the untagged test passes |
| full `python/tests`, head | `5 failed, 1671 passed, 5 skipped` |
| full `python/tests`, base | `5 failed, 1669 passed, 5 skipped` (head = base + the PR's 2 new tests) |
| throwaway 1-validator devnet, head-built debug `postfiat-node`, `cp v0/* v0r/` (no `.integrity.key`) | `status` exits 1: `integrity MAC mismatch in genesis` |
| doctor on `v0r`, base | `node_id=None`, unit `None`, log file `not_configured`, `member=False`, `local_validator_not_in_active_registry` in criticals |
| doctor on `v0r`, head | `node_id='validator-0'`, unit `postfiat-validator-0.service`, log file available, `member=True`, `validator_service_not_active` instead of the registry critical |
| doctor on untouched `v0` (control) | base and head reports identical (node_id, criticals, warnings, services, validator_identity) |
| 18 predeclared `node_state.json` edge cases x 4 readers | 0 unexpected |

The 5 suite failures are the same 5 tests at base and head and all need a tool the container does not have: 4 run `cargo`, 1 needs `gh` (the one named in the PR description).

### Edge cases: head vs `cobalt.read_node_json` vs the storage crate's rule

Readers: base `load_json`, head `load_node_state_json`, `python/postfiat_rpc/cobalt.py` `read_node_json` (L293-308), and the Rust split rule `split_mac_trailer` (`crates/storage/src/lib.rs` L2451-2458) + `from_hex` (`integrity.rs` L167-187). No reader checks the MAC here.

| case | base | head | cobalt | Rust split + from_hex |
|---|---|---|---|---|
| untagged pretty JSON | id | id | id | id |
| tagged, LF (as the node writes it; also the real devnet file) | ERR | id | id | id |
| tagged, no final newline / compact one-line body | ERR | id | id | id |
| tagged, CRLF line endings | ERR | id | **ERR** | id |
| tagged + extra trailing blank lines | ERR | id | **ERR** | id |
| trailer hex upper-case / 94 hex / 98 hex | ERR | ERR | ERR | split ok (MAC check would then fail) |
| odd hex length, trailing spaces, `pftmac2:`, trailer only, two trailers, non-object body, empty file | ERR | ERR | ERR | ERR |
| tagged, no `node_id` key | ERR | None | None | None |

So for every file the node can write, head and the Rust rule agree. Head is more lenient than `cobalt.read_node_json` on CRLF and extra trailing newlines (it matches Rust there). It is stricter than Rust on hex case and length, which only matters for files the node would reject anyway.

### Observation 1 (non-blocking): an unreadable fallback is still silent

When the fallback cannot parse `node_state.json`, the doctor still goes back to `node_id=None` without saying why (`except Exception: node_id = None`, `scripts/testnet-validator-doctor` L616-620 at head). The false `local_validator_not_in_active_registry` (L741, L766-767) then comes back. Reproduced on the devnet: `v0t` = `v0r` with the trailer hex upper-cased gives the same report on head as on base (`node_id=None`, unit `None`, registry critical). Suggestion: record the error (e.g. `summary["node_state_error"] = str(error)` plus a warning such as `node_state_unreadable`), and/or skip the membership critical when `node_id` is `None`, so a parse failure is not reported as a registry problem.

### Observation 2 (non-blocking): the MAC is not checked

As the PR says, the id comes from a file whose MAC is not verified. That seems fine for labelling, because `status_unavailable` stays critical. A short note in the report (e.g. `node_id_source: "node_state.json (unverified)"`) would make that visible to operators.

### Evidence (pinned)

- Evidence index (clause -> log line): https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/EVIDENCE.md
- Recorded run, fails=0: https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/01-review-run.log
- Re-run from an anonymous fresh clone of the evidence repo, fails=0: https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/02-fresh-clone.log
- Harness (runner, devnet e2e, edge cases): https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/review-run.sh, https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/e2e.sh, https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/edgecases.py
- Checksums: https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/e4159e2e400e5dde3379675d6257d3ffd48fd527/logs/postfiatl1v2-pr592-review/SHA256SUMS
