#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Automatic cache & log cleaner (Debian 13)
#              Cleans apt cache, journal, tmp, logs, old backups.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

# Tunables (override via /etc/ssh-only/clean.conf)
LOG_KEEP_LINES=3000      # lines kept when a log is trimmed
LOG_TRIM_MB=20           # trim a log only if it is bigger than this
TMP_AGE_DAYS=2           # delete /tmp + /var/tmp entries older than this
JOURNAL_MAX_SIZE=200M    # journal disk cap
JOURNAL_MAX_TIME=7d      # journal age cap
BACKUP_KEEP_DAYS=7       # delete /root/backup-*.zip older than this

[[ -f /etc/ssh-only/clean.conf ]] && . /etc/ssh-only/clean.conf

human() {
  awk -v b="${1:-0}" 'BEGIN{
    if (b+0 >= 1073741824) printf "%.2f GB", b/1073741824;
    else if (b+0 >= 1048576) printf "%.2f MB", b/1048576;
    else if (b+0 >= 1024) printf "%.2f KB", b/1024;
    else printf "%d B", b+0 }'
}

disk_free_bytes() { df -k / 2>/dev/null | awk 'NR==2 {print $4 * 1024}'; }

log_size() { stat -c %s "$1" 2>/dev/null || echo 0; }

