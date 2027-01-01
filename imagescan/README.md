# pft-imagescan: offline vulnerability + provenance audit of the Docker images

`../vulnscan` checks the host's own packages against Canonical's USN feed, `../aptrust` checks where the host gets
packages and images from, `../integrity` checks the host's files. None of them looks inside the images that actually
run `postfiatd`, Prometheus and Alertmanager. `pft-imagescan.sh` does, without running them:

- every local image is read with `docker image save` (layers applied in order, whiteouts and opaque directories
  honoured, symlinked `os-release` followed): OS release, dpkg database, apk database, and every executable ELF file
  that carries Go build info (Go version, module dependencies, VCS revision, sha256);
- packages and Go modules are matched against **pinned offline feeds** (sha256 + download time + the feed's own
  timestamp in `feeds.json`): Canonical's OCI USN OVAL feed per Ubuntu release, the Debian security tracker, the Go
  vulnerability database (vuln.go.dev, OSV);
- provenance flags (no registry digest, no source label, Go binary built from a dirty tree, unreadable build info) and
  drift (a container runs an image other than the one its tag now names) are reported; a digest-pinned container
  (`image: repo:tag@sha256:...`) is matched by its tag and is not drift while the image it runs was scanned;
- results go to a text report, a JSON scan file, Prometheus textfile metrics and six alert rules.

Docker is only ever asked `ps`, `inspect`, `image ls`, `image inspect` and `image save`: no `exec`, `run`, `create`,
`start` or `pull` (the test suite runs the script against a docker stub that fails on anything else). An image ID
names immutable content, so inventories are cached per image ID and the 8 GB postfiatd image is read once per image
change (4 min 25 s on the validator), not once per day.

Tested on Ubuntu 22.04.5, Docker 29.1.3 (containerd image store), Python 3.10, on a validator host and a sentry host.

## Usage

```
pft-imagescan scan [--no-fetch] [--textfile-dir DIR] [--bundle DIR]   inventory + scan + report + metrics
pft-imagescan fetch                                                   refresh the pinned feeds only (+ outcome series)
pft-imagescan report --bundle DIR [--public] [--before SCAN.json] [--withheld FILE]
                                                                      rebuild a report offline (no docker, no network)
sudo pft-imagescan pull                                               validator: copy the sentry's textfile
pft-imagescan accept status [--public]                                read-only: days left + guard results per accept line
sudo pft-imagescan accept renew [--dry-run] [--public] [--days N] [--window-days W]
                                                                      guarded renewal of due accept lines
pft-imagescan validate FILE HOST                                      check a textfile before it is served
```

| exit | meaning |
|---|---|
| 0 | no fixable high/critical finding in an image a container runs (except accepted ones), no drift |
| 1 | at least one such finding, or drift |
| 2 | scan error: stale or changed feed, docker error, unreadable image or layer, a version that cannot be compared |

## How a scan works, and when it refuses

1. **Fetch** (each feed in `FEEDS`): GET with `Cache-Control: no-cache` into a temp file, check it completely
   (bzip2 stream to the end / every zip CRC + `index/db.json` / tracker JSON with > 1000 source packages and a
   `Last-Modified` header), read the feed's own timestamp, and only then move it into place and record `file`,
   `sha256`, `url`, `timestamp_epoch`, `fetched_epoch` in `feeds.json` (atomic). A refused or failed download keeps
   the previous pinned copy; the age check below decides whether it is still usable.
2. **Inventory**: running containers (`docker ps` + `inspect`: name, configured ref, running image ID) and every
   local image (`image ls`; a running image ID that no tag points at any more is scanned by ID). Unknown inventory
   per image ID: `docker image save ID | imagescan_lib.py extract`. Layers are gzip/bzip2/xz/plain tar; a zstd layer
   or a layer listed in `manifest.json` but absent from the stream is an error, not a silent skip. Large non-layer
   blobs (in-toto/SBOM attestations, 15 MB in `rust:1.95.0-bookworm`) are skipped.
3. **Feeds pinned**: every feed file must match its `feeds.json` sha256; a feed downloaded more than
   `MAX_FEED_AGE_DAYS` (7) ago or whose own timestamp is older than `MAX_CONTENT_AGE_DAYS` (30) is refused, as is
   a feed whose own timestamp is after its download time. Two clocks because the Go DB's own timestamp only moves when
   an entry changes: vuln.go.dev answered `{"modified":"2026-11-11T02:51:11Z"}` on 2026-11-22, 11 days without a
   change, so "own timestamp < 7 days" would have refused a current feed.
