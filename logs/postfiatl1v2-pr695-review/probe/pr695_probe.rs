
// Scratch probe for postfiatorg/postfiatl1v2 PR #695 (not pushed upstream).
// Appended to crates/node/src/tests/replicated_state_activation.rs of throwaway
// copies of the PR head and of the base (RED). Each probe prints one line
//   PROBE <name> expected=<...> actual=<...> ok|FAIL
// and the test fails at the end if any line is FAIL.
//   P1 activation at the prune boundary (activation 2, prune to 2): v2 branch, node readable
//   P2 activation above the boundary (activation 3, prune to 2): v1 branch, node readable
//   P3 checkpoint carrying the v1 root above the activation: refused (root mismatch)
//   P4 checkpoint with an empty ordered_batches prefix: refused (prefix length) before the root check
//   P5 checkpoint with a tampered state root: refused (root mismatch)
//   P6 re-prune to the same height: removes nothing; checkpoint, height and root unchanged
mod pr695_probe {
    use super::*;

    struct Node {
        dir: PathBuf,
        tip_root: String,
    }

    /// One-validator node with the given activation height and three transfer blocks.
    fn node(label: &str, activation: u64) -> Node {
        let dir = unique_test_dir(label);
        let mut genesis = Genesis::try_new_with_validator_count(label, 1).expect("genesis");
        genesis.ordered_history_v2_activation_height = Some(activation);
        genesis.validate().expect("validate genesis");
        lifecycle_queries::init_with_genesis(dir.clone(), "validator-0".to_owned(), genesis)
            .expect("init");
        for index in 0..3 {
            let batch_file = dir.join(format!("probe-{index}.batch.json"));
            create_transfer_batch(BatchTransferOptions {
                data_dir: dir.clone(),
                key_file: None,
                to: format!("pfprobe695x{index}00000000000000000000"),
                amount: ACCOUNT_RESERVE + 15,
                batch_file: batch_file.clone(),
            })
            .expect("transfer batch");
            let receipts = apply_batch(ApplyBatchOptions {
                data_dir: dir.clone(),
                batch_file,
                certificate_file: None,
            })
            .expect("apply batch");
            assert!(receipts[0].accepted, "{receipts:?}");
        }
        let tip = NodeStore::new(&dir).read_chain_tip().expect("tip");
        assert_eq!(tip.height, 3);
        Node {
            dir,
            tip_root: tip.state_root,
        }
    }

    fn prune_to(dir: &Path, height: u64) -> io::Result<HistoryPruneReport> {
        let handoff = dir.join(format!("probe-handoff-1-{height}.json"));
        if !handoff.exists() {
            create_history_archive_handoff(HistoryArchiveHandoffCreateOptions {
                data_dir: dir.to_path_buf(),
                from_height: 1,
                to_height: height,
                archive_uri: None,
                output_file: handoff.clone(),
                overwrite: false,
            })?;
        }
        let mut options = HistoryOptions::with_defaults(dir.to_path_buf());
        options.retain_recent_blocks = 0;
        options.minimum_replay_window_blocks = 0;
        options.prune_up_to_height = Some(height);
        options.archive_handoff_file = Some(handoff);
        history_prune(options)
    }

    /// "ok h=<height> root=<same|DIFF> verify=<bool> metrics=ok" or the first error.
    fn readable(dir: &Path, want_root: &str) -> String {
        let opts = || NodeOptions {
            data_dir: dir.to_path_buf(),
        };
        let s = match status(opts()) {
            Ok(s) => s,
            Err(e) => return format!("status-err:{e}"),
        };
        let v = match verify_blocks(opts()) {
            Ok(v) => v.verified,
            Err(e) => return format!("verify-err:{e}"),
        };
        if let Err(e) = metrics(opts()) {
            return format!("metrics-err:{e}");
        }
        let same = if s.state_root == want_root { "same" } else { "DIFF" };
        format!("ok h={} root={same} verify={v} metrics=ok", s.block_height)
    }

    fn line(failures: &mut u32, name: &str, expected: &str, actual: &str) {
        let ok = actual.starts_with(expected);
        if !ok {
            *failures += 1;
        }
        println!(
            "PROBE {name} expected={expected} actual={actual} {}",
            if ok { "ok" } else { "FAIL" }
        );
    }

