#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Install, repair or remove the NoobzVPN server
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: noobz-setup install | refresh | status | ports TCP SSL | cert
#        | uninstall [--purge] | resolv
#   install   download the pinned binary (sha256 checked), write the user,
#             config, certificate and unit, start it, and load the accounts
#             from the panel database. Safe to run again.
#   refresh   the same, only when NoobzVPN is installed (menu-update).
#   ports     move it to other public ports (default 2086 TCP, 2087 SSL).
#   cert      copy the panel's certificate in (cert-deploy runs this).
#   uninstall remove it; --purge also deletes its accounts from the panel.
#   resolv    write its DNS list (the unit runs this before each start).
# NoobzVPN is restarted only when its binary, config, certificate or unit
# changed: a restart disconnects every NoobzVPN user (nobody else).
# Not touched: HAProxy, SSH, Xray and every other service.
# ========================================================
. /usr/local/sbin/lib/noobz.sh
require_root

NZ_RAW="https://raw.githubusercontent.com/noobz-id/noobzvpns/${NZ_COMMIT}"
NZ_RESOLV="${NZ_DIR}/resolv.conf"
NS_RESTART=0

ns_file_and_sum() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "noobzvpns.x86-64 ${NZ_SHA256_AMD64}" ;;
    aarch64|arm64) echo "noobzvpns.aarch64 ${NZ_SHA256_ARM64}" ;;
    *) return 1 ;;
  esac
}

ns_binary() {
  local fs file sum tmp got
  fs=$(ns_file_and_sum) || { err "Unsupported architecture: $(uname -m)"; return 1; }
  read -r file sum <<<"$fs"
  if [[ -x "$NZ_BIN" && "$(sha256sum "$NZ_BIN" 2>/dev/null | cut -d' ' -f1)" == "$sum" ]]; then
    ok "NoobzVPN ${NZ_VERSION} already installed."
    return 0
  fi
  tmp=$(mktemp -d) || return 1
  info "Downloading NoobzVPN ${NZ_VERSION} (${file})..."
  if ! curl -fsSL --max-time 300 -o "${tmp}/${file}" "${NZ_RAW}/${file}"; then
    rm -rf "$tmp"; err "Download failed."; return 1
  fi
  # Pinned checksum: a changed or tampered download is never installed.
  got=$(sha256sum "${tmp}/${file}" | cut -d' ' -f1)
  if [[ "$got" != "$sum" ]]; then
    rm -rf "$tmp"; err "Checksum mismatch for ${file} (got ${got}); nothing installed."; return 1
  fi
  install -m 0755 "${tmp}/${file}" "${NZ_BIN}.new" && mv -f "${NZ_BIN}.new" "$NZ_BIN"
  rm -rf "$tmp"
  NS_RESTART=1
  ok "NoobzVPN $("$NZ_BIN" --version 2>/dev/null | awk '{print $2}') installed (sha256 verified)."
}

ns_user_dir() {
  if ! getent passwd "$NZ_USER" >/dev/null; then
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin \
      --user-group "$NZ_USER" || { err "Could not create the ${NZ_USER} system user."; return 1; }
  fi
  install -d -m 0750 -o "$NZ_USER" -g "$NZ_USER" "$NZ_DIR"
}

# install FILE as DEST (owner noobzvpns, 0600) when it differs; sets
# NS_RESTART when it did.
ns_put() {
  local src="$1" dest="$2"
  if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then rm -f "$src"; return 0; fi
  chown "${NZ_USER}:${NZ_USER}" "$src"; chmod 600 "$src"
  mv -f "$src" "$dest"
  NS_RESTART=1
}

# The panel's certificate (Let's Encrypt once installed, else the
# self-signed one from the installer). NoobzVPN never uses the key pair
# shipped in its repository: that private key is public.
ns_cert() {
  local crt="${AS_ETC}/xray.crt" key="${AS_ETC}/xray.key" t1 t2
  if [[ ! -s "$crt" || ! -s "$key" ]] || \
     [[ "$(openssl x509 -noout -pubkey -in "$crt" 2>/dev/null | openssl sha256)" != \
        "$(openssl pkey -pubout -in "$key" 2>/dev/null | openssl sha256)" ]]; then
    # No usable panel certificate: a self-signed one of NoobzVPN's own, once.
    [[ -s "${NZ_DIR}/cert.pem" && -s "${NZ_DIR}/key.pem" ]] && return 0
    warn "No panel certificate in ${AS_ETC}; NoobzVPN gets a self-signed one."
    t1=$(mktemp "${NZ_DIR}/.c.XXXXXX") && t2=$(mktemp "${NZ_DIR}/.k.XXXXXX") || return 1
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$(get_domain)" \
      -keyout "$t2" -out "$t1" >/dev/null 2>&1 || { rm -f "$t1" "$t2"; return 1; }
  else
    t1=$(mktemp "${NZ_DIR}/.c.XXXXXX") && t2=$(mktemp "${NZ_DIR}/.k.XXXXXX") || return 1
    cat "$crt" >"$t1"; cat "$key" >"$t2"
  fi
  ns_put "$t1" "${NZ_DIR}/cert.pem" && ns_put "$t2" "${NZ_DIR}/key.pem"
}

