#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Log maintenance, every hour: no log may fill the disk
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: fixlog              trim every log over its cap (fixlog.timer, hourly)
#        fixlog --install    write the hourly timer, the journal's caps and the
#                            quiet settings of the per-minute jobs (installer,
#                            menu-update); safe to run again
#
# A log bigger than LOG_MAX_MB keeps its last LOG_KEEP_LINES lines, in place:
# every writer here appends (O_APPEND), so the file does not grow back to its
# old size, and its owner and mode stay. The logs other scripts read keep
# enough: auth.log (limit-ip-ssh, ssh-ws) and Xray's access log
# (limit-ip-xray reads its last 2 minutes). Rotated logs older than
# ROTATED_KEEP_DAYS days are deleted.
#
# The journal is capped by journald itself (JOURNAL_MAX, JOURNAL_DAYS),
# whatever writes to it. The per-minute jobs (autoexpire, limit-ip-ssh) and
# the hourly backup keep only warnings and errors there: systemd's
# "Starting / Finished" lines for them were 4000 a day of nothing.
# Override the numbers in /etc/ssh-only/clean.conf.
# ========================================================
LOG_MAX_MB=10
LOG_KEEP_LINES=5000
ROTATED_KEEP_DAYS=7
JOURNAL_MAX=200M
JOURNAL_DAYS=7
[[ -f /etc/ssh-only/clean.conf ]] && . /etc/ssh-only/clean.conf

# The size cap, in place.
trim() {
  local f="$1" tmp
  [[ -f "$f" && ! -L "$f" ]] || return 0
  (( $(stat -c %s "$f" 2>/dev/null || echo 0) > LOG_MAX_MB * 1048576 )) || return 0
  tmp=$(mktemp "${f}.trim.XXXXXX") || return 0
  tail -n "$LOG_KEEP_LINES" "$f" >"$tmp" 2>/dev/null && cat "$tmp" >"$f"
  rm -f "$tmp"
}

run() {
  local f
  shopt -s nullglob
  for f in /var/log/{auth.log,secure,syslog,messages,kern.log,user.log,cron.log,daemon.log,debug} \
           /var/log/{haproxy.log,ssh-ws.log,badvpn-build.log} \
           /var/log/nginx/*.log /var/log/squid/*.log /var/log/xray/*.log /var/log/openvpn/*.log \
           /var/log/openvpn*.log; do
    trim "$f"
  done
  # Rotated copies (syslog.1, auth.log.2.gz, ...); the journal's own files
  # (*.journal) are journald's business.
  find /var/log -xdev -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.[0-9].log' -o -name '*.old' \) \
       -mtime +"$ROTATED_KEEP_DAYS" -delete 2>/dev/null
  return 0
}

# Writes FILE from stdin only when it differs; true when it changed.
put() {
  local f="$1" new
  new=$(cat)
  [[ -f "$f" && "$(cat "$f")" == "$new" ]] && return 1
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$new" >"$f"
  return 0
}

install_units() {
  local reload=0 u
  put /etc/systemd/system/fixlog.service <<'EOF' && reload=1
[Unit]
Description=Log maintenance (size caps)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fixlog
Nice=10
IOSchedulingClass=idle
EOF
  put /etc/systemd/system/fixlog.timer <<'EOF' && reload=1
[Unit]
Description=Run log maintenance hourly

[Timer]
OnCalendar=hourly
OnBootSec=10min
RandomizedDelaySec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  # Quiet per-minute jobs: their own output becomes a warning (so an error
  # still shows), systemd's info lines about them are dropped.
  for u in autoexpire limit-ip-ssh backup; do
    [[ -f "/etc/systemd/system/${u}.service" ]] || continue
    put "/etc/systemd/system/${u}.service.d/90-quiet.conf" <<'EOF' && reload=1
[Service]
# Keep warnings and errors only (see fixlog).
SyslogLevel=warning
LogLevelMax=notice
EOF
  done
  (( reload )) && systemctl daemon-reload
  systemctl enable --quiet fixlog.timer 2>/dev/null
  if (( reload )); then systemctl restart fixlog.timer; else systemctl start fixlog.timer; fi

  if put /etc/systemd/journald.conf.d/90-nadia.conf <<EOF
[Journal]
# Nadia VPN SSH Only (fixlog): the journal never takes more than this.
SystemMaxUse=${JOURNAL_MAX}
SystemKeepFree=1G
SystemMaxFileSize=32M
MaxRetentionSec=${JOURNAL_DAYS}day
RuntimeMaxUse=64M
EOF
  then
    # journald keeps every service's log stream across its restart.
    systemctl restart systemd-journald
  fi
  return 0
}

case "${1:-}" in
  --install) install_units; run ;;
  "")        run ;;
  *) echo "Usage: fixlog [--install]"; exit 1 ;;
esac
