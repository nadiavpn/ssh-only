#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SlowDNS (DNSTT) Server Manager
#              SSH over DNS on udp/53 for restricted networks
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

# --- Paths & constants ---
SD_DIR="/etc/slowdns"
SD_BIN="/usr/local/bin/dnstt-server"
SD_CLIENT_BIN="/usr/local/bin/dnstt-client"
SD_KEY="${SD_DIR}/server.key"
SD_PUB="${SD_DIR}/server.pub"
SD_CONF="${SD_DIR}/slowdns.conf"
SD_UNIT="/etc/systemd/system/slowdns.service"
SD_PORT="53"            # primary: public udp/53 (the NS delegation target)
SD_PORT2="5300"         # secondary: udp/5300, redirected to PORT by net-guard
SD_PORTS="${SD_PORT} ${SD_PORT2}"
# Forward target: Dropbear, or HAProxy's dns_mux where it still exists
# (servers set up while Xray rode on SlowDNS; haproxy-cfg keeps it only
# while SlowDNS forwards there, and it hands every stream to Dropbear).
# Picked again after Uninstall: haproxy-cfg then drops dns_mux, and an
# Install in the same menu session must not write the dead target.
sd_pick_fwd() {
  if grep -qs '^frontend dns_mux' /etc/haproxy/haproxy.cfg; then
    SD_FWD="127.0.0.1:10022"
  else
    SD_FWD="127.0.0.1:109"
  fi
}
sd_pick_fwd
# dnstt-server: upstream v1.20260501.0 built by this project (see
# bin/dnstt/README.md; it no longer stops answering after a sendto error).
# dnstt-client: net2share's static build of the previous release; the
# protocol did not change between them.
SD_VERSION="v1.20260501.0"
SD_SERVER_BASE="https://raw.githubusercontent.com/nadiavpn/ssh-only/main/bin/dnstt"
SD_RELEASE_BASE="https://github.com/net2share/dnstt/releases/download/latest"

sd_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "" ;;
  esac
}

sd_installed() { [[ -x "$SD_BIN" && -f "$SD_KEY" ]]; }

sd_domain() { grep -E '^NSDOMAIN=' "$SD_CONF" 2>/dev/null | cut -d= -f2-; }

sd_public_key() { cat "$SD_PUB" 2>/dev/null; }

sd_service_active() { svc_active slowdns; }

# The pinned build, or an older one (option 6 replaces it).
sd_bin_version() {
  local arch; arch="$(sd_arch)"
  [[ -x "$SD_BIN" ]] || { echo "not installed"; return; }
  if [[ -n "$arch" ]] && asset_ok "$SD_BIN" "dnstt-server-linux-${arch}"; then
    echo "$SD_VERSION"
  else
    echo "older build (option 6 updates it)"
  fi
}

# --------------------------------------------------------
sd_download_bin() {
  local arch name url tmp
  arch="$(sd_arch)"
  if [[ -z "$arch" ]]; then
    err "Unsupported architecture: $(uname -m) (need x86_64 or aarch64)."
    return 1
  fi
  name="dnstt-server-linux-${arch}"
  url="${SD_SERVER_BASE}/${name}"
  tmp="$(mktemp)"

  info "Downloading dnstt-server ${SD_VERSION} (${arch})..."
  if ! curl -fsSL "$url" -o "$tmp"; then
    err "Download failed: $url"
    rm -f "$tmp"; return 1
  fi
  if ! asset_ok "$tmp" "$name"; then
    err "${name}: the download does not match its known checksum; not installed."
    rm -f "$tmp"; return 1
  fi
  if [ "$(head -c 4 "$tmp" | od -An -c | tr -d ' \n')" != "177ELF" ]; then
    err "Downloaded file is not a Linux binary (bad mirror?)."
    rm -f "$tmp"; return 1
  fi
  install -m 0755 "$tmp" "$SD_BIN"
  rm -f "$tmp"
  ok "dnstt-server installed to $SD_BIN."
  return 0
}

