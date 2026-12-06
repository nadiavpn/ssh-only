#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SSH Only Management System Main Menu
# Supported: Debian 11/12/13 and Ubuntu 20.04/22.04/24.04/26.04
# ========================================================

[[ -f /usr/local/sbin/lib/db.sh ]] && . /usr/local/sbin/lib/db.sh && db_init 2>/dev/null
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
# acc_locked (Account Cleaner).
[[ -f /usr/local/sbin/lib/account.sh ]] && . /usr/local/sbin/lib/account.sh

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }

# Colours come from lib/common.sh (RED/GREEN/YELLOW/CYAN/WHITE). Only the two
# that this file actually formats by hand are defined here; the rest were
# unused leftovers that shellcheck flagged on every run.

delall() {
    clear
    line
    echo -e "${WHITE}  PURGE ALL RECOVERY (deleted/expired) ACCOUNTS${NC}"
    line
    echo ""
    echo -e "${YELLOW}WARNING: This permanently removes all soft-deleted/expired${NC}"
    echo -e "${YELLOW}account records from the database. They cannot be recovered.${NC}"
    echo ""

    local total
    total=$(db_query "SELECT COUNT(*) FROM accounts WHERE status IN ('deleted','expired');" 2>/dev/null)
    total=${total:-0}

    if [[ "$total" -eq 0 ]]; then
        warn "No recoverable (deleted/expired) accounts found."
        line
        read -n 1 -s -r -p "Press any key to return to menu..."
        menu
        return 0
    fi

    echo -e "Recoverable records to purge: ${RED}${total}${NC}"
    db_query "SELECT protocol||'  '||username||'  ('||status||')'
              FROM accounts WHERE status IN ('deleted','expired') ORDER BY protocol;" \
      | while read -r row; do echo -e "  ${GREEN}-${NC} $row"; done
    line
    read -rp $'\e[1;31mPurge ALL these records permanently? (yes/NO): \e[0m' confirm
    case "$confirm" in
        yes|YES|Yes)
            # Under the account lock: a renewal or recovery running now
            # must not lose its row half-way (its Unix user would then
            # never expire).
            purge() {
                db_exec "DELETE FROM accounts WHERE status IN ('deleted','expired');" || return 1
                db_exec "DELETE FROM wg_peers WHERE username NOT IN
                           (SELECT username FROM accounts WHERE protocol='wireguard');"
                db_audit "purge_recovery" "" "" "count=${total}"
            }
            if acc_locked purge; then ok "Purged ${total} recovery records."
            else err "Purge failed (another account change is running?); try again."; fi
            ;;
        *) warn "Cancelled. Nothing was purged." ;;
    esac
    line
    read -n 1 -s -r -p "Press any key to return to menu..."
    menu
}

