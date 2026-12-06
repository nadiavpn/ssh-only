#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Root side of the HTTP API (see api-setup)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# The HTTP server (nadia-api) runs as an unprivileged user. For each account
# change it connects to /run/nadia-api-exec.sock (group nadia-api only);
# systemd starts this script as root for that one connection, with the
# socket as stdin and stdout.
#
# Request : ACTION and its arguments, each ending in a NUL byte.
# Response: one JSON object {"code": HTTP code, "message": "...", "data": {...}}.
#
# Every argument is checked again here: this script trusts nothing the HTTP
# side sends. Accounts are changed through the same library functions as
# the menu (locking, rollback, ZiVPN and Xray sync).
. "${NADIA_LIB:-/usr/local/sbin/lib}/xray.sh"
. "${NADIA_LIB:-/usr/local/sbin/lib}/noobz.sh"
. "${NADIA_LIB:-/usr/local/sbin/lib}/wg.sh"
require_root >/dev/null || exit 1
export AS_ACTOR="api"
# err/ok/warn print colours; the messages go into JSON here.
# shellcheck disable=SC2034
RED="" GREEN="" YELLOW="" CYAN="" WHITE="" NC=""
db_init >/dev/null 2>&1

API_GEO="${API_GEO:-/etc/nadia-api/geo.json}"
TRIAL_MAX_SECS=$(( 7 * 86400 ))

reply() {  # CODE MESSAGE [DATA_JSON]
  jq -nc --argjson code "$1" --arg msg "$2" --argjson data "${3:-"{}"}" \
    '{code: $code, message: $msg, data: $data}'
  exit 0
}
fail() { reply "$1" "$2"; }

# Runs a library function; on failure answers with its last error line.
# Return codes used by the libraries: 4 not found, 8 bad or taken secret,
# 9 name taken; anything else is a refusal or an internal failure.
OUT=""
run_lib() {
  local tmp rc msg code
  tmp=$(mktemp) || fail 500 "internal error"
  "$@" >"$tmp" 2>&1; rc=$?
  OUT=$(cat "$tmp"); rm -f "$tmp"
  (( rc == 0 )) && return 0
  msg=$(grep -a '\[ERROR\]' <<<"$OUT" | tail -1 | sed 's/^.*\[ERROR\] *//')
  # The codes the libraries mean are kept as they are. Anything else is told
  # apart by its message; with no [ERROR] line at all (a database or sync
  # step failed) it is a server fault, so a website may retry it.
  case "$rc" in
    4) fail 404 "${msg:-account not found}" ;;
    9) fail 409 "${msg:-username already exists}" ;;
    8) [[ "$msg" == *"already"* ]] && fail 409 "$msg"
       fail 400 "${msg:-invalid password}" ;;
  esac
  [[ -n "$msg" ]] || fail 500 "request failed on the server"
  code=400
  [[ "$msg" == *"already"* ]] && code=409
  [[ "$msg" == *"failed"* || "$msg" == *"did not"* || "$msg" == *"cannot"* || "$msg" == *"could not"* \
     || "$msg" == *"no free address"* ]] && code=500
  [[ "$msg" == *"still running"* ]] && code=503
  fail "$code" "$msg"
}

# ---- input checks (the HTTP side checks the same) ----
need_user()  { valid_username "$1" || fail 400 "invalid username (3-32 characters: letters, numbers, _)"; }
need_days()  { valid_days "$1" || fail 400 "expired must be a number of days, 1-3650"; }
need_ip()    { [[ "$1" =~ ^[0-9]{1,4}$ ]] || fail 400 "limitip must be a number, 0-9999 (0 = unlimited)"; }
need_gb()    { [[ "$1" =~ ^[0-9]{1,6}$ ]] || fail 400 "kuota must be a number of GB, 0-999999 (0 = unlimited)"; }
need_proto() { xr_proto_ok "$1" || fail 400 "unknown protocol"; }
need_xray()  { xr_installed || fail 503 "Xray is not installed on this server"; }
need_nz()    { nz_installed || fail 503 "NoobzVPN is not installed on this server"; }
need_nzuser() { nz_valid_username "$1" || fail 400 "invalid username (NoobzVPN: 3-16 characters: letters, numbers, _)"; }
need_wg()    { wg_installed || fail 503 "WireGuard is not installed on this server"; }
# Trial length ("30m", "2h", "1d") -> SECS. Sets a variable instead of
# printing: fail() must run in this shell, not in a $( ) subshell.
need_trial() {
  valid_duration "$1" || fail 400 "timelimit must look like 30m, 2h or 1d"
  SECS=$(duration_to_seconds "$1")
  (( SECS > 0 && SECS <= TRIAL_MAX_SECS )) || fail 400 "timelimit must be at most 7d"
}

