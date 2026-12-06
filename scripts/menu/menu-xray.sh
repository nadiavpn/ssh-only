#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Xray account panel, one per protocol
#              (menu-xray vmess|vless|trojan|shadowsocks), and the Xray
#              settings screen (menu-xray settings)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/xray.sh

require_root
db_init
PROTO="${1:-}"

pause() { echo ""; read -n 1 -s -r -p " Press any key to continue..." || exit 0; }

need_xray() {
  xr_installed && return 0
  warn "Xray is not installed yet: menu -> 16 (Xray Settings) -> 1 (Install)."
  pause; return 1
}

exp_disp() { date -d "@$1" +"%Y-%m-%d %H:%M:%S"; }
ip_disp() { [[ "$1" == "0" ]] && echo "Unlimited" || echo "$1"; }

list_rows() {
  db_query "SELECT username, datetime(expired_at,'unixepoch','localtime'), limit_ip,
                   CASE WHEN status='suspended' AND note='locked' THEN 'locked'
                        WHEN status='suspended' AND note='quota' THEN 'quota'
                        WHEN status='suspended' AND note LIKE 'iplimit-until:%' THEN 'iplimit'
                        ELSE status END,
                   printf('%.1f/%s', used_bytes / 1073741824.0,
                          CASE WHEN quota_bytes > 0 THEN quota_bytes / 1073741824 ELSE '-' END)
            FROM accounts WHERE protocol='${PROTO}' AND status!='deleted'
            ORDER BY username;"
}

print_table() {
  local u e ip s q n=0
  printf " %-16s %-19s %-5s %-8s %s\n" "USERNAME" "EXPIRED" "LIMIT" "STATUS" "GB USED/QUOTA"
  ui_rule
  while IFS='|' read -r u e ip s q; do
    [[ -z "$u" ]] && continue
    printf " %-16s %-19s %-5s %-8s %s\n" "$u" "$e" "$ip" "$s" "$q"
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
    if ! valid_username "$u"; then err "Username 3-32 chars: letters, numbers, underscore."; continue; fi
    # Case-insensitive, as Xray compares them ("Alice" and "alice" clash).
    if xr_user_taken "$PROTO" "$u"; then err "Username '$u' already exists in $(xr_label "$PROTO")."; continue; fi
    break
  done
  REPLY_USER="$u"
}

ask_secret() {
  local s kind="UUID"
  [[ "$PROTO" == trojan || "$PROTO" == shadowsocks ]] && kind="Password"
  while true; do
    read -rp " ${kind} (Enter = random) : " s || exit 0
    [[ -z "$s" ]] && s=$(xr_new_secret "$PROTO")
    if ! xr_valid_secret "$PROTO" "$s"; then
      if [[ "$kind" == "UUID" ]]; then err "UUID format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx (lowercase)."
      else err "Password: ${PASSWORD_RULE}."; fi
      continue
    fi
    if xr_secret_taken "$PROTO" "$s"; then err "That ${kind} is already used."; continue; fi
    break
  done
  REPLY_SECRET="$s"
}

show_account() {
  local u="$1" title="$2" s e ip
  s=$(db_get_field "$PROTO" "$u" secret); e=$(db_get_field "$PROTO" "$u" expired_at)
  ip=$(db_get_field "$PROTO" "$u" limit_ip)
  clear
  xr_print_cli "$PROTO" "$u" "$s" "$(ip_disp "$ip")" "$(exp_disp "$e")" "$title"
}

