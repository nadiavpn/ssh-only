#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Install, repair or remove the WireGuard server
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: wg-setup install | refresh | status | port N | sync | up | down | fw
#        | uninstall [--purge]
#   install   install wireguard-tools and qrencode, make the server key,
#             write the unit and bring the interface up with every account.
#             Safe to run again.
#   refresh   the same, only when WireGuard is installed (menu-update).
#   port N    move it to another UDP port (clients need their config again).
#   sync      make the peers match the database again.
#   up/down   what the unit runs (interface, peers, nftables table).
#   fw        load the nftables table again (nftables.service runs it after
#             its "flush ruleset", which would remove it).
#   uninstall remove it; --purge also deletes its accounts from the panel.
# WireGuard is in the kernel: bringing the interface up again keeps every
# session. Not touched: HAProxy, SSH, Xray and every other service.
# ========================================================
. /usr/local/sbin/lib/wg.sh
require_root

WG_NFT_DROPIN="/etc/systemd/system/nftables.service.d/nadia-wg.conf"

ws_dropin_text() {
  cat <<EOF
# Nadia VPN SSH Only: nftables.conf flushes every table; restore WireGuard's.
[Service]
ExecStartPost=-/usr/local/sbin/wg-setup fw
ExecReload=-/usr/local/sbin/wg-setup fw
ExecStopPost=-/usr/local/sbin/wg-setup fw
EOF
}

ws_unit_text() {
  cat <<EOF
[Unit]
Description=Nadia VPN WireGuard (${WG_IF}, udp $(wg_port))
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/wg-setup up
ExecReload=/usr/local/sbin/wg-setup up
ExecStop=/usr/local/sbin/wg-setup down

[Install]
WantedBy=multi-user.target
EOF
}

