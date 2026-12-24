# Review of postfiatl1v2 PR #863: 25 refusal clauses of the export proof witnesses

Independent Linux review of [postfiatorg/postfiatl1v2#863](https://github.com/postfiatorg/postfiatl1v2/pull/863)
("pftl_uniswap_proofs: test 25 refusal clauses of the export proof", kwandoletcher), prepared by an AI coding agent
operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `5d4ec17ba6a901c7df8de26df79804f6a0485f35` |
| PR base (= merge base with main) | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for the merge tests | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |
| sibling PR #864 head (merge count only) | `6526b8be13634440d2029f9d5172f512bc6b5478` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (`--rm`, memory-capped, one target dir per tree;
builds, lint and tests with `--network none --offline`; only the toolchain/`cargo fetch --locked` of step 1 uses the
network). No running node, key, wallet or RPC is used; live node containers are only read with `docker inspect`.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-5: pins and one-file scope, merges (main; main + #864), crate test counts at base/head/merges, `cargo fmt --check` and `cargo clippy -D warnings`, 39 mutants on head (+ the nine earlier-check mutants again on main + #863), pinned citations at head and main, live-node check. Prints `CHECK ok/FAIL`, ends with `RESULT fails=N`. |
| `mutants.py` | 39 mutant specs of `crates/pftl_uniswap_proofs/src/lib.rs`, each a separate (id, file, lines, expect, test, old, new) entry whose old text must occur exactly once; `mutants.py dry FILE` prints every changed line. K01-K25: the PR's covered clauses; E01-E09: the nine clauses the PR says an earlier check always refuses; X01-X05: my own. |
| `review_tests.rs` | 14 review-only tests appended to `tests.rs` in the runner's own tree (not proposed for the PR): `e*` witnesses for the nine earlier-check claims, `b1`-`b5` two-sided boundaries. |
| `review_tests_main.rs` | 2 review-only tests that need main (`NATIVE_ONLY`, added by main's R16 release `804fdb67`). |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of this folder, anonymous clone of postfiatl1v2, rerun of the cloned `review-run.sh`, raw-URL check. |

## Run it

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer && cd postfiat-validator-installer
git clone https://github.com/postfiatorg/postfiatl1v2 ~/l1v2
bash reviews/pr863-refusal-clauses/review-run.sh ~/l1v2 ~/pr863-scratch          # all steps
STEPS="1 4" bash reviews/pr863-refusal-clauses/review-run.sh ~/l1v2 ~/pr863-quick  # pins, merges, citations (minutes)
python3 reviews/pr863-refusal-clauses/mutants.py dry <(git -C ~/l1v2 show 5d4ec17b:crates/pftl_uniswap_proofs/src/lib.rs)
```

Needs `git`, `docker`, `python3` and the `rust:1.95.0-bookworm` image present locally (the script never pulls it).

## Result

The recorded run and its results are added in the next commit (this commit freezes the runner, the mutant specs
and the review tests before the recorded run).
