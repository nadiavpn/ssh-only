#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: HTTP API for websites (install, token, allowed IPs)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: api-setup install | uninstall [--purge] | refresh | status
#        api-setup token-show | token-new
#        api-setup allow-list | allow-add IP[/PREFIX] | allow-del IP[/PREFIX]
#        api-setup print-server
#
# The API (/vps/... on ports 80, 8080, 2082, 8880, 443, 447, 8443, 2083) lets
# a website create and manage accounts. Pieces:
#   nadia-api.socket   /run/nadia-api.sock, group haproxy: HAProxy sends
#                      /vps/ requests here (haproxy-cfg adds the route)
#   nadia-api.service  the HTTP server (Python, written below), user
#                      nadia-api, no network, read-only file system
#   nadia-api-exec.socket + nadia-api-exec@.service
#                      /run/nadia-api-exec.sock, group nadia-api: one root
#                      api-exec per account change
#   /etc/nadia-api     token (root only), token.sha256 and allow (readable
#                      by nadia-api); changes apply without a restart
#   /usr/local/share/nadia-api/swagger-ui
#                      Swagger UI files for /vps/docs/ (pinned release)
# ========================================================
. "${NADIA_LIB:-/usr/local/sbin/lib}/common.sh"
require_root

API_USER="nadia-api"
API_CONF="/etc/nadia-api"
API_LIB="/usr/local/lib/nadia-api"
API_SERVER="${API_LIB}/server.py"
API_SHARE="/usr/local/share/nadia-api"
API_ASSETS="${API_SHARE}/swagger-ui"
UNIT_DIR="/etc/systemd/system"
SW_VERSION="5.36.0"
# npm "integrity" of swagger-ui-dist-5.36.0.tgz
SW_SHA512="Lt6/Kb0gXmLdiabLhvso4VdJP9V7qJWB0zh0gzeXUV3+CMOTzMmvpJRSXN7EAjfwixwmoi9ezDbLHiexC7lA9A=="
SW_FILES="swagger-ui.css swagger-ui-bundle.js swagger-ui-standalone-preset.js favicon-32x32.png favicon-16x16.png LICENSE NOTICE"

api_installed() { [[ -f "${UNIT_DIR}/nadia-api.socket" && -f "$API_SERVER" ]]; }

# ---- token ----
# The token is kept in full for the menu (root only) and as SHA-256 for the
# server, which never sees the token itself.
token_write() {
  local tok="$1"
  ( umask 077; printf '%s\n' "$tok" >"${API_CONF}/token.tmp" ) || return 1
  mv -f "${API_CONF}/token.tmp" "${API_CONF}/token"
  ( umask 027; printf '%s\n' "$(printf '%s' "$tok" | sha256sum | cut -d' ' -f1)" >"${API_CONF}/token.sha256.tmp" ) || return 1
  chown root:"$API_USER" "${API_CONF}/token.sha256.tmp" && chmod 0640 "${API_CONF}/token.sha256.tmp"
  mv -f "${API_CONF}/token.sha256.tmp" "${API_CONF}/token.sha256"
}
token_new() { token_write "nadia_$(gen_pass 40)"; }
token_show() { cat "${API_CONF}/token" 2>/dev/null; }

conf_dir() {
  install -d -m 0750 -o root -g "$API_USER" "$API_CONF"
  [[ -f "${API_CONF}/allow" ]] || {
    printf '# IP addresses or networks allowed to call the API, one per line.\n# Example: 203.0.113.10  or  203.0.113.0/24  (0.0.0.0/0 = everyone)\n' \
      >"${API_CONF}/allow"; }
  chown root:"$API_USER" "${API_CONF}/allow"; chmod 0640 "${API_CONF}/allow"
  # The hash is written again from the token: a restore brings the token only.
  if [[ -s "${API_CONF}/token" ]]; then token_write "$(token_show)" || return 1
  else token_new || return 1; fi
  # Written by api-exec (root): the ISP and city in the answers.
  [[ -f "${API_CONF}/geo.json" ]] && chmod 0644 "${API_CONF}/geo.json"
  return 0
}

# ---- allowed IPs ----
# Prints the normalised network ("203.0.113.10/32" stays an address).
norm_net() {
  python3 -I -c '
import ipaddress, sys
try:
    n = ipaddress.ip_network(sys.argv[1].strip(), strict=False)
except ValueError:
    sys.exit(1)
print(n.network_address if n.prefixlen == n.max_prefixlen else n)' "$1"
}
allow_list() { grep -vE '^[[:space:]]*(#|$)' "${API_CONF}/allow" 2>/dev/null; }
# Exit 0: the network holds 127.0.0.1 or an address of this server;
# 2: it is nothing but such addresses (loopback, or this server alone);
# 1: neither. Words that are not addresses (get_ip can fail) are skipped.
net_is_local() {
  # shellcheck disable=SC2046
  python3 -I -c '
import ipaddress, sys
n = ipaddress.ip_network(sys.argv[1], strict=False)
local = []
for a in sys.argv[2:]:
    try:
        local.append(ipaddress.ip_address(a))
    except ValueError:
        pass
if n.network_address.is_loopback or (n.num_addresses == 1 and n.network_address in local):
    sys.exit(2)
sys.exit(0 if any(a.version == n.version and a in n for a in local) else 1)' \
    "$1" 127.0.0.1 ::1 $(hostname -I 2>/dev/null) $(get_ip) 2>/dev/null
}
allow_add() {
  local n rc; n=$(norm_net "$1") || { err "Not an IP address or network: $1"; return 1; }
  if allow_list | grep -qxF -- "$n"; then warn "${n} is already allowed."; return 0; fi
  net_is_local "$n"; rc=$?
  # A hand edit may have left the last line without its newline.
  [[ -s "${API_CONF}/allow" && -n "$(tail -c1 "${API_CONF}/allow")" ]] && echo >>"${API_CONF}/allow"
  printf '%s\n' "$n" >>"${API_CONF}/allow" || return 1
  ok "Allowed: ${n}"
  if (( rc == 2 )); then
    warn "${n} is this server itself: customers' tunnels come from it, so for"
    warn "them only the token protects the API. Add it only if your website runs"
    warn "on this server; otherwise add the website server's IP instead."
  elif (( rc == 0 )); then
    warn "${n} includes this server itself. Customers' SSH tunnels come from this"
    warn "server's addresses, so for them only the token protects the API."
  fi
}
allow_del() {
  local n tmp; n=$(norm_net "$1") || n="$1"
  allow_list | grep -qxF -- "$n" || { err "${n} is not in the list."; return 1; }
  tmp=$(mktemp "${API_CONF}/allow.XXXXXX") || return 1
  grep -vxF -- "$n" "${API_CONF}/allow" >"$tmp"
  chown root:"$API_USER" "$tmp"; chmod 0640 "$tmp"; mv -f "$tmp" "${API_CONF}/allow"
  ok "Removed: ${n}"
}

# ---- Swagger UI ----
swagger_install() {
  local have tmp ok_files=1 f
  have=$(cat "${API_ASSETS}/.version" 2>/dev/null)
  [[ "$have" == "$SW_VERSION" ]] && return 0
  tmp=$(mktemp -d) || return 1
  if curl -fsSL --max-time 120 -o "${tmp}/sw.tgz" \
       "https://registry.npmjs.org/swagger-ui-dist/-/swagger-ui-dist-${SW_VERSION}.tgz" \
     && [[ "$(openssl dgst -sha512 -binary "${tmp}/sw.tgz" | base64 -w0)" == "$SW_SHA512" ]]; then
    mkdir -p "${tmp}/x"
    local -a members=()
    for f in $SW_FILES; do members+=("package/${f}"); done
    tar -xzf "${tmp}/sw.tgz" -C "${tmp}/x" --no-same-owner "${members[@]}" 2>/dev/null
    for f in $SW_FILES; do [[ -s "${tmp}/x/package/${f}" ]] || ok_files=0; done
    if (( ok_files )); then
      install -d -m 0755 "$API_ASSETS"
      for f in $SW_FILES; do install -m 0644 "${tmp}/x/package/${f}" "${API_ASSETS}/${f}"; done
      printf '%s\n' "$SW_VERSION" >"${API_ASSETS}/.version"
      rm -rf "$tmp"; return 0
    fi
  fi
  rm -rf "$tmp"
  warn "Swagger UI ${SW_VERSION} could not be downloaded; the docs page loads it from jsDelivr instead."
  return 1
}

