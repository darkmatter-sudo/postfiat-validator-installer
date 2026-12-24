
/// Review-only tests for PR #863 (not part of the PR; review-run.sh appends this file to
/// crates/pftl_uniswap_proofs/src/tests.rs in its own mut tree). Same witness as mod refusals.
///   e_*: the nine clauses the PR calls "always refused by an earlier check": each breaks exactly
///        what the clause reads and asserts the EARLIER check's message, so the clause is never reached.
///   b_*: boundaries, both sides: the last accepted value (Ok) and the first refused one (Err).
mod review_pr863 {
    use super::*;
    use crate::v2::ExportProofInput;

    const RECEIPT_BOUNDS: &str = "PFTL-Uniswap receipt witness bounds are invalid";
    const CHECKPOINT_BOUNDS: &str = "PFTL-Uniswap checkpoint witness bounds are invalid";
    const ANCESTRY_BOUNDS: &str = "PFTL-Uniswap finality ancestry bounds are invalid";
    const SCHEMA_OR_EPOCH: &str =
        "pftl_uniswap_route_v2 schema version must be 2 and route epoch must be nonzero";
    const TRUST_CLASSES: &str = "pftl_uniswap_route_v2 requires TRUSTLESS_FINALITY outbound and BFT_CHECKPOINT return verification";
    const NAV_SIDES: &str = "pftl_uniswap_primary_policy issue must be at or above NAV and redemption must be in (0, NAV]";
    const SPREAD: &str = "pftl_uniswap_primary_policy spread exceeds the protocol guardrail";

    fn receipt() -> PftlUniswapReceiptProofWitnessV1 {
        let ExportProofInput::Receipt { witness, .. } = serde_json::from_str(include_str!(
            "../../../programs/pftl-uniswap-receipt-v2/fixtures/export.json"
        ))
        .unwrap() else {
            unreachable!()
        };
        *witness
    }

    fn checkpoint() -> PftlUniswapCheckpointProofWitnessV1 {
        let w = receipt();
        PftlUniswapCheckpointProofWitnessV1 {
            schema: PFTL_UNISWAP_CHECKPOINT_PROOF_WITNESS_SCHEMA_V1.into(),
            chain_id: w.chain_id,
            genesis_hash: w.genesis_hash,
            genesis: w.genesis,
            protocol_version: w.protocol_version,
            prior_checkpoint_block_id: w.prior_checkpoint_block_id,
            finality_ancestry: w.finality_ancestry,
            block: w.block,
            committee_epoch: w.committee_epoch,
            committee: w.committee,
        }
    }

    /// Verifies the unchanged witness, applies `change`, and returns the refusal message.
    fn refusal(change: fn(&mut PftlUniswapReceiptProofWitnessV1)) -> String {
        let mut witness = receipt();
        verify_pftl_uniswap_receipt_witness_v2(&witness).expect("the unchanged witness");
        change(&mut witness);
        let err = verify_pftl_uniswap_receipt_witness_v2(&witness).unwrap_err();
        println!("REVIEW_REFUSAL {err}");
        err
    }

    fn policy(w: &mut PftlUniswapReceiptProofWitnessV1) -> &mut postfiat_types::PftlUniswapPrimaryMarketPolicyV2 {
        &mut w.route_state_after.v2.as_mut().unwrap().primary_market_policy
    }

    // ---- e_*: the nine earlier-refusal claims (lib.rs line in the name) ----

    #[test]
    fn e290_receipt_root_differs_from_committed_block() {
        let err = refusal(|w| {
            let root = w.block.header.pftl_uniswap_receipt_root.as_mut().unwrap();
            let first = if root.starts_with('0') { "1" } else { "0" };
            root.replace_range(0..1, first);
        });
        // pfusdc_proofs lib.rs L734 inside verify_pftl_finality_segment_at (lib.rs L273), not L290-291.
        assert_ne!(err, "finality does not bind the PFTL-Uniswap receipt root");
        assert!(err.contains("consensus-v2 commit does not exactly bind block header"), "{err}");
    }

    #[test]
    fn e326_route_schema_version() {
        let err = refusal(|w| w.route_state_after.v2.as_mut().unwrap().route_schema_version += 1);
        assert_eq!(err, SCHEMA_OR_EPOCH);
    }

    #[test]
    fn e327_outbound_class() {
        let err = refusal(|w| {
            w.route_state_after.v2.as_mut().unwrap().outbound_verification_class =
                PFTL_UNISWAP_TRUST_CLASS_BFT_CHECKPOINT.into()
        });
        assert_eq!(err, TRUST_CLASSES);
    }

