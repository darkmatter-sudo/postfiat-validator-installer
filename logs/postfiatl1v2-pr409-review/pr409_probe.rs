// Scratch-only probes for the review of postfiatorg/postfiatl1v2 PR #409 at head
// 229934911c3df53be103f6cfa6b05ee6897bc669. Appended to a scratch copy of
// crates/node/src/validator_catch_up.rs with
//     include!("pr409_probe.rs");
// so it is a child module and can read CatchUpArchiveCache's private fields.
// Never part of the PR. Each probe prints `PROBE <name> key=value ...` lines; the
// review runner grades those. In-test asserts only guard the probe's own
// controls (an honest peer, a folder that is not a window's).
#[cfg(test)]
mod pr409_probe {
    use super::*;

    const BLOCKS: u64 = 64;

    fn rss_kib() -> u64 {
        std::fs::read_to_string("/proc/self/status")
            .ok()
            .and_then(|s| {
                s.lines()
                    .find(|l| l.starts_with("VmRSS:"))
                    .and_then(|l| l.split_whitespace().nth(1))
                    .and_then(|v| v.parse().ok())
            })
            .unwrap_or(0)
    }

    fn scratch(name: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("pr409-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).expect("scratch");
        root
    }

    fn files_in(dir: &Path) -> usize {
        std::fs::read_dir(dir).map(|d| d.count()).unwrap_or(0)
    }

    fn block(height: u64, batch_id: &str) -> serde_json::Value {
        serde_json::json!({
            "header": {
                "height": height,
                "parent_hash": format!("parent-{height}"),
                "batch_kind": "transparent",
                "batch_id": batch_id,
                "state_root": "root",
                "receipt_count": 0,
                "certificate_id": "certificate",
                "certificate": { "validators": [], "quorum": 0, "votes": [] },
                "block_hash": format!("block-{height}"),
            },
            "receipt_ids": [],
        })
    }

    fn entry(height: u64, batch_id: &str, hash: &str, payload: &str) -> serde_json::Value {
        serde_json::json!({
            "block": block(height, batch_id),
            "archive": {
                "batch_kind": "transparent",
                "batch_id": batch_id,
                "payload_hash": hash,
                "payload_json": payload,
            },
        })
    }

    /// A local node and a session to a fake validator-1 whose
    /// `certified_blocks` answers come from `answer(from, limit)`.
    fn session_with_peer(
        root: &Path,
        answer: impl Fn(u64, u64) -> Vec<serde_json::Value> + Send + 'static,
    ) -> (
        PathBuf,
        Arc<TransportCatchUpSession>,
        std::thread::JoinHandle<u64>,
    ) {
        let dir = root.join("validator-0");
        init_consensus_v2(InitConsensusV2Options {
            data_dir: dir.clone(),
            chain_id: "pr409-probe".to_string(),
            node_id: "validator-0".to_string(),
            validator_count: 6,
            activation_height: 1,
            storage_activation_height: None,
        })
        .expect("init");
        let local = status(NodeOptions {
            data_dir: dir.clone(),
        })
        .expect("status");
        let mut topology = postfiat_network::local_topology(
            NetworkDomain {
                chain_id: local.chain_id.clone(),
                genesis_hash: local.genesis_hash.clone(),
                protocol_version: local.protocol_version,
            },
            6,
            20_000,
        )
        .expect("topology");
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        topology
            .peers
            .iter_mut()
            .find(|peer| peer.node_id == "validator-1")
            .expect("validator-1")
            .p2p_port = listener.local_addr().expect("address").port();
        let peer = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut answers = 0u64;
            while let Ok(line) = read_transport_line(&stream, "catch-up request") {
                let request: serde_json::Value = serde_json::from_str(&line).expect("request");
                let params: serde_json::Value =
                    serde_json::from_str(request["params_json"].as_str().expect("params"))
                        .expect("params JSON");
                let from = params["from_height"].as_u64().unwrap_or(1);
                let limit = params["limit"].as_u64().unwrap_or(1);
                answers += 1;
                let response = serde_json::json!({
                    "schema": TRANSPORT_CATCH_UP_READ_RESPONSE_SCHEMA,
                    "topology_id": request["topology_id"],
                    "from": "validator-1",
                    "request_message_id": request["frame"]["message_id"],
                    "result": { "blocks": answer(from, limit), "tip_height": BLOCKS },
                });
                if writeln!(stream, "{response}").is_err() {
                    break;
                }
            }
            answers
        });
        let session = TransportCatchUpSession::new(
            topology,
            "validator-0".to_string(),
            "validator-1".to_string(),
            local,
        );
        (dir, session, peer)
    }

    /// The preflight's block read of one 64-block window (same call shape as
    /// rpc_catch_up_preflight_blocks): returns the distinct heights kept.
    fn read_window(dir: &Path, session: &TransportCatchUpSession) -> usize {
        fetch_in_shrinking_windows(
            1,
            BLOCKS,
            |block: &BlockRecord| block.header.height,
            |from_height, limit| {
                let value = transport_catch_up_call(
                    dir,
                    session,
                    "blocks",
                    serde_json::json!({ "from_height": from_height, "limit": limit }),
                    20_000,
                )?;
                serde_json::from_value::<Vec<BlockRecord>>(value).map_err(|error| error.to_string())
            },
        )
        .expect("blocks")
        .len()
    }

    struct Held {
        entries: usize,
        staged: usize,
        payload_bytes: usize,
        staged_bytes: usize,
        entry_bytes: usize,
    }

    fn held(session: &TransportCatchUpSession) -> Held {
        let cache = session.archives.lock().expect("cache");
        Held {
            entries: cache.entries.len(),
            staged: cache.staged.len(),
            payload_bytes: cache.payload_bytes,
            staged_bytes: cache.staged_bytes,
            entry_bytes: cache
                .entries
                .iter()
                .map(|((kind, id), e)| {
                    kind.len()
                        + id.len()
                        + e.batch_kind.len()
                        + e.batch_id.len()
                        + e.payload_hash.len()
                        + e.payload_json.len()
                })
                .sum(),
        }
    }

    fn finish(session: Arc<TransportCatchUpSession>, peer: std::thread::JoinHandle<u64>) -> u64 {
        session.clear_archives();
        drop(session);
        peer.join().expect("peer")
    }

    /// Item 1 (pass_lock race): a worker start while another in-process worker
    /// holds pass_lock mid-window.
    #[test]
    fn p1_start_while_a_pass_holds_the_lock() {
        let root = scratch("p1");
        let work_root = root.join("work");
        let data_dir = root.join("data");
        let stages = work_root.join(CATCH_UP_ARCHIVE_STAGE_PARENT);
        let mut cache = CatchUpArchiveCache::default();
        cache.begin_window(stages.join(format!("{CATCH_UP_ARCHIVE_STAGE_PREFIX}active")));
        let window = cache.stage_dir.clone().expect("window folder");
        let archive = |id: &str, size: usize| BatchArchiveEntry {
            batch_kind: "transparent".to_string(),
            batch_id: id.to_string(),
            payload_hash: "hash".to_string(),
            payload_json: "x".repeat(size),
        };
        assert!(cache.admit("transparent", "a", archive("a", CATCH_UP_ARCHIVE_CACHE_MAX_BYTES)));
        assert!(cache.admit("transparent", "b", archive("b", 1024)));
        let staged_before = files_in(&window);
        // control: a folder that is not a window's must survive a start
        let other = stages.join("operator-notes");
        std::fs::create_dir_all(&other).expect("other");
        let signal = validator_catch_up_signal(&data_dir);
        let held = signal.pass_lock.lock().expect("pass_lock");
        let t0 = Instant::now();
        let worker = ValidatorCatchUpWorker::start(
            data_dir.clone(),
            NetworkTopology {
                topology_id: "test".to_string(),
                chain_id: "test".to_string(),
                genesis_hash: "genesis".to_string(),
                protocol_version: 1,
                peers: Vec::new(),
            },
            "validator-0".to_string(),
            work_root.clone(),
            1_000,
            false,
        )
        .expect("start");
        let start_ms = t0.elapsed().as_millis();
        let window_after = window.exists();
        let b = ("transparent".to_string(), "b".to_string());
        let staged_read = cache.take(&b).is_some();
        // the same window stages again after the start
        let restaged = cache.admit("transparent", "c", archive("c", 1024));
        drop(held);
        drop(worker);
        let other_kept = other.exists();
        cache.clear();
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p1 pass_lock_held=1 start_returned_ms={start_ms} staged_files_before={staged_before} \
             window_dir_after_start={} staged_archive_readable={} restage_after_start={} control_other_folder_kept={}",
            u8::from(window_after),
            u8::from(staged_read),
            u8::from(restaged),
            u8::from(other_kept)
        );
        assert_eq!(staged_before, 1, "probe setup: one staged archive");
        assert!(other_kept, "control: a start removed a non-window folder");
    }

    /// Item 2 (budget bypass): archives whose bytes sit outside payload_json.
    #[test]
    fn p2_bytes_outside_payload_json_are_not_charged() {
        // control: honest-shaped window, 32 KiB payloads, short hash
        let root = scratch("p2c");
        let (dir, session, peer) = session_with_peer(&root, |from, limit| {
            (from..(from + limit.min(12)).min(BLOCKS + 1))
                .map(|h| entry(h, &format!("batch-{h}"), "hash", &"x".repeat(32 * 1024)))
                .collect()
        });
        session.begin_archive_window(root.join("stage"));
        let heights = read_window(&dir, &session);
        let c = held(&session);
        let answers = finish(session, peer);
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p2-control heights={heights} answers={answers} entries={} staged={} payload_bytes={} held_entry_bytes={}",
            c.entries, c.staged, c.payload_bytes, c.entry_bytes
        );
        assert_eq!((heights, c.entries), (64, 64), "control: honest window");
        assert_eq!(c.payload_bytes, 64 * 32 * 1024, "control: payload charged");

        // probe: one block per answer, empty payload_json, ~3.9 MiB payload_hash
        let hash_bytes = CATCH_UP_ARCHIVE_CACHE_MAX_BYTES - 64 * 1024;
        let root = scratch("p2");
        let rss0 = rss_kib();
        let (dir, session, peer) = session_with_peer(&root, move |from, _| {
            vec![entry(from, &format!("batch-{from}"), &"h".repeat(hash_bytes), "")]
        });
        session.begin_archive_window(root.join("stage"));
        let heights = read_window(&dir, &session);
        let p = held(&session);
        let rss1 = rss_kib();
        let answers = finish(session, peer);
        let rss2 = rss_kib();
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p2 heights={heights} answers={answers} entries={} staged={} payload_bytes={} \
             held_entry_bytes={} budget_bytes={} held_over_budget_x={} rss_before_kib={rss0} rss_window_kib={rss1} rss_after_clear_kib={rss2}",
            p.entries,
            p.staged,
            p.payload_bytes,
            p.entry_bytes,
            CATCH_UP_ARCHIVE_CACHE_MAX_BYTES,
            p.entry_bytes / CATCH_UP_ARCHIVE_CACHE_MAX_BYTES
        );
    }

    /// Item 3 (duplicate heights): every answer repeats its first height with
    /// distinct batch ids; the preflight keeps one block per height.
    #[test]
    fn p3_duplicate_heights_are_admitted() {
        // control: honest window, one archive per height, 128 KiB each (8 MiB > memory)
        let root = scratch("p3c");
        let (dir, session, peer) = session_with_peer(&root, |from, limit| {
            (from..(from + limit.min(12)).min(BLOCKS + 1))
                .map(|h| entry(h, &format!("batch-{h}"), "hash", &"x".repeat(128 * 1024)))
                .collect()
        });
        let stage = root.join("stage");
        session.begin_archive_window(stage.clone());
        let heights = read_window(&dir, &session);
        let c = held(&session);
        let c_files = files_in(&stage);
        let answers = finish(session, peer);
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p3-control heights={heights} answers={answers} kept={} in_memory={} staged={} stage_files={c_files}",
            c.entries + c.staged,
            c.entries,
            c.staged
        );
        assert_eq!((heights, c.entries + c.staged), (64, 64), "control: one archive per height");

        // probe A: 1200 duplicates of height `from` per answer, 2 KiB payloads
        const DUPS: u64 = 1200;
        let root = scratch("p3");
        let (dir, session, peer) = session_with_peer(&root, |from, _| {
            (0..=DUPS)
                .map(|i| entry(from, &format!("dup-{from}-{i}"), "hash", &"y".repeat(2048)))
                .collect()
        });
        let stage = root.join("stage");
        session.begin_archive_window(stage.clone());
        let heights = read_window(&dir, &session);
        let p = held(&session);
        let files = files_in(&stage);
        let answers = finish(session, peer);
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p3 dups_per_answer={DUPS} heights={heights} answers={answers} offered={} kept={} in_memory={} staged={} \
             stage_files={files} staged_bytes={} stage_budget={}",
            answers * (DUPS + 1),
            p.entries + p.staged,
            p.entries,
            p.staged,
            p.staged_bytes,
            CATCH_UP_ARCHIVE_STAGE_MAX_BYTES
        );

        // probe B: same with empty payload_json: nothing is charged, all stay in memory
        const TINY: u64 = 4000;
        let root = scratch("p3b");
        let rss0 = rss_kib();
        let (dir, session, peer) = session_with_peer(&root, |from, _| {
            (0..=TINY)
                .map(|i| entry(from, &format!("dup-{from}-{i}"), "hash", ""))
                .collect()
        });
        let stage = root.join("stage");
        session.begin_archive_window(stage.clone());
        let heights = read_window(&dir, &session);
        let p = held(&session);
        let rss1 = rss_kib();
        let files = files_in(&stage);
        let answers = finish(session, peer);
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p3b dups_per_answer={TINY} heights={heights} answers={answers} kept={} in_memory={} staged={} \
             stage_files={files} payload_bytes={} rss_before_kib={rss0} rss_window_kib={rss1}",
            p.entries + p.staged,
            p.entries,
            p.staged,
            p.payload_bytes
        );
    }

    /// Item 4 (no Drop): a cache dropped by unwinding, and a session dropped
    /// after begin_archive_window without clear_archives (the early `?` path).
    #[test]
    fn p4_window_folder_outlives_a_drop() {
        let root = scratch("p4");
        let stages = root.join("work").join(CATCH_UP_ARCHIVE_STAGE_PARENT);
        let unwind_dir = stages.join(format!("{CATCH_UP_ARCHIVE_STAGE_PREFIX}unwind"));
        let d = unwind_dir.clone();
        let hook = std::panic::take_hook();
        std::panic::set_hook(Box::new(|_| {}));
        let unwound = std::panic::catch_unwind(move || {
            let mut cache = CatchUpArchiveCache::default();
            cache.begin_window(d);
            let archive = |id: &str, size: usize| BatchArchiveEntry {
                batch_kind: "transparent".to_string(),
                batch_id: id.to_string(),
                payload_hash: "hash".to_string(),
                payload_json: "x".repeat(size),
            };
            cache.admit("transparent", "a", archive("a", CATCH_UP_ARCHIVE_CACHE_MAX_BYTES));
            cache.admit("transparent", "b", archive("b", 1024));
            panic!("probe unwind mid-window");
        })
        .is_err();
        std::panic::set_hook(hook);
        let unwind_left = unwind_dir.exists();
        let unwind_files = files_in(&unwind_dir);

        // the pass's early `?` after begin_archive_window: the session is dropped
        let (_, session, peer) = session_with_peer(&root, |_, _| Vec::new());
        let early_dir = stages.join(format!("{CATCH_UP_ARCHIVE_STAGE_PREFIX}early"));
        session.begin_archive_window(early_dir.clone());
        drop(session);
        // the fake peer was never dialled and still waits in accept(): detach it
        drop(peer);
        let early_left = early_dir.exists();
        let early_files = files_in(&early_dir);

        // control: clear() removes a window's folder
        let mut cache = CatchUpArchiveCache::default();
        let control_dir = stages.join(format!("{CATCH_UP_ARCHIVE_STAGE_PREFIX}control"));
        cache.begin_window(control_dir.clone());
        let control_made = control_dir.exists();
        cache.clear();
        let control_gone = !control_dir.exists();

        // a later worker start (the PR's restart cleanup) removes the leftovers
        let worker = ValidatorCatchUpWorker::start(
            root.join("data"),
            NetworkTopology {
                topology_id: "test".to_string(),
                chain_id: "test".to_string(),
                genesis_hash: "genesis".to_string(),
                protocol_version: 1,
                peers: Vec::new(),
            },
            "validator-0".to_string(),
            root.join("work"),
            1_000,
            false,
        )
        .expect("start");
        drop(worker);
        let after_start = u8::from(unwind_dir.exists()) + u8::from(early_dir.exists());
        let _ = std::fs::remove_dir_all(&root);
        println!(
            "PROBE p4 unwound={} unwind_dir_left={} unwind_dir_files={unwind_files} early_return_dir_left={} \
             early_return_dir_files={early_files} control_clear_removes={} leftovers_after_next_start={after_start}",
            u8::from(unwound),
            u8::from(unwind_left),
            u8::from(early_left),
            u8::from(control_made && control_gone)
        );
        assert!(control_made && control_gone, "control: clear() must remove the folder");
    }
}
