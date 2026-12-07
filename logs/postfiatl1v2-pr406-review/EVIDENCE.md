# postfiatl1v2 PR #406 — catch-up total deadline: base vs head, loopback timing review

Independent Linux review of [postfiatorg/postfiatl1v2 PR #406](https://github.com/postfiatorg/postfiatl1v2/pull/406)
("Give each catch-up request a total deadline"), head `3ae28ce428537b8a38cec9893d6ea3e9bde9f33d`,
merge-base `86ce9f3edb85b6fae2ed946b86ed2cb49807de01`. Prepared by an AI coding agent operated by darkmatter-sudo.

Every number below comes from `01-review-run.log` (one recorded run, `fails=0`, L860). All timing
cases ran in `rust:1.95.0-bookworm` containers with `--network none` against Python-stdlib servers on
127.0.0.1. Throwaway devnet keys and build dirs were deleted at the end (L857-L859).

## Files

| file | what |
|---|---|
| `review-run.sh` | recorded runner: anonymous upstream clone + pin checks, fmt/clippy, builds, unit tests, cases, pinned-head reads, merge-tree, live guard, cleanup |
| `l1v2-cargo.sh` | cargo in a throwaway `rust:1.95.0-bookworm` container (`--rm`, 2 CPUs, 4 GiB, debuginfo 0) |
| `cases.sh` | the loopback timing cases (runs inside a `--network none` container), base then head per case |
| `pr406_servers.py` | stdlib loopback peers: fast / trickle / never-answer / never-read / never-accept, transport and RPC flavours |
| `pr406_probe.rs` | test-only probe added to both scratch trees: times one validator-transport catch-up read |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin (`sha256sum -c`), then of upstream at the PR head: build in an empty target dir and rerun the trickling-peer test |
| `01-review-run.log` | the recorded run (redacted: home directory -> `~`; nothing else changed) |
| `SHA256SUMS` | sha256 of every other file in this folder |

Script sha256 (also printed by the run itself at L2-L6; `fresh-clone.sh` is not used by the run):

```
6fc781f56f46c349aafd76d3c9658859d821e81760d1e1263061cd8a0535f3ea  review-run.sh
fd8e68db110d889e2aa48197d467b80ce5fe67d61643969eb61cffdff17ee9f8  l1v2-cargo.sh
3c7bc9fb93b83d25e3d563c759474c27eb7aa1e373d13b94b698e7a707ba879f  cases.sh
17500a0db4e7b912bcc172e8dfe700b48b6c2a9926fa15affb72e5e57cbe1bc6  pr406_servers.py
c05ef0fc5c7e1cde371518effbdd0d28882163802dd6915e8931b0245b2eedf3  pr406_probe.rs
e04fed263d44aab043af09d114b6713812a3aa64888e8e007b67294bce5cedbd  fresh-clone.sh
```

## Step 1 — builds, fmt, clippy, unit tests

| item | result | log |
|---|---|---|
| pins | PR head = `3ae28ce…`, merge-base(head, origin/main) = `86ce9f3…` | L35-L36 |
| toolchain | rustc 1.95.0, cargo 1.95.0, rustfmt 1.9.0-stable, clippy 0.1.95 | L54-L65 |
| rustfmt `cargo fmt --all -- --check` (head) | exit 0, 0 `Diff in` lines (208 nightly-option warnings from `rustfmt.toml`) | L66-L67 |
| clippy `-p postfiat-node --bin postfiat-node --tests -- -D warnings` (head) | exit 0, 734 s | L88 |
| base tree | `86ce9f3` + head's `quorum_delivery_six_validator_tests.rs` (pure additions) + probe | L92-L101 |
| head build / test build (empty target dir) | exit 0, 471 s / exit 0, 334 s | L123, L141 |
| base build / test build | exit 0, 214 s / exit 0, 210 s | L145, L149 |
| touched-module tests, head (78 module tests + 2 new quorum tests, `--test-threads 1`) | `ok. 80 passed; 0 failed`, exit 0 (expected 0), 24 s | L235-L236 |
| same filters, base | `FAILED. 75 passed; 1 failed`, exit 101 (expected 101); the only failure is the trickling-peer regression | L319-L321 |
| trickling-peer regression alone, head | `ok. 1 passed`, 1.06 s, exit 0 (expected 0) | L326-L327 |
| trickling-peer regression alone, base | `FAILED`, panics with the PR's own assertion "an answer completed after the deadline was taken", 3.12 s, exit 101 (expected 101) | L331-L337 |

(The base filter run has 76 tests, not 80: `request_deadline_tests::{a_slowly_draining_peer_cannot_stretch_a_write_past_its_deadline, a_stalled_resolver_cannot_pile_up_lookup_threads, stalled_addresses_share_one_dial_deadline}` and `rpc_catch_up_window_tests::a_reply_that_runs_out_of_time_is_asked_for_again_in_smaller_parts` are new at head.)

## Step 2 — loopback timing cases (`SUMMARY checks=32 mismatches=0`, L576)

Expected outcomes are asserted by `cases.sh` (`grade()`): `ok-fast` = answer in < 1000 ms;
`late-ok` = answer only after >= 1800 ms (the read was NOT cut off); `err-fast` = error in < 1000 ms;
`err0` = error naming the 0 timeout (EINVAL); `err-slow` = error only after >= 60 s; `hung` = still
running when `timeout 15` killed it. `T*` = validator-transport catch-up read (probe, `timeout_ms`
per case header); `R*` = the direct `postfiat-node rpc-catch-up --source-host 127.0.0.1` path
(`transport_source` = None). Trickle servers send a valid answer padded with one space every
20-50 ms for 3-5 s, so a per-read inactivity timeout never fires but a total deadline must.

| case | path | rev | expected | got | elapsed ms | verdict | log line |
|---|---|---|---|---|---|---|---|
| T1-fast | transport | base | ok-fast | ok | 48 | ok | L352 |
| T1-fast | transport | head | ok-fast | ok | 169 | ok | L358 |
| T2-trickle-3s | transport | base | late-ok | ok | 3064 | ok | L366 |
| T2-trickle-3s | transport | head | err-fast | err | 495 | ok | L373 |
| T3-trickle-5s | transport | base | late-ok | ok | 5068 | ok | L381 |
| T3-trickle-5s | transport | head | err-fast | err | 503 | ok | L386 |
| T4-never-answer | transport | base | err-fast | err | 243 | ok | L392 |
| T4-never-answer | transport | head | err-fast | err | 191 | ok | L397 |
| T5-never-read | transport | base | err-fast | err | 227 | ok | L403 |
| T5-never-read | transport | head | err-fast | err | 212 | ok | L408 |
| T6-timeout-0 | transport | base | err0 | err | 48 | ok | L439 |
| T6-timeout-0 | transport | head | err-fast | err | 61 | ok | L443 |
| T7-never-accept | transport | base | err-fast | err | 264 | ok | L448 |
| T7-never-accept | transport | head | err-fast | err | 201 | ok | L452 |
| R1-fast-real | direct rpc-catch-up | base | ok-fast | ok | 149 | ok | L458 |
| R1-fast-real | direct rpc-catch-up | head | ok-fast | ok | 122 | ok | L462 |
| R2-fast-proxy | direct rpc-catch-up | base | ok-fast | ok | 106 | ok | L471 |
| R2-fast-proxy | direct rpc-catch-up | head | ok-fast | ok | 144 | ok | L479 |
| R3-trickle-3s | direct rpc-catch-up | base | late-ok | ok | 3175 | ok | L489 |
| R3-trickle-3s | direct rpc-catch-up | head | late-ok | ok | 3260 | ok | L498 |
| R4-trickle-5s | direct rpc-catch-up | base | late-ok | ok | 5263 | ok | L508 |
| R4-trickle-5s | direct rpc-catch-up | head | late-ok | ok | 5587 | ok | L517 |
| R5-never-answer | direct rpc-catch-up | base | err-fast | err | 271 | ok | L524 |
| R5-never-answer | direct rpc-catch-up | head | err-fast | err | 260 | ok | L530 |
| R6-never-read | direct rpc-catch-up | base | err-fast | err | 238 | ok | L537 |
| R6-never-read | direct rpc-catch-up | head | err-fast | err | 255 | ok | L543 |
| R7-timeout-0 | direct rpc-catch-up | base | err0 | err | 49 | ok | L548 |
| R7-timeout-0 | direct rpc-catch-up | head | err0 | err | 35 | ok | L552 |
| R8-never-accept | direct rpc-catch-up | base | hung | hung | 15013 | ok | L558 |
| R8-never-accept | direct rpc-catch-up | head | hung | hung | 15014 | ok | L563 |
| R9-never-accept-full | direct rpc-catch-up | base | err-slow | err | 129988 | ok | L569 |
| R9-never-accept-full | direct rpc-catch-up | head | err-slow | err | 130848 | ok | L574 |

What the cases show:

- **Validator-transport path: the PR works.** With a 500 ms timeout, a trickling peer holds the base
  read for the whole trickle (T2 3064 ms, T3 5068 ms: answer accepted late), while head ends it at
  the deadline with `catch_up_deadline_passed` (T2 495 ms, T3 503 ms; L360-L387). Fast controls answer
  at both revisions (T1). Never-answer / never-read / never-accept fail fast at both (T4, T5, T7).
- **`timeout_ms=0` on the transport path:** base fails with EINVAL
  (`cannot set a 0 duration timeout`, L438-L440); head returns `catch_up_deadline_passed before 127.0.0.1:27702`
  without EINVAL (L442-L444).
- **Direct `rpc-catch-up` path: unchanged by the PR.** With `--timeout-ms 500`, the trickling RPC
  proxy still holds head's read for the whole trickle and the answer is accepted (R3 3260 ms, R4
  5587 ms; base 3175 / 5263 ms). `--timeout-ms 0` still fails with EINVAL at head
  (`transport set read timeout failed: cannot set a 0 duration timeout`, L553). Against a full
  accept queue head behaves like base: still running after 15 s (R8, killed by `timeout`) and,
  left alone, failing only after ~130 s with the kernel's `Connection timed out (os error 110)`
  (R9 130848 ms) — there is no connect timeout. Fast controls (real `rpc-serve`, fast proxy) answer
  at both revisions (R1, R2).