# ---- units ----
write_units() {
  cat >"${UNIT_DIR}/nadia-api.socket" <<'EOF'
[Unit]
Description=Nadia VPN HTTP API socket (HAProxy /vps/)

[Socket]
ListenStream=/run/nadia-api.sock
SocketUser=root
SocketGroup=haproxy
SocketMode=0660
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
EOF
  cat >"${UNIT_DIR}/nadia-api.service" <<EOF
[Unit]
Description=Nadia VPN HTTP API
Requires=nadia-api.socket
After=nadia-api.socket

[Service]
Type=simple
User=${API_USER}
Group=${API_USER}
ExecStart=/usr/bin/python3 -I ${API_SERVER}
Restart=on-failure
RestartSec=2
# It only talks over Unix sockets: no network, nothing writable.
PrivateNetwork=yes
RestrictAddressFamilies=AF_UNIX
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
# Other users' processes (and their command lines) stay hidden from it.
ProtectProc=invisible
ProcSubset=pid
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  cat >"${UNIT_DIR}/nadia-api-exec.socket" <<'EOF'
[Unit]
Description=Nadia VPN API account helper socket

[Socket]
ListenStream=/run/nadia-api-exec.sock
SocketUser=root
SocketGroup=nadia-api
SocketMode=0660
Accept=yes
MaxConnections=16
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
EOF
  cat >"${UNIT_DIR}/nadia-api-exec@.service" <<'EOF'
[Unit]
Description=Nadia VPN API account helper
CollectMode=inactive-or-failed

[Service]
Type=simple
ExecStart=/usr/local/sbin/api-exec
StandardInput=socket
StandardOutput=socket
StandardError=journal
RuntimeMaxSec=170
EOF
}

write_server() {
  install -d -m 0755 "$API_LIB"
  print_server >"${API_SERVER}.tmp" || return 1
  python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "${API_SERVER}.tmp" \
    || { rm -f "${API_SERVER}.tmp"; err "server.py does not parse"; return 1; }
  chmod 0644 "${API_SERVER}.tmp"; mv -f "${API_SERVER}.tmp" "$API_SERVER"
}

# ---- commands ----
do_install() {
  command -v python3 >/dev/null 2>&1 || {
    info "Installing python3..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3 >/dev/null 2>&1 \
      || { err "python3 could not be installed."; return 1; }
  }
  getent group haproxy >/dev/null || { err "HAProxy is not installed."; return 1; }
  [[ -x /usr/local/sbin/api-exec ]] || { err "/usr/local/sbin/api-exec is missing: update the scripts first."; return 1; }
  if ! getent passwd "$API_USER" >/dev/null; then
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin \
      --user-group "$API_USER" || { err "useradd ${API_USER} failed"; return 1; }
  fi
  conf_dir || return 1
  write_server || return 1
  swagger_install
  write_units
  systemctl daemon-reload
  systemctl enable --now nadia-api-exec.socket nadia-api.socket >/dev/null 2>&1 \
    || { err "The API sockets did not start: journalctl -u nadia-api.socket"; return 1; }
  systemctl enable nadia-api.service >/dev/null 2>&1
  systemctl restart nadia-api.service
  sleep 1
  systemctl is-active --quiet nadia-api.service \
    || { err "nadia-api did not start: journalctl -u nadia-api"; return 1; }
  # HAProxy: route /vps/ to the API (a reload, customers stay connected).
  /usr/local/sbin/haproxy-cfg || { err "HAProxy was not updated; the API is not reachable yet."; return 1; }
  ok "API installed."
  do_status
}

do_uninstall() {
  systemctl disable --now nadia-api.service nadia-api.socket nadia-api-exec.socket >/dev/null 2>&1
  rm -f "${UNIT_DIR}/nadia-api.socket" "${UNIT_DIR}/nadia-api.service" \
        "${UNIT_DIR}/nadia-api-exec.socket" "${UNIT_DIR}/nadia-api-exec@.service"
  systemctl daemon-reload
  [[ -x /usr/local/sbin/haproxy-cfg ]] && /usr/local/sbin/haproxy-cfg >/dev/null
  rm -rf "$API_LIB" "$API_SHARE"
  if [[ "${1:-}" == "--purge" ]]; then
    rm -rf "$API_CONF"
    getent passwd "$API_USER" >/dev/null && userdel "$API_USER" 2>/dev/null
  fi
  ok "API removed${1:+ (token and allowed IPs deleted)}."
}

# After a script update: new server code, same token and settings.
do_refresh() {
  api_installed || return 0
  local before after
  before=$(api_files_sum)
  conf_dir && write_server && write_units && systemctl daemon-reload || return 1
  swagger_install >/dev/null 2>&1
  after=$(api_files_sum)
  # Restarted only when its code or units changed (requests wait on the
  # socket for the second it takes).
  [[ "$before" == "$after" ]] || systemctl try-restart nadia-api.service
  return 0
}

# One checksum over the server code and its units.
api_files_sum() {
  cat "$API_SERVER" "${UNIT_DIR}/nadia-api.socket" "${UNIT_DIR}/nadia-api.service" \
      "${UNIT_DIR}/nadia-api-exec.socket" "${UNIT_DIR}/nadia-api-exec@.service" 2>/dev/null | md5sum
}

do_status() {
  local d; d=$(get_domain)
  ui_header "WEBSITE API"
  if api_installed; then
    ui_kv "Status" "$(systemctl is-active nadia-api.service 2>/dev/null)"
  else
    ui_kv "Status" "not installed" "$YELLOW"; ui_foot; return 0
  fi
  ui_kv "Base URL"  "https://${d}/vps/"
  ui_kv ""          "http://${d}/vps/"
  ui_kv "Docs"      "https://${d}/vps/docs/index.html"
  ui_kv "Header"    "Authorization: Bearer <token>"
  ui_kv "Token"     "$(token_show)" "$CYAN"
  ui_rule
  echo -e " ${WHITE}Allowed IPs:${NC}"
  local ips; ips=$(allow_list)
  if [[ -n "$ips" ]]; then sed 's/^/   /' <<<"$ips"; else echo -e "   ${YELLOW}none yet: every call is refused (add your website's IP)${NC}"; fi
  ui_foot
}

