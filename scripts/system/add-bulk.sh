#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Bulk SSH account generator (DB-driven)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

require_root
db_init
domain=$(get_domain)
ip=$(get_ip)

clear
line
echo -e "${WHITE}  AUTO BULK SSH ACCOUNT GENERATOR${NC}"
line

read -rp "Account Prefix (e.g. user): " prefix
valid_prefix "$prefix" || { err "Prefix 1-16 chars: letters, numbers, underscore."; exit 1; }
read -rp "Number of Accounts: " count
valid_number "$count" || { err "Count must be a number."; exit 1; }
(( count >= 1 )) || { err "Count must be >= 1."; exit 1; }
read -rp "Expired (days): " days
valid_days "$days" || { err "Days must be 1-3650."; exit 1; }
read -rp "Limit IP: " limit_ip
valid_number "$limit_ip" || { err "Limit IP must be a number."; exit 1; }

days=$(( 10#$days )); limit_ip=$(( 10#$limit_ip ))
exp_epoch=$(( $(date +%s) + days * 86400 ))
exp_disp=$(date -d "@${exp_epoch}" +"%Y-%m-%d %H:%M:%S")
[[ "$limit_ip" == "0" ]] && ip_disp="Unlimited" || ip_disp="$limit_ip"
success=0
sent=0
# Sync ZiVPN once at the end instead of restarting it for every account.
export ZIVPN_DEFER_SYNC=1

for (( i=1; i<=count; i++ )); do
  user="${prefix}$(gen_pass 4 | tr '[:upper:]' '[:lower:]')"
  pass=$(gen_pass 10)
  if acc_ssh_create "$user" "$pass" "$limit_ip" "$days" >/dev/null 2>&1; then
    success=$((success+1)); echo "SSH  $user / $pass"
    if tg_send "$(ssh_tg_text "$user" "$pass" "$ip_disp" "$exp_disp" "SSH ACCOUNT (BULK)")"; then
      sent=$((sent+1))
    fi
  fi
done

unset ZIVPN_DEFER_SYNC
zivpn_sync
line
ok "Created ${success}/${count} SSH accounts."
if tg_is_configured; then
  ok "Telegram: ${sent}/${success} per-account messages sent."
else
  warn "Telegram not configured (set it via System > Telegram); no messages sent."
fi
line
read -n 1 -s -r -p "Press any key to menu..."
menu