## Step 3 — pinned-head reads and conflict (L579-L725)

| finding at `3ae28ce` | file:line | log |
|---|---|---|
| Direct path (`transport_source` None) still uses `TcpStream::connect` with no connect/DNS timeout, `set_stream_timeout(&stream, options.timeout_ms)` and per-read `read_transport_line` — no total deadline | `crates/node/src/rpc_cli.rs:5783`, `:5790`, `:5792` (fn `rpc_catch_up_call` L5769-L5807) | L580-L619, L696-L698 |
| `set_stream_timeout` passes `Duration::from_millis(timeout_ms)` straight to `set_read_timeout(Some(..))` / `set_write_timeout`, which is EINVAL for 0 | `crates/node/src/transport_protocol.rs:784-790` | L650-L662 |
| The new deadline-shrinking branch matches `CATCH_UP_DEADLINE_PASSED`, but only `validator_catch_up.rs` produces that string (L391, L465, L482, L523-L524); `rpc_cli.rs` only matches it (L5625; L6871 and L6894 are in a test module, via `super::`); the direct path never produces it, so the branch is unreachable for `rpc-catch-up` without a transport source | `crates/node/src/rpc_cli.rs:5622-5630`; producers in `crates/node/src/validator_catch_up.rs` | L620-L649, L682-L693 |
| → goodalexander's blocking item (2026-12-01, on `34e4de0fe` and `7e4822290`) is **still open** at head | | |
| Minor item still open: `request_deadline_tests` uses `std::os::fd::AsRawFd` + `libc::listen(.., 0)` with only `#[cfg(test)]` (no `target_os = "linux"` gate) | `crates/node/src/validator_catch_up.rs:1755-1772` | L663-L681 |
| `git merge-tree origin/main 3ae28ce`: **CONFLICT (content) in `crates/node/src/validator_catch_up.rs`**; origin/main = `3e0eeaffd1edcbb87d14749c0d1d11904a9c031c`, 42 commits past the merge-base | | L37, L704-L713 |
| Main just before PR #492's merge (`ed1ec35^1`) merges cleanly; `ed1ec35` (#492, "Apply validator transport limits per connection, frame and request") introduces the conflict: #492 rewrote `exchange_on` / the cached-stream reuse / the dial in the same hunks (`timeout_ms` + `stop` flag vs this PR's `deadline: Instant`) | | L714-L725; conflict hunks from L733 |

