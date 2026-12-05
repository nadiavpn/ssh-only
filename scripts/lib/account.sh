#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: High-level account service for SSH
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -n "${__AS_ACCOUNT_LOADED:-}" ]] && return 0
__AS_ACCOUNT_LOADED=1

LIBD="$(dirname "${BASH_SOURCE[0]}")"
. "$LIBD/common.sh"
. "$LIBD/db.sh"

# ---- SSH ACCOUNTS ----
acc_ssh_create() {
  local user="$1" pass="$2" limit_ip="$3" days="$4"
  local exp_epoch exp_system
  exp_epoch=$(( $(date +%s) + days * 86400 ))
  exp_system=$(date -d "@${exp_epoch}" +%Y-%m-%d)

  if db_account_exists "ssh" "$user" || id "$user" &>/dev/null; then
    err "username '$user' already exists"; return 9
  fi
  local nologin
  nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
  useradd -e "$exp_system" -M -N -s "$nologin" "$user" || { err "useradd failed"; return 1; }
  echo "${user}:${pass}" | chpasswd || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed"; return 1; }
  db_insert_account "ssh" "$user" "$pass" 0 "$limit_ip" "$exp_epoch"
  db_audit "create" "ssh" "$user" "ip=${limit_ip} days=${days}"
  return 0
}

acc_ssh_delete() {
  local user="$1"
  db_account_exists "ssh" "$user" || { err "account not found"; return 4; }
  id "$user" &>/dev/null && userdel --force "$user" >/dev/null 2>&1
  db_set_status "ssh" "$user" "deleted"
  db_audit "delete" "ssh" "$user" ""
  systemctl restart dropbear >/dev/null 2>&1
  return 0
}

acc_ssh_renew() {
  local user="$1" days="$2"
  local cur now base new
  cur=$(db_get_field "ssh" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found"; return 4; }
  now=$(date +%s)
  base=$cur; (( cur < now )) && base=$now
  new=$(( base + days * 86400 ))
  db_set_expired "ssh" "$user" "$new"
  id "$user" &>/dev/null && chage -E "$(date -d "@${new}" +%Y-%m-%d)" "$user" 2>/dev/null
  db_audit "renew" "ssh" "$user" "+${days}d"
  echo "$new"
  return 0
}

# ---- SLOWDNS HELPERS ----
# Read the public key / NS zone written by the SlowDNS module (if installed).
sd_pubkey()   { cat /etc/slowdns/server.pub 2>/dev/null; }
sd_nsdomain() { grep -E '^NSDOMAIN=' /etc/slowdns/slowdns.conf 2>/dev/null | cut -d= -f2-; }

# ---- DISPLAY HELPERS ----
ssh_print_cli() {
  local user="$1" pass="$2" ip_disp="$3" exp_disp="$4" title="${5:-SSH ACCOUNT}"
  local d; d=$(get_domain); local sip; sip=$(get_ip)
  ui_header "$title"
  ui_kv "Username"  "$user" "$CYAN"
  ui_kv "Password"  "$pass" "$CYAN"
  ui_kv "Host / IP" "${d} / ${sip}"
  ui_kv "Limit IP"  "$ip_disp"
  ui_kv "Expired"   "$exp_disp"
  ui_rule
  ui_kv "OpenSSH"   "22, 3303, 222, 2269, 777, 444, 555, 999, 1000"
  ui_kv "Dropbear"  "90, 109, 143"
  ui_kv "WS HTTP"   "80, 8080, 2082, 8880, 8888"
  ui_kv "WS TLS"    "443, 8443, 2083"
  ui_kv "SSH SSL"   "443, 447 (direct)"
  ui_kv "BadVPN"    "7300 (UDPGW)"
  ui_kv "OpenVPN"   "1194 (TCP), 25000 (UDP)"
  ui_rule
  echo -e " ${WHITE}Config HTTP Custom :${NC}"
  echo -e " ${GREEN}${d}:1-65535@${user}:${pass}${NC}"
  ui_rule
  echo -e " ${WHITE}Payload (WS) :${NC}"
  echo -e " ${GREEN}GET /ssh HTTP/1.1[crlf]Host: ${d}[crlf]Upgrade: websocket[crlf][crlf]${NC}"
  ui_rule
  ui_kv "OVPN TCP"    "https://${d}/nadia/openvpn/tcp.ovpn"
  ui_kv "OVPN UDP"    "https://${d}/nadia/openvpn/udp.ovpn"
  local npk; npk=$(sd_pubkey)
  if [[ -n "$npk" ]]; then
    local ns; ns=$(sd_nsdomain)
    ui_rule
    ui_kv "SlowDNS"     "SSH over DNS (udp 53)"
    ui_kv "NS Zone"     "${ns:-not set}" "$CYAN"
    echo -e " ${WHITE}SlowDNS Public Key :${NC}"
    echo -e " ${GREEN}${npk}${NC}"
    echo -e " ${WHITE}SlowDNS Client :${NC}"
    echo -e " ${GREEN}dnstt-client -udp ${sip}:53 -pubkey ${npk} ${ns} 127.0.0.1:2222${NC}"
  fi
  ui_foot
}

ssh_tg_text() {
  local user="$1" pass="$2" ip_disp="$3" exp_disp="$4" title="${5:-SSH ACCOUNT}"
  local d; d=$(get_domain); local sip; sip=$(get_ip)
  cat <<EOF
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>      ⊹ ${title} ⊹</b>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Username  :</b> <code>${user}</code>
<b>Password  :</b> <code>${pass}</code>
<b>Host/IP   :</b> <code>${d}</code> / <code>${sip}</code>
<b>Limit IP  :</b> <code>${ip_disp}</code>
<b>Expired   :</b> <code>${exp_disp}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Port OpenSSH :</b> <code>22, 3303, 222, 2269, 777, 444, 555, 999, 1000</code>
<b>Port Dropbear :</b> <code>90, 109, 143</code>
<b>Port WS HTTP :</b> <code>80, 8888</code>
<b>Port WS TLS  :</b> <code>443</code>
<b>Port SSH SSL :</b> <code>443, 447 (direct)</code>
<b>Port BadVPN  :</b> <code>7300</code>
<b>Port OpenVPN :</b> <code>1194 (TCP), 25000 (UDP)</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Config HTTP Custom :</b>
<code>${d}:1-65535@${user}:${pass}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Payload :</b>
<code>GET /ssh HTTP/1.1[crlf]Host: ${d}[crlf]Upgrade: websocket[crlf][crlf]</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>OVPN TCP :</b> <code>https://${d}/nadia/openvpn/tcp.ovpn</code>
<b>OVPN UDP :</b> <code>https://${d}/nadia/openvpn/udp.ovpn</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  # SlowDNS block is appended only when the module has been installed.
  local npk; npk=$(sd_pubkey)
  if [[ -n "$npk" ]]; then
    local ns; ns=$(sd_nsdomain)
    cat <<EOF
<b>⊹ SLOWDNS (SSH over DNS) ⊹</b>
<b>NS Zone    :</b> <code>${ns:-not set}</code>
<b>Public Key :</b> <code>${npk}</code>
<b>Client     :</b>
<code>dnstt-client -udp ${sip}:53 -pubkey ${npk} ${ns} 127.0.0.1:2222</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  fi
}
