
    // ---- Review-only edge tests for PR #859 (darkmatter-sudo review, never pushed upstream). ----
    // Appended inside `mod tests` of a scratch copy of crates/node/src/cobalt_authority.rs at head 2292aef3.
    // Every row prints "EDGE <row> expect=<...> got=<...>" before it asserts, so a failing row is visible in the log.
    #[cfg(feature = "new-devnet-accounts")]
    mod review_pr859 {
        use super::*;
        use postfiat_consensus_cobalt::{
            ratify_governance_amendment_with_lifecycle, EssentialSubsetConfig,
            GovernanceAmendmentLifecycle,
        };
        use postfiat_types::solana_exit as sx;

        const R: u64 = 2999; // TEST_RELEASE used by every row (the PR test uses the same value)

        struct Net {
            g: Genesis,
            keys: Vec<fixture::ValidatorKeys>,
            ids: Vec<String>,
            state: GovernanceState,
            r: ValidatorRegistry,
            parent: String,
        }

        fn net() -> Net {
            let (g, keys) = network();
            let state = g.initial_governance();
            let ids = active_validator_ids(&state).unwrap();
            TEST_RELEASE.set(Some(R));
            sx::set_first_release_for_tests(Some(3000));
            sx::set_second_release_for_tests(Some(3000));
            Net {
                g,
                keys,
                ids,
                state,
                r: ValidatorRegistry { validators: vec![] },
                parent: "ab".repeat(48),
            }
        }

        fn ratify(n: &Net, kind: &str, value: u32, support: Vec<String>, q: usize) -> Result<GovernanceAmendment, String> {
            ratify_governance_amendment_with_lifecycle(
                &cobalt_domain(&n.g),
                &EssentialSubsetConfig {
                    validators: n.ids.clone(),
                    quorum: q,
                },
                kind,
                value,
                support,
                GovernanceAmendmentLifecycle {
                    activation_height: 0,
                    veto_until_height: 0,
                    paused: false,
                },
            )
        }

        fn batch(n: &Net, amendments: Vec<GovernanceAmendment>) -> GovernanceActionBatch {
            build_governance_action_batch(&n.g, amendments, vec![]).unwrap()
        }

        fn fee_batch(n: &Net, q: usize) -> GovernanceActionBatch {
            let a = ratify(
                n,
                postfiat_types::GOVERNANCE_KIND_FEE_SCHEDULE_V2_ACTIVATION_HEIGHT,
                3020,
                n.ids.clone(),
                q,
            )
            .unwrap();
            batch(n, vec![a])
        }

        /// Approvals by every validator over the statement for (state, height, batch without witness).
        fn approvals(n: &Net, s: &GovernanceState, b: &GovernanceActionBatch, h: u64) -> Vec<Approval> {
            let epoch = n.g.validator_profile.as_ref().unwrap().epoch_at(&[], h).unwrap();
            let mut unsigned = b.clone();
            unsigned.validator_decision_v1 = None;
            let statement = Statement::new(&n.g, s, h, &n.parent, &unsigned, &epoch, Purpose::Approve).unwrap();
            n.keys
                .iter()
                .enumerate()
                .map(|(i, (key, _, _))| Approval {
                    position: i as u16,
                    signature: bytes_to_hex(
                        &postfiat_crypto_provider::signature::sign(
                            key.scheme,
                            &key.private_key,
                            CONTEXT,
                            &statement.message(i as u16).unwrap(),
                        )
                        .unwrap(),
                    ),
                })
                .collect()
        }

        fn with(b: &GovernanceActionBatch, a: Vec<Approval>) -> GovernanceActionBatch {
            let mut b = b.clone();
            b.validator_decision_v1 = Some(postfiat_types::ValidatorDecisionV1 { approvals: a });
            b
        }

        fn res(r: &io::Result<Option<Verified<'_>>>) -> String {
            match r {
                Ok(Some(_)) => "Ok(Some)".into(),
                Ok(None) => "Ok(None)".into(),
                Err(e) => format!("Err({e})"),
            }
        }

        fn exec(n: &Net, s: &mut GovernanceState, b: &GovernanceActionBatch, h: u64, v: Option<Verified<'_>>) -> String {
            let receipts = crate::execution_actions::execute_authorized_governance(
                s,
                None,
                Some(&n.g),
                b,
                h,
                false,
                &[],
                Some(&n.r),
                v,
            );
            let all = receipts.iter().all(|r| r.accepted);
            let first = receipts.first().map(|r| format!("{}:{}", r.code, r.message)).unwrap_or_default();
            format!("accepted_all={all} receipts={} first={first}", receipts.len())
        }

        fn row(name: &str, expect: &str, got: &str, ok: bool) {
            println!("EDGE {name} expect={expect} got={got} verdict={}", if ok { "as-expected" } else { "UNEXPECTED" });
            assert!(ok, "EDGE {name}: expected {expect}, got {got}");
        }

        #[test]
        fn review_pr859_thresholds_support_duplicates() {
            let n = net();
            // E01 batch with no actions: minimum stays 0, the BFT floor (5 of 6) must still apply.
            match build_governance_action_batch(&n.g, vec![], vec![]) {
                Err(e) => println!("EDGE E01 info: empty batch not buildable: {e}"),
                Ok(b) => {
                    let p = approvals(&n, &n.state, &b, R);
                    let four = verify_at(&n.g, &n.state, &n.r, &with(&b, p[..4].to_vec()), R, &n.parent).map(|v| v.is_some());
                    let got4 = format!("{four:?}");
                    row("E01a empty-batch 4of6", "Err", &got4, four.is_err());
                    let b5 = with(&b, p[..5].to_vec());
                    let five = verify_at(&n.g, &n.state, &n.r, &b5, R, &n.parent);
                    println!("EDGE E01b info empty-batch 5of6 got={}", res(&five));
                }
            }
            // E02 an amendment with quorum 0 (zero threshold).
            match ratify(&n, postfiat_types::GOVERNANCE_KIND_FEE_SCHEDULE_V2_ACTIVATION_HEIGHT, 3020, n.ids.clone(), 0) {
                Err(e) => println!("EDGE E02 info: quorum-0 amendment not ratifiable: {e}"),
                Ok(a) => {
                    let b = batch(&n, vec![a]);
                    let p = approvals(&n, &n.state, &b, R);
                    let four_batch = with(&b, p[..4].to_vec());
                    let four = verify_at(&n.g, &n.state, &n.r, &four_batch, R, &n.parent);
                    row("E02 quorum0-amendment 4of6", "Err", &res(&four), four.is_err());
                }
            }
            // E03 duplicate approvals (same position twice), 6 entries and 5 distinct signers.
            let b = fee_batch(&n, 5);
            let p = approvals(&n, &n.state, &b, R);
            for (name, list) in [
                ("E03a dup-first [0,0,1,2,3,4]", vec![0, 0, 1, 2, 3, 4]),
                ("E03b dup-last [0,1,2,3,4,4]", vec![0, 1, 2, 3, 4, 4]),
                ("E03c unsorted [1,0,2,3,4]", vec![1, 0, 2, 3, 4]),
            ] {
                let a = list.iter().map(|&i: &usize| p[i].clone()).collect();
                let r_batch = with(&b, a);
                let r = verify_at(&n.g, &n.state, &n.r, &r_batch, R, &n.parent);
                row(name, "Err(invalid validator decision quorum)", &res(&r),
                    matches!(&r, Err(e) if e.to_string().contains("invalid validator decision quorum")));
            }
            // E04 declared support: amendment supported by validators 0..5 only (quorum 5).
            let a = ratify(&n, postfiat_types::GOVERNANCE_KIND_FEE_SCHEDULE_V2_ACTIVATION_HEIGHT, 3020, n.ids[..5].to_vec(), 5).unwrap();
            let b = batch(&n, vec![a]);
            let p = approvals(&n, &n.state, &b, R);
            let inside_batch = with(&b, p[..5].to_vec());
            let inside = verify_at(&n.g, &n.state, &n.r, &inside_batch, R, &n.parent);
            row("E04a support0-4 signers0-4", "Ok(Some)", &res(&inside), matches!(inside, Ok(Some(_))));
            let outside_batch = with(&b, p[1..].to_vec());
            let outside = verify_at(&n.g, &n.state, &n.r, &outside_batch, R, &n.parent);
            row("E04b support0-4 signers1-5", "Err(validator signature outside declared support)", &res(&outside),
                matches!(&outside, Err(e) if e.to_string().contains("outside declared support")));
            let all_batch = with(&b, p.clone());
            let all = verify_at(&n.g, &n.state, &n.r, &all_batch, R, &n.parent);
            row("E04c support0-4 signers0-5", "Err(validator signature outside declared support)", &res(&all),
                matches!(&all, Err(e) if e.to_string().contains("outside declared support")));
            // E05 a position past the roster (6 of 0..5) is refused before any signature check.
            let mut far = p[..5].to_vec();
            far.push(Approval { position: 6, signature: p[4].signature.clone() });
            let r_batch = with(&fee_batch(&n, 5), far);
            let r = verify_at(&n.g, &n.state, &n.r, &r_batch, R, &n.parent);
            row("E05 position6-of-6", "Err(validator signature outside declared support)", &res(&r),
                matches!(&r, Err(e) if e.to_string().contains("outside declared support")));
            // E06 stronger amendment quorum (6) is preserved: 5 approvals refused, 6 accepted.
            let b = fee_batch(&n, 6);
            let p = approvals(&n, &n.state, &b, R);
            let five_batch = with(&b, p[..5].to_vec());
            let five = verify_at(&n.g, &n.state, &n.r, &five_batch, R, &n.parent);
            row("E06a quorum6 5of6", "Err(invalid validator decision quorum)", &res(&five),
                matches!(&five, Err(e) if e.to_string().contains("invalid validator decision quorum")));
            let six_batch = with(&b, p.clone());
            let six = verify_at(&n.g, &n.state, &n.r, &six_batch, R, &n.parent);
            row("E06b quorum6 6of6", "Ok(Some)", &res(&six), matches!(six, Ok(Some(_))));
            TEST_RELEASE.set(None);
        }

        #[test]
        fn review_pr859_release_scope_roster() {
            let n = net();
            let b = fee_batch(&n, 5);
            // E07 release-1 vs release height (TEST_RELEASE = 2999).
            let p_before = approvals(&n, &n.state, &b, R - 1);
            let signed_before = with(&b, p_before);
            let r = verify_at(&n.g, &n.state, &n.r, &signed_before, R - 1, &n.parent);
            row("E07a release-1 with decision", "Err(validator decisions require the finalized parent)", &res(&r),
                matches!(&r, Err(e) if e.to_string().contains("validator decisions require the finalized parent")));
            let r = verify_at(&n.g, &n.state, &n.r, &b, R - 1, &n.parent);
            println!("EDGE E07b info release-1 without decision (legacy path) got={}", res(&r));
            let r = verify_at(&n.g, &n.state, &n.r, &b, R, &n.parent);
            row("E07c release without decision", "Err(missing validator decision)", &res(&r),
                matches!(&r, Err(e) if e.to_string().contains("missing validator decision")));
            let signed = with(&b, approvals(&n, &n.state, &b, R));
            let r = verify_at(&n.g, &n.state, &n.r, &signed, R, &n.parent);
            row("E07d release with decision", "Ok(Some)", &res(&r), matches!(r, Ok(Some(_))));
            let r = verify_at(&n.g, &n.state, &n.r, &signed, R + 1, &n.parent);
            row("E07e decision signed for 2999 at 3000", "Err", &res(&r), r.is_err());
            let mut s = n.state.clone();
            let got = exec(&n, &mut s, &signed_before, R - 1, None);
            row("E07f execute release-1, batch carries decision, no permit", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 0);
            let mut s = n.state.clone();
            let got = exec(&n, &mut s, &b, R, None);
            row("E07g execute at release, no decision, no permit", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 0);
            // E08 policy scope: an authority-mode amendment inside a validator decision.
            match ratify(&n, GOVERNANCE_KIND_AUTHORITY_MODE, 1, n.ids.clone(), 5) {
                Err(e) => println!("EDGE E08 info: authority_mode amendment not ratifiable here: {e}"),
                Ok(a) => {
                    let fee = b.amendments[0].clone();
                    let mixed = batch(&n, vec![fee, a]);
                    let signed = with(&mixed, approvals(&n, &n.state, &mixed, R));
                    let r = verify_at(&n.g, &n.state, &n.r, &signed, R, &n.parent);
                    row("E08 authority_mode in decision", "Err(invalid policy decision scope)", &res(&r),
                        matches!(&r, Err(e) if e.to_string().contains("invalid policy decision scope")));
                }
            }
            // E09 roster: governance active set in a different order than the epoch roster.
            let mut s = n.state.clone();
            let mut rev = n.ids.clone();
            rev.reverse();
            s.active_validators = rev;
            s.active_validator_count = n.ids.len() as _;
            let signed = with(&b, approvals(&n, &s, &b, R));
            let r = verify_at(&n.g, &s, &n.r, &signed, R, &n.parent);
            row("E09 active set reordered vs epoch", "Err", &res(&r), r.is_err());
            TEST_RELEASE.set(None);
        }

        #[test]
        fn review_pr859_permit_reuse() {
            let n = net();
            let base = fee_batch(&n, 5);
            let b = with(&base, approvals(&n, &n.state, &base, R));
            let other = {
                let a = ratify(&n, postfiat_types::GOVERNANCE_KIND_REQUIRE_MEMO_V2_ACTIVATION_HEIGHT, 3020, n.ids.clone(), 5).unwrap();
                let o = batch(&n, vec![a]);
                with(&o, approvals(&n, &n.state, &o, R))
            };
            // E10 control: the permit for exactly this batch, state and height executes once.
            let mut s = n.state.clone();
            let v = verify_at(&n.g, &s, &n.r, &b, R, &n.parent).unwrap();
            let got = exec(&n, &mut s, &b, R, v);
            row("E10 control same batch/nonce/height", "accepted_all=true nonce=1",
                &format!("{got} nonce={}", s.profile_governance_nonce),
                got.starts_with("accepted_all=true") && s.profile_governance_nonce == 1);
            // E11 the same permit cannot be minted again for the next nonce (replay of the executed batch).
            let r = verify_at(&n.g, &s, &n.r, &b, R, &n.parent);
            row("E11 re-verify after execution", "Err", &res(&r), r.is_err());
            // E12 permit for batch A, executed with a byte-identical clone of A (different address).
            let mut s = n.state.clone();
            let v = verify_at(&n.g, &s, &n.r, &b, R, &n.parent).unwrap();
            let clone = b.clone();
            let got = exec(&n, &mut s, &clone, R, v);
            row("E12 permit(A) + clone of A", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 0);
            // E13 permit for batch A, executed with a different signed batch B.
            let mut s = n.state.clone();
            let v = verify_at(&n.g, &s, &n.r, &b, R, &n.parent).unwrap();
            let got = exec(&n, &mut s, &other, R, v);
            row("E13 permit(A) + batch B", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 0);
            // E14 permit minted at nonce 0, state already advanced to nonce 1.
            let mut s = n.state.clone();
            let v = verify_at(&n.g, &n.state, &n.r, &b, R, &n.parent).unwrap();
            s.profile_governance_nonce = 1;
            let got = exec(&n, &mut s, &b, R, v);
            row("E14 permit(nonce 0) at nonce 1", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 1);
            // E15 permit minted for height 2999 used at height 3000.
            let mut s = n.state.clone();
            let v = verify_at(&n.g, &s, &n.r, &b, R, &n.parent).unwrap();
            let got = exec(&n, &mut s, &b, R + 1, v);
            row("E15 permit(h 2999) at h 3000", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 0);
            // E16 a batch whose witness was stripped after verification (permit present, field absent).
            let mut s = n.state.clone();
            let v = verify_at(&n.g, &s, &n.r, &b, R, &n.parent).unwrap();
            let mut stripped = b.clone();
            stripped.validator_decision_v1 = None;
            let got = exec(&n, &mut s, &stripped, R, v);
            row("E16 permit(A) + A without witness", "accepted_all=false", &got,
                got.starts_with("accepted_all=false") && s.profile_governance_nonce == 0);
            TEST_RELEASE.set(None);
        }
    }
