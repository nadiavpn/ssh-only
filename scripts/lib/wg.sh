#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: WireGuard accounts: the panel database is the source of
#              truth, the kernel interface's peers are synced to it
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# WireGuard runs in the kernel on interface WG_IF (UDP port WG port,
# 51820 by default), address WG_NET .1. Each account is one peer: its own
# key pair, a preshared key and one /32 from WG_NET, so one account is one
# device. The client's private key is the account's secret (the panel makes
# the whole client config); its public key, preshared key and address are
# kept in the table wg_peers.
#
# _wg_sync makes the interface's peers match the active accounts with
# "wg syncconf": only what differs changes, so nobody else is disconnected.
# An expired, locked or over-quota account is simply not a peer.
# xp-wg copies the traffic counters into used_bytes every minute and locks an
# account whose quota is used up. WireGuard counts per peer since the peer
# was added, so the last value seen is kept (WG_COUNTERS) and only the
# growth is added.
#
# Customers' traffic leaves through NAT. They reach the internet only: not
# this server itself (its local services), not private or link-local
# networks, and not each other (nftables table WG_TABLE, see wg-setup).
# ========================================================
[[ -n "${__AS_WG_LOADED:-}" ]] && return 0
__AS_WG_LOADED=1

. "$(dirname "${BASH_SOURCE[0]}")/account.sh"

WG_PROTO="wireguard"
WG_IF="wg-nadia"
WG_DIR="${AS_ETC}/wg"
WG_KEY="${WG_DIR}/server.key"
WG_SETTINGS="${AS_ETC}/wg.conf"          # PORT=51820
WG_UNIT="/etc/systemd/system/nadia-wg.service"
WG_SERVICE="nadia-wg"
WG_TABLE="nadia_wg"
WG_COUNTERS="/run/nadia-wg/counters"     # PUBKEY BYTES, last values seen
WG_NET_PREFIX="10.66"                    # 10.66.0.0/16; the server is .0.1
WG_NET="${WG_NET_PREFIX}.0.0/16"
WG_SERVER_IP="${WG_NET_PREFIX}.0.1"
WG_DNS="1.1.1.1, 8.8.8.8"
WG_MTU=1420
WG_GB=1073741824
WG_DEFAULT_PORT=51820

wg_proto_ok() { [[ "$1" == "$WG_PROTO" ]]; }
wg_installed() { command -v wg >/dev/null 2>&1 && [[ -s "$WG_KEY" && -f "$WG_UNIT" ]]; }
wg_running() { ip link show "$WG_IF" >/dev/null 2>&1; }
wg_valid_username() { valid_username "$1"; }
wg_valid_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]]; }

wg_port() {
  local p
  p=$(grep -E '^PORT=[0-9]{1,5}$' "$WG_SETTINGS" 2>/dev/null | tail -1 | cut -d= -f2)
  echo "${p:-$WG_DEFAULT_PORT}"
}

wg_server_pub() { wg pubkey <"$WG_KEY" 2>/dev/null; }

# The address clients connect to: the domain when it points here, else the
# server's IP (a domain behind a CDN proxy would not carry UDP).
wg_endpoint_host() {
  local d ip a
  d=$(get_domain); ip=$(get_ip)
  if valid_domain "$d"; then
    a=$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR == 1 {print $1}')
    [[ -n "$a" && "$a" == "$ip" ]] && { echo "$d"; return; }
  fi
  echo "$ip"
}

wg_user_taken() {
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='${WG_PROTO}'
                  AND lower(username)=lower('$(sql_escape "$1")') AND status!='deleted';")
  [[ "$c" != "0" ]]
}

