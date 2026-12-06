#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Quick connection diagnosis (ports, services, routes)
# License: Apache License 2.0 (see LICENSE file)
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

check_unit() {
  local u="$1" label="$2" st en
  st=$(systemctl is-active "$u" 2>/dev/null || echo "n/a")
  en=$(systemctl is-enabled "$u" 2>/dev/null || echo "-")
  if [[ "$st" == "active" ]]; then
    # "active but not enabled" survives until the next reboot and then looks
    # like a broken service, so it is called out instead of showing [ ON ].
    if [[ "$en" == "disabled" || "$en" == "-" ]]; then
      printf " ${WHITE}%-18s${NC} ${YELLOW}[ ON ]${NC} %s ${YELLOW}(tidak enabled: mati setelah reboot)${NC}\n" "$label" "$u"
    else
      printf " ${WHITE}%-18s${NC} ${GREEN}[ ON ]${NC} %s\n" "$label" "$u"
    fi
  else
    printf " ${WHITE}%-18s${NC} ${RED}[ OFF ]${NC} %s\n" "$label" "$u"
  fi
}

check_port() {
  local proto="$1" port="$2" label="$3"
  if ss -tulnH 2>/dev/null | grep -qE "^${proto}.*[:.]${port} "; then
    printf " ${WHITE}%-18s${NC} ${GREEN}[ LISTEN ]${NC} %s/%s\n" "$label" "$proto" "$port"
  else
    printf " ${WHITE}%-18s${NC} ${RED}[ CLOSED ]${NC} %s/%s\n" "$label" "$proto" "$port"
  fi
}

