#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: The WS engine: check it, test payloads, repair it
#              (the pure-C ssh-ws from nadiavpn/sshws, amd64)
# License: Apache License 2.0 (see LICENSE file)
# ========================================================
# There is one WS engine. The C build answers a normal WebSocket upgrade and
# any odd payload (any method, path or HTTP version), so there is nothing to
# switch between: this screen used to swap it for the older Go build and
# back, and every swap restarted it and dropped every WS customer.
#
# The repair option only acts when the engine is missing, is not the C build,
# or is stopped. A healthy engine is never replaced.
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
require_root

# A fixed commit, checked against asset_sha256 (lib/common.sh): the engine
# runs as root and faces the internet.
WH_URL="https://raw.githubusercontent.com/nadiavpn/sshws/85f8f0f720259786fdb9950c66af879fe1c3ab04/bin/amd64/ssh-ws"
WH_BIN="/usr/local/bin/ssh-ws"
WH_LOCAL="/usr/local/bin/ssh-ws.wild"   # last good copy, used before downloading
WH_UNIT="/etc/systemd/system/ssh-ws.service"

wh_arch_ok()  { [[ "$(uname -m)" == "x86_64" ]]; }
wh_is_elf()   { [[ "$(head -c 4 "$1" 2>/dev/null | od -An -c | tr -d ' \n')" == "177ELF" ]]; }
wh_is_c()     { [[ -s "$1" ]] && wh_is_elf "$1" && strings "$1" 2>/dev/null | grep -q "Pure C"; }
wh_running()  { systemctl is-active --quiet ssh-ws 2>/dev/null; }

wh_state() {
  local kind
  if [[ ! -x "$WH_BIN" ]]; then echo -e "${RED}tidak terpasang${NC}"; return; fi
  if wh_is_c "$WH_BIN"; then kind="C, payload bebas"; else kind="standar (Go)"; fi
  if wh_running; then echo -e "${GREEN}aktif${NC} (${kind})"; else echo -e "${RED}mati${NC} (${kind})"; fi
}

