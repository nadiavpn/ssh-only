#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Service status overview + interactive control
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/common.sh

ROWS=(
  "haproxy|HAProxy (entry)|80, 443"
  "nginx|Nginx (router)|81*"
  "dropbear|Dropbear SSH|90, 109, 143"
  "ssh-ws|SSH WebSocket|8888, udpgw 7300"
  "slowdns|SlowDNS (DNSTT)|53, 5300 udp"
  "badvpn@7100|BadVPN UDPGW|7100 local"
  "badvpn@7200|BadVPN UDPGW|7200 local"
  "badvpn@7300|BadVPN UDPGW|7300 local"
  "badvpn|BadVPN UDPGW (old)|7300 local"
  "zivpn|UDP Custom (ziVPN)|udp"
  "xray|Xray core|80, 443 (via HAProxy)"
  "noobzvpns|NoobzVPN|2086, 2087 (default)"
  "nadia-wg|WireGuard|udp 51820 (default)"
  "sshd|OpenSSH|22, 3303, 222, 2269, 777, 444, 555, 999"
  "ssh|OpenSSH (debian unit)|-"
  "openvpn-server@server-tcp-1194|OpenVPN TCP|1194"
  "openvpn-server@server-udp-25000|OpenVPN UDP|25000"
  "squid|Squid Proxy|3128"
  "vnstat|vnStat (bandwidth)|-"
  "rsyslog|rsyslog (auth.log)|-"
  "net-guard|Net guard (nftables)|8081, 7100-7300 local"
  "autoexpire.timer|Auto-expire (timer)|-"
  "limit-ip-ssh.timer|SSH ip-limit (timer)|-"
  "backup.timer|Backup (timer)|-"
  "fixlog.timer|Log cleanup (timer)|-"
  "clean.timer|Cache clean (timer)|-"
)

# nftables.service is not listed: this project does not use it, and
# starting it runs /etc/nftables.conf's "flush ruleset", which deletes
# net-guard's table (opening 8081/7100-7300) and fail2ban's bans. net-guard is
# critical because stopping it removes those rules.
is_critical() {
  case "$1" in
    sshd|ssh|haproxy|nginx|dropbear|ssh-ws|net-guard) return 0 ;;
    *) return 1 ;;
  esac
}

unit_file() { case "$1" in *.*) echo "$1" ;; *) echo "$1.service" ;; esac; }

unit_installed() {
  local uf; uf="$(unit_file "$1")"
  systemctl list-unit-files "$uf" >/dev/null 2>&1 \
    && systemctl list-unit-files "$uf" 2>/dev/null | grep -q "${uf%.*}"
}

declare -a IDX
COUNT=0
show_status() {
  clear
  ui_header "SERVICE STATUS & CONTROL"
  printf " ${BIWhite}%-3s %-22s %-9s %s${NC}\n" "NO" "SERVICE" "STATUS" "PORT"
  ui_rule
  local i=0 up=0 down=0 row unit label port badge
  IDX=()
  for row in "${ROWS[@]}"; do
    IFS='|' read -r unit label port <<< "$row"
    # 7300 is usually served by ssh-ws (udpgw-setup then leaves
    # badvpn@7300 disabled); the old single unit only on older installs.
    case "$unit" in
      badvpn@7300) systemctl is-enabled --quiet "$unit" 2>/dev/null || continue ;;
      badvpn) [[ -f /etc/systemd/system/badvpn.service ]] || continue ;;
    esac
    if ! unit_installed "$unit"; then
      case "$unit" in
        autoexpire*|backup*|fixlog*|limit-ip-*|xray|noobzvpns|nadia-wg) continue ;;
      esac
    fi
    ((i++))
    IDX[$i]="$row"
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
      badge="${GREEN}[ ON ]${NC} "; ((up++))
    else
      badge="${RED}[ OFF ]${NC}"; ((down++))
    fi
    printf " ${BICyan}%2s${NC}  ${WHITE}%-22s${NC} %b  ${CYAN}%s${NC}\n" "$i" "$label" "$badge" "$port"
  done
  COUNT=$i
  ui_rule
  ui_status "SSH stack" "$(ssh_stack_badge)  ${CYAN}(dropbear + ssh-ws)${NC}"
  ui_rule
  echo -e " Active ${GREEN}${up}${NC}   Inactive ${RED}${down}${NC}    ${CYAN}* internal (127.0.0.1)${NC}"
  ui_foot
}