sd_download_client() {
  local arch name url
  arch="$(sd_arch)"; [[ -z "$arch" ]] && { err "Unsupported architecture."; return 1; }
  name="dnstt-client-linux-${arch}"
  url="${SD_RELEASE_BASE}/${name}"
  info "Downloading dnstt-client for user distribution..."
  local tmp; tmp=$(mktemp) || return 1
  if ! curl -fsSL "$url" -o "$tmp" 2>/dev/null; then
    rm -f "$tmp"; err "Client download failed."; return 1
  fi
  if ! asset_ok "$tmp" "$name"; then
    rm -f "$tmp"; err "${name}: the download does not match its known checksum; not saved."; return 1
  fi
  install -m 0755 "$tmp" "${SD_DIR}/dnstt-client-${arch}"; rm -f "$tmp"
  ok "Client binary saved: ${SD_DIR}/dnstt-client-${arch}"
  return 0
}

sd_genkey() {
  [[ -x "$SD_BIN" ]] || { err "dnstt-server not installed yet."; return 1; }
  info "Generating key pair..."
  if "$SD_BIN" -gen-key -privkey-file "$SD_KEY" -pubkey-file "$SD_PUB" >/dev/null 2>&1; then
    chmod 600 "$SD_KEY"; chmod 644 "$SD_PUB"
    ok "Key pair generated."
    return 0
  fi
  err "Key generation failed."
  return 1
}

sd_write_conf() {
  local dom="$1"
  mkdir -p "$SD_DIR"; chmod 755 "$SD_DIR"
  {
    echo "# SlowDNS (DNSTT) configuration"
    echo "# NSDOMAIN is the zone that must delegate its NS record to this server."
    echo "NSDOMAIN=${dom}"
    echo "FORWARD=${SD_FWD}"
    echo "PORT=${SD_PORT}"
    echo "PORT2=${SD_PORT2}"
  } > "$SD_CONF"
  chmod 644 "$SD_CONF"
}

sd_write_unit() {
  cat > "$SD_UNIT" <<'EOF'
[Unit]
Description=SlowDNS (DNSTT) DNS Tunneling Server
Documentation=https://www.bamsoftware.com/software/dnstt/
After=network-online.target dropbear.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
EnvironmentFile=/etc/slowdns/slowdns.conf
ExecStart=/usr/local/bin/dnstt-server -udp :${PORT} -privkey-file /etc/slowdns/server.key ${NSDOMAIN} ${FORWARD}
Restart=always
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  # dnstt-server keeps only the LAST -udp flag, so with "-udp :53 -udp :5300"
  # it listened on 5300 alone and NS delegation (port 53) never reached it.
  # It now binds PORT, and net-guard redirects PORT2 to it.
  [[ -x /usr/local/sbin/net-guard ]] && /usr/local/sbin/net-guard >/dev/null 2>&1
}

# Firewall rules are not modified (net-guard only adds the 5300 redirect). What must happen is freeing udp/53:
# systemd-resolved listens on 127.0.0.53 only, which does not block a global
# bind, but it is disabled here so nothing competes for port 53.
sd_free_port53() {
  if svc_active systemd-resolved; then
    info "Stopping systemd-resolved so udp/53 is free for SlowDNS..."
    # Keep the original (usually a link to resolved's stub file) once.
    if [[ ! -e /etc/resolv.conf.ssh-only.orig && ! -L /etc/resolv.conf.ssh-only.orig ]]; then
      cp -P /etc/resolv.conf /etc/resolv.conf.ssh-only.orig 2>/dev/null
    fi
    systemctl disable --now systemd-resolved >/dev/null 2>&1
    # A regular file, not a link into /run/systemd/resolve: with resolved
    # disabled that directory is empty after a reboot, and the server was
    # left with no DNS at all (no certificate renewal, apt or Telegram).
    rm -f /etc/resolv.conf
    printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' >/etc/resolv.conf
    chmod 644 /etc/resolv.conf
  fi
}

