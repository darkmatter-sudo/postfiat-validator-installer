#!/usr/bin/env python3
"""Mutation harness for pft-seccomp.sh: apply each mutant (exactly one textual match) to a copy of the tool, run
tests/run-tests.sh against it with a timeout, and count it CAUGHT if the suite fails or hangs (a hang is a caught
mutant, never a stuck harness). An unmutated control run must pass first; a mutant whose text does not match exactly
once is NOT APPLIED and fails the harness. A failing suite counts as CAUGHT only with a RESULT line and at least one
FAIL line (else BROKEN, which fails the harness); the control runs from a copy next to the same helper files. Each suite runs in its own session and the whole process group is
SIGKILLed on timeout (subprocess's own timeout kills only the bash, and a hanging grandchild kept polling for 1.5 h
in backfill/); the run ends with an orphan check. Mutants run JOBS at a time (default 2) under nice 19.
Usage: python3 -u tests/mutate.py [--timeout SEC] [--jobs N] [--only M01,M02,...]   (--only: a dev subset)
Temp files go under TEST_TMPDIR (default ~/.cache): /tmp is noexec on the hardened hosts.
"""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "..", "pft-seccomp.sh")
SUITE = os.path.join(HERE, "run-tests.sh")

# (id, description, old text, new text). Gates (audit grading, apply refusals, health gate) and rollback paths.
MUTANTS = [
    # audit grading
    (
        "M01",
        "kernel: errno logging not required",
        '[[ " $al " == *" errno "* ]] && add PASS logging',
        "true && add PASS logging",
    ),
    (
        "M02",
        "profile: check result ignored",
        'elif ! d="$(py check "$PROFILE_FILE" --table "$(table_file)")"; then',
        "elif false; then",
    ),
    (
        "M03",
        "container: Docker default graded PASS",
        "default) add FAIL container",
        "default) add PASS container",
    ),
    (
        "M04",
        "container: unconfined graded PASS",
        "unconfined) add FAIL container",
        "unconfined) add PASS container",
    ),
    (
        "M05",
        "container: drift graded PASS",
        '*) add FAIL container "$c stored seccomp profile',
        '*) add PASS container "$c stored seccomp profile',
    ),
    (
        "M06",
        "canonical compare replaced by raw file sha",
        'want="sha256:$(canon "$PROFILE_FILE")"; add PASS profile',
        'want="sha256:$(sha "$PROFILE_FILE")"; add PASS profile',
    ),
    (
        "M07",
        "filter: init mode not checked",
        '[ "${pm%% *}" = 2 ] && add PASS filter',
        "true && add PASS filter",
    ),
    (
        "M08",
        "recreate: compose override not required",
        '[ "$found" = 1 ] && add PASS recreate',
        "true && add PASS recreate",
    ),
    (
        "M09",
        "confine: cap_drop ALL not required",
        'index("ALL") != null\' <<<"$ins" >/dev/null \\\n      && add PASS confine:cap_drop',
        'true\' <<<"$ins" >/dev/null \\\n      && add PASS confine:cap_drop',
    ),
    (
        "M10",
        "WARN not counted as a finding",
        'case "$1" in FAIL|WARN) FINDINGS',
        'case "$1" in FAIL) FINDINGS',
    ),
    (
        "M11",
        "denials: errno filter dropped (LOG records counted)",
        '$1 == "errno" { n += $5',
        "1 { n += $5",
    ),
    (
        "M12",
        "denials: label filter dropped (throwaways counted)",
        'py audit --table "$(table_file)" --since "$1" --subj "$2" "${files[@]}"',
        'py audit --table "$(table_file)" --since "$1" "${files[@]}"',
    ),
    (
        "M13",
        "denials: count shown but graded PASS",
        "else add WARN denials",
        "else add PASS denials",
    ),
    (
        "M14",
        "denials: unreadable log graded PASS",
        "then DENIED=0; add FAIL denials",
        "then DENIED=0; add PASS denials",
    ),
    ("M15", "prom: failing check exported as 1", '($1 == "PASS") }', "1 }"),
    (
        "M16",
        "ack: malformed file accepted",
        'select(type == "object" and (.until | type) == "number" and (.reason | type) == "string") | .until',
        ".until // 0",
    ),
    (
        "M17",
        "ack: hides records after --until",
        "      eff=$((au + 1))",
        "      eff=$(now)",
    ),
    (
        "M18",
        "ack: future --until accepted",
        '[ "$u" -le "$(now)" ] || die "--until must be',
        'true || die "--until must be',
    ),
    (
        "M19",
        "validate: host label not enforced",
        'pft_seccomp_[a-z_]+\\{host="\'"$h"\'"(,',
        'pft_seccomp_[a-z_]+\\{host="[a-z-]+"(,',
    ),
    (
        "M20",
        "pull: rejected file replaces the last good copy",
        'if ! why="$(validate "$tmp" "$PEER_LABEL")"; then rm -f "$tmp"; die "pulled file rejected: $why" 2; fi',
        "true",
    ),
    # apply refusals
    (
        "M21",
        "apply: --yes not required",
        '[ "$YES" = 1 ] || { echo "$(ts) apply: REFUSED - apply re-creates',
        'true || { echo "$(ts) apply: REFUSED - apply re-creates',
    ),
    (
        "M22",
        "apply: no maintenance window required",
        'if [ "$w" != active ]; then echo "refuse no active',
        'if false; then echo "refuse no active',
    ),
    (
        "M23",
        "apply: window length not checked",
        'elif [ "$rem" -lt "$need" ]; then',
        "elif false; then",
    ),
    (
        "M24",
        "apply: data-collection locks ignored",
        'elif [ "$nl" -gt 0 ]; then echo "refuse $nl',
        'elif false; then echo "refuse $nl',
    ),
    (
        "M25",
        "apply: node full not required",
        'rs="$(rpc_state "$c")"; [ "$rs" = full ] ||',
        'rs="$(rpc_state "$c")"; true ||',
    ),
    (
        "M26",
        "apply: candidate check ignored",
        'd="$(py check "$src" --table "$(table_file)")" || {',
        'd="$(py check "$src" --table "$(table_file)")"; true || {',
    ),
    (
        "M27",
        "apply: AppArmor label not required",
        '[ -n "$(subj_of "$ins")" ] || { echo "$(ts) apply: REFUSED - $c has no AppArmor label',
        'true || { echo "$(ts) apply: REFUSED - $c has no AppArmor label',
    ),
    (
        "M28",
        "apply: an apply in place not detected (no update: its state overwritten, not archived)",
        'if [ -f "$STATE_FILE" ] && [ "$(jq -r \'.rolled_back // false\' "$STATE_FILE" 2>/dev/null)" != true ]; then',
        "if false; then",
    ),
    # health gate
    (
        "M29",
        "gate: stored profile not compared",
        '[ "$st" = "$want" ] || why+=',
        "true || why+=",
    ),
    (
        "M30",
        "gate: init filter mode not checked",
        '[ "${pm%% *}" = 2 ] || why+=" init Seccomp',
        'true || why+=" init Seccomp',
    ),
    (
        "M31",
        "gate: server_state not checked",
        '[ "$rs" = full ] || why+=" server_state',
        'true || why+=" server_state',
    ),
    (
        "M32",
        "gate: confine signature not compared",
        '[ -n "$ins" ] && [ "$(confine_sig "$ins")" = "$sig" ] || why+=',
        "true || why+=",
    ),
    (
        "M33",
        "gate: pft daemons not checked",
        'for u in $daemons; do [ "$("$SYSTEMCTL" is-active "$u" 2>/dev/null)" = active ] || why+=" $u inactive;"; done',
        "true",
    ),
    (
        "M34",
        "gate: denials since T0 ignored",
        'if [ "${d%%$\'\\t\'*}" != 0 ]; then echo "$(ts) apply: gate FAIL',
        'if false; then echo "$(ts) apply: gate FAIL',
    ),
    (
        "M35",
        "gate: injected failure ignored",
        '[ "$mode" = apply ] && [ "$INJECT" = health ] && why+=',
        "false && why+=",
    ),
    (
        "M36",
        "gate: add-ons' docker exec commands skipped",
        '  exercise_addons "$c"\n  lx "$DOCKER" exec "$c" ps -eo pid,comm\n}\n\n# Health gate',
        '  lx "$DOCKER" exec "$c" ps -eo pid,comm\n}\n\n# Health gate',
    ),
    (
        "M37",
        "confine sig: AppArmor label not part of it",
        '    apparmor: (.AppArmorProfile // ""),\n',
        "",
    ),
    (
        "M38",
        "run args: seccomp option not set",
        '(if $sc != "default" then "--security-opt=seccomp=\\($sc)" else empty end),\n    .Config.Image',
        "empty,\n    .Config.Image",
    ),
    (
        "M39",
        "run args: other security_opt dropped (nnp, apparmor)",
        '(.HostConfig.SecurityOpt // [] | map(select(startswith("seccomp") | not))[] | "--security-opt=\\(.)"),',
        "empty,",
    ),
    (
        "M40",
        "integrity: foreign items accepted",
        'other="$(grep -vxE "container:$1|compose:\\.env|compose:docker-compose\\.seccomp\\.yml" <<<"$items")"',
        'other=""',
    ),
    # rollback paths
    (
        "M41",
        "apply: gate failure does not roll back",
        'echo "$(ts) apply: gate failed -> automatic rollback"; do_rollback auto; local rc=$?',
        'echo "$(ts) apply: gate failed -> automatic rollback"; local rc=0',
    ),
    (
        "M42",
        "apply: failed docker run does not roll back",
        'echo "$(ts) apply: docker run failed -> automatic rollback"; do_rollback auto && return 1; return 5;',
        'echo "$(ts) apply: docker run failed -> automatic rollback"; return 1;',
    ),
    (
        "M43",
        "apply: failed compose up does not roll back",
        'echo "$(ts) apply: compose up failed -> automatic rollback"; do_rollback auto && return 1; return 5;',
        'echo "$(ts) apply: compose up failed -> automatic rollback"; return 1;',
    ),
    (
        "M44",
        "rollback: .env not restored (no prior override)",
        '        cp -p -- "$(jq -r .env_backup <<<"$s")" "$R$wd/.env" && rm -f',
        "        true && rm -f",
    ),
    (
        "M45",
        "rollback: prior override deleted instead of restored",
        'if [ -n "$ob" ]; then # an override existed',
        "if false; then # an override existed",
    ),
    (
        "M46",
        "rollback: previous profile file not restored",
        '  if [ -n "$pb" ] && [ -f "$pb" ]; then\n    cp -p "$pb" "$pf"',
        '  if false; then\n    cp -p "$pb" "$pf"',
    ),
    (
        "M47",
        "rollback: new profile file left behind",
        'if [ -z "$pb" ] && [ -f "$pf" ]; then rm -f "$pf";',
        'if false; then rm -f "$pf";',
    ),
    (
        "M48",
        "rollback: restart policy not restored",
        '"$DOCKER" update --restart="$(jq -r .restart <<<"$s")" "$c"',
        '"$DOCKER" update --restart=no "$c"',
    ),
    (
        "M49",
        "rollback: gate result ignored",
        'health_gate rollback "$c" "$before" "$pre" "$sig" "$daemons" 0 || return 5',
        'health_gate rollback "$c" "$before" "$pre" "$sig" "$daemons" 0 || true',
    ),
    (
        "M50",
        "rollback: gate wants the candidate, not the previous state",
        'health_gate rollback "$c" "$before" "$pre" "$sig"',
        'health_gate rollback "$c" "$before" "$(jq -r .want_state <<<"$s")" "$sig"',
    ),
    (
        "M51",
        "rollback: outside a maintenance window",
        'gate="$(maint_gate)"; case "$gate" in ok*) ;; *) echo "$(ts) rollback: REFUSED',
        'gate="ok"; case "$gate" in ok*) ;; *) echo "$(ts) rollback: REFUSED',
    ),
    (
        "M52",
        "apply: previous container keeps its restart policy",
        ' && "$DOCKER" update --restart=no "$old" >/dev/null',
        "",
    ),
    (
        "M53",
        "apply output: IPv4 not masked",
        "; s/([0-9]{1,3}\\.){3}[0-9]{1,3}/<redacted-ip>/g",
        "",
    ),
    # cpu weight / memory.low across compose re-creates
    (
        "M55",
        "apply: resources not restored after compose up",
        '    keep_resources "$c" "$sig" || { echo "$(ts) apply: resources not restored',
        '    true || { echo "$(ts) apply: resources not restored',
    ),
    (
        "M56",
        "rollback: resources not restored after compose up",
        'keep_resources "$c" "$sig" || { echo "$(ts) ROLLBACK FAILED: resources"',
        'true || { echo "$(ts) ROLLBACK FAILED: resources"',
    ),
    (
        "M57",
        "confine signature ignores cpu_shares",
        "cpu_shares: (.HostConfig.CpuShares // 0), memory_reservation",
        "memory_reservation",
    ),
    (
        "M58",
        "run args drop --cpu-shares",
        '(if (.HostConfig.CpuShares // 0) > 0 then "--cpu-shares=',
        '(if false then "--cpu-shares=',
    ),
    (
        "M59",
        "keep_resources: docker update failure ignored",
        '"$DOCKER" update "${a[@]}" "$1" >/dev/null || {',
        '"$DOCKER" update "${a[@]}" "$1" >/dev/null; true || {',
    ),
    (
        "M60",
        "apply: a failed automatic rollback exits 1 like a successful one",
        'echo "$(ts) apply: resources not restored -> automatic rollback"; do_rollback auto && return 1; return 5;',
        'echo "$(ts) apply: resources not restored -> automatic rollback"; do_rollback auto; return 1;',
    ),
    (
        "M61",
        "denials: expected-errno skip applied to every errno record",
        '$1 == "errno" && ($2 in sk) {',
        '$1 == "errno" {',
    ),
    (
        "M62",
        "expected_errno: EPERM rules qualify as expected",
        "(.errnoRet // 1) != 1 and ",
        "",
    ),
    (
        "M63",
        "expected_errno: argument-filtered rules qualify as expected",
        " and ((.args // []) | length) == 0",
        "",
    ),
    (
        "M64",
        "expected_errno: conditional (includes/excludes) rules qualify as expected",
        '(has("includes") | not) and (has("excludes") | not)',
        "true",
    ),
    (
        "M65",
        "audit: profile not passed to denials (expected answers counted as denials)",
        'denials "$eff" "$subj" "$PROFILE_FILE"',
        'denials "$eff" "$subj"',
    ),
    (
        "M66",
        "apply gate: profile not passed to denials (clone3 ENOSYS fails the gate, live run 11)",
        'denials "$t0" "$(subj_of "$ins")" "$PROFILE_FILE"',
        'denials "$t0" "$(subj_of "$ins")"',
    ),
    (
        "M67",
        "ack-denials: profile not passed to denials (expected answers acknowledged as denials)",
        'a="$(denials "$((prev + 1))" "$subj" "$PROFILE_FILE")"',
        'a="$(denials "$((prev + 1))" "$subj")"',
    ),
    (
        "M68",
        "rollback: drift guard ignores a changed container/.env",
        '[ -z "$drift" ] || { echo "$(ts) rollback: REFUSED',
        'true || { echo "$(ts) rollback: REFUSED',
    ),
    (
        "M69",
        "rollback: a state without a post-apply fingerprint is rolled back",
        '[ -n "$fp0" ] || { echo "$(ts) rollback: REFUSED',
        'true || { echo "$(ts) rollback: REFUSED',
    ),
    (
        "M70",
        "rollback of an update: the replaced apply's state not put back",
        'if [ -n "$ps" ] && [ -f "$ps" ]; then # an update rolled back',
        "if false; then # an update rolled back",
    ),
    (
        "M71",
        "post-apply fingerprint without the container id",
        'jq -cn --arg c "$id" --arg e "$env"',
        'jq -cn --arg c - --arg e "$env"',
    ),
    (
        "M72",
        "post-apply fingerprint without the .env sha256",
        '[ -f "$R$3/.env" ] && env="$(sha "$R$3/.env")"',
        ": .env",
    ),
    (
        "M73",
        "apply's compose up without --force-recreate (live-03: same model -> container left as it is)",
        '"$DOCKER" compose up -d --force-recreate "$svc" 2>&1 ) | sed \'s/^/  | /\'\n    [ "${PIPESTATUS[0]}" = 0 ] || { echo "$(ts) apply',
        '"$DOCKER" compose up -d 2>&1 ) | sed \'s/^/  | /\'\n    [ "${PIPESTATUS[0]}" = 0 ] || { echo "$(ts) apply',
    ),
    (
        "M74",
        "rollback's compose up without --force-recreate",
        '"$DOCKER" compose up -d --force-recreate "$svc" 2>&1 ) | sed \'s/^/  | /\'\n      [ "${PIPESTATUS[0]}" = 0 ] || { echo "$(ts) ROLLBACK',
        '"$DOCKER" compose up -d 2>&1 ) | sed \'s/^/  | /\'\n      [ "${PIPESTATUS[0]}" = 0 ] || { echo "$(ts) ROLLBACK',
    ),
    (
        "M75",
        "apply state without the compose service (rollback falls back to the container label)",
        "service:$svc, env_backup",
        "env_backup",
    ),
]
# Mutants of the live drill's libs: drill/denied-lib.sh (host-run.sh's own denial counter, env DRILL_LIB) and
# drill/stop-lib.sh (what live-run.sh's stop path may accept, env STOP_LIB), both sourced by the suite. Each is applied
# to a copy of the lib that the suite loads via that env var, with the unmutated tool. L* = denied-lib, S* = stop-lib.
LIBS = {
    "L": ("DRILL_LIB", os.path.join(HERE, "..", "drill", "denied-lib.sh")),
    "S": ("STOP_LIB", os.path.join(HERE, "..", "drill", "stop-lib.sh")),
    "W": ("WARMUP_LIB", os.path.join(HERE, "..", "drill", "warmup-lib.sh")),
    "D": ("DRAIN_LIB", os.path.join(HERE, "..", "drill", "drain-lib.sh")),
}
LIB_MUTANTS = [
    (
        "L01",
        "drill counter: expected errno answers not skipped (live run 16 stop reproduced)",
        "else if (s in sk) next",
        "",
    ),
    (
        "L02",
        "drill counter: named syscall filter ignored",
        'if (n != "") { if (s != n) next }',
        'if (n != "") { }',
    ),
    (
        "L03",
        "expected_list: EPERM rules qualify as by design",
        "(.errnoRet // 1) != 1 and",
        "",
    ),
    (
        "L04",
        "expected_list: argument-filtered rules qualify as by design",
        "((.args // []) | length) == 0",
        "true",
    ),
    (
        "L05",
        "drill counter: SINCE bound ignored",
        "+ 0 >= t + 0) c++",
        "+ 0 >= 0) c++",
    ),
    (
        "L06",
        "drill counter: AppArmor label not required",
        'index($0, " subj=" l " ") &&',
        "",
    ),
    (
        "L07",
        "pre state: written world-readable",
        "(umask 077 && printf",
        "(printf",
    ),
    (
        "L08",
        "pre state: empty field saved",
        '[ -n "$2" ] && [ -n "$3" ] || return 1',
        "",
    ),
    (
        "L09",
        "pre state: missing file not reported",
        '[ -r "$1" ] || return 1\n  l="$(head -n 1 "$1")"',
        '[ -r "$1" ] || return 0\n  l="$(head -n 1 "$1")"',
    ),
    (
        "L10",
        "pre state: malformed line accepted",
        "]+)$'\\t'([^[:space:]]+)$ ]] || return 1",
        "]+)(.*)$ ]] || return 1",
    ),
    (
        "S01",
        "stop accept: container accepted while not under the profile",
        '"container:$2") [ "$3" = 1 ] &&',
        '"container:$2") true &&',
    ),
    (
        "S02",
        "stop accept: container accepted whatever field changed",
        "changed +security_opt *$",
        "changed",
    ),
    (
        "S03",
        "stop accept: any other item accepted",
        "*) return 1 ;;",
        "*) ;;",
    ),
    (
        "S04",
        "stop accept: look-alike unit names accepted",
        "unit:pft-seccomp.service | unit:pft-seccomp.timer",
        "unit:pft-seccomp* ",
    ),
    (
        "W01",
        "warm-up: one container ok still counts as warm-up",
        "if (!(c in ins)) exit 1",
        "",
    ),
    (
        "W02",
        "warm-up: no memtrend series counts as warm-up",
        "exit (n > 0 ? 0 : 1)",
        "exit 0",
    ),
    (
        "W03",
        "rulecheck: memtrend DEAD accepted without warm-up",
        '[ "$2" = 1 ] || return 1',
        "",
    ),
    (
        "W04",
        "rulecheck: DEAD count not compared with the memtrend lines",
        '[ -n "$n_dead" ] && [ "$n_dead" = "$n_mt" ] || return 1',
        "",
    ),
    (
        "W05",
        "rulecheck: other findings (STALE/ERROR) accepted",
        "PARTIAL 0 DEAD [0-9]+ ERROR 0 IGNORED [0-9]+ \\| textfiles: FRESH [0-9]+ STALE 0 MISSING 0",
        "PARTIAL [0-9]+ DEAD [0-9]+ ERROR [0-9]+ IGNORED [0-9]+ \\| textfiles: FRESH [0-9]+ STALE [0-9]+ MISSING [0-9]+",
    ),
    (
        "W06",
        "drain: every PFTRuleDead dropped while warm",
        r"'^PFTRuleDead\{host=[^,}]*,group=pft-memtrend\} '",
        r"'^PFTRuleDead'",
    ),
    (
        "W07",
        "drain: memtrend PFTRuleDead dropped when not warm",
        'if [ "$1" = 1 ]; then',
        "if true; then",
    ),
    (
        "D01",
        "drain: keyescrow drift dropped after the swap ended",
        'if [ "$1" = 1 ]; then grep -vE',
        "if true; then grep -vE",
    ),
    (
        "D02",
        "drain: every PFTKeyEscrowStale dropped (reason=age too)",
        r"(pending|firing) reason=drift$'",
        r"(pending|firing) reason=.*$'",
    ),
    (
        "D03",
        "drain: any alert with reason=drift dropped, not only PFTKeyEscrowStale",
        r"'^PFTKeyEscrowStale\{[^}]*\} ",
        r"'^[A-Za-z]+\{[^}]*\} ",
    ),
    (
        "D04",
        "keyescrow: drift count not checked",
        "; escrow drift 0, .* -> exit 0$'",
        "; escrow drift [0-9]+, .* -> exit 0$'",
    ),
    (
        "D05",
        "keyescrow: exit status not checked",
        "; escrow drift 0, .* -> exit 0$'",
        "; escrow drift 0, '",
    ),
]
# Equivalent mutants (no input can reach the difference) are documented here instead of counted.
#  M54 lx "return $rc" -> "return 0": lx is used only in the exercise steps (exercise_addons, exercise, exercise_live,
#      the throwaway restart/rm); every caller ignores their status on purpose (a failing exercise command is the
#      signal the seccomp denial check reads, not an error), so no input can observe lx's return value. Survived in
#      recorded run 09; removed from MUTANTS after that run. If a caller ever does `lx ... ||`, restore it with a test.
EQUIVALENT = ["M54"]


