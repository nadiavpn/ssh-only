#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Write /etc/haproxy/haproxy.cfg (SSH routing, plus the Xray
#              routes when Xray is installed), validate it, reload HAProxy
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: haproxy-cfg [--print | --no-reload]
#   --print      write the config to stdout only
#   --no-reload  install it but do not reload HAProxy
# The running config is replaced only after `haproxy -c` accepts the new
# one, and HAProxy is reloaded (not restarted): connected customers stay.
# A reload can still fail after `haproxy -c` passed (a port taken by another
# program): the old workers keep serving, so the reload is checked and the
# previous file put back, or the next restart or reboot would take every
# port down.
# ========================================================
. "${NADIA_LIB:-/usr/local/sbin/lib}/xray.sh"
require_root

CFG="${HAPROXY_CFG:-/etc/haproxy/haproxy.cfg}"
PEM="/etc/haproxy/haproxy.pem"
# The master CLI the Debian/Ubuntu unit opens (-S): its "reload" waits for
# the new workers and answers Success=1 or Success=0 (HAProxy 2.7+).
MASTER_SOCK="${HAPROXY_MASTER_SOCK:-/run/haproxy-master.sock}"
mode="${1:-}"

# Keep the connection limit the installer chose for this server's RAM.
maxconn=$(awk '/^global/{g=1; next} /^[^[:space:]]/{g=0} g && $1=="maxconn"{print $2; exit}' "$CFG" 2>/dev/null)
[[ "$maxconn" =~ ^[0-9]+$ ]] || maxconn="${HA_MAXCONN:-8192}"

# HAProxy's version as MAJOR*100+MINOR (300 = 3.0); 0 when it cannot be
# told. Debian 11/12 and Ubuntu 22.04 ship 2.2-2.6.
ha_ver=$(haproxy -v 2>/dev/null | sed -nE '1s/.* version ([0-9]+)\.([0-9]+).*/\1 \2/p' | awk '{print $1 * 100 + $2}')
[[ "$ha_ver" =~ ^[0-9]+$ ]] || ha_ver=0
# The frontend-only keyword exists from 2.8; older versions refuse the whole
# config over it, and know only the one for both sides.
if (( ha_ver >= 208 )); then H2_WINDOW="tune.h2.fe.initial-window-size 1048576"
else H2_WINDOW="tune.h2.initial-window-size 1048576"; fi

XRAY_ON=0
if xr_installed && xr_reality_valid; then XRAY_ON=1; fi

# dns_mux exists only while SlowDNS forwards to it (see render). New SlowDNS
# installs forward to Dropbear directly (menu-slowdns picks 109 when there
# is no dns_mux).
DNS_MUX_ON=0
if grep -qxF "FORWARD=127.0.0.1:${XR_PORT_DNS_MUX}" /etc/slowdns/slowdns.conf 2>/dev/null; then DNS_MUX_ON=1; fi

# The HTTP API for websites (api-setup), on a Unix socket only HAProxy can
# reach. Its paths start with /vps/.
API_ON=0
API_SOCK="${NADIA_API_SOCK:-/run/nadia-api.sock}"
[[ -f "${NADIA_API_UNIT:-/etc/systemd/system/nadia-api.socket}" ]] && API_ON=1
# Before the Xray rule: API paths contain "vmess", "vless" and so on.
api_rules() {
  (( API_ON )) || return 0
  cat <<'EOF'
    acl is_api req.payload(0,0) -m beg "GET /vps/" "HEAD /vps/" "POST /vps/" "PATCH /vps/" "PUT /vps/" "DELETE /vps/" "OPTIONS /vps/"
    use_backend nadia_api if is_api
EOF
}

# A request line ("METHOD path ...") at the start of the stream, or after a
# dummy request sent first, whose path has one of the Xray words. Only the
# path counts: not a Host header ("vmess.example.com"), not the host of an
# absolute URI ("GET http://sg.trojan-vpn.id/ ...") or of a CONNECT line,
# and not the query string. Those stay with the SSH WS engine.
XR_REQ_RE='(^|\n)[a-z]+ ([a-z][a-z0-9+.-]*://[^/ \r\n]*)?/[^ ?#\r\n]*(vmess|vless|trojan|ss-ws|shadowsocks)'

