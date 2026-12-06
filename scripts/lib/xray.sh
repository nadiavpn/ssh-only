#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Xray accounts (VMess, VLESS, Trojan, Shadowsocks): config
#              built from the database, REALITY keys, share links
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# How the traffic reaches Xray (HAProxy owns every public port; Xray listens
# on 127.0.0.1 only, so it never competes with the SSH stack for a port):
#
#  - WebSocket on 80/8080/2082/8880 and, after TLS, on 443/447/8443/2083:
#    a request line whose path contains vmess / vless / trojan / ss-ws goes
#    to HAProxy's xray_ws frontend, which rewrites the path to the inbound's
#    own (/vmess, /vless, /trojan-ws, /ss-ws). So any path that contains the
#    word works ("custom path"), any Host/SNI works (bug host), and a dummy
#    request sent before the real one ("custom payload") gets 200 OK.
#    Everything else keeps going to the SSH WS engine, as before.
#  - REALITY on 443: HAProxy reads the SNI before TLS. A REALITY name goes to
#    the vless-reality inbound; any other name is TLS-terminated by HAProxy
#    as before. A client that is not REALITY but uses a REALITY name is passed
#    on by Xray to HAProxy's own TLS (target 127.0.0.1:10444), so an SSH
#    customer who happens to use that SNI still connects.
#    VLESS (vision) is handled by the REALITY inbound; Trojan and VMess fall
#    back from it to trojan-raw and then vmess-raw.
#  - SlowDNS: dnstt forwards to HAProxy's dns_mux (127.0.0.1:10022). A stream
#    that starts with "SSH-" (or sends nothing) goes to Dropbear as before;
#    anything else goes to vless-raw, which falls back to trojan-raw and
#    vmess-raw the same way.
#  - HTTPUpgrade: the same ports, paths exactly /vmess-up, /vless-up,
#    /trojan-up (a query is allowed, but not ?ed=: Xray's HTTPUpgrade early
#    data loses bytes, tested with v26.11.9 alone), any Host. It cannot
#    share the WebSocket paths: new cores send Sec-WebSocket-Key too, and
#    old ones send none, which HAProxy's HTTP mode refuses. So the TCP
#    frontends pick these request lines out and pass them on unparsed (PROXY
#    protocol), and the path is not rewritten.
#  - XHTTP: paths /vmess-xhttp, /vless-xhttp, /trojan-xhttp, on the same
#    ports (HTTP/1.1 through xray_ws, HTTP/2 through xray_h2), not rewritten:
#    the session ids follow the path.
#  - gRPC: HTTP/2 only. TLS offers ALPN h2 first (apps with a browser
#    fingerprint offer h2 and http/1.1, and gRPC needs h2), but only a
#    stream that starts with the HTTP/2 preface goes to the xray_h2
#    frontend, TLS or plain (h2c): an SSH or WS client that offers h2 and
#    sends its usual payload is routed as before. xray_h2 routes gRPC by
#    content-type: a service name that contains the word reaches
#    vmess-grpc, vless-grpc or trojan-grpc. It also serves /vps/ (API) and
#    /nadia/ (nginx) to browsers and website clients that speak HTTP/2.
#  - TCP (raw) on the HAProxy ports, plain and TLS: a VLESS header (first
#    byte 0) or a Trojan one (56 hex digits, CRLF) goes to vless-raw, which
#    falls back to trojan-raw. VMess has no fixed bytes to tell it from SSH
#    payloads: VMess TCP stays on REALITY and SlowDNS.
#  - mKCP: public UDP ports of its own (XR_PORT_KCP_*). VLESS and Trojan
#    use TLS there (apps refuse them without), with the panel's certificate.
#    Left out (xr_kcp_ok) while another program or a UDP Custom range holds
#    one of the ports, or there is no certificate: Xray would not start.
# ========================================================
[[ -n "${__AS_XRAY_LOADED:-}" ]] && return 0
__AS_XRAY_LOADED=1

. "$(dirname "${BASH_SOURCE[0]}")/account.sh"

XR_VERSION="v26.11.9"
# sha256 of Xray-linux-64.zip / Xray-linux-arm64-v8a.zip for XR_VERSION, from
# the release's .dgst files. xray-setup refuses a download that differs.
XR_SHA256_AMD64="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"
XR_SHA256_ARM64="64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be"
# Not v26.1.23, the last release with the TLS option allowInsecure: that
# option is only read by Xray as a client (apps), never by this server, and
# v26.1.23 cannot put its API on a Unix socket (see XR_API_SOCK), so every
# account change would restart Xray. Old apps still get allowInsecure=1 in
# the links (xr_links).

XR_BIN="/usr/local/bin/xray"
XR_ASSETS="/usr/local/share/xray"
XR_CONF_DIR="/usr/local/etc/xray"
XR_CONF="${XR_CONF_DIR}/config.json"
XR_FAILED="${XR_CONF_DIR}/.config.failed.json"   # the last config Xray would not run with
XR_PENDING="${XR_CONF_DIR}/.apply-pending"        # config written, not yet in the running Xray
XR_STATE="${AS_ETC}/xray"
XR_REALITY="${XR_STATE}/reality.conf"
XR_LOG_DIR="/var/log/xray"
XR_ACCESS_LOG="${XR_LOG_DIR}/access.log"
XR_ERROR_LOG="${XR_LOG_DIR}/error.log"
XR_UNIT="/etc/systemd/system/xray.service"
XR_SERVICE="xray"
# Xray's API (add and remove users without a restart). A Unix socket in a
# directory only the xray user and root can enter: customers' tunnels reach
# TCP ports on 127.0.0.1, but not this.
XR_RUN_DIR="/run/xray"
XR_API_SOCK="${XR_RUN_DIR}/api.sock"

XR_PROTOS="vmess vless trojan shadowsocks"
XR_PROTOS_SQL="'vmess','vless','trojan','shadowsocks'"
XR_SS_METHOD="aes-128-gcm"

# Internal ports, all on 127.0.0.1.
XR_PORT_VMESS_WS=10001
XR_PORT_VLESS_WS=10002
XR_PORT_TROJAN_WS=10003
XR_PORT_SS_WS=10004
XR_PORT_TROJAN_RAW=10005
XR_PORT_VMESS_RAW=10006
XR_PORT_VLESS_RAW=10007
XR_PORT_REALITY=10443
XR_PORT_TLS_LOCAL=10444   # HAProxy's own TLS, behind the SNI split on 443
XR_PORT_DNS_MUX=10022     # HAProxy, the SlowDNS forward target
XR_PORT_WS_HTTP=10080     # HAProxy's HTTP-mode frontend for Xray WebSocket
XR_PORT_H2=10082          # HAProxy's HTTP/2 frontend (gRPC, XHTTP over h2)
XR_PORT_VMESS_HU=10011    # HTTPUpgrade
XR_PORT_VLESS_HU=10012
XR_PORT_TROJAN_HU=10013
XR_PORT_VMESS_GRPC=10031
XR_PORT_VLESS_GRPC=10032
XR_PORT_TROJAN_GRPC=10033
XR_PORT_VMESS_XHTTP=10041
XR_PORT_VLESS_XHTTP=10042
XR_PORT_TROJAN_XHTTP=10043
# mKCP: public UDP, on every address.
XR_PORT_KCP_VMESS=7101
XR_PORT_KCP_VLESS=7102
XR_PORT_KCP_TROJAN=7103
# The panel's certificate, for the TLS that Xray serves itself (mKCP).
XR_TLS_CRT="${XR_CONF_DIR}/tls.crt"
XR_TLS_KEY="${XR_CONF_DIR}/tls.key"

# SlowDNS clients reach the server through a local dnstt-client listener.
XR_SLOWDNS_LOCAL="127.0.0.1:2222"

