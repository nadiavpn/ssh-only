#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Install or repair Xray (VMess, VLESS, Trojan, Shadowsocks,
#              REALITY) behind HAProxy, and route SlowDNS through it
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: xray-setup [install|status]
# Safe to run again: the binary is downloaded only when the pinned version
# is missing, the REALITY keys are kept (clients depend on them), and each
# config is replaced only after it has been validated.
# What customers notice while it runs:
#  - HAProxy is reloaded, not restarted: SSH/WS/TLS customers stay.
#  - Xray restarts only for a new binary, unit or config layout; account
#    changes later go through its API without a restart.
#  - The first time, SlowDNS is restarted once to forward through HAProxy's
#    dns_mux: SlowDNS customers reconnect.
# ========================================================
. /usr/local/sbin/lib/xray.sh
require_root

XR_RELEASE="https://github.com/XTLS/Xray-core/releases/download/${XR_VERSION}"
XS_RESTART=0

xs_zip_and_sum() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "Xray-linux-64.zip ${XR_SHA256_AMD64}" ;;
    aarch64|arm64) echo "Xray-linux-arm64-v8a.zip ${XR_SHA256_ARM64}" ;;
    *) return 1 ;;
  esac
}

xs_binary() {
  if [[ -x "$XR_BIN" ]] && "$XR_BIN" version 2>/dev/null | head -1 | grep -qF "Xray ${XR_VERSION#v} " \
     && [[ -s "${XR_ASSETS}/geoip.dat" ]]; then
    ok "Xray ${XR_VERSION} already installed."
    return 0
  fi
  local zs zip sum tmp got
  zs=$(xs_zip_and_sum) || { err "Unsupported architecture: $(uname -m)"; return 1; }
  read -r zip sum <<<"$zs"
  command -v unzip >/dev/null 2>&1 || apt-get install -y unzip >/dev/null 2>&1
  tmp=$(mktemp -d) || return 1
  info "Downloading Xray ${XR_VERSION} (${zip})..."
  if ! curl -fsSL --max-time 300 -o "${tmp}/${zip}" "${XR_RELEASE}/${zip}"; then
    rm -rf "$tmp"; err "Download failed."; return 1
  fi
  # Pinned checksum: a changed or tampered download is never installed.
  got=$(sha256sum "${tmp}/${zip}" | cut -d' ' -f1)
  if [[ "$got" != "$sum" ]]; then
    rm -rf "$tmp"; err "Checksum mismatch for ${zip} (got ${got}); nothing installed."; return 1
  fi
  if ! unzip -q -o "${tmp}/${zip}" xray geoip.dat geosite.dat -d "${tmp}/x"; then
    rm -rf "$tmp"; err "Could not unpack ${zip}."; return 1
  fi
  mkdir -p "$XR_ASSETS"
  install -m 0755 "${tmp}/x/xray" "${XR_BIN}.new" && mv -f "${XR_BIN}.new" "$XR_BIN"
  XS_RESTART=1
  install -m 0644 "${tmp}/x/geoip.dat" "${tmp}/x/geosite.dat" "$XR_ASSETS/"
  rm -rf "$tmp"
  ok "Xray $("$XR_BIN" version | head -1 | awk '{print $2}') installed (sha256 verified)."
}

xs_user_dirs() {
  if ! getent passwd xray >/dev/null; then
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin xray \
      || { err "Could not create the xray system user."; return 1; }
  fi
  mkdir -p "$XR_CONF_DIR" "$XR_LOG_DIR" "$XR_STATE"
  chmod 755 "$XR_CONF_DIR"; chmod 700 "$XR_STATE"
  chown xray:xray "$XR_LOG_DIR"; chmod 750 "$XR_LOG_DIR"
  touch "$XR_ACCESS_LOG" "$XR_ERROR_LOG"; chown xray:xray "$XR_ACCESS_LOG" "$XR_ERROR_LOG"
  chmod 640 "$XR_ACCESS_LOG" "$XR_ERROR_LOG"
}

xs_unit() {
  local tmp; tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Unit]