# Xray streams the WebSocket rule does not take (see lib/xray.sh). Each
# test needs bytes no SSH payload starts with:
#  - the HTTP/2 preface (gRPC, XHTTP; TLS with ALPN h2, or h2c);
#  - HTTPUpgrade: a GET to its exact paths (lib/xray.sh), passed on
#    unparsed;
#  - a 0 byte (VLESS) or 56 hex digits and CRLF (Trojan) over plain TCP: a
#    request line always has a space.
xray_stream_rules() {
  cat <<'EOF'
    acl is_xr_h2 req.payload(0,14) -m str "PRI * HTTP/2.0"
    use_backend xray_h2 if is_xr_h2
    acl hu_vmess  req.payload(0,0) -m reg -i '^GET /vmess-up(\?[^ \r\n]*)? HTTP/1\.1\r\n'
    acl hu_vless  req.payload(0,0) -m reg -i '^GET /vless-up(\?[^ \r\n]*)? HTTP/1\.1\r\n'
    acl hu_trojan req.payload(0,0) -m reg -i '^GET /trojan-up(\?[^ \r\n]*)? HTTP/1\.1\r\n'
    use_backend xr_hu_vmess  if hu_vmess
    use_backend xr_hu_vless  if hu_vless
    use_backend xr_hu_trojan if hu_trojan
    acl is_xr_raw req.payload(0,1) -m bin 00
    acl is_xr_raw req.payload(0,58) -m reg '^[0-9a-f]{56}\r\n'
    use_backend xray_raw if is_xr_raw
EOF
}