# NoobzVPN may not reach 127.0.0.1 (see the unit), so a local resolver in
# /etc/resolv.conf would not work for it: keep only the others.
ns_resolv() {
  local tmp ns n=0
  [[ -d "$NZ_DIR" ]] || return 0
  tmp=$(mktemp "${NZ_DIR}/.r.XXXXXX") || return 1
  while read -r ns; do
    [[ "$ns" =~ ^127\. || "$ns" == "::1" || "$ns" =~ ^0\. ]] && continue
    [[ "$ns" =~ ^[0-9.]+$ || "$ns" =~ ^[0-9A-Fa-f:]+$ ]] || continue
    echo "nameserver ${ns}" >>"$tmp"; n=$((n + 1))
  done < <(awk '$1 == "nameserver" {print $2}' /etc/resolv.conf 2>/dev/null)
  (( n > 0 )) || printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >"$tmp"
  chmod 644 "$tmp"; chown "${NZ_USER}:${NZ_USER}" "$tmp" 2>/dev/null
  mv -f "$tmp" "$NZ_RESOLV"
}

ns_config() {
  local tmp tcp ssl
  tcp=$(nz_port_tcp); ssl=$(nz_port_ssl)
  tmp=$(mktemp "${NZ_DIR}/.t.XXXXXX") || return 1
  cat >"$tmp" <<EOF
# NoobzVPN server config, written by the panel (noobz-setup): changes made
# here are replaced. Ports: menu -> NoobzVPN -> Change Ports.

[tcp_plain]
local_host = ["${tcp}"]

[tcp_ssl]
local_host = ["${ssl}"]
tls_version = "AUTO"
key_pem = "${NZ_DIR}/key.pem"
cert_pem = "${NZ_DIR}/cert.pem"

[client]
ip_version = "AUTO"
tcp_initial_timeout = 30
resolv_conf = "${NZ_RESOLV}"
# Clients must use the same identifier: this is the app's default.
identifier = "noobz-id.github.io"
banner = "Nadia VPN"
tcp_http_response = "HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\n\\r\\n"

[remote]
tcp_connect_timeout = 30
tcp_idle_timeout = 900
udp_connect_timeout = 30
udp_idle_timeout = 60
udp_dns_timeout = 10

[database]
database_monitor_timer = 30
device_timeout = 5

[runtime]
worker_threads = 0
EOF
  ns_put "$tmp" "$NZ_CONF"
}

ns_unit() {
  local tmp; tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Unit]
Description=NoobzVPN server (Nadia VPN)
Documentation=https://github.com/noobz-id/noobzvpns
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${NZ_USER}
Group=${NZ_USER}
# As root ("+"), before each start: NoobzVPN's DNS list from resolv.conf.
ExecStartPre=-+/usr/local/sbin/noobz-setup resolv
ExecStart=${NZ_BIN} start-server
Restart=on-failure
RestartSec=3
TimeoutStopSec=5
LimitNOFILE=1048576
UMask=0077
# Only to bind a port below 1024, if one is chosen.
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=${NZ_DIR}
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
LockPersonality=true
SystemCallArchitectures=native
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
# Customers tunnel through this process: keep them off this server's
# local services (127.0.0.1) and the provider's metadata address.
IPAddressDeny=localhost link-local multicast

[Install]
WantedBy=multi-user.target
EOF
  if ! cmp -s "$tmp" "$NZ_UNIT"; then
    install -m 0644 "$tmp" "$NZ_UNIT"; systemctl daemon-reload
    NS_RESTART=1
  fi
  rm -f "$tmp"
}

# Who holds a TCP port ("" when free).
ns_port_owner() {
  ss -ltnpH "( sport = :$1 )" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2
}

ns_check_ports() {
  local p o
  for p in "$(nz_port_tcp)" "$(nz_port_ssl)"; do
    o=$(ns_port_owner "$p")
    if [[ -n "$o" && "$o" != "noobzvpns" ]]; then
      err "Port ${p} is already used by ${o}; choose others: noobz-setup ports TCP SSL"; return 1
    fi
  done
}

ns_start() {
  systemctl enable "$NZ_SERVICE" >/dev/null 2>&1
  if (( NS_RESTART )) || ! nz_running; then
    systemctl restart "$NZ_SERVICE"
  fi
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    nz_running && nz_cli print-all >/dev/null 2>&1 && return 0
    sleep 1
  done
  err "NoobzVPN did not start: journalctl -u ${NZ_SERVICE} -n 20"
  return 1
}

