# silencewatch: which active Alertmanager silences are dangerous right now

A silence is the quietest way to lose an alert: a planned-maintenance silence that was made for 20 minutes but set to
a week, one with no comment nobody can explain later, a `host=~".*"` silence that covers every rule, one that covers
the rules that page the operator, one that mutes the pipeline watchdog, or one that is hiding a firing alert right
now. `../alertstats` reports silenced seconds *after the fact* from history; `pft-silencewatch` audits the silences
that are **active now**, every 5 minutes, and turns each danger into a metric and a digest alert.

It is **read-only**: three HTTP GETs on loopback (Alertmanager `/api/v2/silences`, `/api/v2/alerts`, Prometheus
`/api/v1/rules?type=alert`). It never creates, changes or expires a silence and never sends a notification.

| file | what |
|---|---|
| `silencewatch.py` | the check (Python 3 stdlib), installed as `/usr/local/bin/pft-silencewatch` |
| `systemd/pft-silencewatch.{service,timer}` | every 5 min at :40 s, sandboxed: no capabilities, read-only system, loopback-only IP |
| `install.sh` | install / `--uninstall` on the validator (the host that runs ../alerts) |
| `pft-silencewatch.env.example` | optional settings (`/etc/pft-silencewatch.env`) |
| `../alerts/silencewatch.rules.yml`, `.tests.yml` | `PFTSilenceDangerous`, `PFTSilencewatchStale` and their promtool tests |
| `tests/test_silencewatch.py` | known-answer pytest suite: every finding and matcher operator, boundaries, negative controls, CLI exit codes |
| `tests/mutants.py` | 14 named single-site mutants, each killed by a named test |
| `drill/drill.sh` | recorded install + four-silence live drill on the validator |
| `logs/` | raw evidence logs of the recorded runs |

## Usage

```bash
pft-silencewatch check                       # table, exit 0 = no finding, 1 = findings, 2 = an API could not be read
pft-silencewatch check --format json         # every active silence: matchers, comment, rules covered, hidden alerts
sudo pft-silencewatch check --textfile /var/lib/pft-exporter/textfile/pft_silencewatch.prom   # what the timer does
pft-silencewatch check --fixture DIR         # offline: silences.json, alerts.json, rules.json from DIR
```

Settings (flags, or the same names in `/etc/pft-silencewatch.env`): `MAX_DURATION` (24h), `MIN_COMMENT` (10),
`BROAD_RULES` (5), `HOST_LABEL` (validator), `AM_URL`, `PROM_URL`.

## Findings

Only silences in state `active` are audited (pending and expired ones are ignored).

| finding | an active silence ... | decided from |
|---|---|---|
| `LONG` | lasts longer than `MAX_DURATION` (`endsAt - startsAt`) | the silence |
| `NO_REASON` | has a comment shorter than `MIN_COMMENT` characters after trimming | the silence |
| `BROAD` | may cover at least `BROAD_RULES` loaded alerting rules (distinct alertnames) | silence + rules API |
| `PAGE` | may cover a rule whose static labels carry `page="yes"` (the operator's phone set, ../quiet-alerts) | silence + rules API |
| `WATCHDOG` | matches the live `PFTAlertPipelineWatchdog` alert (if it is not active: may cover its rule) | silence + alerts API |
| `HIDING` | is listed by Alertmanager in `status.silencedBy` of at least one active alert | alerts API |

**Matcher semantics** are Alertmanager's: `=`, `!=`, `=~`, `!~`; a regex is anchored at both ends (`^(?:re)$`), so
`alertname=~"PFTJob"` does not match `PFTJobFailed`; an absent label is the empty string (so `host!="x"` and
`host=~".*"` match an alert without `host`, `host=~".+"` does not); an absent `isEqual` is `true`. A silence matches
an alert when every matcher matches.

**"May cover" a rule**: a rule's static labels (its `labels:` plus `alertname`) are known; every other label (`host`,
`instance`, ...) is set by the rule's expression at run time and is unknown. A matcher on a static label is decided
(yes/no); a matcher on an unknown label *may* match. A silence may cover a rule unless one of its matchers is decided
"no". So the playbook-style maintenance silence `host="validator"` may cover every rule: it is `BROAD` and `PAGE`
(it can hide a node-down page for that host), but not `WATCHDOG`, because the live watchdog alert has no `host` label.

**Cross-check**: for every silence the check also evaluates its matchers on every active alert itself and compares
the result with Alertmanager's `silencedBy`. Any difference is exported as `pft_silencewatch_matcher_disagreements`
(and fires `PFTSilencewatchStale`): it would mean this tool's semantics are wrong.

### Limits

* Static analysis cannot know the label values an expression will produce, so `BROAD`/`PAGE` are "may cover", never
  "will hide"; `HIDING` is the definitive "hides now".
