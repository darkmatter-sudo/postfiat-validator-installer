// Review-only scratch test for postfiatl1v2 PR #502 (not pushed): the new
// gate is governance-only, so a genesis file that names it must be refused,
// while the same genesis without it (and with the recovery-v2 genesis field)
// still loads.
use postfiat_types::Genesis;

#[test]
fn genesis_cannot_set_the_reveal_pruning_gate() {
    let genesis = Genesis::new("pr502-probe");
    let mut value = serde_json::to_value(&genesis).unwrap();
    assert!(serde_json::from_value::<Genesis>(value.clone()).is_ok(), "control: plain genesis loads");
    let mut v2 = value.clone();
    v2["fastpay_recovery_v2_activation_height"] = serde_json::json!(5);
    assert!(serde_json::from_value::<Genesis>(v2).is_ok(), "control: the recovery-v2 genesis field loads");
    value["fastpay_reveal_pruning_v1_activation_height"] = serde_json::json!(5);
    let err = serde_json::from_value::<Genesis>(value).unwrap_err().to_string();
    println!("genesis with fastpay_reveal_pruning_v1_activation_height -> {err}");
    assert!(err.contains("unknown field `fastpay_reveal_pruning_v1_activation_height`"), "{err}");
}