do_install() {
  ns_binary || return 1
  ns_user_dir || return 1
  ns_check_ports || return 1
  ns_cert || { err "Could not install the certificate."; return 1; }
  ns_resolv
  ns_config || return 1
  ns_unit || return 1
  ns_start || return 1
  db_init
  # Not nz_sync: that one skips a server where NoobzVPN is not set up.
  acc_locked _nz_sync || { err "NoobzVPN runs, but its accounts are not in sync: noobz-sync"; return 1; }
  ok "NoobzVPN running: TCP $(nz_port_tcp), SSL $(nz_port_ssl)."
}

do_ports() {
  local tcp="$1" ssl="$2" old_tcp old_ssl
  for p in "$tcp" "$ssl"; do
    [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 )) || { err "Ports are numbers 1-65535."; return 1; }
  done
  tcp=$((10#$tcp)); ssl=$((10#$ssl))
  (( tcp != ssl )) || { err "TCP and SSL need two different ports."; return 1; }
  old_tcp=$(nz_port_tcp); old_ssl=$(nz_port_ssl)
  mkdir -p "$AS_ETC"
  printf 'PORT_TCP=%s\nPORT_SSL=%s\n' "$tcp" "$ssl" >"$NZ_SETTINGS"
  if ! ns_check_ports; then
    printf 'PORT_TCP=%s\nPORT_SSL=%s\n' "$old_tcp" "$old_ssl" >"$NZ_SETTINGS"
    return 1
  fi
  nz_installed || { ok "Ports saved: TCP ${tcp}, SSL ${ssl} (used when NoobzVPN is installed)."; return 0; }
  ns_config && ns_start && ok "NoobzVPN now on TCP ${tcp}, SSL ${ssl}."
}

do_cert() {
  nz_installed || return 0
  ns_cert || return 1
  if (( NS_RESTART )) && nz_running; then
    systemctl restart "$NZ_SERVICE" && ok "NoobzVPN has the new certificate (NoobzVPN users reconnected)."
  fi
  return 0
}

do_uninstall() {
  local purge="${1:-}"
  systemctl disable --now "$NZ_SERVICE" >/dev/null 2>&1
  rm -f "$NZ_UNIT"; systemctl daemon-reload
  rm -f "$NZ_BIN"; rm -rf "$NZ_DIR"; rm -f "$NZ_BLOCKED"
  getent passwd "$NZ_USER" >/dev/null && userdel "$NZ_USER" >/dev/null 2>&1
  getent group "$NZ_USER" >/dev/null && groupdel "$NZ_USER" >/dev/null 2>&1
  if [[ "$purge" == "--purge" ]]; then
    db_init
    db_exec "UPDATE accounts SET status='deleted', updated_at=strftime('%s','now')
             WHERE protocol='${NZ_PROTO}' AND status!='deleted';"
    rm -f "$NZ_SETTINGS"
    ok "NoobzVPN removed with its accounts."
  else
    ok "NoobzVPN removed. Its accounts stay in the panel and come back with: noobz-setup install"
  fi
}

do_status() {
  ui_header "NOOBZVPN STATUS"
  if ! nz_installed; then ui_kv "NoobzVPN" "not installed" "$YELLOW"; ui_foot; return 0; fi
  local n
  ui_kv "Version" "$("$NZ_BIN" --version 2>/dev/null | awk '{print $2}')"
  ui_kv "Service" "$(systemctl is-active "$NZ_SERVICE" 2>/dev/null)"
  ui_kv "Port TCP" "$(nz_port_tcp) $( [[ "$(ns_port_owner "$(nz_port_tcp)")" == noobzvpns ]] && echo listening || echo '(not listening)')"
  ui_kv "Port SSL" "$(nz_port_ssl) $( [[ "$(ns_port_owner "$(nz_port_ssl)")" == noobzvpns ]] && echo listening || echo '(not listening)')"
  n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='${NZ_PROTO}' AND status='active';")
  ui_kv "Accounts" "${n:-0} active"
  ui_kv "Cert" "$(openssl x509 -noout -issuer -in "${NZ_DIR}/cert.pem" 2>/dev/null | sed 's/^issuer=//' | cut -c1-40)"
  ui_foot
}

case "${1:-}" in
  install|repair) do_install ;;
  refresh) nz_installed || exit 0; do_install ;;
  status) do_status ;;
  ports) [[ $# -eq 3 ]] || { echo "Usage: noobz-setup ports TCP SSL"; exit 2; }; do_ports "$2" "$3" ;;
  cert) do_cert ;;
  resolv) ns_resolv ;;
  uninstall) do_uninstall "${2:-}" ;;
  *) echo "Usage: noobz-setup install|refresh|status|ports TCP SSL|cert|uninstall [--purge]"; exit 2 ;;
esac
