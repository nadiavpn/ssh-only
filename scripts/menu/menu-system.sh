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
    # Grouped so seventeen items stay readable: only the numbering is fixed
    # (scripts refer to it), the order inside a group is what matters.
    ui_label "SERVER"
    ui_opt 1  "Change Domain / Renew SSL"
    ui_opt 2  "Change DNS"
    ui_opt 5  "Change Timezone"
    ui_opt 8  "Telegram Setup"
    ui_rule
    ui_label "SERVICES"
    ui_opt 4  "Dropbear Version"
    ui_opt 9  "SlowDNS (SSH over DNS)"
    ui_opt 12 "UDP Custom (ziVPN)"
    ui_opt 13 "Banner SSH"
    ui_opt 15 "Mesin WS (cek / uji / perbaiki)"
    ui_rule
    ui_label "MAINTENANCE"
    ui_opt 3  "Speedtest"
    ui_opt 10 "Cache / Log Cleaner"
    ui_opt 11 "Update Script"
    ui_rule
    ui_label "CHECK & RECOVERY"
    ui_opt 6  "Service Status"
    ui_opt 7  "Diagnosa Koneksi"
    ui_opt 16 "Security Hardening (fail2ban / root / squid)"
    ui_opt 18 "Anti-Abuse / Auto Ban IP"
    ui_opt 14 "Reinstall Script"
    ui_opt 17 "Uninstall Script"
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
        3) clear ; echo -e "YES" | speedtest ; ui_back ; menu_system ;;
        4) clear ; menu-dropbear ;;
        5) clear ; change-timezone ;;
        6) clear ; status ;;
        7) clear ; diag ;;
        8) clear ; set-telegram ;;
        9) clear ; menu-slowdns ;;
        10) clear ; clean ;;
        11) clear ; menu-update ;;
        12) clear ; menu-udpcustom ;;
        13) clear ; menu-banner ;;
        14) clear ; menu-reinstall ;;
        15) clear ; menu-wildhttp ;;
        16) clear ; menu-hardening ;;
        17) clear ; uninstall ;;
        18) clear ; menu-ipban ;;
        0|x|X) clear ; menu ;;
        *) err "Invalid option."; sleep 1; menu_system ;;
    esac
}

menu_system
