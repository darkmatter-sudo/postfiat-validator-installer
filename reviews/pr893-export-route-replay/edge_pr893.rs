//! Review-only edge rows for postfiatorg/postfiatl1v2 PR #893 (darkmatter-sudo, AI-assisted review).
//! Not part of the PR. Copied to crates/node/src/review_pr893_edges.rs of a scratch copy and included at the end of pfusdc_tier4.rs by
//! `#[cfg(test)] #[path = "review_pr893_edges.rs"] mod review_pr893_edges;`.
//! Reads the chain the PR's ignored receipt test writes with PFTL_EXPORT_V2_FIXTURE_DIR
//! (PR893_FIXTURE = that dir) and edits only copies of it. Every row prints the raw values it compares.
use super::*;

struct Fixture {
    root: PathBuf,
    chain: PathBuf,
    base: String,
    exports: Vec<serde_json::Value>,
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).expect("create directory");
    for entry in std::fs::read_dir(from).expect("read directory") {
        let entry = entry.expect("directory entry");
        let target = to.join(entry.file_name());
        if entry.file_type().expect("file type").is_dir() {
            copy_dir(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).expect("copy file");
        }
    }
}

fn fixture() -> Fixture {
    let root = PathBuf::from(std::env::var("PR893_FIXTURE").expect("PR893_FIXTURE"));
    let names: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.join("exports.json")).expect("exports.json"))
            .expect("exports json");
    Fixture {
        chain: root.join("chain"),
        base: names["base_route_config"].as_str().expect("base").to_string(),
        exports: names["exports"].as_array().expect("exports").clone(),
        root,
    }
}

impl Fixture {
    /// A fresh copy of the chain under `edges/<name>`, edited by `edit`.
    fn copy(&self, name: &str, edit: impl FnOnce(&NodeStore)) -> PathBuf {
        let dir = std::env::var("PR893_SCRATCH")
            .map(PathBuf::from)
            .unwrap_or_else(|_| self.root.join("edges"))
            .join(name);
        let _ = std::fs::remove_dir_all(&dir);
        copy_dir(&self.chain, &dir);
        edit(&NodeStore::new(&dir));
        dir
    }
    fn packet(&self, which: usize) -> String {
        self.exports[which]["packet_hash"].as_str().unwrap().to_string()
    }
    fn input(
        &self,
        dir: &Path,
        which: usize,
    ) -> io::Result<postfiat_pftl_uniswap_proofs::v2::ExportProofInput> {
        pftl_uniswap_export_proof_input(PftlUniswapExportProofInputOptions {
            data_dir: dir.to_path_buf(),
            packet_hash: self.packet(which),
            prior_checkpoint_block_id: self.exports[which]["prior_checkpoint_v2"]
                .as_str()
                .unwrap()
                .to_string(),
            base_route_config_digest: self.base.clone(),
        })
    }
    fn receipt(&self, dir: &Path, which: usize) -> PftlUniswapConsensusReceipt {
        let packet = self.packet(which);
        NodeStore::new(dir)
            .read_ledger()
            .expect("ledger")
            .pftl_uniswap_receipts
            .iter()
            .find(|r| r.transition == "export_debit" && r.packet_hash.as_deref() == Some(&packet))
            .cloned()
            .expect("export receipt")
    }
}

/// `ok route_hash=<hash of witness.route_state_after> guest=<ok N bytes|err>` or `err(<message>)`.
fn show(result: &io::Result<postfiat_pftl_uniswap_proofs::v2::ExportProofInput>) -> String {
    match result {
        Ok(input) => {
            let value = serde_json::to_value(input).expect("json");
            let route: PftlUniswapConsensusRouteState =
                serde_json::from_value(value["witness"]["route_state_after"].clone()).expect("route");
            format!(
                "ok route_hash={} guest={}",
                pftl_uniswap_route_state_hash(&route),
                input
                    .verify()
                    .map(|v| format!("ok({} bytes)", v.len()))
                    .unwrap_or_else(|e| format!("err({e})"))
            )
        }
        Err(error) => format!("err({error})"),
    }
}

/// The claim each row asserts: `show` starts with `ok route_hash=<receipt hash> guest=ok(`.
fn assert_ok(row: &str, shown: &str, receipt_hash: &str) {
    let want = format!("ok route_hash={receipt_hash} guest=ok(");
    assert!(shown.starts_with(&want), "{row}: want prefix {want:?}, got {shown:?}");
}

