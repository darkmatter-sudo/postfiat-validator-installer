# metamon evidence (task_41d42bb9f77937d0ef43a879d4ea132e)

Recorded runs, all from commits of this repository (raw logs in `logs/`):

| log | what | result |
|---|---|---|
| `logs/01-drill.log` | throwaway Prometheus + Alertmanager + bridge + fake ntfy drill, `--network none`, at e418a8e | `L247` PASS fails=0 |
| `logs/02-install.log` | first live install at 9259b4e (history: superseded) | fails=2, see "History" |
| `logs/03-install.log` | live install re-run, `UPGRADE=1`, at d5350c1 | `L430` PASS fails=0 |

The anonymous fresh-clone transcript is committed after this file (`logs/04-fresh-clone.log`, made by
`drill/fresh-clone.sh <pin>`).

## Step -> file:line / log:line

| card step | file:line | log:line |
|---|---|---|
| 1 loopback scrape jobs, no host port | `alerts/prometheus.yml` L62/L64 (pft-prometheus 127.0.0.1:9090), L69/L71 (pft-alertmanager 127.0.0.1:9093) | 03 L163 targets up on loopback, L168 `up{job=pft-prometheus} == 1 and up{job=pft-alertmanager} == 1`, L180 host listener set unchanged; 01 L83 same in the drill |
| 2 rules for every failure mode | `alerts/metamon.rules.yml` L20, L32, L42, L51, L60, L70, L80, L89, L104, L114 (10 alerts); only L114 Persistent has `for: 1h` (L117) + `page: "yes"` (L120) | 03 L172 `rules=10 unhealthy=0` |
| 2 digest-only routing, page only AM notify failing > 1 h | `quiet-alerts/page-set.txt` (PFTMetamonAlertmanagerNotifyFailingPersistent) | 03 L221: 9 alerts -> digest, Persistent page=yes -> page, control without page=yes -> digest |
| 3 promtool tests: firing, below-threshold, resolve | `alerts/metamon.tests.yml` (19 test groups, hand-computed `exp_alerts` per eval time) | 01 L19 `promtool test rules` in the drill image; fresh-clone log runs the full suite |
| 3 red controls | `tests/mutate.py` (25 mutants of `metamon.rules.yml`, each must make promtool fail) | fresh-clone log: `SUMMARY mutants=25 caught=25` |
| 3 drill: real rule-eval failure FIRING -> RESOLVED | `drill/drill.sh` phases 2-3 | 01 L111, L113, L120, L125 (digest only), L141, L143 |
| 3 drill: real AM notify failure, page after 1 h, RESOLVED | `drill/drill.sh` phases 4-5 | 01 L155, L160, L168, L171, L173, L181, L188, L193, L195, L197; L207 fake ntfy got exactly 2 messages ([FIRING], [RESOLVED]) |
| 3 zero live-operator messages | | 01 L245 (2 topics, 0 messages); 03 L428 |
| 4 reload success | `install.sh` | 03 L147, L157 |
| 4 all metamon alerts inactive | | 03 L232 (right after reload), L247 (reload + 11 min: 10 rules state=inactive health=ok) |
| 4 per-receiver amtool route tests | | 03 L187 (live AM config = repo), L221 |
| 4 alertcov 0 gaps | `../alertcov/check_alertcov.py` | 03 L226 `open=0` |
| 4 integrity PASS, manifest/skew | `../fleet/manifest.tsv` metamon row | 03 L94/L104/L123 (fleet, metamon, aptrust sync exit 0), L129, L151 (CLI untouched by install.sh), L254 integrity PASS both hosts, L371 fleet skew, L385 rulecheck OK, L393 status OK |
| 4 nothing restarted | | 03 L404 AFTER = BEFORE (container ids, StartedAt, restarts, listeners), L410 both nodes full |
| 5 install / uninstall / runbooks | `README.md` sections Install, Uninstall, Alerts | |

## History

`logs/02-install.log` (first live install at 9259b4e) ended fails=2 although the install itself worked:
the rule-group grader's jq string lacked a `\(` interpolation (02 L202-L207, jq compile error; the group had 10 ok
rules), and `install.sh` re-ran `install -m 0755` on the CLI that `pft-fleet sync` had just written and accepted,
so pft-integrity reported `changed mtime` on identical bytes (02 L285-L289). Both fixed in d5350c1 (`install.sh`
skips an identical CLI; grader fixed; new check that the CLI mtime is unchanged across `install.sh`; `UPGRADE=1`
mode for the re-run). The mtime was re-accepted into pft-integrity right after run 02. Run 03 is the clean run.