# ---- server facts ----
# ISP and city of this server, looked up once a week (cached).
geo() {
  local age=999999999
  [[ -f "$API_GEO" ]] && age=$(( $(date +%s) - $(stat -c %Y "$API_GEO") ))
  if (( age > 7 * 86400 )); then
    local j
    j=$(curl -4 -fsS --max-time 4 https://ipinfo.io/json 2>/dev/null \
        | jq -c '{isp: ((.org // "") | sub("^AS[0-9]+ "; "")), city: (.city // ""),
                  region: (.region // ""), country: (.country // "")}' 2>/dev/null)
    # Written even when the lookup failed, so a failure is retried next week,
    # not on every request.
    [[ -n "$j" ]] || j='{"isp":"","city":"","region":"","country":""}'
    ( umask 022; printf '%s\n' "$j" >"${API_GEO}.tmp" && mv -f "${API_GEO}.tmp" "$API_GEO" ) 2>/dev/null
  fi
  jq -ce 'objects' "$API_GEO" 2>/dev/null || echo '{"isp":"","city":"","region":"","country":""}'
}

# The common part of every account: host, expiry, status.
# base_json PROTO USER -> JSON; fails when the account does not exist.
# These run inside $( ): they return 1 and the caller answers 404.
base_json() {
  local proto="$1" user="$2" row secret lim exp st note quota used created
  row=$(db_query "SELECT secret, limit_ip, expired_at, status, note, quota_bytes, used_bytes, created_at
                  FROM accounts WHERE protocol='$(sql_escape "$proto")'
                    AND username='$(sql_escape "$user")' AND status!='deleted' LIMIT 1;" $'\x1f')
  [[ -n "$row" ]] || return 1
  IFS=$'\x1f' read -r secret lim exp st note quota used created <<<"$row"
  [[ "$exp" =~ ^[0-9]+$ ]] || exp=0
  local state="$st"
  if [[ "$st" == "suspended" ]]; then
    case "$note" in
      locked) state="locked" ;; quota) state="quota" ;; iplimit-until:*) state="iplimit" ;;
    esac
  fi
  jq -nc --arg d "$(get_domain)" --arg ip "$(get_ip)" --argjson g "$(geo)" \
    --arg u "$user" --arg s "$secret" --arg lim "$lim" --arg exp "$exp" \
    --arg ed "$(date -d "@${exp}" +%Y-%m-%d)" --arg et "$(date -d "@${exp}" +%H:%M:%S)" \
    --arg tz "$(date +%Z)" --arg st "$state" --arg q "${quota:-0}" --arg used "${used:-0}" \
    --arg cr "${created:-0}" '
    {hostname: $d, ip: $ip, ISP: $g.isp, CITY: $g.city,
     username: $u, secret: $s,
     expired: $ed, time: $et, timezone: $tz, expired_at: ($exp | tonumber),
     created_at: ($cr | tonumber), limitip: ($lim | tonumber), status: $st,
     quota_bytes: ($q | tonumber), used_bytes: ($used | tonumber)}'
}

