#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Timezone Changer
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
clear
ui_header "CHANGE TIMEZONE"

current_tz=$(timedatectl | grep "Time zone" | awk '{print $3}')
echo "Current Timezone: $current_tz"
echo ""
echo "Example Timezones: Asia/Jakarta, Asia/Kuala_Lumpur, UTC"
read -rp "Enter New Timezone: " new_tz

if [[ -z "$new_tz" ]]; then
    echo "Timezone cannot be empty."
    exit 1
fi

if timedatectl set-timezone "$new_tz" 2>/dev/null; then
    echo "------------------------------------------------------------"
    echo -e "\e[32mTimezone successfully changed to: $new_tz\e[0m"
    echo "Current System Time: $(date)"

    systemctl daemon-reload 2>/dev/null
    systemctl restart autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer 2>/dev/null
    # Xray reads the zone once, at start, and stamps its access log with it
    # (Xray Limit IP compares those stamps). A unit without TZ=UTC (made
    # before xray-setup set it) needs a restart to follow the change; its
    # customers reconnect within seconds.
    xpid=$(systemctl show -p MainPID --value xray 2>/dev/null)
    if [[ "$xpid" =~ ^[1-9][0-9]*$ ]] && ! tr '\0' '\n' <"/proc/${xpid}/environ" 2>/dev/null | grep -q '^TZ='; then
        systemctl restart xray 2>/dev/null && echo "Xray restarted to use the new time zone."
    fi
else
    echo -e "\e[31mFailed to set timezone. Please check the spelling (e.g., Asia/Jakarta).\e[0m"
fi

echo "------------------------------------------------------------"
read -n 1 -s -r -p "Press any key to return to menu..."
menu