4. **Matching**

   | image | feed | how |
   |---|---|---|
   | Ubuntu | `oci.com.ubuntu.<codename>.usn.oval.xml.bz2` | the feed's own `textfilecontent54` tests against a `manifest` of `package[:arch] version` lines, `debian_evr_string` "less than" (dpkg ordering, implemented in `imagescan_lib.py`). `fix=esm` = fixed only in Ubuntu Pro pockets (not fixable from the archive) |
   | Debian | security tracker JSON | per source package and release: `resolved` with `fixed_version` > installed = fixable; `open` = no fix; `fixed_version` "0" = never affected; `unimportant` open issues are dropped; `undetermined` is not reported. Severity = tracker urgency (`not yet assigned` -> `unrated`) |
   | any, Go binaries | vuln.go.dev `vulndb.zip` (OSV) | `stdlib` at the binary's Go version and every dependency (after `=>` replacements) against SEMVER ranges; withdrawn entries ignored. Severity `unrated`: the Go DB publishes none |
   | Alpine | none | apk inventory only (`scanner=none:apk-inventory-only`), reported as not scanned |
   | no package db | none | Go binaries only (`scanner=none:no-package-db`, e.g. the busybox-based prom images) |

   **Cross-check against OpenSCAP** (`tests/oscap_crosscheck.py`): the OCI feeds test a file named `manifest` in
   the working directory, so `oscap oval eval` run next to the same manifest evaluates exactly what imagescan does.
   On the same feed and manifest the two agree on every definition: host package list vs jammy (2665 definitions),
   the postfiatd image vs noble (1624), and the host package list with every version set to `0.1` vs jammy (616
   true, 2049 false). Counts only: the true definitions of a live host or image are open findings (see Public
   reports).

5. **Report + metrics**: text on stdout, JSON in `CACHE_DIR/last-scan.json`, textfile written atomically; a failed
   scan writes `pft_imagescan_up 0` and keeps the previous `last_success`.

## Accepting a finding you cannot fix

An upstream image you do not build (the postfiatd image, for example) can carry a fixable advisory that only its
maintainer can fix. Record the decision in `/etc/pft-imagescan.accept` (see `pft-imagescan.accept.example`):
`IMAGE_ID_PREFIX FINDING_ID REVIEW_DATE reason`, at most 90 days ahead, at least 12 hex characters of the image ID,
one finding per line. Accepted findings stay in the report (`ACCEPTED`) and in
`pft_imagescan_findings{accepted="true"}` but leave `pft_imagescan_fixable_high_critical`. A new image ID or a new
finding is never covered; an expired line is ignored and raises `PFTImagescanAcceptExpired`.

## Renewing accept lines

An accept line for an upstream image has to be re-decided every 30-90 days. If the image and its findings have not
changed, that decision is mechanical, and a hand edit of a root-owned file is where mistakes happen (a typo in the
image prefix silently stops covering the finding, a date 91 days ahead makes every scan refuse the file).
`pft-imagescan accept renew` (`accept_renew.py`, stdlib only, no network) makes that one decision under guards and
leaves everything else to the operator.

A line is **due** when it has at most `RENEW_WINDOW_DAYS` (7) days left; lapsed lines are due too. A due line is
renewed to today (UTC) + `RENEW_DAYS` (30, at most 90) only if **all five guards** pass. Missing or unreadable inputs
fail the guard (fail closed):

| guard | passes when |
|---|---|
| `scan_fresh` | `/var/cache/pft-imagescan/last-scan.json` is at most 26 h old (and not in the future) |
| `image_in_use` | the line's image prefix matches exactly one scanned image, and a running container uses it |
| `finding_present` | the scan still reports that finding ID on that image (gone: delete the line, do not renew it) |
| `not_critical` | no finding with that ID on that image is rated critical |
| `tag_current` | `../upstreamwatch`'s last report (`/var/lib/pft-upstreamwatch/last-report.json`, at most 26 h old) lists that image ID with `digest_state` `current` only: the registry tag names no newer image |

A critical finding or a newer tag means a human decision, so the line is refused and left as it is.
A renewal never shortens a line (`--days` shorter than the time left: `no_extension`).

How the file is written: an exclusive lock (`/var/lib/pft-imagescan/accept-renew.lock`, a second run exits 2), a
backup of the old file (`/var/lib/pft-imagescan/accept-backups/accept.<epoch>`, 0600), a temp file in the same
directory in which only the 10-character date of each renewed line changes (comments, other lines, whitespace and
line endings stay byte for byte), an fsync, a re-parse with the scanner's own `load_accept` (which also enforces the
90-day limit) that must yield the same image/finding pairs, the old mode and owner, then `rename` over the original.
A failure at any step leaves the original file and no temp file behind.

Each due line gets one JSON record in `/var/lib/pft-imagescan/accept-decisions.jsonl` (time, host, dry_run, line
number, key, old and new date, days left, decision, every guard with its reason). Records, metrics and `--public`
output name a line only by `key`: an HMAC-SHA256 of image prefix + finding ID keyed with `/etc/machine-id`
(`KEYFILE`), 12 hex characters, so they never carry an advisory ID, package or image ID and cannot be matched
across hosts. `accept status` without `--public` names the lines for the operator.

| exit | `accept renew` |
|---|---|
| 0 | no due line was refused (nothing due, renewed, or `no_extension`) |
| 1 | at least one due line was refused (its guard results are in the output and the JSONL record) |
| 2 | usage error, malformed accept file, missing keyfile, I/O error, or another run holds the lock |

`--dry-run` evaluates and records (`dry_run: true`) but writes neither the file, a backup, the metrics result nor a
digest line. A non-dry run that renewed or refused anything appends one count-only line to the daily digest spool
(`pft-push digest --source imagescan`; `DIGEST_PUSH=` empty disables it). It never pushes to a phone.