sd_fw_add() { sd_free_port53; }
sd_fw_del() { :; }

# --------------------------------------------------------
sd_show_client_config() {
  local dom pk ip
  dom="$(sd_domain)"; pk="$(sd_public_key)"
  # The A record and the host customers type: the public IPv4.
  ip="$(get_public_ip)"; [[ -n "$ip" ]] || ip="$(get_ip)"
  clear
  ui_header "SLOWDNS CLIENT CONFIG"
  if [[ -z "$dom" || -z "$pk" ]]; then
    warn "SlowDNS is not configured yet. Install it from the menu first."
    ui_back; return
  fi
  ui_label "INFORMATION FOR YOUR USERS"
  ui_kv "NS / Zone"  "$dom"  "$CYAN"
  ui_kv "Server IP"  "$ip"   "$CYAN"
  ui_kv "Port"       "53, 5300 (udp)" "$CYAN"
  if [[ "$SD_FWD" == "127.0.0.1:109" ]]; then
    ui_kv "Forward"    "$SD_FWD (Dropbear)" "$CYAN"
  else
    ui_kv "Forward"    "$SD_FWD (HAProxy -> Dropbear)" "$CYAN"
  fi
  ui_rule
  ui_label "PUBLIC KEY"
  echo -e " ${GREEN}${pk}${NC}"
  ui_rule
  ui_label "CLIENT CONFIG (dnstt-client)"
  echo -e " ${WHITE}1) Run the client on the device:${NC}"
  echo -e "    ${GREEN}dnstt-client -udp ${ip}:53 -pubkey ${pk} ${dom} 127.0.0.1:2222${NC}"
  echo -e " ${WHITE}2) Then connect SSH to the local tunnel:${NC}"
  echo -e "    ${GREEN}ssh <username>@127.0.0.1 -p 2222${NC}"
  ui_rule
  ui_label "REQUIRED DNS RECORDS (set at your domain provider)"
  echo -e " ${WHITE}Create a subdomain that delegates to this server:${NC}"
  echo -e "  ${CYAN}A${NC}    ns-slow.${dom#*.}  ->  ${ip}   (name server host)"
  echo -e "  ${CYAN}NS${NC}   ${dom}  ->  ns-slow.${dom#*.}"
  echo -e " ${YELLOW}Cloudflare:${NC} the A record must be ${WHITE}DNS only${NC} (grey cloud); a proxied"
  echo -e " name server host never reaches this server."
  echo -e " ${YELLOW}Note:${NC} NS changes can take up to a few hours to propagate."
  ui_foot
  ui_back
}

sd_set_domain() {
  local dom
  clear
  ui_header "SET SLOWDNS DOMAIN (NS ZONE)"
  echo -e " ${WHITE}Use a SUBDOMAIN you can delegate, e.g. sd.example.com${NC}"
  echo -e " ${WHITE}Current :${NC} ${GREEN}$(sd_domain | sed 's/^$/not set/')${NC}"
  ui_rule
  read -rp " NS / Zone domain : " dom
  dom="$(echo "$dom" | tr -d ' ')"; dom="${dom,,}"
  if [[ -z "$dom" ]]; then warn "Cancelled."; sleep 1; return; fi
  # It goes unquoted into the unit's EnvironmentFile and command line.
  if ! valid_domain "$dom"; then err "Not a valid domain: ${dom}"; sleep 2; return; fi
  local was_active=0 bak=""
  sd_service_active && was_active=1
  if [[ -f "$SD_CONF" ]]; then bak="${SD_CONF}.bak"; cp -p "$SD_CONF" "$bak"; fi
  sd_write_conf "$dom"
  sd_write_unit
  if (( was_active )); then
    systemctl restart slowdns
    # Type=simple: "restart" succeeds even if dnstt exits a moment later.
    sleep 2
    if ! sd_service_active; then
      err "SlowDNS did not stay up with zone ${dom}. Log:"
      journalctl -u slowdns -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
      if [[ -n "$bak" ]]; then
        cp -p "$bak" "$SD_CONF"
        systemctl restart slowdns; sleep 2
        if sd_service_active; then warn "Previous zone restored: $(sd_domain)"
        else err "SlowDNS is still down: journalctl -u slowdns -n 20 --no-pager"; fi
      fi
      ui_back; return
    fi
  fi
  ok "Zone set to: $dom"
  (( was_active )) || warn "Service not running; start it from the menu."
  sleep 1
}