render() {
  cat <<EOF
# Written by haproxy-cfg (Nadia VPN SSH Only). Edit the script, not this file:
# the panel rewrites it.
global
    log /dev/log local0
    maxconn ${maxconn}
    user haproxy
    group haproxy
    daemon
    tune.ssl.default-dh-param 2048
    # HTTP/2 (gRPC, XHTTP): a 1 MB receive window per stream instead of 64 KB.
    # Upload speed is window / round trip: at 100 ms, 4.6 Mbit/s became 28.
    ${H2_WINDOW}

defaults
    log global
    mode tcp
    option tcplog
    timeout connect 5s
    timeout client 30m
    timeout server 30m

frontend http_in
    bind *:80
    bind *:8080
    bind *:2082
    bind *:8880
    mode tcp
    tcp-request inspect-delay 500ms
    tcp-request content accept if { req.len gt 0 }
    # req.payload(0,0) is whatever has arrived. The old rules asked for a
    # fixed length, req.payload(0,512), which never matched a request shorter
    # than that, so ACME challenges used to reach the WS engine.
    acl is_acme req.payload(0,0) -m beg "GET /.well-known/acme-challenge/" "HEAD /.well-known/acme-challenge/"
    acl is_web  req.payload(0,0) -m beg "GET /nadia/" "HEAD /nadia/"
    # nginx serves the ACME webroot and the OpenVPN profile downloads.
    use_backend nginx_http if is_acme or is_web
EOF
  api_rules
  if (( XRAY_ON )); then
    cat <<EOF
EOF
    xray_stream_rules
    cat <<EOF
    # VMess/VLESS/Trojan/Shadowsocks over WebSocket, and XHTTP: see
    # lib/xray.sh.
    acl is_xray req.payload(0,0) -m reg -i '${XR_REQ_RE}'
    use_backend xray_ws if is_xray
EOF
  fi
  cat <<'EOF'
    # Everything else (WebSocket, wild/odd payloads, blocking ISPs) goes
    # straight to the WS engine, bypassing nginx's strict HTTP parser.
    default_backend ssh_ws

EOF
  if (( XRAY_ON )); then
    local h sni="" names
    # An array: a word loop would expand a "*" into file names.
    read -ra names <<<"$(xr_reality_sni_list)"
    for h in "${names[@]}"; do sni+=" ${h}"; done
    cat <<EOF
# 443 is split by SNI before TLS: REALITY names go to Xray, the rest to
# HAProxy's own TLS (tls_in, through 127.0.0.1:${XR_PORT_TLS_LOCAL}). A ClientHello
# arrives in one piece, so a TLS client waits no longer than before; a
# client that sends no TLS at all is passed on at once.
frontend tls_sni
    bind *:443
    mode tcp
    tcp-request inspect-delay 3s
    tcp-request content accept if { req.ssl_hello_type 1 }
    tcp-request content accept if { req.len gt 0 } !{ req.payload(0,1) -m bin 16 }
    acl is_reality req.ssl_sni -i${sni}
    use_backend xray_reality if is_reality
    default_backend tls_local

EOF
  fi
  cat <<EOF
frontend tls_in
EOF
  if (( XRAY_ON )); then
    cat <<EOF
    # ALPN h2 first: gRPC and XHTTP apps (browser fingerprints offer both)
    # need it. Routing goes by the bytes the client sends, not by ALPN, so a
    # client that offers h2 and sends its usual payload is not affected.
    bind 127.0.0.1:${XR_PORT_TLS_LOCAL} accept-proxy ssl crt ${PEM} alpn h2,http/1.1
    bind *:447  ssl crt ${PEM} alpn h2,http/1.1
    bind *:8443 ssl crt ${PEM} alpn h2,http/1.1
    bind *:2083 ssl crt ${PEM} alpn h2,http/1.1
EOF
  else
    cat <<EOF
    bind *:443  ssl crt ${PEM} alpn http/1.1
    bind *:447  ssl crt ${PEM}
    bind *:8443 ssl crt ${PEM}
    bind *:2083 ssl crt ${PEM}
EOF
  fi
  cat <<EOF
    mode tcp
    # TLS is terminated here, so these rules see the decrypted stream. Start
    # routing as soon as the client has sent anything: the old rules waited
    # for a ClientHello that never comes after termination, which held every
    # TLS connection for the full 500ms.
    tcp-request inspect-delay 500ms
    tcp-request content accept if { req.len gt 0 }

    # Direct SSH over TLS: the decrypted stream starts with "SSH-" -> Dropbear.
    # This is the "SSH SSL / SSH Direct" mode the VPN apps offer.
    acl is_direct_ssh req.payload(0,4) -m str SSH-
    acl is_web        req.payload(0,0) -m beg "GET /nadia/" "HEAD /nadia/"

    use_backend ssh_direct if is_direct_ssh
    use_backend nginx_http if is_web
EOF
  api_rules
  if (( XRAY_ON )); then
    xray_stream_rules
    cat <<EOF
    acl is_xray req.payload(0,0) -m reg -i '${XR_REQ_RE}'
    use_backend xray_ws if is_xray
EOF
  fi
  cat <<'EOF'
    # Everything else goes to the WS engine, the same as on port 80: it takes
    # any payload, while nginx answered "HTTP/69" and the like with 505.
    default_backend ssh_ws

EOF
  if (( XRAY_ON )); then
    cat <<EOF
# Xray WebSocket, after the TCP frontends picked it out. HTTP mode, so the
# path can be rewritten: any path that contains the word reaches the inbound
# (whose own path is fixed), the Host header is free, and requests sent
# before the real one (a "payload") are answered 200 on the same connection.
frontend xray_ws_in
    bind 127.0.0.1:${XR_PORT_WS_HTTP} accept-proxy
    mode http
    option http-keep-alive
    timeout http-request 15s
    # Xray logs the client from X-Forwarded-For: set it here, never trust
    # one sent by the client (Limit IP counts these addresses).
    http-request del-header x-forwarded-for
    option forwardfor
    acl p_vless  path_sub -i vless
    acl p_vmess  path_sub -i vmess
    acl p_trojan path_sub -i trojan
    acl p_ss     path_sub -i ss-ws shadowsocks
    # XHTTP: its own paths, kept as they are (the session ids follow them).
    acl xh_vless  path_beg -i /vless-xhttp
    acl xh_vmess  path_beg -i /vmess-xhttp
    acl xh_trojan path_beg -i /trojan-xhttp
    acl xh path_beg -i /vless-xhttp /vmess-xhttp /trojan-xhttp
    http-request set-path /vless     if p_vless !xh
    http-request set-path /vmess     if p_vmess !xh
    http-request set-path /trojan-ws if p_trojan !xh
    http-request set-path /ss-ws     if p_ss
    http-request return status 200 if !p_vless !p_vmess !p_trojan !p_ss
    use_backend xr_xh_vless  if xh_vless
    use_backend xr_xh_vmess  if xh_vmess
    use_backend xr_xh_trojan if xh_trojan
    use_backend xr_vless  if p_vless
    use_backend xr_vmess  if p_vmess
    use_backend xr_trojan if p_trojan
    use_backend xr_ss     if p_ss

# HTTP/2 from the TCP frontends (TLS with ALPN h2, or h2c): gRPC by
# content-type, a service name that contains the word (the method, Tun or
# TunMulti, is kept); XHTTP by its paths; the website API (/vps/) and
# nginx (/nadia/) for browsers and websites that speak HTTP/2. Anything
# else gets 404.
frontend xray_h2_in
    bind 127.0.0.1:${XR_PORT_H2} accept-proxy proto h2
    mode http
    timeout http-request 15s
    http-request del-header x-forwarded-for
    option forwardfor
    acl grpc     req.hdr(content-type) -m beg application/grpc
    acl p_vless  path_sub -i vless
    acl p_vmess  path_sub -i vmess
    acl p_trojan path_sub -i trojan
    http-request set-path %[path,regsub(^.*/,/vless-grpc/)]  if grpc p_vless
    http-request set-path %[path,regsub(^.*/,/vmess-grpc/)]  if grpc p_vmess
    http-request set-path %[path,regsub(^.*/,/trojan-grpc/)] if grpc p_trojan
EOF
    (( API_ON )) && echo '    use_backend nadia_api if { path_beg /vps/ }'
    cat <<EOF
    use_backend nginx_h if { path_beg /nadia/ }
    use_backend xr_grpc_vless  if grpc { path_beg /vless-grpc/ }
    use_backend xr_grpc_vmess  if grpc { path_beg /vmess-grpc/ }
    use_backend xr_grpc_trojan if grpc { path_beg /trojan-grpc/ }
    use_backend xr_xh_vless  if !grpc { path_beg -i /vless-xhttp }
    use_backend xr_xh_vmess  if !grpc { path_beg -i /vmess-xhttp }
    use_backend xr_xh_trojan if !grpc { path_beg -i /trojan-xhttp }
    default_backend xr_h2_none

backend tls_local
    mode tcp
    server tls_node 127.0.0.1:${XR_PORT_TLS_LOCAL} send-proxy-v2

# While Xray is down, REALITY names go straight to HAProxy's own TLS, so an
# SSH or WS customer whose SNI is one of them still connects. A refused
# connection marks Xray down at once and is retried on the backup.
backend xray_reality
    mode tcp
    retries 2
    option redispatch 1
    server xr_reality 127.0.0.1:${XR_PORT_REALITY} send-proxy-v2 check inter 5s fall 2 rise 1 observe layer4 error-limit 1 on-error mark-down
    server tls_backup 127.0.0.1:${XR_PORT_TLS_LOCAL} send-proxy-v2 backup

backend xray_raw
    mode tcp
    server xr_raw 127.0.0.1:${XR_PORT_VLESS_RAW} send-proxy-v2

backend xray_ws
    mode tcp
    server xr_ws 127.0.0.1:${XR_PORT_WS_HTTP} send-proxy-v2

backend xray_h2
    mode tcp
    server xr_h2 127.0.0.1:${XR_PORT_H2} send-proxy-v2

backend xr_h2_none
    mode http
    http-request return status 404

# nginx for /nadia/ over HTTP/2 (it expects the PROXY protocol).
backend nginx_h
    mode http
    server nginx_h 127.0.0.1:81 send-proxy

backend xr_hu_vmess
    mode tcp
    server xr_hu_vmess 127.0.0.1:${XR_PORT_VMESS_HU} send-proxy-v2

backend xr_hu_vless
    mode tcp
    server xr_hu_vless 127.0.0.1:${XR_PORT_VLESS_HU} send-proxy-v2

backend xr_hu_trojan
    mode tcp
    server xr_hu_trojan 127.0.0.1:${XR_PORT_TROJAN_HU} send-proxy-v2

backend xr_grpc_vmess
    mode http
    server xr_grpc_vmess 127.0.0.1:${XR_PORT_VMESS_GRPC} proto h2

backend xr_grpc_vless
    mode http
    server xr_grpc_vless 127.0.0.1:${XR_PORT_VLESS_GRPC} proto h2

backend xr_grpc_trojan
    mode http
    server xr_grpc_trojan 127.0.0.1:${XR_PORT_TROJAN_GRPC} proto h2

backend xr_xh_vmess
    mode http
    server xr_xh_vmess 127.0.0.1:${XR_PORT_VMESS_XHTTP}

backend xr_xh_vless
    mode http
    server xr_xh_vless 127.0.0.1:${XR_PORT_VLESS_XHTTP}

backend xr_xh_trojan
    mode http
    server xr_xh_trojan 127.0.0.1:${XR_PORT_TROJAN_XHTTP}

backend xr_vmess
    mode http
    server xr_vmess 127.0.0.1:${XR_PORT_VMESS_WS}

backend xr_vless
    mode http
    server xr_vless 127.0.0.1:${XR_PORT_VLESS_WS}

backend xr_trojan
    mode http
    server xr_trojan 127.0.0.1:${XR_PORT_TROJAN_WS}

backend xr_ss
    mode http
    server xr_ss 127.0.0.1:${XR_PORT_SS_WS}

EOF
  fi
  if (( DNS_MUX_ON )); then
    cat <<EOF
# SlowDNS (SSH only): dnstt forwards here on servers set up while Xray rode
# on SlowDNS (removed). Every stream goes to Dropbear. Kept so those servers
# need no SlowDNS restart; not tied to Xray, so SSH over SlowDNS keeps
# working whether or not Xray is installed.
frontend dns_mux
    bind 127.0.0.1:${XR_PORT_DNS_MUX}
    mode tcp
    default_backend ssh_direct

EOF
  fi
  if (( API_ON )); then
    cat <<EOF
# HTTP API (api-setup). The TCP frontends hand the stream over as HTTP.
# X-Nadia-Client carries the real client address (replacing any the client
# sent): the API checks it against its allowlist. One request per
# connection, so a second request never bypasses the frontend's routing.
backend nadia_api
    mode http
    option httpclose
    timeout server 180s
    http-request set-header X-Nadia-Client %[src]
    server api ${API_SOCK}

EOF
  fi
  cat <<'EOF'
backend nginx_http
    mode tcp
    server nginx_node 127.0.0.1:81 send-proxy check

backend ssh_ws
    mode tcp
    server ws_node 127.0.0.1:8888 check

backend ssh_direct
    mode tcp
    server dropbear_node 127.0.0.1:109 check
EOF
}