fn assert_err(row: &str, shown: &str, want: &str) {
    assert!(shown.starts_with("err(") && shown.contains(want), "{row}: want err containing {want:?}, got {shown:?}");
}

const REPLAY_FAILED: &str = "the route has changed since the export and the archive replay failed (block ";
const NO_MATCH: &str = "the archive replay does not reproduce the route state of the export receipt";

fn drop_archived(store: &NodeStore, height: u64) {
    let blocks = store.read_blocks().expect("blocks");
    let block = blocks
        .blocks
        .iter()
        .find(|b| b.header.height == height)
        .expect("block");
    let mut archive = store.read_batch_archive().expect("archive");
    let before = archive.batches.len();
    archive.batches.retain(|e| {
        !(e.batch_kind == block.header.batch_kind && e.batch_id == block.header.batch_id)
    });
    store.write_batch_archive(&archive).expect("write archive");
    let after = store.read_batch_archive().expect("archive").batches.len();
    eprintln!(
        "EDGE   drop archive entry height={height} batch_id={} entries {before}->{after} (read back)",
        block.header.batch_id
    );
}

fn export_batch(dir: &Path, height: u64) -> TransactionBatch {
    let store = NodeStore::new(dir);
    let blocks = store.read_blocks().expect("blocks");
    let block = blocks
        .blocks
        .iter()
        .find(|b| b.header.height == height)
        .expect("block");
    let archive = store.read_batch_archive().expect("archive");
    let entry = archive
        .find(&block.header.batch_kind, &block.header.batch_id)
        .expect("archived");
    serde_json::from_str(&entry.payload_json).expect("batch")
}