confirm_critical() {
  local unit="$1" action="$2" c
  is_critical "$unit" || return 0
  echo ""
  warn "'${unit}' is critical; ${action} may cut SSH access."
  read -rp " Type YES to proceed: " c
  [[ "$c" == "YES" ]] && return 0
  warn "Cancelled."; sleep 1; return 1
}

manage() {
  local entry="$1" unit label port st en
  IFS='|' read -r unit label port <<< "$entry"
  while true; do
    clear
    ui_header "MANAGE SERVICE"
    st=$(systemctl is-active   "$unit" 2>/dev/null || echo unknown)
    en=$(systemctl is-enabled  "$unit" 2>/dev/null || echo unknown)
    ui_kv "Service" "$label" "$CYAN"
    ui_kv "Unit"    "$(unit_file "$unit")"
    ui_kv "Active"  "$st" "$([[ "$st" == active ]] && echo "$GREEN" || echo "$RED")"
    ui_kv "OnBoot"  "$en"
    ui_rule
    ui_opt 1 "Start"
    ui_opt 2 "Stop"
    ui_opt 3 "Restart"
    ui_opt 4 "Enable + Start (auto-start on boot)"
    ui_opt 5 "Disable + Stop"
    ui_opt 6 "View recent logs"
    ui_rule
    ui_opt 0 "Back"
    ui_foot
    # No input (stdin closed): leave instead of looping every second.
    read -rp " Select action : " a || return 0
    case "$a" in
      1) if systemctl start "$unit" 2>/dev/null; then ok "Started ${label}."; else err "Failed to start."; fi; sleep 1 ;;
      3) # HAProxy reloads without dropping anyone; a restart of a critical
         # service ends every customer's session on it.
         if [[ "$unit" == haproxy ]]; then
           if systemctl reload haproxy 2>/dev/null; then ok "Reloaded ${label} (nobody disconnected)."; else err "Failed to reload."; fi; sleep 1
         elif confirm_critical "$unit" "restart"; then
           if systemctl restart "$unit" 2>/dev/null; then ok "Restarted ${label}."; else err "Failed to restart."; fi; sleep 1
         fi ;;
      4) if systemctl enable --now "$unit" 2>/dev/null; then ok "Enabled + started ${label}."; else err "Failed to enable."; fi; sleep 1 ;;
      2) if confirm_critical "$unit" "stop"; then
           if systemctl stop "$unit" 2>/dev/null; then ok "Stopped ${label}."; else err "Failed to stop."; fi; sleep 1
         fi ;;
      5) if confirm_critical "$unit" "disable"; then
           if systemctl disable --now "$unit" 2>/dev/null; then ok "Disabled + stopped ${label}."; else err "Failed to disable."; fi; sleep 1
         fi ;;
      6) clear; ui_header "LOGS: ${label}"
         journalctl -u "$unit" -n 30 --no-pager 2>/dev/null || warn "No logs available."
         ui_back ;;
      0|x|X) return 0 ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

while true; do
  show_status
  echo -e " ${WHITE}Enter a service NO to manage  |  r refresh  |  0 back${NC}"
  read -rp " Select : " sel || { clear; exit 0; }
  case "$sel" in
    r|R) continue ;;
    0|x|X) clear; exec menu-system ;;
    ''|*[!0-9]*) err "Invalid option."; sleep 1 ;;
    *)
      if (( sel >= 1 && sel <= COUNT )); then
        manage "${IDX[$sel]}"
      else
        err "Number out of range."; sleep 1
      fi ;;
  esac
done