# Nothing listens on SlowDNS's PORT2 (5300): net-guard redirects it to PORT
# (53), so the socket check above always said CLOSED. Check the rule instead.
check_slowdns_redirect() {
  local f=/etc/slowdns/slowdns.conf p1 p2
  [[ -f "$f" ]] || return 0
  p1=$(sed -n 's/^PORT=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1)
  p2=$(sed -n 's/^PORT2=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1)
  [[ -n "$p1" && -n "$p2" && "$p1" != "$p2" ]] || return 0
  if nft list table inet ssh_only_guard 2>/dev/null | grep -qE "udp dport ${p2} redirect to :${p1}([^0-9]|$)"; then
    printf " ${WHITE}%-18s${NC} ${GREEN}[ REDIR ]${NC} udp/%s -> udp/%s\n" "SlowDNS ${p2}" "$p2" "$p1"
  else
    printf " ${WHITE}%-18s${NC} ${RED}[ NO REDIR ]${NC} udp/%s (jalankan: net-guard)\n" "SlowDNS ${p2}" "$p2"
  fi
}

diag() {
  clear
  ui_header "DIAGNOSA KONEKSI"

  ui_label "IDENTITAS"
  ui_kv "Host"    "$(hostname)"
  ui_kv "Domain"  "$(get_domain)"
  ui_kv "IP lokal" "$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -1)"
  ui_kv "IP publik" "$(get_public_ip | sed 's/^$/-/')"
  ui_rule

  ui_label "LAYANAN"
  check_unit ssh ssh
  check_unit sshd "OpenSSH(alt)"
  check_unit dropbear Dropbear
  check_unit ssh-ws "SSH-WebSocket"
  check_unit nginx Nginx
  check_unit haproxy HAProxy
  check_unit slowdns SlowDNS
  check_unit badvpn@7100 "BadVPN 7100"
  check_unit badvpn@7200 "BadVPN 7200"
  systemctl is-enabled --quiet badvpn@7300 2>/dev/null && check_unit badvpn@7300 "BadVPN 7300"
  check_unit zivpn "UDP Custom"
  [[ -f /etc/systemd/system/nadia-wg.service ]] && check_unit nadia-wg "WireGuard"
  check_unit openvpn-server@server-tcp-1194 "OpenVPN TCP"
  check_unit openvpn-server@server-udp-25000 "OpenVPN UDP"
  [[ -f /etc/systemd/system/nadia-ovpn-net.service ]] && check_unit nadia-ovpn-net "OpenVPN NAT"
  [[ -f /etc/systemd/system/nadia-ipban.service ]] && check_unit nadia-ipban "Anti-Abuse"
  check_unit squid "Squid Proxy"
  ui_rule

  ui_label "PORT MENDENGAR"
  check_port tcp 22 OpenSSH
  check_port tcp 3303 "OpenSSH alt"
  check_port tcp 222 "OpenSSH 222"
  check_port tcp 2269 "OpenSSH 2269"
  check_port tcp 777 "OpenSSH 777"
  check_port tcp 444 "OpenSSH 444"
  check_port tcp 555 "OpenSSH 555"
  check_port tcp 999 "OpenSSH 999"
  check_port tcp 1000 "OpenSSH 1000"
  check_port tcp 109 Dropbear
  check_port tcp 90 "Dropbear 90"
  check_port tcp 143 "Dropbear 143"
  check_port tcp 80 HTTP
  check_port tcp 443 "TLS/SSL"
  check_port tcp 447 "SSH direct TLS"
  check_port tcp 8443 "TLS 8443"
  check_port tcp 2083 "Any 2083"
  check_port tcp 8080 "HTTP 8080"
  check_port tcp 2082 "Any 2082"
  check_port tcp 8880 "Any 8880"
  check_port tcp 8888 "WS direct"
  check_port tcp 8081 "API ssh-ws"
  check_port udp 53 SlowDNS
  check_slowdns_redirect
  check_port tcp 7100 "UDPGW 7100"
  check_port tcp 7200 "UDPGW 7200"
  check_port tcp 7300 "UDPGW 7300"
  check_port tcp 1194 "OpenVPN TCP"
  check_port udp 25000 "OpenVPN UDP"
  check_port tcp 3128 "Squid Proxy"
  ui_rule

  # Two things break sshd without touching its config: /run/sshd missing
  # (tmpfs is wiped on boot) and a unit that is not usable on this host
  # (masked, or sshd running outside systemd). Both are checked here, because
  # the symptom in both cases is just "ssh -t: Missing privilege separation
  # directory: /run/sshd".
  ui_label "RUNTIME & UNIT SSH"
  if [[ -d /run/sshd ]]; then
    printf " ${WHITE}%-18s${NC} ${GREEN}[ ADA ]${NC} %s\n" "/run/sshd" "privilege separation directory"
  else
    printf " ${WHITE}%-18s${NC} ${RED}[HILANG]${NC} %s\n" "/run/sshd" "jalankan: mkdir -p /run/sshd"
  fi
  local _sst _sat
  _sst=$(systemctl is-enabled ssh 2>/dev/null || echo "-")
  _sat=$(systemctl is-active ssh 2>/dev/null || echo "-")
  if [[ "$_sat" == "active" ]]; then
    ok "unit ssh: $_sst / $_sat"
  else
    warn "unit ssh: $_sst / $_sat (sshd bisa saja tetap jalan di luar systemd)"
  fi
  if ss -tlnH 2>/dev/null | grep -qE '[:.]22([[:space:]]|$)'; then
    echo -e " ${WHITE}%-18s${NC} ${GREEN}[ JALAN ]${NC} %s" "port 22" \
      "$(ss -tlnp 2>/dev/null | grep -E '[:.]22([[:space:]]|$)' | grep -oP 'users:\(\(\"\K[^\"]+' | head -1)"
  else
    warn "port 22 tidak ada yang mendengarkan: jalankan /usr/local/sbin/ssh-guard"
  fi
  check_unit ssh-guard.timer "ssh-guard"
  [[ -f /var/log/ssh-only-restart.log ]] && \
    echo -e " ${WHITE}%-18s${NC} %s" "log restart" "/var/log/ssh-only-restart.log"
  ui_rule

  ui_label "FIREWALL"
  if nft list ruleset >/dev/null 2>&1; then
    local cnt
    cnt=$(nft list ruleset 2>/dev/null | grep -c "hook input")
    if [[ "$cnt" -gt 0 ]]; then
      warn "Ada aturan input nftables. Kalau koneksi putus, jalankan:"
      echo -e "        ${CYAN}nft list ruleset${NC}"
      echo -e "        ${CYAN}net-guard status${NC}   (aturan proyek ini: tabel ssh_only_guard)"
      echo -e "        ${CYAN}net-guard flush${NC}    (lepas sampai boot / net-guard berikutnya)"
    else
      ok "Tidak ada filter input di nftables."
    fi
  fi
  command -v ufw >/dev/null 2>&1 && printf " ${WHITE}%-18s${NC} %s\n" "ufw" "$(ufw status 2>/dev/null | head -1)"
  ui_rule

  ui_label "FILE PENTING"
  for f in /etc/nginx/nadia.conf /etc/haproxy/haproxy.pem \
           /etc/ssh-only/xray.crt /etc/ssh-only/xray.key /etc/ssh-only/ssh.db; do
    if [[ -e "$f" ]]; then printf " ${GREEN}[ ADA ]${NC} %s\n" "$f"
    else printf " ${RED}[HILANG]${NC} %s\n" "$f"; fi
  done
  ui_rule

  ui_label "UJI KELUAR (internet server)"
  if ping -c1 -W3 1.1.1.1 >/dev/null 2>&1; then ok "ping 1.1.1.1 OK"; else warn "ping 1.1.1.1 gagal (mungkin diblokir provider)"; fi
  ui_foot
  ui_back
  menu
}

diag