def run_suite(tool, timeout, lib=None):
    """-> (PASS|FAIL|HANG, stdout). The suite gets its own session; on timeout the whole group is SIGKILLed."""
    env = dict(os.environ, **{lib[0]: lib[1]}) if lib else None
    p = subprocess.Popen(
        ["nice", "-n", "19", "bash", SUITE, tool],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
        env=env,
    )
    try:
        out, _ = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return "HANG", ""
    return ("PASS" if p.returncode == 0 else "FAIL"), out


def one(work, timeout, src, m, libsrc=None):
    """A tool mutant (libsrc None) or a drill-lib mutant (src = the unmutated tool, libsrc = the lib to mutate)."""
    mid, desc, old, new = m
    target = src if libsrc is None else libsrc
    n = target.count(old)
    if n != 1:
        return mid, "NOT APPLIED", f"({n} matches) - {desc}"
    path = os.path.join(work, f"{mid}.sh")
    with open(path, "w") as f:
        f.write(target.replace(old, new, 1))
    if libsrc is None:
        st, out = run_suite(path, timeout)
    else:
        tool = os.path.join(work, f"{mid}-tool.sh")
        with open(tool, "w") as f:
            f.write(src)
        st, out = run_suite(tool, timeout, lib=(LIBS[mid[0]][0], path))
        os.remove(tool)
    os.remove(path)
    if st == "PASS":
        return mid, "SURVIVED", f"- {desc}"
    if st == "HANG":
        return mid, "CAUGHT", f"- {desc} [suite hung (timeout, process group killed)]"
    fails = [ln[5:] for ln in out.splitlines() if ln.startswith("FAIL ")]
    done = any(ln.startswith("RESULT:") for ln in out.splitlines())
    if not fails or not done:
        # a suite that died before its checks proves nothing about the mutant (log 04: every mutant copy lacked the
        # helper next to it, so the suite stopped at its first generate and all 54 read as caught)
        last = out.strip().splitlines()[-1:] or [""]
        return (
            mid,
            "BROKEN",
            f"- {desc} [suite failed without a FAIL line or RESULT: {last[0][:120]}]",
        )
    return mid, "CAUGHT", f"- {desc} [{len(fails)} failing: {'; '.join(fails[:2])}]"


