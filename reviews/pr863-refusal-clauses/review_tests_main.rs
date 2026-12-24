
/// Review-only tests for PR #863 that need main (81ce9a9f): main's R16 release (804fdb67) added a NATIVE_ONLY
/// route class that `PftlUniswapRouteV2State::validate` accepts, so the PR's citation for L327/L328 (types
/// L3012-3013 at its base) is no longer the whole story there. review-run.sh appends this file only to the
/// main + #863 tree. Each test prints and asserts the refusal that a NATIVE_ONLY witness actually gets.
mod review_pr863_main {
    use super::*;
    use crate::v2::ExportProofInput;
    use postfiat_types::NATIVE_ONLY;

    fn receipt() -> PftlUniswapReceiptProofWitnessV1 {
        let ExportProofInput::Receipt { witness, .. } = serde_json::from_str(include_str!(
            "../../../programs/pftl-uniswap-receipt-v2/fixtures/export.json"
        ))
        .unwrap() else {
            unreachable!()
        };
        *witness
    }

    fn refusal(change: fn(&mut PftlUniswapReceiptProofWitnessV1)) -> String {
        let mut witness = receipt();
        verify_pftl_uniswap_receipt_witness_v2(&witness).expect("the unchanged witness");
        change(&mut witness);
        let err = verify_pftl_uniswap_receipt_witness_v2(&witness).unwrap_err();
        println!("REVIEW_REFUSAL {err}");
        err
    }

    /// Both v2 classes NATIVE_ONLY, no export entitlements: passes the v2 class check on main
    /// (types L3016-3019 on main), so the refusal comes from a later line of route.validate().
    #[test]
    fn m327_native_only_v2_classes() {
        let err = refusal(|w| {
            let v2 = w.route_state_after.v2.as_mut().unwrap();
            v2.outbound_verification_class = NATIVE_ONLY.into();
            v2.return_verification_class = NATIVE_ONLY.into();
            v2.export_entitlements.clear();
        });
        assert_ne!(err, "route does not satisfy v2 trust policy");
        // main types L3272-3275: route_trust_class (still BFT_CHECKPOINT) must equal the v2 return class.
        assert_eq!(err, "pftl_uniswap_route v2 legacy trust class must mirror return verification class");
    }

    /// The same plus the legacy route class NATIVE_ONLY: route.validate() takes the native-only branch.
    #[test]
    fn m327_native_only_route() {
        let err = refusal(|w| {
            w.route_state_after.route_trust_class = NATIVE_ONLY.into();
            let v2 = w.route_state_after.v2.as_mut().unwrap();
            v2.outbound_verification_class = NATIVE_ONLY.into();
            v2.return_verification_class = NATIVE_ONLY.into();
            v2.export_entitlements.clear();
        });
        assert_ne!(err, "route does not satisfy v2 trust policy");
        // main types L3189-3203: the fixture route still has EVM addresses and export packets.
        assert_eq!(err, "native-only route has invalid supply or bridge state");
    }
}
