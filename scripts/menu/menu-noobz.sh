#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: NoobzVPN panel: accounts, install, ports
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/noobz.sh

require_root
db_init
PROTO="$NZ_PROTO"

pause() { echo ""; read -n 1 -s -r -p " Press any key to continue..." || exit 0; }

need_nz() {
  nz_installed && return 0
  warn "NoobzVPN is not installed yet: option 10 (Install / Repair)."
  pause; return 1
}

exp_disp() { date -d "@$1" +"%Y-%m-%d %H:%M:%S"; }
ip_disp() { [[ "$1" == "0" ]] && echo "Unlimited" || echo "$1"; }

list_rows() {
  db_query "SELECT username, datetime(expired_at,'unixepoch','localtime'), limit_ip,
                   CASE WHEN status='suspended' AND note='locked' THEN 'locked'
                        WHEN status='suspended' AND note='quota' THEN 'quota'
                        WHEN status='suspended' AND note LIKE 'iplimit-until:%' THEN 'device'
                        ELSE status END,
                   printf('%.1f/%s', used_bytes / 1073741824.0,
                          CASE WHEN quota_bytes > 0 THEN quota_bytes / 1073741824 ELSE '-' END)
            FROM accounts WHERE protocol='${PROTO}' AND status!='deleted'
            ORDER BY username;"
}

print_table() {
  local u e ip s q n=0
  printf " %-16s %-19s %-6s %-8s %s\n" "USERNAME" "EXPIRED" "DEVICE" "STATUS" "GB USED/QUOTA"
  ui_rule
  while IFS='|' read -r u e ip s q; do
    [[ -z "$u" ]] && continue
    printf " %-16s %-19s %-6s %-8s %s\n" "$u" "$e" "$ip" "$s" "$q"
    n=$((n + 1))
  done < <(list_rows)
  ui_rule
  echo " Total: ${n} account(s)"
}

ask_quota() {  # PROMPT [allow empty]
  local q
  while true; do
    read -rp " $1 : " q || exit 0
    [[ -z "$q" && -n "${2:-}" ]] && break
    [[ "$q" =~ ^[0-9]{1,6}$ ]] && break
    err "GB as a number (0 = unlimited)."
  done
  REPLY_QUOTA="$q"
}

ask_user() {
  local u
  while true; do
    read -rp " Username       : " u || exit 0
    if ! nz_valid_username "$u"; then err "Username 3-16 chars: letters, numbers, underscore."; continue; fi
    if nz_user_taken "$u"; then err "Username '$u' already exists in NoobzVPN."; continue; fi
    break
  done
  REPLY_USER="$u"
}

ask_pass() {
  local s
  while true; do
    read -rp " Password (Enter = random) : " s || exit 0
    [[ -z "$s" ]] && s=$(gen_pass 10)
    valid_password "$s" && break
    err "Password: ${PASSWORD_RULE}."
  done
  REPLY_PASS="$s"
}

show_account() {
  local u="$1" title="$2" s e ip q
  s=$(db_get_field "$PROTO" "$u" secret); e=$(db_get_field "$PROTO" "$u" expired_at)
  ip=$(db_get_field "$PROTO" "$u" limit_ip); q=$(db_get_field "$PROTO" "$u" quota_bytes)
  clear
  nz_print_cli "$u" "$s" "$(ip_disp "$ip")" "$(exp_disp "$e")" "$title" "$(( ${q:-0} / NZ_GB ))"
}

