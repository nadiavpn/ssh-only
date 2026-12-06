#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: WireGuard panel: accounts, install, port
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/wg.sh

require_root
db_init
PROTO="$WG_PROTO"

pause() { echo ""; read -n 1 -s -r -p " Press any key to continue..." || exit 0; }

need_wg() {
  wg_installed && return 0
  warn "WireGuard is not installed yet: option 10 (Install / Repair)."
  pause; return 1
}

exp_disp() { date -d "@$1" +"%Y-%m-%d %H:%M:%S"; }

list_rows() {
  db_query "SELECT a.username, datetime(a.expired_at,'unixepoch','localtime'), IFNULL(p.ip,'-'),
                   CASE WHEN a.status='suspended' AND a.note='locked' THEN 'locked'
                        WHEN a.status='suspended' AND a.note='quota' THEN 'quota'
                        ELSE a.status END,
                   printf('%.1f/%s', a.used_bytes / 1073741824.0,
                          CASE WHEN a.quota_bytes > 0 THEN a.quota_bytes / 1073741824 ELSE '-' END)
            FROM accounts a LEFT JOIN wg_peers p ON p.username = a.username
            WHERE a.protocol='${PROTO}' AND a.status!='deleted'
            ORDER BY a.username;"
}

print_table() {
  local u e ip s q n=0
  printf " %-16s %-19s %-13s %-8s %s\n" "USERNAME" "EXPIRED" "ADDRESS" "STATUS" "GB USED/QUOTA"
  ui_rule
  while IFS='|' read -r u e ip s q; do
    [[ -z "$u" ]] && continue
    printf " %-16s %-19s %-13s %-8s %s\n" "$u" "$e" "$ip" "$s" "$q"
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
    if ! wg_valid_username "$u"; then err "Username 3-32 chars: letters, numbers, underscore."; continue; fi
    if wg_user_taken "$u"; then err "Username '$u' already exists in WireGuard."; continue; fi
    break
  done
  REPLY_USER="$u"
}

show_account() {
  local u="$1" title="$2" e q
  e=$(db_get_field "$PROTO" "$u" expired_at); q=$(db_get_field "$PROTO" "$u" quota_bytes)
  clear
  wg_print_cli "$u" "$(exp_disp "$e")" "$title" "$(( ${q:-0} / WG_GB ))"
}

send_tg() {  # USER TITLE
  local e q
  e=$(db_get_field "$PROTO" "$1" expired_at); q=$(db_get_field "$PROTO" "$1" quota_bytes)
  tg_send "$(wg_tg_text "$1" "$(exp_disp "$e")" "$2" "$(( ${q:-0} / WG_GB ))")"
}