ssh_json() {
  local user="$1" b d npk ns zport=""
  b=$(base_json ssh "$user") || return 1
  d=$(get_domain)
  npk=$(sd_pubkey); ns=$(sd_nsdomain)
  zivpn_installed && zport=$(zivpn_port)
  jq -c --arg d "$d" --arg npk "$npk" --arg ns "$ns" --arg zport "$zport" '
    .password = .secret | del(.secret, .quota_bytes, .used_bytes) |
    . + {
      port: {openssh: "22, 3303, 222, 2269, 777, 444, 555, 999",
             dropbear: "90, 109, 143",
             ws_none: "80, 8080, 2082, 8880, 8888",
             ws_tls: "443, 8443, 2083",
             ssl: "443, 447",
             udpgw: "7100, 7200, 7300",
             ovpn_tcp: "1194", ovpn_udp: "25000",
             slowdns: (if $npk != "" then "53" else "" end),
             zivpn: $zport},
      payload: {ws: "GET /ssh HTTP/1.1[crlf]Host: \($d)[crlf]Upgrade: websocket[crlf][crlf]"},
      link: {http_custom: "\($d):1-65535@\(.username):\(.password)",
             ovpn_tcp: "https://\($d)/nadia/openvpn/tcp.ovpn",
             ovpn_udp: "https://\($d)/nadia/openvpn/udp.ovpn"},
      slowdns: (if $npk != "" then {ns: $ns, pubkey: $npk} else null end)
    }' <<<"$b"
}