wh_write_unit() {
  cat > "$WH_UNIT" <<'EOF'
[Unit]
Description=SSH WebSocket Proxy
After=network.target dropbear.service
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/ssh-ws -b 0.0.0.0 -p 8888 -t 127.0.0.1:109 -logs /var/log/ssh-ws.log --auth-log /var/log/auth.log --api-port 8081
Restart=always
RestartSec=5
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

wh_report_start() {
  sleep 2
  if wh_running; then
    ok "Mesin WS aktif di port 8888."
    return 0
  fi
  err "Mesin WS tidak mau jalan. Log terakhir:"
  journalctl -u ssh-ws -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
  return 1
}

# --------------------------------------------------------
wh_repair() {
  clear
  ui_header "PERBAIKI MESIN WS"
  ui_status "Mesin" "$(wh_state)"
  ui_rule

  # Other architectures have no C build: the standard engine is the only one.
  if ! wh_arch_ok; then
    info "Mesin C hanya untuk x86_64; server $(uname -m) ini memakai mesin standar."
    if wh_running; then
      ok "Mesin WS normal. Tidak ada yang diubah."
    elif [[ -x "$WH_BIN" ]]; then
      info "Menyalakan mesin WS..."
      systemctl restart ssh-ws >/dev/null 2>&1; wh_report_start
    else
      err "Mesin WS tidak terpasang. Jalankan Reinstall Script."
    fi
    ui_back; return 0
  fi

  if wh_is_c "$WH_BIN" && wh_running; then
    ok "Mesin WS normal. Tidak ada yang diubah."
    ui_back; return 0
  fi

  # Right binary, service down: nobody is connected, just start it.
  if wh_is_c "$WH_BIN"; then
    info "Mesin terpasang tapi mati; menyalakan..."
    systemctl enable ssh-ws >/dev/null 2>&1
    systemctl restart ssh-ws >/dev/null 2>&1
    wh_report_start
    ui_back; return 0
  fi

  # Missing, or still the old Go build: put the C engine in place.
  warn "Mesin WS akan dipasang ulang (biner C, berjalan sebagai root)."
  wh_running && warn "Pelanggan WS yang sedang tersambung akan terputus sebentar."
  read -rp " Lanjut? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { info "Dibatalkan."; sleep 1; return 0; }

  local tmp prev=""
  tmp=$(mktemp)
  if wh_is_c "$WH_LOCAL"; then
    info "Memakai salinan lokal ${WH_LOCAL}."
    cp -f "$WH_LOCAL" "$tmp"
  else
    info "Mengunduh mesin dari ${WH_URL} ..."
    if ! curl -fsSL --proto '=https' "$WH_URL" -o "$tmp"; then
      err "Gagal mengunduh. Tidak ada yang diubah."; rm -f "$tmp"; ui_back; return 1
    fi
    if ! wh_is_c "$tmp"; then
      err "File yang diunduh bukan mesin WS C. Tidak ada yang diubah."; rm -f "$tmp"; ui_back; return 1
    fi
    if ! asset_ok "$tmp" ssh-ws-wild-amd64; then
      err "Checksum file yang diunduh tidak cocok. Tidak ada yang diubah."; rm -f "$tmp"; ui_back; return 1
    fi
  fi

  # The C binary links libidn2.
  if ! ldconfig -p 2>/dev/null | grep -q libidn2; then
    info "Memasang libidn2-0..."
    apt-get install -y libidn2-0 >/dev/null 2>&1 || true
  fi

  if [[ -x "$WH_BIN" ]]; then prev=$(mktemp); cp -fp "$WH_BIN" "$prev"; fi
  install -m 0755 "$tmp" "$WH_BIN"
  install -m 0755 "$tmp" "$WH_LOCAL"
  rm -f "$tmp"
  wh_write_unit
  systemctl enable ssh-ws >/dev/null 2>&1
  systemctl restart ssh-ws >/dev/null 2>&1

  if ! wh_report_start && [[ -n "$prev" ]]; then
    warn "Mengembalikan biner sebelumnya..."
    install -m 0755 "$prev" "$WH_BIN"
    systemctl restart ssh-ws >/dev/null 2>&1
    wh_report_start
  fi
  [[ -n "$prev" ]] && rm -f "$prev"
  ui_back
}

# --------------------------------------------------------
# Send one request the way a client would and print the first reply line
# plus whether the SSH server answered behind it.
wh_probe() {
  local port="$1" tls="$2" req="$3" sni out line
  if [[ "$tls" == 1 ]]; then
    sni=$(cat "$AS_DOMAIN_FILE" 2>/dev/null)
    out=$({ printf '%b' "$req"; sleep 2; } \
      | timeout 4 openssl s_client -quiet -connect "127.0.0.1:${port}" ${sni:+-servername "$sni"} 2>/dev/null \
      | head -c 400 | tr -d '\r\0')
  else
    out=$(timeout 4 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1" || exit 1; printf "%b" "$2" >&3; timeout 2 cat <&3' _ "$port" "$req" 2>/dev/null \
      | head -c 400 | tr -d '\r\0')
  fi
  line=$(printf '%s\n' "$out" | head -1 | tr -cd '[:print:]')
  if [[ "$line" =~ ^HTTP/[0-9.]+\ (101|200) && "$out" == *SSH-2.0-* ]]; then
    echo -e "${GREEN}OK${NC}    ${line:9:3}, SSH menjawab"
  elif [[ -n "$line" ]]; then
    echo -e "${RED}GAGAL${NC} ${line:0:40}"
  else
    echo -e "${RED}GAGAL${NC} tidak ada balasan"
  fi
}

wh_test() {
  clear
  ui_header "UJI PAYLOAD MESIN WS"
  ui_status "Mesin" "$(wh_state)"
  ui_rule
  local -a names=("WebSocket biasa" "Versi HTTP aneh" "Method/path bebas")
  local -a reqs=(
    'GET /ssh HTTP/1.1\r\nHost: bug.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'
    'GET /cdn-cgi/trace HTTP/69\r\nHost: bug.com\r\nUpgrade: websocket\r\n\r\n'
    'PATCH /apa-saja HTTP/1.1\r\nHost: bug.com\r\n\r\n'
  )
  local i spec port tls label
  for spec in "80|0|Port 80 (HTTP)" "443|1|Port 443 (TLS)"; do
    IFS='|' read -r port tls label <<<"$spec"
    echo -e " ${WHITE}${label}${NC}"
    for i in "${!reqs[@]}"; do
      printf "   %-20s " "${names[$i]}"
      wh_probe "$port" "$tls" "${reqs[$i]}" </dev/null
    done
  done
  ui_rule
  echo -e " ${WHITE}OK = mesin membalas dan SSH tersambung di belakangnya.${NC}"
  ui_back
}

# --------------------------------------------------------
menu_wildhttp() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
  clear
  ui_header "MESIN WS"
  ui_status "Mesin" "$(wh_state)"
  ui_kv "Port" "8888 (lewat 80/443 dan port HAProxy lain)"
  ui_rule
  echo -e " ${WHITE}Satu mesin untuk semua: menerima WebSocket biasa dan${NC}"
  echo -e " ${WHITE}payload bebas (method, path, versi HTTP apa pun).${NC}"
  ui_rule
  ui_opt 1 "Uji payload"
  ui_opt 2 "Perbaiki mesin (hanya jika mati/rusak)"
  ui_rule
  ui_opt 0 "Back to System Menu"
  ui_foot
  # No input (stdin closed): leave instead of looping back here.
  if ! read -rp " Select option : " opt; then
      clear ; menu ; exit 0
  fi
  case "$opt" in
    1) wh_test ;;
    2) wh_repair ;;
    0|x|X) clear ; menu-system ; exit 0 ;;
    *) err "Pilihan salah."; sleep 1 ;;
  esac
  menu_wildhttp
}

menu_wildhttp