## Steps 4-5

- Step 4: one COMMENT review on PR #406 (AI disclosure, no approval / change request, no push to the
  PR). Its URL and the anonymous `api.github.com/.../reviews/<id>` twin are in the Task Node submission
  (the review cites this folder at a pinned commit, so it is posted after that commit).
- Step 5: `fresh-clone.sh <this folder's commit>` is recorded as `02-fresh-clone.log` in the next commit
  (it clones the PR head anonymously, builds in an empty target dir and reruns the trickling-peer test).

## Live hosts and network

The live validator and sentry nodes were only read: `docker inspect` StartedAt/RestartCount and
`pft-integrity verify` before (L13-L28) and after (L837-L856), unchanged (`CHECK ok`, L855-L856); no
`docker exec`, stop, restart or config change. Network use outside loopback: the anonymous `git clone` /
`fetch` of the public GitHub repo (L31-L34) and ssh to the own sentry for the read-only checks above.
No traffic to any other host, no push to the PR branch.

## History

Local recorded runs 01 (fails=2: a toolchain print that ran `cargo fmt/clippy --version` in the stock image
without those components, and R3 with a 200 ms timeout and 20 ms gaps cut short at 809 ms under CPU
throttling) and 02 (stopped at step 2 for the same toolchain print) were superseded and not published;
fixes `65aac9ba1bc0ac43a83b346be9848dbd96167626` (trickle cases at 500 ms) and
`445fa8a2fab18dae6d197d198b2547d07a4a198c` (versions from the mounted toolchain). `01-review-run.log` here
is local run 03.