xr_json() {
  local proto="$1" user="$2" b secret links kcp=""
  b=$(base_json "$proto" "$user") || return 1
  secret=$(jq -r .secret <<<"$b")
  xr_kcp_live "$proto" && kcp="udp $(xr_kcp_port "$proto")"
  # The label before " (" names the transport (xr_links).
  links=$(xr_links "$proto" "$user" "$secret" | jq -Rnc '
    {"WS TLS": "tls", "WS": "none", "HTTPUpgrade TLS": "uptls", "HTTPUpgrade": "upntls",
     "gRPC TLS": "grpc", "gRPC": "grpcntls", "XHTTP TLS": "xhttptls", "XHTTP": "xhttpntls",
     "TCP TLS": "tcptls", "TCP": "tcpntls", "KCP TLS": "kcp", "KCP": "kcp",
     "REALITY": "reality", "REALITY udp443": "reality_udp443",
     "Onering": "onering"} as $key
    | [inputs | capture("^(?<k>[^|]+)\\|(?<v>.*)$")?
       | {($key[.k | sub(" \\(.*$"; "")] // .k): .v}] | add // {}')
  jq -c --arg proto "$proto" --arg path "$(xr_ws_path "$proto")" --arg word "$(xr_path_word "$proto")" \
    --arg up "$(xr_hu_path "$proto")" --arg gs "$(xr_grpc_service "$proto")" --arg xp "$(xr_xhttp_path "$proto")" \
    --arg kcp "$kcp" \
    --argjson l "$links" --arg sni "$(xr_reality_sni_list)" --arg pbk "$(xr_reality_get PUBLIC_KEY)" \
    --arg sid "$(xr_reality_get SHORT_ID)" --arg ssm "$XR_SS_METHOD" --argjson gb "$XR_GB" '
    (if $proto == "vmess" or $proto == "vless" then {uuid: .secret}
     else {uuid: .secret, password: .secret} end) as $id |
    ($proto == "shadowsocks") as $ss |
    del(.secret) + $id + {
      protocol: $proto,
      kuota: ((.quota_bytes / $gb) | floor),
      used: (.used_bytes / $gb * 100 | floor / 100 | tostring + " GB"),
      port: {tls: "443, 447, 8443, 2083", none: "80, 8080, 2082, 8880", any: "80, 443",
             grpc: (if $ss then "" else "443, 447, 8443, 2083 (h2c: 80, 8080, 2082, 8880)" end),
             xhttp: (if $ss then "" else "443, 447, 8443, 2083, 80, 8080, 2082, 8880" end),
             tcp: (if $proto == "vless" or $proto == "trojan" then "443, 447, 8443, 2083, 80, 8080, 2082, 8880" else "" end),
             kcp: $kcp,
             reality: (if $ss then "" else "443" end),
             slowdns: ""},
      path: {stn: $path, multi: "any path containing \"\($word)\"", grpc: $gs, up: $up, xhttp: $xp},
      link: ({tls: "", none: "", uptls: "", upntls: "", grpc: "", grpcntls: "", xhttptls: "", xhttpntls: "",
              tcptls: "", tcpntls: "", kcp: "", reality: "", reality_udp443: "", slowdns: ""} + $l)
    }
    + (if $ss then {method: $ssm}
       else {reality: {sni: $sni, publickey: $pbk, shortid: $sid,
                       flow: (if $proto == "vless" then "xtls-rprx-vision" else "" end),
                       flow_udp443: (if $proto == "vless" then "xtls-rprx-vision-udp443" else "" end)}} end)
  ' <<<"$b"
}

nz_json() {
  local user="$1" b
  b=$(base_json "$NZ_PROTO" "$user") || return 1
  jq -c --arg tcp "$(nz_port_tcp)" --arg ssl "$(nz_port_ssl)" --argjson gb "$NZ_GB" '
    .password = .secret | del(.secret) + {
      protocol: "noobzvpn",
      kuota: ((.quota_bytes / $gb) | floor),
      used: (.used_bytes / $gb * 100 | floor / 100 | tostring + " GB"),
      port: {tcp: $tcp, ssl: $ssl}
    }' <<<"$b"
}

# The client config is the account: it holds the client's private key.
wg_json() {
  local user="$1" b conf
  b=$(base_json "$WG_PROTO" "$user") || return 1
  conf=$(wg_client_conf "$user") || return 1
  jq -c --arg conf "$conf" --arg ep "$(wg_endpoint_host):$(wg_port)" --arg port "$(wg_port)" \
     --arg pub "$(wg_server_pub)" --arg addr "$(sed -n 's/^Address = //p' <<<"$conf")" \
     --arg dns "$WG_DNS" --argjson gb "$WG_GB" '
    del(.secret) + {
      protocol: "wireguard",
      kuota: ((.quota_bytes / $gb) | floor),
      used: (.used_bytes / $gb * 100 | floor / 100 | tostring + " GB"),
      port: {udp: $port},
      wireguard: {endpoint: $ep, address: $addr, dns: $dns, server_publickey: $pub, config: $conf}
    }' <<<"$b"
}

renew_json() {  # PROTO USER EPOCH
  local q
  q=$(db_get_field "$1" "$2" "quota_bytes")
  jq -nc --arg u "$2" --arg e "$3" --arg ed "$(date -d "@$3" +%Y-%m-%d)" \
    --arg et "$(date -d "@$3" +%H:%M:%S)" --arg q "${q:-0}" --argjson gb "$XR_GB" --arg p "$1" '
    {username: $u, expired: $ed, time: $et, expired_at: ($e | tonumber)}
    + (if $p == "ssh" then {} else {kuota: (($q | tonumber) / $gb | floor)} end)'
}

status_json() {  # PROTO USER
  local b; b=$(base_json "$1" "$2") || return 1
  jq -c '{username, status, expired, time, expired_at}' <<<"$b"
}
# answer CODE MESSAGE FUNCTION ARGS...: replies with the function's JSON.
answer() {
  local code="$1" msg="$2" j; shift 2
  j=$("$@") && [[ -n "$j" ]] || fail 404 "account not found"
  reply "$code" "$msg" "$j"
}

# ---- read the request ----
mapfile -d '' -n 12 -t A < <(head -c 65536)
(( ${#A[@]} >= 1 )) || fail 400 "empty request"
act="${A[0]}"
for v in "${A[@]}"; do
  [[ "$v" != *[[:cntrl:]]* ]] || fail 400 "invalid characters in the request"
done

case "$act" in
  # ---------------- SSH ----------------
  ssh-create)   # USER PASS LIMITIP DAYS
    need_user "${A[1]}"; need_ip "${A[3]}"; need_days "${A[4]}"
    valid_password "${A[2]}" || fail 400 "password must be ${PASSWORD_RULE}"
    run_lib acc_ssh_create "${A[1]}" "${A[2]}" "${A[3]}" "${A[4]}"
    answer 200 "account created" ssh_json "${A[1]}"
    ;;
  ssh-trial)    # DURATION LIMITIP
    need_trial "${A[1]}"; need_ip "${A[2]}"
    for _ in 1 2 3 4 5; do
      user="trial$(gen_pass 6)"
      db_account_exists ssh "$user" || id "$user" &>/dev/null || break
    done
    pass=$(gen_pass 10)
    run_lib acc_ssh_create_at "$user" "$pass" "${A[2]}" "$(( $(date +%s) + SECS ))" "trial ${A[1]}"
    answer 200 "trial account created" ssh_json "$user"
    ;;
  ssh-get)      # USER
    need_user "${A[1]}"
    answer 200 "account found" ssh_json "${A[1]}"
    ;;
  ssh-delete)   # USER
    need_user "${A[1]}"
    run_lib acc_ssh_delete "${A[1]}"
    reply 200 "account deleted" "$(jq -nc --arg u "${A[1]}" '{username: $u}')"
    ;;
  ssh-renew)    # USER DAYS
    need_user "${A[1]}"; need_days "${A[2]}"
    run_lib acc_ssh_renew "${A[1]}" "${A[2]}"
    new=$(grep -E '^[0-9]+$' <<<"$OUT" | tail -1); [[ -n "$new" ]] || fail 500 "renewal result unknown"
    answer 200 "account renewed" renew_json ssh "${A[1]}" "$new"
    ;;
  ssh-lock)     # USER
    need_user "${A[1]}"
    run_lib acc_ssh_lock "${A[1]}"
    answer 200 "account locked" status_json ssh "${A[1]}"
    ;;
  ssh-unlock)   # USER [PASS]
    need_user "${A[1]}"
    [[ -z "${A[2]:-}" ]] || valid_password "${A[2]}" || fail 400 "password must be ${PASSWORD_RULE}"
    run_lib acc_ssh_unlock "${A[1]}" "${A[2]:-}"
    answer 200 "account unlocked" status_json ssh "${A[1]}"
    ;;
  ssh-modify)   # USER PASS
    need_user "${A[1]}"
    valid_password "${A[2]}" || fail 400 "password must be ${PASSWORD_RULE}"
    run_lib acc_ssh_set_password "${A[1]}" "${A[2]}"
    answer 200 "password changed" ssh_json "${A[1]}"
    ;;
  ssh-limitip)  # USER|* N
    [[ "${A[1]}" == "*" ]] || need_user "${A[1]}"; need_ip "${A[2]}"
    run_lib acc_ssh_set_limitip "${A[1]}" "${A[2]}"
    if [[ "${A[1]}" == "*" ]]; then
      reply 200 "IP limit changed for every SSH account" "$(jq -nc --arg n "${A[2]}" '{limitip: ($n | tonumber)}')"
    fi
    reply 200 "IP limit changed" "$(jq -nc --arg u "${A[1]}" --arg n "${A[2]}" '{username: $u, limitip: ($n | tonumber)}')"
    ;;

  # ---------------- XRAY ----------------
  xr-create)    # PROTO USER LIMITIP DAYS GB [SECRET]
    need_proto "${A[1]}"; need_xray; need_user "${A[2]}"; need_ip "${A[3]}"; need_days "${A[4]}"; need_gb "${A[5]}"
    secret="${A[6]:-}"
    if [[ -n "$secret" ]]; then
      [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && secret="${secret,,}"
      xr_valid_secret "${A[1]}" "$secret" || {
        [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && fail 400 "uuidv2 must be a UUID"
        fail 400 "uuidv2 (password) must be ${PASSWORD_RULE}"; }
    else
      secret=$(xr_new_secret "${A[1]}")
    fi
    days=$(( 10#${A[4]} ))
    run_lib xr_create_at "${A[1]}" "${A[2]}" "$secret" "${A[3]}" "$(( $(date +%s) + days * 86400 ))" \
      "ip=$(( 10#${A[3]} )) days=${days} quota=$(( 10#${A[5]} ))GB" "${A[5]}"
    answer 200 "account created" xr_json "${A[1]}" "${A[2]}"
    ;;
  xr-trial)     # PROTO DURATION LIMITIP GB
    need_proto "${A[1]}"; need_xray
    need_trial "${A[2]}"; need_ip "${A[3]}"; need_gb "${A[4]}"
    for _ in 1 2 3 4 5; do
      user="trial$(gen_pass 6)"
      xr_user_taken "${A[1]}" "$user" || break
    done
    run_lib xr_create_at "${A[1]}" "$user" "$(xr_new_secret "${A[1]}")" "${A[3]}" \
      "$(( $(date +%s) + SECS ))" "trial ${A[2]}" "${A[4]}"
    answer 200 "trial account created" xr_json "${A[1]}" "$user"
    ;;
  xr-get)       # PROTO USER
    need_proto "${A[1]}"; need_user "${A[2]}"
    answer 200 "account found" xr_json "${A[1]}" "${A[2]}"
    ;;
  xr-delete)    # PROTO USER
    need_proto "${A[1]}"; need_user "${A[2]}"
    run_lib xr_delete "${A[1]}" "${A[2]}"
    reply 200 "account deleted" "$(jq -nc --arg u "${A[2]}" '{username: $u}')"
    ;;
  xr-renew)     # PROTO USER DAYS [GB]
    need_proto "${A[1]}"; need_user "${A[2]}"; need_days "${A[3]}"
    [[ -z "${A[4]:-}" ]] || need_gb "${A[4]}"
    run_lib xr_renew "${A[1]}" "${A[2]}" "${A[3]}" "${A[4]:-}"
    new=$(grep -E '^[0-9]+$' <<<"$OUT" | tail -1); [[ -n "$new" ]] || fail 500 "renewal result unknown"
    answer 200 "account renewed" renew_json "${A[1]}" "${A[2]}" "$new"
    ;;
  xr-lock)      # PROTO USER
    need_proto "${A[1]}"; need_user "${A[2]}"
    run_lib xr_lock "${A[1]}" "${A[2]}"
    answer 200 "account locked" status_json "${A[1]}" "${A[2]}"
    ;;
  xr-unlock)    # PROTO USER
    need_proto "${A[1]}"; need_user "${A[2]}"
    run_lib xr_unlock "${A[1]}" "${A[2]}"
    answer 200 "account unlocked" status_json "${A[1]}" "${A[2]}"
    ;;
  xr-modify)    # PROTO USER SECRET
    need_proto "${A[1]}"; need_user "${A[2]}"
    secret="${A[3]:-}"
    [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && secret="${secret,,}"
    xr_valid_secret "${A[1]}" "$secret" || {
      [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && fail 400 "pass_uuid must be a UUID"
      fail 400 "pass_uuid must be ${PASSWORD_RULE}"; }
    run_lib xr_set_secret "${A[1]}" "${A[2]}" "$secret"
    answer 200 "account changed" xr_json "${A[1]}" "${A[2]}"
    ;;
  xr-limitip)   # PROTO USER|* N
    need_proto "${A[1]}"; [[ "${A[2]}" == "*" ]] || need_user "${A[2]}"; need_ip "${A[3]}"
    run_lib xr_set_limitip "${A[1]}" "${A[2]}" "${A[3]}"
    if [[ "${A[2]}" == "*" ]]; then
      reply 200 "IP limit changed for every $(xr_label "${A[1]}") account" \
        "$(jq -nc --arg n "${A[3]}" '{limitip: ($n | tonumber)}')"
    fi
    reply 200 "IP limit changed" "$(jq -nc --arg u "${A[2]}" --arg n "${A[3]}" '{username: $u, limitip: ($n | tonumber)}')"
    ;;
  xr-quota)     # PROTO USER|* GB yes|no
    need_proto "${A[1]}"; [[ "${A[2]}" == "*" ]] || need_user "${A[2]}"; need_gb "${A[3]}"
    [[ "${A[4]:-}" == yes || "${A[4]:-}" == no ]] || fail 400 "reset_bw must be \"yes\" or \"no\""
    run_lib xr_set_quota "${A[1]}" "${A[2]}" "${A[3]}" "${A[4]}"
    d=$(jq -nc --arg n "${A[3]}" --arg r "${A[4]}" '{kuota: ($n | tonumber), reset_bw: $r}')
    if [[ "${A[2]}" == "*" ]]; then
      reply 200 "quota changed for every $(xr_label "${A[1]}") account" "$d"
    fi
    reply 200 "quota changed" "$(jq -c --arg u "${A[2]}" '{username: $u} + .' <<<"$d")"
    ;;

  # ---------------- NOOBZVPN ----------------
  nz-create)    # USER PASS LIMITIP DAYS GB
    need_nz; need_nzuser "${A[1]}"; need_ip "${A[3]}"; need_days "${A[4]}"; need_gb "${A[5]:-0}"
    valid_password "${A[2]}" || fail 400 "password must be ${PASSWORD_RULE}"
    days=$(( 10#${A[4]} ))
    run_lib nz_create_at "$NZ_PROTO" "${A[1]}" "${A[2]}" "${A[3]}" "$(( $(date +%s) + days * 86400 ))" \
      "ip=$(( 10#${A[3]} )) days=${days} quota=$(( 10#${A[5]:-0} ))GB" "${A[5]:-0}"
    answer 200 "account created" nz_json "${A[1]}"
    ;;
  nz-trial)     # DURATION LIMITIP GB
    need_nz; need_trial "${A[1]}"; need_ip "${A[2]}"; need_gb "${A[3]}"
    for _ in 1 2 3 4 5; do
      user="trial$(gen_pass 6)"
      nz_user_taken "$user" || break
    done
    run_lib nz_create_at "$NZ_PROTO" "$user" "$(gen_pass 10)" "${A[2]}" \
      "$(( $(date +%s) + SECS ))" "trial ${A[1]}" "${A[3]}"
    answer 200 "trial account created" nz_json "$user"
    ;;
  nz-get)       # USER
    need_nzuser "${A[1]}"
    answer 200 "account found" nz_json "${A[1]}"
    ;;
  nz-delete)    # USER
    need_nzuser "${A[1]}"
    run_lib nz_delete "$NZ_PROTO" "${A[1]}"
    reply 200 "account deleted" "$(jq -nc --arg u "${A[1]}" '{username: $u}')"
    ;;
  nz-renew)     # USER DAYS [GB]
    need_nzuser "${A[1]}"; need_days "${A[2]}"
    [[ -z "${A[3]:-}" ]] || need_gb "${A[3]}"
    run_lib nz_renew "$NZ_PROTO" "${A[1]}" "${A[2]}" "${A[3]:-}"
    new=$(grep -E '^[0-9]+$' <<<"$OUT" | tail -1); [[ -n "$new" ]] || fail 500 "renewal result unknown"
    answer 200 "account renewed" renew_json "$NZ_PROTO" "${A[1]}" "$new"
    ;;
  nz-lock)      # USER
    need_nzuser "${A[1]}"
    run_lib nz_lock "$NZ_PROTO" "${A[1]}"
    answer 200 "account locked" status_json "$NZ_PROTO" "${A[1]}"
    ;;
  nz-unlock)    # USER
    need_nzuser "${A[1]}"
    run_lib nz_unlock "$NZ_PROTO" "${A[1]}"
    answer 200 "account unlocked" status_json "$NZ_PROTO" "${A[1]}"
    ;;
  nz-modify)    # USER PASS
    need_nzuser "${A[1]}"
    valid_password "${A[2]:-}" || fail 400 "pass_uuid must be ${PASSWORD_RULE}"
    run_lib nz_set_secret "$NZ_PROTO" "${A[1]}" "${A[2]}"
    answer 200 "password changed" nz_json "${A[1]}"
    ;;
  nz-limitip)   # USER|* N
    [[ "${A[1]}" == "*" ]] || need_nzuser "${A[1]}"; need_ip "${A[2]}"
    run_lib nz_set_limitip "$NZ_PROTO" "${A[1]}" "${A[2]}"
    if [[ "${A[1]}" == "*" ]]; then
      reply 200 "device limit changed for every NoobzVPN account" "$(jq -nc --arg n "${A[2]}" '{limitip: ($n | tonumber)}')"
    fi
    reply 200 "device limit changed" "$(jq -nc --arg u "${A[1]}" --arg n "${A[2]}" '{username: $u, limitip: ($n | tonumber)}')"
    ;;
  nz-quota)     # USER|* GB yes|no
    [[ "${A[1]}" == "*" ]] || need_nzuser "${A[1]}"; need_gb "${A[2]}"
    [[ "${A[3]:-}" == yes || "${A[3]:-}" == no ]] || fail 400 "reset_bw must be \"yes\" or \"no\""
    run_lib nz_set_quota "$NZ_PROTO" "${A[1]}" "${A[2]}" "${A[3]}"
    d=$(jq -nc --arg n "${A[2]}" --arg r "${A[3]}" '{kuota: ($n | tonumber), reset_bw: $r}')
    if [[ "${A[1]}" == "*" ]]; then
      reply 200 "quota changed for every NoobzVPN account" "$d"
    fi
    reply 200 "quota changed" "$(jq -c --arg u "${A[1]}" '{username: $u} + .' <<<"$d")"
    ;;

  # ---------------- WIREGUARD ----------------
  wg-create)    # USER DAYS GB
    need_wg; need_user "${A[1]}"; need_days "${A[2]}"; need_gb "${A[3]:-0}"
    days=$(( 10#${A[2]} ))
    run_lib wg_create_at "$WG_PROTO" "${A[1]}" 1 "$(( $(date +%s) + days * 86400 ))" \
      "days=${days} quota=$(( 10#${A[3]:-0} ))GB" "${A[3]:-0}"
    answer 200 "account created" wg_json "${A[1]}"
    ;;
  wg-trial)     # DURATION GB
    need_wg; need_trial "${A[1]}"; need_gb "${A[2]:-0}"
    for _ in 1 2 3 4 5; do
      user="trial$(gen_pass 6)"
      wg_user_taken "$user" || break
    done
    run_lib wg_create_at "$WG_PROTO" "$user" 1 "$(( $(date +%s) + SECS ))" "trial ${A[1]}" "${A[2]:-0}"
    answer 200 "trial account created" wg_json "$user"
    ;;
  wg-get)       # USER
    need_user "${A[1]}"
    answer 200 "account found" wg_json "${A[1]}"
    ;;
  wg-delete)    # USER
    need_user "${A[1]}"
    run_lib wg_delete "$WG_PROTO" "${A[1]}"
    reply 200 "account deleted" "$(jq -nc --arg u "${A[1]}" '{username: $u}')"
    ;;
  wg-renew)     # USER DAYS [GB]
    need_user "${A[1]}"; need_days "${A[2]}"
    [[ -z "${A[3]:-}" ]] || need_gb "${A[3]}"
    run_lib wg_renew "$WG_PROTO" "${A[1]}" "${A[2]}" "${A[3]:-}"
    new=$(grep -E '^[0-9]+$' <<<"$OUT" | tail -1); [[ -n "$new" ]] || fail 500 "renewal result unknown"
    answer 200 "account renewed" renew_json "$WG_PROTO" "${A[1]}" "$new"
    ;;
  wg-lock)      # USER
    need_user "${A[1]}"
    run_lib wg_lock "$WG_PROTO" "${A[1]}"
    answer 200 "account locked" status_json "$WG_PROTO" "${A[1]}"
    ;;
  wg-unlock)    # USER
    need_user "${A[1]}"
    run_lib wg_unlock "$WG_PROTO" "${A[1]}"
    answer 200 "account unlocked" status_json "$WG_PROTO" "${A[1]}"
    ;;
  wg-rekey)     # USER
    need_user "${A[1]}"
    run_lib wg_rekey "$WG_PROTO" "${A[1]}"
    answer 200 "new keys made" wg_json "${A[1]}"
    ;;
  wg-quota)     # USER|* GB yes|no
    [[ "${A[1]}" == "*" ]] || need_user "${A[1]}"; need_gb "${A[2]}"
    [[ "${A[3]:-}" == yes || "${A[3]:-}" == no ]] || fail 400 "reset_bw must be \"yes\" or \"no\""
    run_lib wg_set_quota "$WG_PROTO" "${A[1]}" "${A[2]}" "${A[3]}"
    d=$(jq -nc --arg n "${A[2]}" --arg r "${A[3]}" '{kuota: ($n | tonumber), reset_bw: $r}')
    if [[ "${A[1]}" == "*" ]]; then
      reply 200 "quota changed for every WireGuard account" "$d"
    fi
    reply 200 "quota changed" "$(jq -c --arg u "${A[1]}" '{username: $u} + .' <<<"$d")"
    ;;

  # ---------------- SERVER ----------------
  info)
    j=$(jq -nc --arg d "$(get_domain)" --arg ip "$(get_ip)" --argjson g "$(geo)" \
          --arg x "$(xr_installed && echo 1)" --arg n "$(nz_installed && echo 1)" \
          --arg w "$(wg_installed && echo 1)" --arg tz "$(date +%Z)" '
          {hostname: $d, ip: $ip, ISP: $g.isp, CITY: $g.city, region: $g.region, country: $g.country,
           timezone: $tz, services: {ssh: true, xray: ($x == "1"), noobzvpn: ($n == "1"),
                                     wireguard: ($w == "1")}}') || fail 500 "internal error"
    reply 200 "server info" "$j"
    ;;
  *)
    fail 404 "unknown action"
    ;;
esac
