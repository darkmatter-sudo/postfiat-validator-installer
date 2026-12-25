
// Review-only test (PR #891 review, not part of the PR): the wallet_wasm path that the browser build calls,
// option_d_inputs -> phrase::inputs, must give the root entropy and everyday seed that the independent Python
// recompute (vectors.py) printed for every published vector. REVIEW_EXPECTED names a file with one line per
// case: "<index> <root_entropy_hex> <everyday_seed_hex>".
#[test]
fn review_pr891_wasm_inputs_match_the_independent_recompute() {
    let vectors: serde_json::Value = serde_json::from_str(include_str!(
        "../../../docs/fixtures/wallets/recovery-phrase-vectors-v1.json"
    ))
    .unwrap();
    let expected = std::fs::read_to_string(std::env::var("REVIEW_EXPECTED").unwrap()).unwrap();
    let cases = vectors["cases"].as_array().unwrap();
    let mut checked = 0;
    for line in expected.lines() {
        let f: Vec<&str> = line.split(' ').collect();
        let c = &cases[f[0].parse::<usize>().unwrap()];
        let (root, everyday) = option_d_inputs(
            c["phrase"].as_str().unwrap(),
            c["passphrase"].as_str().unwrap(),
            c["chain_id"].as_str().unwrap(),
            c["account_index"].as_u64().unwrap() as u32,
        )
        .unwrap();
        println!(
            "REVIEW_WASM case={} root={} everyday={}",
            f[0],
            bytes_to_hex(root.as_slice()),
            bytes_to_hex(everyday.as_slice())
        );
        assert_eq!(bytes_to_hex(root.as_slice()), f[1], "case {} root", f[0]);
        assert_eq!(bytes_to_hex(everyday.as_slice()), f[2], "case {} everyday", f[0]);
        checked += 1;
    }
    assert_eq!(checked, cases.len());
}