Optional daily timer: `sudo ./install.sh --renew-timer` installs `pft-imagescan-accept-renew.service/.timer`
(06:20 UTC + up to 10 min, after the 05:10 scan), runs one `accept renew --dry-run --public` first and enables the
timer. The unit has no network (`PrivateNetwork=yes`), no capabilities, and may write only `/etc` (the rename),
`/var/lib/pft-imagescan`, the textfile dir and the pft-push spool. `sudo ./install.sh --renew-timer --uninstall`
removes just these two units.

Alerts that link here (both digest-only, never a page): `PFTImagescanAcceptExpiring` (a line has less than 6 days
left, so at least one renewal run missed it: read `sudo pft-imagescan accept status` for the failing guard) and
`PFTImagescanAcceptRenewRefused` (the last renew refused a due line: the guard reasons are in the status output
and the last records of `accept-decisions.jsonl`; a critical finding or a newer tag needs an operator decision,
everything else clears once its input is fresh again).

## Public reports

`report --public` prints feeds, containers, drift, provenance, per-image counts by source / severity / fixable /
accepted and the sha256 of the canonical JSON findings list (`findings_sha256`), but no package or advisory detail.
`--before SCAN.json` adds `FIXED` lines (advisories present before and gone now: found -> fixed -> verified is
publishable). `--withheld FILE` (from `imagescan_lib.py withhold --scan S --ref REGEX`) adds images whose inventory
is not published at all, as counts + `findings_sha256` only: the full list can be handed over privately and checked
against that hash.

## Fetch freshness (cache-busting retry)

On 2026-11-27 the ubuntu OCI feeds on both hosts stayed on 26 Nov copies after `fetch`: a content cache answered the
plain `Cache-Control: no-cache` GET with its old copy, and nothing compared it with upstream. `fetch` now does, per
feed, right after the download has passed its full check:

1. **Upstream clock.** ubuntu / debian: the later of this response's `Last-Modified` and a `HEAD` (no-cache)
   `Last-Modified` (`upstream_clock` `head_last_modified` / `response_last_modified`). go: `index/db.json`
   `"modified"` (`index_modified`), because `vulndb.zip`'s own `Last-Modified` moves on every rebuild while its content
   does not.
2. Own timestamp within `CONTENT_TOLERANCE_SECONDS` (21600, as `../upstreamwatch`) of that clock -> **`fresh`**, no
   second request.
3. Otherwise, and also when no upstream clock could be read, **one** retry: the URL with a unique `?pftcb=EPOCH-PID`
   query, `Cache-Control: no-cache`, `Pragma: no-cache`, and a conditional on the copy just received
   (`If-None-Match: <its ETag>`, else `If-Modified-Since: <its Last-Modified>`; a 304 means the cache still holds that
   copy). A retry copy is kept only if it passes the same full check **and** its own timestamp is newer; otherwise the
   first copy stays.
4. Within tolerance now -> **`retried_fresh`**; else **`still_behind`** (= not proven fresh: still older than
   upstream, or no upstream clock).
5. **Older-copy protection:** a download whose own timestamp is older than the installed copy never replaces it (shell
   check, and again in `imagescan_lib.py feedmerge`); the installed entry keeps file, sha256 and `fetched_epoch`, only
   its outcome becomes `still_behind`.

`feeds.json` (and the scan JSON) records per feed `outcome`, `upstream_epoch` (0 = unreadable), `upstream_clock`,
`outcome_note` (what happened, e.g. `retry HTTP 304 (the cache still holds that copy)`) and `outcome_epoch`. A failed
or refused download keeps the previous entry, as before. `fetch` run on its own (and `pft-imagescan-heal.service`)
replaces only the three fetch-outcome series in this host's textfile (validated before the rename; the scan series
stay as they are); a scan writes them with everything else.

`pft-imagescan-heal.service` (no timer) is that fetch in the scan unit's sandbox with the docker socket made
inaccessible. `../upstreamwatch` starts it when an imagescan feed has lagged upstream for more than `LAG_HEAL_HOURS`,
at most once per `HEAL_INTERVAL_HOURS`, never in a pft-maint window or while `pft-imagescan.service` /
`pft-imagescan-heal.service` runs (see its README, "Bounded heal").

## Metrics (`/var/lib/pft-exporter/textfile/pft_imagescan_<host>.prom`)

