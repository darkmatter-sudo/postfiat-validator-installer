## Outcome

Every test of the node now runs in CI in both builds: the default build and the build with `new-devnet-accounts`. Before, a test that exists only with that feature ran only if a step named it, and `check-rust-ci-test-split` did not see it, because it reads the listing of the default build. One such test had been failing unseen (corrected in #920).

Based on #920, so that only tests of functions in use run here. Please merge #920 first.

- **Two new jobs:** `test-node-root` runs 1,826 tests, `test-node-root-orchard` 89. They are split like the default jobs, because of the two-hour limit.
- **Other packages:** a step in `test-node-root-orchard` runs types, SDK, execution, browser wallet, ordering and storage in that build. 16 of their tests ran in no job before: 9 in the browser wallet, 3 in the SDK, 2 in ordering and 2 in storage.
- **The split check** also reads the listing of this build (`--build "-p postfiat-node --features new-devnet-accounts"`). A command counts only for the build it makes, so a root-account job cannot hide a test missing from the default jobs.
- **Removed as doubles:** the FastSwap step from #920 and one lock order command in `check`. The named steps in `release-node` stay, they test the release build.

## Ignored tests that no job runs

121 tests are marked `#[ignore]` and run in no job. 120 have a reason beside them, 1 has none: `validator_loop_crash_restart_extended_soak`. This pull request changes none of them.

<details><summary>The list, by file and reason</summary>

```text
crates/execution/src/ethereum_beacon/tests/lean_trace.rs
  trace producer run by lean_bridge_finality_conformance
    bridge_finality_trace

crates/execution/src/fee_replay_execution_tests.rs
  release rehearsal at height 1760
    exit_review5_issuer_payment_requires_deposit_even_before_registration
    exit_review6_unregistered_series_refuses_unmatched_destruction_at_release

crates/execution/tests/lean/account_trace.rs
  trace producer for lean_account_gov_v1_conformance
    export

crates/node/src/bin/pftl_swapd.rs
  requires a local profile store and its processed shielded batch
    processed_profile_block_binds_its_archived_payload

crates/node/src/certified_send_completed_index.rs
  release-mode manual spot check of the at-cap steady-state campaign round
    release_at_cap_steady_state_rounds_are_bounded
  release-mode manual spot check; the runner carries the same gate
    release_proposer_rotation_with_1024_tombstones_is_bounded

crates/node/src/fastswap_control_signing.rs
  release rehearsal at height 1760
    exit_review5_fastlane_checkpoint_cannot_burn_revision8_reserves

crates/node/src/keyed_ledger.rs
  requires the imported 2259-block public archive
    historical_nav_height_is_in_the_engine_row_and_outside_v2

crates/node/src/keyed_ledger_replay.rs
  requires the imported 2259-block public archive
    archived_ledger_rows
  requires real parent.cbor and changes.cbor saved by the archive test
    repeated_height_2000_storage

crates/node/src/main_parts/tests/quorum_delivery_six_validator_tests.rs
  six validators, 202 certified rounds at production delivery bounds
    returning_validator_pulls_all_200_blocks
  started as a child process by the two-process redb test
    two_process_child_makes_blocks

crates/node/src/rpc_read_summary.rs
  needs POSTFIAT_READ_SUMMARY_STORE, a copy of a transactional store
    summary_answers_equal_the_store_on_a_copy_of_a_real_store

crates/node/src/tests/block_ledger_work.rs
  requires an offline archive fixture; run once per role and sample
    archived_block_role_profile
  requires an imported public archive
    archived_replay_rows
  requires benchmarks/ledger-once/replay-tail.py
    archived_transactional_tail
  subprocess of block_work_is_constant_as_the_ledger_grows
    measure_role
  used by benchmarks/ledger-once/prepare-parent.py
    seal_profile_parent

crates/node/src/tests/fastpay_account_epoch.rs
  started in a fresh process by keyed_mixed_fastpay_suffix
    reopen_mixed_fastpay_journal
  started by the six-member fixture
    replay_and_restart_recovery

crates/node/src/tests/fastpay_compact_fences.rs
  10,000 signed payments and certified checkpoint restore
    fastpay_compact_fence_budget_and_two_node_restore_10000

crates/node/src/tests/fastpay_payment_safety.rs
  disk benchmark, use POSTFIAT_FASTPAY_HOT_PATH=1 CARGO_PROFILE_TEST_OPT_LEVEL=2
    fastpay_v3_local_disk_latency

crates/node/src/tests/governance_bft_quorum.rs
  requires two node builds with identical features
    policy_upgrade_cross_version_governance

crates/node/src/tests/live_committee_derivation.rs
  reads a store named by PFTL_COMMITTEE_COMPARE_DATA_DIR
    live_committee_derivation_old_and_new_agree_on_every_block

crates/node/src/tests/mempool_admission_pending_view.rs
  multi-account timing run
    admission_cost_and_ordering_improvement_timing
  release timing for successful transfer admission, durable reads and checkpoint rebuilds
    admission_read_and_rebuild_cost
  timing measurement; run in a release build
    admission_time_at_0_256_1023_pending
  requires signed fixtures from scripts/test-appointed-account-kinds
    guarded_asset_fixture_admission
  requires signed issuer controls from the guarded account inventory
    guarded_fastlane_issuer_admission

crates/node/src/tests/mempool_admission_reference.rs
  set POSTFIAT_ADMISSION_REFERENCE_NODE to a node built from the comparison revision
    randomized_family_admission_matches_reference_node

crates/node/src/tests/profile_submissions.rs
  starts rpc-serve and rpc-catch-up from POSTFIAT_PROFILE_TEST_NODE
    certified_membership_changes_verify_and_catch_up
  starts rpc-serve from POSTFIAT_PROFILE_TEST_NODE and proves a Halo2 swap
    fallback_checkpoint_submissions_16
    fallback_checkpoint_submissions_35

crates/node/src/tests/solana_exit.rs
  requires height-1753 archive and SOL_EXIT_EVIDENCE
    copied_solana_exit_governance_and_burn
  requires the copied WAN ledger at height 1753
    direct_client_explains_closed_burn_before_release
  copied WAN ledger
    ethereum_series_selects_bucket_policy_across_epochs
  copied WAN ledger at checkpoint 1753
    exit_review4_export_root_genesis_schedule_is_incompatible
    exit_review6_redemption_asset_id_is_additive_on_the_wire
  copied WAN ledger, release height 1760
    exit_review4_open_checks_retained_export_schedule
    exit_review4_protected_exit_rejects_export_root_activation
    exit_review4_protected_exit_rejects_export_root_schedule
    exit_review4_registration_checks_checkpoint_rotation
    exit_review4_registration_checks_export_root_schedule
    exit_review4_registration_checks_recorded_numbered_set_change
    exit_review4_rejects_due_registry_update_before_using_new_committee
    exit_review5_batch_builder_and_committed_route_include_orchard
    exit_review5_burn_reconciles_orchard_and_public_claims
    exit_review5_open_rejects_unreconciled_supply
    exit_review5_route_reports_both_claim_totals
    exit_review5_standalone_asset_burn_cannot_orphan_backing
    exit_review6_registration_reconciles_public_and_orchard_claims
    exit_review_close_drain_rotate_and_reopen
    exit_review_numbered_set_uses_parent_membership
    exit_review_open_checks_checkpoint_history
    exit_review_registration_holds_rotation_until_open_or_retired
    exit_review_registration_requires_all_six_active_signers
    exit_review_route_distinguishes_family_nav_and_settlement
    exit_review_route_waits_for_committed_close
    exit_review_unanimous_close_stops_new_burns
    signed_blocks_replay_registration_burn_and_settlement
    signed_solana_exit_registration_checks_release_slot
    signed_solana_exit_settlement_conserves_backing_and_supply
    solana_exit_burns_and_settles_another_revision_bucket
    solana_exit_debits_series_with_pooled_switch_off
    solana_exit_registration_leaves_burns_closed
    solana_exit_requires_active_full_backing
    solana_exit_route_reserves_queued_burn_once
  copied transactional WAN ledger at height 1753
    exit_review_route_reads_transactional_archive
  requires the isolated certified Solana exit fork
    export_local_solana_exit_chain

crates/node/src/tests/vault_bridge_governed_route.rs
  requires local Foundry binaries and starts an isolated Anvil
    governed_route_real_anvil_deposit_withdrawal_roundtrip
    mint_settlement_real_anvil_release_matches_accepted_pftl_backing

crates/node/src/transport_protocol.rs
  requires a recovery build and the finalized parent it names
    policy_upgrade_recovered_sessions_match_the_next_signer

crates/node/src/transport_runtime_tests.rs
  exercises 10,000 signed health requests; run in release mode
    ten_thousand_requests_return_every_slot

crates/node/src/validator_loop_session_share_tests.rs
  validator network; run alone
    payments_reach_a_block_with_every_validator_on_session_copies
    payments_reach_a_block_with_old_and_new_validators_in_one_network
  about two dozen link signatures over megabytes; run alone
    the_largest_copy_on_the_signed_path_is_the_largest_on_a_session

crates/node/src/validator_loop_tests/fastpay_settlement.rs
  six live validators, local RPC binaries and wallet proxies
    fastpay_proxy_settlement

crates/node/src/validator_signer.rs
  latency measurement; run with --ignored --nocapture
    fastpay_signature_latency_over_the_socket

crates/node/src/vote_locks.rs
  manual release-mode bounded-work spot check
    release_spot_check_emits_bounded_work_with_5000_lock_history

crates/node/tests/atomic_swap_local_six.rs
  extract the signed A666 pre-migration lifecycle checkpoint
    a666_extract_pre_migration_checkpoint
  accelerated A666 successor lifecycle from the signed checkpoint
    a666_public_successor_lifecycle_from_signed_checkpoint
  exact A666 public-successor six-validator migration rehearsal
    a666_public_successor_proof_migrates_and_survives_six_validator_restart
  repack A666 pre-migration validator dirs into a signed checkpoint
    a666_repack_pre_migration_checkpoint
  mandatory local six-validator TCP smoke; run with --ignored --nocapture
    atomic_swap_local_six_validator_tcp_finality_and_catch_up
  qualification helper for reserve proofs observed above genesis height
    certified_chain_padding_reaches_requested_height
  qualification helper for governed six-validator FastSwap bootstrap
    governed_fastswap_committee_bootstrap_converges_across_six_validators
  mandatory provider-neutral reserve proof six-validator finality/restart smoke
    provider_neutral_qnav_proof_finalizes_and_survives_six_validator_restart

crates/node/tests/fastswap_local_six.rs
  explicit six-process FastSwap release gate; run with --ignored --nocapture
    fastswap_local_six_process_quorum_replication_conservation_and_restart
  uses the completed devnet-validator-profile-check --extended-accounts directory
    profiled_fastswap_six_process_quorum_replication_and_restart

crates/node/tests/prod_soak_harness.rs
  starts four real validators; use scripts/run-prod-soak
    production_soak

crates/node/tests/validator_loop_crash_restart_recovery.rs
  local timing run with POSTFIAT_VALIDATOR_SEND_TIMERS=1
    receipt_wait_four_validator_benchmark
  NO REASON WRITTEN
    validator_loop_crash_restart_extended_soak

crates/node/tests/validator_signer_process.rs
  needs two OS users
    rpc_serve_under_another_user_signs_through_the_group_socket

crates/node/tests/validator_signer_six_chain.rs
  latency comparison; starts 12 processes; run with --ignored --nocapture
    fastpay_vote_latency_on_key_file_validators

crates/pfusdc_proofs/src/tests.rs
  requires the copied-state Solana burn rehearsal
    certify_rehearsal_burn_for_local_solana

crates/privacy_orchard/src/asset_orchard_circuit_tests.rs
  full private-egress keygen is release-only benchmark-scale
    private_egress_full_shape_key_metadata_is_pinned_and_consistent
  private egress note/Merkle/spend-authority MockProver is release-scale
    private_egress_mock_prover_binds_note_to_public_exit_instance
  two full private-egress proofs are release-scale
    private_primary_issue_builder_proves_exact_output_and_verifies_both_proofs
    private_primary_redeem_builder_proves_exact_output_and_verifies_both_proofs
  benchmark-scale measurement of proving-key keygen time and RSS across cutover
    proving_key_cutover_memory_and_latency_measurement
  two real Halo2 proofs, run with --release
    shielded_funding_two_trees_bind_same_exit_and_nullifier
  full AssetOrchard note-commitment swap circuit is release-only benchmark-scale
    swap_circuit_recomputes_input_and_output_note_commitments
    swap_circuit_rejects_tampered_input_nullifier
    swap_circuit_rejects_tampered_output_note_commitment
    swap_circuit_rejects_tampered_randomized_verification_key
    swap_circuit_rejects_wrong_merkle_anchor
    swap_circuit_rejects_wrong_merkle_path
    swap_circuit_rejects_wrong_spend_authority_relation
  full AssetOrchard swap proof verification is release-only benchmark-scale
    swap_consensus_verifier_accepts_real_proof_and_rejects_forged_nonconservation
    swap_full_vk_rejects_missing_or_partial_note_witnesses
  full AssetOrchard swap keygen is release-only benchmark-scale
    swap_full_shape_key_metadata_is_pinned_and_consistent
  K=15 parameter generation is release-only
    write_asset_orchard_k15_params_release_artifact

crates/privacy_orchard/src/asset_orchard_sinsemilla.rs
  full asset-note Sinsemilla MockProver is release-only benchmark-scale
    asset_note_commitment_gadget_matches_host_commitment
  assigned-subpiece Sinsemilla MockProver is release-only benchmark-scale
    assigned_subpiece_commitment_gadget_matches_host_commitment

crates/storage/src/lib.rs
  manual height-scaling evidence; builds authenticated JSONL fixtures through height 5000
    bounded_jsonl_work_is_constant_through_height_5000

crates/storage/src/ordered_history.rs
  manual height-scaling evidence; creates 6,650 authenticated index slots
    indexed_work_is_bounded_through_height_5000

crates/storage/src/transactional.rs
  child of dormant_reads_detect_same_tip_changes_by_another_process
    replace_test_ledger_at_same_tip

crates/types/src/compact_vote/tests.rs
  requires the archived legacy snapshot blocks.json
    archived_block_records_reencode_byte_for_byte
```
</details>

## Safety impact

- [x] Consensus, state root, serialization, cryptography, custody, bridge, RPC, or storage behavior is unchanged. Only CI and its check script change.

## Verification

```text
split check, build with new-devnet-accounts, before     1,832 of 1,915 tests do not run in this build, 178 of them exist only in it
split check, build with new-devnet-accounts, after      1,915 tests, 0 run nowhere, 0 run more than once
split check, default build                              3,264 tests, 0 run nowhere, 0 run more than once
```

The listing with `new-devnet-accounts` is from #920, the default one from the same branch at cc965154e. The new jobs have not run yet, their first run is on this pull request.

## Release and rollback

Nothing to roll out. Revert to undo.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