# The UDP port is free, or already ours.
ws_port_free() {
  local p="$1" owner l lo hi
  owner=$(ss -lunpH "sport = :${p}" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2)
  # The kernel's WireGuard socket has no process.
  if [[ -n "$owner" ]]; then echo "udp/${p} is used by ${owner}"; return 1; fi
  l=$(jq -r '.listen // empty' /etc/zivpn/config.json 2>/dev/null); l=${l#:}
  if [[ "$l" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
    lo=$((10#${BASH_REMATCH[1]})); hi=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
    if (( lo <= p && p <= hi )); then echo "udp/${p} is inside UDP Custom's range ${l}"; return 1; fi
  fi
  if jq -e --argjson p "$p" 'any(.inbounds[]?; .port == $p)' /usr/local/etc/xray/config.json >/dev/null 2>&1; then
    echo "udp/${p} is one of Xray's ports"; return 1
  fi
  return 0
}

ws_install() {
  local why
  if ! command -v wg >/dev/null 2>&1 || ! command -v qrencode >/dev/null 2>&1 || ! command -v nft >/dev/null 2>&1; then
    info "Installing wireguard-tools, qrencode and nftables..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends wireguard-tools qrencode nftables >/dev/null 2>&1 \
      || { err "apt-get could not install wireguard-tools."; return 1; }
  fi
  modprobe wireguard 2>/dev/null
  if ! ip link add nadia-wgcheck type wireguard 2>/dev/null; then
    err "This kernel has no WireGuard (a container VPS?): WireGuard cannot run here."; return 1
  fi
  ip link del nadia-wgcheck 2>/dev/null
  db_init
  mkdir -p "$WG_DIR"; chmod 700 "$WG_DIR"
  if [[ ! -s "$WG_KEY" ]]; then
    ( umask 077; wg genkey >"$WG_KEY" ) || { err "Could not make the server key."; return 1; }
  fi
  [[ -f "$WG_SETTINGS" ]] || echo "PORT=${WG_DEFAULT_PORT}" >"$WG_SETTINGS"
  if ! wg_running && ! why=$(ws_port_free "$(wg_port)"); then
    err "${why}. Pick another port: wg-setup port N"; return 1
  fi
  # Keep forwarding on after a reboot (OpenVPN needs it too).
  echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/90-nadia-wg.conf
  local reload=0
  if ! cmp -s <(ws_unit_text) "$WG_UNIT" 2>/dev/null; then ws_unit_text >"$WG_UNIT"; reload=1; fi
  if ! cmp -s <(ws_dropin_text) "$WG_NFT_DROPIN" 2>/dev/null; then
    mkdir -p "${WG_NFT_DROPIN%/*}"; ws_dropin_text >"$WG_NFT_DROPIN"; reload=1
  fi
  (( reload )) && systemctl daemon-reload
  systemctl enable --quiet "$WG_SERVICE" 2>/dev/null
  # "restart" would take the interface down: start, or reload when it runs.
  if systemctl is-active --quiet "$WG_SERVICE"; then
    systemctl reload "$WG_SERVICE"
  else
    systemctl start "$WG_SERVICE"
  fi
  if systemctl is-active --quiet "$WG_SERVICE" && wg_running; then
    ok "WireGuard is up: ${WG_IF}, udp $(wg_port), $(wg show "$WG_IF" peers 2>/dev/null | wc -l) peer(s)."
    info "The provider's firewall (if any) must let udp/$(wg_port) in."
  else
    err "WireGuard did not come up: journalctl -u ${WG_SERVICE} -n 20"; return 1
  fi
}

ws_port() {
  local p="$1" why
  [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1024 && 10#$p <= 65535 )) || { err "Port 1024-65535."; return 1; }
  p=$((10#$p))
  wg_installed || { err "WireGuard is not installed."; return 1; }
  [[ "$p" == "$(wg_port)" ]] && { ok "Already on udp/${p}."; return 0; }
  why=$(ws_port_free "$p") || { err "$why"; return 1; }
  echo "PORT=${p}" >"$WG_SETTINGS"
  ws_unit_text >"$WG_UNIT"; systemctl daemon-reload
  if wg set "$WG_IF" listen-port "$p"; then
    ok "WireGuard now listens on udp/${p}. Customers need their config again (new port)."
  else
    err "WireGuard refused the port."; return 1
  fi
}

ws_status() {
  if ! wg_installed; then warn "WireGuard is not installed."; return 0; fi
  ui_kv "Service"   "$(systemctl is-active "$WG_SERVICE" 2>/dev/null)"
  ui_kv "Interface" "${WG_IF} ${WG_SERVER_IP}/16"
  ui_kv "Port"      "udp $(wg_port)"
  ui_kv "Endpoint"  "$(wg_endpoint_host):$(wg_port)"
  ui_kv "Peers"     "$(wg show "$WG_IF" peers 2>/dev/null | wc -l) active account(s)"
  ui_kv "Online"    "$(wg_online | wc -l)"
  ui_kv "Firewall"  "$(nft list table inet "$WG_TABLE" >/dev/null 2>&1 && echo "table inet ${WG_TABLE} loaded" || echo missing)"
}

ws_uninstall() {
  systemctl disable --now --quiet "$WG_SERVICE" 2>/dev/null
  wg_down
  rm -f "$WG_UNIT" "$WG_NFT_DROPIN" /etc/sysctl.d/90-nadia-wg.conf
  systemctl daemon-reload
  if [[ "${1:-}" == "--purge" ]]; then
    db_exec "UPDATE accounts SET status='deleted', secret='-', updated_at=strftime('%s','now')
               WHERE protocol='${WG_PROTO}' AND status!='deleted';
             DELETE FROM wg_peers;"
    rm -rf "$WG_DIR" "$WG_SETTINGS"
    db_audit "uninstall" "$WG_PROTO" "*" "purge"
    ok "WireGuard removed with its accounts."
  else
    ok "WireGuard removed. Its accounts and server key are kept (install again to use them)."
  fi
  # ip_forward is left on: OpenVPN may need it.
}

case "${1:-}" in
  install)   ws_install ;;
  refresh)   wg_installed && ws_install >/dev/null ;;
  status)    ws_status ;;
  port)      ws_port "${2:-}" ;;
  sync)      wg_installed || { err "WireGuard is not installed."; exit 1; }; wg_sync && ok "Peers match the database." ;;
  up)        db_init; wg_up ;;
  down)      wg_down ;;
  fw)        if wg_installed && wg_running; then wg_fw_rules | nft -f -; fi ;;
  uninstall) ws_uninstall "${2:-}" ;;
  *) echo "Usage: wg-setup install | refresh | status | port N | sync | up | down | fw | uninstall [--purge]"; exit 1 ;;
esac