| metric | meaning |
|---|---|
| `pft_imagescan_up` | 1 if the last scan completed |
| `pft_imagescan_last_run_timestamp_seconds` / `_last_success_timestamp_seconds` / `_scan_duration_seconds` | run bookkeeping |
| `pft_imagescan_findings{image,source,severity,fixable,accepted}` | findings per image |
| `pft_imagescan_fixable_high_critical{image,in_use}` | fixable high/critical, accepted ones excluded (alert input) |
| `pft_imagescan_image_info{image,image_id,scanner,in_use}` | 1 per scanned image |
| `pft_imagescan_provenance_flag{image,flag}` | `no_registry_digest`, `no_source_label`, `go_dirty_vcs`, `go_buildinfo_unreadable` |
| `pft_imagescan_drift` | containers whose running image differs from their tag's image (or was not scanned) |
| `pft_imagescan_accept_expired` | expired accept lines |
| `pft_imagescan_accept_days_left{key}` / `_accept_min_days_left` / `_accept_lines` | days until each accept line lapses (negative: lapsed), the smallest, the line count; refreshed by every scan and every `accept renew` |
| `pft_imagescan_accept_renew_renewed` / `_renew_refused` / `_renew_last_run_timestamp_seconds` | result of the last non-dry `accept renew` (absent before the first) |
| `pft_imagescan_feed_timestamp_seconds{feed}` / `_feed_fetched_timestamp_seconds{feed}` | the two feed clocks |
| `pft_imagescan_feed_fetch_outcome{feed,outcome=fresh\|retried_fresh\|still_behind}` | last fetch outcome (one-hot; absent for entries fetched before 1.1.0) |
| `pft_imagescan_feed_upstream_timestamp_seconds{feed}` / `_feed_outcome_timestamp_seconds{feed}` | upstream clock seen by the last fetch (0 = unreadable) / when the outcome was recorded |

## Alerts

`../alerts/imagescan.rules.yml` (unit tests: `../alerts/imagescan.tests.yml`, `promtool test rules`):
`PFTImagescanFailing` (up 0 for 10m), `PFTImagescanNotRunning` (no run for 2 days), `PFTImagescanFeedStale` (a feed
not downloaded for 3 days, 4 days before scans refuse it), `PFTImagescanFixableHighCritical` (an in-use image with a
fixable high/critical finding for 1h; idle images never page), `PFTImagescanDrift` (2h), `PFTImagescanAcceptExpired`,
and two digest-only rules (`notify: digest`, never a page): `PFTImagescanAcceptExpiring` (an accept line has less
than 6 days left, so it missed at least one renewal run, for 1h) and `PFTImagescanAcceptRenewRefused` (the last
renewal refused a due line, for 10m).

## Install

```
sudo ./install.sh                  # validator (HOST_LABEL=validator)
sudo ./install.sh --host sentry    # sentry
sudo ./install.sh --pull           # validator: pull the sentry's textfile every 15 min (PULL_SSH in the env file)
sudo ./install.sh --renew-timer    # optional, after the install: daily guarded accept renewal (see above)
```

`install.sh` appends the `textfile pft_imagescan_*.prom 36h ...` line and `require pft_imagescan_<host>.prom` to
`/etc/pft-rulecheck.conf` (once, before the first scan) when `../rulecheck` is installed. Then: alert rules into
Prometheus (`../alerts/prometheus.yml` lists `imagescan.rules.yml`), `pft-integrity accept`, `pft-schedaudit accept`
+ collect and `pft-jobwatch inventory` for the new timers.

The recorded two-host rollout is `drill/install-run.sh` (`PREFLIGHT_ONLY=1` first): files through `pft-fleet` (six
`imagescan` rows in `../fleet/manifest.tsv`) in a `pft-maint` window with `[MAINT]` messages on a throwaway topic,
sentry then validator install, rules loaded, schedaudit/jobwatch/integrity accepted, then checks of the textfiles,
Prometheus series, live `docker events` image streams on both hosts (saves only: no pull/push/load/import/tag/delete),
aptrust, AppArmor/seccomp denials, fleet skew and rulecheck, and a read-back of every operator topic (0 messages).
`UPGRADE=1` ships a new commit to installed hosts the same way: the preflight requires imagescan installed and BEHIND
in `pft-fleet skew` and the manifest copies equal to HEAD, then only the imagescan add-on is synced, the installed
units re-scan, and nothing is reloaded or newly accepted in schedaudit. Inventories are cached per image ID, so the
runner saves the smallest local image once per host (to stdout, never `-o`: the docker CLI renames a temp file onto
the `-o` target) as the event-stream presence control and requires exactly that one save per host.

`drill/public-bundle.sh` (run on a host, tar on stdout) makes the publishable input of a report: a `--no-fetch` scan
into scratch dirs, every inventory except the withheld upstream images (by default the in-use postfiatd, Prometheus
and Alertmanager images, whose open fixable advisories this module reports but does not remediate), containers, scan time, `feeds.json` + xz copies
of the pinned feed files, `withheld.json` (counts + `findings_sha256` only) and an optional before-scan reduced to the
remediated refs and to the findings the remediation removed (so its `fixed ... N of N` counts only those),
less any fixed ID still open in a withheld image (CVE ids are shared across distributions; the count is logged). It never copies the accept file (it names the withheld findings). `drill/fresh-clone.sh SHA` clones
the public repo at SHA and rebuilds each committed public report offline from that bundle (feed sha256 checked
against `feeds.json`), comparing with `cmp`.

## Limits

- Go: module-level matching (like `govulncheck -mode=binary` without symbol tables): an advisory for a function the
  binary never calls still counts. The main module is not matched (release builds record `(devel)` or a `v0.0.0`
  pseudo-version that would fall into every `introduced: 0` range; govulncheck skips it too).
- Debian severities are mostly `unrated` (the tracker assigns urgency late), so most Debian findings cannot trigger
  the high/critical alert; they are in `pft_imagescan_findings`.
