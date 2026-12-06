#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Write Squid's rules for the payload proxy on 3128
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Customers use 3128 to reach the SSH services on THIS server (payloads such
# as "CONNECT [host_port]"). Squid therefore relays only to this server's own
# addresses, and only to the ports customers use. Internal ports (81 nginx,
# 7300 UDPGW, 8081 API) and the rest of the internet stay out of reach.
#
# Debian's squid.conf refuses CONNECT to anything but 443, and any port below
# 1025 that is not listed, before it reads conf.d. The customer ports are
# added to SSL_ports and Safe_ports here, so "CONNECT ip:22/109/143" works;
# the allow rule below still limits where that can go.
#
#   squid-rules          rewrite the rules, keeping login mode if it is on
#   squid-rules open     no login
#   squid-rules login    require a login from /etc/squid/passwd
#   squid-rules --no-start [MODE]   the same, but a stopped Squid stays stopped
#
# The new file is checked with "squid -k parse" and the previous one is put
# back if Squid rejects it. "squid -k reconfigure" applies it without
# dropping connected clients.
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; }
[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

MAIN=/etc/squid/squid.conf
CONF=/etc/squid/conf.d/nadia.conf
PASSWD=/etc/squid/passwd
# Customer-facing ports on this server (see the port map in README.md).
PORTS="22 80 90 109 143 222 443 444 447 555 777 999 1194 2082 2083 2269 3303 8080 8443 8880 8888"

command -v squid >/dev/null 2>&1 || { err "Squid is not installed."; exit 1; }
[[ -f "$MAIN" ]] || { err "${MAIN} not found."; exit 1; }

# Every address of this server: the only destinations Squid relays to.
self_ips() {
  { hostname -I 2>/dev/null; cat /root/.ip 2>/dev/null; } | tr ' ' '\n' \
    | grep -E '^[0-9A-Fa-f.:]+$' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# --no-start: rewrite the rules but leave a stopped Squid stopped (updates).
nostart=0
[[ "${1:-}" == --no-start ]] && { nostart=1; shift; }
mode="${1:-}"
if [[ -z "$mode" ]]; then
  if grep -qs 'nadia_auth' "$CONF"; then mode=login; else mode=open; fi
fi
case "$mode" in
  open) ;;
  login) [[ -s "$PASSWD" ]] || { err "${PASSWD} is empty: set a user first."; exit 1; } ;;
  *) echo "usage: squid-rules [--no-start] [open|login]"; exit 2 ;;
esac

ips=$(self_ips); [[ -z "$ips" ]] && ips="127.0.0.1"

# Older squid.conf without conf.d: include it before the first "deny all",
# so these rules are read before that line, and drop what older installs
# wrote straight into the main file.
main_bak=""
if ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/squid/conf\.d/' "$MAIN"; then
  main_bak=$(mktemp); cp -fp "$MAIN" "$main_bak"
  mkdir -p /etc/squid/conf.d
  sed -i '/nadia_all\|nadia_self\|nadia_auth/d' "$MAIN"
  if grep -qE '^[[:space:]]*http_access[[:space:]]+deny[[:space:]]+all' "$MAIN"; then
    sed -i '0,/^[[:space:]]*http_access[[:space:]]\+deny[[:space:]]\+all/s//include \/etc\/squid\/conf.d\/*.conf\n&/' "$MAIN"
  else
    echo 'include /etc/squid/conf.d/*.conf' >>"$MAIN"
  fi
fi

# Debian lets "localhost" use Squid's cache manager, and customers' SSH
# tunnels reach Squid from 127.0.0.1: its reports (other customers'
# addresses, what they open) are closed.
MGR_RE='^[[:space:]]*http_access[[:space:]]+allow[[:space:]]+localhost[[:space:]]+manager[[:space:]]*$'
if grep -qE "$MGR_RE" "$MAIN"; then
  [[ -n "$main_bak" ]] || { main_bak=$(mktemp); cp -fp "$MAIN" "$main_bak"; }
  sed -i -E "s/${MGR_RE}/# & (closed by ssh-only: customer tunnels come from localhost)/" "$MAIN"
fi

conf_bak=""
[[ -f "$CONF" ]] && { conf_bak=$(mktemp); cp -fp "$CONF" "$conf_bak"; }

{
  echo "# Nadia VPN SSH Only: relay only to this server and only to the ports"
  echo "# customers use. Written by squid-rules (mode: ${mode}); login mode is set"
  echo "# from menu -> System -> Security Hardening."
  grep -qE '^[[:space:]]*http_port[[:space:]]+3128([[:space:]]|$)' "$MAIN" || echo "http_port 3128"
  if [[ "$mode" == login ]]; then
    echo "auth_param basic program /usr/lib/squid/basic_ncsa_auth ${PASSWD}"
    echo "auth_param basic realm Nadia VPN Proxy"
    echo "auth_param basic credentialsttl 2 hours"
    echo "acl nadia_auth proxy_auth REQUIRED"
  fi
  echo "acl nadia_self dst ${ips}"
  echo "acl nadia_ports port ${PORTS}"
  echo "acl SSL_ports port ${PORTS}"
  echo "acl Safe_ports port ${PORTS}"
  if [[ "$mode" == login ]]; then
    echo "http_access allow nadia_self nadia_ports nadia_auth"
  else
    echo "http_access allow nadia_self nadia_ports"
  fi
  echo "http_access deny all"
} >"$CONF"
chmod 644 "$CONF"

restore() {
  if [[ -n "$conf_bak" ]]; then cp -fp "$conf_bak" "$CONF"; else rm -f "$CONF"; fi
  [[ -n "$main_bak" ]] && cp -fp "$main_bak" "$MAIN"
}
cleanup() { rm -f "$conf_bak" "$main_bak"; }

if ! squid -k parse >/dev/null 2>&1; then
  err "Squid rejected the new rules; the previous ones were put back:"
  squid -k parse 2>&1 | grep -iE 'error|fatal' | head -3 | sed 's/^/    /'
  restore; cleanup; exit 1
fi

if systemctl is-active --quiet squid; then
  if ! squid -k reconfigure >/dev/null 2>&1; then
    err "squid -k reconfigure failed; the previous rules were put back."
    restore; squid -k reconfigure >/dev/null 2>&1; cleanup; exit 1
  fi
elif (( ! nostart )); then
  systemctl enable squid >/dev/null 2>&1
  systemctl restart squid >/dev/null 2>&1
fi
cleanup
ok "Squid (3128): relays to this server only, customer ports only (mode: ${mode})."
exit 0