do_create() {
  need_xray || return
  clear; ui_header "CREATE $(xr_label "$PROTO" | tr a-z A-Z) ACCOUNT"
  local limit days exp
  ask_user; ask_secret
  while true; do read -rp " Limit IP (0 = unlimited) : " limit || exit 0; valid_number "$limit" && break; err "Number only."; done
  while true; do read -rp " Expired (days) : " days || exit 0; valid_days "$days" && break; err "Days must be 1-3650."; done
  ask_quota "Quota GB (0 = unlimited)"
  exp=$(( $(date +%s) + 10#$days * 86400 ))
  if ! xr_create_at "$PROTO" "$REPLY_USER" "$REPLY_SECRET" "$limit" "$exp" \
         "ip=$((10#$limit)) days=$((10#$days)) quota=$((10#$REPLY_QUOTA))GB" "$REPLY_QUOTA"; then
    err "Account not created."; pause; return
  fi
  tg_send "$(xr_tg_text "$PROTO" "$REPLY_USER" "$REPLY_SECRET" "$(ip_disp "$((10#$limit))")" "$(exp_disp "$exp")" "$(xr_label "$PROTO" | tr a-z A-Z) ACCOUNT")"
  show_account "$REPLY_USER" "$(xr_label "$PROTO" | tr a-z A-Z) ACCOUNT CREATED"
  pause
}

do_trial() {
  need_xray || return
  clear; ui_header "$(xr_label "$PROTO" | tr a-z A-Z) TRIAL"
  local duration limit secs exp u s
  while true; do read -rp " Expired (60m/2h/1d) : " duration || exit 0; valid_duration "$duration" && break; err "Format: 60m, 2h, 1d."; done
  while true; do read -rp " Limit IP (0 = unlimited) : " limit || exit 0; valid_number "$limit" && break; err "Number only."; done
  u="trial$(gen_pass 6)"; s=$(xr_new_secret "$PROTO")
  secs=$(duration_to_seconds "$duration"); exp=$(( $(date +%s) + secs ))
  if ! xr_create_at "$PROTO" "$u" "$s" "$limit" "$exp" "trial ${duration}"; then
    err "Trial not created."; pause; return
  fi
  tg_send "$(xr_tg_text "$PROTO" "$u" "$s" "$(ip_disp "$((10#$limit))")" "$(exp_disp "$exp")" "$(xr_label "$PROTO" | tr a-z A-Z) TRIAL")"
  show_account "$u" "$(xr_label "$PROTO" | tr a-z A-Z) TRIAL CREATED"
  pause
}

pick_user() {
  local u
  read -rp " Username : " u || exit 0
  if ! valid_username "$u" || ! db_account_exists "$PROTO" "$u"; then err "User not found."; return 1; fi
  REPLY_USER="$u"
}

do_delete() {
  clear; ui_header "DELETE $(xr_label "$PROTO" | tr a-z A-Z) ACCOUNT"
  print_table
  pick_user || { pause; return; }
  local c; read -rp " Delete '${REPLY_USER}'? (y/N): " c || exit 0
  [[ "$c" =~ ^[Yy]$ ]] || { warn "Cancelled."; pause; return; }
  if xr_delete "$PROTO" "$REPLY_USER"; then
    tg_send "<b>[ $(xr_label "$PROTO") DELETED ]</b>%0AUsername: <code>${REPLY_USER}</code>"
    ok "'${REPLY_USER}' deleted."
  else
    err "Delete failed."
  fi
  pause
}

do_renew() {
  clear; ui_header "RENEW $(xr_label "$PROTO" | tr a-z A-Z) ACCOUNT"
  print_table
  pick_user || { pause; return; }
  local days new
  while true; do read -rp " Add days : " days || exit 0; valid_days "$days" && break; err "Days must be 1-3650."; done
  ask_quota "New quota GB (Enter = keep)" empty
  echo " (Renewing resets the traffic used.)"
  if new=$(xr_renew "$PROTO" "$REPLY_USER" "$((10#$days))" "$REPLY_QUOTA") && [[ "$new" =~ ^[0-9]+$ ]]; then
    tg_send "<b>[ $(xr_label "$PROTO") RENEWED ]</b>%0AUsername: <code>${REPLY_USER}</code>%0ANew expiry: <code>$(exp_disp "$new")</code>"
    ok "Renewed '${REPLY_USER}' until $(exp_disp "$new")."
  else
    err "Renew failed."
  fi
  pause
}

do_lock() {
  clear; ui_header "LOCK / UNLOCK $(xr_label "$PROTO" | tr a-z A-Z)"
  print_table
  pick_user || { pause; return; }
  local st c
  st=$(db_get_field "$PROTO" "$REPLY_USER" status)
  if [[ "$st" == "suspended" ]]; then
    read -rp " '${REPLY_USER}' is locked. Unlock it? (y/N): " c || exit 0
    [[ "$c" =~ ^[Yy]$ ]] || return
    xr_unlock "$PROTO" "$REPLY_USER" && ok "Unlocked." || err "Unlock failed."
  else
    read -rp " Lock '${REPLY_USER}' (it stops working until unlocked)? (y/N): " c || exit 0
    [[ "$c" =~ ^[Yy]$ ]] || return
    xr_lock "$PROTO" "$REPLY_USER" && ok "Locked." || err "Lock failed."
  fi
  pause
}

do_quota() {
  clear; ui_header "QUOTA $(xr_label "$PROTO" | tr a-z A-Z)"
  print_table
  echo " Traffic is counted every minute; at the quota the account is"
  echo " locked until the quota is raised, the usage reset or it is renewed."
  ui_rule
  pick_user || { pause; return; }
  local r
  ask_quota "Quota GB (0 = unlimited)"
  read -rp " Reset the traffic used to 0? (y/N): " r || exit 0
  [[ "$r" =~ ^[Yy]$ ]] && r=yes || r=no
  xr_set_quota "$PROTO" "$REPLY_USER" "$REPLY_QUOTA" "$r" && ok "Quota set." || err "Failed."
  pause
}

do_list() {
  clear; ui_header "$(xr_label "$PROTO" | tr a-z A-Z) ACCOUNTS"
  print_table
  pause
}

do_details() {
  clear; ui_header "$(xr_label "$PROTO" | tr a-z A-Z) DETAILS"
  print_table
  pick_user || { pause; return; }
  show_account "$REPLY_USER" "$(xr_label "$PROTO" | tr a-z A-Z) ACCOUNT"
  pause
}

# Client addresses per account over the last 5 minutes of the access log.
do_logins() {
  clear; ui_header "$(xr_label "$PROTO" | tr a-z A-Z) LOGINS (last 5 min)"
  if [[ ! -s "$XR_ACCESS_LOG" ]]; then warn "No Xray access log yet."; pause; return; fi
  local win cutoff upto
  win=$(xr_log_window 300); cutoff="${win%|*}"; upto="${win#*|}"
  tail -n 50000 "$XR_ACCESS_LOG" | awk -v c="$cutoff" -v t="$upto" -v p="@${PROTO}" '
    $3 == "from" && $5 == "accepted" && ($1 " " substr($2, 1, 8)) >= c && ($1 " " substr($2, 1, 8)) <= t {
      ip = $4; sub(/^(tcp|udp):/, "", ip); sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip)
      em = ""; for (i = 6; i <= NF; i++) if ($i == "email:") em = $(i + 1)
      n = length(p)
      if (em != "" && substr(em, length(em) - n + 1) == p) { u = substr(em, 1, length(em) - n); print u, ip }
    }' | sort -u | awk '
      { ips[$1] = ips[$1] " " $2; c[$1]++ }
      END { for (u in c) printf " %-18s %2d IP:%s\n", u, c[u], ips[u] }' | sort
  ui_rule
  echo " 127.0.0.1 = SlowDNS or a local test. Limit IP locks an account"
  echo " for 15 min when it is seen from more addresses than allowed."
  pause
}

proto_menu() {
  local opt
  # Once: the loop below does not stack processes.
  menu_depth_guard || exit 0
  while true; do
    clear
    ui_header "$(xr_label "$PROTO" | tr a-z A-Z) PANEL"
    if xr_installed; then
      ui_kv "Xray" "$(systemctl is-active xray 2>/dev/null)"
    else
      ui_kv "Xray" "not installed (menu 16)" "$YELLOW"
    fi
    ui_rule
    ui_opt 1 "Create Account"
    ui_opt 2 "Trial Account"
    ui_opt 3 "Delete Account"
    ui_opt 4 "Renew Account"
    ui_opt 5 "List Accounts"
    ui_opt 6 "Account Details / Links"
    ui_opt 7 "Check Login (live)"
    ui_opt 8 "Lock / Unlock Account"
    ui_opt 9 "Quota / Reset Usage"
    ui_rule
    ui_opt 0 "Back to Main Menu"
    ui_foot
    read -rp " Select option : " opt || exit 0
    case "$opt" in
      1) do_create ;; 2) do_trial ;; 3) do_delete ;; 4) do_renew ;;
      5) do_list ;; 6) do_details ;; 7) do_logins ;; 8) do_lock ;; 9) do_quota ;;
      0|x|X) menu; exit 0 ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