print_server() {
  cat <<'PYEOF'
"""Nadia VPN HTTP API: account management for a website (api-setup).

Runs as the unprivileged user nadia-api on a Unix socket that only HAProxy
can reach (HAProxy routes /vps/ to it on the HTTP and HTTPS ports and sets
X-Nadia-Client to the real client address). Account changes are handed to
the root helper api-exec over /run/nadia-api-exec.sock.

Every API call needs an allowed client IP (/etc/nadia-api/allow) and the
token (Authorization: Bearer <token>; /etc/nadia-api/token.sha256 holds its
SHA-256). The documentation under /vps/docs/ is public.
"""
import hashlib
import hmac
import ipaddress
import json
import os
import re
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from urllib.parse import urlsplit, unquote

CONF = os.environ.get("NADIA_API_CONF", "/etc/nadia-api")
EXEC_SOCK = os.environ.get("NADIA_API_EXEC", "/run/nadia-api-exec.sock")
ASSETS = os.environ.get("NADIA_API_ASSETS", "/usr/local/share/nadia-api/swagger-ui")
LISTEN = os.environ.get("NADIA_API_LISTEN", "")  # a Unix socket path, for tests
CLIENT_HEADER = "X-Nadia-Client"
VERSION = "1.2"
MAX_BODY = 16384
EXEC_TIMEOUT = 150
FAIL_LIMIT, FAIL_WINDOW = 20, 600          # bad tokens per IP, seconds
EXEC_SLOTS = threading.BoundedSemaphore(4)  # account changes at once

SWAGGER_VERSION = "5.36.0"
# Used only when the files could not be downloaded at install time.
SWAGGER_SRI = {
    "swagger-ui.css": "sha384-z/AtSaOHGn5MJ5auAHXUypohywlIWLBZo1jeGmhdpVIbCnFhxAH92cwdV41oyINc",
    "swagger-ui-bundle.js": "sha384-fUpRgC19yPykTqzdrUbdAg8NTiu16NEKf9U12J+IJWCg8/1mEI8f2+PEIz60Wyd+",
    "swagger-ui-standalone-preset.js": "sha384-My2aDM4r2Mbm3ybHcubKm9O9U8FEjvF/O5nGvE9YK5dzqOTbWEKa79RPJ1krdMaF",
}
ASSET_TYPES = {
    "swagger-ui.css": "text/css; charset=utf-8",
    "swagger-ui-bundle.js": "application/javascript; charset=utf-8",
    "swagger-ui-standalone-preset.js": "application/javascript; charset=utf-8",
    "favicon-32x32.png": "image/png",
    "favicon-16x16.png": "image/png",
}

RE_USER = re.compile(r"[A-Za-z0-9_]{3,32}")
RE_PASS = re.compile(r"[A-Za-z0-9._-]{6,64}")
RE_UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
RE_TIME = re.compile(r"[0-9]{1,6}[mhd]")
USER_RULE = "3-32 characters: letters, numbers, _"
PASS_RULE = "6-64 characters: letters, numbers, . _ -"

XRAY = ["vmess", "vless", "trojan", "shadowsocks"]
LABEL = {"sshvpn": "SSH", "vmess": "VMess", "vless": "VLESS",
         "trojan": "Trojan", "shadowsocks": "Shadowsocks"}


class ApiError(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code, self.msg = code, msg


# ---------------------------------------------------------------- input
def get(body, name, required=True):
    v = body.get(name)
    if v is None or (isinstance(v, str) and v.strip() == ""):
        if required:
            raise ApiError(400, f"{name} is required")
        return None
    return v


def num(v, name, lo, hi):
    if isinstance(v, bool):
        raise ApiError(400, f"{name} must be a number")
    if isinstance(v, int):
        n = v
    elif isinstance(v, float) and v.is_integer():
        n = int(v)
    elif isinstance(v, str) and re.fullmatch(r"[0-9]{1,7}", v.strip()):
        n = int(v.strip())
    else:
        raise ApiError(400, f"{name} must be a number")
    if not lo <= n <= hi:
        raise ApiError(400, f"{name} must be {lo}-{hi}")
    return str(n)


def user(v, name="username"):
    if not isinstance(v, str) or not RE_USER.fullmatch(v):
        raise ApiError(400, f"{name} must be {USER_RULE}")
    return v


def password(v, name="password"):
    if not isinstance(v, str) or not RE_PASS.fullmatch(v):
        raise ApiError(400, f"{name} must be {PASS_RULE}")
    return v


def secret(proto, v, name):
    if proto in ("vmess", "vless"):
        if not isinstance(v, str) or not RE_UUID.fullmatch(v):
            raise ApiError(400, f"{name} must be a UUID")
        return v.lower()
    return password(v, name)


def timelimit(v):
    if not isinstance(v, str) or not RE_TIME.fullmatch(v.strip()):
        raise ApiError(400, "timelimit must look like 30m, 2h or 1d")
    return v.strip()


def days(v, name="expired"):
    return num(v, name, 1, 3650)


def limitip(v):
    return num(v, "limitip", 0, 9999)


def kuota(v):
    return num(v, "kuota", 0, 999999)


def reset_bw(v):
    if not isinstance(v, str) or v.strip().lower() not in ("yes", "no"):
        raise ApiError(400, 'reset_bw must be "yes" or "no"')
    return v.strip().lower()


# --------------------------------------------------------------- routes
# Each route: method, path template, handler (path params, body) -> the
# api-exec request, and what the documentation says about it.
ROUTES = []


def route(method, path, tag, summary, desc="", body=None, body_required=True,
          params=(), ok="models.Response"):
    names = re.findall(r"{(\w+)}", path)
    rx = re.compile("^" + re.sub(r"{(\w+)}", r"([^/]+)", path) + "$")

    def deco(fn):
        ROUTES.append({"method": method, "path": path, "rx": rx, "names": names,
                       "fn": fn, "tag": tag, "summary": summary, "desc": desc,
                       "body": body, "body_required": body_required,
                       "params": dict(params), "ok": ok})
        return fn
    return deco


def build_routes():
    route("GET", "/vps/info", "Server", "Server info",
          "Host name, IP, ISP, city and the services this server runs. "
          "Handy to check the token and the IP allowlist.",
          ok="models.Response")(lambda pp, b: ["info"])

    for p in ["sshvpn"] + XRAY:
        L = LABEL[p]
        ssh = p == "sshvpn"
        proto = "ssh" if ssh else p
        upath = {"username": "Username"}

        # ---- create
        if ssh:
            route("POST", "/vps/sshvpn", "Create Account", "Create SSH account",
                  "Creates an SSH / OpenVPN / SlowDNS / ZiVPN account. "
                  "`expired` is a number of days, `limitip` 0 = unlimited.",
                  body="models.SshVpnInput", ok="models.SshVpnStyle")(
                lambda pp, b: ["ssh-create", user(get(b, "username")),
                               password(get(b, "password")),
                               limitip(get(b, "limitip")), days(get(b, "expired"))])
        else:
            route("POST", f"/vps/{p}all", "Create Account", f"Create {L} account",
                  f"Creates a {L} account (WebSocket TLS/none"
                  + ("" if p == "shadowsocks" else ", REALITY")
                  + "). `expired` = days, `kuota` = GB (0 = unlimited), "
                  "`limitip` 0 = unlimited. `uuidv2` is optional: "
                  + ("a UUID of your own." if p in ("vmess", "vless")
                     else f"a password of your own ({PASS_RULE}).")
                  + " Without it one is generated.",
                  body="models.XrayCreateInput", ok="models.Create_xray")(
                (lambda proto: lambda pp, b: [
                    "xr-create", proto, user(get(b, "username")),
                    limitip(get(b, "limitip")), days(get(b, "expired")),
                    kuota(get(b, "kuota")),
                    secret(proto, get(b, "uuidv2"), "uuidv2")
                    if get(b, "uuidv2", False) is not None else ""])(proto))

        # ---- trial
        tpath = "/vps/trialsshvpn" if ssh else f"/vps/trial{p}all"
        route("POST", tpath, "Trial Account", f"Create {L} trial account",
              "A trial account with a random username. `timelimit`: 30m, 2h, 1d "
              "(at most 7d). Optional `limitip` (default 1)"
              + ("." if ssh else " and `kuota` in GB (default 0 = unlimited)."),
              body="models.TrialAccount",
              ok="models.SshVpnStyle" if ssh else "models.Create_xray")(
            (lambda ssh, proto: lambda pp, b: (
                ["ssh-trial", timelimit(get(b, "timelimit")),
                 limitip(get(b, "limitip", False) if get(b, "limitip", False) is not None else 1)]
                if ssh else
                ["xr-trial", proto, timelimit(get(b, "timelimit")),
                 limitip(get(b, "limitip", False) if get(b, "limitip", False) is not None else 1),
                 kuota(get(b, "kuota", False) if get(b, "kuota", False) is not None else 0)]))(ssh, proto))

        # ---- check
        route("GET", f"/vps/checkconfig{p}/{{username}}", "Check Account",
              f"Check {L} account",
              "The account with its links, expiry and status "
              "(`active`, `locked`, `quota`, `iplimit`, `expired`).",
              params=upath, ok="models.SshVpnStyle" if ssh else "models.Create_xray")(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-get", user(pp["username"])] if ssh
                else ["xr-get", proto, user(pp["username"])])(ssh, proto))

        # ---- delete
        route("DELETE", f"/vps/delete{p}/{{username}}", "Delete Account",
              f"Delete {L} account", "Deletes the account and disconnects it.",
              params=upath)(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-delete", user(pp["username"])] if ssh
                else ["xr-delete", proto, user(pp["username"])])(ssh, proto))

        # ---- renew
        route("PATCH", f"/vps/renew{p}/{{username}}/{{expired}}", "Renew Account",
              f"Renew {L} account",
              "Adds `expired` days (from the current expiry, or from now if it "
              "has passed). An expired account comes back."
              + ("" if ssh else " The traffic used is reset; send `kuota` (GB) "
                 "in the body to change the quota too. An account locked with "
                 "the lock endpoint stays locked."),
              body=None if ssh else "models.RenewAccountInput", body_required=False,
              params={"username": "Username", "expired": "Days to add (1-3650)"},
              ok="models.RenewAccountStyle")(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-renew", user(pp["username"]), days(pp["expired"])] if ssh
                else ["xr-renew", proto, user(pp["username"]), days(pp["expired"])]
                + ([kuota(get(b, "kuota"))] if get(b, "kuota", False) is not None else []))(ssh, proto))

        # ---- lock / unlock
        route("PATCH", f"/vps/lock{p}/{{username}}", "Lock Account",
              f"Lock {L} account",
              "The account stops working (and is disconnected) until it is unlocked.",
              params=upath, ok="models.LockandUnlocked")(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-lock", user(pp["username"])] if ssh
                else ["xr-lock", proto, user(pp["username"])])(ssh, proto))
        if ssh:
            route("PATCH", "/vps/unlocksshvpn/{username}/{password}", "Unlock Account",
                  "Unlock SSH account",
                  "Unlocks the account and sets `password` as its password "
                  "(send the current one to keep it).",
                  params={"username": "Username", "password": f"Password ({PASS_RULE})"},
                  ok="models.LockandUnlocked")(
                lambda pp, b: ["ssh-unlock", user(pp["username"]), password(pp["password"])])
        else:
            route("PATCH", f"/vps/unlock{p}/{{username}}", "Unlock Account",
                  f"Unlock {L} account",
                  "Lifts any lock: the lock endpoint, Limit IP or quota. A quota "
                  "lock comes back within a minute unless the quota is raised "
                  "or the usage reset (changelimbw).",
                  params=upath, ok="models.LockandUnlocked")(
                (lambda proto: lambda pp, b: ["xr-unlock", proto, user(pp["username"])])(proto))

        # ---- modify
        route("PATCH", f"/vps/modify{p}", "Modify Account", f"Change {L} "
              + ("password" if ssh or p in ("trojan", "shadowsocks") else "UUID"),
              "`pass_uuid` is the new "
              + ("password." if ssh or p in ("trojan", "shadowsocks") else "UUID.")
              + ("" if ssh else " The old links stop working."),
              body="models.ModifyAccountInput",
              ok="models.SshVpnStyle" if ssh else "models.Create_xray")(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-modify", user(get(b, "username")), password(get(b, "pass_uuid"), "pass_uuid")]
                if ssh else
                ["xr-modify", proto, user(get(b, "username")),
                 secret(proto, get(b, "pass_uuid"), "pass_uuid")])(ssh, proto))

        # ---- limit IP
        route("POST", f"/vps/changelimip{p}", "Change Limit IP",
              f"Change {L} IP limit", "`limitip`: devices at once, 0 = unlimited.",
              body="models.IPStyle", ok="models.FeaturesChangeStyle")(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-limitip", user(get(b, "username")), limitip(get(b, "limitip"))] if ssh
                else ["xr-limitip", proto, user(get(b, "username")),
                      limitip(get(b, "limitip"))])(ssh, proto))
        route("POST", f"/vps/changelimipall{p}", "Change Limit IP",
              f"Change IP limit of every {L} account",
              "`limitip`: devices at once, 0 = unlimited.",
              body="models.IPAllStyle", ok="models.FeaturesChangeStyle")(
            (lambda ssh, proto: lambda pp, b:
                ["ssh-limitip", "*", limitip(get(b, "limitip"))] if ssh
                else ["xr-limitip", proto, "*", limitip(get(b, "limitip"))])(ssh, proto))

        # ---- quota (Xray only: SSH traffic is not counted per account)
        if not ssh:
            route("POST", f"/vps/changelimbw{p}", "Change Quota",
                  f"Change {L} quota",
                  "`kuota` in GB (0 = unlimited). `reset_bw`: \"yes\" sets the "
                  "traffic used back to 0. An account locked for its quota is "
                  "unlocked when it is under the new quota.",
                  body="models.BWStyle", ok="models.FeaturesChangeStyle")(
                (lambda proto: lambda pp, b: [
                    "xr-quota", proto, user(get(b, "username")), kuota(get(b, "kuota")),
                    reset_bw(get(b, "reset_bw"))])(proto))
            route("POST", f"/vps/changelimbwall{p}", "Change Quota",
                  f"Change quota of every {L} account",
                  "`kuota` in GB (0 = unlimited). `reset_bw`: \"yes\" sets the "
                  "traffic used back to 0.",
                  body="models.BWAllStyle", ok="models.FeaturesChangeStyle")(
                (lambda proto: lambda pp, b: [
                    "xr-quota", proto, "*", kuota(get(b, "kuota")),
                    reset_bw(get(b, "reset_bw"))])(proto))

    # ---- NoobzVPN: username + password, like SSH; quota like Xray.
    N = "NoobzVPN"
    nuser = {"username": "Username"}
    route("POST", "/vps/noobzvpn", "Create Account", "Create NoobzVPN account",
          "Creates a NoobzVPN account (NoobzVPN app: TCP and SSL ports). "
          "`username` 3-16 characters. `expired` = days, `limitip` = devices "
          "at once, `kuota` = GB; 0 = unlimited for both.",
          body="models.NoobzInput", ok="models.Create_noobz")(
        lambda pp, b: ["nz-create", user(get(b, "username")), password(get(b, "password")),
                       limitip(get(b, "limitip")), days(get(b, "expired")),
                       kuota(get(b, "kuota", False) if get(b, "kuota", False) is not None else 0)])
    route("POST", "/vps/trialnoobzvpn", "Trial Account", "Create NoobzVPN trial account",
          "A trial account with a random username and password. `timelimit`: "
          "30m, 2h, 1d (at most 7d). Optional `limitip` (default 1) and `kuota` "
          "in GB (default 0 = unlimited).",
          body="models.TrialAccount", ok="models.Create_noobz")(
        lambda pp, b: ["nz-trial", timelimit(get(b, "timelimit")),
                       limitip(get(b, "limitip", False) if get(b, "limitip", False) is not None else 1),
                       kuota(get(b, "kuota", False) if get(b, "kuota", False) is not None else 0)])
    route("GET", "/vps/checkconfignoobzvpn/{username}", "Check Account", "Check NoobzVPN account",
          "The account with its ports, expiry, traffic used and status "
          "(`active`, `locked`, `quota`, `iplimit`, `expired`).",
          params=nuser, ok="models.Create_noobz")(
        lambda pp, b: ["nz-get", user(pp["username"])])
    route("DELETE", "/vps/deletenoobzvpn/{username}", "Delete Account", "Delete NoobzVPN account",
          "Deletes the account.", params=nuser)(
        lambda pp, b: ["nz-delete", user(pp["username"])])
    route("PATCH", "/vps/renewnoobzvpn/{username}/{expired}", "Renew Account",
          "Renew NoobzVPN account",
          "Adds `expired` days (from the current expiry, or from now if it has "
          "passed). The traffic used is reset; send `kuota` (GB) in the body to "
          "change the quota too. An account locked with the lock endpoint stays locked.",
          body="models.RenewAccountInput", body_required=False,
          params={"username": "Username", "expired": "Days to add (1-3650)"},
          ok="models.RenewAccountStyle")(
        lambda pp, b: ["nz-renew", user(pp["username"]), days(pp["expired"])]
        + ([kuota(get(b, "kuota"))] if get(b, "kuota", False) is not None else []))
    route("PATCH", "/vps/locknoobzvpn/{username}", "Lock Account", "Lock NoobzVPN account",
          "The account stops working until it is unlocked.",
          params=nuser, ok="models.LockandUnlocked")(
        lambda pp, b: ["nz-lock", user(pp["username"])])
    route("PATCH", "/vps/unlocknoobzvpn/{username}", "Unlock Account", "Unlock NoobzVPN account",
          "Lifts any lock: the lock endpoint, the device limit or the quota (a "
          "quota lock comes back within a minute unless the quota is raised or "
          "the usage reset).",
          params=nuser, ok="models.LockandUnlocked")(
        lambda pp, b: ["nz-unlock", user(pp["username"])])
    route("PATCH", "/vps/modifynoobzvpn", "Modify Account", "Change NoobzVPN password",
          "`pass_uuid` is the new password.",
          body="models.ModifyAccountInput", ok="models.Create_noobz")(
        lambda pp, b: ["nz-modify", user(get(b, "username")), password(get(b, "pass_uuid"), "pass_uuid")])
    route("POST", "/vps/changelimipnoobzvpn", "Change Limit IP", "Change NoobzVPN device limit",
          "`limitip`: devices at once, 0 = unlimited. Too many devices lock the "
          "account for 15 minutes.",
          body="models.IPStyle", ok="models.FeaturesChangeStyle")(
        lambda pp, b: ["nz-limitip", user(get(b, "username")), limitip(get(b, "limitip"))])
    route("POST", "/vps/changelimipallnoobzvpn", "Change Limit IP",
          "Change device limit of every NoobzVPN account",
          "`limitip`: devices at once, 0 = unlimited.",
          body="models.IPAllStyle", ok="models.FeaturesChangeStyle")(
        lambda pp, b: ["nz-limitip", "*", limitip(get(b, "limitip"))])
    route("POST", "/vps/changelimbwnoobzvpn", "Change Quota", "Change NoobzVPN quota",
          "`kuota` in GB (0 = unlimited). `reset_bw`: \"yes\" sets the traffic "
          "used back to 0. An account locked for its quota is unlocked when it is "
          "under the new quota.",
          body="models.BWStyle", ok="models.FeaturesChangeStyle")(
        lambda pp, b: ["nz-quota", user(get(b, "username")), kuota(get(b, "kuota")),
                       reset_bw(get(b, "reset_bw"))])
    route("POST", "/vps/changelimbwallnoobzvpn", "Change Quota",
          "Change quota of every NoobzVPN account",
          "`kuota` in GB (0 = unlimited). `reset_bw`: \"yes\" sets the traffic used back to 0.",
          body="models.BWAllStyle", ok="models.FeaturesChangeStyle")(
        lambda pp, b: ["nz-quota", "*", kuota(get(b, "kuota")), reset_bw(get(b, "reset_bw"))])

    # ---- WireGuard: one key pair per account (one device); the answer
    # holds the whole client config. Quota like Xray.
    wuser = {"username": "Username"}
    route("POST", "/vps/wireguard", "Create Account", "Create WireGuard account",
          "Creates a WireGuard account. `expired` = days, `kuota` = GB (0 = "
          "unlimited). `data.wireguard.config` is the client config (it holds "
          "the client's private key): give it to the customer as a file or a QR code.",
          body="models.WgInput", ok="models.Create_wg")(
        lambda pp, b: ["wg-create", user(get(b, "username")), days(get(b, "expired")),
                       kuota(get(b, "kuota", False) if get(b, "kuota", False) is not None else 0)])
    route("POST", "/vps/trialwireguard", "Trial Account", "Create WireGuard trial account",
          "A trial account with a random username. `timelimit`: 30m, 2h, 1d "
          "(at most 7d). Optional `kuota` in GB (default 0 = unlimited).",
          body="models.TrialAccount", ok="models.Create_wg")(
        lambda pp, b: ["wg-trial", timelimit(get(b, "timelimit")),
                       kuota(get(b, "kuota", False) if get(b, "kuota", False) is not None else 0)])
    route("GET", "/vps/checkconfigwireguard/{username}", "Check Account", "Check WireGuard account",
          "The account with its client config, expiry, traffic used and status "
          "(`active`, `locked`, `quota`, `expired`).",
          params=wuser, ok="models.Create_wg")(
        lambda pp, b: ["wg-get", user(pp["username"])])
    route("DELETE", "/vps/deletewireguard/{username}", "Delete Account", "Delete WireGuard account",
          "Deletes the account; its config stops working at once.", params=wuser)(
        lambda pp, b: ["wg-delete", user(pp["username"])])
    route("PATCH", "/vps/renewwireguard/{username}/{expired}", "Renew Account",
          "Renew WireGuard account",
          "Adds `expired` days (from the current expiry, or from now if it has "
          "passed). The traffic used is reset; send `kuota` (GB) in the body to "
          "change the quota too. An account locked with the lock endpoint stays locked.",
          body="models.RenewAccountInput", body_required=False,
          params={"username": "Username", "expired": "Days to add (1-3650)"},
          ok="models.RenewAccountStyle")(
        lambda pp, b: ["wg-renew", user(pp["username"]), days(pp["expired"])]
        + ([kuota(get(b, "kuota"))] if get(b, "kuota", False) is not None else []))
    route("PATCH", "/vps/lockwireguard/{username}", "Lock Account", "Lock WireGuard account",
          "The account stops working until it is unlocked.",
          params=wuser, ok="models.LockandUnlocked")(
        lambda pp, b: ["wg-lock", user(pp["username"])])
    route("PATCH", "/vps/unlockwireguard/{username}", "Unlock Account", "Unlock WireGuard account",
          "Lifts a lock (a quota lock comes back within a minute unless the "
          "quota is raised or the usage reset).",
          params=wuser, ok="models.LockandUnlocked")(
        lambda pp, b: ["wg-unlock", user(pp["username"])])
    route("PATCH", "/vps/rekeywireguard/{username}", "Modify Account", "New WireGuard keys",
          "New keys for the account (a leaked or shared config): the old config "
          "stops working at once. The answer holds the new config.",
          params=wuser, ok="models.Create_wg")(
        lambda pp, b: ["wg-rekey", user(pp["username"])])
    route("POST", "/vps/changelimbwwireguard", "Change Quota", "Change WireGuard quota",
          "`kuota` in GB (0 = unlimited). `reset_bw`: \"yes\" sets the traffic "
          "used back to 0. An account locked for its quota is unlocked when it is "
          "under the new quota.",
          body="models.BWStyle", ok="models.FeaturesChangeStyle")(
        lambda pp, b: ["wg-quota", user(get(b, "username")), kuota(get(b, "kuota")),
                       reset_bw(get(b, "reset_bw"))])
    route("POST", "/vps/changelimbwallwireguard", "Change Quota",
          "Change quota of every WireGuard account",
          "`kuota` in GB (0 = unlimited). `reset_bw`: \"yes\" sets the traffic used back to 0.",
          body="models.BWAllStyle", ok="models.FeaturesChangeStyle")(
        lambda pp, b: ["wg-quota", "*", kuota(get(b, "kuota")), reset_bw(get(b, "reset_bw"))])