# The lowest free address in WG_NET (.0.2 up to .255.254, skipping .x.0 and
# .x.255, which some clients refuse), or nothing.
_wg_free_ip() {
  local -A used=()
  local n
  while IFS= read -r n; do
    [[ -n "$n" ]] && used[$n]=1
  done < <(db_query "SELECT ip FROM wg_peers;" | awk -F. 'NF == 4 {print $3 * 256 + $4}')
  for (( n = 2; n <= 65534; n++ )); do
    (( n % 256 == 0 || n % 256 == 255 )) && continue
    [[ -z "${used[$n]:-}" ]] && { echo "${WG_NET_PREFIX}.$(( n / 256 )).$(( n % 256 ))"; return 0; }
  done
  return 1
}

# SQL statements as one transaction: -bail stops at the first error, and the
# open transaction is rolled back, so nothing half done is kept. On stdin,
# not as an argument: keys stay out of /proc, and a usage batch for many
# peers would pass the 128 KiB limit on one argument.
_wg_tx() {
  printf 'BEGIN IMMEDIATE;\n%s\nCOMMIT;\n' "$1" \
    | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB" >/dev/null
}

# ---- SYNC ----
# Bulk callers set WG_DEFER_SYNC=1 and sync once at the end.
wg_sync() {
  [[ -n "${WG_DEFER_SYNC:-}" ]] && return 0
  wg_installed || return 0
  acc_locked _wg_sync
}

