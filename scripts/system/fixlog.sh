#!/usr/bin/env bash
# ========================================================
# Project: SSH-Only VPN Script by risqinf
# Description: Log maintenance (cap sizes; keep recent data for monitors)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/risqinf/ssh-only
# ========================================================
: > /var/log/messages       2>/dev/null
: > /var/log/syslog         2>/dev/null

SECLOG=""
[[ -f /var/log/auth.log ]] && SECLOG=/var/log/auth.log
[[ -f /var/log/secure ]] && sec2=/var/log/secure

trim() {
    local f="$1" n="$2"
    [[ -f "$f" ]] || return 0
    tail -n "$n" "$f" > "$f.tmp" 2>/dev/null && cat "$f.tmp" > "$f" && rm -f "$f.tmp"
}

[[ -n "$SECLOG" ]] && trim "$SECLOG" 2000
[[ -n "${sec2:-}" ]] && trim "$sec2" 2000
trim /var/log/ssh-ws.log 5000