build_routes()


# ------------------------------------------------------------ swagger
def model(props, required=()):
    m = {"type": "object", "properties": props}
    if required:
        m["required"] = list(required)
    return m


def S(t="string", ex=None, desc=None, ref=None):
    if ref:
        return {"$ref": "#/definitions/" + ref}
    d = {"type": t}
    if ex is not None:
        d["example"] = ex
    if desc:
        d["description"] = desc
    return d


DEFINITIONS = {
    "models.SshVpnInput": model({
        "username": S(ex="budi01", desc=USER_RULE),
        "password": S(ex="rahasia123", desc=PASS_RULE),
        "expired": S("integer", 30, "days"),
        "limitip": S("integer", 2, "devices at once, 0 = unlimited")},
        ["username", "password", "expired", "limitip"]),
    "models.XrayCreateInput": model({
        "username": S(ex="budi01", desc=USER_RULE),
        "expired": S("integer", 30, "days"),
        "limitip": S("integer", 2, "devices at once, 0 = unlimited"),
        "kuota": S("integer", 100, "GB, 0 = unlimited"),
        "uuidv2": S(ex="", desc="optional: your own UUID (VMess/VLESS) or password (Trojan/Shadowsocks)")},
        ["username", "expired", "limitip", "kuota"]),
    "models.TrialAccount": model({
        "timelimit": S(ex="30m", desc="30m, 2h, 1d (at most 7d)"),
        "limitip": S("integer", 1, "optional, default 1"),
        "kuota": S("integer", 0, "optional (Xray), GB, default 0 = unlimited")},
        ["timelimit"]),
    "models.RenewAccountInput": model({
        "kuota": S("integer", 100, "optional (Xray): new quota in GB")}),
    "models.ModifyAccountInput": model({
        "username": S(ex="budi01"),
        "pass_uuid": S(ex="passwordbaru", desc="new password (SSH, Trojan, Shadowsocks) or UUID (VMess, VLESS)")},
        ["username", "pass_uuid"]),
    "models.IPStyle": model({"username": S(ex="budi01"), "limitip": S("integer", 2)},
                            ["username", "limitip"]),
    "models.IPAllStyle": model({"limitip": S("integer", 2)}, ["limitip"]),
    "models.BWStyle": model({"username": S(ex="budi01"), "kuota": S("integer", 100, "GB"),
                             "reset_bw": S(ex="no", desc='"yes" or "no"')},
                            ["username", "kuota", "reset_bw"]),
    "models.BWAllStyle": model({"kuota": S("integer", 100, "GB"),
                                "reset_bw": S(ex="no", desc='"yes" or "no"')},
                               ["kuota", "reset_bw"]),
    "models.Meta": model({"code": S("integer", 200), "status": S(ex="success"),
                          "message": S(ex="account created"),
                          "ip_address": S(ex="203.0.113.10", desc="the caller's IP as this server sees it")}),
    "models.Port": model({"tls": S(ex="443, 447, 8443, 2083"), "none": S(ex="80, 8080, 2082, 8880"),
                          "any": S(ex="80, 443"),
                          "grpc": S(ex="443, 447, 8443, 2083 (h2c: 80, 8080, 2082, 8880)"),
                          "xhttp": S(ex="443, 447, 8443, 2083, 80, 8080, 2082, 8880"),
                          "tcp": S(ex="443, 447, 8443, 2083, 80, 8080, 2082, 8880"),
                          "kcp": S(ex="udp 7102"), "reality": S(ex="443"),
                          "slowdns": S(ex="", desc="always empty: no Xray over SlowDNS")}),
    "models.Path": model({"stn": S(ex="/vless"), "multi": S(ex='any path containing "vless"'),
                          "grpc": S(ex="vless-grpc"), "up": S(ex="/vless-up"), "xhttp": S(ex="/vless-xhttp")}),
    "models.Link": model({"tls": S(), "none": S(), "uptls": S(), "upntls": S(), "grpc": S(), "grpcntls": S(),
                          "xhttptls": S(), "xhttpntls": S(), "tcptls": S(), "tcpntls": S(), "kcp": S(),
                          "reality": S(), "reality_udp443": S(),
                          "slowdns": S(ex="", desc="always empty: no Xray over SlowDNS")}),
    "models.Data": model({
        "hostname": S(ex="vpn.example.com"), "ip": S(ex="203.0.113.1"),
        "ISP": S(ex="Example ISP"), "CITY": S(ex="Jakarta"),
        "protocol": S(ex="vless"), "username": S(ex="budi01"),
        "uuid": S(ex="1b9d6bcd-bbfd-4b2d-9b5d-ab8dfbbd4bed", desc="UUID, or the password for Trojan/Shadowsocks"),
        "password": S(desc="Trojan/Shadowsocks only"),
        "expired": S(ex="2027-01-05", desc="expiry date (server time zone)"),
        "time": S(ex="14:30:00", desc="expiry time (server time zone)"),
        "timezone": S(ex="WIB"), "expired_at": S("integer", 1799999999, "expiry, Unix time"),
        "created_at": S("integer"), "limitip": S("integer", 2), "kuota": S("integer", 100, "GB, 0 = unlimited"),
        "used": S(ex="1.25 GB"), "quota_bytes": S("integer"), "used_bytes": S("integer"),
        "status": S(ex="active", desc="active, locked, quota, iplimit or expired"),
        "port": S(ref="models.Port"), "path": S(ref="models.Path"), "link": S(ref="models.Link"),
        "reality": model({"sni": S(), "publickey": S(), "shortid": S(), "flow": S(ex="xtls-rprx-vision"),
                          "flow_udp443": S(ex="xtls-rprx-vision-udp443")})}),
    "models.SshData": model({
        "hostname": S(ex="vpn.example.com"), "ip": S(ex="203.0.113.1"),
        "ISP": S(ex="Example ISP"), "CITY": S(ex="Jakarta"),
        "username": S(ex="budi01"), "password": S(ex="rahasia123"),
        "expired": S(ex="2027-01-05"), "time": S(ex="14:30:00"), "timezone": S(ex="WIB"),
        "expired_at": S("integer", 1799999999), "created_at": S("integer"),
        "limitip": S("integer", 2), "status": S(ex="active", desc="active, locked or expired"),
        "port": model({k: S() for k in ("openssh", "dropbear", "ws_none", "ws_tls", "ssl",
                                        "udpgw", "ovpn_tcp", "ovpn_udp", "slowdns", "zivpn")}),
        "payload": model({"ws": S()}),
        "link": model({"http_custom": S(), "ovpn_tcp": S(), "ovpn_udp": S()}),
        "slowdns": model({"ns": S(), "pubkey": S()})}),
    "models.NoobzInput": model({
        "username": S(ex="budi01", desc="3-16 characters: letters, numbers, _"),
        "password": S(ex="rahasia123", desc=PASS_RULE),
        "expired": S("integer", 30, "days"),
        "limitip": S("integer", 2, "devices at once, 0 = unlimited"),
        "kuota": S("integer", 100, "optional: GB, 0 = unlimited")},
        ["username", "password", "expired", "limitip"]),
    "models.NoobzData": model({
        "hostname": S(ex="vpn.example.com"), "ip": S(ex="203.0.113.1"),
        "ISP": S(ex="Example ISP"), "CITY": S(ex="Jakarta"),
        "protocol": S(ex="noobzvpn"), "username": S(ex="budi01"), "password": S(ex="rahasia123"),
        "expired": S(ex="2027-01-05"), "time": S(ex="14:30:00"), "timezone": S(ex="WIB"),
        "expired_at": S("integer", 1799999999), "created_at": S("integer"),
        "limitip": S("integer", 2, "devices at once"), "kuota": S("integer", 100, "GB, 0 = unlimited"),
        "used": S(ex="1.25 GB"), "quota_bytes": S("integer"), "used_bytes": S("integer"),
        "status": S(ex="active", desc="active, locked, quota, iplimit or expired"),
        "port": model({"tcp": S(ex="2086"), "ssl": S(ex="2087")})}),
    "models.Create_noobz": model({"meta": S(ref="models.Meta"), "data": S(ref="models.NoobzData")}),
    "models.WgInput": model({
        "username": S(ex="budi01", desc="3-32 characters: letters, numbers, _"),
        "expired": S("integer", 30, "days"),
        "kuota": S("integer", 100, "optional: GB, 0 = unlimited")},
        ["username", "expired"]),
    "models.WgData": model({
        "hostname": S(ex="vpn.example.com"), "ip": S(ex="203.0.113.1"),
        "ISP": S(ex="Example ISP"), "CITY": S(ex="Jakarta"),
        "protocol": S(ex="wireguard"), "username": S(ex="budi01"),
        "expired": S(ex="2027-01-05"), "time": S(ex="14:30:00"), "timezone": S(ex="WIB"),
        "expired_at": S("integer", 1799999999), "created_at": S("integer"),
        "limitip": S("integer", 1, "always 1: one key is one device"),
        "kuota": S("integer", 100, "GB, 0 = unlimited"),
        "used": S(ex="1.25 GB"), "quota_bytes": S("integer"), "used_bytes": S("integer"),
        "status": S(ex="active", desc="active, locked, quota or expired"),
        "port": model({"udp": S(ex="51820")}),
        "wireguard": model({"endpoint": S(ex="vpn.example.com:51820"), "address": S(ex="10.66.0.2/32"),
                            "dns": S(ex="1.1.1.1, 8.8.8.8"), "server_publickey": S(),
                            "config": S(desc="the client config file (holds the client's private key)")})}),
    "models.Create_wg": model({"meta": S(ref="models.Meta"), "data": S(ref="models.WgData")}),
    "models.Create_xray": model({"meta": S(ref="models.Meta"), "data": S(ref="models.Data")}),
    "models.SshVpnStyle": model({"meta": S(ref="models.Meta"), "data": S(ref="models.SshData")}),
    "models.Response": model({"meta": S(ref="models.Meta"), "data": S("object")}),
    "models.RenewAccountStyle": model({"meta": S(ref="models.Meta"), "data": model({
        "username": S(), "expired": S(), "time": S(), "expired_at": S("integer"),
        "kuota": S("integer", desc="Xray only")})}),
    "models.LockandUnlocked": model({"meta": S(ref="models.Meta"), "data": model({
        "username": S(), "status": S(), "expired": S(), "time": S(), "expired_at": S("integer")})}),
    "models.FeaturesChangeStyle": model({"meta": S(ref="models.Meta"), "data": S("object")}),
    "models.ResponseHandlerOld": model({"meta": S(ref="models.Meta"), "data": S("object")}),
}