# "Onering" links (VMess, VLESS, Trojan over WS TLS) for the Onering builds
# of Xray / v2rayNG: the app connects to the bug host and reads the SNI
# "onering:<domain>:<bug host>" itself. The server side is the ordinary WS
# TLS inbound, reached through Cloudflare (the domain proxied, WebSockets
# on). The bug host is one per server, set in the Xray settings menu.
XR_ONERING_FILE="${AS_ETC}/xray-onering-bug"
# Present: BitTorrent through Xray is refused (menu Anti-Abuse). Torrents are
# the usual source of copyright complaints that get a VPN server suspended.
# Needs sniffing on the inbounds (routeOnly: the destination is not changed).
XR_BT_FILE="${AS_ETC}/xray-block-torrent"
XR_ONERING_DEFAULT="support.zoom.us"
xr_onering_bug() {
  local b=""; [[ -f "$XR_ONERING_FILE" ]] && b=$(tr -d '[:space:]' <"$XR_ONERING_FILE")
  xr_valid_host "$b" && echo "${b,,}" || echo "$XR_ONERING_DEFAULT"
}

xr_proto_ok() { case "$1" in vmess|vless|trojan|shadowsocks) return 0 ;; esac; return 1; }

xr_label() {
  case "$1" in
    vmess) echo "VMess" ;; vless) echo "VLESS" ;; trojan) echo "Trojan" ;;
    shadowsocks) echo "Shadowsocks" ;; *) echo "$1" ;;
  esac
}

xr_ws_path() {
  case "$1" in
    vmess) echo "/vmess" ;; vless) echo "/vless" ;; trojan) echo "/trojan-ws" ;;
    shadowsocks) echo "/ss-ws" ;;
  esac
}

xr_hu_path() {
  case "$1" in vmess) echo "/vmess-up" ;; vless) echo "/vless-up" ;; trojan) echo "/trojan-up" ;; esac
}

xr_grpc_service() {
  case "$1" in vmess) echo "vmess-grpc" ;; vless) echo "vless-grpc" ;; trojan) echo "trojan-grpc" ;; esac
}
xr_xhttp_path() {
  case "$1" in vmess) echo "/vmess-xhttp" ;; vless) echo "/vless-xhttp" ;; trojan) echo "/trojan-xhttp" ;; esac
}
# Whether mKCP can be served: its UDP ports free (or Xray's own), outside a
# UDP Custom (ZiVPN) range and WireGuard's port, and the certificate copy in
# place. A socket without a process (the kernel's WireGuard) counts as taken.
xr_kcp_ok() {
  local p socks l lo hi wgp
  [[ -s "$XR_TLS_CRT" && -s "$XR_TLS_KEY" ]] || return 1
  l=$(jq -r '.listen // empty' /etc/zivpn/config.json 2>/dev/null); l=${l#:}
  wgp=$(sed -n 's/^PORT=\([0-9]\{1,5\}\)$/\1/p' "${AS_ETC}/wg.conf" 2>/dev/null)
  for p in "$XR_PORT_KCP_VMESS" "$XR_PORT_KCP_VLESS" "$XR_PORT_KCP_TROJAN"; do
    if [[ "$l" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
      lo=$((10#${BASH_REMATCH[1]})); hi=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
      (( lo <= p && p <= hi )) && return 1
    fi
    [[ "$wgp" == "$p" ]] && return 1
    socks=$(ss -lunpH "sport = :${p}" 2>/dev/null)
    [[ -z "$socks" ]] || ! grep -qv 'users:(("xray"' <<<"$socks" || return 1
  done
  return 0
}

# Whether the running config serves mKCP for PROTO (links follow it).
xr_kcp_live() { jq -e --arg t "$1-kcp" 'any(.inbounds[]?; .tag == $t)' "$XR_CONF" >/dev/null 2>&1; }

xr_kcp_port() {
  case "$1" in vmess) echo "$XR_PORT_KCP_VMESS" ;; vless) echo "$XR_PORT_KCP_VLESS" ;; trojan) echo "$XR_PORT_KCP_TROJAN" ;; esac
}

# The word a custom path has to contain for each protocol.
xr_path_word() {
  case "$1" in
    vmess) echo "vmess" ;; vless) echo "vless" ;; trojan) echo "trojan" ;;
    shadowsocks) echo "ss-ws" ;;
  esac
}

# "FROM|TO" for the last SECS seconds, as Xray stamps its access log: in its
# own process's time zone (Go reads TZ, else /etc/localtime, once at start;
# xray-setup's unit sets TZ=UTC). The server's zone could have changed since
# Xray started, and the window was then hours off. TO (a minute ahead) keeps
# lines from a zone further east out.
xr_log_window() {
  local secs="$1" pid tz="" now
  [[ "$secs" =~ ^[0-9]{1,6}$ ]] || return 1
  pid=$(systemctl show -p MainPID --value xray 2>/dev/null)
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && tz=$(tr '\0' '\n' <"/proc/${pid}/environ" 2>/dev/null | sed -n 's/^TZ=//p' | tail -1)
  now=$(date +%s)
  if [[ -n "$tz" ]]; then
    printf '%s|%s\n' "$(TZ="$tz" date -d "@$(( now - 10#$secs ))" '+%Y/%m/%d %H:%M:%S')" \
                     "$(TZ="$tz" date -d "@$(( now + 60 ))" '+%Y/%m/%d %H:%M:%S')"
  else
    printf '%s|%s\n' "$(date -d "@$(( now - 10#$secs ))" '+%Y/%m/%d %H:%M:%S')" \
                     "$(date -d "@$(( now + 60 ))" '+%Y/%m/%d %H:%M:%S')"
  fi
}

xr_installed() { [[ -x "$XR_BIN" && -f "$XR_UNIT" && -s "$XR_REALITY" ]]; }

xr_uuid() { cat /proc/sys/kernel/random/uuid; }
xr_valid_uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }

# VMess and VLESS log in with a UUID; Trojan and Shadowsocks with a password
# (the same character set as SSH passwords, so it is safe in every link).
xr_valid_secret() {
  case "$1" in
    vmess|vless) xr_valid_uuid "$2" ;;
    trojan|shadowsocks) valid_password "$2" ;;
    *) return 1 ;;
  esac
}
xr_new_secret() {
  case "$1" in
    vmess|vless|trojan) xr_uuid ;;
    shadowsocks) gen_pass 16 ;;
  esac
}

# Xray compares emails ("user@proto") ignoring case and refuses a config
# with two that differ only in case, so usernames must be unique that way.
# Expired and IP-locked accounts count: renewing them puts them back.
xr_user_taken() {
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$1")'
                  AND lower(username)=lower('$(sql_escape "$2")') AND status!='deleted';")
  [[ "$c" != "0" ]]
}

# Trojan and Shadowsocks tell users apart by the password alone.
xr_secret_taken() {
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$1")'
                  AND secret='$(sql_escape "$2")' AND status!='deleted';")
  [[ "$c" != "0" ]]
}

