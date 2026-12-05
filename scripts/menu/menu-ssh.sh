#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SSH / OpenVPN management submenu
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

menu_ssh() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
    clear
    ui_header "SSH • UDP • SLOWDNS PANEL"
    echo -e " ${WHITE}One account works on: SSH, WS/TLS, SlowDNS,${NC}"
    echo -e " ${WHITE}UDP ZiVPN (same password) and OpenVPN.${NC}"
    ui_rule
    ui_opt 1 "Create Account"
    ui_opt 2 "Trial Account"
    ui_opt 3 "Delete Account"
    ui_opt 4 "Renew Account"
    ui_opt 5 "List Accounts"
    ui_opt 6 "Check Config / Details"
    ui_opt 7 "Recovery Account"
    ui_opt 8 "Check Login (live)"
    ui_opt 9 "Change Dropbear Version"
    ui_rule
    ui_opt 0 "Back to Main Menu"
    ui_foot
    # No input (stdin closed): leave instead of looping back here.
    if ! read -rp " Select option : " opt; then
        clear ; menu ; exit 0
    fi
    case "$opt" in
        1) add-ssh ;;
        2) trial-ssh ;;
        3) delete-ssh ;;
        4) renew-ssh ;;
        5) list-ssh ;;
        6) config-ssh ;;
        7) recovery-ssh ;;
        8) cek-ssh ;;
        9) menu-dropbear ;;
        0|x|X) menu ;;
        *) err "Invalid option."; sleep 1; menu_ssh ;;
    esac
}

menu_ssh