API_DESCRIPTION = """Manage the accounts of this server from your own website.

**Authentication.** Every call needs the header `Authorization: Bearer <token>`
(the token is shown in the server menu: *API*). Click **Authorize** and paste
`Bearer <token>` to try the calls here.

**Allowed IPs.** Calls are accepted only from the IP addresses added in the
menu (*API > Allowed IPs*): normally your website's server. `meta.ip_address`
in every answer shows the address this server saw.

**Call it from your server, never from the browser:** the token must stay
secret. Base URL: `https://<this host>/vps/` (or `http://`).

**Answers** are JSON: `{"meta": {"code", "status", "message", "ip_address"}, "data": {...}}`.
`meta.code` is also the HTTP status: 200 done, 400 bad input, 401 bad token,
403 IP not allowed, 404 account not found, 409 name/UUID/password taken,
429 too many bad tokens, 500/503 server problem.

**Units.** `expired` = days, `kuota` = GB, `limitip` = devices at once;
0 means unlimited for `kuota` and `limitip`. Dates are in the server's time zone.
The traffic quota applies to VMess, VLESS, Trojan, Shadowsocks, NoobzVPN and
WireGuard; it is checked every minute. NoobzVPN usernames are 3-16 characters.
A WireGuard account is one device (one key pair); its answer holds the client config.
"""


