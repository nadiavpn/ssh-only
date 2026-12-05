#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Backup & Restore submenu
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

menu_backup() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
    clear
    ui_header "BACKUP & RESTORE"
    ui_opt 1 "Backup now (encrypted -> Telegram)"
    ui_opt 2 "Restore from backup"
    ui_rule
    ui_opt 0 "Back to Main Menu"
    ui_foot
    # No input (stdin closed): leave instead of looping back here.
    if ! read -rp " Select option : " opt; then
        clear ; menu ; exit 0
    fi
    case "$opt" in
        1) clear ; backup ; ui_back ; menu_backup ;;
        2) clear ; restore ; ui_back ; menu_backup ;;
        0|x|X) clear ; menu ;;
        *) err "Invalid option."; sleep 1; menu_backup ;;
    esac
}

menu_backup
