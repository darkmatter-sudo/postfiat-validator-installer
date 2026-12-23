    /// Review of PR #886, not part of the PR. Close-pruning that keeps the
    /// input entries (the PR's safe variant, same `compact_lanes` filter)
    /// still drops the lock's `ord|`, `term|` and `termh|` entries. Each
    /// refusal is checked before pruning (control) and after.
    #[test]
    fn review_pr886_kept_inputs_still_lose_the_lock_entries() {
        let paid = order("coin-r886", 1, "alice"); // closes at 10
        let lock = paid.recovery.lock_id.clone();
        let digest = postfiat_execution::fastpay_transfer_order_digest_v3(&paid);
        let confirmed = types::FastPayRecoveryDecisionV1::Confirmed {
            order_digest: digest.clone(),
            certificate_digest: "c".repeat(96),
        };
        let cancelled = || Some(types::FastPayRecoveryDecisionV1::Cancelled);
        let verdict = |answer: Result<(), String>| match answer {
            Ok(()) => "SIGNED".to_string(),
            Err(error) => error,
        };
        let refused = |answer: Result<(), String>| verdict(answer).contains("validator_signer_double_sign");
        let d = Directory::new();
        let guard = d.open(true);
        vote(&guard, &paid).unwrap();
        // ack first: once the lock is signed cancelled, the cancel check would refuse it instead
        let ack_other = verdict(sign_ack(&guard, &ack(&lock, &"f".repeat(96), 'c')));
        sign_status(&guard, &status(&lock, cancelled(), 12)).unwrap();
        let control = [
            ack_other,
            verdict(vote(&guard, &paid)),
            verdict(sign_status(&guard, &status(&lock, Some(confirmed.clone()), 13))),
        ];
        for (what, answer) in ["ack-other-digest", "re-vote-cancelled", "confirm-after-cancel"].iter().zip(&control) {
            println!("REVIEW886 before pruning {what}: {answer}");
            assert!(answer.contains("validator_signer_double_sign"), "{answer}");
        }
        drop(guard);
        compact_lanes(&d.state(), |key, value| {
            let of_closed_lock = value == lock || key.ends_with(lock.as_str());
            !of_closed_lock || key.starts_with("input|")
        });
        let guard = d.open(false);
        println!("REVIEW886 entries after pruning = {}", guard.fastpay_entries());
        assert_eq!(guard.fastpay_entries(), 1);
        assert!(refused(vote(&guard, &order("coin-r886", 1, "mallory"))));
        let after = [
            verdict(sign_ack(&guard, &ack(&lock, &"f".repeat(96), 'c'))),
            verdict(vote(&guard, &paid)),
            verdict(sign_status(&guard, &status(&lock, Some(confirmed.clone()), 13))),
        ];
        for (what, answer) in ["ack-other-digest", "re-vote-cancelled", "confirm-after-cancel"].iter().zip(&after) {
            println!("REVIEW886 after pruning {what}: {answer}");
            assert_eq!(answer, "SIGNED");
        }
    }