Description=Xray (Nadia VPN: VMess, VLESS, Trojan, Shadowsocks, REALITY)
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
# Unprivileged: every inbound is on 127.0.0.1 above 1024 (HAProxy holds the
# public ports), so Xray needs no capability at all.
User=xray
Group=xray
Environment=XRAY_LOCATION_ASSET=${XR_ASSETS}
# MPTCP off: Linux's IPv4 MPTCP had a remote-root bug, and Go builds of
# Xray before v26.10.31 listened with it. Kept for a pinned older release.
Environment=GODEBUG=multipathtcp=0
# The access log in UTC whatever the server's zone (xr_log_window): Go reads
# the zone once at start, so a later change of it skewed Limit IP's window.
Environment=TZ=UTC
ExecStart=${XR_BIN} run -config ${XR_CONF}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=${XR_LOG_DIR}
# The API socket (${XR_API_SOCK}): only xray and root may enter.
RuntimeDirectory=${XR_RUN_DIR#/run/}
RuntimeDirectoryMode=0750

[Install]
WantedBy=multi-user.target
EOF
  if ! cmp -s "$tmp" "$XR_UNIT"; then
    install -m 0644 "$tmp" "$XR_UNIT"; systemctl daemon-reload
    XS_RESTART=1
  fi
  rm -f "$tmp"

  # Xray keeps the log files open, hence copytruncate.
  cat >/etc/logrotate.d/xray <<EOF
${XR_LOG_DIR}/*.log {
    daily
    rotate 2
    maxsize 50M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
EOF
}

# dnstt hands every SlowDNS stream to one address. Point it at HAProxy's
# dns_mux, which still gives SSH streams to Dropbear.
xs_slowdns_forward() {
  local conf=/etc/slowdns/slowdns.conf want="127.0.0.1:${XR_PORT_DNS_MUX}"
  [[ -f "$conf" ]] || return 0
  grep -qxF "FORWARD=${want}" "$conf" && return 0
  if ! ss -tlnH 2>/dev/null | grep -qE "127\.0\.0\.1:${XR_PORT_DNS_MUX}([[:space:]]|$)"; then
    warn "HAProxy's dns_mux is not listening; SlowDNS left forwarding to Dropbear."
    return 1
  fi
  sed -i "s|^FORWARD=.*|FORWARD=${want}|" "$conf"
  if systemctl is-active --quiet slowdns; then
    systemctl restart slowdns
    ok "SlowDNS now forwards to HAProxy (SSH and Xray); SlowDNS users reconnected once."
  else
    ok "SlowDNS will forward to HAProxy (SSH and Xray) when it starts."
  fi
}

do_install() {
  xs_binary || return 1
  xs_user_dirs || return 1
  xs_unit || return 1
  xr_reality_init || { err "Could not create the REALITY keys."; return 1; }
  db_init
  # Not xr_sync: that skips a server where Xray is not set up yet.
  acc_locked _xr_sync || { err "Could not write the Xray config."; return 1; }
  chown root:xray "$XR_CONF"; chmod 640 "$XR_CONF"
  systemctl enable xray >/dev/null 2>&1
  # A healthy Xray with the same binary and unit is left running: a restart
  # drops every connected Xray user.
  if (( XS_RESTART )) || ! systemctl is-active --quiet xray; then
    systemctl restart xray
    sleep 1
  fi
  if ! systemctl is-active --quiet xray; then
    err "Xray did not start: journalctl -u xray -n 20"
    return 1
  fi
  ok "Xray running (127.0.0.1 only; HAProxy holds the public ports)."
  # Routes go live only once Xray answers behind them.
  /usr/local/sbin/haproxy-cfg || { err "HAProxy config not updated; Xray is not reachable yet."; return 1; }
  sleep 1
  xs_slowdns_forward
  return 0
}

do_status() {
  ui_header "XRAY STATUS"
  ui_kv "Version" "$("$XR_BIN" version 2>/dev/null | head -1 | awk '{print $2}')"
  ui_kv "Service" "$(systemctl is-active xray 2>/dev/null)"
  ui_kv "REALITY" "$(xr_reality_sni_list)"
  ui_kv "SlowDNS" "$(grep -E '^FORWARD=' /etc/slowdns/slowdns.conf 2>/dev/null | cut -d= -f2-)"
  local p n
  for p in $XR_PROTOS; do
    n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='${p}' AND status='active';")
    ui_kv "$(xr_label "$p")" "${n:-0} active"
  done
  ui_foot
}

case "${1:-install}" in
  install|repair) do_install ;;
  status) do_status ;;
  *) echo "Usage: xray-setup [install|status]"; exit 2 ;;
esac
