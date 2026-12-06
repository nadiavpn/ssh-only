#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Website API menu (install, token, allowed IPs); see api-setup
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/common.sh

require_root

pause() { echo ""; read -n 1 -s -r -p " Press any key to continue..." || exit 0; }
installed() { [[ -f /etc/systemd/system/nadia-api.socket && -f /usr/local/lib/nadia-api/server.py ]]; }

show_example() {
  local d tok
  d=$(get_domain); tok=$(api-setup token-show)
  clear
  ui_header "API EXAMPLE"
  echo " From your website's server (never from the browser):"
  echo ""
  echo -e " ${WHITE}curl${NC}"
  printf '  curl -X POST https://%s/vps/sshvpn \\\n' "$d"
  printf '    -H "Authorization: Bearer %s" \\\n' "$tok"
  printf '    -H "Content-Type: application/json" \\\n'
  printf '    -d '\''{"username":"budi01","password":"rahasia123","expired":30,"limitip":2}'\''\n'
  echo ""
  echo -e " ${WHITE}PHP${NC}"
  printf '  $ch = curl_init("https://%s/vps/vlessall");\n' "$d"
  printf '  curl_setopt_array($ch, [CURLOPT_POST => true, CURLOPT_RETURNTRANSFER => true,\n'
  printf '    CURLOPT_HTTPHEADER => ["Authorization: Bearer %s", "Content-Type: application/json"],\n' "$tok"
  printf '    CURLOPT_POSTFIELDS => json_encode(["username" => "budi01", "expired" => 30,\n'
  printf '                                       "limitip" => 2, "kuota" => 100])]);\n'
  printf '  $res = json_decode(curl_exec($ch), true);  // $res["data"]["link"]["tls"]\n'
  ui_rule
  echo " Every endpoint: https://${d}/vps/docs/index.html"
  if ! openssl verify -untrusted /etc/haproxy/haproxy.pem /etc/haproxy/haproxy.pem >/dev/null 2>&1; then
    echo -e " ${YELLOW}The certificate is self-signed for now: use http:// until a"
    echo -e " Let's Encrypt certificate is installed (menu 15).${NC}"
  fi
  ui_foot
  pause
}

add_ip() {
  local ip
  echo " Your website server's public IP (or a network like 203.0.113.0/24)."
  echo " Tip: on that server, \"curl ifconfig.me\" shows it."
  read -rp " IP : " ip || exit 0
  [[ -n "$ip" ]] || return
  api-setup allow-add "$ip"
  pause
}

del_ip() {
  local ip
  echo " Allowed now:"; api-setup allow-list | sed 's/^/   /'
  read -rp " IP to remove : " ip || exit 0
  [[ -n "$ip" ]] || return
  api-setup allow-del "$ip"
  pause
}

menu_depth_guard || exit 0
while true; do
  clear
  api-setup status
  if installed; then
    ui_opt 1 "Repair / Update API"
    ui_opt 2 "Example (curl / PHP)"
    ui_opt 3 "New Token (the old one stops working)"
    ui_opt 4 "Add Allowed IP"
    ui_opt 5 "Remove Allowed IP"
    ui_opt 6 "Uninstall API"
  else
    echo " Lets your website create and manage accounts over HTTPS."
    ui_rule
    ui_opt 1 "Install API"
  fi
  ui_rule
  ui_opt 0 "Back to Main Menu"
  ui_foot
  read -rp " Select option : " opt || exit 0
  case "$opt" in
    1) api-setup install; pause ;;
    2) installed && show_example ;;
    3) if installed; then
         read -rp " Replace the token? Your website must use the new one. (y/N): " c || exit 0
         [[ "$c" =~ ^[Yy]$ ]] && api-setup token-new
         pause
       fi ;;
    4) installed && add_ip ;;
    5) installed && del_ip ;;
    6) if installed; then
         read -rp " Uninstall the API? (y/N): " c || exit 0
         if [[ "$c" =~ ^[Yy]$ ]]; then
           read -rp " Also delete the token and allowed IPs? (y/N): " c || exit 0
           if [[ "$c" =~ ^[Yy]$ ]]; then api-setup uninstall --purge; else api-setup uninstall; fi
         fi
         pause
       fi ;;
    0|x|X) menu; exit 0 ;;
    *) err "Invalid option."; sleep 1 ;;
  esac
done