# The interface's whole config: private key, port and one peer per active
# account. Printed, for "wg syncconf".
_wg_conf() {
  local rows pub psk ip
  rows=$(db_query "SELECT p.pubkey, p.psk, p.ip FROM accounts a JOIN wg_peers p ON p.username = a.username
                   WHERE a.protocol='${WG_PROTO}' AND a.status='active' ORDER BY a.id;" $'\x1f') || return 1
  printf '[Interface]\nPrivateKey = %s\nListenPort = %s\n' "$(cat "$WG_KEY")" "$(wg_port)"
  while IFS=$'\x1f' read -r pub psk ip; do
    wg_valid_key "$pub" && wg_valid_key "$psk" && [[ "$ip" == "${WG_NET_PREFIX}."* && "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || continue
    printf '\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n' "$pub" "$psk" "$ip"
  done <<<"$rows"
}

_wg_sync() {
  local conf
  wg_running || { echo "wg_sync: ${WG_IF} is down (systemctl restart ${WG_SERVICE})" >&2; return 1; }
  # A failed read is not "no accounts": that would disconnect everyone.
  conf=$(_wg_conf) || { echo "wg_sync: could not read the account database; peers left unchanged" >&2; return 1; }
  wg syncconf "$WG_IF" <(printf '%s\n' "$conf") \
    || { echo "wg_sync: wg syncconf failed" >&2; return 1; }
}

# ---- ACCOUNTS ----
# Same arguments as nz_* and xr_* (the protocol first). Return codes: 4 not
# found, 9 name taken. LIMIT_IP is kept for the API but always 1 here: one
# key is one device.

# wg_create_at PROTO USER LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL] [QUOTA_GB]
wg_create_at() { acc_locked _wg_create_at "$@"; }
_wg_create_at() {
  local proto="$1" user="$2" exp_epoch="$4" detail="${5:-}" quota="${6:-0}"
  local priv pub psk ip
  wg_proto_ok "$proto" || { err "unknown protocol" >&2; return 1; }
  wg_valid_username "$user" || { err "invalid username (3-32 letters, numbers, _)" >&2; return 1; }
  [[ "$exp_epoch" =~ ^[0-9]{1,12}$ ]] || { err "invalid expiry" >&2; return 1; }
  [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  wg_installed || { err "WireGuard is not installed" >&2; return 1; }
  if wg_user_taken "$user"; then err "username '$user' already exists" >&2; return 9; fi
  priv=$(wg genkey) && pub=$(wg pubkey <<<"$priv") && psk=$(wg genpsk) \
    || { err "could not make the keys" >&2; return 1; }
  db_purge_deleted "$proto" "$user"
  db_exec "DELETE FROM wg_peers WHERE username='$(sql_escape "$user")';"
  ip=$(_wg_free_ip) || { err "no free address left in ${WG_NET}" >&2; return 1; }
  _wg_tx "INSERT INTO accounts(protocol,username,secret,quota_bytes,limit_ip,expired_at,status)
             VALUES ('${WG_PROTO}','$(sql_escape "$user")','${priv}',$(( 10#$quota * WG_GB )),1,${exp_epoch},'active');
           INSERT INTO wg_peers(username,ip,pubkey,psk) VALUES ('$(sql_escape "$user")','${ip}','${pub}','${psk}');" \
    || { err "database insert failed; account not created" >&2; return 1; }
  if ! wg_sync; then
    # Never tell the operator "created" for an account WireGuard does not have.
    db_exec "DELETE FROM accounts WHERE protocol='${WG_PROTO}' AND username='$(sql_escape "$user")' AND status='active';
             DELETE FROM wg_peers WHERE username='$(sql_escape "$user")';"
    wg_sync >/dev/null 2>&1
    err "WireGuard did not take the new account; account not created" >&2; return 1
  fi
  db_audit "create" "$proto" "$user" "$detail"
  return 0
}

wg_delete() { acc_locked _wg_delete "$@"; }
_wg_delete() {
  local proto="$1" user="$2" prev
  wg_proto_ok "$proto" || return 1
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  prev=$(db_get_field "$proto" "$user" "status")
  db_set_status "$proto" "$user" "deleted" || { err "database update failed; account not deleted" >&2; return 1; }
  if ! wg_sync; then
    db_set_status "$proto" "$user" "${prev:-active}"
    err "WireGuard did not take the change; account not deleted" >&2; return 1
  fi
  # The address is free again; the deleted row keeps nothing secret.
  db_exec "DELETE FROM wg_peers WHERE username='$(sql_escape "$user")';
           UPDATE accounts SET secret='-' WHERE protocol='${WG_PROTO}'
             AND username='$(sql_escape "$user")' AND status='deleted';"
  db_audit "delete" "$proto" "$user" ""
  return 0
}

# wg_renew PROTO USER DAYS [QUOTA_GB]: prints the new expiry (epoch). A new
# period with the traffic used reset, like xr_renew and nz_renew.
wg_renew() { acc_locked _wg_renew "$@"; }
_wg_renew() {
  local proto="$1" user="$2" days="$3" quota="${4:-}" cur now base new qsql=""
  wg_proto_ok "$proto" || return 1
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  if [[ -n "$quota" ]]; then
    [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
    qsql=", quota_bytes=$(( 10#$quota * WG_GB ))"
  fi
  cur=$(db_get_field "$proto" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  db_exec "UPDATE accounts SET used_bytes=0${qsql},
             note=CASE WHEN note='locked' THEN note ELSE '' END
           WHERE protocol='${WG_PROTO}' AND username='$(sql_escape "$user")'
             AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_set_expired "$proto" "$user" "$new" || { err "database update failed" >&2; return 1; }
  wg_sync >&2 || err "the new expiry is saved, but WireGuard did not take it; run: wg-setup sync" >&2
  db_audit "renew" "$proto" "$user" "+$((10#$days))d${quota:+ quota=${quota}GB}"
  echo "$new"
  return 0
}

_wg_row() {
  db_query "SELECT status, note, expired_at FROM accounts WHERE protocol='${WG_PROTO}'
              AND username='$(sql_escape "$1")' AND status!='deleted';" $'\x1f'
}

wg_lock() { acc_locked _wg_lock "$@"; }
_wg_lock() {
  local proto="$1" user="$2" row st
  wg_proto_ok "$proto" || return 1
  row=$(_wg_row "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ _ <<<"$row"
  [[ "$st" == "expired" ]] && { err "account has expired" >&2; return 1; }
  db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE protocol='${WG_PROTO}' AND username='$(sql_escape "$user")'
             AND status IN ('active','suspended');" || return 1
  wg_sync || { err "locked in the database, but WireGuard did not take it; run: wg-setup sync" >&2; return 1; }
  db_audit "lock" "$proto" "$user" ""
}

wg_unlock() { acc_locked _wg_unlock "$@"; }
_wg_unlock() {
  local proto="$1" user="$2" row st exp
  wg_proto_ok "$proto" || return 1
  row=$(_wg_row "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ exp <<<"$row"
  if [[ "$st" == "expired" || ! "$exp" =~ ^[0-9]{1,12}$ ]] || (( 10#$exp <= $(date +%s) )); then
    err "account has expired; renew it instead" >&2; return 1
  fi
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE protocol='${WG_PROTO}' AND username='$(sql_escape "$user")'
             AND status='suspended';" || return 1
  wg_sync || { err "unlocked in the database, but WireGuard did not take it; run: wg-setup sync" >&2; return 1; }
  db_audit "unlock" "$proto" "$user" ""
}

# New keys for USER (a leaked config): the old config stops working.
wg_rekey() { acc_locked _wg_rekey "$@"; }
_wg_rekey() {
  local proto="$1" user="$2" priv pub psk old
  wg_proto_ok "$proto" || return 1
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  old=$(db_query "SELECT a.secret, p.pubkey, p.psk FROM accounts a JOIN wg_peers p ON p.username=a.username
                  WHERE a.protocol='${WG_PROTO}' AND a.username='$(sql_escape "$user")' AND a.status!='deleted';" $'\x1f')
  [[ -n "$old" ]] || { err "account has no WireGuard peer" >&2; return 1; }
  priv=$(wg genkey) && pub=$(wg pubkey <<<"$priv") && psk=$(wg genpsk) || { err "could not make the keys" >&2; return 1; }
  _wg_tx "UPDATE accounts SET secret='${priv}', updated_at=strftime('%s','now')
             WHERE protocol='${WG_PROTO}' AND username='$(sql_escape "$user")' AND status!='deleted';
           UPDATE wg_peers SET pubkey='${pub}', psk='${psk}' WHERE username='$(sql_escape "$user")';" || return 1
  if ! wg_sync; then
    local opriv opub opsk
    IFS=$'\x1f' read -r opriv opub opsk <<<"$old"
    _wg_tx "UPDATE accounts SET secret='${opriv}' WHERE protocol='${WG_PROTO}' AND username='$(sql_escape "$user")' AND status!='deleted';
            UPDATE wg_peers SET pubkey='${opub}', psk='${opsk}' WHERE username='$(sql_escape "$user")';"
    wg_sync >/dev/null 2>&1
    err "WireGuard did not take the new keys; nothing changed" >&2; return 1
  fi
  db_audit "modify" "$proto" "$user" "keys"
}

# wg_set_quota PROTO USER|"*" GB RESET(yes|no): 0 GB = unlimited. A quota
# lock is lifted when the account is back under its quota.
wg_set_quota() { acc_locked _wg_set_quota "$@"; }
_wg_set_quota() {
  local proto="$1" user="$2" gb="$3" reset="${4:-no}" where
  wg_proto_ok "$proto" || return 1
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  [[ "$reset" == yes || "$reset" == no ]] || { err "reset_bw must be yes or no" >&2; return 1; }
  where="protocol='${WG_PROTO}' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET quota_bytes=$(( 10#$gb * WG_GB ))$([[ "$reset" == yes ]] && echo ", used_bytes=0"),
             updated_at=strftime('%s','now') WHERE ${where};" || return 1
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE ${where} AND status='suspended' AND note='quota'
             AND (quota_bytes=0 OR used_bytes < quota_bytes) AND expired_at > strftime('%s','now');"
  wg_sync || { err "saved, but WireGuard did not take it; run: wg-setup sync" >&2; return 1; }
  db_audit "quota" "$proto" "$user" "${gb}GB reset=${reset}"
}

# ---- DISPLAY ----
# The client config for USER, or nothing when the account has no peer.
wg_client_conf() {
  local user="$1" row priv ip psk
  row=$(db_query "SELECT a.secret, p.ip, p.psk FROM accounts a JOIN wg_peers p ON p.username=a.username
                  WHERE a.protocol='${WG_PROTO}' AND a.username='$(sql_escape "$user")'
                    AND a.status!='deleted';" $'\x1f')
  [[ -n "$row" ]] || return 1
  IFS=$'\x1f' read -r priv ip psk <<<"$row"
  cat <<EOF
[Interface]
PrivateKey = ${priv}
Address = ${ip}/32
DNS = ${WG_DNS}
MTU = ${WG_MTU}

[Peer]
PublicKey = $(wg_server_pub)
PresharedKey = ${psk}
Endpoint = $(wg_endpoint_host):$(wg_port)
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
}

wg_print_cli() {
  local user="$1" exp_disp="$2" title="$3" quota="${4:-0}" conf
  conf=$(wg_client_conf "$user") || { err "no WireGuard config for '${user}'"; return 1; }
  ui_header "$title"
  ui_kv "Username"  "$user" "$CYAN"
  ui_kv "Endpoint"  "$(wg_endpoint_host):$(wg_port) (udp)"
  ui_kv "Address"   "$(sed -n 's/^Address = //p' <<<"$conf")"
  ui_kv "Devices"   "1 (one key per device)"
  ui_kv "Quota"     "$([[ "$quota" == 0 ]] && echo Unlimited || echo "${quota} GB")"
  ui_kv "Expired"   "$exp_disp"
  ui_rule
  echo -e " ${WHITE}Config (WireGuard app: + > import, or scan the QR code):${NC}"
  echo -e "${GREEN}${conf}${NC}"
  if command -v qrencode >/dev/null 2>&1; then
    ui_rule
    qrencode -t ansiutf8 -m 1 <<<"$conf"
  fi
  ui_foot
}

wg_tg_text() {
  local user="$1" exp_disp="$2" title="$3" quota="${4:-0}" conf
  conf=$(wg_client_conf "$user") || return 1
  cat <<EOF
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>      ⊹ ${title} ⊹</b>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Username :</b> <code>$(html_escape "$user")</code>
<b>Endpoint :</b> <code>$(html_escape "$(wg_endpoint_host):$(wg_port)")</code> (udp)
<b>Quota    :</b> <code>$([[ "$quota" == 0 ]] && echo Unlimited || echo "${quota} GB")</code>
<b>Expired  :</b> <code>${exp_disp}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Config (WireGuard app, import from text) :</b>
<pre>$(html_escape "$conf")</pre>
EOF
}

# ---- INTERFACE AND FIREWALL ----
# The nftables table, printed. Only traffic of WG_IF is matched: nothing of
# the other services changes.
#  - input: customers do not reach this server itself (its local services);
#  - forward: not private, link-local, CGNAT or multicast networks (the
#    provider's private network included), not each other, no SMTP (25,
#    spam would get this server's address listed); MSS clamped to the MTU;
#  - postrouting: NAT to the server's address.
wg_fw_rules() {
  cat <<EOF2
table inet ${WG_TABLE}
delete table inet ${WG_TABLE}
table inet ${WG_TABLE} {
  chain input {
    type filter hook input priority filter - 5; policy accept;
    iifname "${WG_IF}" ct state established,related accept
    iifname "${WG_IF}" drop
  }
  chain forward {
    type filter hook forward priority filter - 5; policy accept;
    iifname "${WG_IF}" oifname "${WG_IF}" drop
    # Nothing outside opens a connection to a customer (a neighbour on the
    # provider's network routing through this server); replies still pass.
    oifname "${WG_IF}" ct state new drop
    iifname "${WG_IF}" ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } drop
    iifname "${WG_IF}" meta l4proto != { tcp, udp, icmp } drop
    iifname "${WG_IF}" tcp dport 25 drop
    iifname "${WG_IF}" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
    oifname "${WG_IF}" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr ${WG_NET} oifname != "${WG_IF}" masquerade
  }
}
EOF2
}

# Brings WG_IF up (or repairs it) and loads the peers and the firewall.
# Safe to run again: an existing interface keeps its sessions.
wg_up() {
  modprobe wireguard 2>/dev/null
  if ! ip link show "$WG_IF" >/dev/null 2>&1; then
    ip link add "$WG_IF" type wireguard || { echo "wg_up: cannot create ${WG_IF} (no wireguard module?)" >&2; return 1; }
  fi
  ip -4 addr replace "${WG_SERVER_IP}/16" dev "$WG_IF" || return 1
  ip link set "$WG_IF" mtu "$WG_MTU" up || return 1
  wg_fw_rules | nft -f - || { echo "wg_up: nftables refused the rules" >&2; return 1; }
  sysctl -q -w net.ipv4.ip_forward=1
  acc_locked _wg_sync
}

wg_down() {
  nft delete table inet "$WG_TABLE" 2>/dev/null
  ip link del "$WG_IF" 2>/dev/null
  return 0
}

# ---- TRAFFIC AND ONLINE ----
# Adds each peer's traffic since the last run to used_bytes. WireGuard
# counts from when the peer was added: a count lower than the last one
# seen is a new count (peer re-added, interface restarted).
wg_collect_usage() {
  local transfer prev sql
  wg_running || return 0
  transfer=$(wg show "$WG_IF" transfer 2>/dev/null) || return 1
  mkdir -p "${WG_COUNTERS%/*}"
  prev=$(cat "$WG_COUNTERS" 2>/dev/null)
  # PUBKEY DELTA, for the peers that grew; and the new state file.
  sql=$(awk -v state="${WG_COUNTERS}.new" '
    NR == FNR { if (NF == 2) last[$1] = $2; next }
    NF == 3 {
      t = $2 + $3; d = (t >= last[$1]) ? t - last[$1] : t
      print $1, t > state
      # No {43}: older mawk (Debian 12, Ubuntu 22.04) has no intervals.
      if (d > 0 && length($1) == 44 && $1 ~ /^[A-Za-z0-9+\/]+=$/)
        printf "UPDATE accounts SET used_bytes = used_bytes + %d WHERE protocol = '"'"'wireguard'"'"' AND status != '"'"'deleted'"'"' AND username = (SELECT username FROM wg_peers WHERE pubkey = '"'"'%s'"'"');\n", d, $1
    }' <(printf '%s\n' "$prev") <(printf '%s\n' "$transfer"))
  if [[ -n "$sql" ]]; then
    # All or nothing: a half-applied batch would be counted again next time.
    _wg_tx "$sql" || { rm -f "${WG_COUNTERS}.new"; return 1; }
  fi
  if [[ -f "${WG_COUNTERS}.new" ]]; then mv -f "${WG_COUNTERS}.new" "$WG_COUNTERS"; else : >"$WG_COUNTERS"; fi
}

# USERNAME ENDPOINT SECONDS-SINCE-HANDSHAKE, for peers seen in the last
# 3 minutes (a connected client handshakes every 2).
wg_online() {
  local now
  wg_running || return 0
  now=$(date +%s)
  join -t $'\t' <(wg show "$WG_IF" dump 2>/dev/null | awk -F'\t' -v now="$now" \
                    'NR > 1 && $5 > 0 && now - $5 < 180 {print $1 "\t" $3 "\t" now - $5}' | sort) \
                <(db_query "SELECT pubkey, username FROM wg_peers;" $'\t' | sort) \
    | awk -F'\t' '{print $4 "\t" $2 "\t" $3}'
}