# --- individual cleaners ----------------------------------------------------
clean_apt() {
  info "Cleaning apt cache and unused packages..."
  apt-get clean >/dev/null 2>&1
  apt-get autoclean >/dev/null 2>&1
  apt-get autoremove -y --purge >/dev/null 2>&1
  rm -rf /var/lib/apt/lists/*.lz4 2>/dev/null
  ok "apt cache cleaned."
}

clean_journal() {
  if command -v journalctl >/dev/null 2>&1; then
    info "Vacuuming systemd journal (max ${JOURNAL_MAX_SIZE}, ${JOURNAL_MAX_TIME})..."
    journalctl --vacuum-size="$JOURNAL_MAX_SIZE" >/dev/null 2>&1
    journalctl --vacuum-time="$JOURNAL_MAX_TIME" >/dev/null 2>&1
    ok "journal vacuumed."
  fi
}

clean_tmp() {
  info "Removing /tmp and /var/tmp entries older than ${TMP_AGE_DAYS} days..."
  # Skip systemd-private-*: running services (OpenVPN, logind, rsyslog) keep
  # their private /tmp there, and systemd-tmpfiles leaves them alone too.
  local d
  # Old files only, then directories left empty: a directory's own time
  # does not change while files inside it are rewritten (tmux sockets, a
  # running program's work dir), so removing it whole by that time could
  # pull it from under a live program.
  # (-delete turns on -depth, which disables -prune: hence -path, whose *
  # also matches the "/" of everything inside systemd-private-*.)
  for d in /tmp /var/tmp; do
    find "$d" -mindepth 1 ! -path "${d}/systemd-private-*" \
      -type f -mtime +"${TMP_AGE_DAYS}" -delete 2>/dev/null
    find "$d" -mindepth 1 ! -path "${d}/systemd-private-*" \
      -type d -empty -mtime +"${TMP_AGE_DAYS}" -delete 2>/dev/null
  done
  # Our own work dirs (with plain copies of the database) that a killed
  # backup or restore left behind; a running one is never 6 hours old.
  find /root -maxdepth 1 -type d \( -name '.backup_work*' -o -name '.restore_work*' \) \
    -mmin +360 -exec rm -rf {} + 2>/dev/null
  ok "temporary files cleaned."
}

clean_logs() {
  info "Trimming oversized logs (keep ${LOG_KEEP_LINES} lines, threshold ${LOG_TRIM_MB} MB)..."
  local limit=$(( LOG_TRIM_MB * 1048576 ))
  for f in /var/log/auth.log /var/log/secure /var/log/syslog /var/log/messages \
           /var/log/ssh-ws.log /var/log/nginx/access.log /var/log/nginx/error.log \
           /var/log/haproxy.log; do
    [[ -f "$f" ]] || continue
    if (( $(log_size "$f") > limit )); then
      tail -n "$LOG_KEEP_LINES" "$f" > "$f.tmp" 2>/dev/null && cat "$f.tmp" > "$f" && rm -f "$f.tmp"
      ok "  trimmed $f"
    fi
  done
  # delete rotated archives older than 14 days
  find /var/log -type f \( -name '*.gz' -o -name '*.1' -o -name '*.[0-9]' \) -mtime +14 -delete 2>/dev/null
  ok "logs trimmed."
}

clean_backups() {
  info "Removing /root/backup-*.zip older than ${BACKUP_KEEP_DAYS} days..."
  local n
  n=$(find /root -maxdepth 1 -name 'backup-*.zip' -mtime +"${BACKUP_KEEP_DAYS}" -print -delete 2>/dev/null | wc -l)
  ok "removed ${n} old backup archive(s)."
}

clean_caches() {
  info "Dropping kernel page cache/dentries/inodes (safe, RAM only)..."
  sync
  echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
  echo 2 > /proc/sys/vm/drop_caches 2>/dev/null
  echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
  ok "page cache dropped."
}

# --- full pass --------------------------------------------------------------
clean_all() {
  local before after
  before=$(disk_free_bytes)
  ui_header "CACHE & LOG CLEANER"
  clean_apt
  clean_journal
  clean_tmp
  clean_logs
  clean_backups
  clean_caches
  after=$(disk_free_bytes)
  ui_rule
  ui_kv "Free before" "$(human "$before")"
  ui_kv "Free after"  "$(human "$after")"
  if (( after > before )); then
    ok "Reclaimed: $(human $((after - before)))"
  else
    info "No significant space reclaimed."
  fi
  ui_foot
}

# --- timer control ----------------------------------------------------------
timer_state() {
  if systemctl is-enabled clean.timer >/dev/null 2>&1; then echo "enabled"; else echo "disabled"; fi
}

timer_toggle() {
  case "$(timer_state)" in
    enabled) systemctl disable --now clean.timer >/dev/null 2>&1 && ok "Auto-clean disabled." ;;
    *)       systemctl enable --now clean.timer >/dev/null 2>&1 && ok "Auto-clean enabled (daily)." ;;
  esac
  sleep 1
}

menu_clean() {
  clear
  ui_header "CACHE / LOG CLEANER"
  ui_status "Auto-clean" "$([[ "$(timer_state)" == enabled ]] && echo "${GREEN}[ ON ]${NC}" || echo "${RED}[ OFF ]${NC}")"
  ui_kv "Disk free" "$(df -h / 2>/dev/null | awk 'NR==2 {print $4 " / " $2 " (" $5 " used)"}')"
  ui_rule
  ui_opt 1 "Full clean now (apt + journal + tmp + logs + backups + cache)"
  ui_opt 2 "apt cache only"
  ui_opt 3 "journal only"
  ui_opt 4 "logs only"
  ui_opt 5 "tmp only"
  ui_opt 6 "Toggle daily auto-clean timer"
  ui_rule
  ui_opt 0 "Back to System Menu"
  ui_foot
  read -rp " Select option : " opt
  case "$opt" in
    1) clear ; clean_all ; ui_back ; menu_clean ;;
    2) clear ; clean_apt ; ui_back ; menu_clean ;;
    3) clear ; clean_journal ; ui_back ; menu_clean ;;
    4) clear ; clean_logs ; ui_back ; menu_clean ;;
    5) clear ; clean_tmp ; ui_back ; menu_clean ;;
    6) timer_toggle ; menu_clean ;;
    0|x|X) clear ; menu-system ;;
    *) err "Invalid option."; sleep 1; menu_clean ;;
  esac
}

# Direct run (systemd timer calls with --auto; interactive run opens the menu)
if [[ "${1:-}" == "--auto" ]]; then
  require_root
  clean_apt
  clean_journal
  clean_tmp
  clean_logs
  clean_backups
  exit 0
fi

menu_clean