if [[ "$mode" == "--print" ]]; then render; exit 0; fi

# The loopback ports the Xray routes and dns_mux add, each held by nothing
# or by HAProxy.
internal_ports() {
  (( XRAY_ON )) && echo "${XR_PORT_TLS_LOCAL} ${XR_PORT_WS_HTTP} ${XR_PORT_H2}"
  (( DNS_MUX_ON )) && echo "${XR_PORT_DNS_MUX}"
  return 0
}
port_owner() { ss -ltnpH "( sport = :$1 )" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2; }

ports_free() {
  local p o bad=0
  for p in $(internal_ports); do
    o=$(port_owner "$p")
    if [[ -n "$o" && "$o" != "haproxy" ]]; then
      err "127.0.0.1:${p} is already used by ${o}; HAProxy needs it (Xray routes or dns_mux)."
      bad=1
    fi
  done
  return $bad
}

# Reload and report whether the new config is really serving. "previous":
# putting the old file back, whose ports are not checked.
ha_reload() {
  local out p
  # The master CLI answers "Success=" to reload from HAProxy 2.7 on.
  if (( ha_ver >= 207 )) && [[ -S "$MASTER_SOCK" ]] && command -v socat >/dev/null 2>&1; then
    out=$(echo reload | socat -t 120 stdio "unix-connect:${MASTER_SOCK}" 2>&1)
    grep -q '^Success=1' <<<"$out" && return 0
    grep -E 'ALERT' <<<"$out" | head -3 | sed 's/^/    /' >&2
    return 1
  fi
  # No master CLI: "systemctl reload" succeeds even when the new workers
  # failed, so check that HAProxy holds the ports only the new config has.
  systemctl reload haproxy || return 1
  [[ "${1:-}" == "previous" ]] && return 0
  sleep 2
  for p in $(internal_ports); do
    [[ "$(port_owner "$p")" == "haproxy" ]] || { err "HAProxy is not listening on 127.0.0.1:${p}."; return 1; }
  done
  return 0
}

