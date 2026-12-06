#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Keep internal ports off the internet and route SlowDNS's
#              second port, with one nftables table of our own
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# The ssh-ws engine opens its REST API (8081) and UDPGW (7300) on every
# interface. UDPGW is only meant for clients inside an SSH tunnel (they reach
# it as 127.0.0.1:7300), so it is dropped from anything but loopback. The
# BadVPN instances on 7100 and 7200 (udpgw-setup) listen on loopback only;
# they are listed too, in case one is ever bound wider.
#
# The API can list customers with their passwords, create or delete accounts
# and disconnect sessions. It asks for a key from other addresses but answers
# 127.0.0.1 without one, and every customer can reach 127.0.0.1 through an
# SSH tunnel (Dropbear and ZiVPN connect as root, so the user id cannot tell
# them apart). Nothing in this project uses the API, so connections to 8081
# over loopback are refused as well. Customer-facing ports are not touched.
#
# Everything lives in the table "inet ssh_only_guard": nothing else in the
# system firewall (fail2ban, the provider's rules) is read or changed.
#
#   net-guard            apply the rules (what the service runs at boot)
#   net-guard status     show the rules in force
#   net-guard check      print and validate the rules without applying them
#   net-guard flush      remove the rules until the next apply
#   net-guard install    write and enable net-guard.service, then apply
#   net-guard uninstall  disable the service and remove the rules
#
# Optional /etc/ssh-only/net-guard.conf:
#   API_ALLOW="203.0.113.7 198.51.100.0/24"   # may still reach 8081 from
#                                              # outside (the API wants a key)
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; info() { echo "[INFO] $1"; }; warn() { echo "[WARN] $1"; }; }

TABLE="ssh_only_guard"
CONF="/etc/ssh-only/net-guard.conf"
UNIT="/etc/systemd/system/net-guard.service"
SELF="/usr/local/sbin/net-guard"
# 81: nginx behind HAProxy (it expects the PROXY protocol, so a direct
# client only gets errors; HAProxy reaches it over loopback, and only HAProxy
# may: see PROXY_PORTS).
LOCAL_TCP_PORTS="81, 8081, 7100, 7200, 7300"
API_PORT=8081
# Loopback ports that take the client's address from the connection itself
# (PROXY protocol, X-Forwarded-For): HAProxy's internal frontends and Xray's
# inbounds (lib/xray.sh), and nginx on 81 (the website API's allow list
# reads the PROXY header). Only HAProxy and Xray may connect to them. A
# customer's port forward could otherwise claim any address there (the API's
# allowed IPs, Xray's Limit IP). Root is not let through either: Dropbear's
# tunnel-only sessions and ZiVPN connect as root.
PROXY_PORTS="81, 10001-10007, 10011-10013, 10031-10033, 10041-10043, 10080, 10082, 10443, 10444"
NFT_DROPIN="/etc/systemd/system/nftables.service.d/ssh-only-net-guard.conf"