def main():
    a = sys.argv
    timeout = int(a[a.index("--timeout") + 1]) if "--timeout" in a else 900
    jobs = int(a[a.index("--jobs") + 1]) if "--jobs" in a else 2
    only = set(a[a.index("--only") + 1].split(",")) if "--only" in a else None
    with open(TOOL) as f:
        src = f.read()
    base = os.environ.get("TEST_TMPDIR", os.path.expanduser("~/.cache"))
    os.makedirs(base, exist_ok=True)
    work = tempfile.mkdtemp(prefix="pft-sc-mut.", dir=base)
    # the tool finds its helper, margin and Docker reference profile next to itself: give every copy the same
    # neighbours, and run the control from a copy in the same place, so a broken copy setup fails the control
    tooldir = os.path.dirname(os.path.abspath(TOOL))
    for rel in (
        "pft_seccomp.py",
        "margin.tsv",
        os.path.join("ref", "docker-default-29.1.3.json"),
    ):
        os.makedirs(os.path.dirname(os.path.join(work, rel)), exist_ok=True)
        shutil.copy2(os.path.join(tooldir, rel), os.path.join(work, rel))
    ctl = os.path.join(work, "CONTROL.sh")
    with open(ctl, "w") as f:
        f.write(src)
    st, out = run_suite(ctl, timeout)
    os.remove(ctl)
    last = [ln for ln in out.splitlines() if ln.startswith("RESULT:")]
    print(f"control (unmutated): {st} {last[-1] if last else ''}", flush=True)
    if st != "PASS":
        print("RESULT: control run failed, mutants not run")
        shutil.rmtree(work)
        return 2
    libsrc = {}
    for k, (_, path) in LIBS.items():
        with open(path) as f:
            libsrc[k] = f.read()
    selected = [(m, None) for m in MUTANTS if only is None or m[0] in only]
    selected += [
        (m, libsrc[m[0][0]]) for m in LIB_MUTANTS if only is None or m[0] in only
    ]
    res = {}
    with ThreadPoolExecutor(max_workers=jobs) as ex:
        for mid, status, text in ex.map(
            lambda ml: one(work, timeout, src, ml[0], ml[1]), selected
        ):
            res[mid] = status
            print(f"{mid} {status} {text}", flush=True)
    shutil.rmtree(work)
    c = sum(1 for s in res.values() if s == "CAUGHT")
    sv = sum(1 for s in res.values() if s == "SURVIVED")
    na = sum(1 for s in res.values() if s == "NOT APPLIED")
    br = sum(1 for s in res.values() if s == "BROKEN")
    orphans = subprocess.run(
        ["pgrep", "-fc", "pft-sc-mut\\."], capture_output=True, text=True, check=False
    ).stdout.strip()
    print(f"orphan check: {orphans or 0} process(es) still running from mutant copies")
    subset = (
        f" (--only subset of {len(MUTANTS) + len(LIB_MUTANTS)})"
        if only is not None
        else ""
    )
    print(
        f"RESULT: {c} caught, {sv} survived, {na} not applied, {br} broken of {len(selected)}{subset}"
        f" (+ {len(EQUIVALENT)} documented equivalent{': ' + ', '.join(EQUIVALENT) if EQUIVALENT else ''})"
    )
    return 0 if sv == 0 and na == 0 and br == 0 and (orphans or "0") == "0" else 1


if __name__ == "__main__":
    sys.exit(main())