    /// Export a snapshot of `dir`, rewrite its checkpoint with `mutate` (checkpoint hash and
    /// manifest entry recomputed, as a tamperer would), import it into an empty dir.
    fn import_mutated(dir: &Path, label: &str, mutate: impl Fn(&mut HistoryCheckpointState)) -> String {
        let store = NodeStore::new(dir);
        let checkpoint = read_history_checkpoint_state_optional(&store)
            .expect("read checkpoint")
            .expect("checkpoint present");
        let snapshot_dir = unique_test_dir(&format!("{label}-snap"));
        export_snapshot(SnapshotExportOptions {
            data_dir: dir.to_path_buf(),
            snapshot_dir: snapshot_dir.clone(),
        })
        .expect("export snapshot");
        let mut tampered = checkpoint.clone();
        mutate(&mut tampered);
        tampered.checkpoint_hash.clear();
        tampered.checkpoint_hash = hash_hex(
            "postfiat.history_checkpoint.v2",
            &serde_json::to_vec(&tampered).expect("encode"),
        );
        let bytes = serde_json::to_vec_pretty(&Some(tampered)).expect("encode file");
        let manifest_path = snapshot_dir.join(SNAPSHOT_MANIFEST_FILE);
        let mut manifest: postfiat_types::SnapshotManifest =
            serde_json::from_slice(&std::fs::read(&manifest_path).expect("read manifest"))
                .expect("parse manifest");
        let entry = manifest
            .files
            .iter_mut()
            .find(|file| file.name == HISTORY_CHECKPOINT_FILE)
            .expect("manifest lists the checkpoint");
        entry.hash_hex = hash_hex("postfiat.snapshot.file.v1", &bytes);
        entry.bytes = bytes.len() as u64;
        std::fs::write(snapshot_dir.join(HISTORY_CHECKPOINT_FILE), bytes).expect("write");
        std::fs::write(
            &manifest_path,
            serde_json::to_vec_pretty(&manifest).expect("encode manifest"),
        )
        .expect("write manifest");
        let target = unique_test_dir(&format!("{label}-import"));
        let out = match import_snapshot(SnapshotImportOptions {
            data_dir: target.clone(),
            snapshot_dir: snapshot_dir.clone(),
            node_id: None,
        }) {
            Ok(r) => format!("imported h={}", r.block_height),
            Err(e) => format!("refused:{e}"),
        };
        let _ = std::fs::remove_dir_all(snapshot_dir);
        let _ = std::fs::remove_dir_all(target);
        out
    }

    #[test]
    fn pr695_probe() {
        let mut failures = 0;

        // P1: activation exactly at the boundary takes the v2 branch (`>=`).
        let p1 = node("pr695-probe-p1", 2);
        let r = prune_to(&p1.dir, 2).map(|r| format!("pruned={}", r.pruned));
        line(&mut failures, "P1-prune(act=2,to=2)", "pruned=true", &r.unwrap_or_else(|e| format!("err:{e}")));
        line(&mut failures, "P1-readable", "ok h=3 root=same verify=true", &readable(&p1.dir, &p1.tip_root));

        // P2: activation above the boundary keeps the v1 branch.
        let p2 = node("pr695-probe-p2", 3);
        let r = prune_to(&p2.dir, 2).map(|r| format!("pruned={}", r.pruned));
        line(&mut failures, "P2-prune(act=3,to=2)", "pruned=true", &r.unwrap_or_else(|e| format!("err:{e}")));
        line(&mut failures, "P2-readable", "ok h=3 root=same verify=true", &readable(&p2.dir, &p2.tip_root));

        // P3-P6 on a node activated at 1 and pruned to 2.
        let n = node("pr695-probe-p36", 1);
        let r = prune_to(&n.dir, 2).map(|r| format!("pruned={}", r.pruned));
        line(&mut failures, "P3-6-setup-prune(act=1,to=2)", "pruned=true", &r.unwrap_or_else(|e| format!("err:{e}")));
        let store = NodeStore::new(&n.dir);
        let genesis = store.read_genesis().expect("genesis");

        // control: an unmodified checkpoint (hash recomputed the same way) imports
        line(&mut failures, "P3-5-control-unmodified", "imported h=3", &import_mutated(&n.dir, "pr695-probe-ctl", |_| {}));

        let g = genesis.clone();
        line(
            &mut failures,
            "P3-v1-root-above-activation",
            "refused:history checkpoint state root mismatch",
            &import_mutated(&n.dir, "pr695-probe-p3", move |c| {
                c.checkpoint_state_root =
                    replicated_state_root(&g, &c.governance, &c.ledger, &c.ordered_batches, &c.shielded, &c.bridge)
                        .expect("v1 root");
            }),
        );
        line(
            &mut failures,
            "P4-empty-ordered-batches",
            "refused:history checkpoint ordered batch prefix length does not match pruned height",
            &import_mutated(&n.dir, "pr695-probe-p4", |c| c.ordered_batches.clear()),
        );
        line(
            &mut failures,
            "P5-tampered-root",
            "refused:history checkpoint state root mismatch",
            &import_mutated(&n.dir, "pr695-probe-p5", |c| {
                let last = c.checkpoint_state_root.pop().expect("non-empty root");
                c.checkpoint_state_root.push(if last == '0' { '1' } else { '0' });
            }),
        );

        // P6: re-prune to the same height.
        let before = read_history_checkpoint_state_optional(&store).expect("read").expect("present");
        let r = prune_to(&n.dir, 2);
        let after = read_history_checkpoint_state_optional(&store).expect("read").expect("present");
        let second = match r {
            Ok(r) => format!("ok pruned={} blocks={}", r.pruned, r.pruned_block_count),
            Err(e) => format!("refused:{e}"),
        };
        println!("PROBE P6-second-prune-result {second}");
        let removed_nothing = !second.starts_with("ok pruned=true") || second.ends_with("blocks=0");
        line(
            &mut failures,
            "P6-reprune-removes-nothing",
            "true",
            &removed_nothing.to_string(),
        );
        line(
            &mut failures,
            "P6-checkpoint-unchanged",
            "true",
            &(before.checkpoint_hash == after.checkpoint_hash && after.pruned_up_to_height == 2).to_string(),
        );
        line(&mut failures, "P6-readable", "ok h=3 root=same verify=true", &readable(&n.dir, &n.tip_root));

        for dir in [p1.dir, p2.dir, n.dir] {
            let _ = std::fs::remove_dir_all(dir);
        }
        println!("PROBE RESULT failures={failures}");
        assert_eq!(failures, 0, "probe failures");
    }
}
