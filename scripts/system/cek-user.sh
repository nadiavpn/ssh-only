#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Account lookup (SSH and Xray accounts, DB-driven)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/xray.sh
. /usr/local/sbin/lib/noobz.sh
. /usr/local/sbin/lib/wg.sh

db_init
domain=$(get_domain)
ip=$(get_ip)

clear
ui_header "ACCOUNT CHECKER"
read -rp " Input Username : " user
ui_rule

if ! valid_username "$user"; then
  err "Invalid username format."
  read -n 1 -s -r -p "Press any key to menu..."; menu; exit 1
fi

found=0
while IFS='|' read -r proto secret iplim qb exp status; do
  [[ -z "$proto" ]] && continue
  found=1
  [[ "$iplim" == "0" ]] && iplim="Unlimited"
  if [[ "$proto" == "ssh" ]]; then
    ssh_print_cli "$user" "$secret" "$iplim" "$exp" "SSH ACCOUNT ($status)"
  elif xr_proto_ok "$proto"; then
    xr_print_cli "$proto" "$user" "$secret" "$iplim" "$exp" "$(xr_label "$proto" | tr a-z A-Z) ACCOUNT ($status)"
  elif nz_proto_ok "$proto"; then
    nz_print_cli "$user" "$secret" "$iplim" "$exp" "NOOBZVPN ACCOUNT ($status)" "$(( ${qb:-0} / NZ_GB ))"
  elif wg_proto_ok "$proto"; then
    wg_print_cli "$user" "$exp" "WIREGUARD ACCOUNT ($status)" "$(( ${qb:-0} / WG_GB ))"
  fi
done < <(db_query "SELECT protocol, secret, limit_ip, quota_bytes,
                          datetime(expired_at,'unixepoch','localtime'), status
                   FROM accounts
                   WHERE username='$(sql_escape "$user")' AND status!='deleted'
                   ORDER BY protocol;")

[[ $found -eq 0 ]] && err "Account '$user' not found."
line
read -n 1 -s -r -p "Press any key to menu..."
menu
