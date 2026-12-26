    // ---- review-only edge rows for PR #858 (darkmatter-sudo); every row prints the compared raw values ----
    #[cfg(feature = "new-devnet-accounts")]
    mod review_pr858_edges {
        use super::fixture;
        use super::super::*;
        use postfiat_types::root_accounts::ChainHash;

        fn r(x: &io::Result<()>) -> String {
            match x {
                Ok(()) => "ok".into(),
                Err(e) => format!("err({e})"),
            }
        }

        fn setup() -> (Genesis, Vec<fixture::ValidatorKeys>, ValidatorEpoch) {
            let mut g = Genesis::for_new_chain(TESTNET_CHAIN, 6);
            g.root_account_hash = Some(ChainHash::Sha3_384);
            g.ledger_engine_activation_height = Some(1);
            g.ledger_engine_row_version = Some(1);
            g.ordered_history_v2_activation_height = Some(1);
            g.replicated_state_v2_activation_height = Some(0);
            g.governance_bft_quorum_v1_activation_height = Some(1);
            g.block_clock_activation_height = Some(1);
            let (_, keys) = fixture::register(&mut g).unwrap();
            let epoch = g.validator_profile.as_ref().unwrap().epoch_at(&[], 10).unwrap();
            (g, keys, epoch)
        }

        fn sign_all(s: &Statement, keys: &[fixture::ValidatorKeys]) -> Vec<Approval> {
            keys.iter()
                .enumerate()
                .map(|(i, (key, _, _))| Approval {
                    position: i as u16,
                    signature: bytes_to_hex(
                        &postfiat_crypto_provider::signature::sign(
                            key.scheme,
                            &key.private_key,
                            CONTEXT,
                            &s.message(i as u16).unwrap(),
                        )
                        .unwrap(),
                    ),
                })
                .collect()
        }

        fn st<'e>(g: &Genesis, s: &GovernanceState, h: u64, p: &str, e: &'e ValidatorEpoch, pu: Purpose)
            -> io::Result<Statement<'e>> {
            Statement::new(g, s, h, p, &GovernanceActionBatch::new("test", vec![]), e, pu)
        }

        #[test]
        fn review_pr858_edges() {
            println!(); // libtest prints 'test <name> ... ' without a newline under --nocapture
            let (g, keys, epoch) = setup();
            let state = GovernanceState::new(6);
            let parent = "ab".repeat(48);
            let base = st(&g, &state, 10, &parent, &epoch, Purpose::Approve).unwrap();
            let proofs = sign_all(&base, &keys);
            let n = epoch.members.len();
            println!("EDGE E00 n={n} bft_quorum_threshold(n)={:?} scheme={:?} digest={}",
                bft_quorum_threshold(n), epoch.scheme.algorithm_id(), bytes_to_hex(&base.digest));
            assert_eq!(n, 6);

            // E01-E03 quorum boundaries: (signatures, minimum) -> result
            for minimum in [0usize, 4, 5, 6, 7] {
                for k in [0usize, 4, 5, 6] {
                    let got = base.verify(&proofs[..k], minimum);
                    let want = k >= 5usize.max(minimum) && k <= n;
                    println!("EDGE E01 sigs={k} minimum={minimum} q=max(5,{minimum})={} got={} want_ok={want}",
                        5usize.max(minimum), r(&got));
                    assert_eq!(got.is_ok(), want);
                }
            }
            // E04 order: positions must strictly increase
            let mut swapped = proofs.clone();
            swapped.swap(0, 1);
            let got = base.verify(&swapped, 0);
            println!("EDGE E04 positions={:?} got={}", swapped.iter().map(|a| a.position).collect::<Vec<_>>(), r(&got));
            assert!(got.is_err());
            // E05 duplicate position (same proof twice) inside a 5-of-6 subset
            let dup = vec![proofs[0].clone(), proofs[0].clone(), proofs[2].clone(), proofs[3].clone(), proofs[4].clone()];
            let got = base.verify(&dup, 0);
            println!("EDGE E05 positions={:?} got={}", dup.iter().map(|a| a.position).collect::<Vec<_>>(), r(&got));
            assert!(got.is_err());
            // E06 member 0's signature relabelled as position 1 (position is bound into the message)
            let mut moved = proofs.clone();
            moved[1].signature = proofs[0].signature.clone();
            let got = base.verify(&moved, 0);
            println!("EDGE E06 pos1.sig==pos0.sig:{} got={}", moved[1].signature == proofs[0].signature, r(&got));
            assert!(got.is_err());
            // E07 position outside the roster (and more signatures than members)
            let mut extra = proofs.clone();
            extra.push(Approval { position: 6, signature: proofs[5].signature.clone() });
            let got = base.verify(&extra, 0);
            println!("EDGE E07 len={} n={n} last_pos=6 got={}", extra.len(), r(&got));
            assert!(got.is_err());
            let mut oob = proofs[..5].to_vec();
            oob[4].position = 6;
            let got = base.verify(&oob, 0);
            println!("EDGE E07b positions={:?} got={}", oob.iter().map(|a| a.position).collect::<Vec<_>>(), r(&got));
            assert!(got.is_err());
            // E08 uppercase hex signature (same bytes) and E09 wrong length
            let mut upper = proofs.clone();
            upper[0].signature = upper[0].signature.to_uppercase();
            let got = base.verify(&upper, 0);
            println!("EDGE E08 sig0_prefix={} got={}", &upper[0].signature[..16], r(&got));
            assert!(got.is_err());
            for cut in [2usize, 1] {
                let mut short = proofs.clone();
                let l = short[0].signature.len();
                short[0].signature.truncate(l - cut);
                let got = base.verify(&short, 0);
                println!("EDGE E09 sig_hex_len={} want={} got={}", short[0].signature.len(),
                    2 * epoch.scheme.signature_len(), r(&got));
                assert!(got.is_err());
            }
            let mut flipped = proofs.clone();
            let last = flipped[0].signature.pop().unwrap();
            flipped[0].signature.push(if last == '0' { '1' } else { '0' });
            let got = base.verify(&flipped, 0);
            println!("EDGE E10 sig0 last hex char {last}->{} got={}", flipped[0].signature.chars().last().unwrap(), r(&got));
            assert!(got.is_err());

            // E11 statement-field changes the PR test does not vary; each prints both digests
            let mut pv = g.clone();
            pv.protocol_version += 1;
            let mut mode = state.clone();
            mode.authority_mode += 1;
            let mut num = ValidatorEpoch { number: epoch.number, scheme: epoch.scheme, members: epoch.members.clone() };
            num.number += 1;
            let mut roster = ValidatorEpoch { number: epoch.number, scheme: epoch.scheme, members: epoch.members.clone() };
            let k4 = roster.members[4].link_key.clone();
            roster.members[4].link_key = std::mem::replace(&mut roster.members[5].link_key, k4);
            let rows: Vec<(&str, io::Result<Statement>)> = vec![
                ("protocol_version+1", st(&pv, &state, 10, &parent, &epoch, Purpose::Approve)),
                ("authority_mode+1", st(&g, &mode, 10, &parent, &epoch, Purpose::Approve)),
                ("epoch.number+1", st(&g, &state, 10, &parent, &num, Purpose::Approve)),
                ("roster link_keys of members 4 and 5 swapped", st(&g, &state, 10, &parent, &roster, Purpose::Approve)),
            ];
            for (what, s) in rows {
                let s = s.unwrap();
                let got = s.verify(&proofs, 0);
                println!("EDGE E11 {what}: base_digest={} changed_digest={} got={}",
                    bytes_to_hex(&base.digest), bytes_to_hex(&s.digest), r(&got));
                assert_ne!(base.digest, s.digest);
                assert!(got.is_err());
            }
            // E11b an unsorted roster is refused before any digest is formed
            let mut unsorted = ValidatorEpoch { number: epoch.number, scheme: epoch.scheme, members: epoch.members.clone() };
            unsorted.members.swap(0, 1);
            let got = st(&g, &state, 10, &parent, &unsorted, Purpose::Approve).map(|_| ());
            println!("EDGE E11b roster ids swapped 0<->1 got={}", r(&got));
            assert!(got.is_err());
            // E12 replay: identical inputs give identical digests (determinism), a signature set is not portable
            let again = st(&g, &state, 10, &parent, &epoch, Purpose::Approve).unwrap();
            println!("EDGE E12 same inputs digest_a={} digest_b={} verify={}",
                bytes_to_hex(&base.digest), bytes_to_hex(&again.digest), r(&again.verify(&proofs, 0)));
            assert_eq!(base.digest, again.digest);

            // E13 nonce limit
            for nonce in [u64::MAX - 1, u64::MAX] {
                let mut s = state.clone();
                s.profile_governance_nonce = nonce;
                let got = st(&g, &s, 10, &parent, &epoch, Purpose::Approve).map(|_| ());
                println!("EDGE E13 profile_governance_nonce={nonce} got={}", r(&got));
                assert_eq!(got.is_ok(), nonce < u64::MAX);
            }
            // E14 height limits (no upper bound in Statement::new)
            for h in [0u64, 1, u64::MAX] {
                let got = st(&g, &state, h, &parent, &epoch, Purpose::Approve).map(|_| ());
                println!("EDGE E14 height={h} got={}", r(&got));
                assert_eq!(got.is_ok(), h != 0);
            }
            // E15 parent shape
            let up = "AB".repeat(48);
            let p95 = "a".repeat(95);
            let p97 = "a".repeat(97);
            let p94 = "ab".repeat(47);
            let zz = "zz".repeat(48);
            for (what, p) in [("uppercase96", up.as_str()), ("len95", p95.as_str()), ("len97", p97.as_str()),
                ("len94", p94.as_str()), ("nonhex96", zz.as_str()), ("empty", "")] {
                let got = st(&g, &state, 10, p, &epoch, Purpose::Approve).map(|_| ());
                println!("EDGE E15 parent={what} len={} got={}", p.len(), r(&got));
                assert!(got.is_err());
            }
            // E16 missing root hash
            let mut nohash = g.clone();
            nohash.root_account_hash = None;
            let got = st(&nohash, &state, 10, &parent, &epoch, Purpose::Approve).map(|_| ());
            println!("EDGE E16 root_account_hash=None got={}", r(&got));
            assert!(got.is_err());
            // E17 message layout: digest(48) || position u16 BE || validator_id bytes
            for pos in [0u16, 5] {
                let m = base.message(pos).unwrap();
                let id = &epoch.members[usize::from(pos)].validator_id;
                println!("EDGE E17 pos={pos} msg_len={} = 48+2+{} pos_bytes={} id_suffix_ok={}",
                    m.len(), id.len(), bytes_to_hex(&m[48..50]), &m[50..] == id.as_bytes());
                assert_eq!(m.len(), 50 + id.len());
                assert_eq!(&m[48..50], &pos.to_be_bytes());
            }
            let got = base.message(6).map(|_| ());
            println!("EDGE E17b pos=6 got={}", r(&got));
            assert!(got.is_err());
        }

        #[test]
        fn review_pr858_release_and_compact_threshold() {
            println!(); // libtest prints 'test <name> ... ' without a newline under --nocapture
            // E18 release selection boundaries (selected() is private; RELEASE is None at head)
            for (h, rel) in [(0u64, Some(0u64)), (u64::MAX, Some(0)), (0, Some(1)), (1, Some(1)), (u64::MAX, Some(u64::MAX))] {
                let got = selected(TESTNET_CHAIN, TESTNET_GENESIS, h, rel);
                println!("EDGE E18 height={h} release={rel:?} selected={got}");
                assert_eq!(got, rel.is_some_and(|x| x != 0 && h >= x));
            }
            let g = Genesis::for_new_chain(TESTNET_CHAIN, 6);
            println!("EDGE E18b RELEASE={RELEASE:?} active(for_new_chain, u64::MAX)={}", active(&g, u64::MAX));
            assert!(!active(&g, u64::MAX));
            // E19 compact certificate quorum: old literal vs the shared helper
            for n in [1usize, 2, 3, 4, 5, 6, 7, 10, 100] {
                let old = n * 2 / 3 + 1;
                let new = bft_quorum_threshold(n).unwrap();
                println!("EDGE E19 n={n} old=n*2/3+1={old} bft_quorum_threshold={new}");
                assert_eq!(old, new);
            }
            let zero = bft_quorum_threshold(0);
            println!("EDGE E19b n=0 old=0*2/3+1={} bft_quorum_threshold={zero:?}", 0 * 2 / 3 + 1);
            assert!(zero.is_err());
            let big = usize::MAX / 2 + 1;
            println!("EDGE E19c n=usize::MAX/2+1 old_checked_mul={:?} bft_quorum_threshold={:?}",
                big.checked_mul(2), bft_quorum_threshold(big));
            assert!(bft_quorum_threshold(big).is_err());
        }
    }