do_create() {
  need_wg || return
  clear; ui_header "CREATE WIREGUARD ACCOUNT"
  local days exp
  ask_user
  while true; do read -rp " Expired (days) : " days || exit 0; valid_days "$days" && break; err "Days must be 1-3650."; done
  ask_quota "Quota GB (0 = unlimited)"
  exp=$(( $(date +%s) + 10#$days * 86400 ))
  if ! wg_create_at "$PROTO" "$REPLY_USER" 1 "$exp" "days=$((10#$days)) quota=$((10#$REPLY_QUOTA))GB" "$REPLY_QUOTA"; then
    err "Account not created."; pause; return
  fi
  send_tg "$REPLY_USER" "WIREGUARD ACCOUNT"
  show_account "$REPLY_USER" "WIREGUARD ACCOUNT CREATED"
  pause
}

do_trial() {
  need_wg || return
  clear; ui_header "WIREGUARD TRIAL"
  local duration secs exp u
  while true; do read -rp " Expired (60m/2h/1d) : " duration || exit 0; valid_duration "$duration" && break; err "Format: 60m, 2h, 1d."; done
  u="trial$(gen_pass 6)"
  secs=$(duration_to_seconds "$duration"); exp=$(( $(date +%s) + secs ))
  if ! wg_create_at "$PROTO" "$u" 1 "$exp" "trial ${duration}"; then
    err "Trial not created."; pause; return
  fi
  send_tg "$u" "WIREGUARD TRIAL"
  show_account "$u" "WIREGUARD TRIAL CREATED"
  pause
}

pick_user() {
  local u
  read -rp " Username : " u || exit 0
  if ! wg_valid_username "$u" || ! db_account_exists "$PROTO" "$u"; then err "User not found."; return 1; fi
  REPLY_USER="$u"
}

do_delete() {
  clear; ui_header "DELETE WIREGUARD ACCOUNT"
  print_table
  pick_user || { pause; return; }
  local c; read -rp " Delete '${REPLY_USER}'? (y/N): " c || exit 0
  [[ "$c" =~ ^[Yy]$ ]] || { warn "Cancelled."; pause; return; }
  if wg_delete "$PROTO" "$REPLY_USER"; then
    tg_send "<b>[ WireGuard DELETED ]</b>%0AUsername: <code>${REPLY_USER}</code>"
    ok "'${REPLY_USER}' deleted."
  else
    err "Delete failed."
  fi
  pause
}

do_renew() {
  clear; ui_header "RENEW WIREGUARD ACCOUNT"
  print_table
  pick_user || { pause; return; }
  local days new
  while true; do read -rp " Add days : " days || exit 0; valid_days "$days" && break; err "Days must be 1-3650."; done
  ask_quota "New quota GB (Enter = keep)" empty
  echo " (Renewing resets the traffic used.)"
  if new=$(wg_renew "$PROTO" "$REPLY_USER" "$((10#$days))" "$REPLY_QUOTA") && [[ "$new" =~ ^[0-9]+$ ]]; then
    tg_send "<b>[ WireGuard RENEWED ]</b>%0AUsername: <code>${REPLY_USER}</code>%0ANew expiry: <code>$(exp_disp "$new")</code>"
    ok "Renewed '${REPLY_USER}' until $(exp_disp "$new")."
  else
    err "Renew failed."
  fi
  pause
}

do_lock() {
  clear; ui_header "LOCK / UNLOCK WIREGUARD"
  print_table
  pick_user || { pause; return; }
  local st c
  st=$(db_get_field "$PROTO" "$REPLY_USER" status)
  if [[ "$st" == "suspended" ]]; then
    read -rp " '${REPLY_USER}' is locked. Unlock it? (y/N): " c || exit 0
    [[ "$c" =~ ^[Yy]$ ]] || return
    wg_unlock "$PROTO" "$REPLY_USER" && ok "Unlocked." || err "Unlock failed."
  else
    read -rp " Lock '${REPLY_USER}' (it stops working until unlocked)? (y/N): " c || exit 0
    [[ "$c" =~ ^[Yy]$ ]] || return
    wg_lock "$PROTO" "$REPLY_USER" && ok "Locked." || err "Lock failed."
  fi
  pause
}

do_rekey() {
  clear; ui_header "NEW WIREGUARD KEYS"
  print_table
  echo " New keys stop the old config (a leaked or shared one) at once."
  echo " The customer must import the new config."
  ui_rule
  pick_user || { pause; return; }
  local c; read -rp " Make new keys for '${REPLY_USER}'? (y/N): " c || exit 0
  [[ "$c" =~ ^[Yy]$ ]] || return
  if wg_rekey "$PROTO" "$REPLY_USER"; then
    send_tg "$REPLY_USER" "WIREGUARD NEW KEYS"
    show_account "$REPLY_USER" "WIREGUARD NEW KEYS"
  else
    err "Failed."
  fi
  pause
}

do_quota() {
  clear; ui_header "QUOTA WIREGUARD"
  print_table
  echo " At the quota the account stops; it is unlocked when the quota is"
  echo " raised, the usage reset or the account renewed."
  ui_rule
  pick_user || { pause; return; }
  local r
  ask_quota "Quota GB (0 = unlimited)"
  read -rp " Reset the traffic used to 0? (y/N): " r || exit 0
  [[ "$r" =~ ^[Yy]$ ]] && r=yes || r=no
  wg_set_quota "$PROTO" "$REPLY_USER" "$REPLY_QUOTA" "$r" && ok "Quota set." || err "Failed."
  pause
}

do_details() {
  clear; ui_header "WIREGUARD DETAILS"
  print_table
  pick_user || { pause; return; }
  show_account "$REPLY_USER" "WIREGUARD ACCOUNT"
  pause
}

do_online() {
  need_wg || return
  clear; ui_header "WIREGUARD ONLINE"
  local u ep s n=0
  printf " %-18s %-24s %s\n" "USERNAME" "FROM" "LAST HANDSHAKE"
  ui_rule
  while IFS=$'\t' read -r u ep s; do
    [[ -z "$u" ]] && continue
    printf " %-18s %-24s %ss ago\n" "$u" "$ep" "$s"
    n=$((n + 1))
  done < <(wg_online | sort)
  ui_rule
  echo " ${n} online (a handshake in the last 3 minutes)."
  pause
}

do_port() {
  need_wg || return
  clear; ui_header "WIREGUARD PORT"
  echo " Now: udp $(wg_port)"
  echo " Customers must import their config again after a change."
  ui_rule
  local p
  read -rp " New UDP port (Enter = keep) : " p || exit 0
  [[ -z "$p" ]] && return
  wg-setup port "$p"
  pause
}

menu_depth_guard || exit 0
while true; do
  clear
  ui_header "WIREGUARD PANEL"
  if wg_installed; then
    ui_kv "WireGuard" "$(systemctl is-active "$WG_SERVICE" 2>/dev/null) (udp $(wg_port))"
  else
    ui_kv "WireGuard" "not installed (option 10)" "$YELLOW"
  fi
  ui_rule
  ui_opt 1 "Create Account"
  ui_opt 2 "Trial Account"
  ui_opt 3 "Delete Account"
  ui_opt 4 "Renew Account"
  ui_opt 5 "Account Details / QR"
  ui_opt 6 "Online Now"
  ui_opt 7 "Lock / Unlock Account"
  ui_opt 8 "New Keys (leaked config)"
  ui_opt 9 "Quota / Reset Usage"
  ui_rule
  ui_opt 10 "Install / Repair WireGuard"
  ui_opt 11 "Change Port"
  ui_opt 12 "Status"
  ui_opt 13 "Uninstall WireGuard"
  ui_rule
  ui_opt 0 "Back to Main Menu"
  ui_foot
  read -rp " Select option : " opt || exit 0
  case "$opt" in
    1) do_create ;; 2) do_trial ;; 3) do_delete ;; 4) do_renew ;;
    5) do_details ;; 6) do_online ;; 7) do_lock ;; 8) do_rekey ;; 9) do_quota ;;
    10) clear; wg-setup install; pause ;;
    11) do_port ;;
    12) clear; ui_header "WIREGUARD STATUS"; wg-setup status; ui_foot; pause ;;
    13) if wg_installed; then
          read -rp " Uninstall WireGuard? Its users are disconnected. (y/N): " c || exit 0
          if [[ "$c" =~ ^[Yy]$ ]]; then
            read -rp " Also delete its accounts from the panel? (y/N): " c || exit 0
            if [[ "$c" =~ ^[Yy]$ ]]; then wg-setup uninstall --purge; else wg-setup uninstall; fi
          fi
          pause
        fi ;;
    0|x|X) menu; exit 0 ;;
    *) err "Invalid option."; sleep 1 ;;
  esac
done
