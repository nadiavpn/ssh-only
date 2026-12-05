#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Wild-HTTP engine option (accepts any payload, replies 200 OK)
#              Uses the pure-C ssh-ws from nadiavpn/sshws, amd64 only.
# License: Apache License 2.0 (see LICENSE file)
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
require_root

WH_URL="https://raw.githubusercontent.com/nadiavpn/sshws/main/bin/amd64/ssh-ws"
WH_BIN="/usr/local/bin/ssh-ws"
WH_GO_BAK="/usr/local/bin/ssh-ws.go"
WH_WILD_BAK="/usr/local/bin/ssh-ws.wild"
WH_UNIT="/etc/systemd/system/ssh-ws.service"

wh_arch_ok() { [[ "$(uname -m)" == "x86_64" ]]; }
wh_is_wild()  { [[ -x "$WH_BIN" ]] && strings "$WH_BIN" 2>/dev/null | grep -q "Pure C"; }

wh_write_unit() {
  cat > "$WH_UNIT" <<'EOF'
[Unit]
Description=SSH WebSocket Proxy (wild-HTTP engine)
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

wh_state() {
  if [[ ! -x "$WH_BIN" ]]; then echo "tidak ada"; return; fi
  if wh_is_wild; then echo "wild (C)"; else echo "standar (Go/GO-TUNNEL)"; fi
}

# --------------------------------------------------------
wh_install() {
  clear
  ui_header "PASANG MESIN WILD-HTTP (C)"
  warn "Biner ini dari repo nadiavpn/sshws dan berjalan sebagai root."
  warn "Hanya tersedia untuk amd64. Jangan lanjut kalau Anda tidak mempercayainya."
  ui_rule
  ui_kv "Mesin sekarang" "$(wh_state)"
  ui_kv "Arsitektur" "$(uname -m)"
  ui_rule

  if ! wh_arch_ok; then
    err "Arsitektur $(uname -m) tidak didukung (hanya x86_64)."
    ui_back; return 1
  fi
  if systemctl is-active --quiet ssh-ws 2>/dev/null && wh_is_wild; then
    ok "Mesin wild-HTTP sudah terpasang."
    ui_back; return 0
  fi

  read -rp " Lanjut pasang? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { info "Dibatalkan."; sleep 1; return 0; }

  info "Mengunduh biner dari $WH_URL ..."
  local tmp; tmp=$(mktemp)
  if ! curl -fsSL "$WH_URL" -o "$tmp"; then
    err "Gagal mengunduh dari GitHub."; rm -f "$tmp"; ui_back; return 1
  fi
  if [[ "$(head -c 4 "$tmp" | od -An -c | tr -d ' \n')" != "177ELF" ]]; then
    err "File yang diunduh bukan biner ELF Linux."; rm -f "$tmp"; ui_back; return 1
  fi

  # Keep the current (Go) engine so we can go back at any time.
  if [[ -x "$WH_BIN" ]] && ! wh_is_wild; then
    cp -f "$WH_BIN" "$WH_GO_BAK"
    info "Mesin lama disimpan: $WH_GO_BAK"
  fi
  install -m 0755 "$tmp" "$WH_WILD_BAK"
  rm -f "$tmp"

  # libidn2 is linked by the C binary; install if missing.
  if ! ldconfig -p 2>/dev/null | grep -q libidn2; then
    info "Memasang libidn2-0 (dibutuhkan biner C)..."
    apt-get install -y libidn2-0 >/dev/null 2>&1 || true
  fi

  cp -f "$WH_WILD_BAK" "$WH_BIN"
  wh_write_unit
  systemctl restart ssh-ws >/dev/null 2>&1
  sleep 2

  if systemctl is-active --quiet ssh-ws 2>/dev/null; then
    ok "Mesin wild-HTTP aktif di port 8888."
    info "Sekarang payload apa pun (path/method/versi HTTP bebas) diterima."
  else
    err "Gagal start; mengembalikan mesin lama."
    journalctl -u ssh-ws -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
    if [[ -x "$WH_GO_BAK" ]]; then
      cp -f "$WH_GO_BAK" "$WH_BIN"
      wh_write_unit
      systemctl restart ssh-ws >/dev/null 2>&1
      ok "Mesin lama dipulihkan."
    fi
  fi
  ui_back
}

wh_revert() {
  clear
  ui_header "KEMBALIKAN KE MESIN STANDAR (Go)"
  if [[ ! -x "$WH_GO_BAK" ]]; then
    warn "Tidak ada cadangan mesin Go ($WH_GO_BAK)."
    info "Jalankan Update Script atau Reinstall untuk memasang ulang mesin standar."
    ui_back; return 1
  fi
  read -rp " Kembalikan? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { info "Dibatalkan."; sleep 1; return 0; }
  cp -f "$WH_GO_BAK" "$WH_BIN"
  wh_write_unit
  systemctl restart ssh-ws >/dev/null 2>&1
  sleep 2
  if systemctl is-active --quiet ssh-ws 2>/dev/null; then
    ok "Mesin standar aktif kembali."
  else
    err "Gagal start setelah dikembalikan. Log:"
    journalctl -u ssh-ws -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
  fi
  ui_back
}

wh_test() {
  clear
  ui_header "UJI MESIN WILD-HTTP"
  ui_kv "Mesin" "$(wh_state)"
  ui_rule
  echo -e " ${WHITE}Uji payload aneh (harus TIDAK ditolak):${NC}"
  local code
  code=$(curl -s -o /dev/null -w "%{http_code}" -m 6 -X GET \
      --request-target "/cdn-cgi/trace" \
      -H 'Upgrade: websocket' -H 'Connection: Upgrade' \
      "http://127.0.0.1:8888/" 2>/dev/null)
  echo -e "  GET /cdn-cgi/trace (WS)  -> ${GREEN}${code}${NC}"
  echo
  echo -e " ${WHITE}Uji versi HTTP aneh:${NC}"
  printf 'GET /cdn-cgi/trace HTTP/69\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n' \
    | timeout 6 bash -c 'cat > /dev/tcp/127.0.0.1/8888' 2>/dev/null &
  sleep 2
  echo -e "  (kirim 'HTTP/69' ke port 8888 - lihat respons di atas)"
  ui_rule
  echo -e " ${WHITE}Balasan mentah 3 baris pertama:${NC}"
  { printf 'GET /cdn-cgi/trace HTTP/69\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'; sleep 2; } \
    | timeout 6 bash -c 'cat > /dev/tcp/127.0.0.1/8888' 2>/dev/null | head -3 | sed 's/^/  /'
  ui_rule
  echo -e " ${YELLOW}Catatan:${NC} mesin Go menolak HTTP/69 (505). Mesin C membalas 200/101."
  ui_foot
  ui_back
}

# --------------------------------------------------------
menu_wildhttp() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
  clear
  ui_header "MESIN WS / WILD HTTP"
  ui_status "Mesin" "$(wh_state)"
  ui_kv "Arsitektur" "$(uname -m)"
  ui_rule
  echo -e " ${WHITE}Mesin standar (Go) hanya menerima WebSocket yang benar.${NC}"
  echo -e " ${WHITE}Mesin wild (C) menerima payload apa pun: method, path, dan${NC}"
  echo -e " ${WHITE}versi HTTP bebas (mis. HTTP/69), dan selalu membalas 200 OK.${NC}"
  ui_rule
  ui_opt 1 "Pasang mesin wild-HTTP (C, amd64)"
  ui_opt 2 "Beralih: lewati nginx, WS langsung ke 8888"
  ui_opt 3 "Uji payload aneh"
  ui_opt 4 "Kembalikan ke mesin standar (Go)"
  ui_rule
  ui_opt 0 "Back to System Menu"
  ui_foot
  # No input (stdin closed): leave instead of looping back here.
  if ! read -rp " Select option : " opt; then
      clear ; menu ; exit 0
  fi
  case "$opt" in
    1) wh_install ;;
    2) clear ; menu ;;   # routing diatur dari installer (mode wild)
    3) wh_test ;;
    4) wh_revert ;;
    0|x|X) clear ; menu-system ;;
    *) err "Pilihan salah."; sleep 1 ;;
  esac
  menu_wildhttp
}

menu_wildhttp
