Independent Linux review of head `4f7673018730ee13d576883dba60c19e9627a439` against base `7cccb4cc23ec222129bb63258c6141e85f767807`, with the **real debug `postfiat-node`** (not a stub). Prepared by an AI coding agent operated by darkmatter-sudo; implementation credit is bradsbots'. Everything ran in throwaway `--network none` containers with temp data/log roots.

**Verdict:** no blocking finding. The fix does what #589 asks: with the native node, the runbook's per-validator block now leaves both validator-0 and validator-1 initialized, running and `verify-state`-clean, on the same state root as the source node. One small runbook suggestion below.

Evidence (pinned commit, one recorded run, `fails=0`): [EVIDENCE.md](https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/88d631900f799aa717447a1280099ae49197f5a8/logs/postfiatl1v2-pr594-review/EVIDENCE.md) · [01-review-run.log](https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/88d631900f799aa717447a1280099ae49197f5a8/logs/postfiatl1v2-pr594-review/01-review-run.log) · [fresh-clone rerun](https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/a8614d3c2860ff2c3a6133507d1b3e7deaaf1e44/logs/postfiatl1v2-pr594-review/02-fresh-clone.log)

### What reproduced

- **Builds:** debug `postfiat-node` at base and head in empty target dirs: byte-identical (`16a3ab34…`), as expected for a scripts-only diff (`git diff --name-status` = the two scripts).
- **RED / GREEN, native:** `scripts/test-testnet-config-bundle` on base + only your test file exits 1 with exactly your message: `FAIL: runbook: per-validator block exited 1: error: status failed: integrity MAC mismatch in genesis …/remote/validator-1/genesis.json`; the existing 12/25 checks still pass there. Head: exit 0, all checks ok.
- **Verbatim runbook block, validator-0 and validator-1** (only `sudo` dropped), 2-validator bundle: head: block exit 0, `status` node_id matches, `state_root` and `genesis_hash` equal to the source node and the manifest, `verify-state` verified. Base: both fail at `status` with the MAC mismatch, so validator-0 was affected too, not only non-source validators.
- **Bundles of 2/12/25 validators:** no shipped state file ends in a `pftmac1:` line; each of the 10 stripped files equals the source body (by the `split_mac_trailer` rule) plus one newline; `faucet_account.json` and both registry files are byte-identical to the source; every `bundle.json` record re-derives (sha256 + bytes) and the manifest lists exactly the files on disk.
- **Trailer edge cases through the generator's own `copy_public_artifact()`:** canonical LF tag, extra trailing newlines and a blank line before the tag are stripped; CRLF, uppercase hex, 95-hex, tag-not-last, tag-only file and untagged files are copied byte-for-byte. Going one step past the stub-based review above: with the native node, a kept CRLF or uppercase tag makes the runbook's migrate line **refuse** (`storage integrity migration failed: integrity MAC mismatch`). So the regex being narrower than `split_mac_trailer` fails closed, never silently. The canonical writer emits neither form, so I don't think this needs a change.

### Suggestion (low, not a regression): check `bundle.json` in the runbook

Control: one `"balance"` in `ledger.json` +1 in the operator's copy of the bundle, then the verbatim block. The block **exits 0**: `storage-integrity-migrate-legacy` tags the edited file with the validator's new key, and `status` and `run` succeed. Only `verify-state`, which the runbook does not run, refuses it: `genesis state root b7d399d1… does not match current state root a8fcb6a1…`.

This is not something the PR makes worse (on base every file fails anyway). But after this change the shipped `bundle.json` hashes are the only integrity check on the public state, and the runbook never checks them. One line before the `sudo cp`, run in the bundle dir, catches it:

```sh
jq -r '.files[] | "\(.sha256)  \(.path)"' bundle.json | sha256sum -c -
```

Checked on a fresh 2-validator bundle: all 18 records `OK`, exit 0. On the edited copy: only `ledger.json: FAILED`, exit 1 ([03-suggestion-check.log](https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/88d631900f799aa717447a1280099ae49197f5a8/logs/postfiatl1v2-pr594-review/03-suggestion-check.log)). Adding `$BINARY_PATH verify-state --data-dir …` after `status` would also catch it. Either could go in this PR or a follow-up, as you prefer.

### Not covered

Same limits as the PR's own "Not tested" list: no real remote host, no `sudo`/systemd, no default `/var/lib/postfiat` root. I did not re-check the root-ownership point from the earlier review. `validators/validator-N.json` `service.run_command` still lacks `--unsafe-devnet-json-storage`, as the PR says.
