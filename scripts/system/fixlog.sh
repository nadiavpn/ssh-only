#!/usr/bin/env bash
# ========================================================
# Project: SSH-Only VPN Script by risqinf
# Description: Log maintenance (cap sizes; keep recent data for monitors)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/risqinf/ssh-only
# ========================================================
: > /var/log/messages       2>/dev/null
: > /var/log/syslog         2>/dev/null

if [[ -f /var/log/secure ]]; then
    tail -n 2000 /var/log/secure > /var/log/secure.tmp 2>/dev/null && \
        cat /var/log/secure.tmp > /var/log/secure && rm -f /var/log/secure.tmp
fi

if [[ -f /var/log/ssh-ws.log ]]; then
    tail -n 5000 /var/log/ssh-ws.log > /var/log/ssh-ws.log.tmp 2>/dev/null && \
        cat /var/log/ssh-ws.log.tmp > /var/log/ssh-ws.log && rm -f /var/log/ssh-ws.log.tmp
fi
