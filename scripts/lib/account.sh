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

# ---- UDP (ZiVPN) ----
# ZiVPN logs in with a password only, checked against the list in its
# config.json. That list is rebuilt from the database: the password of every
# active SSH account, plus any set by hand in System -> 12 (ZIVPN_EXTRA). So
# an SSH account also works in the ZiVPN app with the same password, and
# stops working there when it expires or is deleted. ZiVPN has no usernames,
# so Limit IP cannot be enforced on it.
ZIVPN_CONF="/etc/zivpn/config.json"
ZIVPN_EXTRA="${AS_ETC}/zivpn-extra"   # manual passwords, one per line
ZIVPN_LOCK="${AS_ETC}/zivpn-lock"     # used when there is no password at all

zivpn_installed() { [[ -x /usr/local/bin/zivpn && -f "$ZIVPN_CONF" ]]; }
zivpn_port() { jq -r '.listen // empty' "$ZIVPN_CONF" 2>/dev/null | sed 's/^://'; }

# Rebuild the password list. zivpn is restarted only when the list changed,
# since a restart drops connected ZiVPN users for a moment. Bulk runs set
# ZIVPN_DEFER_SYNC=1 and sync once at the end.
zivpn_sync() {
  [[ -n "${ZIVPN_DEFER_SYNC:-}" ]] && return 0
  zivpn_installed || return 0
  command -v jq >/dev/null 2>&1 || return 0
  # First run: the passwords already in the config become the manual ones.
  if [[ ! -f "$ZIVPN_EXTRA" ]]; then
    ( umask 077; jq -r '.auth.config // [] | .[]' "$ZIVPN_CONF" 2>/dev/null | grep -vx 'zi' >"$ZIVPN_EXTRA" )
  fi
  local want have tmp
  # "zi" is the app's public default: never accept it, whoever set it.
  want=$( { db_query "SELECT secret FROM accounts WHERE protocol='ssh' AND status='active';"
            cat "$ZIVPN_EXTRA" 2>/dev/null; } | grep -vx 'zi' \
          | jq -Rsc 'split("\n") | map(select(length > 0)) | unique')
  if [[ "$want" == "[]" ]]; then
    # An empty list must not mean "no password needed": keep one that
    # nobody knows, generated once so it does not cause a restart each time.
    [[ -s "$ZIVPN_LOCK" ]] || ( umask 077; gen_pass 32 >"$ZIVPN_LOCK" )
    want=$(jq -nc --arg p "$(cat "$ZIVPN_LOCK")" '[$p]')
  fi
  have=$(jq -c '.auth.config // [] | unique' "$ZIVPN_CONF" 2>/dev/null)
  [[ "$want" == "$have" ]] && return 0
  tmp=$(mktemp "${ZIVPN_CONF}.XXXXXX") || return 1
  if jq --argjson pw "$want" '.auth.mode = "passwords" | .auth.config = $pw' "$ZIVPN_CONF" >"$tmp" 2>/dev/null; then
    chmod 600 "$tmp"; mv -f "$tmp" "$ZIVPN_CONF"
  else
    rm -f "$tmp"; return 1
  fi
  systemctl is-active --quiet zivpn && systemctl restart zivpn >/dev/null 2>&1
  return 0
}

# ---- SSH ACCOUNTS ----
# Date to give useradd/chage -E for an expiry time. PAM treats an account as
# expired from 00:00 UTC on that date (07:00 WIB), so passing the real date
# cut customers off up to a day early and made a 60m/2h trial dead on arrival
# over OpenSSH and OpenVPN. Use the following day; xp-ssh removes the account
# at the exact time.
acc_shadow_date() { date -d "@$(( $1 + 86400 ))" +%Y-%m-%d; }