- Alpine images are inventoried but not matched; software installed outside a package manager (e.g. a
  source-built Python in `python:*` images) is not seen, except Go binaries.
- Pre-Go-1.18 build info (pointer format) is reported as `go_buildinfo_unreadable`, not guessed.

## Tests

`cd imagescan && python3 -m pytest -q tests` (85 tests, no root, no network, no docker): synthetic OCI-layout save
streams with gzip layers, whiteouts, opaque dirs, a symlinked os-release, an attestation blob and the canonical empty
layer around **real Go build-info bytes** cut from `amtool` in `prom/alertmanager:v0.28.1`; dpkg / semver / Go
version edge tables; Ubuntu OVAL, Debian tracker and OSV controls (installed == fixed, `"0"`, ESM-only, withdrawn,
other release, main module); stale / future / changed feeds; accept-file rules; drift; public rendering; and the
shell script against a recording docker stub (only read-only verbs, second run served from the inventory cache,
failed scan -> up 0, an unwritable inventory cache named in the error, bundle report reproducible without docker, fetch refuses a truncated download), and the public rebuild of a bundle
without the withheld image's inventory (no drift when the container runs the withheld image, drift when it runs another), also with every image
withheld (an empty inventory set). Stubs go
under `TEST_TMPDIR` (default `~/.cache`) because `/tmp` is `noexec` on the hardened hosts.

`tests/test_fetch.py` (27 tests) runs the real `fetch` with real curl against a local stale-CDN origin (plain GET =
cached copy, `?pftcb=` GET = origin copy, optional 304 to `If-None-Match`, HEAD = origin `Last-Modified`): fresh on
the first try (no second request), the tolerance boundary, stale-then-fresh retry (query, `no-cache`, `Pragma`,
`If-None-Match` / `If-Modified-Since` checked on the wire), retry still behind, retry 304, a truncated first download
(refused, no retry) and a truncated retry copy (first kept), a failed download keeping the entry, older-copy
protection in the shell and in `feedmerge`, the debian HEAD clock, the go `index/db.json` clock (the zip's newer
`Last-Modified` must not count), no upstream clock = `still_behind`, the textfile rewrite (scan series untouched,
validated, an invalid textfile left alone), the scan textfile/JSON carrying the outcomes, and the heal unit
(fetch-only `ExecStart`, docker socket inaccessible, no timer, no `[Install]`). The Debian tracker check: exactly
1000 source packages accepted / 999 refused, nested CVE and release objects not counted, duplicate top-level names
counted once, a non-object top level, unparseable JSON and a missing `Last-Modified` refused, and peak RSS below 4x
the file size on a 17 MB tracker shaped like the real one (a whole `json.load` needs ~8x).

`python3 -u tests/mutate.py` checks that the suite would notice a broken tool: it applies each of 70 one-line
mutants to a copy (fetch: retry skipped / boundary off by one / no cache-buster / no conditional / retry copy
kept unverified or when not newer / still_behind or no-clock reported fresh / both older-copy guards removed / go
zip clock / HEAD clock ignored / outcome series not stripped, unvalidated, not one-hot or missing from scan output;
heal unit running `scan` or reaching the docker socket; tracker check S11-S18: duplicate names counted twice, non-object
accepted, 1000 refused, count ignored, missing `Last-Modified` accepted, parse error tolerated, nested objects counted,
parsed objects kept in memory; a `docker pull` / `exec` / `run` / `create` inserted into the script, the feed pin and both age
checks disabled, off-by-one version bounds in all three matchers, ESM or open CVEs counted fixable, accept-file prefix /
expiry / 90-day rules dropped, medium, unfixable or not-in-use findings alerting, whiteouts and missing layers ignored,
drift not reported, public reports printing details, feed age not clamped / fetch-ahead accepted, withheld images
turned into drift or hiding drift in the public rebuild), runs the suite against it and fails unless every mutant is
caught and the unmutated control passes. Each line names the test that killed the mutant. The first run found 5 gaps (Go `introduced` bound, three alert-input filters,
accept prefix); the tests that close them were added before the module was published.

## Results (task_76248c8a, 2026-11-22/23, validator + sentry)

Recorded runs in [`logs/`](logs/) (redacted: user, home path, IPs, throwaway topic):