sd_install() {
  clear
  ui_header "INSTALL / REPAIR SLOWDNS"
  require_root

  mkdir -p "$SD_DIR"; chmod 755 "$SD_DIR"

  if [[ -x "$SD_BIN" && "$1" != "force" ]]; then
    ok "dnstt-server binary already present (use Reinstall to refresh)."
  else
    sd_download_bin || { ui_back; return; }
  fi

  if [[ ! -f "$SD_KEY" || ! -f "$SD_PUB" ]]; then
    sd_genkey || { ui_back; return; }
  else
    info "Existing key pair kept."
  fi

  if [[ -z "$(sd_domain)" ]]; then
    local dom
    echo ""
    read -rp " NS / Zone domain (e.g. sd.example.com): " dom
    dom="$(echo "$dom" | tr -d ' ')"; dom="${dom,,}"
    if ! valid_domain "$dom"; then
      err "A valid zone domain is required."
      ui_back; return
    fi
    sd_write_conf "$dom"
  elif [[ "$(grep -E '^FORWARD=' "$SD_CONF" | tail -1 | cut -d= -f2-)" != "$SD_FWD" ]]; then
    # A FORWARD with nothing behind it (dns_mux gone from haproxy.cfg) left
    # every SlowDNS stream dead, and Repair kept it: rewrite, keep the zone.
    info "Forward target fixed: ${SD_FWD}."
    sd_write_conf "$(sd_domain)"
  fi

  sd_write_unit
  sd_fw_add
  systemctl enable slowdns >/dev/null 2>&1
  systemctl restart slowdns >/dev/null 2>&1
  # Type=simple: give dnstt a moment to fail (bad zone, port 53 taken).
  sleep 2

  if sd_service_active; then
    ok "SlowDNS server is running on udp/${SD_PORT} and udp/${SD_PORT2} -> ${SD_FWD}."
    if ! systemctl is-enabled slowdns >/dev/null 2>&1; then
      warn "Service running but NOT enabled: it will not start after a reboot."
    fi
  else
    err "Service failed to start. Recent logs:"
    journalctl -u slowdns -n 15 --no-pager 2>/dev/null
    # A DNS server that cannot bind udp/53 usually failed because systemd-
    # resolved or another stub resolver holds it.
    if ss -ulnH 2>/dev/null | grep -qE '[:.]53([[:space:]]|$)'; then
      warn "udp/53 is already in use: $(ss -ulnpH 2>/dev/null | grep -E '[:.]53([[:space:]]|$)' | head -1)"
    fi
  fi
  ui_back
}

sd_reinstall() { sd_install force; }

sd_control() {
  while true; do
    clear
    ui_header "SLOWDNS SERVICE"
    local st
    st=$(systemctl is-active slowdns 2>/dev/null || echo unknown)
    ui_kv "Service" "slowdns" "$([[ "$st" == active ]] && echo "$GREEN" || echo "$RED")"
    ui_kv "Status"  "$st"
    ui_kv "Zone"    "$(sd_domain | sed 's/^$/not set/')"
    ui_kv "Listen"  "0.0.0.0:${SD_PORTS}/udp"
    ui_rule
    ui_opt 1 "Start"
    ui_opt 2 "Stop"
    ui_opt 3 "Restart"
    ui_opt 4 "View logs"
    ui_rule
    ui_opt 0 "Back"
    ui_foot
    read -rp " Select action : " a || return
    case "$a" in
      1) if systemctl start slowdns; then ok "Started."; else err "Failed."; fi; sleep 1 ;;
      2) if systemctl stop slowdns; then ok "Stopped."; else err "Failed."; fi; sleep 1 ;;
      3) if systemctl restart slowdns; then ok "Restarted."; else err "Failed."; fi; sleep 1 ;;
      4) clear; ui_header "SLOWDNS LOGS"
         journalctl -u slowdns -n 40 --no-pager 2>/dev/null || warn "No logs."
         ui_back ;;
      0|x|X) return ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

