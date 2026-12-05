#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Re-run the full installer (reinstall) from GitHub
# License: Apache License 2.0 (see LICENSE file)
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
require_root

UREPO_OWNER="nadiavpn"
UREPO_NAME="ssh-only"
UREPO_BRANCH="main"
UTARBALL="https://github.com/${UREPO_OWNER}/${UREPO_NAME}/archive/refs/heads/${UREPO_BRANCH}.tar.gz"

reinstall_run() {
  clear
  ui_header "REINSTALL SCRIPT"
  warn "This re-runs the FULL installer. The following will be configured again:"
  echo -e "   packages, SSH ports, Dropbear, Nginx, HAProxy (SNI), certificates,"
  echo -e "   SlowDNS, BadVPN UDPGW, OpenVPN, notifications and timers."
  ui_rule
  echo -e " ${WHITE}Your accounts, database, keys and certificates are NOT deleted.${NC}"
  echo -e " ${YELLOW}Service files will be rewritten, so pick the right answers at the prompts.${NC}"
  ui_rule
  read -rp " Continue? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { info "Cancelled."; sleep 1; return 0; }

  local tmp; tmp=$(mktemp -d)
  info "Downloading the latest package from GitHub..."
  if ! (wget -qO "$tmp/repo.tar.gz" "$UTARBALL" 2>/dev/null || \
        curl -fsSL "$UTARBALL" -o "$tmp/repo.tar.gz" 2>/dev/null); then
    err "Download failed. Check the server's internet connection."
    rm -rf "$tmp"; ui_back; return 1
  fi

  tar -xzf "$tmp/repo.tar.gz" -C "$tmp" >/dev/null 2>&1
  local dir="$tmp/${UREPO_NAME}-${UREPO_BRANCH}"
  [[ -d "$dir" ]] || dir=$(find "$tmp" -maxdepth 1 -type d ! -path "$tmp" | head -1)

  if [[ ! -f "$dir/install.sh" ]]; then
    err "install.sh not found in the downloaded package."
    rm -rf "$tmp"; ui_back; return 1
  fi

  chmod +x "$dir/install.sh"
  ok "Package ready. Starting the installer now..."
  info "Answer the prompts (domain, then 1=skip or 2=overwrite)."
  sleep 3

  # Run in a subshell so a failure inside the installer cannot kill this menu.
  ( cd "$dir" && ./install.sh )

  rm -rf "$tmp"
  ok "Reinstall finished."
  info "Open the panel again with: menu"
  ui_back
}

show_info() {
  clear
  ui_header "REINSTALL - INFO"
  ui_kv "Source"   "${UREPO_OWNER}/${UREPO_NAME} (${UREPO_BRANCH})" "$CYAN"
  ui_rule
  ui_label "YANG DIKONFIGURASI ULANG"
  echo -e "  - paket dasar, port SSH, Dropbear, Nginx, HAProxy (SNI)"
  echo -e "  - sertifikat TLS (perbarui kalau domain sudah berubah)"
  echo -e "  - SlowDNS, BadVPN UDPGW, OpenVPN, Telegram, semua timer"
  ui_rule
  ui_label "YANG TIDAK DIHAPUS"
  echo -e "  - akun SSH, database /etc/ssh-only/ssh.db"
  echo -e "  - kunci SlowDNS (/etc/slowdns/server.key)"
  echo -e "  - password backup (/etc/ssh-only/backup.pass)"
  ui_rule
  echo -e " ${WHITE}Kalau hanya mau memperbarui skrip (bukan rekonfigurasi penuh),${NC}"
  echo -e " ${WHITE}pakai System -> 11 (Update Script) saja.${NC}"
  ui_foot
  ui_back
}

menu_reinstall() {
  clear
  ui_header "REINSTALL PANEL"
  ui_opt 1 "Reinstall everything (re-run installer from GitHub)"
  ui_opt 2 "Info: apa yang dikonfigurasi ulang"
  ui_rule
  ui_opt 0 "Back to System Menu"
  ui_foot
  read -rp " Select option : " opt
  # No input (stdin closed): leave instead of looping in place.
  if [[ -z "${opt:-}" && ! -t 0 ]]; then clear ; menu ; exit 0; fi
  case "$opt" in
    1) reinstall_run ;;
    2) show_info ;;
    0|x|X) clear ; menu-system ;;
    *) err "Invalid option."; sleep 1; menu_reinstall ;;
  esac
}

menu_reinstall
