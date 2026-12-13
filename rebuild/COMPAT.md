# Ubuntu release compatibility (rebuild drill)

One row per [`stack.list`](stack.list) step. Each cell is the step's exit code in a recorded run of
[`pft-rebuild-drill.sh`](pft-rebuild-drill.sh) and the line of its `STEP` record in that log
(all logs in [`logs/`](logs/)). Built by [`compat.py`](compat.py) from the logs and
[`compat-notes.tsv`](compat-notes.tsv); rebuild it with the command at the bottom.

| Run | Image | Commit | Log | Result |
|---|---|---|---|---|
| base (task_2b903 run 01) | `ubuntu:24.04` | `c8ed1b4` | [`42-run-2404-base.log`](logs/42-run-2404-base.log) | 5 steps failed (170, 194, 315, 316, 336); shown, not graded |
| final 24.04 (run 12) | `ubuntu:24.04` | `7e42d46` | [`53-run-2404-final.log`](logs/53-run-2404-final.log) | **PASS**: 72/72 steps rc 0, diff open 0, teardown CLEAN, live full + integrity PASS, 0 operator messages |
| final 22.04 (run 13) | `ubuntu:22.04` | `7e42d46` | [`54-run-2204-final.log`](logs/54-run-2204-final.log) | **PASS**: 72/72 steps rc 0, diff open 0, teardown CLEAN, live full + integrity PASS, 0 operator messages |