vnstat_bytes() {
  # Traffic of today / yesterday / this month on the network cards (VPN
  # tunnels and test interfaces left out: their traffic also crosses a card).
  if ! command -v jq >/dev/null 2>&1 || ! command -v vnstat >/dev/null 2>&1; then
    echo "N/A|N/A|N/A"; return
  fi
  local sums
  # vnstat 2 says "day"/"month", vnstat 1 "days"/"months".
  sums=$(vnstat --json 2>/dev/null | jq -r \
      --argjson y "$(date +%-Y)" --argjson m "$(date +%-m)" --argjson d "$(date +%-d)" \
      --argjson yy "$(date -d yesterday +%-Y)" --argjson ym "$(date -d yesterday +%-m)" \
      --argjson yd "$(date -d yesterday +%-d)" '
    def bytes: (.rx // 0) + (.tx // 0);
    def sum(f): [ .[] | f ] | add // 0;
    [.interfaces[]? | select(.name | test("^(lo|tun|tap|vnt|veth|docker|br-|wg)") | not)]
    | . as $ifs
    | ($ifs | sum([(.traffic.day // .traffic.days // [])[]
                   | select(.date.year == $y and .date.month == $m and .date.day == $d) | bytes] | add // 0)) as $t
    | ($ifs | sum([(.traffic.day // .traffic.days // [])[]
                   | select(.date.year == $yy and .date.month == $ym and .date.day == $yd) | bytes] | add // 0)) as $yt
    | ($ifs | sum([(.traffic.month // .traffic.months // [])[]
                   | select(.date.year == $y and .date.month == $m) | bytes] | add // 0)) as $mt
    | "\($t)|\($yt)|\($mt)"' 2>/dev/null)
  [ -z "$sums" ] && sums="0|0|0"

  h() { awk -v b="${1:-0}" 'BEGIN{
          if (b+0 >= 1073741824)      printf "%.2f GB", b/1073741824;
          else if (b+0 >= 1048576)    printf "%.2f MB", b/1048576;
          else if (b+0 >= 1024)       printf "%.2f KB", b/1024;
          else                        printf "%d B", b+0 }'; }
  echo "$(h "${sums%%|*}")|$(h "$(cut -d'|' -f2 <<<"$sums")")|$(h "${sums##*|}")"
}

# Active only: "status != deleted" also counted expired accounts as active.
ssh1=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND status='active';" 2>/dev/null); ssh1=${ssh1:-0}

resshws=$(ssh_stack_badge)
resngx=$(svc_badge nginx)
reshap=$(svc_badge haproxy)
resovpn=$(svc_badge openvpn-server@server-tcp-1194)
ressd=$(svc_badge slowdns)
resudp=$(svc_badge zivpn)
# Xray is optional (installed from menu 11): show it only once it exists.
resxray=""
[[ -f /etc/systemd/system/xray.service ]] && resxray=$(svc_badge xray)
# NoobzVPN too (menu 5).
resnz=""
[[ -f /etc/systemd/system/noobzvpns.service ]] && resnz=$(svc_badge noobzvpns)
# And WireGuard (menu 6).
reswg=""
[[ -f /etc/systemd/system/nadia-wg.service ]] && reswg=$(svc_badge nadia-wg)
xr_count() { local n; n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$1' AND status='active';" 2>/dev/null); echo "${n:-0}"; }
resdb=$(svc_badge dropbear)
# HAProxy listening on 443 is what clients actually use for TLS; the unit can
# be "active" while its binds failed, so the port itself is what gets shown.
if ss -tlnH 2>/dev/null | grep -qE '[:.]443([[:space:]]|$)'; then
  resport443="${GREEN}[ ON ]${NC}"
else
  resport443="${RED}[ OFF ]${NC}"
fi

DOMAIN=$(cat "$AS_DOMAIN_FILE" 2>/dev/null || echo "Not Set")
up=$(uptime -p | sed 's/up //')
OS1=$(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || echo "Linux OS")
frem=$(free -h | grep "Mem:" | awk '{print $3 "/" $2}')
cpu=$(top -bn1 | grep "Cpu(s)" | awk '{print $8"% idle"}')
# IPv4 only: see get_public_ip(). The previous call returned the IPv6 address
# on this dual-stack host, which is not what a client can use.
IPVPS=$(get_public_ip); [[ -z "$IPVPS" ]] && IPVPS="N/A"
TRAFIK=$(vnstat_bytes)
ttoday=$(echo "$TRAFIK" | cut -d'|' -f1)
tyest=$(echo "$TRAFIK" | cut -d'|' -f2)
tmon=$(echo "$TRAFIK" | cut -d'|' -f3)

# ---- Screen ----
# Landscape: a wide box with the server facts in two columns, the services
# on two lines and the options in three columns. Terminals narrower than
# the box (phones held upright) get the one-column screen instead.
# ${#var} has to count characters, not bytes, for the padding below.
if locale -a 2>/dev/null | grep -qix 'c.utf-\{0,1\}8'; then LC_ALL=C.UTF-8; fi
BOX_W=78
BOX_IN=$(( BOX_W - 2 ))
B="${BICyan}"

vlen() { local s; s=$(printf '%b' "$1" | sed 's/\x1b\[[0-9;]*m//g'); printf '%s' "${#s}"; }
# fit TEXT WIDTH: TEXT padded (or cut, colours dropped) to WIDTH characters.
fit() {
  local t="$1" w="$2" n
  n=$(vlen "$t")
  if (( n > w )); then
    t=$(printf '%b' "$t" | sed 's/\x1b\[[0-9;]*m//g'); t="${t:0:w}"; n=$w
  fi
  printf '%b%*s' "$t" $(( w - n )) ""
}
# bar LEFT RIGHT [POS:CHAR ...]: a horizontal line with joints.
bar() {
  local l="$1" r="$2" s j pos; shift 2
  s=$(ui_rep '─' "$BOX_IN")
  for j in "$@"; do pos=${j%%:*}; s="${s:0:pos}${j#*:}${s:pos+1}"; done
  printf "${B}%s%s%s${NC}\n" "$l" "$s" "$r"
}
# row WIDTH TEXT [WIDTH TEXT ...]: one line of cells.
row() {
  local out="" first=1
  while (( $# >= 2 )); do
    (( first )) || out+=$(printf '%b' "${B}│${NC}")
    out+=$(fit "$2" "$1"); first=0; shift 2
  done
  printf "${B}│${NC}%s${B}│${NC}\n" "$out"
}
center() {
  local t="$1" n l; n=$(vlen "$t"); l=$(( (BOX_IN - n) / 2 ))
  row "$BOX_IN" "$(printf '%*s' "$l" "")${t}"
}
dot() {  # UNIT LABEL
  if svc_active "$1"; then printf '%b' "${GREEN}●${NC} $2"; else printf '%b' "${RED}●${NC} $2"; fi
}
kv() { printf '%b' " ${WHITE}$(printf '%-7s' "$1")${NC}${CYAN}:${NC} $2"; }
opt() { printf '%b' " ${BICyan}$(printf '%-4s' "[$1]")${NC} $2"; }
head3() { printf '%b' " ${BIWhite}$1${NC}"; }

draw_landscape() {
  local c1=38 c2=37 m1=26 m2=24 m3=24 osn s1 s2 xr api nz
  osn=$(. /etc/os-release 2>/dev/null && echo "${NAME} ${VERSION_ID}")
  # The SSH stack: Dropbear and the WS engine.
  if svc_active dropbear && svc_active ssh-ws; then s1="${GREEN}●${NC} SSH+WS"
  elif svc_active dropbear || svc_active ssh-ws; then s1="${YELLOW}●${NC} SSH+WS"
  else s1="${RED}●${NC} SSH+WS"; fi
  # HAProxy: what clients reach on 443 is its listener, not just the unit.
  if ! svc_active haproxy; then s2="${RED}●${NC} HAProxy"
  elif ss -tlnH 2>/dev/null | grep -qE '[:.]443([[:space:]]|$)'; then s2="${GREEN}●${NC} HAProxy"
  else s2="${YELLOW}●${NC} HAProxy"; fi
  xr="${YELLOW}●${NC} Xray (off)"
  [[ -n "$resxray" ]] && xr=$(dot xray "Xray")
  api="${YELLOW}●${NC} API (off)"
  [[ -f /etc/systemd/system/nadia-api.socket ]] && api=$(dot nadia-api.socket "Web API")
  nz="${YELLOW}●${NC} Noobz (off)"
  [[ -n "$resnz" ]] && nz=$(dot noobzvpns "NoobzVPN")
  wgd="${YELLOW}●${NC} WG (off)"
  [[ -n "$reswg" ]] && wgd=$(dot nadia-wg "WireGuard")
  # UDPGW: every port served (by BadVPN or ssh-ws) is green.
  local udpgw_n=0 p
  for p in 7100 7200 7300; do ss -ltnH "sport = :${p}" 2>/dev/null | grep -q . && udpgw_n=$((udpgw_n + 1)); done
  if (( udpgw_n == 3 )); then ugw="${GREEN}●${NC} UDPGW"
  elif (( udpgw_n > 0 )); then ugw="${YELLOW}●${NC} UDPGW"
  else ugw="${RED}●${NC} UDPGW"; fi

  clear
  bar "╭" "╮"
  center "${BIWhite}✦  NADIA VPN  •  SSH ONLY  ✦${NC}"
  bar "├" "┤" "${c1}:┬"
  row $c1 "$(kv OS "$osn")"        $c2 "$(kv RAM "$frem")"
  row $c1 "$(kv IP "${GREEN}${IPVPS}${NC}")" $c2 "$(kv CPU "$cpu")"
  row $c1 "$(kv Domain "${GREEN}${DOMAIN}${NC}")" $c2 "$(kv Uptime "$up")"
  bar "├" "┤" "${c1}:┴"
  row $BOX_IN "$(kv Traffic "${ttoday} today  •  ${tyest} yesterday  •  ${tmon} month")"
  row $BOX_IN "$(kv Account "SSH ${GREEN}${ssh1}${NC} • VMess ${GREEN}$(xr_count vmess)${NC} • VLESS ${GREEN}$(xr_count vless)${NC} • Trojan ${GREEN}$(xr_count trojan)${NC} • SS ${GREEN}$(xr_count shadowsocks)${NC} • Noobz ${GREEN}$(xr_count noobzvpn)${NC} • WG ${GREEN}$(xr_count wireguard)${NC}")"
  bar "├" "┤"
  row $BOX_IN " $(fit "$s1" 14) $(fit "$(dot dropbear Dropbear)" 14) $(fit "$(dot nginx Nginx)" 14) $(fit "$s2" 14) $(fit "$(dot openvpn-server@server-tcp-1194 OpenVPN)" 14)"
  row $BOX_IN " $(fit "$(dot slowdns SlowDNS)" 14) $(fit "$(dot zivpn ZiVPN)" 14) $(fit "$xr" 14) $(fit "$nz" 14) $(fit "$api" 14)"
  row $BOX_IN " $(fit "$wgd" 14) $(fit "$ugw" 14)"
  bar "├" "┤" "${m1}:┬" "$(( m1 + 1 + m2 )):┬"
  row $m1 "$(head3 "ACCOUNTS")"               $m2 "$(head3 "XRAY")"                 $m3 "$(head3 "SERVER")"
  # Numbered down each column, left to right: 1-6, 7-11, 12-17, then 18-21.
  row $m1 "$(opt 1 "SSH • UDP • SlowDNS")"    $m2 "$(opt 7 "VMess")"                $m3 "$(opt 12 "System Menu")"
  row $m1 "$(opt 2 "Bulk Create SSH")"        $m2 "$(opt 8 "VLESS")"                $m3 "$(opt 13 "Backup / Restore")"
  row $m1 "$(opt 3 "Account Cleaner")"        $m2 "$(opt 9 "Trojan")"               $m3 "$(opt 14 "Dropbear Manager")"
  row $m1 "$(opt 4 "User Checker")"           $m2 "$(opt 10 "Shadowsocks")"         $m3 "$(opt 15 "Domain & Cert")"
  row $m1 "$(opt 5 "NoobzVPN")"               $m2 "$(opt 11 "Xray Settings")"       $m3 "$(opt 16 "Website API")"
  row $m1 "$(opt 6 "WireGuard")"              $m2 ""                                $m3 "$(opt 17 "Anti-Abuse")"
  bar "├" "┤" "${m1}:┴" "$(( m1 + 1 + m2 )):┴"
  row $BOX_IN "$(opt 18 "SlowDNS")  $(opt 19 "ZiVPN")  $(opt 20 "Banner")  $(opt 21 "Update")  $(opt x "Exit")"
  bar "╰" "╯"
}

draw_portrait() {
  ui_header "NADIA VPN SSH ONLY"
  ui_kv "OS"       "$OS1"
  ui_kv "IP"       "$IPVPS"
  ui_kv "Domain"   "$DOMAIN"
  ui_kv "Uptime"   "$up"
  ui_kv "RAM"      "$frem"
  ui_kv "CPU"      "$cpu"
  ui_kv "Traffic"  "$ttoday / $tyest / $tmon  (day/yest/mon)"
  ui_rule
  # One SSH account covers every transport (ZiVPN uses the same password).
  printf " ${WHITE}%-12s${NC} ${CYAN}:${NC} ${GREEN}%s${NC} active ${WHITE}(SSH • UDP • SlowDNS)${NC}\n" "Accounts" "$ssh1"
  if [[ -n "$resxray" ]]; then
    printf " ${WHITE}%-12s${NC} ${CYAN}:${NC} VMess ${GREEN}%s${NC} • VLESS ${GREEN}%s${NC} • Trojan ${GREEN}%s${NC} • SS ${GREEN}%s${NC}\n" \
      "Xray" "$(xr_count vmess)" "$(xr_count vless)" "$(xr_count trojan)" "$(xr_count shadowsocks)"
  fi
  [[ -n "$resnz" ]] && printf " ${WHITE}%-12s${NC} ${CYAN}:${NC} ${GREEN}%s${NC} active\n" "NoobzVPN" "$(xr_count noobzvpn)"
  [[ -n "$reswg" ]] && printf " ${WHITE}%-12s${NC} ${CYAN}:${NC} ${GREEN}%s${NC} active\n" "WireGuard" "$(xr_count wireguard)"
  ui_rule
  # One service per line: the labels are already indented by lib/common.sh, so
  # they line up under the header like every other value on this screen.
  ui_label "SERVICES"
  ui_status "SSH + WS"  "$resshws"
  ui_status "Dropbear"  "$resdb"
  ui_status "Nginx"     "$resngx"
  ui_status "HAProxy"   "$reshap"
  ui_status "HAProxy 443" "$resport443"
  ui_status "OpenVPN"   "$resovpn"
  ui_status "SlowDNS"   "$ressd"
  ui_status "UDP ZiVPN" "$resudp"
  [[ -n "$resxray" ]] && ui_status "Xray" "$resxray"
  [[ -n "$resnz" ]] && ui_status "NoobzVPN" "$resnz"
  [[ -n "$reswg" ]] && ui_status "WireGuard" "$reswg"
  ui_rule
  ui_label "ACCOUNTS"
  ui_opt 1  "SSH • UDP • SlowDNS Panel"
  ui_opt 2  "Auto Bulk Create (SSH)"
  ui_opt 3  "Account Cleaner"
  ui_opt 4  "User Checker"
  ui_opt 5  "NoobzVPN"
  ui_opt 6  "WireGuard"
  ui_rule
  ui_label "XRAY (WS • REALITY)"
  ui_opt 7  "VMess"
  ui_opt 8  "VLESS"
  ui_opt 9  "Trojan"
  ui_opt 10 "Shadowsocks"
  ui_opt 11 "Xray Settings (install / REALITY)"
  ui_rule
  ui_label "SERVER"
  ui_opt 12 "System Menu"
  ui_opt 13 "Backup / Restore"
  ui_opt 14 "Dropbear Manager"
  ui_opt 15 "Domain & Certificate"
  ui_opt 16 "Website API (token / allowed IPs)"
  ui_opt 17 "Anti-Abuse (Auto Ban IP)"
  ui_rule
  ui_label "SERVICES & UPDATES"
  ui_opt 18 "SlowDNS (SSH over DNS)"
  ui_opt 19 "UDP Custom (ZiVPN)"
  ui_opt 20 "Banner SSH"
  ui_opt 21 "Update Script"
  ui_rule
  ui_opt x "Exit"
  ui_foot
}

cols=$(tput cols 2>/dev/null); [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
if (( cols >= BOX_W )); then
  draw_landscape
else
  clear
  draw_portrait
fi

# Bounded input: when the menu runs without a terminal (or stdin is closed),
# "read" returns immediately with end-of-file and an empty answer. Recursing on
# that turns into an endless loop of processes: this is exactly how the menu
# spawned 500 copies of itself and exhausted the server so that no SSH session
# could start. End-of-file now exits instead.
if ! read -rp " Select Option : " mm; then
    clear
    echo " No input available (stdin closed). Exiting."
    exit 0
fi
case $mm in
1) clear ; menu-ssh ;;
2) clear ; add-bulk ;;
3) clear ; delall ;;
4) clear ; cek-user ;;
5) clear ; menu-noobz ;;
6) clear ; menu-wg ;;
7) clear ; menu-xray vmess ;;
8) clear ; menu-xray vless ;;
9) clear ; menu-xray trojan ;;
10) clear ; menu-xray shadowsocks ;;
11) clear ; menu-xray settings ;;
12) clear ; menu-system ;;
13) clear ; menu-backup ;;
14) clear ; menu-dropbear ;;
15) clear ; menu-host ;;
16) clear ; menu-api ;;
17) clear ; menu-ipban ;;
18) clear ; menu-slowdns ;;
19) clear ; menu-udpcustom ;;
20) clear ; menu-banner ;;
21) clear ; menu-update ;;
x|X) clear ; exit 0 ;;
*) echo "Invalid option, please try again." ; sleep 1 ; menu ;;
esac
