#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: BadVPN UDPGW on 127.0.0.1:7100, 7200 and 7300
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: udpgw-setup install | status | uninstall
#   install    build BadVPN UDPGW once if it is missing, write the
#              badvpn@.service template and start one instance on each port
#              nothing else serves. Safe to run again (install, menu-update):
#              a running instance is restarted only when the unit changed.
#   status     show what serves each port.
#   uninstall  stop and remove the instances and the template.
#
# SSH apps reach UDPGW inside their tunnel as 127.0.0.1:PORT (the "udpgw"
# setting: 7300 in most apps, 7100 or 7200 in some). The wild-HTTP WS engine
# (ssh-ws) serves 7300 itself: a port that something else already holds is
# left to it, so the two never fight over it (the loser used to crash-loop
# and fill the journal). Every instance listens on loopback only, and logs
# warnings and errors only: BadVPN's default prints lines for every client.
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; info() { echo "[INFO] $1"; }; warn() { echo "[WARN] $1"; }; }
[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

UG_PORTS="7100 7200 7300"
UG_BIN="/etc/badvpn/badvpn-udpgw"
UG_UNIT="/etc/systemd/system/badvpn@.service"
UG_LEGACY="/etc/systemd/system/badvpn.service"   # the old 7300-only unit
UG_LOG="/var/log/badvpn-build.log"
UG_TAG="1.999.130"

# Builds the UDPGW binary from the pinned BadVPN tag.
ug_build() {
  local tmp built=""
  info "Building BadVPN UDPGW ${UG_TAG}..."
  apt-get install -y build-essential gcc make cmake git libssl-dev >/dev/null 2>&1
  tmp=$(mktemp -d) || return 1
  if ! git clone --depth 1 --branch "$UG_TAG" https://github.com/ambrop72/badvpn.git "$tmp/badvpn" >/dev/null 2>&1; then
    err "Could not download the BadVPN source from GitHub (no internet?)."
    rm -rf "$tmp"; return 1
  fi
  mkdir -p /etc/badvpn
  # 1. The repo's own cmake-free build: cmake >= 3.31 rejects badvpn's
  #    "cmake_minimum_required(2.8)".
  if ( cd "$tmp/badvpn" && SRCDIR="$tmp/badvpn" CC=gcc ENDIAN=little KERNEL=2.6 \
         bash compile-udpgw.sh >"$UG_LOG" 2>&1 && [[ -x udpgw ]] ); then
    install -m 0755 "$tmp/badvpn/udpgw" "$UG_BIN" && built=1
  else
    # 2. cmake with the compatibility flag.
    mkdir -p "$tmp/badvpn/build"
    if ( cd "$tmp/badvpn/build" \
         && cmake .. -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 >>"$UG_LOG" 2>&1 \
         && make -j"$(nproc)" >>"$UG_LOG" 2>&1 && [[ -x udpgw/badvpn-udpgw ]] ); then
      install -m 0755 "$tmp/badvpn/build/udpgw/badvpn-udpgw" "$UG_BIN" && built=1
    fi
  fi
  rm -rf "$tmp"
  if [[ -z "$built" ]]; then
    err "BadVPN build failed. Last lines of ${UG_LOG}:"
    tail -n 15 "$UG_LOG" 2>/dev/null | sed 's/^/    /'
    return 1
  fi
  ok "BadVPN UDPGW built."
}

ug_unit_text() {
  cat <<EOF
[Unit]
Description=BadVPN UDP Gateway (UDPGW) on 127.0.0.1:%i
After=network.target
# Give up after 5 failed starts a minute instead of retrying forever.
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
ExecStart=${UG_BIN} --logger stdout --loglevel warning --listen-addr 127.0.0.1:%i --max-clients 1024 --max-connections-for-client 8
# BadVPN exits with 1 even when asked to stop.
SuccessExitStatus=1
Restart=always
RestartSec=3
LimitNOFILE=1048576
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
}

# The process that listens on tcp PORT, or nothing.
ug_owner() {
  ss -ltnpH "sport = :$1" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2
}

ug_install() {
  local p owner changed=0 fail=0
  if [[ ! -x "$UG_BIN" ]]; then
    ug_build || { warn "UDPGW stays unavailable; the rest is not affected."; return 1; }
  fi
  if ! cmp -s <(ug_unit_text) "$UG_UNIT" 2>/dev/null; then
    ug_unit_text >"$UG_UNIT" && chmod 0644 "$UG_UNIT" || { err "Could not write ${UG_UNIT}."; return 1; }
    changed=1
  fi
  # The old unit served 7300 alone. Left as it is while it runs (it holds
  # 7300, so no instance is started there); removed once it is unused.
  if [[ -f "$UG_LEGACY" ]] && ! systemctl is-active --quiet badvpn && ! systemctl is-enabled --quiet badvpn 2>/dev/null; then
    rm -f "$UG_LEGACY"; changed=1
  fi
  (( changed )) && systemctl daemon-reload
  for p in $UG_PORTS; do
    # ssh-ws serves UDPGW on 7300 itself. Never claim 7300 while ssh-ws is
    # enabled, even when it is free for a moment (ssh-ws restarting): the two
    # would then race for it at every boot. A BadVPN already on it keeps
    # running until the next boot, when ssh-ws gets it back.
    if [[ "$p" == 7300 ]] && systemctl is-enabled --quiet ssh-ws 2>/dev/null; then
      systemctl disable --quiet "badvpn@${p}" 2>/dev/null
      ok "UDPGW 127.0.0.1:${p}: ssh-ws"
      continue
    fi
    if systemctl is-active --quiet "badvpn@${p}"; then
      systemctl enable --quiet "badvpn@${p}" 2>/dev/null
      if (( changed )); then
        systemctl restart "badvpn@${p}"
        info "UDPGW ${p}: restarted for the new unit."
      fi
      ok "UDPGW 127.0.0.1:${p}: BadVPN"
      continue
    fi
    owner=$(ug_owner "$p")
    if [[ -n "$owner" ]]; then
      systemctl disable --quiet "badvpn@${p}" 2>/dev/null
      ok "UDPGW 127.0.0.1:${p}: already served by ${owner}"
      continue
    fi
    systemctl reset-failed "badvpn@${p}" >/dev/null 2>&1
    systemctl enable --now --quiet "badvpn@${p}" 2>/dev/null
    sleep 1
    if systemctl is-active --quiet "badvpn@${p}"; then
      ok "UDPGW 127.0.0.1:${p}: BadVPN started"
    else
      err "UDPGW ${p} did not start: journalctl -u badvpn@${p} -n 20"; fail=1
    fi
  done
  return "$fail"
}

ug_status() {
  local p owner
  for p in $UG_PORTS; do
    owner=$(ug_owner "$p")
    if [[ -n "$owner" ]]; then ok "UDPGW 127.0.0.1:${p}: ${owner}"
    else warn "UDPGW ${p}: nothing listens"; fi
  done
}

ug_uninstall() {
  local p
  for p in $UG_PORTS; do systemctl disable --now --quiet "badvpn@${p}" >/dev/null 2>&1; done
  rm -f "$UG_UNIT"
  systemctl daemon-reload
  ok "BadVPN UDPGW instances removed (ssh-ws keeps its own 7300)."
}

case "${1:-}" in
  install)   ug_install ;;
  status)    ug_status ;;
  uninstall) ug_uninstall ;;
  *) echo "Usage: udpgw-setup install | status | uninstall"; exit 1 ;;
esac
