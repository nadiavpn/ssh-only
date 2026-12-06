#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: OpenVPN customers' internet: NAT, and the same isolation as
#              WireGuard
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: ovpn-net install     write the unit, fix the UDP subnet, load the rules
#                             (installer, menu-update); safe to run again
#        ovpn-net apply       load the rules (the unit; nftables.service after
#                             its "flush ruleset")
#        ovpn-net status
#        ovpn-net uninstall
#
# OpenVPN pushes "redirect-gateway": a customer's whole traffic comes in on
# tun0 (TCP 1194) or tun1 (UDP 25000) and had nowhere to go, as nothing
# translated it to this server's address. The nftables table inet nadia_ovpn
# masquerades it, and keeps customers off this server itself, private,
# link-local and CGNAT networks (the provider's network and metadata
# address), each other, and SMTP (port 25), like WireGuard (lib/wg.sh).
#
# Both servers had the same subnet, 10.9.0.0/24: two routes to it, so the
# replies to one of them went to the other's tun device. The UDP server moves
# to 10.9.1.0/24. Its instance is restarted for that only when nobody is
# connected to it; otherwise the change waits for its next restart.
# ========================================================
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
command -v info >/dev/null 2>&1 || { info() { echo "[*] $*"; }; ok() { echo "[+] $*"; }; warn() { echo "[!] $*"; }; err() { echo "[x] $*" >&2; }; }

SELF="/usr/local/sbin/ovpn-net"
TABLE="nadia_ovpn"
UNIT="/etc/systemd/system/nadia-ovpn-net.service"
NFT_DROPIN="/etc/systemd/system/nftables.service.d/nadia-ovpn-net.conf"
OVPN_DIR="/etc/openvpn/server"
TCP_CONF="${OVPN_DIR}/server-tcp-1194.conf"
UDP_CONF="${OVPN_DIR}/server-udp-25000.conf"
UDP_UNIT="openvpn-server@server-udp-25000"
NETS="10.9.0.0/24, 10.9.1.0/24"

installed() { [[ -f "$TCP_CONF" || -f "$UDP_CONF" ]]; }

rules() {
  cat <<EOF
table inet ${TABLE}
delete table inet ${TABLE}
table inet ${TABLE} {
  chain input {
    type filter hook input priority filter - 5; policy accept;
    iifname "tun*" ip saddr { ${NETS} } ct state established,related accept
    iifname "tun*" ip saddr { ${NETS} } drop
  }
  chain forward {
    type filter hook forward priority filter - 5; policy accept;
    iifname "tun*" oifname "tun*" drop
    oifname "tun*" ct state new drop
    iifname "tun*" ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } drop
    iifname "tun*" meta l4proto != { tcp, udp, icmp } drop
    iifname "tun*" tcp dport 25 drop
    iifname "tun*" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
    oifname "tun*" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr { ${NETS} } oifname != "tun*" masquerade
  }
}
EOF
}

apply() {
  installed || return 0
  command -v nft >/dev/null 2>&1 || { err "nft is missing (apt-get install nftables)."; return 1; }
  rules | nft -f - || { err "nftables refused the OpenVPN rules."; return 1; }
  sysctl -q -w net.ipv4.ip_forward=1
}

# The UDP server on its own subnet (see the header).
fix_udp_subnet() {
  [[ -f "$UDP_CONF" ]] || return 0
  grep -q '^server 10\.9\.0\.0 255\.255\.255\.0$' "$UDP_CONF" || return 0
  sed -i 's/^server 10\.9\.0\.0 255\.255\.255\.0$/server 10.9.1.0 255.255.255.0/' "$UDP_CONF"
  systemctl is-active --quiet "$UDP_UNIT" || return 0
  local n
  n=$(udp_clients)
  if [[ "$n" == "0" ]]; then
    systemctl restart "$UDP_UNIT" && ok "OpenVPN UDP moved to 10.9.1.0/24."
  else
    warn "OpenVPN UDP moves to 10.9.1.0/24 at its next restart (connected now: ${n})."
  fi
}

# Customers connected to the UDP server, from its status file (rewritten
# every minute). Versions 2/3 list them as CLIENT_LIST rows, version 1 between
# "Common Name," and "ROUTING TABLE". A file missing or older than 3 minutes
# says nothing: "unknown", never 0.
udp_clients() {
  local f="${OVPN_DIR}/openvpn-status-udp.log"
  if [[ ! -f "$f" ]] || [[ -z "$(find "$f" -mmin -3 2>/dev/null)" ]]; then echo "unknown"; return; fi
  awk -F'[,\t]' '
    $1 == "CLIENT_LIST" { n++ }
    $1 == "Common Name" { v1 = 1; next }
    /^ROUTING TABLE/    { v1 = 0 }
    v1 && NF > 1        { n++ }
    END { print n + 0 }' "$f"
}

install_unit() {
  local changed=0 new
  new=$(cat <<EOF
[Unit]
Description=Nadia VPN SSH Only: OpenVPN customers' NAT and isolation
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF} apply
ExecStop=-/usr/sbin/nft delete table inet ${TABLE}

[Install]
WantedBy=multi-user.target
EOF
)
  if [[ "$(cat "$UNIT" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$UNIT"; changed=1; fi
  # nftables.service runs "flush ruleset" on start, reload and stop: load the
  # table again after each (as net-guard does).
  new=$(cat <<EOF
# Nadia VPN SSH Only: nftables.conf flushes every table; restore OpenVPN's NAT.
[Service]
ExecStartPost=-${SELF} apply
ExecReload=-${SELF} apply
ExecStopPost=-${SELF} apply
EOF
)
  mkdir -p "${NFT_DROPIN%/*}"
  if [[ "$(cat "$NFT_DROPIN" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$NFT_DROPIN"; changed=1; fi
  (( changed )) && systemctl daemon-reload
  systemctl enable --quiet nadia-ovpn-net.service 2>/dev/null
  return 0
}

do_install() {
  installed || { info "OpenVPN is not installed; nothing to do."; return 0; }
  if ! command -v nft >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nftables >/dev/null 2>&1 \
      || { err "apt-get could not install nftables."; return 1; }
  fi
  install_unit
  apply || return 1
  # Started (RemainAfterExit) so that "stop" removes the table.
  systemctl start nadia-ovpn-net.service 2>/dev/null
  fix_udp_subnet
  ok "OpenVPN customers reach the internet through NAT (table inet ${TABLE})."
}

do_status() {
  if nft list table inet "$TABLE" >/dev/null 2>&1; then
    ok "table inet ${TABLE} loaded"
  else
    warn "table inet ${TABLE} missing (ovpn-net install)"
  fi
  grep -H '^server ' "$TCP_CONF" "$UDP_CONF" 2>/dev/null
}

do_uninstall() {
  systemctl disable --now --quiet nadia-ovpn-net.service 2>/dev/null
  nft delete table inet "$TABLE" 2>/dev/null
  rm -f "$UNIT" "$NFT_DROPIN"
  systemctl daemon-reload
  return 0
}

case "${1:-}" in
  install)   do_install ;;
  apply)     apply ;;
  status)    do_status ;;
  uninstall) do_uninstall ;;
  *) echo "Usage: ovpn-net install | apply | status | uninstall"; exit 1 ;;
esac
