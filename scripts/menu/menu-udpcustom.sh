#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: UDP Custom (ziVPN) server manager
# License: Apache License 2.0 (see LICENSE file)
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
# zivpn_sync: SSH account passwords are ZiVPN passwords too (lib/account.sh).
[[ -f /usr/local/sbin/lib/account.sh ]] && . /usr/local/sbin/lib/account.sh

UC_BIN="/usr/local/bin/zivpn"
UC_DIR="/etc/zivpn"
UC_CONF="${UC_DIR}/config.json"
UC_CRT="${UC_DIR}/zivpn.crt"
UC_KEY="${UC_DIR}/zivpn.key"
UC_UNIT="/etc/systemd/system/zivpn.service"
UC_REPO="zahidbd2/udp-zivpn"
UC_VER="udp-zivpn_1.4.9"
UC_OBFS="zivpn"
# One free high port by default. NOT "1-65535": that range swallows udp/53 and
# udp/5300, so SlowDNS (installed by default too) can no longer bind.
UC_PORT_DEFAULT="36712"
# No fixed default password: "zi" is the public default of the ziVPN app, so
# anyone could use a server that kept it. A random one is generated instead.
uc_gen_pass() { tr -dc 'a-z0-9' </dev/urandom | head -c 10; }
# Kept to JSON-safe characters, since passwords are written into config.json.
# ZiVPN has no usernames: guessing any one entry in the list is enough to get
# in, so manual passwords need some length, like SSH passwords (6+).
uc_valid_pass() { [[ "$1" =~ ^[A-Za-z0-9._@-]{6,64}$ ]]; }

uc_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armhf)  echo "arm" ;;
    *) echo "" ;;
  esac
}

uc_installed() { [[ -x "$UC_BIN" && -f "$UC_CONF" ]]; }
uc_active()    { svc_active zivpn; }

uc_port() {
  local v=""
  if command -v jq >/dev/null 2>&1; then
    v=$(jq -r '.listen // empty' "$UC_CONF" 2>/dev/null)
  fi
  if [[ -z "$v" ]]; then
    v=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"\(:[^"]*\)".*/\1/p' "$UC_CONF" 2>/dev/null | head -1)
  fi
  echo "${v#:}"
}

uc_passwords() {
  command -v jq >/dev/null 2>&1 && jq -r '.auth.config // [] | join(",")' "$UC_CONF" 2>/dev/null && return
  grep -oE '"config"[[:space:]]*:[[:space:]]*\[[^]]*\]' "$UC_CONF" 2>/dev/null | tr -d '"[]' | cut -d: -f2-
}

uc_download() {
  local arch asset url tmp
  arch="$(uc_arch)"
  [[ -z "$arch" ]] && { err "Arsitektur tidak didukung: $(uname -m)"; return 1; }
  asset="udp-zivpn-linux-${arch}"
  url="https://github.com/${UC_REPO}/releases/download/${UC_VER}/${asset}"
  tmp="$(mktemp)"
  info "Mengunduh UDP Custom (${arch})..."
  if ! curl -fsSL "$url" -o "$tmp"; then
    err "Gagal mengunduh: $url"; rm -f "$tmp"; return 1
  fi
  if ! asset_ok "$tmp" "$asset"; then
    err "${asset}: unduhan tidak cocok dengan checksum yang dikenal; tidak dipasang."
    rm -f "$tmp"; return 1
  fi
  if [ "$(head -c 4 "$tmp" | od -An -c | tr -d ' \n')" != "177ELF" ]; then
    err "File terunduh bukan biner Linux."; rm -f "$tmp"; return 1
  fi
  install -m 0755 "$tmp" "$UC_BIN"
  rm -f "$tmp"
  ok "Biner zivpn terpasang di $UC_BIN."
}

uc_gencert() {
  [[ -f "$UC_CRT" && -f "$UC_KEY" ]] && return 0
  openssl req -new -newkey rsa:4096 -days 3650 -nodes -x509 \
    -subj "/C=ID/ST=Jakarta/L=Jakarta/O=nadia/OU=IT/CN=zivpn" \
    -keyout "$UC_KEY" -out "$UC_CRT" >/dev/null 2>&1
  chmod 600 "$UC_KEY"; chmod 644 "$UC_CRT"
}