| log | what | result |
|---|---|---|
| `01-tests.log`, `02-oscap-crosscheck.log` | first suite; own OVAL evaluator vs `oscap` on the same feed + manifests | 44 passed; 0 disagreements on 3 manifests |
| `03-mutate.log` | first mutation run | 34/34 caught |
| `05a`/`05b`/`06a` | pft-exporter rebuild (`exporter/Dockerfile`: apt upgrade + source label) | 05a refused flag (no change), 05b built, 06a after-scan failed on a root-owned dev cache -> fixed (writable-cache check + test) |
| `08-accept-check.log` | operator-approved 30-day accept file for the upstream postfiatd image | 17 findings, 10 accepted, 0 unaccepted fixable high/medium |
| `10a`, `10-install.log` (+ agent note) | recorded two-host install at 5db2bf1 | 56 ok, 0 FAIL; one manual stop of the event stream (sudo ignores a signal from its own process group) -> fixed in c0d8119 |
| `12-upgrade.log` | `UPGRADE=1` to dafb555 (feed-age clamp) | 55 ok, 0 FAIL |
| `13`, `14`, `14b-mutate.log` | mutants after c0d8119 / d5dfda9 | 36/36; 37/38 with 1 NOT APPLIED (L24's target line had changed: the harness refused it) -> retargeted f1c8912 -> 38/38 |
| `15-upgrade.log` | upgrade to f1c8912 (withheld-image drift fix) | 55 ok, 0 FAIL |
| `16-mutate.log` | final mutation run at a2138fc | 39/39 caught |
| `17a`, `17-upgrade.log` | upgrade to a2138fc (empty-inventory fix): the installed code of this submission | 55 ok, 0 FAIL |
| `18b-public-bundles.log` | public bundles of both hosts + public reports | PASS: findings_sha256 of every image = the host's full scan; no open advisory id, local offset or path in any published file |
| `19-fresh-clone-FAIL-empty-inv-dir.log` | first fresh clone (eb551b0) | validator cmp exit 0; sentry FAIL: git keeps no empty `inv/`, so the all-withheld sentry bundle was "not a bundle" -> `inv/.keep` (2bf8816) |
| `18c-public-bundles.log` | bundles + reports re-made with 2bf8816: the committed `reports/` | PASS, same checks as 18b (feed copies byte-identical) |
| `19b-fresh-clone.log` | fresh public clone of the submitted commit | see the submission |
| `*-commit-gate.log` | shellcheck, ruff, pytest, promtool, leak grep before each commit | clean |

Every install/upgrade run checks: integrity PASS before and after, nodes full, files = repo bytes on both hosts,
schedaudit 0 new/unexpected, jobwatch intervals, textfiles valid, Prometheus series, live `docker events` image
streams (saves only; no pull/push/load/import/tag/delete), aptrust 0 warn/fail, AppArmor + seccomp audits PASS with
0 DENIED events, fleet skew CURRENT, rulecheck OK, and 0 messages on every operator topic.

Found -> fixed -> verified: `pft-exporter:latest` (the one image built here) 266a6edb3c1f -> f05e3c62e06d,
18 fixable Debian findings -> 0 (`reports/validator/report-public.txt` lists the 11 of them whose ids are not also
open in a withheld image), provenance flag `no_source_label` -> none. Defects found and fixed during the rollout:
negative feed age (c0d8119), runner stream stop (c0d8119), public rebuild drift for withheld images (d5dfda9),
reports with every image withheld (a2138fc).

Not fixable here (published as counts + findings_sha256 only, details withheld): the upstream postfiatd image
(2 high + 8 medium fixable USNs, accepted for 30 days in `/etc/pft-imagescan.accept` by operator decision and
reported privately to its maintainer), and the in-use Prometheus/Alertmanager images (Go module advisories without a
severity rating, so they never reach the high/critical alert; fixed by upstream releases, a monitoring-stack
upgrade is outside this module).

Reproduce from a public clone: `bash imagescan/drill/fresh-clone.sh <SHA>` (key-file hashes vs `logs/17`, lint,
tests, promtool, feed sha256 vs `feeds.json`, offline public report rebuild + `cmp` for both hosts).

## Results (task_cb7b8dac, 2026-11-27, fetch retry + bounded imagescan heal, validator + sentry)

Monitoring tooling only: no postfiatd change, stop or restart, and no alert rule added (the new series feed no rule).
Recorded runs in [`logs/`](logs/) (redacted: user, home path, IPs, topics):

| log | script | what | result |
|---|---|---|---|
| `20-heal-install.log` | `drill/heal-install-run.sh` | install at 83cd722 on both hosts through `../fleet` in the order fleet, aptrust, imagescan, upstreamwatch, `pft-integrity accept` in the same step, one pft-maint window ([MAINT] to a throwaway topic); heal unit loaded, no timer (schedaudit clean), fleet skew 0, no rule reads the new series | 16/16 gates PASS, postfiatd IDs + StartedAt unchanged, 0 messages on both operator topics |
| `21-heal-proof-validator.log` | `drill/heal-proof.sh validator` | `pft-imagescan-heal.service` once (fetch only), then the real `pft-upstreamwatch.service` (heal-or-noop) | PASS: all 4 feeds `fresh`, upstreamwatch ok/upstream_quiet, NOOP, integrity PASS, IDs unchanged, no new alert, 0 operator messages |
| `22-heal-proof-sentry.log` | `drill/heal-proof.sh sentry` | the same on the sentry, then the validator pulls its textfiles into Prometheus | PASS, same gates |
| `23-mutate.log` | `tests/mutate.py` | recorded mutation run: 62 one-line mutants (fetch retry/clock/older-copy/outcome series, heal unit, earlier scan/accept/report mutants) | control 77 passed; 62/62 caught, 0 survived, 0 not applied |
| `../upstreamwatch/logs/23-mutants-imagescan-heal.log` | `../upstreamwatch/tests/mutate.py` | recorded mutation run: 51 mutants (lib P01-P25, wrapper S01-S16, rules R01-R03, `../vulnscan` V01-V07) | baselines 94 passed / promtool SUCCESS / vulnscan 153/153, hang + orphan controls ok; 51 caught, 0 survived |
| `24-fresh-clone-heal.log` | `drill/fresh-clone-heal.sh SHA` | anonymous public clone at SHA: key files sha256 = installed on both hosts (8 on the validator incl. both installed manifest copies, 7 on the sentry, which has no pft-fleet), shellcheck, ruff, both pytest suites, promtool | see the submission |

The proof run before 21 stopped at one gate of its own: `journalctl` without `sudo -n` cannot read the system
journal as the agent user, so the upstreamwatch state lines it greps were empty (every other gate passed). Fixed in
`drill/heal-proof.sh` (no tool code changed) before 21 and 22. The first fresh clone (at 4606640) passed every check except the sentry hashes: the script asked the sentry for pft-fleet's manifest copy, which only the validator has; the script now compares per host.

## Fetch memory (task_7e8e8ca6, 2026-12-25, imagescan 1.1.1, validator + sentry)

**Cause.** `PFTBudgetCapReached{host=sentry,unit=pft-imagescan-heal.service}` fired 2026-12-24T19:51Z: pft-budget
measured the heal unit at p50 539 MiB / max 557 MiB against `MemoryMax=768M`, 30-day projection 812 MiB (FAIL), and
`pft-imagescan.service` at p50 ~520 MiB on both hosts (WARN). Both units run `fetch`, and `check_feed` validated the
Debian security tracker with a plain `json.load` of the whole file (104,536,917 bytes on 2026-12-25, ~92 MB when the
heal unit was capped): 563-566 MiB peak RSS for one Python process. The tracker keeps growing; the scan path already
prunes the same file with an `object_pairs_hook`, the fetch check did not.

**Fix.** `check_feed` now parses with `object_pairs_hook=Obj`, where `Obj` keeps only the number of distinct keys of
each object as soon as it is parsed. The parser still reads and checks the whole file; the refusals are unchanged
(unparseable JSON, a non-object top level, fewer than 1000 distinct source packages, no `Last-Modified`), and so is
the message text. Duplicate top-level names count once, as the dict did.

| | validator | sentry |
|---|---|---|
| `check_feed` peak RSS, live 104.5 MB tracker, 1.1.0 -> 1.1.1 (log 32 L50/L208, L28/L184) | 579,556 KB -> 228,736 KB | 579,496 KB -> 228,720 KB |
| `pft-imagescan-heal.service` unreclaimable peak, 1.1.0 p50 -> 1.1.1 run | 510 MiB -> 216 MiB | 539 MiB -> 212 MiB |
| `pft-imagescan.service` unreclaimable peak, 1.1.0 p50 -> 1.1.1 run | 521 MiB -> 329 MiB | 520 MiB -> 340 MiB |
| pft-budget verdict heal / scan after (headroom) | OK 3.54x / OK 2.33x | OK 3.61x / OK 2.26x |
| scan output 1.1.0 vs 1.1.1, same snapshot + clock | `last-scan.json` + textfile `cmp`-identical | same |

The scan unit's peak is now set by the scan path (`imagescan_lib.py`, unchanged: pruned tracker load, ~357 MiB RSS
measured without fetch), not by fetch. `PFTBudgetCapReached` is no longer active for any imagescan unit. Peaks are
the pft-budget sampler's 1 s cgroup polling (kernel 5.15 has no `memory.peak`, systemd 249 no `MemoryPeak`).
`/etc/pft-budget.env` on both hosts now has `HISTORY_FROM=... pft-imagescan-heal.service=1798160467
pft-imagescan.service=1798160467` (the deploy, 2026-12-25T01:01:07Z), so the 30-day window judges 1.1.1 by its own
runs; the projection returns after `PROJ_MIN_RUNS` (10) runs since then.

