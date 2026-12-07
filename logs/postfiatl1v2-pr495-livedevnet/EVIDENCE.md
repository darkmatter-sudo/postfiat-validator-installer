# postfiatl1v2 PR #495 — base vs head chain_watch.py on a live throwaway devnet

Independent Linux review of [postfiatorg/postfiatl1v2 PR #495](https://github.com/postfiatorg/postfiatl1v2/pull/495)
("chain-watch: alert a new problem kind inside the cooldown of an older one", fixes #494),
head `d368b7f3c8ea16f635fd1f5a49faec7ed9dd6921`, base `bcf8c08f92b8741138270a51a19ac7df96d31ba0`.
Prepared by an AI coding agent operated by darkmatter-sudo.

Both versions of `ops/chain-watch/chain_watch.py` were driven with `--rpc-endpoints` against real
TCP JSON-RPC `status` answers from `postfiat-node rpc-serve` on a throwaway 2-validator devnet,
each on its own state file, back to back on every check.

## Files

| file | what |
|---|---|
| `review-run.sh` | recorded runner: anonymous upstream clone + pins, unit tests, base build, scenario, live guard, cleanup |
| `l1v2-cargo.sh` | cargo in a throwaway `rust:1.95.0-bookworm` container (`--rm`, 2 CPUs, 4 GiB) |
| `scenario.sh` | in-container devnet + checks (`--network none`, loopback only, temporary keys) |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin, `sha256sum -c SHA256SUMS`, headline lines |
| `01-review-run.log` | the recorded run (redacted: home directory -> `~`; nothing else changed) |
| `SHA256SUMS` | sha256 of every other file in this folder (incl. `EVIDENCE.md`) |

## Environment (01-review-run.log)

- Host Ubuntu 22.04.5 LTS, kernel 5.15.0-204-generic x86_64 (L5-L10).
- Containers `rust:1.95.0-bookworm`: Python 3.11.2 (L43-L45), rustc 1.95.0, cargo 1.95.0 (L121-L124).
- `postfiat-node` built at the base in an empty target dir: `cargo build exit=0 build_seconds=516`,
  binary sha256 `e9be35f2f1944a84c85bce6d0907b9f209ba384827bf3d9ba40b2aba2645cf39` (L118, L145-L146).
- chain_watch arguments, identical for both versions (L160-L161):
  `--heartbeat-seconds 30 --stall-heartbeats 2 --bad-checks 2 --repeat-alert-seconds 3600 --json`
  (stall threshold 60 s; devnet blocks arrive every ~8 s). No notifier: an alert is exit code 1.

## Unit tests (step 1)

| run | cases | result | exit | lines |
|---|---|---|---|---|
| base `test_chain_watch.py` on base code | 17 | OK | 0 (expected 0) | L46-L67 |
| head `test_chain_watch.py` on head code | 19 | OK | 0 (expected 0) | L68-L91 |
| head tests on base code (control) | 19 | FAILED (failures=1): only `test_17_new_problem_inside_cooldown_alerts` | 1 (expected 1) | L92-L116 |

## Live devnet scenario (steps 2-3)

`SCENARIO checks=50 mismatches=0` (L351). Every row is one check: both versions, the expected exit
codes, the observed ones and the log lines that hold the full JSON report (`msg`) and state file
(`state`) of that check.

| scenario | check | wall (UTC) | expected base / head | base exit | head exit | log lines base / head |
|---|---|---|---|---|---|---|
| nofault | c1 | 00:22:10 | 0 / 0 | 0 | 0 | L164 / L167 |
| nofault | c2 | 00:22:28 | 0 / 0 | 0 | 0 | L171 / L174 |
| nofault | c3 | 00:22:48 | 0 / 0 | 0 | 0 | L178 / L181 |
| nofault | c4 | 00:23:03 | 0 / 0 | 0 | 0 | L185 / L188 |
| nofault | c5 | 00:23:20 | 0 / 0 | 0 | 0 | L192 / L195 |
| nofault | c6 | 00:23:35 | 0 / 0 | 0 | 0 | L199 / L202 |
| nofault | c7 | 00:23:57 | 0 / 0 | 0 | 0 | L206 / L209 |
| nofault | c8 | 00:24:12 | 0 / 0 | 0 | 0 | L213 / L216 |
| outage | b1-healthy | 00:24:13 | 0 / 0 | 0 | 0 | L221 / L224 |
| outage | b2-down-1 | 00:24:13 | 0 / 0 | 0 | 0 | L228 / L231 |
| outage | b3-down-2 | 00:24:19 | 1 / 1 | 1 | 1 | L234 / L237 |
| outage | b4-pre-1 | 00:24:29 | 0 / 0 | 0 | 0 | L241 / L244 |
| outage | b4-pre-2 | 00:24:40 | 0 / 0 | 0 | 0 | L247 / L250 |
| outage | b4-pre-3 | 00:24:50 | 0 / 0 | 0 | 0 | L253 / L256 |
| outage | b4-stall-due | 00:25:16 | 0 / 1 | 0 | 1 | L260 / L263 |
| outage | c1-repeat | 00:25:27 | 0 / 0 | 0 | 0 | L267 / L270 |
| outage | c2-repeat | 00:25:37 | 0 / 0 | 0 | 0 | L273 / L276 |
| outage | c3-repeat | 00:25:47 | 0 / 0 | 0 | 0 | L279 / L282 |
| outage | d1-recovered | 00:25:55 | 0 / 0 | 0 | 0 | L291 / L294 |
| outage | e1-down-1 | 00:25:55 | 0 / 0 | 0 | 0 | L300 / L303 |
| outage | e2-down-2 | 00:26:01 | 1 / 1 | 1 | 1 | L306 / L309 |
| outage | e3-recovered | 00:26:12 | 0 / 0 | 0 | 0 | L315 / L318 |
| mixed1 | f1-lag | 00:26:24 | 0 / 0 | 0 | 0 | L324 / L327 |
| mixed1 | f2-down-1 | 00:26:24 | 1 / 1 | 1 | 1 | L332 / L335 |
| mixed1 | f3-recovered | 00:26:43 | 0 / 0 | 0 | 0 | L341 / L344 |

- **A. no-fault control** (L162-L218): 8 healthy checks, each taken when both data dirs report the same height; both versions exit 0 every time.
- **B. stopped RPC, then frozen height** (L219-L265): `rpc-serve` of validator-1 stopped (L227); both alert on the 2nd
  not-answering check (L234/L237); both `transport-validator-node` processes SIGSTOPped at height 14 (L240), validator-0's
  `rpc-serve` keeps answering. At a tracked-height age of 63 s / 62 s (L259) **head alerts the new stall inside the
  3600 s cooldown** (L263, `alerted_kinds: ["not-answering", "stall"]` L265); **base stays silent** (L260, exit 0
  with `no new block for 63.2s` in its message, L261).
- **C. repeat suppression** (L266-L285): three more checks with both problems and the height still 14: both exit 0.
- **D. recovery** (L286-L296): validators SIGCONT, rpc restarted, both at height 15: both `ok ... (recovered)`, head
  state `alerted_kinds: []`.
- **E. fresh outage** (L297-L320): after recovery the cooldown is gone: both exit 0 then 1, then recover.
- **F. mixed kinds** (L321-L346): see observation 1.

## Findings

No defect found in the change. Head fixes #494 on a real devnet and keeps repeat suppression,
recovery, fresh-outage alerting and the no-fault behaviour of base.

Non-blocking observations (both pre-existing; base and head behave the same):

1. `bad_checks` counts consecutive checks with *any* problem, so one check with a 1-block-lag
   "validators disagree" followed by ONE "not answering" check alerts (scenario F: L324-L335,
   head state `kind_checks: {"not-answering": 1}` with `bad_checks: 2`, L337). The per-kind
   `kind_checks` this PR adds could also gate `should_alert` for the first alert.
2. Two healthy validators one block apart are reported as "validators disagree" (seen at L324/L327).
   `--bad-checks 2` absorbs a single such check, but with ~8 s blocks it is not rare.

## Live-host safety and cleanup (steps 4-5)

- The live validator and sentry were only read: `docker inspect` and `pft-integrity verify` before (L11-L27) and
  after (L354-L370), `RESULT: PASS` on both hosts each time; StartedAt/RestartCount unchanged
  (L371-L372). No exec, stop, restart or config change; no real notification was sent.
- Devnet in `--network none` containers bound to 127.0.0.1; keys created in a temporary dir and never published.
- Cleanup: the Rust target dir and the scratch dir (devnet keys) removed (L374-L375). Run end `fails=0` (L376).

## Reproduce

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer.git && cd postfiat-validator-installer
bash logs/postfiatl1v2-pr495-livedevnet/review-run.sh | tee my-run.log      # needs Docker; ~20 min
bash logs/postfiatl1v2-pr495-livedevnet/fresh-clone.sh <commit>             # checks SHA256SUMS at a pin
```