def swagger_doc():
    paths = {}
    tags = []
    for r in ROUTES:
        if r["tag"] not in tags:
            tags.append(r["tag"])
        params = [{"type": "string", "description": desc, "name": n, "in": "path", "required": True}
                  for n, desc in r["params"].items()]
        if r["body"]:
            params.append({"description": "body json", "name": "request", "in": "body",
                           "required": r["body_required"],
                           "schema": {"$ref": "#/definitions/" + r["body"]}})
        op = {
            "security": [{"Bearer": []}],
            "description": r["desc"] or r["summary"],
            "consumes": ["application/json"],
            "produces": ["application/json"],
            "tags": [r["tag"]],
            "summary": r["summary"],
            "parameters": params,
            "responses": {
                "200": {"description": "OK", "schema": {"$ref": "#/definitions/" + r["ok"]}},
                "400": {"description": "Bad input", "schema": {"$ref": "#/definitions/models.Response"}},
                "401": {"description": "Unauthorized", "schema": {"$ref": "#/definitions/models.ResponseHandlerOld"}},
                "403": {"description": "IP not allowed", "schema": {"$ref": "#/definitions/models.Response"}},
                "404": {"description": "Account not found", "schema": {"$ref": "#/definitions/models.Response"}},
            },
        }
        paths.setdefault(r["path"], {})[r["method"].lower()] = op
    return {
        "swagger": "2.0",
        "info": {"description": API_DESCRIPTION, "title": "Nadia VPN API",
                 "contact": {"name": "Nadia VPN", "url": "https://github.com/nadiavpn/ssh-only"},
                 "license": {"name": "Apache 2.0", "url": "http://www.apache.org/licenses/LICENSE-2.0.html"},
                 "version": VERSION},
        "host": "", "basePath": "", "schemes": [],
        "tags": [{"name": t} for t in tags],
        "paths": paths,
        "definitions": DEFINITIONS,
        "securityDefinitions": {"Bearer": {"type": "apiKey", "name": "Authorization", "in": "header",
                                           "description": "Bearer <token>"}},
    }


