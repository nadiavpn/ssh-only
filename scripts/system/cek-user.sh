#!/usr/bin/env bash
# ========================================================
# Project: SSH-Only VPN Script by risqinf
# Description: Account lookup for SSH accounts (DB-driven)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/risqinf/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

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
  ssh_print_cli "$user" "$secret" "$iplim" "$exp" "SSH ACCOUNT ($status)"
done < <(db_query "SELECT protocol, secret, limit_ip, quota_bytes,
                          datetime(expired_at,'unixepoch','localtime'), status
                   FROM accounts
                   WHERE username='$(sql_escape "$user")' AND status!='deleted'
                   ORDER BY protocol;")

[[ $found -eq 0 ]] && err "Account '$user' not found."
line
read -n 1 -s -r -p "Press any key to menu..."
menu
