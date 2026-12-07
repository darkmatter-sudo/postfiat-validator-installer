// Review harness for postfiatl1v2 PR #406 (not part of the PR; added to a scratch copy
// of the base and the head tree only). One ignored test that times one validator-
// transport catch-up read against a loopback peer the caller started:
//   PR406_PEER_PORT  port the loopback peer (pr406_servers.py) listens on
//   PR406_TIMEOUT_MS request timeout handed to transport_catch_up_call
//   PR406_METHOD     status (default) or blocks
//   PR406_TIP_FILE   the probe writes the tip JSON a valid answer needs here
// Prints one PROBE line: elapsed_ms and the result or error.
#[cfg(test)]
mod pr406_probe {
    use super::*;

    #[test]
    #[ignore]
    fn pr406_transport_probe() {
        let env = |name: &str| std::env::var(name).unwrap_or_else(|_| panic!("{name} unset"));
        let peer_port: u16 = env("PR406_PEER_PORT").parse().expect("PR406_PEER_PORT");
        let timeout_ms: u64 = env("PR406_TIMEOUT_MS").parse().expect("PR406_TIMEOUT_MS");
        let method = std::env::var("PR406_METHOD").unwrap_or_else(|_| "status".to_string());
        let tip_file = std::path::PathBuf::from(env("PR406_TIP_FILE"));
        let root = std::env::temp_dir().join(format!("pr406-probe-{}", std::process::id()));
        let data_dir = root.join("validator-0");
        init_consensus_v2(InitConsensusV2Options {
            data_dir: data_dir.clone(),
            chain_id: "pr406-probe".to_string(),
            node_id: "validator-0".to_string(),
            validator_count: 2,
            activation_height: 1,
            storage_activation_height: None,
        })
        .expect("init");
        // validator-1's transport port is base_port + 2 (see the topology check below).
        let topology = write_consensus_v2_topology(TopologyConsensusV2Options {
            chain_id: "pr406-probe".to_string(),
            validators: 2,
            base_port: peer_port - 2,
            rpc_base_port: Some(peer_port + 100),
            hosts: Some(vec!["127.0.0.1".to_string(); 2]),
            output_file: root.join("topology.json"),
            activation_height: 1,
            storage_activation_height: None,
        })
        .expect("topology");
        let peer = topology.peer("validator-1").expect("validator-1 in topology");
        assert_eq!(peer.p2p_port, peer_port, "validator-1 must be the loopback peer");
        let local = status(NodeOptions {
            data_dir: data_dir.clone(),
        })
        .expect("status");
        let tip = serde_json::json!({
            "node_id": "validator-1",
            "chain_id": local.chain_id,
            "genesis_hash": local.genesis_hash,
            "protocol_version": local.protocol_version,
            "block_height": local.block_height,
            "block_tip_hash": local.block_tip_hash,
            "state_root": local.state_root,
        });
        std::fs::write(&tip_file, tip.to_string()).expect("tip file");
        let params = if method == "blocks" {
            serde_json::json!({ "from_height": 1, "limit": 64 })
        } else {
            serde_json::json!({})
        };
        let session = TransportCatchUpSession::new(
            topology,
            "validator-0".to_string(),
            "validator-1".to_string(),
            local,
        );
        let started = std::time::Instant::now();
        let answer = transport_catch_up_call(&data_dir, &session, &method, params, timeout_ms);
        let elapsed_ms = started.elapsed().as_millis();
        drop(session);
        std::fs::remove_dir_all(&root).expect("cleanup");
        let outcome = match &answer {
            Ok(value) => format!("ok {value}"),
            Err(error) => format!("err {error}"),
        };
        println!("PROBE transport method={method} timeout_ms={timeout_ms} elapsed_ms={elapsed_ms} {outcome}");
    }
}