# Disconnect one customer without restarting Dropbear for everyone.
# OpenSSH sessions run under the customer's uid, so pkill -u reaches them.
# Dropbear 2019.78 keeps tunnel-only sessions as root: find those by the PID
# that logged "Password auth succeeded for '<user>'", and only kill it while
# it is still a child of the running Dropbear listener, so a reused PID is
# never hit.
acc_ssh_kick() {
  local user="$1" main pid
  pkill -KILL -u "$user" 2>/dev/null
  main=$(systemctl show -p MainPID --value dropbear 2>/dev/null)
  [[ "$main" =~ ^[1-9][0-9]*$ ]] || return 0
  while read -r pid; do
    [[ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" == "$main" ]] || continue
    kill -KILL "$pid" 2>/dev/null
  done < <(grep -hsF "Password auth succeeded for '${user}'" /var/log/auth.log /var/log/auth.log.1 \
           | sed -nE 's/.*dropbear\[([0-9]+)\]:.*/\1/p' | sort -u)
  return 0
}

acc_ssh_create() {
  local user="$1" pass="$2" limit_ip="$3" days="$4"
  local exp_epoch exp_system
  exp_epoch=$(( $(date +%s) + days * 86400 ))
  exp_system=$(acc_shadow_date "$exp_epoch")

  if db_account_exists "ssh" "$user" || id "$user" &>/dev/null; then
    err "username '$user' already exists"; return 9
  fi
  local nologin
  nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
  useradd -e "$exp_system" -M -N -s "$nologin" "$user" || { err "useradd failed"; return 1; }
  echo "${user}:${pass}" | chpasswd || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed"; return 1; }
  # A row left behind by a deleted account with the same name makes the
  # INSERT fail on UNIQUE(protocol, username). Unchecked, that left a Unix
  # user the database did not know about, so it never expired.
  db_purge_deleted "ssh" "$user"
  if ! db_insert_account "ssh" "$user" "$pass" 0 "$limit_ip" "$exp_epoch"; then
    userdel --force "$user" >/dev/null 2>&1
    err "database insert failed; account not created"; return 1
  fi
  db_audit "create" "ssh" "$user" "ip=${limit_ip} days=${days}"
  zivpn_sync
  return 0
}

acc_ssh_delete() {
  local user="$1"
  db_account_exists "ssh" "$user" || { err "account not found"; return 4; }
  # Kick only this customer; restarting Dropbear dropped every customer.
  acc_ssh_kick "$user"
  id "$user" &>/dev/null && userdel --force "$user" >/dev/null 2>&1
  db_set_status "ssh" "$user" "deleted"
  db_audit "delete" "ssh" "$user" ""
  zivpn_sync
  return 0
}

# Prints the new expiry (epoch) on success. Errors go to stderr so a caller
# that captures the output never mistakes a message for a date.
acc_ssh_renew() {
  local user="$1" days="$2"
  local cur now base new exp_system
  cur=$(db_get_field "ssh" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  now=$(date +%s)
  base=$cur; (( cur < now )) && base=$now
  new=$(( base + days * 86400 ))
  exp_system=$(acc_shadow_date "$new")
  if id "$user" &>/dev/null; then
    chage -E "$exp_system" "$user" 2>/dev/null
  else
    # xp-ssh removed the Unix user when the account expired. Put it back
    # with the stored password, or the customer is told "renewed" and still
    # cannot log in.
    local pass nologin
    pass=$(db_get_field "ssh" "$user" "secret")
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$exp_system" -M -N -s "$nologin" "$user" >&2 || { err "useradd failed" >&2; return 1; }
    echo "${user}:${pass}" | chpasswd >&2 || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed" >&2; return 1; }
  fi
  db_set_expired "ssh" "$user" "$new" || { err "database update failed" >&2; return 1; }
  db_audit "renew" "ssh" "$user" "+${days}d"
  zivpn_sync >&2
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
  ui_kv "OpenSSH"   "22, 3303, 222, 2269, 777, 444, 555, 999"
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
  if zivpn_installed; then
    ui_rule
    ui_kv "ZiVPN UDP"   "${d} / ${sip}"
    ui_kv "Port UDP"    "$(zivpn_port)"
    ui_kv "Password"    "$pass (same as SSH)" "$CYAN"
    ui_kv "Obfs"        "zivpn"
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
<b>Port OpenSSH :</b> <code>22, 3303, 222, 2269, 777, 444, 555, 999</code>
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
  # ZiVPN block: same password as the SSH account.
  if zivpn_installed; then
    cat <<EOF
<b>⊹ ZIVPN (UDP) ⊹</b>
<b>Host     :</b> <code>${d}</code> / <code>${sip}</code>
<b>Port UDP :</b> <code>$(zivpn_port)</code>
<b>Password :</b> <code>${pass}</code>
<b>Obfs     :</b> <code>zivpn</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  fi
}
