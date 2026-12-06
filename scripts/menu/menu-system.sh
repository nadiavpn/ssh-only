#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: System & maintenance submenu
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

menu_system() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
    clear
    ui_header "SYSTEM PANEL"
    # Grouped, and numbered in the order shown.
    ui_label "SERVER"
    ui_opt 1  "Change Domain / Renew SSL"
    ui_opt 2  "Change DNS"
    ui_opt 3  "Change Timezone"
    ui_opt 4  "Telegram Setup"
    ui_rule
    ui_label "SERVICES"
    ui_opt 5  "Dropbear Version"
    ui_opt 6  "SlowDNS (SSH over DNS)"
    ui_opt 7  "UDP Custom (ziVPN)"
    ui_opt 8  "Banner SSH"
    ui_opt 9  "Mesin WS (cek / uji / perbaiki)"
    ui_rule
    ui_label "MAINTENANCE"
    ui_opt 10 "Speedtest"
    ui_opt 11 "Cache / Log Cleaner"
    ui_opt 12 "Update Script"
    ui_rule
    ui_label "CHECK & RECOVERY"
    ui_opt 13 "Service Status"
    ui_opt 14 "Diagnosa Koneksi"
    ui_opt 15 "Security Hardening (fail2ban / root / squid)"
    ui_opt 16 "Anti-Abuse / Auto Ban IP"
    ui_opt 17 "Reinstall Script"
    ui_opt 18 "Uninstall Script"
    ui_rule
    ui_opt 0 "Back to Main Menu"
    ui_foot
    # No input (stdin closed): leave instead of looping back here.
    if ! read -rp " Select option : " opt; then
        clear ; menu ; exit 0
    fi
    case "$opt" in
        1) clear ; menu-host ;;
        2) clear ; change-dns ;;
        3) clear ; change-timezone ;;
        4) clear ; set-telegram ;;
        5) clear ; menu-dropbear ;;
        6) clear ; menu-slowdns ;;
        7) clear ; menu-udpcustom ;;
        8) clear ; menu-banner ;;
        9) clear ; menu-wildhttp ;;
        10) clear ; echo -e "YES" | speedtest ; ui_back ; menu_system ;;
        11) clear ; clean ;;
        12) clear ; menu-update ;;
        13) clear ; status ;;
        14) clear ; diag ;;
        15) clear ; menu-hardening ;;
        16) clear ; menu-ipban ;;
        17) clear ; menu-reinstall ;;
        18) clear ; uninstall ;;
        0|x|X) clear ; menu ;;
        *) err "Invalid option."; sleep 1; menu_system ;;
    esac
}

menu_system