# ---- REALITY SETTINGS ----
# reality.conf holds KEY=value lines. It is read with grep, never sourced:
# restore copies it from a backup archive.
xr_reality_get() {
  grep -E "^$1=" "$XR_REALITY" 2>/dev/null | head -1 | cut -d= -f2-
}
xr_valid_key()  { [[ "$1" =~ ^[A-Za-z0-9_-]{43}$ ]]; }
xr_valid_sid()  { [[ "$1" =~ ^[0-9a-f]{2,16}$ ]] && (( ${#1} % 2 == 0 )); }
xr_valid_host() { [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

# Every value checked: a bad one would reach the Xray and HAProxy configs.
xr_reality_valid() {
  local f="${1:-$XR_REALITY}" pk pub sid sni h
  pk=$(XR_REALITY="$f" xr_reality_get PRIVATE_KEY)
  pub=$(XR_REALITY="$f" xr_reality_get PUBLIC_KEY)
  sid=$(XR_REALITY="$f" xr_reality_get SHORT_ID)
  sni=$(XR_REALITY="$f" xr_reality_get SNI)
  xr_valid_key "$pk" && xr_valid_key "$pub" && xr_valid_sid "$sid" || return 1
  [[ -n "$sni" ]] || return 1
  # Split into an array: a word loop would expand a "*" into file names.
  local -a names; read -ra names <<<"$sni"
  (( ${#names[@]} > 0 )) || return 1
  for h in "${names[@]}"; do xr_valid_host "$h" || return 1; done
  return 0
}

xr_reality_sni_list() { xr_reality_get SNI; }
xr_reality_sni_first() { local -a names; read -ra names <<<"$(xr_reality_get SNI)"; echo "${names[0]:-}"; }

xr_reality_write() {
  local pk="$1" pub="$2" sid="$3" sni="$4" tmp
  mkdir -p "$XR_STATE"; chmod 700 "$XR_STATE"
  tmp=$(mktemp "${XR_REALITY}.XXXXXX") || return 1
  {
    echo "# REALITY settings for Xray (written by the panel)."
    echo "# Clients need PUBLIC_KEY, SHORT_ID and one of the SNI names."
    echo "PRIVATE_KEY=${pk}"
    echo "PUBLIC_KEY=${pub}"
    echo "SHORT_ID=${sid}"
    echo "SNI=${sni}"
  } >"$tmp"
  chmod 600 "$tmp"
  if ! xr_reality_valid "$tmp"; then rm -f "$tmp"; return 1; fi
  mv -f "$tmp" "$XR_REALITY"
}

# Generate the key pair once; keeping it is what keeps clients working.
xr_reality_init() {
  [[ -s "$XR_REALITY" ]] && xr_reality_valid && return 0
  local out pk pub sid
  out=$("$XR_BIN" x25519 2>/dev/null) || return 1
  pk=$(awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}' <<<"$out" | tr -d '[:space:]')
  # The public key is "Password:" (v26.1), "Password (PublicKey):" (v26.11)
  # or "Public key:" (older releases).
  pub=$(awk -F': *' 'tolower($1) ~ /public|password/ {print $2; exit}' <<<"$out" | tr -d '[:space:]')
  sid=$(openssl rand -hex 8)
  xr_reality_write "$pk" "$pub" "$sid" "${XR_DEFAULT_SNI:-www.microsoft.com}"
}

# ---- CONFIG ----
# Prints the whole Xray config for the given account rows
# ("protocol<US>username<US>secret" lines).
xr_render() {
  local rows="$1" pk sid sni_json
  pk=$(xr_reality_get PRIVATE_KEY); sid=$(xr_reality_get SHORT_ID)
  sni_json=$(xr_reality_sni_list | tr ' ' '\n' | jq -Rsc 'split("\n") | map(select(length > 0))')
  printf '%s' "$rows" | jq -Rn \
    --arg alog "$XR_ACCESS_LOG" --arg elog "$XR_ERROR_LOG" --arg api "$XR_API_SOCK" \
    --arg pk "$pk" --arg sid "$sid" --argjson sni "$sni_json" --arg ssm "$XR_SS_METHOD" \
    --argjson p_vmws "$XR_PORT_VMESS_WS" --argjson p_vlws "$XR_PORT_VLESS_WS" \
    --argjson p_trws "$XR_PORT_TROJAN_WS" --argjson p_ssws "$XR_PORT_SS_WS" \
    --argjson p_trraw "$XR_PORT_TROJAN_RAW" --argjson p_vmraw "$XR_PORT_VMESS_RAW" \
    --argjson p_vlraw "$XR_PORT_VLESS_RAW" --argjson p_real "$XR_PORT_REALITY" \
    --argjson p_vmhu "$XR_PORT_VMESS_HU" --argjson p_vlhu "$XR_PORT_VLESS_HU" --argjson p_trhu "$XR_PORT_TROJAN_HU" \
    --argjson p_vmgr "$XR_PORT_VMESS_GRPC" --argjson p_vlgr "$XR_PORT_VLESS_GRPC" --argjson p_trgr "$XR_PORT_TROJAN_GRPC" \
    --argjson p_vmxh "$XR_PORT_VMESS_XHTTP" --argjson p_vlxh "$XR_PORT_VLESS_XHTTP" --argjson p_trxh "$XR_PORT_TROJAN_XHTTP" \
    --argjson p_vmkcp "$XR_PORT_KCP_VMESS" --argjson p_vlkcp "$XR_PORT_KCP_VLESS" --argjson p_trkcp "$XR_PORT_KCP_TROJAN" \
    --arg crt "$XR_TLS_CRT" --arg key "$XR_TLS_KEY" \
    --argjson kcp_on "$(xr_kcp_ok && echo true || echo false)" \
    --argjson bt "$([[ -f "$XR_BT_FILE" ]] && echo true || echo false)" \
    --arg target "127.0.0.1:${XR_PORT_TLS_LOCAL}" '
    # One client per email (ignoring case) and per secret: Xray refuses the
    # whole config over one duplicate, which would stall every later change.
    # The oldest account wins; the menu refuses new duplicates anyway.
    ([inputs | select(length > 0) | split("\u001f") | {p: .[0], u: .[1], s: .[2]}]
     | reduce .[] as $r ({seen: {}, out: []};
         ("u\u0000\($r.p)\u0000\($r.u | ascii_downcase)") as $ku |
         ("s\u0000\($r.p)\u0000\($r.s)") as $ks |
         if .seen[$ku] or .seen[$ks] then .
         else .seen[$ku] = true | .seen[$ks] = true | .out += [$r] end)
     | .out) as $rows |
    def users($p): [$rows[] | select(.p == $p)];
    def em: "\(.u)@\(.p)";
    # HAProxy sets X-Forwarded-For to the real client (and drops any the
    # client sent); Xray uses it only when told to trust that header.
    def ws($path): {network: "ws", wsSettings: {path: $path},
                    sockopt: {trustedXForwardedFor: ["X-Forwarded-For"]}};
    def raw: {network: "raw", sockopt: {acceptProxyProtocol: true}};
    def hu($path): {network: "httpupgrade", httpupgradeSettings: {path: $path},
                    sockopt: {acceptProxyProtocol: true}};
    def grpc($name): {network: "grpc", grpcSettings: {serviceName: $name},
                      sockopt: {trustedXForwardedFor: ["X-Forwarded-For"]}};
    def xhttp($path): {network: "xhttp", xhttpSettings: {path: $path, mode: "auto"},
                       sockopt: {trustedXForwardedFor: ["X-Forwarded-For"]}};
    # mKCP is UDP on a public port: no HAProxy in front. ocspStapling also
    # makes Xray read the certificate files again every hour (renewals).
    def kcp($tls): {network: "kcp", kcpSettings: {}}
      + (if $tls then {security: "tls", tlsSettings: {
           certificates: [{certificateFile: $crt, keyFile: $key, ocspStapling: 3600}]}}
         else {} end);
    def vmess_clients: [users("vmess")[] | {id: .s, email: em}];
    def vless_clients: [users("vless")[] | {id: .s, email: em}];
    def trojan_clients: [users("trojan")[] | {password: .s, email: em}];
    {
      log: {loglevel: "warning", access: $alog, error: $elog},
      # Users are added and removed through this, so an account change does
      # not restart Xray (which would drop every connected user). The
      # traffic counters (StatsService) are read by quota-xray.
      api: {tag: "api", listen: $api, services: ["HandlerService", "StatsService"]},
      stats: {},
      policy: {levels: {"0": {statsUserUplink: true, statsUserDownlink: true}}},
      inbounds: ([
        {tag: "vmess-ws", listen: "127.0.0.1", port: $p_vmws, protocol: "vmess",
         settings: {clients: vmess_clients}, streamSettings: ws("/vmess")},
        {tag: "vless-ws", listen: "127.0.0.1", port: $p_vlws, protocol: "vless",
         settings: {decryption: "none", clients: vless_clients}, streamSettings: ws("/vless")},
        {tag: "trojan-ws", listen: "127.0.0.1", port: $p_trws, protocol: "trojan",
         settings: {clients: trojan_clients}, streamSettings: ws("/trojan-ws")},
        {tag: "ss-ws", listen: "127.0.0.1", port: $p_ssws, protocol: "shadowsocks",
         settings: {network: "tcp,udp",
                    clients: [users("shadowsocks")[] | {method: $ssm, password: .s, email: em}]},
         streamSettings: ws("/ss-ws")},
        {tag: "vless-reality", listen: "127.0.0.1", port: $p_real, protocol: "vless",
         settings: {decryption: "none",
                    clients: [users("vless")[] | {id: .s, flow: "xtls-rprx-vision", email: em}],
                    fallbacks: [{dest: $p_trraw, xver: 1}]},
         streamSettings: {network: "raw", security: "reality",
                          realitySettings: {show: false, target: $target, xver: 1,
                                            serverNames: $sni, privateKey: $pk,
                                            shortIds: ["", $sid]},
                          sockopt: {acceptProxyProtocol: true}}},
        {tag: "trojan-raw", listen: "127.0.0.1", port: $p_trraw, protocol: "trojan",
         settings: {clients: trojan_clients, fallbacks: [{dest: $p_vmraw, xver: 1}]},
         streamSettings: raw},
        {tag: "vmess-raw", listen: "127.0.0.1", port: $p_vmraw, protocol: "vmess",
         settings: {clients: vmess_clients}, streamSettings: raw},
        {tag: "vless-raw", listen: "127.0.0.1", port: $p_vlraw, protocol: "vless",
         settings: {decryption: "none", clients: vless_clients,
                    fallbacks: [{dest: $p_trraw, xver: 1}]},
         streamSettings: raw},
        {tag: "vmess-hu", listen: "127.0.0.1", port: $p_vmhu, protocol: "vmess",
         settings: {clients: vmess_clients}, streamSettings: hu("/vmess-up")},
        {tag: "vless-hu", listen: "127.0.0.1", port: $p_vlhu, protocol: "vless",
         settings: {decryption: "none", clients: vless_clients}, streamSettings: hu("/vless-up")},
        {tag: "trojan-hu", listen: "127.0.0.1", port: $p_trhu, protocol: "trojan",
         settings: {clients: trojan_clients}, streamSettings: hu("/trojan-up")},
        {tag: "vmess-grpc", listen: "127.0.0.1", port: $p_vmgr, protocol: "vmess",
         settings: {clients: vmess_clients}, streamSettings: grpc("vmess-grpc")},
        {tag: "vless-grpc", listen: "127.0.0.1", port: $p_vlgr, protocol: "vless",
         settings: {decryption: "none", clients: vless_clients}, streamSettings: grpc("vless-grpc")},
        {tag: "trojan-grpc", listen: "127.0.0.1", port: $p_trgr, protocol: "trojan",
         settings: {clients: trojan_clients}, streamSettings: grpc("trojan-grpc")},
        {tag: "vmess-xhttp", listen: "127.0.0.1", port: $p_vmxh, protocol: "vmess",
         settings: {clients: vmess_clients}, streamSettings: xhttp("/vmess-xhttp")},
        {tag: "vless-xhttp", listen: "127.0.0.1", port: $p_vlxh, protocol: "vless",
         settings: {decryption: "none", clients: vless_clients}, streamSettings: xhttp("/vless-xhttp")},
        {tag: "trojan-xhttp", listen: "127.0.0.1", port: $p_trxh, protocol: "trojan",
         settings: {clients: trojan_clients}, streamSettings: xhttp("/trojan-xhttp")}
      ] + if $kcp_on then [
        {tag: "vmess-kcp", listen: "0.0.0.0", port: $p_vmkcp, protocol: "vmess",
         settings: {clients: vmess_clients}, streamSettings: kcp(false)},
        {tag: "vless-kcp", listen: "0.0.0.0", port: $p_vlkcp, protocol: "vless",
         settings: {decryption: "none", clients: vless_clients}, streamSettings: kcp(true)},
        {tag: "trojan-kcp", listen: "0.0.0.0", port: $p_trkcp, protocol: "trojan",
         settings: {clients: trojan_clients}, streamSettings: kcp(true)}
      ] else [] end),
      outbounds: [{tag: "direct", protocol: "freedom"}, {tag: "block", protocol: "blackhole"}],
      # Customers must not reach the local services of this server (the
      # ssh-ws API, nginx on 81, ...) through Xray: private and loopback
      # addresses are refused, names that resolve to them included.
      routing: {domainStrategy: "IPIfNonMatch",
                rules: [{type: "field", ip: ["geoip:private"], outboundTag: "block"}]}
    }
    | if $bt then
        .inbounds |= map(if .tag == "api" then . else
                           . + {sniffing: {enabled: true, destOverride: ["http", "tls"], routeOnly: true}} end)
        | .routing.rules += [{type: "field", protocol: ["bittorrent"], outboundTag: "block"}]
      else . end'
}

# Rebuild the config from the active accounts. When only the user lists
# changed (an account created, deleted, renewed, expired or IP-locked), the
# running Xray gets the same change through its API: nobody is disconnected.
# A removed user cannot open new connections; ones already open run until
# the client closes them. Xray is restarted only when something else in the
# config changed (REALITY names, a new panel version) or the API call failed.
# Bulk callers set XR_DEFER_SYNC=1 and sync once at the end.
xr_sync() {
  [[ -n "${XR_DEFER_SYNC:-}" ]] && return 0
  xr_installed || return 0
  acc_locked _xr_sync
}
_xr_sync() {
  local rows tmp
  # A failed read is not "no accounts": that would log every customer out.
  if ! rows=$(db_query "SELECT protocol, username, secret FROM accounts
                        WHERE protocol IN (${XR_PROTOS_SQL}) AND status='active'
                        ORDER BY id;" $'\x1f'); then
    echo "xr_sync: could not read the account database; Xray config left unchanged" >&2
    return 1
  fi
  xr_reality_valid || { echo "xr_sync: ${XR_REALITY} is missing or invalid" >&2; return 1; }
  mkdir -p "$XR_CONF_DIR"
  xr_tls_files || echo "xr_sync: no certificate in ${AS_ETC} (xray.crt, xray.key); mKCP left out" >&2
  # Xray picks the config format from the file extension.
  tmp=$(mktemp --suffix=.json "${XR_CONF_DIR}/.config.XXXXXX") || return 1
  if ! xr_render "$rows" >"$tmp" || [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"; echo "xr_sync: could not build the config" >&2; return 1
  fi
  if [[ -f "$XR_CONF" ]] && cmp -s "$tmp" "$XR_CONF"; then
    rm -f "$tmp"
    # The file is current, but a sync stopped between writing it and telling
    # Xray (Ctrl-C, a killed API call): the running Xray may still have the
    # old users. Without this, every later sync saw "no change" and a deleted
    # customer kept access until Xray restarted for another reason.
    if [[ -f "$XR_PENDING" ]]; then
      systemctl try-restart "$XR_SERVICE" >/dev/null 2>&1
      rm -f "$XR_PENDING"
    fi
    return 0
  fi
  # The very config Xray could not run with last time (see below): not again.
  if [[ -f "$XR_FAILED" ]] && cmp -s "$tmp" "$XR_FAILED"; then rm -f "$tmp"; return 1; fi
  if ! XRAY_LOCATION_ASSET="$XR_ASSETS" "$XR_BIN" run -test -config "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"; echo "xr_sync: Xray rejected the new config; the old one is kept" >&2; return 1
  fi
  local old=""
  if [[ -f "$XR_CONF" ]]; then
    old=$(mktemp) || { rm -f "$tmp"; return 1; }
    cp -f "$XR_CONF" "$old"
  fi
  chown root:xray "$tmp" 2>/dev/null; chmod 640 "$tmp"
  : >"$XR_PENDING"
  mv -f "$tmp" "$XR_CONF"
  # A stopped Xray reads the new file when it starts.
  if systemctl is-active --quiet "$XR_SERVICE"; then
    if [[ -z "$old" ]] || ! xr_api_apply "$old" "$XR_CONF"; then
      systemctl try-restart "$XR_SERVICE" >/dev/null 2>&1
      # "xray run -test" binds no port: a port taken since (or a kernel
      # without IPv6) only shows now, and Xray then exits. Put the previous
      # config back so every customer is not left without Xray, and keep the
      # failed one aside so the minute job does not try it again.
      sleep 2
      if [[ -n "$old" ]] && ! systemctl is-active --quiet "$XR_SERVICE"; then
        cp -f "$XR_CONF" "$XR_FAILED"
        cp -f "$old" "$XR_CONF"; chown root:xray "$XR_CONF" 2>/dev/null; chmod 640 "$XR_CONF"
        systemctl restart "$XR_SERVICE" >/dev/null 2>&1
        rm -f "$old" "$XR_PENDING"
        echo "xr_sync: Xray did not start with the new config; the previous one is back (failed one: ${XR_FAILED}; journalctl -u ${XR_SERVICE})" >&2
        return 1
      fi
    fi
  fi
  rm -f "$XR_FAILED" "$XR_PENDING"
  [[ -n "$old" ]] && rm -f "$old"
  return 0
}

# The panel's certificate (the one HAProxy serves too) for the TLS Xray
# serves itself, mKCP: a copy the xray user can read. Copied again only
# when it changed; the running Xray reads it again within the hour
# (ocspStapling), so a renewal needs no restart.
xr_tls_files() {
  local crt="${AS_ETC}/xray.crt" key="${AS_ETC}/xray.key"
  [[ -s "$crt" && -s "$key" ]] || return 1
  if ! cmp -s "$crt" "$XR_TLS_CRT"; then
    install -m 0644 "$crt" "${XR_TLS_CRT}.new" && mv -f "${XR_TLS_CRT}.new" "$XR_TLS_CRT" || return 1
  fi
  if ! cmp -s "$key" "$XR_TLS_KEY"; then
    install -m 0640 -g xray "$key" "${XR_TLS_KEY}.new" 2>/dev/null \
      || install -m 0600 "$key" "${XR_TLS_KEY}.new" || return 1
    mv -f "${XR_TLS_KEY}.new" "$XR_TLS_KEY"
  fi
  return 0
}

# xr_api COMMAND [ARGS...]: the flags go before the arguments, or Go's flag
# parser would take them for email addresses.
xr_api() { local c="$1"; shift; "$XR_BIN" api "$c" --server="unix://${XR_API_SOCK}" -t 5 "$@"; }

# Bring the running Xray from config OLD to config NEW through the API.
# Fails (and the caller restarts Xray) unless only client lists differ and
# every changed inbound ends up with exactly the users NEW lists.
xr_api_apply() {
  local old="$1" new="$2" plan tag emails add n=0
  [[ -S "$XR_API_SOCK" ]] || return 1
  # Anything besides the users changed: only a restart applies that.
  [[ "$(jq -cS 'del(.inbounds[].settings.clients)' "$old" 2>/dev/null)" == \
     "$(jq -cS 'del(.inbounds[].settings.clients)' "$new" 2>/dev/null)" ]] || return 1
  # Per inbound: the emails to remove (gone, or the secret changed) and the
  # inbound with only the clients to add (new, or the secret changed).
  plan=$(jq -nc --slurpfile o "$old" --slurpfile n "$new" '
    [$n[0].inbounds[] as $ni
     | ([$o[0].inbounds[] | select(.tag == $ni.tag)][0].settings.clients // []) as $oc
     | ($ni.settings.clients // []) as $nc
     | {tag: $ni.tag,
        rm:  [$oc[] | . as $c | select(($nc | index([$c])) == null) | .email],
        add: ($ni | .settings.clients = [$nc[] | . as $c | select(($oc | index([$c])) == null)])}
     | select((.rm | length) > 0 or (.add.settings.clients | length) > 0)]') || return 1
  [[ "$plan" == "[]" ]] && return 0
  while IFS=$'\t' read -r tag emails; do
    [[ -n "$emails" ]] || continue
    local -a em; read -ra em <<<"$emails"
    xr_api rmu -tag="$tag" "${em[@]}" >/dev/null 2>&1 || return 1
  done < <(jq -r '.[] | [.tag, (.rm | join(" "))] | @tsv' <<<"$plan")
  add=$(mktemp --suffix=.json) || return 1
  jq -c '{inbounds: [.[] | select((.add.settings.clients | length) > 0) | .add]}' <<<"$plan" >"$add"
  if [[ "$(jq '.inbounds | length' "$add")" != "0" ]]; then
    # adu exits 0 even when an inbound is refused: the check below counts.
    xr_api adu "$add" >/dev/null 2>&1 || { rm -f "$add"; return 1; }
  fi
  rm -f "$add"
  # Every inbound touched must now hold exactly NEW's users.
  while IFS= read -r tag; do
    [[ "$(xr_api inbounduser -tag="$tag" 2>/dev/null | jq -c '[.users[]?.email] | sort')" == \
       "$(jq -c --arg t "$tag" '[.inbounds[] | select(.tag == $t) | .settings.clients[]?.email] | sort' "$new")" ]] \
      || return 1
    n=$(( n + 1 ))
  done < <(jq -r '.[].tag' <<<"$plan")
  (( n > 0 ))
}

# ---- ACCOUNTS ----
# Account notes (accounts.note) that keep an account 'suspended':
#   iplimit-until:<epoch>  Limit IP lock; xp-xray lifts it at that time
#   quota                  traffic quota used up (quota-xray); lifted by a
#                          renewal, a higher quota or a usage reset
#   locked                 locked by the operator (menu or API); lifted only
#                          by an unlock
XR_GB=1073741824

# xr_create_at PROTO USER SECRET LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL] [QUOTA_GB]
xr_create_at() { acc_locked _xr_create_at "$@"; }
_xr_create_at() {
  local proto="$1" user="$2" secret="$3" limit_ip="$4" exp_epoch="$5" detail="${6:-}" quota="${7:-0}"
  xr_proto_ok "$proto" || { err "unknown protocol" >&2; return 1; }
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  xr_valid_secret "$proto" "$secret" || { err "invalid UUID/password" >&2; return 8; }
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  [[ "$exp_epoch" =~ ^[0-9]{1,12}$ ]] || { err "invalid expiry" >&2; return 1; }
  [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  if xr_user_taken "$proto" "$user"; then err "username '$user' already exists" >&2; return 9; fi
  if xr_secret_taken "$proto" "$secret"; then err "that UUID/password is already used" >&2; return 8; fi
  db_purge_deleted "$proto" "$user"
  db_insert_account "$proto" "$user" "$secret" "$(( 10#$quota * XR_GB ))" "$(( 10#$limit_ip ))" "$exp_epoch" \
    || { err "database insert failed; account not created" >&2; return 1; }
  if ! xr_sync; then
    # Never tell the operator "created" for an account Xray does not have.
    db_exec "DELETE FROM accounts WHERE protocol='$(sql_escape "$proto")'
               AND username='$(sql_escape "$user")' AND status='active';"
    err "Xray did not accept the new config; account not created" >&2; return 1
  fi
  db_audit "create" "$proto" "$user" "$detail"
  return 0
}

xr_delete() { acc_locked _xr_delete "$@"; }
_xr_delete() {
  local proto="$1" user="$2" prev
  xr_proto_ok "$proto" || return 1
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  prev=$(db_get_field "$proto" "$user" "status")
  db_set_status "$proto" "$user" "deleted" || { err "database update failed; account not deleted" >&2; return 1; }
  if ! xr_sync; then
    db_set_status "$proto" "$user" "${prev:-active}"
    err "Xray did not accept the new config; account not deleted" >&2; return 1
  fi
  db_audit "delete" "$proto" "$user" ""
  return 0
}

# xr_renew PROTO USER DAYS [QUOTA_GB]
# Prints the new expiry (epoch). A renewal starts a new period: the traffic
# used is reset (and the quota set, when given), and an expired, IP-locked
# or quota-locked account is active again. One locked by the operator stays
# locked.
xr_renew() { acc_locked _xr_renew "$@"; }
_xr_renew() {
  local proto="$1" user="$2" days="$3" quota="${4:-}" cur now base new qsql=""
  xr_proto_ok "$proto" || return 1
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  if [[ -n "$quota" ]]; then
    [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
    qsql=", quota_bytes=$(( 10#$quota * XR_GB ))"
  fi
  cur=$(db_get_field "$proto" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  db_exec "UPDATE accounts SET used_bytes=0${qsql},
             note=CASE WHEN note='locked' THEN note ELSE '' END
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_set_expired "$proto" "$user" "$new" || { err "database update failed" >&2; return 1; }
  xr_sync >&2 || { err "the new expiry is saved, but Xray did not reload; run: xray-sync" >&2; }
  db_audit "renew" "$proto" "$user" "+$((10#$days))d${quota:+ quota=${quota}GB}"
  echo "$new"
  return 0
}

# One account's row as "status<US>note<US>expired_at"; empty if none.
_xr_row() {
  db_query "SELECT status, note, expired_at FROM accounts WHERE protocol='$(sql_escape "$1")'
              AND username='$(sql_escape "$2")' AND status!='deleted';" $'\x1f'
}

# xr_lock PROTO USER: the account stops working until xr_unlock.
xr_lock() { acc_locked _xr_lock "$@"; }
_xr_lock() {
  local proto="$1" user="$2" row st
  xr_proto_ok "$proto" || return 1
  row=$(_xr_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ _ <<<"$row"
  [[ "$st" == "expired" ]] && { err "account has expired" >&2; return 1; }
  db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status IN ('active','suspended');" || return 1
  xr_sync || { err "locked in the database, but Xray did not take it; run: xray-sync" >&2; return 1; }
  db_audit "lock" "$proto" "$user" ""
}

# xr_unlock PROTO USER: lifts any lock (operator, Limit IP or quota; a
# quota lock comes back at the next check unless the usage is reset).
xr_unlock() { acc_locked _xr_unlock "$@"; }
_xr_unlock() {
  local proto="$1" user="$2" row st exp
  xr_proto_ok "$proto" || return 1
  row=$(_xr_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ exp <<<"$row"
  if [[ "$st" == "expired" || ! "$exp" =~ ^[0-9]{1,12}$ ]] || (( 10#$exp <= $(date +%s) )); then
    err "account has expired; renew it instead" >&2; return 1
  fi
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status='suspended';" || return 1
  xr_sync || { err "unlocked in the database, but Xray did not take it; run: xray-sync" >&2; return 1; }
  db_audit "unlock" "$proto" "$user" ""
}

# xr_set_secret PROTO USER SECRET: a new UUID (VMess/VLESS) or password.
xr_set_secret() { acc_locked _xr_set_secret "$@"; }
_xr_set_secret() {
  local proto="$1" user="$2" secret="$3" old
  xr_proto_ok "$proto" || return 1
  xr_valid_secret "$proto" "$secret" || { err "invalid UUID/password" >&2; return 8; }
  old=$(db_get_field "$proto" "$user" "secret")
  [[ -n "$old" ]] && db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  [[ "$old" == "$secret" ]] && return 0
  xr_secret_taken "$proto" "$secret" && { err "that UUID/password is already used" >&2; return 8; }
  db_exec "UPDATE accounts SET secret='$(sql_escape "$secret")', updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status!='deleted';" || return 1
  if ! xr_sync; then
    db_exec "UPDATE accounts SET secret='$(sql_escape "$old")' WHERE protocol='$(sql_escape "$proto")'
               AND username='$(sql_escape "$user")' AND status!='deleted';"
    err "Xray did not accept the new config; nothing changed" >&2; return 1
  fi
  db_audit "modify" "$proto" "$user" "secret"
}

# xr_set_limitip PROTO USER|"*" N: "*" sets every account of PROTO.
xr_set_limitip() {
  local proto="$1" user="$2" n="$3" where
  xr_proto_ok "$proto" || return 1
  [[ "$n" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  where="protocol='$(sql_escape "$proto")' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET limit_ip=$(( 10#$n )), updated_at=strftime('%s','now') WHERE ${where};" || return 1
  db_audit "limitip" "$proto" "$user" "ip=$(( 10#$n ))"
}

# xr_set_quota PROTO USER|"*" GB RESET(yes|no): 0 GB = unlimited. A quota
# lock is lifted when the account is back under its quota.
xr_set_quota() { acc_locked _xr_set_quota "$@"; }
_xr_set_quota() {
  local proto="$1" user="$2" gb="$3" reset="${4:-no}" where n
  xr_proto_ok "$proto" || return 1
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  [[ "$reset" == yes || "$reset" == no ]] || { err "reset_bw must be yes or no" >&2; return 1; }
  where="protocol='$(sql_escape "$proto")' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET quota_bytes=$(( 10#$gb * XR_GB ))$([[ "$reset" == yes ]] && echo ", used_bytes=0"),
             updated_at=strftime('%s','now') WHERE ${where};" || return 1
  n=$(db_query "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
                WHERE ${where} AND status='suspended' AND note='quota'
                  AND (quota_bytes=0 OR used_bytes < quota_bytes) AND expired_at > strftime('%s','now');
                SELECT changes();")
  [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) && { xr_sync || return 1; }
  db_audit "quota" "$proto" "$user" "${gb}GB reset=${reset}"
}

# ---- SHARE LINKS ----
xr_urlenc() { jq -rn --arg v "$1" '$v | @uri'; }
xr_b64() { printf '%s' "$1" | base64 -w0; }
# SIP002 (ss://) wants URL-safe base64 without padding.
xr_b64url() { printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }

# vmess:// is base64 of the v2rayN JSON.
xr_vmess_link() {
  local name="$1" id="$2" port="$3" net="$4" path="$5" tls="$6" sni="$7" extra="${8:-}" host="${9:-}"
  local json
  [[ -n "$extra" ]] || extra='{}'
  json=$(jq -cn --arg ps "$name" --arg add "$(get_domain)" --arg port "$port" --arg id "$id" \
    --arg net "$net" --arg path "$path" --arg tls "$tls" --arg sni "$sni" --arg host "$host" \
    --argjson extra "$extra" \
    '{v: "2", ps: $ps, add: $add, port: $port, id: $id, aid: "0", scy: "auto",
      net: $net, type: "none", host: $host, path: $path, tls: $tls, sni: $sni} + $extra')
  echo "vmess://$(xr_b64 "$json")"
}

# The certificate HAProxy serves on every TLS port, whatever the SNI.
XR_TLS_PEM="/etc/haproxy/haproxy.pem"

# How an app checks that certificate, as "key=value" pairs (one per line).
# Customers often swap the SNI for a bug host, which the certificate does
# not match. Apps on an Xray core older than v26.2.6 skip the check with
# allowInsecure=1; newer cores refuse allowInsecure and need instead:
#  - vcn=<domain>: verify the certificate against that name, whatever the
#    SNI. Needs a CA-signed certificate (Let's Encrypt), and survives its
#    renewals.
#  - pcs=<sha256>: pin this exact certificate. Used for a self-signed one,
#    which vcn cannot accept. A new certificate (Let's Encrypt issued later)
#    breaks these links in new apps: hand out the links again.
# Xray's advice is to send allowInsecure together with pcs/vcn.
xr_tls_check() {
  local d="$1" pin
  echo "allowInsecure=1"
  if openssl verify -untrusted "$XR_TLS_PEM" "$XR_TLS_PEM" >/dev/null 2>&1; then
    echo "vcn=${d}"
  elif pin=$(openssl x509 -in "$XR_TLS_PEM" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1) \
       && [[ "$pin" =~ ^[0-9a-f]{64}$ && "$pin" != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ]]; then
    echo "pcs=${pin}"
  fi
}

# Prints "LABEL|LINK" lines for one account. The label before " (" names
# the transport; the API maps it to its link fields (api-exec xr_json).
xr_links() {
  local proto="$1" user="$2" secret="$3"
  local d pub sid rsni path ep hp ehp tlsq tlsj gs xp exp kp
  d=$(get_domain); path=$(xr_ws_path "$proto"); ep=$(xr_urlenc "$path")
  hp=$(xr_hu_path "$proto"); ehp=$(xr_urlenc "$hp")
  gs=$(xr_grpc_service "$proto"); xp=$(xr_xhttp_path "$proto"); exp=$(xr_urlenc "$xp")
  kp=$(xr_kcp_port "$proto")
  # The same check as a query string and as JSON (VMess links).
  tlsq=$(xr_tls_check "$d" | while IFS='=' read -r k v; do printf '%s=%s&' "$k" "$(xr_urlenc "$v")"; done)
  tlsq="${tlsq%&}"
  tlsj=$(xr_tls_check "$d" | jq -Rnc '[inputs | capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}] | add // {}')
  pub=$(xr_reality_get PUBLIC_KEY); sid=$(xr_reality_get SHORT_ID); rsni=$(xr_reality_sni_first)
  local ob; ob=$(xr_onering_bug)
  case "$proto" in
    vmess)
      hj() { jq -c --argjson a "$1" '. + $a' <<<"$tlsj"; }
      echo "WS TLS (443)|$(xr_vmess_link "${user}-tls" "$secret" 443 ws "$path" tls "$d" "$tlsj" "$d")"
      echo "WS (80)|$(xr_vmess_link "${user}-ws" "$secret" 80 ws "$path" "" "" '{}' "$d")"
      # TLS ends at Cloudflare (or the bug host): no vcn/pcs pin of this
      # server's certificate, which could never match there.
      echo "Onering (443)|$(xr_vmess_link "${user}-onering" "$secret" 443 ws "$path" tls "onering:${d}:${ob}" \
            "$(jq -cn --arg add "$ob" '{add: $add, allowInsecure: "1"}')" "$d")"
      echo "HTTPUpgrade TLS (443)|$(xr_vmess_link "${user}-hu-tls" "$secret" 443 httpupgrade "$hp" tls "$d" "$tlsj" "$d")"
      echo "HTTPUpgrade (80)|$(xr_vmess_link "${user}-hu" "$secret" 80 httpupgrade "$hp" "" "" '{}' "$d")"
      echo "gRPC TLS (443)|$(xr_vmess_link "${user}-grpc" "$secret" 443 grpc "$gs" tls "$d" "$(hj '{"type":"gun","alpn":"h2"}')")"
      echo "gRPC (80)|$(xr_vmess_link "${user}-grpc-80" "$secret" 80 grpc "$gs" "" "" '{"type":"gun"}')"
      echo "XHTTP TLS (443)|$(xr_vmess_link "${user}-xhttp" "$secret" 443 xhttp "$xp" tls "$d" "$(hj '{"type":"auto"}')" "$d")"
      echo "XHTTP (80)|$(xr_vmess_link "${user}-xhttp-80" "$secret" 80 xhttp "$xp" "" "" '{"type":"auto"}' "$d")"
      xr_kcp_live vmess && echo "KCP (udp ${kp})|$(xr_vmess_link "${user}-kcp" "$secret" "$kp" kcp "" "" "" '{"type":"none"}')"
      echo "REALITY (443)|$(xr_vmess_link "${user}-reality" "$secret" 443 tcp "" reality "$rsni" \
            "$(jq -cn --arg pbk "$pub" --arg sid "$sid" '{fp: "chrome", pbk: $pbk, sid: $sid}')")"
      echo "SlowDNS|$(xr_vmess_link "${user}-slowdns" "$secret" "${XR_SLOWDNS_LOCAL##*:}" tcp "" "" "" \
            "$(jq -cn --arg add "${XR_SLOWDNS_LOCAL%:*}" '{add: $add}')")"
      ;;
    vless|trojan)
      # VLESS and Trojan differ only in the scheme and VLESS's encryption.
      local base enc=""
      if [[ "$proto" == vless ]]; then base="vless://${secret}@${d}"; enc="encryption=none&"
      else base="trojan://${secret}@${d}"; fi
      local tls="security=tls&sni=${d}&${tlsq}"
      echo "WS TLS (443)|${base}:443?${enc}${tls}&type=ws&host=${d}&path=${ep}#${user}-tls"
      echo "WS (80, old apps)|${base}:80?${enc}security=none&type=ws&host=${d}&path=${ep}#${user}-ws"
      echo "Onering (443)|${proto}://${secret}@${ob}:443?${enc}security=tls&sni=$(xr_urlenc "onering:${d}:${ob}")&allowInsecure=1&type=ws&host=${d}&path=${ep}#${user}-onering"
      echo "HTTPUpgrade TLS (443)|${base}:443?${enc}${tls}&type=httpupgrade&host=${d}&path=${ehp}#${user}-hu-tls"
      echo "HTTPUpgrade (80, old apps)|${base}:80?${enc}security=none&type=httpupgrade&host=${d}&path=${ehp}#${user}-hu"
      echo "gRPC TLS (443)|${base}:443?${enc}${tls}&alpn=h2&type=grpc&serviceName=${gs}&mode=gun#${user}-grpc"
      echo "gRPC (80, old apps)|${base}:80?${enc}security=none&type=grpc&serviceName=${gs}&mode=gun#${user}-grpc-80"
      echo "XHTTP TLS (443)|${base}:443?${enc}${tls}&type=xhttp&host=${d}&path=${exp}&mode=auto#${user}-xhttp"
      echo "XHTTP (80, old apps)|${base}:80?${enc}security=none&type=xhttp&host=${d}&path=${exp}&mode=auto#${user}-xhttp-80"
      echo "TCP TLS (443)|${base}:443?${enc}${tls}&type=tcp#${user}-tcp-tls"
      echo "TCP (80, old apps)|${base}:80?${enc}security=none&type=tcp#${user}-tcp"
      xr_kcp_live "$proto" && echo "KCP TLS (udp ${kp})|${base}:${kp}?${enc}${tls}&type=kcp&headerType=none#${user}-kcp"
      if [[ "$proto" == vless ]]; then
        echo "REALITY (443)|${base}:443?${enc}flow=xtls-rprx-vision&security=reality&sni=${rsni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#${user}-reality"
        echo "REALITY udp443 (443)|${base}:443?${enc}flow=xtls-rprx-vision-udp443&security=reality&sni=${rsni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#${user}-reality-udp443"
        echo "SlowDNS|vless://${secret}@${XR_SLOWDNS_LOCAL}?encryption=none&security=none&type=tcp#${user}-slowdns"
      else
        echo "REALITY (443)|${base}:443?security=reality&sni=${rsni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#${user}-reality"
        echo "SlowDNS|trojan://${secret}@${XR_SLOWDNS_LOCAL}?security=none&type=tcp#${user}-slowdns"
      fi
      ;;
    shadowsocks)
      local ui; ui=$(xr_b64url "${XR_SS_METHOD}:${secret}")
      echo "WS TLS (443)|ss://${ui}@${d}:443?plugin=$(xr_urlenc "v2ray-plugin;tls;mode=websocket;host=${d};path=${path};mux=0")#${user}-tls"
      echo "WS (80)|ss://${ui}@${d}:80?plugin=$(xr_urlenc "v2ray-plugin;mode=websocket;host=${d};path=${path};mux=0")#${user}-ws"
      ;;
  esac
}

xr_print_cli() {
  local proto="$1" user="$2" secret="$3" ip_disp="$4" exp_disp="$5" title="$6"
  local d sip word label link
  d=$(get_domain); sip=$(get_ip); word=$(xr_path_word "$proto")
  ui_header "$title"
  ui_kv "Username"  "$user" "$CYAN"
  case "$proto" in
    vmess|vless) ui_kv "UUID" "$secret" "$CYAN" ;;
    shadowsocks) ui_kv "Password" "$secret" "$CYAN"; ui_kv "Method" "$XR_SS_METHOD" ;;
    *)           ui_kv "Password" "$secret" "$CYAN" ;;
  esac
  ui_kv "Host / IP" "${d} / ${sip}"
  ui_kv "Limit IP"  "$ip_disp"
  ui_kv "Expired"   "$exp_disp"
  ui_rule
  ui_kv "WS TLS"    "443, 447, 8443, 2083"
  ui_kv "WS HTTP"   "80, 8080, 2082, 8880"
  # Recent Xray cores (v26.11.9 tested; v26.1.23 still allowed it) refuse
  # VLESS and Trojan without TLS to a public address.
  [[ "$proto" == vless || "$proto" == trojan ]] && ui_kv "" "(new apps: use WS TLS or REALITY)" "$YELLOW"
  ui_kv "Path"      "$(xr_ws_path "$proto")"
  ui_kv "Custom"    "any path containing \"${word}\""
  ui_kv "Host/SNI"  "any (bug host)"
  [[ "$proto" != "shadowsocks" ]] && ui_kv "Onering" "bug $(xr_onering_bug) (Onering app; domain on Cloudflare)"
  if [[ "$proto" != "shadowsocks" ]]; then
    ui_kv "HTTPUpgrade" "same ports, path exactly $(xr_hu_path "$proto")"
    ui_kv "gRPC"      "$(xr_grpc_service "$proto") (443 TLS, 80)"
    ui_kv "XHTTP"     "$(xr_xhttp_path "$proto") (443 TLS, 80)"
    [[ "$proto" != vmess ]] && ui_kv "TCP"  "443 TLS, 80 (no path)"
    xr_kcp_live "$proto" && ui_kv "KCP" "udp $(xr_kcp_port "$proto")$([[ "$proto" != vmess ]] && echo ' (TLS)')"
  fi
  # The links carry SNI = the domain, plus what lets a bug-host SNI pass the
  # certificate check (xr_tls_check).
  if xr_tls_check "$d" | grep -q '^vcn='; then
    ui_kv "TLS cert"  "${d} (bug host: allowInsecure / vcn)"
  else
    ui_kv "TLS cert"  "self-signed (bug host: allowInsecure / pcs)"
  fi
  if [[ "$proto" != "shadowsocks" ]]; then
    ui_rule
    ui_kv "REALITY"   "443 (tcp)"
    ui_kv "SNI"       "$(xr_reality_sni_list)"
    ui_kv "PublicKey" "$(xr_reality_get PUBLIC_KEY)"
    ui_kv "ShortId"   "$(xr_reality_get SHORT_ID)"
    [[ "$proto" == "vless" ]] && ui_kv "Flow" "xtls-rprx-vision (or xtls-rprx-vision-udp443)"
    [[ "$proto" == "vmess" ]] && ui_kv "Note" "VMess+REALITY needs an Xray-core app"
    local npk; npk=$(sd_pubkey)
    if [[ -n "$npk" ]]; then
      ui_rule
      ui_kv "SlowDNS NS" "$(sd_nsdomain)" "$CYAN"
      echo -e " ${WHITE}SlowDNS Public Key :${NC}"
      echo -e " ${GREEN}${npk}${NC}"
      echo -e " ${WHITE}dnstt-client (then use the SlowDNS link) :${NC}"
      echo -e " ${GREEN}dnstt-client -udp ${sip}:53 -pubkey ${npk} $(sd_nsdomain) ${XR_SLOWDNS_LOCAL}${NC}"
    fi
  fi
  ui_rule
  echo -e " ${WHITE}Payload (optional, before the WS request) :${NC}"
  echo -e " ${GREEN}GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]${NC}"
  while IFS='|' read -r label link; do
    [[ -z "$link" ]] && continue
    ui_rule
    echo -e " ${WHITE}${label} :${NC}"
    printf ' %s\n' "$link"
  done < <(xr_links "$proto" "$user" "$secret")
  ui_foot
}

xr_tg_text() {
  local proto="$1" user="$2" secret="$3" ip_disp="$4" exp_disp="$5" title="$6"
  local d label link
  d=$(html_escape "$(get_domain)")
  cat <<EOF
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>      ⊹ ${title} ⊹</b>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Username :</b> <code>$(html_escape "$user")</code>
<b>Secret   :</b> <code>$(html_escape "$secret")</code>
<b>Host     :</b> <code>${d}</code>
<b>Limit IP :</b> <code>${ip_disp}</code>
<b>Expired  :</b> <code>${exp_disp}</code>
<b>Path     :</b> <code>$(xr_ws_path "$proto")</code> (any path with "$(xr_path_word "$proto")")
<b>Ports    :</b> <code>TLS 443/447/8443/2083, HTTP 80/8080/2082/8880</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  while IFS='|' read -r label link; do
    [[ -z "$link" ]] && continue
    printf '<b>%s :</b>\n<code>%s</code>\n' "$(html_escape "$label")" "$(html_escape "$link")"
  done < <(xr_links "$proto" "$user" "$secret")
  echo "<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>"
  # The SlowDNS link needs these in the app's DNSTT settings: <code> lets
  # the customer copy each with one tap.
  local npk ns; npk=$(sd_pubkey); ns=$(html_escape "$(sd_nsdomain)")
  if [[ "$proto" != "shadowsocks" && -n "$npk" ]]; then
    npk=$(html_escape "$npk")
    cat <<EOF
<b>⊹ SLOWDNS (for the SlowDNS link) ⊹</b>
<b>NS         :</b> <code>${ns:-not set}</code>
<b>Public Key :</b> <code>${npk}</code>
<b>Client     :</b>
<code>dnstt-client -udp $(get_ip):53 -pubkey ${npk} ${ns} ${XR_SLOWDNS_LOCAL}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  fi
}
