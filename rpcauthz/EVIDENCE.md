# rpcauthz evidence (task_b4d74059857f59a2315f213a36c1b398)

Validator = the host running the validator node; sentry = the second host (`ssh relay`). Both run postfiatd 1.0.9
testnet in Docker. Addresses, host names and the user name are redacted in every log.

## Logs

| Log | What ran | Result |
|---|---|---|
| `logs/task_b4d7-01-before.log` | `RUN=01 LABEL=before NC=1 drill/check-run.sh` at 98c8f2b | validator exit 0 (L46), sentry exit 1, 10 findings (L79-89), negative control FLAGGED (L114-127), fails=0 (L140) |
| `logs/task_b4d7-03-fix.log` | `RUN=03 drill/fix-run.sh` at d99db83 | sentry re-created on `pft-sentry-net` under silence + window (L60-96), egress re-bound (L97-146), integrity accepted (L156-177), audits PASS (L178-188), drain clean (L209-210), silence expired (L214), [MAINT] only on the throwaway topic (L219), operator topics 0 messages (L222); fails=1 (L227) = the AFTER sub-step (L148-154), see below |
| `logs/task_b4d7-04-after.log` | `RUN=04 LABEL=after NC=0 drill/check-run.sh` at d99db83 | validator exit 0 (L46), sentry exit 0 (L79), fails=0 (L87) |
| `logs/task_b4d7-05-valwatch.log` | `drill/valwatch-reresolve.sh` at fb856cc | valwatch endpoint = new network address (L3-7), restart 13:58:20Z (L10), reconnects back to 0 (L52), no Valwatch alert (L106), fails=0 (L107) |

Found -> fixed during the run, both closed before this commit:
- Run 03 step 3 refused with `dirty tree - stopping` (03 L151-154) because an uncommitted helper file was in the work
  tree while the run was going. The sentry fix itself had already passed (03 L85-96). The AFTER matrices were re-run as
  log 04 on the same HEAD d99db83 with a clean tree: fails=0.
- `pft-valwatch@postfiatd-sentry` resolves the container's bridge address once at start, so after the re-create it
  kept dialling the old default-bridge address (reconnects 28 at 13:43Z, 05 L23). Restarted at 13:58:20Z (05 L10);
  reconnects back to 0 by 14:15Z (05 L52), `up` 1 (05 L97-99). README "Fix for a `default_bridge` finding" now
  lists this restart. The alert stayed pending under the run's silence and never reached the operator.

## Finding (fixed)

BEFORE (01 L79-88): on the sentry, the node container sat on Docker's default `bridge`, so any other container started
without `--network` could reach RPC 5005/http and WS 6005/wss. `server_info` answered (`allowed`); every admin
method was already refused (`denied`). Fix: `fix-sentry-network.sh apply` re-created the container on its own
user-defined bridge `pft-sentry-net` with every other option unchanged (25-field run signature equal, 03 L85).
AFTER (04 L79): sentry 60 probes, 0 findings; validator unchanged at 0 findings (04 L46).

## Card clauses

| Clause | Where |
|---|---|
| read-only checker, `--json`, cfg port discovery | `pft_rpcauthz.py` L28 (allowlist), L173 `parse_cfg`, L216 `evaluate`; `pft-rpcauthz.sh` L75 `--json`; 04 L50 JSON summary |
| expected-policy YAML | `policy/expected.yaml` L10-17 |
| four vantages | `policy/expected.yaml` L10-13; 04 L50 `["default_bridge","host_loopback","node_net","other_host"]` |
| only the five methods | `pft_rpcauthz.py` L28, L43-44; test `test_allowlist_is_exactly_the_card_methods` |
| exit 0 / 1 / 2 | `pft_rpcauthz.py` L304-306; `pft-rpcauthz.sh` L36; test `test_cli_exit_codes`; 01 L89 (exit 1), 04 L46/L79 (exit 0) |
| shellcheck + pytest, recorded responses | `tests/run-tests.sh`, `tests/fixtures/responses.json`; 76 passed (03 L11-13, 04 L14-19) |
| mutating methods cannot be called | `tests/test_rpcauthz.py` `test_mutating_methods_refused_before_io`, `test_log_level_with_argument_refused`, `test_cli_refuses_mutating_method_with_no_output` |
| planted admin=0.0.0.0 negative control | `negative-control.sh`, `tests/fixtures/planted-open-admin.cfg`; 01 L114-129 FLAGGED; fresh-clone log |
| BEFORE both hosts | 01 L46 (validator), L79-89 (sentry) |
| fix, restart only under a silence, back to full | 03 L60-61 silence, L63-69 window, L80 `server_state=full after 50s`, L94 both full, L96 validator not restarted |
| integrity rebaseline | 03 L156-177 (WARN/FAIL items shown, accept, PASS both) |
| AFTER zero findings both hosts | 04 L46, L79, L86 |
| fresh public clone | `drill/fresh-clone.sh`; log committed in the next commit |
