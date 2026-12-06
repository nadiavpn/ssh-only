#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Recover (restore) deleted/expired SSH account
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

require_root
db_init

clear
line
echo -e "${WHITE}  RECOVERY SSH ACCOUNT${NC}"
line
printf "%-20s %-22s %-10s\n" "USERNAME" "EXPIRED" "STATUS"
echo "------------------------------------------------------------"
total=0
while IFS='|' read -r u e s; do
  [[ -z "$u" ]] && continue
  printf "%-20s %-22s %-10s\n" "$u" "$e" "$s"
  total=$((total+1))
done < <(db_query "SELECT username, datetime(expired_at,'unixepoch','localtime'), status
                   FROM accounts WHERE protocol='ssh' AND status IN ('deleted','suspended','expired')
                   ORDER BY updated_at DESC;")
line
if [[ $total -eq 0 ]]; then
  warn "No recoverable SSH accounts."
  read -n 1 -s -r -p "Press any key to menu..."; menu; exit 0
fi

read -rp "Username to recover: " user
read -rp "New expiry (days from now): " days
if ! valid_username "$user"; then err "Invalid username."; read -n1 -s -r -p "Press any key..."; menu; exit 1; fi
if ! valid_days "$days"; then err "Days must be 1-3650."; read -n1 -s -r -p "Press any key..."; menu; exit 1; fi

cnt=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status IN ('deleted','suspended','expired');")
[[ "$cnt" -gt 0 ]] || { err "Not a recoverable account."; read -n1 -s -r -p "Press any key..."; menu; exit 1; }

days=$(( 10#$days ))
new_epoch=$(( $(date +%s) + days * 86400 ))
exp_system=$(acc_shadow_date "$new_epoch")

# Under the account lock, like every other account change; report any step
# that fails instead of "Recovered" with a half-made account.
recover() {
  local pass nologin created=0
  pass=$(db_query "SELECT secret FROM accounts WHERE protocol='ssh' AND username='$(sql_escape "$user")' ORDER BY updated_at DESC LIMIT 1;")
  [[ -n "$pass" ]] || { err "No stored password for '$user'."; return 1; }
  # ZiVPN logs in by password alone: with another account (or a manual ZiVPN
  # password) using it, both would keep working as one.
  if db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND secret='$(sql_escape "$pass")'
               AND status!='deleted' AND username!='$(sql_escape "$user")';" | grep -qv '^0$' \
     || { [[ -f "$ZIVPN_EXTRA" ]] && grep -qxF -f <(printf '%s\n' "$pass") "$ZIVPN_EXTRA"; }; then
    err "Another account now uses this account's password; not recovered."
    err "Create a new account instead, or change the other account's password first."
    return 1
  fi
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    err "'$user' is a system user, not a customer account."; return 1
  fi
  if id "$user" &>/dev/null; then
    chage -E "$exp_system" "$user" 2>/dev/null || { err "chage failed for '$user'."; return 1; }
    # Recovering is the operator's decision: lift a lock (menu or API) too.
    usermod -U "$user" >/dev/null 2>&1
  else
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$exp_system" -M -N -s "$nologin" "$user" || { err "useradd failed."; return 1; }
    created=1
    if ! acc_set_password "$user" "$pass"; then
      userdel --force "$user" >/dev/null 2>&1; err "Could not set the password."; return 1
    fi
  fi
  db_exec "UPDATE accounts SET note='' WHERE protocol='ssh' AND username='$(sql_escape "$user")';"
  if ! db_set_expired "ssh" "$user" "$new_epoch"; then
    err "Database update failed; account not recovered."
    # Do not leave behind a Unix user this run created for a row the
    # database still does not count as active.
    (( created )) && userdel --force "$user" >/dev/null 2>&1
    return 1
  fi
  db_audit "recover" "ssh" "$user" "+${days}d"
  zivpn_sync
}

if acc_locked recover; then
  ok "Recovered '$user' (expires in ${days} days)."
else
  err "Recovery of '$user' failed."
fi
line
read -n 1 -s -r -p "Press any key to menu..."
menu
