#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Connection tracking sized for a VPN server
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: sys-tune          write and apply (installer, menu-update); safe to
#                          run again, nobody is disconnected
#        sys-tune status   show the values in force
#
# Every connection through this server (HAProxy, Xray's outbound, WireGuard
# and OpenVPN NAT) has a conntrack entry. The kernel's defaults are made for
# desktops: 8192 entries on a 1 GB VPS, and an established TCP entry kept 5
# days after its last packet. Dead entries pile up until the table is full,
# and then new connections are dropped ("nf_conntrack: table full").
#   - nf_conntrack_max 65536 (memory is used per entry, only when in use;
#     the hash table, 16384 buckets or the kernel's own if bigger, 128 KB);
#   - established TCP 7440 s: the shortest idle time RFC 5382 allows NAT,
#     so idle tunnels through NAT keep working.
# nf_conntrack is loaded at boot (modules-load.d), before sysctl applies
# these, or its keys would not exist yet.
# ========================================================
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }

CT_MAX=65536
CT_BUCKETS=16384
CT_ESTABLISHED=7440
SYSCTL_FILE="/etc/sysctl.d/90-nadia-conntrack.conf"
MODLOAD_FILE="/etc/modules-load.d/nadia-conntrack.conf"
MODPROBE_FILE="/etc/modprobe.d/nadia-conntrack.conf"

apply() {
  local cur buckets
  echo "nf_conntrack" >"$MODLOAD_FILE"
  modprobe nf_conntrack 2>/dev/null
  # Never fewer buckets than the kernel chose (it gives a bigger server
  # more), at boot as well as now.
  cur=$(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || echo 0)
  [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
  buckets=$(( cur > CT_BUCKETS ? cur : CT_BUCKETS ))
  echo "options nf_conntrack hashsize=${buckets}" >"$MODPROBE_FILE"
  if (( cur < buckets )); then
    echo "$buckets" >/sys/module/nf_conntrack/parameters/hashsize 2>/dev/null
  fi
  cat >"$SYSCTL_FILE" <<EOF
# Nadia VPN SSH Only (sys-tune): conntrack sized for a VPN server.
net.netfilter.nf_conntrack_max = ${CT_MAX}
net.netfilter.nf_conntrack_tcp_timeout_established = ${CT_ESTABLISHED}
EOF
  # Raise only: a bigger value set by hand stays.
  cur=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)
  if (( cur < CT_MAX )); then
    sysctl -q -w net.netfilter.nf_conntrack_max="$CT_MAX"
  else
    sed -i "s/^net.netfilter.nf_conntrack_max = .*/net.netfilter.nf_conntrack_max = ${cur}/" "$SYSCTL_FILE"
  fi
  sysctl -q -w net.netfilter.nf_conntrack_tcp_timeout_established="$CT_ESTABLISHED"
}

status() {
  echo "conntrack entries : $(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null) / $(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)"
  echo "hash buckets      : $(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null)"
  echo "tcp established   : $(sysctl -n net.netfilter.nf_conntrack_tcp_timeout_established 2>/dev/null) s"
  echo "congestion control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) ($(sysctl -n net.core.default_qdisc 2>/dev/null))"
}

case "${1:-}" in
  "")     apply ;;
  status) status ;;
  *) echo "Usage: sys-tune [status]"; exit 1 ;;
esac