mkdir -p /etc/haproxy /run/haproxy
tmp=$(mktemp /etc/haproxy/.haproxy.cfg.XXXXXX) || exit 1
render >"$tmp"
if ! out=$(haproxy -c -f "$tmp" 2>&1); then
  err "HAProxy rejected the new config; ${CFG} was not changed:"
  grep -E 'ALERT|error' <<<"$out" | head -5 | sed 's/^/    /' >&2
  rm -f "$tmp"; exit 1
fi
if [[ -f "$CFG" ]] && cmp -s "$tmp" "$CFG"; then
  rm -f "$tmp"; ok "HAProxy config unchanged."; exit 0
fi
if ! ports_free; then rm -f "$tmp"; err "${CFG} was not changed."; exit 1; fi
[[ -f "$CFG" ]] && cp -fp "$CFG" "${CFG}.prev"
chmod 644 "$tmp"; mv -f "$tmp" "$CFG"
if [[ "$mode" != "--no-reload" ]] && systemctl is-active --quiet haproxy; then
  if ha_reload; then
    ok "HAProxy config written and reloaded (previous one: ${CFG}.prev)."
  else
    err "HAProxy reload failed; putting the previous config back."
    if [[ -f "${CFG}.prev" ]]; then
      cp -fp "${CFG}.prev" "$CFG"
      ha_reload previous || err "Reloading the previous config failed too: systemctl status haproxy"
    fi
    exit 1
  fi
else
  ok "HAProxy config written (previous one: ${CFG}.prev)."
fi
exit 0
