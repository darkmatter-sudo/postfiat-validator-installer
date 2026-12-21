# shellcheck shell=bash
# journalcap_archive.sh - the hourly security archive and its restore. Sourced by pft-journalcap.sh.
#
# archive: for each source (local = this host's system journal, peer = the peer's journal received by pft-logship
# in PEER_SYS_DIR), export the security subset - kernel audit records, kernel messages, sshd, sudo, su,
# systemd-logind - from the saved cursor up to the start of the current hour (`journalctl --cursor-file`, so no entry
# is exported twice or skipped), compress it with zstd and store it as ARCHIVE_DIR/<source>/<hour>Z.export.zst
# (the name is the end of the exported range). A source without a cursor yet is seeded with every security entry
# still in its journal (apply runs this once BEFORE it vacuums the system journal to the new cap, so nothing that
# journald held is lost). An empty range still writes a (small) part, so "newest part" proves the timer runs. Then parts older than KEEP_DAYS_<source> are removed, then the oldest until the source is <= its CAP.
# SHA256SUMS in each source folder lists every part (rewritten after each run).
# restore PART... --to DIR: rebuilds a journal file from parts (`systemd-journal-remote -`), read it with
# `journalctl --file DIR/restored.journal`.

SEC_MATCH=(_TRANSPORT=audit _TRANSPORT=kernel + SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sudo SYSLOG_IDENTIFIER=su
  SYSLOG_IDENTIFIER=systemd-logind)

to_bytes() { # SIZE (K/M/G/T, 1024-based) -> bytes
  local n="${1%[KMGT]}" u="${1##*[0-9]}"
  case "$u" in K) echo $((n << 10)) ;; M) echo $((n << 20)) ;; G) echo $((n << 30)) ;; T) echo $((n << 40)) ;; *) echo "$n" ;; esac
}

archive_source() { # NAME KEEP_DAYS CAP JOURNALCTL_SOURCE_ARGS... ; rc 0 ok, 1 export/compress failed
  local name="$1" keep="$2" cap="$3"; shift 3
  local d="$R$ARCHIVE_DIR/$name" cur end part tmp prc n
  mkdir -p "$d" || return 1
  cur="$d/.cursor"
  end="$(( $(now_s) / 3600 * 3600 ))"
  part="$d/$(date -u -d "@$end" +%Y%m%dT%H%M%SZ).export.zst"
  if [ -f "$part" ]; then echo "= $name: part for $(date -u -d "@$end" +%FT%TZ) exists"
  else
    tmp="$part.tmp"
    [ -s "$cur" ] || echo "+ $name: no cursor yet: seeding with every security entry still in the journal"
    "$JOURNALCTL" --no-pager --quiet "$@" --until="@$end" --cursor-file="$cur" -o export \
      "${SEC_MATCH[@]}" | "$ZSTD" -q -10 -T1 > "$tmp"
    prc=("${PIPESTATUS[@]}")
    # an empty range exits 0 too (and still stores the cursor of its seek position, so the next range is contiguous)
    if [ "${prc[0]}" -ne 0 ] || [ "${prc[1]}" -ne 0 ] || ! "$ZSTD" -q -t "$tmp" 2>/dev/null; then
      rm -f "$tmp"; echo "FAIL $name: export rc=${prc[0]} zstd rc=${prc[1]}"; return 1
    fi
    chmod 600 "$tmp" && mv -f "$tmp" "$part"
    echo "+ $name: $(basename "$part") $(stat -c %s "$part") bytes"
  fi
  # retention: age first, then size
  n=0
  while read -r p; do
    [ -n "$p" ] || continue
    rm -f "$p"; n=$((n + 1))
  done < <(find "$d" -maxdepth 1 -name '*.export.zst' -mmin +"$(( ${keep%.*} * 1440 ))" -printf '%p\n' | sort)
  local limit total
  limit="$(to_bytes "$cap")"
  while :; do
    total="$(find "$d" -maxdepth 1 -name '*.export.zst' -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }')"
    [ "$total" -le "$limit" ] && break
    p="$(find "$d" -maxdepth 1 -name '*.export.zst' -printf '%f\n' | sort | head -n 1)"
    if [ -z "$p" ] || [ "$d/$p" = "$part" ]; then break; fi
    rm -f "${d:?}/$p"; n=$((n + 1))
  done
  [ "$n" -gt 0 ] && echo "- $name: pruned $n part(s) (keep $keep d, cap $cap)"
  (cd "$d" && find . -maxdepth 1 -name '*.export.zst' -printf '%f\n' | sort | xargs -r sha256sum > SHA256SUMS.tmp \
    && mv -f SHA256SUMS.tmp SHA256SUMS)
  return 0
}

do_archive() {
  local rc=0
  [ -n "$ZSTD" ] || { echo "pft-journalcap: missing tool zstd" >&2; return 2; }
  echo "pft-journalcap archive - $(date -u +%FT%TZ)"
  archive_source local "$KEEP_DAYS_LOCAL" "$ARCHIVE_CAP_LOCAL" --directory="$R$JOURNAL_ROOT/$(cat "$R/etc/machine-id")" || rc=1
  if [ -d "$R$PEER_SYS_DIR" ]; then
    archive_source peer "$KEEP_DAYS_PEER" "$ARCHIVE_CAP_PEER" --directory="$R$PEER_SYS_DIR" || rc=1
  else echo "= peer: no received journal in $PEER_SYS_DIR (pft-logship receiver not applied)"; fi
  return $rc
}

do_restore() { # PART... --to DIR
  local to="" parts=() p
  while [ $# -gt 0 ]; do
    case "$1" in
      --to) to="${2:-}"; shift ;;
      *) parts+=("$1") ;;
    esac
    shift
  done
  if [ -z "$to" ] || [ "${#parts[@]}" -eq 0 ]; then echo "usage: pft-journalcap restore PART... --to DIR" >&2; return 2; fi
  [ -e "$to/restored.journal" ] && { echo "pft-journalcap: $to/restored.journal exists" >&2; return 2; }
  mkdir -p "$to" || return 2
  for p in "${parts[@]}"; do "$ZSTD" -q -dc -- "$p" || return 1; done \
    | "$JREMOTE" --split-mode=none --output="$to/restored.journal" - || return 1
  echo "restored ${#parts[@]} part(s) -> $to/restored.journal ($("$JOURNALCTL" --file="$to/restored.journal" -q --no-pager -o json | wc -l) entries)"
}