DOC_JSON = json.dumps(swagger_doc(), indent=1).encode()


def index_html():
    local = all(os.path.isfile(os.path.join(ASSETS, f)) for f in SWAGGER_SRI)

    def src(f):
        if local:
            return f'"./{f}"'
        url = f"https://cdn.jsdelivr.net/npm/swagger-ui-dist@{SWAGGER_VERSION}/{f}"
        return f'"{url}" integrity="{SWAGGER_SRI[f]}" crossorigin="anonymous"'
    return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Nadia VPN API</title>
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <link rel="stylesheet" type="text/css" href={src("swagger-ui.css")}>
  <link rel="icon" type="image/png" href="./favicon-32x32.png" sizes="32x32">
  <link rel="icon" type="image/png" href="./favicon-16x16.png" sizes="16x16">
  <style>
    html {{ box-sizing: border-box; overflow-y: scroll; }}
    *, *:before, *:after {{ box-sizing: inherit; }}
    body {{ margin: 0; background: #fafafa; }}
  </style>
</head>
<body>
<div id="swagger-ui"></div>
<script src={src("swagger-ui-bundle.js")}></script>
<script src={src("swagger-ui-standalone-preset.js")}></script>
<script src="./init.js"></script>
</body>
</html>
""".encode()


# Separate file, so a Content-Security-Policy without 'unsafe-inline' fits.
INIT_JS = b"""window.onload = function () {
  window.ui = SwaggerUIBundle({
    url: "doc.json",
    dom_id: "#swagger-ui",
    validatorUrl: null,
    persistAuthorization: false,
    presets: [SwaggerUIBundle.presets.apis, SwaggerUIStandalonePreset],
    plugins: [SwaggerUIBundle.plugins.DownloadUrl],
    layout: "StandaloneLayout",
    docExpansion: "list",
    deepLinking: true,
    defaultModelsExpandDepth: 1
  });
};
"""


# ------------------------------------------------------- access control
class FileCache:
    """Re-reads a small file when it changes, so the menu's edits apply at once."""

    def __init__(self, path, parse):
        self.path, self.parse = path, parse
        self.key, self.value = None, parse("")
        self.lock = threading.Lock()

    def get(self):
        try:
            st = os.stat(self.path)
            key = (st.st_mtime_ns, st.st_size, st.st_ino)
        except OSError:
            key = None
        with self.lock:
            if key != self.key:
                text = ""
                if key is not None:
                    try:
                        with open(self.path, encoding="utf-8", errors="replace") as f:
                            text = f.read(65536)
                    except OSError:
                        text = ""
                self.key, self.value = key, self.parse(text)
            return self.value


def parse_allow(text):
    nets = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        try:
            nets.append(ipaddress.ip_network(line, strict=False))
        except ValueError:
            pass
    return nets


def parse_hashes(text):
    return [h for h in (x.strip().lower() for x in text.splitlines()) if re.fullmatch(r"[0-9a-f]{64}", h)]


ALLOW = FileCache(os.path.join(CONF, "allow"), parse_allow)
TOKENS = FileCache(os.path.join(CONF, "token.sha256"), parse_hashes)
FAILS = {}
FAILS_LOCK = threading.Lock()


def ip_allowed(ip):
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return False
    # Customers' tunnels (SSH, SlowDNS, ZiVPN) reach HAProxy from loopback:
    # never let that pass, even under a 0.0.0.0/0 entry.
    mapped = getattr(a, "ipv4_mapped", None)  # IPv6 only
    if a.is_loopback or (mapped is not None and mapped.is_loopback):
        return False
    return any(a.version == n.version and a in n for n in ALLOW.get())


def too_many_fails(ip):
    now = time.monotonic()
    with FAILS_LOCK:
        for k in [k for k, (n, t) in FAILS.items() if now - t > FAIL_WINDOW]:
            del FAILS[k]
        n, _ = FAILS.get(ip, (0, now))
        return n >= FAIL_LIMIT


def note_fail(ip):
    now = time.monotonic()
    with FAILS_LOCK:
        n, t = FAILS.get(ip, (0, now))
        FAILS[ip] = (n + 1, t)


def token_ok(header):
    tok = (header or "").strip()
    if tok[:7].lower() == "bearer ":
        tok = tok[7:].strip()
    if not tok or len(tok) > 256:
        return False
    h = hashlib.sha256(tok.encode("utf-8", "replace")).hexdigest()
    ok = False
    for x in TOKENS.get():
        ok |= hmac.compare_digest(h, x)
    return ok


# ---------------------------------------------------------- root helper
def run_exec(argv):
    for a in argv:
        if not isinstance(a, str) or "\0" in a or len(a) > 1024:
            raise ApiError(400, "invalid request")
    payload = b"".join(a.encode() + b"\0" for a in argv)
    if not EXEC_SLOTS.acquire(timeout=60):
        raise ApiError(503, "server busy, try again")
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(EXEC_TIMEOUT)
        try:
            s.connect(EXEC_SOCK)
            s.sendall(payload)
            s.shutdown(socket.SHUT_WR)
            buf = b""
            while len(buf) < (1 << 20):
                chunk = s.recv(65536)
                if not chunk:
                    break
                buf += chunk
        finally:
            s.close()
    except OSError as e:
        log(f"api-exec: {e}")
        raise ApiError(503, "account service unavailable")
    finally:
        EXEC_SLOTS.release()
    try:
        res = json.loads(buf.decode("utf-8", "replace"))
        code = int(res["code"])
        return code, str(res.get("message", "")), res.get("data") or {}
    except (ValueError, KeyError, TypeError):
        log("api-exec: unreadable answer")
        raise ApiError(500, "internal error")


def log(msg):
    sys.stderr.write(msg + "\n")
    sys.stderr.flush()


# ----------------------------------------------------------------- HTTP
class Handler(BaseHTTPRequestHandler):
    server_version = "NadiaAPI"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 30

    def address_string(self):
        return self.client_ip() or "-"

    def log_request(self, code="-", size="-"):
        pass  # api calls are logged in dispatch, without secrets in paths

    def log_message(self, fmt, *args):
        log(f"{self.address_string()} {fmt % args}")

    def client_ip(self):
        v = (self.headers.get(CLIENT_HEADER, "") if getattr(self, "headers", None) else "").strip()
        try:
            a = ipaddress.ip_address(v)
        except ValueError:
            return ""
        if a.version == 6 and a.ipv4_mapped:
            a = a.ipv4_mapped
        return str(a)

    # -- output
    def send_body(self, code, ctype, body, extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True

    def send_api(self, code, message, data=None):
        meta = {"code": code, "status": "success" if code == 200 else "failed",
                "message": message, "ip_address": self.client_ip()}
        body = json.dumps({"meta": meta, "data": data if data is not None else {}},
                          ensure_ascii=False).encode()
        self.send_body(code, "application/json; charset=utf-8", body, {"Cache-Control": "no-store"})

    # -- input
    def read_body(self):
        te = self.headers.get("Transfer-Encoding", "").lower()
        if "chunked" in te:
            data = b""
            while True:
                line = self.rfile.readline(64)
                try:
                    size = int(line.split(b";")[0].strip(), 16)
                except ValueError:
                    raise ApiError(400, "bad chunked body")
                if size < 0:
                    raise ApiError(400, "bad chunked body")
                if size == 0:
                    self.rfile.readline(1024)
                    break
                if len(data) + size > MAX_BODY:
                    raise ApiError(413, "body too large")
                data += self.rfile.read(size)
                self.rfile.readline(8)
        else:
            try:
                n = int(self.headers.get("Content-Length", "0") or "0")
            except ValueError:
                raise ApiError(400, "bad Content-Length")
            if n < 0 or n > MAX_BODY:
                raise ApiError(413, "body too large")
            data = self.rfile.read(n) if n else b""
        if not data.strip():
            return {}
        try:
            body = json.loads(data.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise ApiError(400, "body must be JSON")
        if not isinstance(body, dict):
            raise ApiError(400, "body must be a JSON object")
        return body

    # -- docs
    def docs(self, path):
        name = path[len("/vps/docs"):].lstrip("/") or ""
        if self.command not in ("GET", "HEAD"):
            return self.send_body(405, "text/plain", b"method not allowed\n", {"Allow": "GET, HEAD"})
        if name == "":
            return self.send_body(301, "text/plain", b"", {"Location": "/vps/docs/index.html"})
        csp = ("default-src 'none'; script-src 'self' https://cdn.jsdelivr.net; "
               "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; img-src 'self' data:; "
               "connect-src 'self'; frame-ancestors 'none'")
        if name == "index.html":
            return self.send_body(200, "text/html; charset=utf-8", index_html(),
                                  {"Content-Security-Policy": csp, "Cache-Control": "no-cache"})
        if name == "init.js":
            return self.send_body(200, "application/javascript; charset=utf-8", INIT_JS,
                                  {"Cache-Control": "no-cache"})
        if name == "doc.json":
            return self.send_body(200, "application/json; charset=utf-8", DOC_JSON,
                                  {"Cache-Control": "no-cache"})
        if name in ASSET_TYPES:
            try:
                with open(os.path.join(ASSETS, name), "rb") as f:
                    data = f.read()
            except OSError:
                return self.send_body(404, "text/plain", b"not found\n")
            return self.send_body(200, ASSET_TYPES[name], data, {"Cache-Control": "public, max-age=86400"})
        return self.send_body(404, "text/plain", b"not found\n")

    # -- API
    def dispatch(self):
        ip = self.client_ip()
        try:
            path = unquote(urlsplit(self.path).path)
        except ValueError:
            path = ""
        if path == "/vps/docs" or path.startswith("/vps/docs/"):
            return self.docs(path)
        if not ip:
            # Not through HAProxy: nothing else may connect to this socket.
            return self.send_api(403, "forbidden")
        if not ip_allowed(ip):
            log(f"{ip} {self.command} refused: IP not allowed")
            return self.send_api(403, f"IP {ip} is not allowed: add it in the server menu (API > Allowed IPs)")
        if too_many_fails(ip):
            return self.send_api(429, "too many bad tokens, wait 10 minutes")
        if not token_ok(self.headers.get("Authorization")):
            note_fail(ip)
            log(f"{ip} {self.command} refused: bad token")
            return self.send_api(401, "Unauthorized")
        if len(path) > 1 and path.endswith("/"):
            path = path[:-1]
        match, allowed = None, []
        for r in ROUTES:
            m = r["rx"].match(path)
            if m:
                allowed.append(r["method"])
                if r["method"] == self.command:
                    match = (r, dict(zip(r["names"], m.groups())))
        if not match:
            if allowed:
                self.send_api(405, f"method not allowed: use {', '.join(sorted(set(allowed)))}")
            else:
                self.send_api(404, "endpoint not found")
            return
        r, pp = match
        try:
            body = self.read_body() if self.command in ("POST", "PATCH", "PUT") else {}
            argv = r["fn"](pp, body)
            code, message, data = run_exec(argv)
        except ApiError as e:
            code, message, data = e.code, e.msg, {}
        log(f"{ip} {self.command} {r['path']} -> {code}")
        self.send_api(code, message, data)

    def do_GET(self):
        self.dispatch()

    do_HEAD = do_POST = do_PATCH = do_PUT = do_DELETE = do_GET

    def do_OPTIONS(self):
        self.send_body(204, "text/plain", b"", {"Allow": "GET, POST, PATCH, DELETE"})


class Server(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    address_family = socket.AF_UNIX
    request_queue_size = 64

    def server_bind(self):
        # The socket is bound already (systemd) or here (tests); HTTPServer's
        # own server_bind looks up a host name, which a Unix socket has not.
        if LISTEN:
            try:
                os.unlink(LISTEN)
            except FileNotFoundError:
                pass
            self.socket.bind(LISTEN)
            os.chmod(LISTEN, 0o660)
        self.server_name, self.server_port = "nadia-api", 0


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--doc":
        sys.stdout.write(DOC_JSON.decode() + "\n")
        return
    if LISTEN:
        srv = Server(LISTEN, Handler)
    else:
        if os.environ.get("LISTEN_PID") != str(os.getpid()) or os.environ.get("LISTEN_FDS") != "1":
            log("nadia-api: start it with its systemd socket (nadia-api.socket)")
            sys.exit(1)
        srv = Server("", Handler, bind_and_activate=False)
        srv.socket.close()
        srv.socket = socket.socket(fileno=3)
    log(f"nadia-api {VERSION}: {len(ROUTES)} endpoints")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
PYEOF
}

usage() {
  sed -n '9,12p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

case "${1:-}" in
  install)      do_install ;;
  uninstall)    do_uninstall "${2:-}" ;;
  refresh)      do_refresh ;;
  status)       do_status ;;
  token-show)   api_installed || { err "The API is not installed."; exit 1; }; token_show ;;
  token-new)    api_installed || { err "The API is not installed."; exit 1; }
                token_new && ok "New token: $(token_show)" ;;
  allow-list)   allow_list ;;
  allow-add)    [[ -n "${2:-}" ]] || usage
                api_installed || { err "The API is not installed."; exit 1; }
                allow_add "$2" ;;
  allow-del)    [[ -n "${2:-}" ]] || usage; allow_del "$2" ;;
  print-server) print_server ;;
  *)            usage ;;
esac