# Write a fresh config: uc_write_conf LISTEN [PASSWORD...]. Built by jq, so
# no value is pasted into JSON text: SSH passwords may hold '"', '\' or ','.
# The temp file is created 0600 (customer passwords live here) and renamed.
# Every write of the config or of the manual password list runs under the
# account lock, like zivpn_sync (minute job, API) which rewrites the same
# file: otherwise one of two writes was lost (a new port silently reverted).
uc_write_conf() { acc_locked _uc_write_conf "$@"; }
_uc_write_conf() {
  local listen="$1" tmp; shift
  mkdir -p "$UC_DIR"; chmod 755 "$UC_DIR"
  tmp=$(mktemp "${UC_CONF}.XXXXXX") || return 1
  if jq -n --arg listen ":${listen}" --arg cert "$UC_CRT" --arg key "$UC_KEY" --arg obfs "$UC_OBFS" \
       '{listen: $listen, cert: $cert, key: $key, obfs: $obfs,
         auth: {mode: "passwords", config: $ARGS.positional}}' --args "$@" >"$tmp"; then
    chmod 600 "$tmp"; mv -f "$tmp" "$UC_CONF"
  else
    rm -f "$tmp"; return 1
  fi
}

# Change only "listen", leaving every other key (and the password list) as is.
uc_set_listen() { acc_locked _uc_set_listen "$@"; }
_uc_set_listen() {
  local tmp; tmp=$(mktemp "${UC_CONF}.XXXXXX") || return 1
  if jq --arg l ":$1" '.listen = $l' "$UC_CONF" >"$tmp" 2>/dev/null; then
    chmod 600 "$tmp"; mv -f "$tmp" "$UC_CONF"
  else
    rm -f "$tmp"; return 1
  fi
}

