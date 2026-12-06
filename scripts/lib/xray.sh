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

# SlowDNS clients reach the server through a local dnstt-client listener.
XR_SLOWDNS_LOCAL="127.0.0.1:2222"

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

# The word a custom path has to contain for each protocol.
xr_path_word() {
  case "$1" in
    vmess) echo "vmess" ;; vless) echo "vless" ;; trojan) echo "trojan" ;;
    shadowsocks) echo "ss-ws" ;;
  esac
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
      inbounds: [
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
         streamSettings: raw}
      ],
      outbounds: [{tag: "direct", protocol: "freedom"}, {tag: "block", protocol: "blackhole"}],
      # Customers must not reach the local services of this server (the
      # ssh-ws API, nginx on 81, ...) through Xray: private and loopback
      # addresses are refused, names that resolve to them included.
      routing: {domainStrategy: "IPIfNonMatch",
                rules: [{type: "field", ip: ["geoip:private"], outboundTag: "block"}]}
    }'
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
  # Xray picks the config format from the file extension.
  tmp=$(mktemp --suffix=.json "${XR_CONF_DIR}/.config.XXXXXX") || return 1
  if ! xr_render "$rows" >"$tmp" || [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"; echo "xr_sync: could not build the config" >&2; return 1
  fi
  if [[ -f "$XR_CONF" ]] && cmp -s "$tmp" "$XR_CONF"; then rm -f "$tmp"; return 0; fi
  if ! XRAY_LOCATION_ASSET="$XR_ASSETS" "$XR_BIN" run -test -config "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"; echo "xr_sync: Xray rejected the new config; the old one is kept" >&2; return 1
  fi
  local old=""
  if [[ -f "$XR_CONF" ]]; then
    old=$(mktemp) || { rm -f "$tmp"; return 1; }
    cp -f "$XR_CONF" "$old"
  fi
  chown root:xray "$tmp" 2>/dev/null; chmod 640 "$tmp"
  mv -f "$tmp" "$XR_CONF"
  # A stopped Xray reads the new file when it starts.
  if systemctl is-active --quiet "$XR_SERVICE"; then
    if [[ -z "$old" ]] || ! xr_api_apply "$old" "$XR_CONF"; then
      systemctl try-restart "$XR_SERVICE" >/dev/null 2>&1
    fi
  fi
  [[ -n "$old" ]] && rm -f "$old"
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

# Prints "LABEL|LINK" lines for one account.
xr_links() {
  local proto="$1" user="$2" secret="$3"
  local d pub sid rsni path ep tlsq tlsj
  d=$(get_domain); path=$(xr_ws_path "$proto"); ep=$(xr_urlenc "$path")
  # The same check as a query string and as JSON (VMess links).
  tlsq=$(xr_tls_check "$d" | while IFS='=' read -r k v; do printf '%s=%s&' "$k" "$(xr_urlenc "$v")"; done)
  tlsq="${tlsq%&}"
  tlsj=$(xr_tls_check "$d" | jq -Rnc '[inputs | capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}] | add // {}')
  pub=$(xr_reality_get PUBLIC_KEY); sid=$(xr_reality_get SHORT_ID); rsni=$(xr_reality_sni_first)
  case "$proto" in
    vmess)
      echo "WS TLS (443)|$(xr_vmess_link "${user}-tls" "$secret" 443 ws "$path" tls "$d" "$tlsj" "$d")"
      echo "WS (80)|$(xr_vmess_link "${user}-ws" "$secret" 80 ws "$path" "" "" '{}' "$d")"
      echo "REALITY (443)|$(xr_vmess_link "${user}-reality" "$secret" 443 tcp "" reality "$rsni" \
            "$(jq -cn --arg pbk "$pub" --arg sid "$sid" '{fp: "chrome", pbk: $pbk, sid: $sid}')")"
      echo "SlowDNS|$(xr_vmess_link "${user}-slowdns" "$secret" "${XR_SLOWDNS_LOCAL##*:}" tcp "" "" "" \
            "$(jq -cn --arg add "${XR_SLOWDNS_LOCAL%:*}" '{add: $add}')")"
      ;;
    vless)
      echo "WS TLS (443)|vless://${secret}@${d}:443?encryption=none&security=tls&sni=${d}&${tlsq}&type=ws&host=${d}&path=${ep}#${user}-tls"
      echo "WS (80, old apps)|vless://${secret}@${d}:80?encryption=none&security=none&type=ws&host=${d}&path=${ep}#${user}-ws"
      echo "REALITY (443)|vless://${secret}@${d}:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${rsni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#${user}-reality"
      echo "SlowDNS|vless://${secret}@${XR_SLOWDNS_LOCAL}?encryption=none&security=none&type=tcp#${user}-slowdns"
      ;;
    trojan)
      echo "WS TLS (443)|trojan://${secret}@${d}:443?security=tls&sni=${d}&${tlsq}&type=ws&host=${d}&path=${ep}#${user}-tls"
      echo "WS (80, old apps)|trojan://${secret}@${d}:80?security=none&type=ws&host=${d}&path=${ep}#${user}-ws"
      echo "REALITY (443)|trojan://${secret}@${d}:443?security=reality&sni=${rsni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#${user}-reality"
      echo "SlowDNS|trojan://${secret}@${XR_SLOWDNS_LOCAL}?security=none&type=tcp#${user}-slowdns"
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
    [[ "$proto" == "vless" ]] && ui_kv "Flow" "xtls-rprx-vision"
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
}