| log | script | what | result |
|---|---|---|---|
| `30-before.log`, `30b-before-sentry-rss.log` | ad hoc (in the log) | 1.1.0 `check_feed` RSS and pft-budget lines on both hosts (the sentry RSS line in 30 failed on ssh quoting; re-run in 30b) | 576,712 KB on both |
| `31-tests.log` | shellcheck, ruff, pytest | at d181a51 | clean, 85 passed |
| `32-feedmem-run-FAIL-6-grader-gates.log` | `drill/feedmem-run.sh` at efe5739 | before scans, fleet sync in a pft-maint window, HISTORY_FROM, after scans, real units, alert, integrity, skew, node IDs, topics | 6 FAIL, all grader errors: the whole-file comparison removed only `generated_at`, but `feeds[].age_seconds` also counts from the scan clock (`32b-sentry-fulldiff.log`: 4 feeds x 4 lines, the only difference; findings digests equal); and the sampler records `result: null` for the heal unit (systemd garbage-collects the timer-less oneshot, so its InvocationID is gone; 11/11 earlier sentry heal records are null too) while `systemctl show -p Result` printed `success` in the run. Every other gate PASS |
| `33-feedmem-equiv.log` | `drill/feedmem-equiv.sh` (committed after 32) | 1.1.0 (`git show cf1036b`) and installed 1.1.1 scan one snapshot with `PFT_IS_NOW` pinned | PASS: `last-scan.json` and textfile byte-identical on both hosts |
| `34-mutate.log` | `tests/mutate.py` at efe5739 | 70 mutants incl. S11-S18 | 70/70 caught |

