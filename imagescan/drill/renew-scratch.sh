#!/usr/bin/env bash
# Scratch fixtures for the accept renewal live run (renew-live-run.sh); run as root on each host. Never writes the
# real accept file, textfile or pft-push spool; prints no advisory or image ID.
#   setup DIR DATE ok|newer   DIR/accept = /etc/pft-imagescan.accept with every line's date set to DATE (comments and
#                             other bytes kept), DIR/state, DIR/tf (copy of this host's textfile), DIR/push.sh
#                             (pft-push with a scratch spool), DIR/env (PFT_IS_CONF); "newer": DIR/up.json = the
#                             upstreamwatch report with every release digest_state set to "newer". Prints
#                             "sha256 <accept>" and "lines <n>".
#   compare DIR DATE          after a renew: backup == pre-renew copy? only date tokens changed? every line == DATE?
#                             modes, temp files. Prints KEY VALUE lines and "COMPARE ok" or "COMPARE FAIL".
#   records DIR               decision records grouped (dry_run, decision, n, all guards ok) + the last record's guards
#   series DIR                the pft_imagescan_accept_* lines of DIR/tf and the scratch spool lines (time dropped)
set -euo pipefail
ACC=/etc/pft-imagescan.accept
LINE='^[[:space:]]*[0-9a-f]{12,64}[[:space:]]+[^[:space:]]+[[:space:]]+'
cmd="${1:?}"; d="${2:?}"
case "$cmd" in
  setup)
    date="${3:?}"; mode="${4:?}"
    [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "bad date" >&2; exit 2; }
    h="$(sed -n 's/^HOST_LABEL=//p' /etc/pft-imagescan.env)"
    rm -rf "$d"; install -d -m 700 "$d" "$d/state" "$d/tf" "$d/push"
    cp "/var/lib/pft-exporter/textfile/pft_imagescan_$h.prom" "$d/tf/"
    sed -E "s/(${LINE})[0-9]{4}-[0-9]{2}-[0-9]{2}([[:space:]])/\\1${date}\\2/" "$ACC" > "$d/accept"; chmod 644 "$d/accept"
    printf '#!/bin/sh\nPFT_PUSH_STATE=%s/push exec /usr/local/bin/pft-push "$@"\n' "$d" > "$d/push.sh"; chmod 700 "$d/push.sh"
    up=/var/lib/pft-upstreamwatch/last-report.json
    if [ "$mode" = newer ]; then
      jq '.release |= (if type == "array" then map(.digest_state = "newer") else .digest_state = "newer" end)' "$up" > "$d/up.json"
      up="$d/up.json"
      echo "report copy digest_state: $(jq -r '[.release] | flatten | map(.digest_state) | unique | join(",")' "$up")"
    fi
    printf 'HOST_LABEL=%s\nACCEPT_FILE=%s/accept\nACCEPT_STATE_DIR=%s/state\nTEXTFILE_DIR=%s/tf\nDIGEST_PUSH=%s/push.sh\nUPSTREAM_REPORT=%s\n' \
      "$h" "$d" "$d" "$d" "$d" "$up" > "$d/env"
    echo "sha256 $(sha256sum < "$d/accept" | cut -c1-64)"
    echo "lines $(grep -cE "$LINE" "$d/accept")"
    echo "lines dated $date: $(grep -cE "${LINE}${date}[[:space:]]" "$d/accept")"
    ;;
  compare)
    date="${3:?}"
    mapfile -t bs < <(ls "$d/state/accept-backups/")
    [ "${#bs[@]}" = 1 ] || { echo "backups ${#bs[@]}"; echo "COMPARE FAIL"; exit 1; }
    b="$d/state/accept-backups/${bs[0]}"
    mask() { sed -E "s/(${LINE})[0-9]{4}-[0-9]{2}-[0-9]{2}([[:space:]])/\\1DATE\\2/" "$1" | sha256sum | cut -c1-64; }
    n="$(grep -cE "$LINE" "$d/accept")"; nd="$(grep -cE "${LINE}${date}[[:space:]]" "$d/accept")"
    ch="$(diff "$b" "$d/accept" | grep -c '^>' || true)"
    tmp="$(find "$d" -maxdepth 1 -name '.pft-imagescan.accept.*' | wc -l)"
    echo "backup_sha256 $(sha256sum < "$b" | cut -c1-64)"
    echo "masked_equal $([ "$(mask "$b")" = "$(mask "$d/accept")" ] && echo yes || echo no)"
    echo "comment_and_blank_lines_equal $([ "$(grep -vE "$LINE" "$b" | sha256sum)" = "$(grep -vE "$LINE" "$d/accept" | sha256sum)" ] && echo yes || echo no)"
    echo "accept_lines $n"; echo "lines_dated_$date $nd"; echo "changed_lines $ch"
    echo "modes $(stat -c '%a %U:%G' "$d/accept") / backup $(stat -c '%a %U:%G' "$b")"
    echo "temp_files $tmp"
    if [ "$(mask "$b")" = "$(mask "$d/accept")" ] && [ "$n" -gt 0 ] && [ "$n" = "$nd" ] && [ "$ch" = "$n" ] && [ "$tmp" = 0 ] \
       && [ "$(stat -c '%a %U:%G' "$d/accept")" = "644 root:root" ] && [ "$(stat -c '%a' "$b")" = 600 ]; then
      echo "COMPARE ok"
    else
      echo "COMPARE FAIL"
    fi
    ;;
  records)
    jq -sc 'group_by([.dry_run, .decision]) | map({dry_run: .[0].dry_run, decision: .[0].decision, n: length,
             all_guards_ok: (map(.guards | to_entries | all(.value.ok)) | all)}) | .[]' "$d/state/accept-decisions.jsonl"
    tail -1 "$d/state/accept-decisions.jsonl" | jq -c '{line, key, until, new_until, decision, guards: (.guards | map_values(.ok)), tag_current_why: .guards.tag_current.why}'
    ;;
  series)
    grep -hE '^pft_imagescan_accept_(lines|min_days_left|renew_renewed|renew_refused)\{' "$d"/tf/*.prom
    if [ -f "$d/push/spool.tsv" ]; then cut -f2- "$d/push/spool.tsv"; else echo "spool: none"; fi
    ;;
  *) echo "usage: renew-scratch.sh setup|compare|records|series DIR ..." >&2; exit 2 ;;
esac