# UDP ports other services here own, which a ZiVPN range must leave alone.
# SlowDNS: 53 (bound) and 5300 (redirected to 53 by net-guard). OpenVPN UDP:
# whatever its server config says (25000 by default). Xray: its mKCP ports
# (7101-7103), read from its config.
uc_reserved_ports() {
  echo "53 SlowDNS"; echo "5300 SlowDNS"
  local f p
  jq -r '.inbounds[]? | select(.streamSettings.network? == "kcp") | "\(.port) Xray-KCP"' \
    /usr/local/etc/xray/config.json 2>/dev/null
  if [[ -f /etc/systemd/system/nadia-wg.service ]]; then
    p=$(grep -E '^PORT=[0-9]{1,5}$' /etc/ssh-only/wg.conf 2>/dev/null | tail -1 | cut -d= -f2)
    echo "${p:-51820} WireGuard"
  fi
  for f in /etc/openvpn/server/*.conf; do
    [[ -f "$f" ]] && grep -qE '^proto[[:space:]]+udp' "$f" || continue
    p=$(awk '$1=="port"{print $2; exit}' "$f")
    [[ "$p" =~ ^[0-9]+$ ]] && echo "$p OpenVPN-UDP"
  done
}

uc_write_unit() {
  cat > "$UC_UNIT" <<'EOF'
[Unit]
Description=UDP Custom (ziVPN) Server
After=network.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
WorkingDirectory=/etc/zivpn
ExecStart=/usr/local/bin/zivpn server -c /etc/zivpn/config.json
Restart=always
RestartSec=3
Environment=ZIVPN_LOG_LEVEL=info
LimitNOFILE=1048576
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

uc_sysctl() {
  cat >/etc/sysctl.d/99-udpcustom.conf <<'EOF'
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
  sysctl --system >/dev/null 2>&1
}

uc_install() {
  clear
  ui_header "INSTALL UDP CUSTOM (zivpn)"
  require_root
  mkdir -p "$UC_DIR"

  if [[ -x "$UC_BIN" && "${1:-}" != "force" ]]; then
    ok "Biner zivpn sudah ada."
  else
    uc_download || { ui_back; return 1; }
  fi

  uc_gencert
  # Repair keeps the operator's port and passwords. Only a missing config,
  # or one that still holds nothing but the public default "zi", gets a
  # fresh random password.
  local cur_pw; cur_pw="$(uc_passwords)"
  if [[ ! -f "$UC_CONF" || -z "$cur_pw" || "$cur_pw" == "zi" ]]; then
    local newpw; newpw="$(uc_gen_pass)"
    uc_write_conf "$(uc_port | grep -E '^[0-9]+(-[0-9]+)?$' || echo "$UC_PORT_DEFAULT")" "$newpw"
    # Keep it as a manual password, next to the SSH accounts' ones.
    # The redirect is inside the subshell, so the file is created under umask 077.
    acc_locked uc_extra_put "$( { grep -vx 'zi' "$ZIVPN_EXTRA" 2>/dev/null; echo "$newpw"; } )"
    ok "Password manual UDP Custom: ${newpw}"
  fi
  chmod 600 "$UC_CONF" 2>/dev/null
  # Add the password of every active SSH account.
  db_init >/dev/null 2>&1; zivpn_sync
  uc_write_unit
  uc_sysctl

  systemctl enable zivpn >/dev/null 2>&1
  systemctl restart zivpn >/dev/null 2>&1
  sleep 1
  if uc_active; then
    ok "UDP Custom aktif di udp/:$(uc_port)."
    warn "Port udp/53, 5300 (SlowDNS) dan udp/7101-7103 (Xray KCP) sudah dipakai layanan lain."
    info "Kalau bentrok, ubah rentang di menu -> 4 (Set port / range)."
    if ! systemctl is-enabled zivpn >/dev/null 2>&1; then
      warn "Service jalan tapi TIDAK enabled: tidak akan hidup setelah reboot."
    fi
  else
    err "Service gagal start. Log:"
    journalctl -u zivpn -n 15 --no-pager 2>/dev/null | sed 's/^/    /'
  fi
  ui_back
}

uc_set_port() {
  clear
  ui_header "SET PORT / RANGE UDP CUSTOM"
  if [[ ! -f "$UC_CONF" ]]; then
    warn "UDP Custom belum terpasang (opsi 1)."; ui_back; return
  fi
  ui_kv "Sekarang" "$(uc_port | sed 's/^$/belum diset/')"
  echo -e " ${WHITE}Contoh: 36712 atau 6000-19999${NC}"
  echo -e " ${YELLOW}Tidak boleh memakai udp/53, 5300 (SlowDNS) atau port UDP OpenVPN.${NC}"
  ui_rule
  read -rp " Port / range : " listen
  listen="${listen// /}"
  [[ -z "$listen" ]] && { warn "Dibatalkan."; sleep 1; return; }
  if [[ ! "$listen" =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]]; then
    err "Format salah. Contoh: 36712 atau 6000-19999."; sleep 2; return
  fi
  # Base 10 explicitly: "08000" is not octal.
  local lo=$((10#${listen%-*})) hi=$((10#${listen#*-})) p name
  if (( lo < 1 || hi > 65535 || lo > hi )); then
    err "Port harus 1-65535, dan awal rentang <= akhir."; sleep 2; return
  fi
  if (( lo == hi )); then listen="$lo"; else listen="${lo}-${hi}"; fi
  # A range over another service's port takes it away from that service.
  while read -r p name; do
    if (( lo <= p && p <= hi )); then
      err "Rentang ${listen} memakai udp/${p} (${name}). Pilih rentang lain."; sleep 2; return
    fi
  done < <(uc_reserved_ports)
  if uc_active; then
    warn "zivpn di-restart: pelanggan UDP Custom yang tersambung terputus sebentar."
    read -rp " Lanjut? (y/N): " c
    [[ "$c" =~ ^[Yy]$ ]] || { warn "Dibatalkan."; sleep 1; return; }
  fi
  # Keep the working config, to put back if zivpn does not start on the new port.
  local bak; bak=$(mktemp "${UC_CONF}.bak.XXXXXX") || return
  cp -p "$UC_CONF" "$bak"
  if ! uc_set_listen "$listen"; then
    rm -f "$bak"
    err "${UC_CONF} tidak bisa dibaca (JSON rusak?). Tidak ada yang diubah."; ui_back; return
  fi
  if uc_active; then
    systemctl restart zivpn >/dev/null 2>&1
    sleep 2
    if ! uc_active; then
      err "zivpn tidak mau jalan di :${listen}. Log:"
      journalctl -u zivpn -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
      acc_locked mv -f "$bak" "$UC_CONF"
      systemctl restart zivpn >/dev/null 2>&1
      sleep 2
      if uc_active; then warn "Port lama dipulihkan: :$(uc_port)."
      else err "zivpn masih mati: journalctl -u zivpn -n 20 --no-pager"; fi
      ui_back; return
    fi
  fi
  rm -f "$bak"
  ok "Port diset ke :${listen}"
  sleep 1
}

# The manual password list from $1 (one per line), written 0600 and renamed.
uc_extra_put() {
  local tmp; tmp=$(mktemp "${ZIVPN_EXTRA}.XXXXXX") || return 1
  printf '%s' "$1" | grep -v '^$' >"$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$ZIVPN_EXTRA"
}
uc_extra_list() { grep -v '^$' "$ZIVPN_EXTRA" 2>/dev/null | paste -sd, -; }
uc_ssh_count() { db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND status='active';" 2>/dev/null; }

# Password akun SSH aktif otomatis berlaku di ZiVPN (zivpn_sync). Menu ini
# hanya mengatur password TAMBAHAN di luar akun SSH.
uc_set_pass() {
  clear
  ui_header "PASSWORD MANUAL UDP CUSTOM"
  ui_kv "Akun SSH"  "$(uc_ssh_count) akun aktif (password SSH = password ZiVPN)"
  ui_kv "Manual"    "$(uc_extra_list | sed 's/^$/(kosong)/')"
  ui_rule
  echo -e " ${WHITE}Password tambahan di luar akun SSH. Pisah dengan koma.${NC}"
  echo -e " ${WHITE}6-64 huruf, angka dan . _ @ - saja. Ketik - untuk mengosongkan.${NC}"
  ui_rule
  read -rp " Password : " inp
  inp="${inp// /}"
  [[ -z "$inp" ]] && { warn "Dibatalkan."; sleep 1; return; }
  local pw=() x
  db_init >/dev/null 2>&1
  if [[ "$inp" != "-" ]]; then
    IFS=',' read -r -a pw <<< "$inp"
    for x in "${pw[@]}"; do
      uc_valid_pass "$x" || { err "Password tidak valid (6-64 karakter): ${x}"; sleep 2; return; }
      # Same as an SSH account's: deleting or expiring that account would
      # then leave its password working in ZiVPN.
      db_secret_in_use "$x" && { err "Password ${x} sudah dipakai akun SSH; pakai yang lain."; sleep 2; return; }
    done
  fi
  # The redirect is inside the subshell, so a new file is created under umask 077.
  acc_locked uc_extra_put "$( [[ ${#pw[@]} -gt 0 ]] && printf '%s\n' "${pw[@]}" )"
  db_init >/dev/null 2>&1
  if zivpn_sync; then ok "Password manual diperbarui (${#pw[@]} entri)."; else err "Gagal menulis ${UC_CONF}."; fi
  sleep 1
}

uc_show() {
  clear
  ui_header "INFO CLIENT UDP CUSTOM"
  if ! uc_installed; then
    warn "UDP Custom belum terpasang."
    ui_back; return
  fi
  # What the customer types: the public IPv4 (get_ip may be a private one
  # behind NAT).
  local ip; ip=$(get_public_ip); [[ -n "$ip" ]] || ip=$(get_ip)
  ui_kv "Host / IP"  "$ip"
  ui_kv "Port"       "$(uc_port) (udp)" "$CYAN"
  ui_kv "Obfs"       "$UC_OBFS" "$CYAN"
  # The list holds every customer's SSH password: show only the manual ones.
  ui_kv "Password"   "password akun SSH pelanggan" "$CYAN"
  ui_kv "Manual"     "$(uc_extra_list | sed 's/^$/(kosong)/')" "$CYAN"
  ui_rule
  echo -e " ${WHITE}Isikan di aplikasi (ziVPN Tunnel / SSH UDP):${NC}"
  echo -e "  ${GREEN}Host ${ip}   Port $(uc_port)   Obfs ${UC_OBFS}   Pass <password SSH>${NC}"
  ui_foot
  ui_back
}

uc_control() {
  while true; do
    clear
    ui_header "SERVICE UDP CUSTOM"
    local st; st=$(systemctl is-active zivpn 2>/dev/null || echo unknown)
    ui_kv "Status" "$st" "$([[ "$st" == active ]] && echo "$GREEN" || echo "$RED")"
    ui_kv "Port"   "$(uc_port | sed 's/^$/belum diset/')"
    ui_rule
    ui_opt 1 "Start"
    ui_opt 2 "Stop"
    ui_opt 3 "Restart"
    ui_opt 4 "Lihat log (40 baris)"
    ui_rule
    ui_opt 0 "Kembali"
    ui_foot
    read -rp " Select action : " a || return
    case "$a" in
      1) if systemctl start zivpn; then ok "Started."; else err "Failed."; fi; sleep 1 ;;
      2) if systemctl stop zivpn; then ok "Stopped."; else err "Failed."; fi; sleep 1 ;;
      3) if systemctl restart zivpn; then ok "Restarted."; else err "Failed."; fi; sleep 1 ;;
      4) clear; ui_header "LOG UDP CUSTOM"
         journalctl -u zivpn -n 40 --no-pager 2>/dev/null || warn "Tidak ada log."
         ui_back ;;
      0|x|X) return ;;
      *) err "Pilihan salah."; sleep 1 ;;
    esac
  done
}

uc_uninstall() {
  clear
  ui_header "UNINSTALL UDP CUSTOM"
  warn "Menghapus service, binari, config, dan sertifikat zivpn."
  read -rp " Lanjut? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { warn "Dibatalkan."; sleep 1; return; }
  systemctl stop zivpn 2>/dev/null
  systemctl disable zivpn 2>/dev/null
  rm -f "$UC_UNIT"
  systemctl daemon-reload
  rm -rf "$UC_DIR" "$UC_BIN"
  rm -f /etc/sysctl.d/99-udpcustom.conf
  ok "UDP Custom dihapus."
  sleep 1
}

menu_udpcustom() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
  clear
  ui_header "UDP CUSTOM (ziVPN) PANEL"
  if uc_installed; then
    ui_status "Service" "$(svc_badge zivpn)  ${CYAN}udp/$(uc_port)${NC}"
    ui_kv "Obfs"     "$UC_OBFS"
    ui_kv "Akun SSH" "$(uc_ssh_count) aktif (password SSH berlaku)"
    ui_kv "Manual"   "$(uc_extra_list | sed 's/^$/(kosong)/')"
  else
    ui_kv "Status" "Belum terpasang" "$RED"
  fi
  ui_rule
  ui_opt 1 "Install / Repair UDP Custom"
  ui_opt 2 "Info client (host, port, password)"
  ui_opt 3 "Service control (start/stop/log)"
  ui_opt 4 "Set port / range"
  ui_opt 5 "Password manual (selain akun SSH)"
  ui_opt 6 "Reinstall / update binary"
  ui_opt 7 "Uninstall"
  ui_rule
  ui_opt 0 "Back to Main Menu"
  ui_foot
  read -rp " Select option : " opt
  # No input (stdin closed): leave instead of looping in place.
  if [[ -z "${opt:-}" && ! -t 0 ]]; then clear ; menu ; exit 0; fi
  case "$opt" in
    1) uc_install ;;
    2) uc_show ;;
    3) uc_control ;;
    4) uc_set_port ;;
    5) uc_set_pass ;;
    6) uc_install force ;;
    7) uc_uninstall ;;
    0|x|X) clear ; menu ; exit 0 ;;
    *) err "Pilihan salah."; sleep 1 ;;
  esac
  menu_udpcustom
}

menu_udpcustom
