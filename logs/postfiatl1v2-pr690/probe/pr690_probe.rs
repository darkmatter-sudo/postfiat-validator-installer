// Scratch probe for postfiatorg/postfiatl1v2 PR #690 (not pushed upstream).
// Appended to crates/node/src/validator_signer_guard/tests.rs of a throwaway
// copy of the PR head; run with --features new-devnet-accounts.
//
// Root profile (ML-DSA-87, validator_profile::ACTIVE): order votes and cancel
// attestations at 0, 1, 16, 17, 63, 64, 65 inputs. 1..=64 must be signed,
// 0 and 65 refused with validator_signer_message_invalid (a 0-input cancel attestation
// is already refused by its own signing_bytes() shape check), and a refusal must
// change neither the in-memory FastPay ledger nor any byte on disk (WAL/state).
// Non-root profile (ML-DSA-65, the legacy key profile): the cap is
// MAX_OWNED_INPUTS_PER_TRANSFER, so 65 and 2048 are signed and 2049 refused.
mod pr690_probe {
    use super::fastpay_rule::order;
    use super::*;
    use postfiat_types as types;

    /// (relative path, bytes) of every file under the guard dir, sorted.
    fn disk(dir: &std::path::Path) -> Vec<(String, Vec<u8>)> {
        fn walk(base: &std::path::Path, p: &std::path::Path, out: &mut Vec<(String, Vec<u8>)>) {
            let mut entries: Vec<_> = std::fs::read_dir(p).unwrap().map(|e| e.unwrap().path()).collect();
            entries.sort();
            for e in entries {
                if e.is_dir() {
                    walk(base, &e, out);
                } else {
                    let rel = e.strip_prefix(base).unwrap().display().to_string();
                    out.push((rel, std::fs::read(&e).unwrap()));
                }
            }
        }
        let mut out = Vec::new();
        walk(dir, dir, &mut out);
        out
    }

    fn root_key() -> ValidatorPublicKey {
        ValidatorPublicKey {
            node_id: "validator-0".into(),
            algorithm_id: types::validator_profile::ACTIVE.algorithm_id().into(),
            public_key_hex: "cd".repeat(types::validator_profile::ACTIVE.public_key_len()),
        }
    }

    fn make(tag: &str, count: usize, root: bool) -> types::OwnedTransferOrderV3 {
        let mut o = order("unused", 1, "alice");
        if root {
            o.recovery.owner_key_epoch = Some(1);
        }
        o.inputs = (0..count)
            .map(|i| types::OwnedObjectRef { id: format!("obj-{tag}-{i}"), version: 1 })
            .collect();
        o.recovery.lock_id = types::fastpay_transfer_lock_id_v1(&o);
        o
    }

    fn vote(g: &SignerGuard, k: &ValidatorPublicKey, o: &types::OwnedTransferOrderV3) -> Result<(), String> {
        let bytes = postfiat_execution::owned_transfer_v3_signing_bytes(o);
        let payload = serde_json::to_string(o).unwrap();
        g.reserve_fastpay(k, postfiat_execution::OWNED_TRANSFER_CONTEXT_V3, &bytes, Some(&payload))
            .map_err(|e| e.to_string())
    }

    fn attest(g: &SignerGuard, k: &ValidatorPublicKey, o: &types::OwnedTransferOrderV3) -> Result<(), String> {
        let a = types::FastPayCancelAttestationV1 {
            schema: types::FASTPAY_CANCEL_ATTESTATION_SCHEMA_V1.to_string(),
            domain: o.domain.clone(),
            committee_epoch: 1,
            lock_id: o.recovery.lock_id.clone(),
            inputs: o.inputs.clone(),
            validator_id: k.node_id.clone(),
            signature_hex: String::new(),
        };
        // signing_bytes() validates the attestation shape (1..=MAX_OWNED_INPUTS_PER_TRANSFER
        // inputs), so 0 and 2049 inputs never get bytes to send to the guard.
        let bytes = a.signing_bytes().map_err(|e| format!("type-layer: {e}"))?;
        let payload = serde_json::to_string(&a).unwrap();
        g.reserve_fastpay(k, types::FASTPAY_CANCEL_ATTESTATION_CONTEXT_V1, &bytes, Some(&payload))
            .map_err(|e| e.to_string())
    }

    /// Runs one claim and checks the expected outcome; on refusal also checks
    /// that the ledger entry count and every byte under the guard dir are unchanged.
    fn probe(d: &Directory, g: &SignerGuard, k: &ValidatorPublicKey, kind: &str, count: usize, root: bool, expect_ok: bool) {
        let o = make(&format!("{kind}-{count}"), count, root);
        let (entries0, disk0) = (g.fastpay_entries(), disk(&d.0));
        let r = if kind == "order" { vote(g, k, &o) } else { attest(g, k, &o) };
        let (entries1, disk1) = (g.fastpay_entries(), disk(&d.0));
        let profile = if root { "root/ML-DSA-87" } else { "non-root/ML-DSA-65" };
        match (&r, expect_ok) {
            (Ok(()), true) => {
                assert!(entries1 > entries0, "{kind} {count}: signed but no ledger entry");
                println!("PROBE ok   {profile} {kind} inputs={count} signed entries {entries0}->{entries1}");
            }
            (Err(e), false) => {
                let type_layer = kind == "cancel"
                    && (count == 0 || count > types::MAX_OWNED_INPUTS_PER_TRANSFER)
                    && e == "type-layer: FastPay cancel attestation shape is invalid";
                assert!(
                    type_layer || e.contains("validator_signer_message_invalid"),
                    "{kind} {count}: wrong reason {e}"
                );
                assert_eq!(entries1, entries0, "{kind} {count}: refused but ledger changed");
                assert!(disk1 == disk0, "{kind} {count}: refused but guard dir bytes changed");
                println!(
                    "PROBE ok   {profile} {kind} inputs={count} refused {} entries {entries0}->{entries1} files={} disk bytes unchanged",
                    if type_layer { "before the guard (signing_bytes: attestation shape invalid)" } else { "validator_signer_message_invalid" },
                    disk1.len()
                );
            }
            _ => panic!("PROBE FAIL {profile} {kind} inputs={count}: expected ok={expect_ok}, got {r:?}"),
        }
    }

    #[test]
    fn pr690_probe_root_profile_input_edges() {
        let d = Directory::new();
        let g = d.open(true);
        let k = root_key();
        assert_eq!(types::FASTPAY_COMPACT_INPUT_CAP, 64);
        assert_eq!(types::FastPayProfileRules::LEGACY.input_limit(true), 16);
        for kind in ["order", "cancel"] {
            for count in [0usize, 1, 16, 17, 63, 64, 65] {
                probe(&d, &g, &k, kind, count, true, (1..=64).contains(&count));
            }
        }
        // A reopened guard still holds exactly the signed claims (the refusals left no WAL record).
        let signed = g.fastpay_entries();
        drop(g);
        let reopened = d.open(false);
        println!("PROBE info root entries before reopen={signed} after reopen={}", reopened.fastpay_entries());
        assert_eq!(reopened.fastpay_entries(), signed);
    }

    #[test]
    fn pr690_probe_non_root_profile_keeps_owned_transfer_cap() {
        let d = Directory::new();
        let g = d.open(true);
        let k = public();
        let max = types::MAX_OWNED_INPUTS_PER_TRANSFER;
        assert_eq!(max, 2048);
        for kind in ["order", "cancel"] {
            for count in [0usize, 1, 65, max, max + 1] {
                probe(&d, &g, &k, kind, count, false, (1..=max).contains(&count));
            }
        }
    }
}
