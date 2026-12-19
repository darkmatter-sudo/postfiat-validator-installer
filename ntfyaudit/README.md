# ntfyaudit: find and redact sensitive text in outbound ntfy payloads

Every push that leaves the validator or the sentry goes through one of two transports: `quiet-alerts/pft-push.sh`
(script pages, the daily digest) and `alerts/ntfy_bridge.py` (Alertmanager pages). ntfyaudit lists every sender that
feeds them, captures what each would send without sending it, classifies the text, and puts one shared redactor in
front of both transports so a public address, a host or login name, a home path, a vulnerable version, a container
id or a token cannot reach a phone notification (or ntfy.sh, which is public by topic name).

## Files

| File | What |
|---|---|
| `inventory_ntfyaudit.py` | every transport, `pft-push` wrapper, call (mode, key, TITLE/MESSAGE expressions) and other reference at file:line |
| `redact_ntfyaudit.py` | the classes, `detect()` / `redact()`, and a stdin filter (`--field NAME`) for pft-push; stdlib only |
| `classify_ntfyaudit.py` | captured payloads (JSONL) -> JSON `{status, counts, findings, errors}`; exit 0 clean, 1 findings, 2 error |
| `render_rules_ntfyaudit.py` | the bridge payload of every loaded alert rule, rendered with the live label values (read-only Prometheus queries) |
| `capture_push_ntfyaudit.py` | a `PFT_PUSH_BIN` shim: records each call a script pusher makes, sends nothing |
| `capture_pushers_ntfyaudit.sh` | drives every installed script pusher on this host into its send paths through the shim (scratch state, live state only read) |
| `context_ntfyaudit.sh` | this host's names, login users and ntfy topics/tokens as JSON (private), and `--merge` for both hosts |
| `install.sh` | installs the redactor and the secret-free context |
| `drill/capture-run.sh` | recorded two-host capture + classification (`before` / `after`), counts only in public |
| `drill/redgreen.py` | every class through the real pft-push and bridge at the base commit and the fix |
| `drill/deploy-run.sh` | gated deploy to both hosts through the normal install paths |
| `drill/fresh-clone.sh` | every offline check from a fresh anonymous clone |

## Classes