sd_genkey_menu() {
  clear
  ui_header "REGENERATE SLOWDNS KEYS"
  warn "New keys invalidate all existing client configs."
  read -rp " Continue? (y/N): " c
  if [[ ! "$c" =~ ^[Yy]$ ]]; then warn "Cancelled."; sleep 1; return; fi
  if sd_genkey; then
    sd_service_active && systemctl restart slowdns >/dev/null 2>&1
    ok "Done. Show client config to get the new public key."
  fi
  sleep 1
}

sd_uninstall() {
  clear
  ui_header "UNINSTALL SLOWDNS"
  warn "This removes the SlowDNS server, keys, config, and firewall rules."
  read -rp " Continue? (y/N): " c
  if [[ ! "$c" =~ ^[Yy]$ ]]; then warn "Cancelled."; sleep 1; return; fi
  systemctl stop slowdns 2>/dev/null
  systemctl disable slowdns 2>/dev/null
  rm -f "$SD_UNIT"
  systemctl daemon-reload
  sd_fw_del
  rm -rf "$SD_DIR"
  rm -f "$SD_BIN" "$SD_CLIENT_BIN"
  # Both read slowdns.conf: net-guard drops the udp/5300 redirect and
  # haproxy-cfg the dns_mux frontend (a reload, not a restart).
  [[ -x /usr/local/sbin/net-guard ]] && /usr/local/sbin/net-guard >/dev/null 2>&1
  [[ -x /usr/local/sbin/haproxy-cfg ]] && /usr/local/sbin/haproxy-cfg >/dev/null 2>&1
  sd_pick_fwd
  ok "SlowDNS removed."
  sleep 1
}

# --------------------------------------------------------
menu_slowdns() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
    clear
    ui_header "SLOWDNS (SSH OVER DNS) PANEL"
    if sd_installed; then
      ui_status "Service" "$(svc_badge slowdns)  ${CYAN}udp/${SD_PORTS} -> ${SD_FWD}${NC}"
      ui_kv "Zone" "$(sd_domain | sed 's/^$/not set/')" "$CYAN"
      ui_kv "dnstt" "$(sd_bin_version)" "$CYAN"
    else
      ui_kv "Status" "Not installed" "$RED"
    fi
    ui_rule
    ui_opt 1 "Install / Repair SlowDNS Server"
    ui_opt 2 "Set / Change NS Domain"
    ui_opt 3 "Show Client Config & DNS Records"
    ui_opt 4 "Service Control (start/stop/logs)"
    ui_opt 5 "Regenerate Keys"
    ui_opt 6 "Reinstall / Update Binary"
    ui_opt 7 "Download Client Binary (for users)"
    ui_opt 8 "Uninstall SlowDNS"
    ui_rule
    ui_opt 0 "Back to Main Menu"
    ui_foot
    read -rp " Select option : " opt
    # No input (stdin closed): leave instead of looping in place.
    if [[ -z "${opt:-}" && ! -t 0 ]]; then clear ; menu ; exit 0; fi
    case "$opt" in
        1) sd_install ;;
        2) sd_set_domain ;;
        3) sd_show_client_config ;;
        4) sd_control ;;
        5) sd_genkey_menu ;;
        6) sd_reinstall ;;
        7) clear ; sd_download_client ; ui_back ;;
        8) sd_uninstall ;;
        0|x|X) clear ; menu ; exit 0 ;;
        *) err "Invalid option."; sleep 1 ;;
    esac
    menu_slowdns
}

menu_slowdns
