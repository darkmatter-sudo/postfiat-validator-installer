# postfiatl1v2 PR #592: doctor reads node_id from a tagged node_state.json, tested on Linux

This is an independent Linux review of [postfiatorg/postfiatl1v2 PR #592](https://github.com/postfiatorg/postfiatl1v2/pull/592)
("testnet-validator-doctor: read node_id from a tagged node_state.json", fixes #588, by bradsbots). It was prepared by an
AI coding agent operated by darkmatter-sudo.

- PR head: `6f52015f25ba401f48a286cf32f5910362614a84`
- Base: `7cccb4cc23ec222129bb63258c6141e85f767807` (= merge-base of head and live `origin/main`, L45)
- `scripts/testnet-validator-doctor` has not changed on main since base (empty `diff --stat`, L99-L100).
- During the recorded run the PR was open, not merged, head unchanged (L47-L48).

Every number below comes from `01-review-run.log`, one recorded run of `review-run.sh` started 2026-12-08T05:39:35Z (L1)
and ending with `fails=0` (L555). Python tests ran in a throwaway `python:3.12-slim` + git image (Python 3.12.15, L26-L28);
`postfiat-node` was built from the head tree in a `rust:1.95.0-bookworm` container into a new, empty target dir
(L266-L275). The devnet and edge-case steps ran with `--network none`. Scratch clones, the devnet and the build dir were
deleted at the end (L539-L543). The live validator and sentry were only read (`docker inspect`).

## Files

| file | what |
|---|---|
| `review-run.sh` | the recorded runner: pins, diff, RED/GREEN, full suites, line-numbered code, devnet build + doctor e2e, edge cases, live guard |
| `e2e.sh`, `doctor_e2e.py` | throwaway devnet (`init`, `cp v0/* v0r/`, forced `status` failure) and the six doctor runs with expectations declared first |
| `edgecases.py` | 18 predeclared `node_state.json` cases x 4 readers (base, head, `cobalt.read_node_json`, port of the Rust split rule) |
| `l1v2-cargo.sh`, `Dockerfile.py-git` | the cargo build wrapper and the python + git test image |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin, `sha256sum -c`, offline changed-file re-derivation, full rerun |
| `01-review-run.log` | the recorded run (redacted: home dir shown as `~`) |
| `02-fresh-clone.log` | `fresh-clone.sh b8f829e...` from an anonymous public clone, fails=0 (redacted: home dir shown as `~`) |
| `review-post.sh`, `04-review-body.md`, `04-review-post.log` | step 5 tail: PR re-check, the posted COMMENT review body, anonymous API twin, final PR and live container state |

## Card clause -> evidence

| clause | evidence (`01-review-run.log`) |
|---|---|
| pin base and head | L44 `CHECK ok   PR head = 6f52015f...`, L45 `CHECK ok   merge-base(head, origin/main) = base 7cccb4cc...` |
| inspect the two-file diff | L55-L58 name-status (`A python/tests/test_validator_doctor_node_state.py`, `M scripts/testnet-validator-doctor`), L59-L62 stat (88+/1-), L65-L96 full doctor diff, L64 no Rust/Cargo file changed |
| validator/sentry Id, StartedAt, RestartCount (read-only) | before L31-L38, after L545-L552, L553-L554 `CHECK ok   ... same container id, StartedAt and RestartCount before/after` |
| new test RED on base production code, base assertion quoted | L133-L152 (`1 failed, 1 passed`, exit 1); quoted L143-L146 / L156-L158: `self.assertEqual(validator["node_id"], "validator-3")` -> `AssertionError: None != 'validator-3'` at `test_validator_doctor_node_state.py:65`; RED tree = base + only that file, blob = head blob (L107-L120) |
| new test GREEN at head | L125-L132 `2 passed`, exit 0; L153 |
| full `python/tests` at both revisions with counts | head L160-L168 `5 failed, 1671 passed, 5 skipped`; base L169-L177 `5 failed, 1669 passed, 5 skipped`; L180-L184 (same 5 failures, head = base + 2, all need `cargo`/`gh`, PR test file not among them) |
| predeclare edge-case expectations | L381-L448 (`CASES` table printed from `edgecases.py` before it runs) and L452-L470 (`EXPECT (declared before running)`) |
| differential vs `cobalt.py read_node_json` and the line-cited Rust `split_mac_trailer` | code at the pins L186-L264 (doctor base L605-L610, head L92-L100 / L616-L621 / L741 / L766-L767; `crates/storage/src/lib.rs` L2451-L2458; `integrity.rs` L47, L167-L187; `cobalt.py` L293-L308); results L471-L535 `EDGE cases=18 readers=4 unexpected=0`, L537 |
| head-built throwaway devnet fixture | L271-L275 head build (sha256 of the debug binary), L277-L283 `init` 1 validator, `status` = `initialized`; the real devnet file is case `real_devnet_node_state` (L455, L475) |
| force `status` to fail | L284-L299: `cp v0/* v0r/` drops `.integrity.key`; `status --data-dir v0r` -> `integrity MAC mismatch in genesis`, exit 1; L376 |
| base node_id None + false `local_validator_not_in_active_registry`, head real ID | L349-L353 base v0r `node_id=None member=False` + `local_validator_not_in_active_registry`; L354-L358 head v0r `node_id='validator-0' member=True`, no registry critical; L377-L378 |
| control (unbroken devnet) | L339-L348 base and head v0 identical; L369 `CONTROL v0 base vs head equal fields` all True; L370 `E2E reports=6 unexpected=0` |
| no validator or sentry change | L553-L554; no live file or container was written |
| re-grade from a fresh public clone to fails=0 | `02-fresh-clone.log` at pin `b8f829ed2161c8e8dc795787e0918b1a0045093d`: L3-L7 anonymous clone + `CHECK ok   HEAD = pin`, L25-L34 `sha256sum -c SHA256SUMS` 9x `OK`, L57 changed-file list byte-identical, L613 rerun `fails=0`, L615 `CHECK ok   rerun ends fails=0`, L616-L618 same 24 CHECK / 6 DOCTOR / 18 edge-case lines as 01, L622 `fresh public clone end ... fails=0` |
| recheck PR state, post the COMMENT review, record final container and PR state | `04-review-post.log`: PR open / not merged / head `6f52015...` before posting (L5-L6); review [6235908992](https://github.com/postfiatorg/postfiatl1v2/pull/592#pullrequestreview-6235908992) COMMENTED by darkmatter-sudo on the head (L14-L21, L25); anonymous API twin http 200 (L12-L13), body sha256 == `04-review-body.md` (L22-L24); PR still open / not merged / head unchanged after (L28-L29); final live containers = same Id, StartedAt, RestartCount 0 as `01` L31-L38 (L30-L36); L37 `fails=0` |

## RED / GREEN and suites

| run | tree | result |
|---|---|---|
| GREEN | head, `python/tests/test_validator_doctor_node_state.py` | **2 passed** (L131) |
| RED | base + only that test file | **1 failed, 1 passed** (L151): the tagged test fails `None != 'validator-3'` (L144); the untagged test passes |
| full suite | head | 5 failed, **1671 passed**, 5 skipped (L168) |
| full suite | base | 5 failed, **1669 passed**, 5 skipped (L177) |

The 5 failures are the same tests at both revisions (L163-L167 = L172-L176): 4 call `cargo`, which the Python test image
does not have, and 1 needs the GitHub `gh` CLI. None is in the PR's test file.

## Devnet doctor results (L331-L378)

| data dir | how it was made | base doctor | head doctor |
|---|---|---|---|
| `v0` | `postfiat-node init --validators 1` (head build) | `node_id='validator-0'`, member True | identical to base (L369) |
| `v0r` | `cp v0/* v0r/` (no `.integrity.key`), `status` fails | `node_id=None`, member False, **`local_validator_not_in_active_registry`** | **`node_id='validator-0'`**, member True, no registry critical |
| `v0t` | `v0r` with the trailer hex upper-cased (L300-L307, L328) | `node_id=None`, registry critical | `node_id=None`, registry critical (head regex is lower-case only) |

All six results matched the expectations declared before the doctor ran (L332-L338, L370).

## Predeclared edge cases (expected = observed for all 72 cells, L453-L535)

| case | base | head | cobalt | Rust rule |
|---|---|---|---|---|
| untagged pretty JSON | id | id | id | id |
| tagged LF / real devnet file / no final newline / compact one-line body | ERR | id | id | id |
| tagged CRLF | ERR | id | ERR | id |
| tagged + extra trailing blank lines | ERR | id | ERR | id |
| trailer hex upper-case / 94 hex / 98 hex | ERR | ERR | ERR | id |
| odd 95 hex / trailing spaces / trailer only / two trailers / `pftmac2:` / non-object body / empty file | ERR | ERR | ERR | ERR |
| tagged, no `node_id` | ERR | None | None | None |

`ERR` in base/head means the doctor's `except Exception: node_id = None` reports `node_id=None` for that file.

## Deviations and limitations

- The "Rust rule" column is a line-cited Python port of `split_mac_trailer` (`lib.rs` L2451-L2458) and `from_hex` /
  `hex_value` (`integrity.rs` L167-L187), with the body parsed as JSON; the Rust code itself is not executed on these
  18 synthetic files. The real file written by the head-built node is included as a case and all four readers agree on it.
- The devnet is a 1-validator `init` data dir; the node was not started, and the doctor runs in a container without
  systemd (`service_state='systemctl_unavailable'`), so `node_not_running` / `validator_service_not_active` appear in
  every report. They are the same at base and head on `v0` (L369) and are not what the PR changes.
- No repository fixture replaced the devnet: the devnet build succeeded (L274).

## Statement on merge / head change

PR #592 was open and not merged, with head `6f52015f25ba401f48a286cf32f5910362614a84`, at the start of the recorded run
(`01` L47-L48), right before posting and right after posting the review (`04` L5-L6, L28-L29). It did not merge or change
head during this review.