`ipv4-public`, `ipv6-public` (documentation ranges count as public so tests never need a real address),
`hostname` and `username` (from the context: both hosts' names, login accounts uid >= 1000 with a login shell),
`home-path` (`/home/...`, `/root/...`), `version-advisory` (a package or kernel version within 60 characters of a
CVE-/USN- id), `container-id` (64 lowercase hex), `token` (`tk_...`, `Bearer X`, `KEY=VALUE` for token/secret/
password/seed/key names, XRPL family seeds, and the senders' own ntfy topics and tokens). A match becomes
`<redacted:CLASS>`; the rest of the line is kept, so `[FIRING] <alertname>`, the role, the severity-derived priority
and the summary words an operator acts on survive.

## Central redaction (fail closed)

- `pft-push` 1.2.0 `send()` passes TITLE and MESSAGE through the redactor right before the POST (and in its
  `NTFY_OUTBOX` drill mode), with the call's own `NTFY_TOPIC`/`NTFY_TOKEN` as extra secrets. If the redactor is
  missing or fails, the field is sent as `[<field> withheld: redactor unavailable]`, never raw; priority and the
  page/hold/resolve logic are unchanged, so the page itself still arrives.
- `ntfy_bridge.py` `scrub()`s title and body right before the POST, with its own `NTFY_URL` and topic as secrets,
  and fails closed the same way. `alerts/run-stack.sh` mounts the redactor and `/etc/pft-ntfyaudit/context.json`.
- The digest is covered by both: `pft-push digest` spools, `pft-digest` sends through `pft-push deliver`.

## Install / uninstall

```bash
# context: both hosts' names and login users (the secrets list is dropped by install.sh)
sudo ntfyaudit/context_ntfyaudit.sh > ctx-validator.json   # on each host (keep 0600: it holds the topics)
ntfyaudit/context_ntfyaudit.sh --merge ctx-validator.json ctx-sentry.json > ctx.json
sudo ntfyaudit/install.sh --context ctx.json     # redactor -> /usr/local/lib/pft-ntfyaudit/ (0755),
                                                 # /etc/pft-ntfyaudit/context.json (0644, secrets: []), self-test
sudo pft-fleet sync --addon quiet-alerts --to COMMIT --apply             # pft-push 1.2.0 (sentry first)
DOCKER="sudo docker" NTFY_ENV_FILE=~/.config/pft-alerts/ntfy.env alerts/run-stack.sh bridge
sudo pft-integrity accept --reason "ntfyaudit install"                   # each host
sudo ntfyaudit/install.sh --uninstall   # refused while the installed pft-push uses the redactor:
                                        # sync quiet-alerts back to an older commit first
```

`drill/deploy-run.sh` does all of this with gates (maintenance window, both nodes full, integrity PASS, no page alert
active before the bridge re-create, sentry first, integrity accept after each change). Without
`/etc/pft-ntfyaudit/context.json` the redactor still applies every pattern class; host and user names need the
context. `fleet/manifest.tsv` tracks the redactor (`ntfyaudit` add-on, both hosts).

## Evidence (task_7029, base `7186e08420ebf16fe568e527512a4a649af49995`)

Raw payloads and the context never leave the host (`~/work/private`, 0700). Published logs carry counts, sources and
redacted probe lines only. Rendered rule text is deliberately not published: it pairs live label values (image tags,
file names) with what an alert claims, so even a redacted copy could describe an open weakness.

| Claim | Result | Log |
|---|---|---|
| inventory of every sender at the pinned base | 2 transports, 6 wrappers, 25 calls (page 6, resolve 4, digest 13, deliver 2), 7 non-send refs, 13 files; raw-ntfy lint 0 | [01](logs/task_7029-01-inventory.log) L58, L61 |
| BEFORE, both hosts, every real payload | 3254 payloads (1148 rendered rule payloads, 2084 integrity item lines, 13 validator + 9 sentry pusher payloads, digest incl.): 0 findings in every class | [02](logs/task_7029-02-before.log) L54-62, [before-summary.json](logs/before-summary.json) |
| BEFORE, installed send paths leak | synthetic all-class line: pft-push validator 20 / sentry 20, bridge 10 findings, all 8 classes each | [02](logs/task_7029-02-before.log) L75-77 |
| red-green, every class, both transports | base: each class received; fix: 0 findings, `<redacted:CLASS>` in place, title/priority/role kept; clean control byte-identical at base and fix; 74 checks, 0 FAIL | [03](logs/task_7029-03-redgreen.log) L3-4, L95-97 |
| deploy through the normal install paths | window, fleet+aptrust manifest, install.sh sentry then validator + integrity accept, pft-push 1.2.0 via pft-fleet sync, bridge re-created with redactor + context; integrity PASS 338/198, fleet 113 CURRENT, both nodes full | [04](logs/task_7029-04-deploy.log) L152-164 |
| AFTER, both hosts | 3255 payloads, 0 findings in every class; installed pft-push (both hosts) and the live bridge: 0 findings, all 8 `<redacted:CLASS>` present | [06](logs/task_7029-06-after.log) L54-62, L75-84, [after-summary.json](logs/after-summary.json) |
| tests | ntfyaudit 166, quiet-alerts 114, install-monitor sandbox, bridge unittest + 20/20 mutants, fleet 93/0, manifest coverage, shellcheck, ruff | fresh clone [09](logs/task_7029-09-fresh-clone.log) |
| deviations | (1) BEFORE found 0 findings on the live hosts, so "fix all findings" had nothing to fix: the central redaction is defence in depth, proven red-green with synthetic TEST-NET/dummy values and on the installed paths. (2) Counts only in public (no redacted payload copies), see above. (3) Run 05 failed one check: the alertpath drive copies live state and was still in its post-maintenance grace from the deploy window (held STALE, 68 s left); run 06, 2 min later, passed. (4) Red-green log 03 was recorded at `ca3af80`; pft-push, the bridge and the redactor are unchanged from there to the pin, and the fresh clone re-runs it at the pin. (5) `quiet-alerts/SHA256SUMS` was already stale at the base (page-set.txt) and is left as it is. (6) Fresh clones 07 and 08 each failed only the pubscan check: 07 on four synthetic home-directory test fixtures without the inline allow pragma, 08 on this README quoting one of them; both fixed, clone 09 re-ran everything | [05](logs/task_7029-05-after.log), [07](logs/task_7029-07-fresh-clone.log), [08](logs/task_7029-08-fresh-clone.log) |

## Limits

- Classes are patterns plus a host context; a secret that matches no class and is not in the context is not found.
- Notifiers outside this repo are out of scope (see `quiet-alerts/script-pushers.md`).
- `version-advisory` needs the CVE/USN id in the same field; a bare version is not redacted (build versions such as
  `1.0.9` are normal, useful alert content).