Status: **SUPPORTED** = rc 0 on both final runs; **FIXED** = failed on 24.04 at the base commit, fixed in the
commit named in the reason (red/green log named there), rc 0 on both final runs; **UNSUPPORTED** = none.
Steps with a `SANDBOX_LIMIT` note are rc 0 but can only be proven up to the documented sandbox limit; the drill's
section 5b checks the live host for them (see [README](README.md#limits)).
The `-` cell for `quiet-alerts` (order 65): the base commit's `stack.list` had no such step yet (added in `258fc7c`).

| Order | Step | 24.04 @ c8ed1b4 (base) | 22.04 @ 7e42d46 | 24.04 @ 7e42d46 | Status | Reason |
|---|---|---|---|---|---|---|
| 10 | base | rc=0 (42-run-2404-base.log L61) | rc=0 (54-run-2204-final.log L53) | rc=0 (53-run-2404-final.log L61) | SUPPORTED | rc=0 on every final run |
| 20 | restore | rc=0 (42-run-2404-base.log L62) | rc=0 (54-run-2204-final.log L54) | rc=0 (53-run-2404-final.log L62) | SUPPORTED | rc=0 on every final run |
| 30 | exporter | rc=0 (42-run-2404-base.log L63) | rc=0 (54-run-2204-final.log L55) | rc=0 (53-run-2404-final.log L63) | SUPPORTED | rc=0 on every final run |
| 35 | alerts | rc=0 (42-run-2404-base.log L64) | rc=0 (54-run-2204-final.log L56) | rc=0 (53-run-2404-final.log L64) | SUPPORTED | rc=0 on every final run |
| 40 | integrity | rc=0 (42-run-2404-base.log L65) | rc=0 (54-run-2204-final.log L57) | rc=0 (53-run-2404-final.log L65) | SUPPORTED | rc=0 on every final run |
| 50 | backup | rc=0 (42-run-2404-base.log L66) | rc=0 (54-run-2204-final.log L58) | rc=0 (53-run-2404-final.log L66) | SUPPORTED | rc=0 on every final run |
| 60 | monitor | rc=0 (42-run-2404-base.log L67) | rc=0 (54-run-2204-final.log L59) | rc=0 (53-run-2404-final.log L67) | SUPPORTED | rc=0 on every final run |
| 65 | quiet-alerts | - | rc=0 (54-run-2204-final.log L60) | rc=0 (53-run-2404-final.log L68) | SUPPORTED | rc=0 on every final run |
| 70 | maint | rc=0 (42-run-2404-base.log L68) | rc=0 (54-run-2204-final.log L61) | rc=0 (53-run-2404-final.log L69) | SUPPORTED | rc=0 on every final run |
| 80 | retention | rc=0 (42-run-2404-base.log L69) | rc=0 (54-run-2204-final.log L62) | rc=0 (53-run-2404-final.log L70) | SUPPORTED | rc=0 on every final run |
| 90 | resources | rc=0 (42-run-2404-base.log L70) | rc=0 (54-run-2204-final.log L63) | rc=0 (53-run-2404-final.log L71) | SUPPORTED | rc=0 on every final run |
| 100 | statewatch | rc=0 (42-run-2404-base.log L71) | rc=0 (54-run-2204-final.log L64) | rc=0 (53-run-2404-final.log L72) | SUPPORTED | rc=0 on every final run |
| 110 | feewatch | rc=0 (42-run-2404-base.log L72) | rc=0 (54-run-2204-final.log L65) | rc=0 (53-run-2404-final.log L73) | SUPPORTED | rc=0 on every final run |
| 120 | upgradewatch | rc=0 (42-run-2404-base.log L73) | rc=0 (54-run-2204-final.log L66) | rc=0 (53-run-2404-final.log L74) | SUPPORTED | rc=0 on every final run |
| 130 | backfill | rc=0 (42-run-2404-base.log L74) | rc=0 (54-run-2204-final.log L67) | rc=0 (53-run-2404-final.log L75) | SUPPORTED | rc=0 on every final run |
| 140 | kernwatch | rc=0 (42-run-2404-base.log L75) | rc=0 (54-run-2204-final.log L68) | rc=0 (53-run-2404-final.log L76) | SUPPORTED | Step rc 0 on both releases. On 22.04 the unit check is SANDBOX_LIMIT kernel-log (54 L129: an LXD container has no kernel log of its own); on 24.04 no limit was hit (53 has no kernwatch SANDBOX_LIMIT line). Live host runs it normally |
| 150 | authwatch | rc=0 (42-run-2404-base.log L76) | rc=0 (54-run-2204-final.log L69) | rc=0 (53-run-2404-final.log L77) | SUPPORTED | rc=0 on every final run |
| 160 | timesync | rc=0 (42-run-2404-base.log L77) | rc=0 (54-run-2204-final.log L70) | rc=0 (53-run-2404-final.log L78) | SUPPORTED | rc=0 on every final run |
| 170 | vulnscan | rc=100 (42-run-2404-base.log L78) | rc=0 (54-run-2204-final.log L71) | rc=0 (53-run-2404-final.log L79) | FIXED | 24.04 has no libopenscap8 (base 42 L78-80: no installation candidate) and the USN feed was hardcoded to jammy. 79fa94a: install picks the OpenSCAP package and feed codename per release. Red/green: 43 (L10 RED 158/159), 44 (L9 RED 1/7, L29 GREEN 7/7) |
| 180 | privesc | rc=0 (42-run-2404-base.log L82) | rc=0 (54-run-2204-final.log L72) | rc=0 (53-run-2404-final.log L80) | SUPPORTED | rc=0 on every final run |
| 190 | mounts | rc=0 (42-run-2404-base.log L83) | rc=0 (54-run-2204-final.log L73) | rc=0 (53-run-2404-final.log L81) | SUPPORTED | rc=0 on every final run |
| 194 | sshharden | rc=255 (42-run-2404-base.log L84) | rc=0 (54-run-2204-final.log L74) | rc=0 (53-run-2404-final.log L82) | FIXED | 24.04 sshd is socket-activated: /run/sshd absent, so sshd -t exits 255 (base 42 L84-85; probe 47 L119-121 vs 22.04 probe 48 L111-113). 8d9483c creates /run/sshd and uses try-reload; 5a68446 checks the effective sshd -T values. Red/green: probe 47 old-line rc 255 / new-line rc 0; 22.04 probe 48 both rc 0 |
| 196 | sshcrypto | rc=0 (42-run-2404-base.log L87) | rc=0 (54-run-2204-final.log L75) | rc=0 (53-run-2404-final.log L83) | SUPPORTED | rc=0 on every final run |
| 200 | apparmor | rc=0 (42-run-2404-base.log L88) | rc=0 (54-run-2204-final.log L76) | rc=0 (53-run-2404-final.log L84) | SUPPORTED | rc=0 on every final run |
| 210 | seccomp | rc=0 (42-run-2404-base.log L89) | rc=0 (54-run-2204-final.log L77) | rc=0 (53-run-2404-final.log L85) | SUPPORTED | rc=0 on every final run |
| 220 | cluster | rc=0 (42-run-2404-base.log L90) | rc=0 (54-run-2204-final.log L78) | rc=0 (53-run-2404-final.log L86) | SUPPORTED | rc=0 on every final run |
| 230 | keyescrow | rc=0 (42-run-2404-base.log L91) | rc=0 (54-run-2204-final.log L79) | rc=0 (53-run-2404-final.log L87) | SUPPORTED | rc=0 on every final run |
| 240 | rulecheck | rc=0 (42-run-2404-base.log L92) | rc=0 (54-run-2204-final.log L80) | rc=0 (53-run-2404-final.log L88) | SUPPORTED | rc=0 on every final run |
| 250 | divergence | rc=0 (42-run-2404-base.log L93) | rc=0 (54-run-2204-final.log L81) | rc=0 (53-run-2404-final.log L89) | SUPPORTED | rc=0 on every final run |
| 260 | egress | rc=0 (42-run-2404-base.log L94) | rc=0 (54-run-2204-final.log L82) | rc=0 (53-run-2404-final.log L90) | SUPPORTED | rc=0 on every final run |
| 265 | egresswait | rc=0 (42-run-2404-base.log L95) | rc=0 (54-run-2204-final.log L83) | rc=0 (53-run-2404-final.log L91) | SUPPORTED | rc=0 on every final run |
| 270 | sysctl | rc=0 (42-run-2404-base.log L96) | rc=0 (54-run-2204-final.log L84) | rc=0 (53-run-2404-final.log L92) | SUPPORTED | rc=0 on every final run |
| 280 | audittrail | rc=0 (42-run-2404-base.log L97) | rc=0 (54-run-2204-final.log L85) | rc=0 (53-run-2404-final.log L93) | SUPPORTED | rc=0 on every final run |
| 290 | logship | rc=0 (42-run-2404-base.log L98) | rc=0 (54-run-2204-final.log L86) | rc=0 (53-run-2404-final.log L94) | SUPPORTED | rc=0 on every final run |
| 291 | acctpolicy | rc=0 (42-run-2404-base.log L99) | rc=0 (54-run-2204-final.log L87) | rc=0 (53-run-2404-final.log L95) | SUPPORTED | rc=0 on every final run |
| 292 | alertstats | rc=0 (42-run-2404-base.log L100) | rc=0 (54-run-2204-final.log L88) | rc=0 (53-run-2404-final.log L96) | SUPPORTED | rc=0 on every final run |
| 293 | aptrust | rc=0 (42-run-2404-base.log L101) | rc=0 (54-run-2204-final.log L89) | rc=0 (53-run-2404-final.log L97) | SUPPORTED | rc=0 on every final run |
| 294 | backupwatch | rc=0 (42-run-2404-base.log L102) | rc=0 (54-run-2204-final.log L90) | rc=0 (53-run-2404-final.log L98) | SUPPORTED | rc=0 on every final run |
| 295 | budget | rc=0 (42-run-2404-base.log L103) | rc=0 (54-run-2204-final.log L91) | rc=0 (53-run-2404-final.log L99) | SUPPORTED | rc=0 on every final run |
| 296 | coredump | rc=0 (42-run-2404-base.log L104) | rc=0 (54-run-2204-final.log L92) | rc=0 (53-run-2404-final.log L100) | SUPPORTED | rc=0 on every final run |
| 297 | dockerdisk | rc=0 (42-run-2404-base.log L105) | rc=0 (54-run-2204-final.log L93) | rc=0 (53-run-2404-final.log L101) | SUPPORTED | rc=0 on every final run |
| 298 | fwaudit | rc=0 (42-run-2404-base.log L106) | rc=0 (54-run-2204-final.log L94) | rc=0 (53-run-2404-final.log L102) | SUPPORTED | rc=0 on every final run |
| 299 | histarchive | rc=0 (42-run-2404-base.log L107) | rc=0 (54-run-2204-final.log L95) | rc=0 (53-run-2404-final.log L103) | SUPPORTED | rc=0 on every final run |
| 300 | patch | rc=0 (42-run-2404-base.log L108) | rc=0 (54-run-2204-final.log L96) | rc=0 (53-run-2404-final.log L104) | SUPPORTED | rc=0 on every final run |
| 301 | imagescan | rc=0 (42-run-2404-base.log L109) | rc=0 (54-run-2204-final.log L97) | rc=0 (53-run-2404-final.log L105) | SUPPORTED | rc=0 on every final run |
| 302 | internals | rc=0 (42-run-2404-base.log L110) | rc=0 (54-run-2204-final.log L98) | rc=0 (53-run-2404-final.log L106) | SUPPORTED | rc=0 on every final run |
| 303 | jobwatch | rc=0 (42-run-2404-base.log L111) | rc=0 (54-run-2204-final.log L99) | rc=0 (53-run-2404-final.log L107) | SUPPORTED | rc=0 on every final run |
| 304 | kmod | rc=0 (42-run-2404-base.log L112) | rc=0 (54-run-2204-final.log L100) | rc=0 (53-run-2404-final.log L108) | SUPPORTED | Step rc 0 on both releases; modprobe check is SANDBOX_LIMIT kmod-container (53 L137, 54 L130). Drill section 5b requires the sandbox's /etc/modprobe.d/60-pft-kmod.conf sha256 to equal the live file |
| 305 | memtrend | rc=0 (42-run-2404-base.log L113) | rc=0 (54-run-2204-final.log L101) | rc=0 (53-run-2404-final.log L109) | SUPPORTED | rc=0 on every final run |
| 306 | peertls | rc=0 (42-run-2404-base.log L114) | rc=0 (54-run-2204-final.log L102) | rc=0 (53-run-2404-final.log L110) | SUPPORTED | rc=0 on every final run |
| 307 | peerwatch | rc=0 (42-run-2404-base.log L115) | rc=0 (54-run-2204-final.log L103) | rc=0 (53-run-2404-final.log L111) | SUPPORTED | rc=0 on every final run |
| 308 | dnsaudit | rc=0 (42-run-2404-base.log L116) | rc=0 (54-run-2204-final.log L104) | rc=0 (53-run-2404-final.log L112) | SUPPORTED | rc=0 on every final run |
| 309 | resolvers | rc=0 (42-run-2404-base.log L117) | rc=0 (54-run-2204-final.log L105) | rc=0 (53-run-2404-final.log L113) | SUPPORTED | rc=0 on every final run |
| 310 | alertpath | rc=0 (42-run-2404-base.log L118) | rc=0 (54-run-2204-final.log L106) | rc=0 (53-run-2404-final.log L114) | SUPPORTED | rc=0 on every final run |
| 311 | rollbackgc | rc=0 (42-run-2404-base.log L119) | rc=0 (54-run-2204-final.log L107) | rc=0 (53-run-2404-final.log L115) | SUPPORTED | rc=0 on every final run |
| 312 | roundwatch | rc=0 (42-run-2404-base.log L120) | rc=0 (54-run-2204-final.log L108) | rc=0 (53-run-2404-final.log L116) | SUPPORTED | rc=0 on every final run |
| 313 | schedaudit | rc=0 (42-run-2404-base.log L121) | rc=0 (54-run-2204-final.log L109) | rc=0 (53-run-2404-final.log L117) | SUPPORTED | rc=0 on every final run |
| 314 | selfheal | rc=0 (42-run-2404-base.log L122) | rc=0 (54-run-2204-final.log L110) | rc=0 (53-run-2404-final.log L118) | SUPPORTED | rc=0 on every final run |
| 315 | upstreamwatch | rc=3 (42-run-2404-base.log L123) | rc=0 (54-run-2204-final.log L111) | rc=0 (53-run-2404-final.log L119) | FIXED | Not release-specific: base stack.list predated the quiet-alerts digest (--digest refuses without LEGACY_DIGEST=1, rc 3, base 42 L123). 258fc7c sets LEGACY_DIGEST=1. Red/green: 45 L12 RED (4 failed) / L6 GREEN |
| 316 | valwatch | rc=3 (42-run-2404-base.log L133) | rc=0 (54-run-2204-final.log L112) | rc=0 (53-run-2404-final.log L120) | FIXED | Same cause as upstreamwatch (base 42 L133, rc 3). Fixed in 258fc7c; red/green 45 L12 / L6 |
| 317 | digest | - | rc=0 (54-run-2204-final.log L113) | rc=0 (53-run-2404-final.log L121) | SUPPORTED | rc=0 on every final run |
| 318 | monimages | rc=0 (42-run-2404-base.log L152) | rc=0 (54-run-2204-final.log L114) | rc=0 (53-run-2404-final.log L122) | SUPPORTED | rc=0 on every final run |
| 320 | watchdog | rc=0 (42-run-2404-base.log L153) | rc=0 (54-run-2204-final.log L115) | rc=0 (53-run-2404-final.log L123) | SUPPORTED | rc=0 on every final run |
| 330 | fleet | rc=0 (42-run-2404-base.log L154) | rc=0 (54-run-2204-final.log L116) | rc=0 (53-run-2404-final.log L124) | SUPPORTED | rc=0 on every final run |
| 332 | baseline | rc=0 (42-run-2404-base.log L155) | rc=0 (54-run-2204-final.log L117) | rc=0 (53-run-2404-final.log L125) | SUPPORTED | rc=0 on every final run |
| 334 | firstrun | rc=0 (42-run-2404-base.log L156) | rc=0 (54-run-2204-final.log L118) | rc=0 (53-run-2404-final.log L126) | SUPPORTED | rc=0 on every final run |
| 336 | unitguard | rc=1 (42-run-2404-base.log L157) | rc=0 (54-run-2204-final.log L119) | rc=0 (53-run-2404-final.log L127) | FIXED | Not release-specific: pft-maint-tick failed under its profile (226/NAMESPACE, base 42 L157-160) because /var/lib/pft-push did not exist yet. 258fc7c creates it and installs pft-push before unitguard. Red/green: 45 L12 / L6 |
| 340 | rebaseline | rc=0 (42-run-2404-base.log L184) | rc=0 (54-run-2204-final.log L120) | rc=0 (53-run-2404-final.log L128) | SUPPORTED | rc=0 on every final run |
| 342 | aaapply | rc=0 (42-run-2404-base.log L185) | rc=0 (54-run-2204-final.log L121) | rc=0 (53-run-2404-final.log L129) | SUPPORTED | Step rc 0 on both releases; the apply rolls back as SANDBOX_LIMIT apparmor-nested (53 L140, 54 L133) because a nested AppArmor namespace cannot match container paths. Section 5b checks the live profile = committed bytes and enforced |
| 344 | scapply | rc=0 (42-run-2404-base.log L186) | rc=0 (54-run-2204-final.log L122) | rc=0 (53-run-2404-final.log L130) | SUPPORTED | Step rc 0 on both releases; the denial gate fails closed as SANDBOX_LIMIT kernel-audit (53 L147, 54 L140): no kernel audit log in an LXD container. Section 5b checks the live profile = committed bytes |
| 345 | egressfix | rc=0 (42-run-2404-base.log L187) | rc=0 (54-run-2204-final.log L123) | rc=0 (53-run-2404-final.log L131) | SUPPORTED | rc=0 on every final run |
| 346 | rebaseline2 | rc=0 (42-run-2404-base.log L188) | rc=0 (54-run-2204-final.log L124) | rc=0 (53-run-2404-final.log L132) | SUPPORTED | rc=0 on every final run |

Regenerate (from the repo root):

```
python3 -B rebuild/compat.py --stack rebuild/stack.list --notes rebuild/compat-notes.tsv \
  --log "24.04 @ c8ed1b4 (base)=rebuild/logs/42-run-2404-base.log" \
  --log "22.04 @ 7e42d46=rebuild/logs/54-run-2204-final.log" \
  --log "24.04 @ 7e42d46=rebuild/logs/53-run-2404-final.log" > /tmp/table.md
```

The table above is that output, byte for byte (the fresh-clone log checks it).