    #[test]
    fn e328_return_class() {
        let err = refusal(|w| {
            w.route_state_after.v2.as_mut().unwrap().return_verification_class =
                PFTL_UNISWAP_TRUST_CLASS_TRUSTLESS_FINALITY.into()
        });
        assert_eq!(err, TRUST_CLASSES);
    }

    #[test]
    fn e340_issue_below_nav() {
        let err = refusal(|w| policy(w).issue_multiplier_bps = PFTL_UNISWAP_BPS_DENOMINATOR - 1);
        assert_eq!(err, NAV_SIDES);
    }

    #[test]
    fn e341_redeem_above_nav() {
        let err = refusal(|w| policy(w).redeem_multiplier_bps = PFTL_UNISWAP_BPS_DENOMINATOR + 1);
        assert_eq!(err, NAV_SIDES);
    }

    #[test]
    fn e342_redeem_zero() {
        let err = refusal(|w| policy(w).redeem_multiplier_bps = 0);
        assert_eq!(err, NAV_SIDES);
    }

    #[test]
    fn e343_issue_spread_too_wide() {
        let err = refusal(|w| {
            policy(w).issue_multiplier_bps =
                PFTL_UNISWAP_BPS_DENOMINATOR + PFTL_UNISWAP_MAX_PRIMARY_SPREAD_BPS + 1
        });
        assert_eq!(err, SPREAD);
    }

    #[test]
    fn e345_redeem_spread_too_wide() {
        let err = refusal(|w| {
            policy(w).redeem_multiplier_bps =
                PFTL_UNISWAP_BPS_DENOMINATOR - PFTL_UNISWAP_MAX_PRIMARY_SPREAD_BPS - 1
        });
        assert_eq!(err, SPREAD);
    }

    // ---- b_*: boundaries, both sides, on the bounds functions themselves ----

    #[test]
    fn b1_receipt_committee_max_ok_max_plus_one_refused() {
        let mut w = receipt();
        let member = w.committee[0].clone();
        w.committee = vec![member.clone(); MAX_COMMITTEE_MEMBERS];
        assert_eq!(validate_witness_bounds(&w), Ok(()));
        w.committee.push(member);
        assert_eq!(validate_witness_bounds(&w).unwrap_err(), RECEIPT_BOUNDS);
    }

    #[test]
    fn b2_checkpoint_ancestry_max_ok_max_plus_one_refused() {
        let mut w = checkpoint();
        let step = w.finality_ancestry[0].clone();
        w.finality_ancestry = vec![step.clone(); MAX_FINALITY_ANCESTRY_STEPS];
        assert_eq!(validate_checkpoint_witness_bounds(&w), Ok(()));
        w.finality_ancestry.push(step);
        assert_eq!(validate_checkpoint_witness_bounds(&w).unwrap_err(), CHECKPOINT_BOUNDS);
    }

    #[test]
    fn b3_governance_payload_1mib_ok_one_byte_more_refused() {
        let mut steps = receipt().finality_ancestry;
        steps[0].governance_payload_json = "a".repeat(1_048_576);
        assert_eq!(validate_finality_ancestry_bounds(&steps), Ok(()));
        steps[0].governance_payload_json.push('a');
        assert_eq!(validate_finality_ancestry_bounds(&steps).unwrap_err(), ANCESTRY_BOUNDS);
    }

    #[test]
    fn b4_next_committee_max_ok_max_plus_one_refused() {
        let mut steps = receipt().finality_ancestry;
        let member = steps[0].committee[0].clone();
        steps[0].next_committee = vec![member.clone(); MAX_COMMITTEE_MEMBERS];
        steps[0].next_committee_epoch = 1;
        steps[0].governance_payload_json = "[]".into();
        assert_eq!(validate_finality_ancestry_bounds(&steps), Ok(()));
        steps[0].next_committee.push(member);
        assert_eq!(validate_finality_ancestry_bounds(&steps).unwrap_err(), ANCESTRY_BOUNDS);
    }

    /// L519 is `next_committee.is_empty() != (next_committee_epoch == 0)`: the PR's test covers
    /// only "epoch without committee". This covers the other direction, "committee without epoch",
    /// next to the consistent (accepted) step.
    #[test]
    fn b5_next_committee_needs_its_epoch_both_directions() {
        let mut steps = receipt().finality_ancestry;
        steps[0].next_committee = steps[0].committee.clone();
        steps[0].next_committee_epoch = 1;
        steps[0].governance_payload_json = "[]".into();
        assert_eq!(validate_finality_ancestry_bounds(&steps), Ok(()));
        steps[0].next_committee_epoch = 0;
        assert_eq!(validate_finality_ancestry_bounds(&steps).unwrap_err(), ANCESTRY_BOUNDS);
    }
}