#[test]
#[ignore = "review-only; needs PR893_FIXTURE from the PR's receipt test"]
fn review_pr893_edge_rows() {
    let f = fixture();
    let chain = f.copy("base", |_| {});
    let heights: Vec<u64> = (0..2).map(|i| f.receipt(&chain, i).block_height).collect();
    let tip = NodeStore::new(&chain)
        .read_blocks()
        .expect("blocks")
        .blocks
        .last()
        .unwrap()
        .header
        .height;
    eprintln!("EDGE fixture tip={tip} export heights={heights:?}");
    assert_eq!(heights.len(), 2);
    assert_eq!(heights[1], heights[0] + 1, "fixture: exports in consecutive blocks");
    let hashes: Vec<String> = (0..2).map(|i| f.receipt(&chain, i).state_after_hash).collect();

    // E0 unchanged copy: both exports pack (baseline for every row below).
    for i in 0..2 {
        let r = f.receipt(&chain, i);
        eprintln!(
            "EDGE E0 export{i} receipt.state_after_hash={} route_id={} height={}",
            r.state_after_hash, r.route_id, r.block_height
        );
        let shown = show(&f.input(&chain, i));
        eprintln!("EDGE E0 export{i} -> {shown}");
        assert_ok(&format!("E0 export{i}"), &shown, &hashes[i]);
    }

    // E1 block-boundary debits: each export's position among its block's asset transactions.
    for (i, h) in heights.iter().enumerate() {
        let batch = export_batch(&chain, *h);
        let ops: Vec<String> = batch
            .asset_transactions
            .iter()
            .enumerate()
            .map(|(n, t)| match &t.unsigned.operation {
                AssetTransactionOperation::PftlUniswapExportDebit(op) => format!(
                    "{n}:ExportDebit(route={},packet_match={})",
                    op.route_id,
                    op.packet_hash == f.packet(i)
                ),
                other => format!(
                    "{n}:{}",
                    format!("{other:?}").split('(').next().unwrap_or("?")
                ),
            })
            .collect();
        eprintln!(
            "EDGE E1 export{i} height={h} transfers={} payments_v2={} asset_txs={} [{}]",
            batch.transactions.len(),
            batch.payments_v2.len(),
            ops.len(),
            ops.join(" ")
        );
    }

    // E2 archive-height boundaries: drop the archive entry at export-1, at the export, at export+1.
    for (i, h) in heights.iter().enumerate() {
        for at in [h - 1, *h, h + 1] {
            if at > tip {
                continue;
            }
            let dir = f.copy(&format!("e2-{i}-{at}"), |s| drop_archived(s, at));
            let shown = show(&f.input(&dir, i));
            eprintln!("EDGE E2 export{i} height={h} dropped={at} -> {shown}");
            let row = format!("E2 export{i} dropped={at}");
            if at > *h {
                assert_ok(&row, &shown, &hashes[i]);
            } else {
                assert_err(&row, &shown, &format!("{REPLAY_FAILED}{at} batch payload is not archived)"));
            }
        }
    }

    // E3 one-byte receipt hash mismatch: flip the last hex digit of state_after_hash.
    for i in 0..2 {
        let dir = f.copy(&format!("e3-{i}"), |s| {
            let mut ledger = s.read_ledger().expect("ledger");
            let packet = f.packet(i);
            let at = ledger
                .pftl_uniswap_receipts
                .iter()
                .position(|r| r.transition == "export_debit" && r.packet_hash.as_deref() == Some(&packet))
                .unwrap();
            let r = &mut ledger.pftl_uniswap_receipts[at];
            let before = r.state_after_hash.clone();
            let mut bytes = before.clone().into_bytes();
            let last = bytes.len() - 1;
            bytes[last] = if bytes[last] == b'0' { b'1' } else { b'0' };
            r.state_after_hash = String::from_utf8(bytes).unwrap();
            let after = r.state_after_hash.clone();
            s.write_ledger(&ledger).expect("write ledger");
            eprintln!("EDGE E3 export{i} state_after_hash {before} -> {after}");
        });
        eprintln!(
            "EDGE E3 export{i} read-back state_after_hash={}",
            f.receipt(&dir, i).state_after_hash
        );
        let shown = show(&f.input(&dir, i));
        eprintln!("EDGE E3 export{i} -> {shown}");
        assert_err(&format!("E3 export{i}"), &shown, NO_MATCH);
    }

    // E4 minted (destination_consumed) and E5 refunded (source_refunded) debits.
    for (row, status) in [
        ("E4", PFTL_UNISWAP_EXPORT_STATUS_DESTINATION_CONSUMED),
        ("E5", PFTL_UNISWAP_EXPORT_STATUS_SOURCE_REFUNDED),
    ] {
        for i in 0..2 {
            let dir = f.copy(&format!("{row}-{i}"), |s| {
                let mut ledger = s.read_ledger().expect("ledger");
                let route = ledger
                    .pftl_uniswap_routes
                    .iter_mut()
                    .find(|r| r.export_packets.contains_key(&f.packet(i)))
                    .unwrap();
                let p = route.export_packets.get_mut(&f.packet(i)).unwrap();
                let before = p.status.clone();
                p.status = status.to_string();
                s.write_ledger(&ledger).expect("write ledger");
                eprintln!("EDGE {row} export{i} status {before} -> {status}");
            });
            let shown = show(&f.input(&dir, i));
            eprintln!("EDGE {row} export{i} -> {shown}");
            assert_err(&format!("{row} export{i}"), &shown, &format!("the export is already settled: {status}"));
        }
    }

    // E6 duplicate packet hash across routes: a clone of the route under a new id, listed first / last.
    for first in [true, false] {
        let dir = f.copy(&format!("e6-{first}"), |s| {
            let mut ledger = s.read_ledger().expect("ledger");
            let mut clone = ledger
                .pftl_uniswap_routes
                .iter()
                .find(|r| r.export_packets.contains_key(&f.packet(0)))
                .unwrap()
                .clone();
            clone.route_id = "review-clone-route".to_string();
            if first {
                ledger.pftl_uniswap_routes.insert(0, clone)
            } else {
                ledger.pftl_uniswap_routes.push(clone)
            }
            s.write_ledger(&ledger).expect("write ledger");
            let ids: Vec<_> = s
                .read_ledger()
                .expect("ledger")
                .pftl_uniswap_routes
                .iter()
                .map(|r| r.route_id.clone())
                .collect();
            eprintln!("EDGE E6 clone_first={first} routes(read back)={ids:?}");
        });
        let shown = show(&f.input(&dir, 0));
        eprintln!("EDGE E6 clone_first={first} export0 -> {shown}");
        if first {
            assert_err("E6 clone first", &shown, "finalized export-debit receipt is unavailable");
        } else {
            assert_ok("E6 clone last", &shown, &hashes[0]);
        }
    }

    // E7 same-block rejected attempt: export1 shares its block with a rejected attempt at the same
    // packet (PR test). Receipt hash vs the hash of the route the replay picked.
    let r = f.receipt(&chain, 1);
    eprintln!(
        "EDGE E7 export1 receipt.state_after_hash={} route_id={}",
        r.state_after_hash, r.route_id
    );
    // Every attempt at the packet in the export's block, executed through its own index on the
    // ledger before the block (the PR's loop, without its break): the route hash each one leaves.
    let store = NodeStore::new(&chain);
    let genesis = store.read_genesis().expect("genesis");
    let mut rows: Vec<(usize, String)> = Vec::new();
    let _ = crate::block_replay_wallet::verify_replayed_blocks_before_payload(
        &store,
        &genesis,
        &store.read_blocks().expect("blocks"),
        &store.read_batch_archive().expect("archive"),
        &store.read_receipts().expect("receipts"),
        crate::block_replay_wallet::RegistryReplayPolicy::Historical,
        &mut |block, archived, governance, ledger, shielded| {
            if block.header.height != r.block_height {
                return Ok(());
            }
            let batch: TransactionBatch = parse_archived_payload(block, archived)?;
            for (last, transaction) in batch.asset_transactions.iter().enumerate() {
                if !matches!(
                    &transaction.unsigned.operation,
                    AssetTransactionOperation::PftlUniswapExportDebit(op)
                        if op.route_id == r.route_id && Some(&op.packet_hash) == r.packet_hash.as_ref()
                ) {
                    continue;
                }
                let through = crate::execution_actions::transparent_batch_through(&genesis, ledger, &batch, last);
                let mut ledger = ledger.clone();
                let executed = crate::execution_actions::execute_transparent_batch_with_limits(
                    &genesis,
                    governance,
                    &mut ledger,
                    &through,
                    block.header.height,
                    asset_execution_compatibility_for_genesis_and_governance(&genesis, governance),
                    shielded,
                    &block.fastpay_pre_state_effects,
                );
                let hash = ledger
                    .pftl_uniswap_route(&r.route_id)
                    .map(pftl_uniswap_route_state_hash)
                    .unwrap_or_else(|| "none".to_string());
                eprintln!(
                    "EDGE E7 export1 attempt index={last} execute={} route_hash={hash} equal_to_receipt={}",
                    if executed.is_ok() { "ok".to_string() } else { format!("{:?}", executed.err()) },
                    hash == r.state_after_hash
                );
                rows.push((last, hash));
            }
            Err(io::Error::other("review: reached the export block"))
        },
    );
    let equal: Vec<usize> = rows.iter().filter(|(_, h)| *h == r.state_after_hash).map(|(i, _)| *i).collect();
    eprintln!("EDGE E7 export1 attempts={} equal_at={equal:?}", rows.len());
    assert_eq!(rows.len(), 2, "E7: two attempts at the packet in one block");
    assert_eq!(equal, vec![1], "E7: only the second (accepted) attempt reproduces the receipt");
    let shown = show(&f.input(&chain, 1));
    eprintln!("EDGE E7 export1 -> {shown}");
    assert_ok("E7 export1", &shown, &r.state_after_hash);

    // E8 transparent_batch_through: cut sizes for every index of export1's block, 0 and one past the end.
    let batch = export_batch(&chain, heights[1]);
    let genesis = NodeStore::new(&chain).read_genesis().expect("genesis");
    let ledger = NodeStore::new(&chain).read_ledger().expect("ledger");
    let n = batch.asset_transactions.len();
    for last in (0..n).chain([n, n + 5]) {
        let through =
            crate::execution_actions::transparent_batch_through(&genesis, &ledger, &batch, last);
        eprintln!(
            "EDGE E8 last={last} of asset_txs={n} root_account_hash={} -> through transfers={} payments_v2={} asset_txs={}",
            genesis.root_account_hash.is_some(),
            through.transactions.len(),
            through.payments_v2.len(),
            through.asset_transactions.len()
        );
        assert_eq!(through.asset_transactions.len(), (last + 1).min(n), "E8 last={last}");
    }
    eprintln!("EDGE DONE");
}
