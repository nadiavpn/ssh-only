#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Renew SSH account
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

require_root
db_init

clear
line
echo -e "${WHITE}  RENEW SSH ACCOUNT${NC}"
line
printf "%-20s %-22s\n" "USERNAME" "EXPIRED"
echo "------------------------------------------------------------"
db_query "SELECT username, datetime(expired_at,'unixepoch','localtime')
          FROM accounts WHERE protocol='ssh' AND status!='deleted'
          ORDER BY username;" \
  | while IFS='|' read -r u e; do printf "%-20s %-22s\n" "$u" "$e"; done
line

read -rp "Username to renew: " user
read -rp "Add days: " days
if ! valid_username "$user"; then err "Invalid username."; read -n1 -s -r -p "Press any key..."; menu; exit 1; fi
if ! valid_days "$days"; then err "Days must be 1-3650."; read -n1 -s -r -p "Press any key..."; menu; exit 1; fi
if ! db_account_exists "ssh" "$user"; then err "User not found."; read -n1 -s -r -p "Press any key..."; menu; exit 1; fi
days=$(( 10#$days ))

if new_epoch=$(acc_ssh_renew "$user" "$days") && [[ "$new_epoch" =~ ^[0-9]+$ ]]; then
  new_disp=$(date -d "@${new_epoch}" +"%d-%m-%Y %H:%M:%S")
  tg_send "<b>[ SSH RENEWED ]</b>%0AUsername: <code>${user}</code>%0ANew expiry: <code>${new_disp}</code>"
  ok "Renewed '$user' by ${days} days. New expiry: ${new_disp}"
else
  err "Renew failed."
fi
line
read -n 1 -s -r -p "Press any key to menu..."
menu
