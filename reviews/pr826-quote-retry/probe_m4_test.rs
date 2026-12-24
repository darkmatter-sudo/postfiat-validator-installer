
// Review probe T-M4 (not part of PR #826): a committed everyday payment that is
// still listed after a committed key replacement for the same sender. Re-run on
// the new ledger it fails the signature/key check, which comes before the
// sequence check, so its code is none of bad_sequence/bad_key_epoch/fee_too_low.
// Head returns that first error; mutant M4 (retry on every error) drops the
// used-sequence payment and quotes. The test asserts the head behaviour and
// prints the result line `PROBE_M4 ...` either way.
#[test]
fn probe_m4_committed_everyday_payment_after_committed_key_replacement() {
    let f = setup();
    f.commit_control(&f.appointment);
    assert_eq!(prune_unexecutable_mempool_entries(f.dir.path()).unwrap(), 1);
    let root = f.root.address.to_string();

    // An everyday payment signed with the appointed key, admitted to the list.
    let quote = transfer_fee_quote(TransferFeeQuoteOptions {
        data_dir: f.dir.path().into(),
        from: root.clone(),
        to: f.other.clone(),
        amount: 1_000,
        sequence: None,
        memo_type: None,
        memo_format: None,
        memo_data: None,
    })
    .expect("quote for the everyday payment");
    let unsigned = crate::storage_commit::quote_signed_transfer(
        &f.genesis,
        EVERYDAY,
        root.clone(),
        f.other.clone(),
        1_000,
        quote.minimum_fee,
        quote.sequence,
    )
    .unwrap()
    .unsigned;
    let signed = sign_everyday_transaction(
        &f.day,
        1,
        "transfer",
        &serde_json::to_vec(&unsigned).unwrap(),
    )
    .unwrap();
    submit_signed_transfer_json_to_mempool(SignedTransferJsonSubmitOptions {
        data_dir: f.dir.path().into(),
        signed_transfer_json: String::from_utf8(signed.clone()).unwrap(),
    })
    .expect("everyday payment admitted");
    let payment: SignedTransfer = serde_json::from_slice(&signed).unwrap();

    // A block commits the payment; a later block commits a prepaid replacement
    // of the everyday key (never listed here). Cleanup has not run yet.
    let store = f.store();
    let governance = store.read_governance().unwrap();
    let rules = asset_execution_compatibility_for_genesis_and_governance(&f.genesis, &governance);
    let mut ledger = store.read_ledger().unwrap();
    let receipt = execute_transfer_with_compatibility(&f.genesis, &mut ledger, &payment, 4, rules);
    assert!(receipt.accepted, "payment: {}", receipt.code);
    store.write_ledger(&ledger).unwrap();
    let next = EverydayBackup::generate()
        .unwrap()
        .consent(&f.domain, f.root.address, 1)
        .unwrap();
    let replace = sign_control(&f.root, &f.domain, Operation::Replace(next), 2, 1, 0).unwrap();
    f.commit_control(&serde_json::from_slice(&replace).unwrap());
    assert_eq!(f.store().read_mempool().unwrap().len(), 1);

    // What the committed payment alone gives when it is re-run on this ledger.
    let mut rerun = f.store().read_ledger().unwrap();
    let rules = asset_execution_compatibility_for_genesis_and_governance(&f.genesis, &governance);
    let again = execute_transfer_with_compatibility(&f.genesis, &mut rerun, &payment, 5, rules);
    eprintln!(
        "PROBE_M4 rerun accepted={} code={}",
        again.accepted, again.code
    );

    let during = f.escrow(&f.other);
    match &during {
        Ok(r) => eprintln!("PROBE_M4 quote=Ok minimum_fee={}", r.minimum_fee),
        Err(e) => eprintln!("PROBE_M4 quote=Err {e}"),
    }
    assert_eq!(prune_unexecutable_mempool_entries(f.dir.path()).unwrap(), 1);
    let after = f.escrow(&f.other).expect("quote after cleanup");
    eprintln!("PROBE_M4 after_cleanup=Ok minimum_fee={}", after.minimum_fee);
    assert!(
        during.is_err(),
        "head refuses the quote while the payment is listed; got Ok"
    );
}