* Regexes are compiled with Python `re`, Alertmanager uses Go RE2. Ordinary regexes (alternation, classes, `.*`)
  behave the same; a regex Python cannot compile makes the run exit 2 (up 0) instead of guessing.
* Inhibition (`inhibitedBy`) is not audited: inhibit rules live in `../alerts/alertmanager.yml`, reviewed with it.
* A broad silence can also hide `PFTSilenceDangerous` in Alertmanager. pft-digest reads Prometheus `ALERTS`, which
  silences do not touch, so the daily digest still lists it.

## Metrics

`/var/lib/pft-exporter/textfile/pft_silencewatch.prom`, written atomically every run, label `host`:

| metric | meaning |
|---|---|
| `pft_silencewatch_up` | 1 = every API read and every silence parsed; 0 = exit 2 (no other series then) |
| `pft_silencewatch_collect_timestamp_seconds` | time of the last run |
| `pft_silencewatch_active_silences` | active silences |
| `pft_silencewatch_findings{finding}` | active silences with that finding; all six are always exported (0 = none) |
| `pft_silencewatch_hidden_alerts` | distinct active alerts Alertmanager reports as silenced |
| `pft_silencewatch_matcher_disagreements` | alerts where Alertmanager's `silencedBy` and this check differ |
| `pft_silencewatch_max_remaining_seconds` | longest time an active silence still runs |

## Alerts

Both are digest-only (`severity: warning`, `notify: digest`, no `page` label): they never push to the phone.

* `PFTSilenceDangerous{host, finding}`: at least one active silence has the finding for 10 min (two runs). A short
  drill or a planned restart under 10 minutes does not fire it. Check: `sudo pft-silencewatch check`.
* `PFTSilencewatchStale{host}`: for 10 min the last run is older than 15 min, a run could not read an API
  (`up 0`), or the matcher cross-check disagrees with Alertmanager. Check: `systemctl status pft-silencewatch.service`.

Run `sudo pft-silencewatch check` for the silence ids, matchers and comments, then expire or narrow the silence
(`amtool silence expire ID`).

## Install

On the validator, through pft-fleet like every add-on (manifest rows `silencewatch`), then:

```bash
sudo ./install.sh              # binary + units, 2 rulecheck lines, first audit through the unit, enable the timer
sudo ./install.sh --uninstall  # disable + remove timer, units, binary, textfile and rulecheck lines
sudo pft-integrity accept --reason "silencewatch installed"
```

`install.sh` is idempotent (a second run reports `changed: false`). The rule file is listed in
`../alerts/prometheus.yml`; reload Prometheus (`docker kill -s HUP pft-prometheus`) after installing.

## Tests

From the repo root:

```bash
python3 -m pytest -q -p no:cacheprovider silencewatch/tests      # known-answer suite
python3 -I silencewatch/tests/mutants.py                         # 14 mutants, each must be killed by its named test
docker run --rm -v "$PWD/alerts:/w:ro" -w /w --entrypoint promtool prom/prometheus:v3.16.0 test rules silencewatch.tests.yml
shellcheck silencewatch/install.sh silencewatch/drill/*.sh; ruff check silencewatch
```

The fixtures are built in the test file (synthetic silences, alerts and a six-rule rules API answer with two
`page="yes"` rules and the watchdog), so every expected finding can be checked by hand.

## Drill

`drill/drill.sh` installs silencewatch at the pushed HEAD through pft-fleet in a pft-maint window (its messages go
to a throwaway ntfy topic), accepts the new files into pft-integrity, schedaudit and jobwatch, and loads the rules
only once the textfile is clean. Then it posts one **synthetic** alert (`PFTSilencewatchDrill`, `severity: info`,
routed to the digest receiver, which has no integration) and creates four silences of at most 15 minutes:

| silence | matchers | expected |
|---|---|---|
| D1 | `alertname="PFTSilencewatchDrillLong"`, 15 min (the drill's check uses `--max-duration 10m`) | `LONG` |
| D2 | `alertname="PFTSilencewatchDrillNoReason"`, comment `drill` | `NO_REASON` |
| D3 | `host="silencewatch-drill.invalid"` (no alert carries it) | `BROAD`, `PAGE` |
| D4 | `alertname="PFTSilencewatchDrill"`, `drill=~"silence.*"` | `HIDING` (the synthetic alert only) |

No drill silence matches a real alert: the drill asserts that Alertmanager lists exactly one silenced alert (the
synthetic one, by D4). `WATCHDOG` is proven by the test suite only, because a live case would have to mute the real
pipeline watchdog. The drill then expires the silences, resolves the synthetic alert, requires exit 0 and an
all-zero textfile, checks that no `PFTSilence*` alert fired, that both nodes are `full` and were not restarted, that
pft-integrity passes on both hosts, and reads back every operator ntfy topic (must be 0 messages).
