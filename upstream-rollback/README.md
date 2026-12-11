# upstream-rollback: digest-pinned upgrade rollback for the validator guide

Test kit and evidence for a docs-only PR to
[postfiatorg/postfiatorg.github.io](https://github.com/postfiatorg/postfiatorg.github.io). The PR changes section 10
("Upgrade Procedure After Fresh Install") of the validator guide. Before, the upgrade was one-way: `docker compose pull`
moves the `-light-latest` tag, and nothing recorded which image the node ran before. The PR adds:

- a **pre-upgrade record**: before `docker compose pull`, the running image ID and its first RepoDigest are written
  to `pre-upgrade-<UTC>.txt` in the node directory, and the block prints `recorded <file>` only when a digest is in it;
- **Rolling Back an Upgrade**: pin the recorded digest in `docker-compose.override.yml` (the downloaded
  `docker-compose.yml` stays unchanged), verify with `docker compose config`, the container's image ID and the
  existing `server_info` check. The section also covers an existing override file (the block leaves it and the node
  unchanged), the database/config format caution for downgrades, and the `docker image prune` retention note;
- **Returning to the Rolling Tag**: record again, remove the override, pull, up.

The rolling-tag advice (`-light-latest`, no version pins) is unchanged. The changed section is byte-identical in
`content/validator-setup.md`, `static/agents/validator-setup.md` and `static/agents/validator-setup.txt`.

## Files

| file | what it does |
|---|---|
| `extract_rollback.py` | `extract_rollback.py OUTDIR GUIDE [GUIDE ...]`: cuts section 10 out of the first guide copy, fails unless every other copy has a byte-identical section 10, and writes the seven bash blocks as `01-dircheck.sh` .. `07-return.sh` plus `section.txt`. A marker line per block pins the block order. |
| `sentry-proof.sh` | live test on the **sentry** in a throwaway compose project (steps S0-S11 in its header). It runs on the validator as the agent user and reaches the sentry with `ssh relay`. |
| `logs/` | published, redacted logs (list below). |

## What the live test does

The throwaway project lives in `/var/tmp/pftrb-<random>` on the sentry. Its compose service is named `postfiatd`, as
in the guide. Its container is named `pftrb-postfiatd`, because many host tools on our hosts (pft-cluster, timesync,
mounts and others) pick a container named exactly `postfiatd` when one exists. A dry run showed `pft-cluster` auditing
the throwaway container that way. The container runs `sleep infinity` with `network_mode: none`. It uses three local
images that share the real image's layers:

- OLD: the sentry's real image under a local rolling tag `localhost/pftrb/postfiatd:testnet-light-latest`. It keeps
  the real `agtipft/postfiatd@sha256:...` RepoDigest.
- NEW and FIXED: `docker commit` copies with a label. They stand for the bad release and the fixed release.

The guide blocks run through `ssh relay bash -s` with only these edits, each printed as a diff in the log:

0. `docker inspect postfiatd` becomes `docker inspect pftrb-postfiatd` (one line each in blocks 02, 04 and 06). This
   is the container name, see above.
1. Each **rolling-tag** `docker compose pull` (blocks 03 and 07) becomes `docker tag <NEW|FIXED> <local rolling tag>`.
   The local tag has no registry, so the release is simulated, and the test downloads nothing new.
2. The rollback's `REC=pre-upgrade-YYYYMMDDTHHMMSSZ.txt` placeholder line is set to the record under test, as the
   guide tells the operator to do.

The **pinned** `docker compose pull` (override present) runs unchanged against Docker Hub, and the test requires
that it changes nothing: the image and container inventory and the container ID stay the same.

Assertions: the record holds the OLD image ID and the real RepoDigest; the upgrade recreates the container on NEW;
three controls (C1: the container is renamed away, so there is no `recorded` line; C2: a rollback with that incomplete
record prints `no repo_digest` and changes nothing; C3: with an existing override, the block prints
`exists: not changed`, and the override bytes and the container stay the same); the rollback config shows the
digest, the container is recreated on OLD, the two printed image IDs are equal, and the override is exactly the three
published lines; the pinned pull is a no-op; the return removes the override, the config shows the `-light-latest`
tag, and the container runs on FIXED; shellcheck passes on every block; cleanup leaves the inventory as it was
before the test.

Around the test: an Alertmanager silence on `host="sentry"`, a `pft-maint` window whose `[MAINT]` messages go to a
throwaway ntfy topic, and the sentry's `pft-integrity.timer` paused. The failsafe that re-arms it is a sleeping transient service, not a timer, because `pft-schedaudit` reports a transient timer as an unexpected scheduled entry. At the end the runner collects `pft-schedaudit` and `pft-jobwatch` on the sentry and requires them clean. It expires the silence only when no new sentry alert is active, then watches 3 more minutes. Before
and after the test, the runner records the ID, StartedAt and `server_state` of both real containers (validator
`postfiatd`, sentry `postfiatd-sentry`) and runs `pft-integrity verify` on both hosts. At the end it reads back the
throwaway topic and every operator topic.

**shellcheck.** The blocks are checked with `-e SC2164`. SC2164 asks for `cd ... || exit` on
`cd "$POSTFIATD_DIR"`. In a terminal where the operator pastes the block, `|| exit` closes that terminal. The guide
already uses a bare `cd "$POSTFIATD_DIR"` six times at upstream `99a3412`. The runner also proves that without the
exclusion, the only findings are SC2164 on the three `cd` lines.

**Image store note.** On the containerd image store (the sentry runs Docker 29.1), every local image carries a RepoDigest,
including the committed NEW/FIXED copies. So control C1 makes the record incomplete by renaming the container away.
It does not use an image without a digest. The guide names both causes of a missing `recorded` line.

## Run it

From a checkout of this repo on the validator (agent user, `ssh relay` reaches the sentry), with the PR branch of the
guide repo checked out in `guide/`:

```bash
git clone -q -b upgrade-rollback https://github.com/darkmatter-sudo/postfiatorg.github.io.git guide
python3 -I upstream-rollback/extract_rollback.py out guide/content/validator-setup.md \
  guide/static/agents/validator-setup.md guide/static/agents/validator-setup.txt
bash upstream-rollback/sentry-proof.sh out 2>&1 | tee LOG
```

## Logs

Both runs use the kit at `0f9291e77f089341ef3611f9d0d68b7ff5a5e5b6` and the PR branch head
`cfd638132dfc84a79d12c8410fb59a1ab8e27823`. Both passed every check.

| log | run |
|---|---|
| `logs/01-sentry-proof.log` | `sentry-proof.sh` from a checkout of this repo at the kit commit (2026-11-27 20:39-20:50Z): S0-S11, 52 CHECK ok, 0 failed |
| `logs/02-fresh-clone.log` | `fresh-clone.sh 0f9291e... cfd6381...` (2026-11-27 20:51-20:58Z): anonymous clones, F1-F5, then F6 = the full live test from the clone; 68 CHECK ok, 0 failed |

History: seven earlier runs (unpublished) found and fixed harness bugs before these two: a missing `cd` in a
block, a transient re-arm timer that `pft-schedaudit` reported, a throwaway container name that host tools picked
up, and a silence drain that read Alertmanager instead of Prometheus pending alerts.

## Review fix (2026-12-11)

@citadelculture reviewed `cfd6381`: the only copyable return-to-rolling block removed the override unconditionally,
so an operator who had edited their own override could lose settings (deleting a pin that replaced an existing
`image:` line does not restore it), and the rollback retry text implied the IDs differ whenever an override exists.
PR #67 head `7da2b79ebaede799fe8db39c85546ca2996e20fd` saves the original file before a manual edit, prints both IDs
and `running the recorded image` only when both are nonempty and equal, puts the file removal in its own block
labelled "Only if this procedure created the entire file", restores an own override from the saved copy, and runs
`pull`/`up` only when the effective `postfiatd` image ends in `-light-latest`.

`test_decisions.py GUIDE WORKDIR` (offline, no daemon objects): cuts the rollback, remove and check blocks out of the
guide by a marker line each, runs them unchanged with bash and a `docker` shim (renders with the real `docker compose
config`, records `pull`/`up`, answers `docker inspect postfiatd` with the case's ID), after a self-check that the shim
is used from inside the case directory. 11 scenarios, 24 checks: R1-R5 rollback (R4 control: two empty IDs never
match), T1-T6 return (T4 control: deleting only the pin line does not restore the original; T5 control: pin left in
place stops before pull). The kit commit `639f1d3` message says "13 cases + 2 controls"; the counts above are the
correct ones, taken from the log.

| log | run |
|---|---|
| `logs/03-review-fix.log` | anonymous clones (kit `868a21debbaaac62768286a7fafbd49542ed1d0a`, guide `7da2b79...`): 95-103 section 10 sha256 `5ea782ba...` in all 3 copies, cmp exit 0; 104-114 shellcheck of all 8 bash blocks; 118-121 RED at cfd6381 (no check block, exit 1) and 122-137 its old return block; 141 shim self-check; 145-211 GREEN 24 ok, `RESULT: PASS`, 212-213 exit 0 |

History: one earlier recording (unpublished) passed a relative WORKDIR, so after the blocks' `cd` the shim was not on
PATH and the real Docker CLI ran: it pulled nothing and created no image, network or container (checked right after).
Fixed in `868a21d` (absolute WORKDIR + shim self-check). A second recording compared only 2 of the 3 copies (two
copies share a basename); the recorder was fixed before the published run.