[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

have_nft() { command -v nft >/dev/null 2>&1; }

# Print the API allow-list from the config, split by address family.
# Anything that is not a plain address or CIDR is rejected, so nothing from
# the config can be read as nft syntax. A typo (300.1.1.1, 1.2.3.4/33) is
# skipped too: nft would refuse the whole table over it, and after a reboot
# nothing at all would guard 8081 and the loopback ports.
api_allow() {
  local fam="$1" a API_ALLOW=""
  [[ -f "$CONF" ]] && API_ALLOW=$(grep -E '^API_ALLOW=' "$CONF" | tail -1 | cut -d= -f2- | tr -d "\"'")
  for a in $API_ALLOW; do
    if [[ "$fam" == 4 && "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then :
    elif [[ "$fam" == 6 && "$a" =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ && "$a" == *:* ]]; then :
    else continue
    fi
    if python3 -I -c 'import ipaddress, sys; ipaddress.ip_network(sys.argv[1], strict=False)' "$a" 2>/dev/null; then
      echo "$a"
    else
      echo "net-guard: API_ALLOW entry '${a}' is not a valid address; skipped" >&2
    fi
  done
}

# SlowDNS: dnstt-server binds a single -udp address, so it listens on PORT
# (53, the NS delegation target) and PORT2 (5300) is redirected to it.
slowdns_redirect() {
  local f=/etc/slowdns/slowdns.conf p1 p2
  [[ -f "$f" ]] || return 0
  p1=$(sed -n 's/^PORT=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1)
  p2=$(sed -n 's/^PORT2=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1)
  [[ -n "$p1" && -n "$p2" && "$p1" != "$p2" ]] || return 0
  echo "    udp dport ${p2} redirect to :${p1}"
}

# The numeric ids of the users allowed on PROXY_PORTS, comma-separated:
# HAProxy's (haproxy-cfg always writes "user haproxy") and Xray's. Not root
# (see PROXY_PORTS). Empty when neither exists: then nothing listens there.
proxy_uids() {
  local u ids=()
  for u in haproxy xray; do
    id -u "$u" >/dev/null 2>&1 && ids+=("$(id -u "$u")")
  done
  local IFS=,; echo "${ids[*]}"
}

ruleset() {
  local v4 v6 redir uids
  uids=$(proxy_uids)
  v4=$(api_allow 4 | paste -sd, -)
  v6=$(api_allow 6 | paste -sd, -)
  redir=$(slowdns_redirect)
  # "table; delete table" first makes the reload one atomic transaction that
  # works whether or not the table already exists.
  echo "table inet ${TABLE}"
  echo "delete table inet ${TABLE}"
  echo "table inet ${TABLE} {"
  echo "  chain input {"
  echo "    type filter hook input priority filter - 10; policy accept;"
  echo "    iifname \"lo\" accept"
  [[ -n "$v4" ]] && echo "    tcp dport 8081 ip saddr { ${v4} } accept"
  [[ -n "$v6" ]] && echo "    tcp dport 8081 ip6 saddr { ${v6} } accept"
  echo "    tcp dport { ${LOCAL_TCP_PORTS} } drop"
  echo "  }"
  # Locally made connections (customer tunnels included) leave through lo.
  echo "  chain output {"
  echo "    type filter hook output priority filter - 10; policy accept;"
  echo "    oifname \"lo\" tcp dport ${API_PORT} reject with tcp reset"
  [[ -n "$uids" ]] && echo "    oifname \"lo\" tcp dport { ${PROXY_PORTS} } meta skuid != { ${uids} } reject with tcp reset"
  echo "  }"
  if [[ -n "$redir" ]]; then
    echo "  chain prerouting {"
    echo "    type nat hook prerouting priority dstnat; policy accept;"
    echo "$redir"
    echo "  }"
  fi
  echo "}"
}

apply() {
  have_nft || { err "nft not found (apt-get install nftables)."; return 1; }
  local tmp; tmp=$(mktemp)
  ruleset >"$tmp"
  if ! nft -c -f "$tmp" 2>/dev/null; then
    err "Rules failed validation; nothing was changed:"
    nft -c -f "$tmp" 2>&1 | head -5 | sed 's/^/    /'
    rm -f "$tmp"; return 1
  fi
  nft -f "$tmp"; local rc=$?
  rm -f "$tmp"
  return $rc
}

flush() { have_nft && nft delete table inet "$TABLE" 2>/dev/null; return 0; }

install_unit() {
  # nftables.service runs "flush ruleset" on start, reload and stop, which
  # would remove this table too: put the rules back after each of them.
  mkdir -p "${NFT_DROPIN%/*}"
  cat >"$NFT_DROPIN" <<EOF
# Nadia VPN SSH Only: nftables.conf flushes every table; restore net-guard.
[Service]
ExecStartPost=-${SELF}
ExecReload=-${SELF}
ExecStopPost=-${SELF}
EOF
  cat >"$UNIT" <<EOF
[Unit]
Description=Nadia VPN SSH Only: keep the API (8081) closed and UDPGW (7100-7300) local
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF}
ExecStop=${SELF} flush

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable net-guard.service >/dev/null 2>&1
  systemctl restart net-guard.service
}

case "${1:-apply}" in
  apply)     apply ;;
  flush)     flush ;;
  status)    have_nft && nft list table inet "$TABLE" 2>/dev/null || echo "net-guard: no rules loaded" ;;
  check)     have_nft || { err "nft not found."; exit 1; }
             tmp=$(mktemp); ruleset | tee "$tmp"; nft -c -f "$tmp"; rc=$?; rm -f "$tmp"; exit $rc ;;
  install)   if install_unit && systemctl is-active --quiet net-guard.service; then
               ok "net-guard active: API 8081 closed, UDPGW 7100/7200/7300 reachable from this server only."
             else
               err "net-guard did not start: journalctl -u net-guard -n 20"; exit 1
             fi ;;
  uninstall) systemctl disable --now net-guard.service >/dev/null 2>&1; flush
             rm -f "$UNIT" "$NFT_DROPIN"; rmdir "${NFT_DROPIN%/*}" 2>/dev/null; systemctl daemon-reload ;;
  *) echo "usage: net-guard [apply|status|flush|install|uninstall]"; exit 2 ;;
esac
