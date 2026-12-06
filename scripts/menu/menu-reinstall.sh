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

repo_latest_commit() {
  timeout 20 git ls-remote "https://github.com/${UREPO_OWNER}/${UREPO_NAME}.git" "refs/heads/${UREPO_BRANCH}" 2>/dev/null \
    | awk '{print $1}' | head -1
}

# True when every management script in the package is what is installed in
# /usr/local/sbin now. The installer only copies the scripts when its menu
# prompt is answered with "overwrite"; after "skip" the old ones stay, and
# .commit must not claim the package's revision.
pkg_is_deployed() {
  local dir="$1" f name
  for f in "$dir"/scripts/lib/*.sh; do
    cmp -s "$f" "/usr/local/sbin/lib/$(basename "$f")" || return 1
  done
  while IFS= read -r f; do
    name=$(basename "$f" .sh)
    cmp -s "$f" "/usr/local/sbin/$name" || return 1
  done < <(find "$dir/scripts" -type f -name '*.sh' ! -path '*/lib/*' ! -name menu.sh)
  cmp -s "$dir/scripts/menu/menu.sh" /usr/local/sbin/menu
}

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
  warn "The installer RESTARTS services (Dropbear, HAProxy, the WS engine, nginx,"
  warn "OpenVPN, SlowDNS, UDP Custom...): EVERY connected customer is disconnected,"
  warn "and HAProxy may stop for a while if a certificate is requested."
  ui_rule
  read -rp " Continue? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { info "Cancelled."; sleep 1; return 0; }

  local tmp sha url="$UTARBALL"; tmp=$(mktemp -d)
  # Download the exact commit, so it is known what was installed.
  sha=$(repo_latest_commit)
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && url="https://github.com/${UREPO_OWNER}/${UREPO_NAME}/archive/${sha}.tar.gz" || sha=""
  info "Downloading the latest package from GitHub${sha:+ (${sha:0:12})}..."
  if ! (wget -qO "$tmp/repo.tar.gz" "$url" 2>/dev/null || \
        curl -fsSL "$url" -o "$tmp/repo.tar.gz" 2>/dev/null); then
    err "Download failed. Check the server's internet connection."
    rm -rf "$tmp"; ui_back; return 1
  fi

  tar -xzf "$tmp/repo.tar.gz" -C "$tmp" >/dev/null 2>&1
  local dir; dir=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -1)

  if [[ ! -f "$dir/install.sh" ]]; then
    err "install.sh not found in the downloaded package."
    rm -rf "$tmp"; ui_back; return 1
  fi

  chmod +x "$dir/install.sh"
  ok "Package ready. Starting the installer now..."
  info "Answer the prompts (domain, then 1=skip or 2=overwrite)."
  sleep 3

  # A dropped SSH connection sends SIGHUP and killed the installer half way
  # (services stopped, configs half written). It now ignores SIGHUP and goes
  # on to the end; a copy of its output stays in a log to read afterwards.
  if [[ -z "${TMUX:-}" && -z "${STY:-}" ]]; then
    info "If the connection drops, the install still finishes: /var/log/ssh-only-reinstall.log"
  fi
  # Run in a subshell so a failure inside the installer cannot kill this menu.
  local rc=0 log=/var/log/ssh-only-reinstall.log
  : >"$log"; chmod 600 "$log"
  ( cd "$dir" && trap '' HUP && ./install.sh > >(tee --output-error=warn -a "$log") 2>&1 ) || rc=$?

  # .commit names the revision whose scripts are installed. Write it only
  # when that is certain: the installer succeeded, the commit is known, and
  # the scripts it carries are the ones now in /usr/local/sbin.
  if (( rc == 0 )) && [[ -n "$sha" ]] && pkg_is_deployed "$dir"; then
    echo "$sha" > /etc/ssh-only/.commit
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] reinstalled ${sha}" >> /etc/ssh-only/.update.log 2>/dev/null
    ok "Reinstall finished (${sha:0:12})."
  elif (( rc != 0 )); then
    err "The installer exited with code ${rc}; /etc/ssh-only/.commit was left unchanged."
  else
    ok "Reinstall finished."
    warn "The installed scripts are not this package's (scripts prompt skipped, or"
    warn "the commit is unknown); /etc/ssh-only/.commit was left unchanged."
  fi
  rm -rf "$tmp"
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
    2) show_info ; menu_reinstall ;;
    0|x|X) clear ; menu-system ; exit 0 ;;
    *) err "Invalid option."; sleep 1; menu_reinstall ;;
  esac
}

menu_reinstall