# ---- SETTINGS ----
set_reality_sni() {
  need_xray || return
  clear; ui_header "REALITY SNI"
  echo " Current: $(xr_reality_sni_list)"
  ui_rule
  echo " Clients put one of these names as SNI."
  echo " TLS on 443 with one of these names goes to Xray first; SSH or WS"
  echo " clients using the same name are passed on by Xray and still work,"
  echo " but they then depend on Xray (a restart of Xray drops them too)."
  echo " So prefer a name your SSH customers do not use as their SNI."
  echo " Separate several names with spaces."
  ui_rule
  local sni h bad=0 names
  read -rp " New SNI list (Enter = keep) : " sni || exit 0
  [[ -z "$sni" ]] && return
  sni=$(tr ',' ' ' <<<"$sni" | tr -s ' ' | sed 's/^ //; s/ $//' | tr 'A-Z' 'a-z')
  # An array, not a word loop: "*" must not expand into file names.
  read -ra names <<<"$sni"
  (( ${#names[@]} > 0 )) || return
  for h in "${names[@]}"; do xr_valid_host "$h" || { err "Not a host name: $h"; bad=1; }; done
  (( bad )) && { pause; return; }
  local old; old=$(xr_reality_sni_list)
  if ! xr_reality_write "$(xr_reality_get PRIVATE_KEY)" "$(xr_reality_get PUBLIC_KEY)" \
         "$(xr_reality_get SHORT_ID)" "$sni"; then
    err "Could not save the settings."; pause; return
  fi
  if xr_sync && /usr/local/sbin/haproxy-cfg; then
    ok "REALITY SNI: ${sni}"
  else
    err "Applying failed; restoring: ${old}"
    xr_reality_write "$(xr_reality_get PRIVATE_KEY)" "$(xr_reality_get PUBLIC_KEY)" \
      "$(xr_reality_get SHORT_ID)" "$old"
    xr_sync; /usr/local/sbin/haproxy-cfg
  fi
  pause
}

# The bug host of the Onering links (lib/xray.sh). Links already handed out
# keep theirs; only links shown from now on change.
set_onering_bug() {
  clear
  ui_header "ONERING BUG HOST"
  echo " Onering links (VMess, VLESS, Trojan; WS TLS 443) are for the Onering"
  echo " build of v2rayNG. The app connects to the bug host and uses the SNI"
  echo " onering:$(get_domain):<bug host>. The domain must be on Cloudflare"
  echo " (proxied, orange cloud) with WebSockets enabled."
  ui_rule
  ui_kv "Now" "$(xr_onering_bug)"
  local b
  read -rp " New bug host (Enter = keep, - = default) : " b || exit 0
  [[ -z "$b" ]] && return
  if [[ "$b" == "-" ]]; then
    rm -f "$XR_ONERING_FILE"; ok "Bug host: ${XR_ONERING_DEFAULT} (default)"; pause; return
  fi
  b="${b,,}"
  xr_valid_host "$b" || { err "Not a host name: $b"; pause; return; }
  ( umask 022; printf '%s\n' "$b" >"${XR_ONERING_FILE}.new" ) && mv -f "${XR_ONERING_FILE}.new" "$XR_ONERING_FILE" \
    && ok "Bug host: ${b}" || err "Could not save it."
  pause
}

settings_menu() {
  local opt c
  menu_depth_guard || exit 0
  while true; do
    clear
    ui_header "XRAY SETTINGS"
    if xr_installed; then
      ui_kv "Xray"     "$(systemctl is-active xray 2>/dev/null) ($("$XR_BIN" version 2>/dev/null | head -1 | awk '{print $2}'))"
      ui_kv "REALITY"  "$(xr_reality_sni_list)"
      ui_kv "PublicKey" "$(xr_reality_get PUBLIC_KEY)"
      ui_kv "ShortId"  "$(xr_reality_get SHORT_ID)"
      ui_kv "Onering"  "bug $(xr_onering_bug)"
    else
      ui_kv "Xray" "not installed" "$YELLOW"
    fi
    ui_rule
    ui_opt 1 "Install / Repair Xray"
    ui_opt 2 "Change REALITY SNI"
    ui_opt 3 "Status"
    ui_opt 4 "Restart Xray (drops Xray users)"
    ui_opt 5 "Onering bug host"
    ui_rule
    ui_opt 0 "Back to Main Menu"
    ui_foot
    read -rp " Select option : " opt || exit 0
    case "$opt" in
      1) clear; xray-setup install; pause ;;
      2) set_reality_sni ;;
      3) clear; xray-setup status; pause ;;
      4) read -rp " Restart Xray now? (y/N): " c || exit 0
         [[ "$c" =~ ^[Yy]$ ]] && { systemctl restart xray && ok "Xray restarted." || err "Restart failed."; }
         pause ;;
      5) set_onering_bug ;;
      0|x|X) menu; exit 0 ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

case "$PROTO" in
  vmess|vless|trojan|shadowsocks) proto_menu ;;
  settings) settings_menu ;;
  *) echo "Usage: menu-xray vmess|vless|trojan|shadowsocks|settings"; exit 2 ;;
esac
