import argparse, runpy, sys
mod = runpy.run_path(sys.argv[1])
args = argparse.Namespace(critical_height_lag=1, warn_height_lag=0, warn_rpc_p95_ms=1000.0,
    critical_rpc_p95_ms=5000.0, warn_mempool_pending=100, critical_mempool_pending=1000,
    warn_recent_rejected_receipts=0, warn_clock_skew_ms=1000, critical_clock_skew_ms=5000,
    warn_certificate_participation_ppm=800000, warn_disk_available_ppm=150000,
    critical_disk_available_ppm=50000, warn_proof_verify_ms=5000.0, critical_proof_verify_ms=15000.0,
    critical_proof_metric_stale_ms=300000, warn_rpc_active_connection_ppm=750000,
    critical_rpc_active_connection_ppm=950000, include_account_tx_history=False,
    account_tx_history_require_row=False)
def monitor(mempool):
    return {"ok": True, "block_height": 10, "validator_count": 1, "rpc_latency": {"p95_ms": 10.0},
        "write_posture": "read_only", "observed_unix_ms": 1000,
        "consensus": {"recent_certificate_window_blocks": 10, "local_recent_certificate_participation_ppm": 1_000_000},
        "mempool": mempool,
        "recent_receipts": {"sample_count": 1, "accepted_count": 1, "rejected_count": 0, "unknown_count": 0},
        "account_tx_index": {"effective_usable": True, "disk_usable": True}, "account_canary": {"enabled": False},
        "storage": {"filesystem_total_bytes": 1_000_000, "filesystem_available_bytes": 500_000, "filesystem_available_ppm": 500_000},
        "proofs": {"last_verify_micros": 1000, "last_observed_unix_ms": 1000},
        "rpc": {"active_connections": 1, "active_connection_limit": 64, "active_connection_utilization_ppm": 15625,
                "peak_active_connections": 1, "accepted_connection_count": 10}}
doctor = {"doctor_ok": True, "checks": {"chain_consistent": True, "registry_root_consistent": True}}
for mempool in ({"pending_count": 0}, {}, {"pending_count": None}, {"pending_count": True}, {"pending_count": -1}):
    r = mod["monitor_checks"]([monitor(mempool)], doctor, {"passed": None, "endpoints": []}, args)
    print(f"mempool={mempool!r:28} status={r['status']} warnings={r['warnings']} criticals={r['criticals']}")