do_create() {
  need_nz || return
  clear; ui_header "CREATE NOOBZVPN ACCOUNT"
  local limit days exp
  ask_user; ask_pass
  while true; do read -rp " Device limit (0 = unlimited) : " limit || exit 0; valid_number "$limit" && break; err "Number only."; done
  while true; do read -rp " Expired (days) : " days || exit 0; valid_days "$days" && break; err "Days must be 1-3650."; done
  ask_quota "Quota GB (0 = unlimited)"
  exp=$(( $(date +%s) + 10#$days * 86400 ))
  if ! nz_create_at "$PROTO" "$REPLY_USER" "$REPLY_PASS" "$limit" "$exp" \
         "ip=$((10#$limit)) days=$((10#$days)) quota=$((10#$REPLY_QUOTA))GB" "$REPLY_QUOTA"; then
    err "Account not created."; pause; return
  fi
  tg_send "$(nz_tg_text "$REPLY_USER" "$REPLY_PASS" "$(ip_disp "$((10#$limit))")" "$(exp_disp "$exp")" "NOOBZVPN ACCOUNT" "$((10#$REPLY_QUOTA))")"
  show_account "$REPLY_USER" "NOOBZVPN ACCOUNT CREATED"
  pause
}

do_trial() {
  need_nz || return
  clear; ui_header "NOOBZVPN TRIAL"
  local duration limit secs exp u s
  while true; do read -rp " Expired (60m/2h/1d) : " duration || exit 0; valid_duration "$duration" && break; err "Format: 60m, 2h, 1d."; done
  while true; do read -rp " Device limit (0 = unlimited) : " limit || exit 0; valid_number "$limit" && break; err "Number only."; done
  u="trial$(gen_pass 6)"; s=$(gen_pass 10)
  secs=$(duration_to_seconds "$duration"); exp=$(( $(date +%s) + secs ))
  if ! nz_create_at "$PROTO" "$u" "$s" "$limit" "$exp" "trial ${duration}"; then
    err "Trial not created."; pause; return
  fi
  tg_send "$(nz_tg_text "$u" "$s" "$(ip_disp "$((10#$limit))")" "$(exp_disp "$exp")" "NOOBZVPN TRIAL")"
  show_account "$u" "NOOBZVPN TRIAL CREATED"
  pause
}

pick_user() {
  local u
  read -rp " Username : " u || exit 0
  if ! nz_valid_username "$u" || ! db_account_exists "$PROTO" "$u"; then err "User not found."; return 1; fi
  REPLY_USER="$u"
}

do_delete() {
  clear; ui_header "DELETE NOOBZVPN ACCOUNT"
  print_table
  pick_user || { pause; return; }
  local c; read -rp " Delete '${REPLY_USER}'? (y/N): " c || exit 0
  [[ "$c" =~ ^[Yy]$ ]] || { warn "Cancelled."; pause; return; }
  if nz_delete "$PROTO" "$REPLY_USER"; then
    tg_send "<b>[ NoobzVPN DELETED ]</b>%0AUsername: <code>${REPLY_USER}</code>"
    ok "'${REPLY_USER}' deleted."
  else
    err "Delete failed."
  fi
  pause
}

do_renew() {
  clear; ui_header "RENEW NOOBZVPN ACCOUNT"
  print_table
  pick_user || { pause; return; }
  local days new
  while true; do read -rp " Add days : " days || exit 0; valid_days "$days" && break; err "Days must be 1-3650."; done
  ask_quota "New quota GB (Enter = keep)" empty
  echo " (Renewing resets the traffic used.)"
  if new=$(nz_renew "$PROTO" "$REPLY_USER" "$((10#$days))" "$REPLY_QUOTA") && [[ "$new" =~ ^[0-9]+$ ]]; then
    tg_send "<b>[ NoobzVPN RENEWED ]</b>%0AUsername: <code>${REPLY_USER}</code>%0ANew expiry: <code>$(exp_disp "$new")</code>"
    ok "Renewed '${REPLY_USER}' until $(exp_disp "$new")."
  else
    err "Renew failed."
  fi
  pause
}

do_lock() {
  clear; ui_header "LOCK / UNLOCK NOOBZVPN"
  print_table
  pick_user || { pause; return; }
  local st c
  st=$(db_get_field "$PROTO" "$REPLY_USER" status)
  if [[ "$st" == "suspended" ]]; then
    read -rp " '${REPLY_USER}' is locked. Unlock it? (y/N): " c || exit 0
    [[ "$c" =~ ^[Yy]$ ]] || return
    nz_unlock "$PROTO" "$REPLY_USER" && ok "Unlocked." || err "Unlock failed."
  else
    read -rp " Lock '${REPLY_USER}' (it stops working until unlocked)? (y/N): " c || exit 0
    [[ "$c" =~ ^[Yy]$ ]] || return
    nz_lock "$PROTO" "$REPLY_USER" && ok "Locked." || err "Lock failed."
  fi
  pause
}

do_password() {
  clear; ui_header "CHANGE NOOBZVPN PASSWORD"
  print_table
  pick_user || { pause; return; }
  ask_pass
  nz_set_secret "$PROTO" "$REPLY_USER" "$REPLY_PASS" && ok "New password: ${REPLY_PASS}" || err "Failed."
  pause
}

do_limit() {
  clear; ui_header "NOOBZVPN DEVICE LIMIT"
  print_table
  echo " Too many devices at once: NoobzVPN blocks the account and the"
  echo " panel lifts the block after ${NZ_LIMIT_LOCK_MIN} minutes."
  ui_rule
  pick_user || { pause; return; }
  local n
  while true; do read -rp " Device limit (0 = unlimited) : " n || exit 0; valid_number "$n" && break; err "Number only."; done
  nz_set_limitip "$PROTO" "$REPLY_USER" "$n" && ok "Device limit set." || err "Failed."
  pause
}

do_quota() {
  clear; ui_header "QUOTA NOOBZVPN"
  print_table
  echo " At the quota the account stops; it is unlocked when the quota is"
  echo " raised, the usage reset or the account renewed."
  ui_rule
  pick_user || { pause; return; }
  local r
  ask_quota "Quota GB (0 = unlimited)"
  read -rp " Reset the traffic used to 0? (y/N): " r || exit 0
  [[ "$r" =~ ^[Yy]$ ]] && r=yes || r=no
  nz_set_quota "$PROTO" "$REPLY_USER" "$REPLY_QUOTA" "$r" && ok "Quota set." || err "Failed."
  pause
}

do_details() {
  clear; ui_header "NOOBZVPN DETAILS"
  print_table
  pick_user || { pause; return; }
  show_account "$REPLY_USER" "NOOBZVPN ACCOUNT"
  pause
}

# Who is online now, from NoobzVPN's own device list.
do_online() {
  need_nz || return
  clear; ui_header "NOOBZVPN ONLINE"
  local j
  if ! j=$(nz_cli print-all 2>/dev/null); then err "NoobzVPN did not answer."; pause; return; fi
  jq -r 'to_entries[] | select((.value.statistic.active_devices // []) | length > 0)
         | " \(.key | .[0:16] | . + " " * (17 - length))\(.value.statistic.active_devices | length) device(s)"' \
    <<<"$j" | sort
  ui_rule
  echo " Devices seen in the last few seconds."
  pause
}

do_ports() {
  need_nz || return
  clear; ui_header "NOOBZVPN PORTS"
  echo " Now: TCP $(nz_port_tcp), SSL $(nz_port_ssl)"
  echo " Changing them restarts NoobzVPN (its users reconnect) and"
  echo " customers must change the port in the app."
  ui_rule
  local t s
  read -rp " New TCP port (Enter = keep) : " t || exit 0
  read -rp " New SSL port (Enter = keep) : " s || exit 0
  [[ -z "$t$s" ]] && return
  noobz-setup ports "${t:-$(nz_port_tcp)}" "${s:-$(nz_port_ssl)}"
  pause
}

menu_depth_guard || exit 0
while true; do
  clear
  ui_header "NOOBZVPN PANEL"
  if nz_installed; then
    ui_kv "NoobzVPN" "$(systemctl is-active "$NZ_SERVICE" 2>/dev/null) (TCP $(nz_port_tcp), SSL $(nz_port_ssl))"
  else
    ui_kv "NoobzVPN" "not installed (option 10)" "$YELLOW"
  fi
  ui_rule
  ui_opt 1 "Create Account"
  ui_opt 2 "Trial Account"
  ui_opt 3 "Delete Account"
  ui_opt 4 "Renew Account"
  ui_opt 5 "Account Details"
  ui_opt 6 "Online Now"
  ui_opt 7 "Lock / Unlock Account"
  ui_opt 8 "Change Password"
  ui_opt 9 "Device Limit / Quota"
  ui_rule
  ui_opt 10 "Install / Repair NoobzVPN"
  ui_opt 11 "Change Ports"
  ui_opt 12 "Status"
  ui_opt 13 "Uninstall NoobzVPN"
  ui_rule
  ui_opt 0 "Back to Main Menu"
  ui_foot
  read -rp " Select option : " opt || exit 0
  case "$opt" in
    1) do_create ;; 2) do_trial ;; 3) do_delete ;; 4) do_renew ;;
    5) do_details ;; 6) do_online ;; 7) do_lock ;; 8) do_password ;;
    9) clear; ui_header "DEVICE LIMIT / QUOTA"
       ui_opt 1 "Device Limit"; ui_opt 2 "Quota / Reset Usage"; ui_foot
       read -rp " Select option : " o || exit 0
       case "$o" in 1) do_limit ;; 2) do_quota ;; esac ;;
    10) clear; noobz-setup install; pause ;;
    11) do_ports ;;
    12) clear; noobz-setup status; pause ;;
    13) if nz_installed; then
          read -rp " Uninstall NoobzVPN? Its users are disconnected. (y/N): " c || exit 0
          if [[ "$c" =~ ^[Yy]$ ]]; then
            read -rp " Also delete its accounts from the panel? (y/N): " c || exit 0
            if [[ "$c" =~ ^[Yy]$ ]]; then noobz-setup uninstall --purge; else noobz-setup uninstall; fi
          fi
          pause
        fi ;;
    0|x|X) menu; exit 0 ;;
    *) err "Invalid option."; sleep 1 ;;
  esac
done
