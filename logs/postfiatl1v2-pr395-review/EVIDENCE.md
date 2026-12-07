# postfiatl1v2 PR #395 — `upgrade --help` / `top --help`: base vs a98959f vs head, 29 argv cases

Independent Linux review of [postfiatorg/postfiatl1v2 PR #395](https://github.com/postfiatorg/postfiatl1v2/pull/395)
(bradsbots, fixes #392), head `67526f72320671c82bd6a344dffedfbf1a2f312e` against base
`30346158bc371fa807b5c5d1221277f37e69f9de` (merge-base with head `c7ace243e52566f3f55dbd0859112a6c72a97e68`),
focused on the `help_requested` scanner and the two tests added in `67526f7`. Finding 2 of the earlier
review (dash-leading values) is out of scope as agreed in the PR thread and is not re-reported.
Prepared by an AI coding agent operated by darkmatter-sudo.

Every number below comes from `01-review-run.log` (one recorded run, `fails=0` at L593). Builds ran in
throwaway `rust:1.95.0-bookworm` containers with an empty target dir per tree; every test binary and every
`postfiat-node` run (argv cases) ran in a container with `--network none`. The PR branch was only read,
never pushed to. Target dirs and scratch were deleted at the end (L592).
L594 (`exit=` with an empty value) is a trailer appended by the launcher wrapper, not by `review-run.sh`;
its value was lost because systemd-run expanded `${PIPESTATUS[0]}` before bash ran. The runner's own result is L593.

## Files

| file | what |
|---|---|
| `review-run.sh` | recorded runner: anonymous upstream clone + pin checks, toolchain, fmt/clippy, scratch trees, three builds, tests, argv cases, pinned-head reads, live guard, cleanup |
| `l1v2-cargo.sh` | cargo in a throwaway `rust:1.95.0-bookworm` container (`--rm`, 2 CPUs, 4 GiB, debuginfo 0) |
| `cases.sh` | the 29 argv cases; runs inside a `--network none` container, per-case temp tree for every path flag, loopback listener for `top` |
| `expected.tsv` | expected result per case and revision, written 2026-12-07T12:41:21Z before the first run (printed at L242-L301) |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin (`sha256sum -c`), then of upstream at the PR head: build in an empty target dir, rerun the 5 tests and the head column of the cases |
| `01-review-run.log` | the recorded run (redacted: home directory -> `~`; nothing else changed) |
| `SHA256SUMS` | sha256 of every other file in this folder |

Script sha256 (also printed by the run itself at L2-L5; `fresh-clone.sh` is not used by the run):

```
b5578ecf14e7f498cb3510f292103b0858bc22d68c2136a4bf6784459ac303f3  review-run.sh
fd8e68db110d889e2aa48197d467b80ce5fe67d61643969eb61cffdff17ee9f8  l1v2-cargo.sh
a83c26f42749398ae19133cf46e6eec38c54b7b0e0e62fa4dd5d550e615522e2  cases.sh
c787ce0111bf6582c4025514292ec997a3a007ca3684bc1d5586e26457d85f60  expected.tsv
```

## Card step -> log lines (`01-review-run.log`)

| step | result | lines |
|---|---|---|
| 1 live before | validator `postfiatd` id `c28f9e6a…` started `2026-12-03T00:10:46.403186101Z` restarts 0; sentry `postfiatd-sentry` id `9a27e9fa…` started `2026-12-02T23:55:50.164145377Z` restarts 0 (read-only `docker inspect`) | L13-L15 |
| 1 pins | PR head = `67526f7…`; base `3034615…` on origin/main; commits `a98959f`, `67526f7`; diff 3 files +450 | L20-L31 |
| 1 toolchain | rustc 1.95.0, cargo 1.95.0, rustfmt 1.9.0-stable, clippy 0.1.95 | L36-L47 |
| 1 builds | head 490 s, base 500 s, a98959f 455 s (empty target dir each); head bin unit tests 199 s; `postfiat-node` sha256 per tree | L95-L171 |
| 2 `cargo fmt --all -- --check` (head) | exit 0, 0 `Diff in` (208 nightly-option warnings from `rustfmt.toml`) | L48-L50 |
| 2 `cargo clippy -j 1 --locked -p postfiat-node --all-targets -- -D warnings` (head) | exit 0, 772 s | L51-L72 |
| 2 copied test file | head's `upgrade_top_help.rs` into base (absent there: numstat 299/0, `A`) and a98959f (119/0, `M`); blob `f88c6c9ec3ae8af0abaa3fa0cc437f28460c2888` in head, base copy and first copy; head tree unchanged | L78-L93 |
| 2 red on base | `FAILED. 1 passed; 4 failed`, exit 101: the four help tests fail, `help_as_a_flag_value_is_a_value_not_a_help_request` passes | L174-L202, L228-L229 |
| 2 a98959f | `FAILED. 4 passed; 1 failed`: only the help-as-a-value guard fails (`upgrade --data-dir help` printed usage) | L214-L227, L230 |
| 2 green on head | `ok. 5 passed; 0 failed`, exit 0 | L204-L212, L231 |
| 2 PR's bin unit-test filter `upgrade top help usage` (head) | `ok. 3 passed; 0 failed; 319 filtered out` | L233-L240 |
| 3 argv cases | 29 per revision vs pre-written `expected.tsv`: base 0 mismatches, head 0 mismatches | L242-L483 |
| 3 pinned-head reads | `UPGRADE_VALUE_FLAGS`, `help_requested`, `upgrade_argument_error`, removed-flag loop, `top` dispatch | L485-L585 |
| 5 live after | both containers' Id / StartedAt / RestartCount identical to L14-L15 | L587-L591 |

(Step 4, the review on GitHub, and step 5's fresh clone are recorded outside this run: the review URL in
the task evidence, the fresh clone in `02-fresh-clone.log`.)

## argv cases

`usage` = the `<cmd> [OPTIONS]` usage line printed (1/0); `mode` = upgrade report `[apply]`/`[check]`
(human) or `check_only` (JSON); `files` = entries created in the case's temp tree; `conns` = connections a
loopback listener accepted (`top` cases, `--rpc-port` pointed at it).

| id | argv (`…` = per-case temp-tree flags) | base exit / usage / mode / files / conns | head exit / usage / mode / files / conns | log line base, head |
|---|---|---|---|---|
| U01 | `upgrade --help …` | 3 / 0 / apply / 2 / - | 0 / 1 / - / 0 / - | L307, L398 |
| U02 | `upgrade -h …` | 3 / 0 / apply / 2 / - | 0 / 1 / - / 0 / - | L310, L401 |
| U03 | `upgrade help …` | 3 / 0 / apply / 2 / - | 0 / 1 / - / 0 / - | L313, L404 |
| U04 | `upgrade --check --help …` | 3 / 0 / check / 0 / - | 0 / 1 / - / 0 / - | L316, L407 |
| U05 | `upgrade --json --help …` | 3 / 0 / apply / 2 / - | 0 / 1 / - / 0 / - | L319, L410 |
| U06 | `upgrade --help --chek …` | 3 / 0 / apply / 2 / - | 0 / 1 / - / 0 / - | L322, L413 |
| U07 | `upgrade -- --help …` | 3 / 0 / apply / 2 / - | 0 / 1 / - / 0 / - | L325, L416 |
| U08 | `upgrade --check --manifest-file help …` | 3 / 0 / check / 0 / - | 3 / 0 / check / 0 / - | L328, L419 |
| U09 | `upgrade --check --exclude-path help …` | 3 / 0 / check / 0 / - | 3 / 0 / check / 0 / - | L331, L422 |
| U10 | `upgrade --rotate-keyset help …` | 3 / 0 / - / 0 / - | 3 / 0 / - / 0 / - | L334, L425 |
| U11 | `upgrade --now-unix help …` | 2 / 0 / - / 0 / - | 0 / 1 / - / 0 / - | L337, L428 |
| U12 | `upgrade --chek …` | 3 / 0 / apply / 2 / - | 2 / 0 / - / 0 / - | L340, L431 |
| U13 | `upgrade apply …` | 3 / 0 / apply / 2 / - | 2 / 0 / - / 0 / - | L343, L434 |
| U14 | `upgrade --help=1 …` | 3 / 0 / apply / 2 / - | 2 / 0 / - / 0 / - | L346, L437 |
| U15 | `upgrade HELP …` | 3 / 0 / apply / 2 / - | 2 / 0 / - / 0 / - | L349, L440 |
| U16 | `upgrade '' …` | 3 / 0 / apply / 2 / - | 2 / 0 / - / 0 / - | L352, L443 |
| U17 | `upgrade … --backup-dir` | 3 / 0 / apply / 2 / - | 2 / 0 / - / 0 / - | L355, L446 |
| U18 | `upgrade … --check --data-dir=/nonexistent` | 3 / 0 / check / 0 / - | 2 / 0 / - / 0 / - | L358, L449 |
| U19 | `upgrade --check …` | 3 / 0 / check / 0 / - | 3 / 0 / check / 0 / - | L361, L452 |
| U20 | `upgrade --now-unix 5 …` | 2 / 0 / - / 0 / - | 2 / 0 / - / 0 / - | L364, L455 |
| U21 | `upgrade --check --json …` | 3 / 0 / check / 0 / - | 3 / 0 / check / 0 / - | L367, L458 |
| T01 | `top --help …` | 1 / 0 / - / 0 / 1 | 0 / 1 / - / 0 / 0 | L370, L461 |
| T02 | `top -h …` | 1 / 0 / - / 0 / 1 | 0 / 1 / - / 0 / 0 | L373, L464 |
| T03 | `top help …` | 1 / 0 / - / 0 / 1 | 0 / 1 / - / 0 / 0 | L376, L467 |
| T04 | `top --once --json --help …` | 1 / 0 / - / 0 / 1 | 0 / 1 / - / 0 / 0 | L379, L470 |
| T05 | `top --once --data-dir help …` | 1 / 0 / - / 0 / 1 | 1 / 0 / - / 0 / 1 | L382, L473 |
| T06 | `top --once --uptime-feed-file help …` | 1 / 0 / - / 0 / 1 | 1 / 0 / - / 0 / 1 | L385, L476 |
| T07 | `top --once --help=1 …` | 1 / 0 / - / 0 / 1 | 1 / 0 / - / 0 / 1 | L388, L479 |
| T08 | `top --once …` | 1 / 0 / - / 0 / 1 | 1 / 0 / - / 0 / 1 | L391, L482 |

29 cases x 2 revisions, all `-> ok` against the pre-written `expected.tsv` (SUMMARY base L392, head L483: mismatches=0).

Base `upgrade --help` reaches apply mode: `[apply]` and `created: ./backups ./backups/upgrade.lock` (U01-U03,
U05-U07, e.g. L305-L307). At head the same argv print usage, exit 0 and create nothing (L396-L416).

## Findings (both optional, low)

1. **`upgrade --now-unix help` prints usage (U11).** `--now-unix` is not in `UPGRADE_VALUE_FLAGS`
   (head `cli_dispatch.rs:839-857`, L487-L506), so `help_requested` (`:943-953`, L518-L528) sees `help` as a
   help request; it runs at `:978` (L553), before the removed-flag loop at `:1021-1025` (L561-L565). Base refuses
   with `--now-unix is not an option of upgrade`, exit 2 (L337); head prints usage, exit 0 (L428). Nothing runs
   either way. Repro: `postfiat-node upgrade --now-unix help; echo exit=$?`.
2. **`--json --help` prints plain-text usage** (U05 L410, T04 L470), exit 0. Reasonable for help; a caller that
   always passes `--json` gets non-JSON on exit 0. A sentence in the usage text or spec would settle it.

`top` still ignores unknown arguments (T07 `--once --help=1` connects at both revisions, L388/L479), as the PR body says.
