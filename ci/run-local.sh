#!/usr/bin/env bash
# One entry point for the CI gate, used unchanged by .github/workflows/ci.yml and by a local run:
#   ci/run-local.sh shell              shellcheck (pinned image) on every script from list-suites.sh shell
#   ci/run-local.sh rules              promtool check rules / test rules, promtool check config, amtool check-config
#   ci/run-local.sh pytest [DIR...]    offline tests per folder (default: every folder from list-suites.sh pytest):
#                                      pytest, plus script-style suites from ci/script-suites.tsv as python3 -u FILE
#   ci/run-local.sh uninst             uninstcheck default run: fails when any add-on uninstall row is open
#   ci/run-local.sh all                all four
# Needs docker for shell/rules (images pinned by digest below). pytest runs each folder in a private network
# namespace that holds only an up loopback (sudo unshare -n, then back to the calling user), so a test that
# reaches for the network fails here as it would offline; CI_OFFLINE=0 skips the namespace (no sudo needed).
# Prints one "CHECK ok|FAIL <what>" line per check and "RESULT: fails=N checks=M"; exit 0 only if fails=0.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.8.0@sha256:4c4427336d2b4bdb054a1e97396fa2e9ca0c329a1f43f831b99bcaae4ac24fcd"
PROM_IMAGE="prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"
AM_IMAGE="prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c"
DOCKER="${CI_DOCKER:-docker}"
fails=0; checks=0

grade() {   # NAME RC
  checks=$((checks + 1))
  if [ "$2" -eq 0 ]; then printf 'CHECK ok   %s\n' "$1"; else fails=$((fails + 1)); printf 'CHECK FAIL %s (rc=%s)\n' "$1" "$2"; fi
}

run_shell() {
  local list out rc n
  list="$(mktemp)"; ci/list-suites.sh shell > "$list" || { grade "list-suites shell" 2; rm -f "$list"; return; }
  n="$(wc -l < "$list")"
  echo "== shellcheck $SHELLCHECK_IMAGE -S warning -x -P SCRIPTDIR on $n file(s)"
  # -x -P SCRIPTDIR: follow each script's `# shellcheck source=` directive relative to the script, as every
  # folder README's lint step does (cd FOLDER && shellcheck -x ...), so variables set for a sourced library count.
  out="$(tr '\n' '\0' < "$list" | xargs -0 -n 40 -P 4 "$DOCKER" run --rm --network none -v "$PWD:/mnt:ro" -w /mnt \
    "$SHELLCHECK_IMAGE" -S warning -x -P SCRIPTDIR -f gcc 2>&1)"; rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  echo "findings: $(printf '%s' "$out" | grep -c ': \(warning\|error\): ')"
  # rc 0 = no findings; xargs returns 123 when any shellcheck call exits 1 (findings) and 124+ when it could not run
  grade "shellcheck $n files" "$rc"
  rm -f "$list"
}

promtool() { "$DOCKER" run --rm --network none --entrypoint promtool -v "$PWD:/w:ro" -w "/w/$1" "$PROM_IMAGE" "${@:2}"; }

run_rules() {
  local f rc
  echo "== promtool check rules ($PROM_IMAGE)"
  mapfile -t rf < <(ci/list-suites.sh rulefiles)
  promtool . check rules "${rf[@]}"; grade "promtool check rules ${#rf[@]} files" $?
  echo "== promtool test rules (each file from its own folder, as rule_files paths are relative)"
  while IFS= read -r f; do
    promtool "$(dirname "$f")" test rules "$(basename "$f")"; rc=$?
    grade "promtool test rules $f" "$rc"
  done < <(ci/list-suites.sh rules)
  echo "== promtool check config --syntax-only (rule_files point at host paths)"
  promtool alerts check config --syntax-only prometheus.yml; grade "promtool check config alerts/prometheus.yml" $?
  echo "== amtool check-config ($AM_IMAGE)"
  "$DOCKER" run --rm --network none --entrypoint amtool -v "$PWD/alerts:/w:ro" "$AM_IMAGE" check-config /w/alertmanager.yml
  grade "amtool check-config alerts/alertmanager.yml" $?
}

offline() {   # CMD... in a netns with only lo, as the calling user (sudo resets env: pass what the suites need)
  sudo unshare -n -- sh -c 'ip link set lo up && u="$1" g="$2" h="$3" p="$4" t="$5" && shift 5 &&
    exec setpriv --reuid="$u" --regid="$g" --init-groups env HOME="$h" PATH="$p" TMPDIR="$t" PYTHONDONTWRITEBYTECODE=1 "$@"' \
    sh "$(id -u)" "$(id -g)" "$HOME" "$PATH" "$TMPDIR" "$@"
}

py() {   # ARGS... -> python3 ARGS, offline unless CI_OFFLINE=0
  if [ "${CI_OFFLINE:-1}" = 0 ]; then PYTHONDONTWRITEBYTECODE=1 python3 "$@"; else offline "$(command -v python3)" "$@"; fi
}

run_pytest() {   # per folder: script-style files (ci/script-suites.tsv) as python3 -u FILE, the rest with pytest
  local d f bt rc ign left
  [ $# -gt 0 ] || mapfile -t dirs < <(ci/list-suites.sh pytest)
  [ $# -gt 0 ] && dirs=("$@")
  mapfile -t scripts < <(ci/list-suites.sh scripts)
  # Suites write stub binaries into their temp dirs and execute them; hardened hosts mount /tmp noexec (this
  # repo's own hosts do), which turns every stub into "Permission denied". So base temp and TMPDIR live under an
  # exec-capable directory: CI_TMPDIR, default ~/.cache.
  mkdir -p "${CI_TMPDIR:-$HOME/.cache}" || return
  bt="$(mktemp -d "${CI_TMPDIR:-$HOME/.cache}/pft-ci.XXXXXX")" || return
  mkdir -p "$bt/tmp"; export TMPDIR="$bt/tmp"
  for d in "${dirs[@]}"; do
    ign=()
    for f in "${scripts[@]}"; do
      case "$f" in "$d"/*) ;; *) continue ;; esac
      echo "== script suite $f"
      py -u "$f"; grade "script $f" $?
      ign+=(--ignore="$f")
    done
    left="$(git ls-files -- "$d" | grep -E '(^|/)(test_[^/]*|[^/]*_test)\.py$' | grep -cvxF -f <(printf '%s\n' "${scripts[@]}" '//none//'))"
    [ "$left" -gt 0 ] || continue
    echo "== pytest $d"
    py -m pytest -q -p no:cacheprovider --basetemp "$bt/$d" "${ign[@]}" "$d"; rc=$?
    grade "pytest $d" "$rc"
  done
  rm -rf "$bt"
}

run_uninst() {   # offline, stdlib only: every host installer's uninstall/rollback leaves nothing unexplained
  echo "== uninstcheck (python3 -I uninstcheck/check_uninst.py --quiet)"
  python3 -I uninstcheck/check_uninst.py --quiet
  grade "uninstcheck open=0" "$?"
}

case "${1:-}" in
  shell) run_shell ;;
  uninst) run_uninst ;;
  rules) run_rules ;;
  pytest) shift; run_pytest "$@" ;;
  all) run_shell; run_rules; run_uninst; run_pytest ;;
  *) echo "usage: ci/run-local.sh shell|rules|uninst|pytest [DIR...]|all" >&2; exit 2 ;;
esac
echo "RESULT: fails=$fails checks=$checks"
[ "$fails" -eq 0 ]