## Results (task_6de792bd, 2027-01-01, guarded accept renewal, imagescan 1.2.0, validator + sentry)

Code at bac4e400d80698317160d5545fccd5fd4378fed3; both recordings below ran at that commit. postfiatd was not
stopped, restarted or reconfigured. The real `/etc/pft-imagescan.accept` files were only read (sha256 equal at start
and end on both hosts); every write drill ran on window-shifted copies in a scratch directory. Published logs are
`--public` output plus the recorders' redaction (user, home, hosts, IPs, topics), and `drill/renew-publish.sh`
replaces the per-image scan result lines the installer prints (`pft_imagescan_fixable_high_critical{...}`: image
label and count) and the state of the pre-existing `PFTImagescanFixableHighCritical` rule with `<redacted>`, in
place, so line numbers match the raw recordings.

| log | script | what | result |
|---|---|---|---|
| `45a-rollback-to-base.log` | private helper (output only) | both hosts back to base 822928ff (renewal units + `accept_renew.py` removed, base `install.sh`), integrity + schedaudit accepted | PASS 377 / 219, schedaudit 0 new/removed |
| `45-renew-live.log` | `drill/renew-live-run.sh`, RUN=06 | install from base on the sentry (with a clean `--renew-timer --uninstall` and reinstall) and the validator; real files read-only (not due); guarded renewal on a shifted copy; forced refusal (`tag_current`, report copy says newer tag); throwaway-topic digest; rule reload; schedaudit/jobwatch/rulecheck/fleet/aptrust; integrity accept | 52 CHECK ok, `RESULT fails=0`; both nodes full, not restarted; 0 messages on the operator topics |
| `46-renew-offline.log` | `drill/renew-offline.sh` | shellcheck (CI job), ruff, 38 renewal tests, all 123 imagescan tests, promtool (CI job `rules`), uninstcheck, fleet/docdrift/runbookcheck, 26 renewal mutants | 15 CHECK ok, `RESULT fails=0`; 26/26 killed (guard 10, window 2, cap 1, atomic 5, redact 3, exit 1, shell 4) |

Four earlier live runs stopped on checks of the runner, not of the tool; each host was rolled back to the base and
re-accepted before the next run, and the runner was fixed in its own commit:

| log | failing check | cause -> fix |
|---|---|---|
| `40-renew-live-FAIL-runner-stdin.log` | 6 (sentry source copy and everything after it) | the ssh helper reads `/dev/null`, so `git archive \| ssh tar` got no archive -> stdin-passing helper `RI` (1379f2a) |
| `41-renew-live-FAIL-preflight-unaccepted.log` | 1 (preflight: integrity not PASS) | run 40 had left the validator changed and unaccepted -> rolled back and accepted before the next run |
| `42-renew-live-FAIL-runner-ls-count.log` | 1 (clean uninstall) | the uninstall worked; the check counted `ls`'s "cannot access" line as a unit file (80d77b2) |
| `43-renew-live-FAIL-runner-sha-series.log` | 2 (dry-run sha, scratch series) | bare sha256 compared to `sha  file`; series read after the 0-due re-run had reset them (b94766c) |

This change also fixed the `pytest (alertstats)` CI job, red since task_635e: `PFTDigestAckInvalid` was missing from
the alertstats digest list (`46-renew-offline.log`, the alertstats check).

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes; files the tools create later at run time are not listed).

```
sudo ./install.sh --uninstall | --pull --uninstall   disables the timer and removes that host's textfile (keeps
    the feed + inventory cache and the script).
sudo ./install.sh --renew-timer --uninstall          removes only the renewal units (a plain --uninstall removes
    them too); backups and decisions in /var/lib/pft-imagescan stay.
```

- **Removed by the uninstall:** `/etc/systemd/system/pft-imagescan-heal.service`, `/etc/systemd/system/pft-imagescan-accept-renew.service`, `/etc/systemd/system/pft-imagescan-accept-renew.timer`
- **Disabled but kept (unit files):** `/etc/systemd/system/pft-imagescan-pull.service`, `/etc/systemd/system/pft-imagescan-pull.timer`, `/etc/systemd/system/pft-imagescan.service`, `/etc/systemd/system/pft-imagescan.timer`
- **Kept (settings):** `/etc/pft-imagescan.env` - settings/secrets, so a reinstall keeps its configuration
- **Kept (code):** `/usr/local/bin/pft-imagescan`, `/usr/local/lib/pft-imagescan/` - the uninstall only stops the add-on; a reinstall overwrites them

Full removal by hand, after the uninstall above (nothing here touches postfiatd):

```bash
sudo rm -rf /etc/pft-imagescan.env /usr/local/bin/pft-imagescan /usr/local/lib/pft-imagescan/ /etc/systemd/system/pft-imagescan-pull.service /etc/systemd/system/pft-imagescan-pull.timer /etc/systemd/system/pft-imagescan.service /etc/systemd/system/pft-imagescan.timer
sudo systemctl daemon-reload
```
