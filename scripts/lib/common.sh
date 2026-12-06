#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Shared common helpers (colors, validation, IO, Telegram)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Source this file:  . /usr/local/sbin/lib/common.sh
[[ -n "${__AS_COMMON_LOADED:-}" ]] && return 0
__AS_COMMON_LOADED=1

# --- Paths ---
export AS_ETC="/etc/ssh-only"
export AS_DB="${AS_ETC}/ssh.db"
export AS_DOMAIN_FILE="${AS_ETC}/domain"
export AS_BOTKEY="${AS_ETC}/bot.key"
export AS_CHATID="${AS_ETC}/client.id"
AS_LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export AS_LIBDIR

# --- Colors ---
export NC='\033[0m'
export RED='\033[0;31m'
export GREEN='\033[0;32m'
export YELLOW='\033[1;33m'
export BLUE='\033[0;34m'
export CYAN='\033[0;36m'
export WHITE='\033[1;37m'
export BICyan='\033[1;96m'
export BIWhite='\033[1;97m'

# --- Adaptive width ---
ui_width() {
  local c
  c=$(tput cols 2>/dev/null)
  [[ "$c" =~ ^[0-9]+$ ]] || c="${COLUMNS:-56}"
  (( c < 30 )) && c=30
  (( c > 56 )) && c=56
  echo "$c"
}

ui_rep() { local ch="$1" n="$2" out=""; while (( n > 0 )); do out+="$ch"; ((n--)); done; printf '%s' "$out"; }

line() { echo -e "${CYAN}$(ui_rep '─' "$(ui_width)")${NC}"; }
ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
info()  { echo -e "${BLUE}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()   { echo -e "${RED}[ERROR]${NC} $1"; }

# --- Consistent UI primitives ---
ui_rule() { echo -e "${CYAN}$(ui_rep '─' "$(ui_width)")${NC}"; }
ui_edge() { echo -e "${BICyan}$(ui_rep '━' "$(ui_width)")${NC}"; }

ui_header() {
  local t="$1" w; w=$(ui_width)
  local deco="• ${t} •"
  (( ${#deco} > w )) && deco="${t}"
  (( ${#deco} > w )) && deco="${deco:0:w}"
  local pad=$(( (w - ${#deco}) / 2 )); (( pad < 0 )) && pad=0
  ui_edge
  printf "${BICyan}%*s%s${NC}\n" "$pad" "" "$deco"
  ui_edge
}
ui_sep()  { ui_rule; }
ui_foot() { ui_edge; }

ui_center() {
  local t="$1" w; w=$(ui_width)
  (( ${#t} > w )) && t="${t:0:w}"
  local pad=$(( (w - ${#t}) / 2 )); (( pad < 0 )) && pad=0
  printf "${WHITE}%*s%s${NC}\n" "$pad" "" "$t"
}

ui_label() { echo -e " ${BIWhite}» $1${NC}"; }
ui_opt() { printf "  ${BICyan}%2s${NC} ${WHITE}│${NC} %s\n" "$1" "$2"; }
ui_back() { echo ""; read -n 1 -s -r -p " Press any key to return..."; }

ui_kv() {
  local label="$1" value="$2" vcol="${3:-$GREEN}"
  printf " ${WHITE}%-12s${NC} ${CYAN}:${NC} ${vcol}%s${NC}\n" "$label" "$value"
}

ui_status() { printf " ${WHITE}%-12s${NC} ${CYAN}:${NC} %b\n" "$1" "$2"; }

# --- Service status helpers ---
svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

svc_badge() {
  if svc_active "$1"; then echo -e "${GREEN}[ ON ]${NC}"; else echo -e "${RED}[ OFF ]${NC}"; fi
}

ssh_stack_badge() {
  local a=0 b=0
  svc_active dropbear && a=1
  svc_active ssh-ws  && b=1
  if   (( a==1 && b==1 )); then echo -e "${GREEN}[ ON ]${NC}"
  elif (( a==1 || b==1 )); then echo -e "${YELLOW}[ WARN ]${NC}"
  else echo -e "${RED}[ OFF ]${NC}"
  fi
}

# --- Domain / IP ---
get_domain() { cat "$AS_DOMAIN_FILE" 2>/dev/null || echo "not set"; }
get_ip() {
  if [[ -s /root/.ip ]]; then cat /root/.ip
  else hostname -I | awk '{print $1}'
  fi
}

# Public IPv4 of this server, for anything a CLIENT has to type (config links,
# subscription text). Deliberately IPv4-only: "curl ifconfig.me" returns the
# IPv6 address on a dual-stack host, and an IPv6 address in a client config is
# useless on networks that are IPv4-only. Never invents a value: falls back to
# the local route, then to the first IPv4 of hostname -I.
get_public_ip() {
  local ip=""
  if command -v curl >/dev/null 2>&1; then
    ip=$(curl -4 -s --max-time 6 ifconfig.me 2>/dev/null | tr -d '[:space:]')
  fi
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1)
  fi
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
  fi
  echo "$ip"
}

# Cloudflare's published ranges (www.cloudflare.com/ips-v4, ips-v6); the
# same list as CDN4/CDN6 in ip-ban.sh. A customer behind the CDN (WS CDN,
# Onering) reaches this server from many edge addresses at once (seen: one
# account, about 200 in a minute), so an IP limit counts them as one.
AS_CDN4="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18
  108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17
  162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
AS_CDN6="2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32
  2a06:98c0::/29 2c0f:f248::/32"
# awk functions for the same test: is_cdn(ADDR) is 1 for a Cloudflare
# address. Use: awk -v cdn4="$AS_CDN4" -v cdn6="$AS_CDN6" "${AS_CDN_AWK}"'...'
# (every IPv6 range is /32 or wider, so the first 32 bits decide; no {n,m}
# in the regexes: older mawk has no intervals).
AS_CDN_AWK='
function cdn_hex(s,   i, v) { v = 0; s = tolower(s)
  for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
  return v }
function cdn_v4(a,   o) { if (split(a, o, ".") != 4) return -1
  return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
function cdn_v6(a,   h) { if (a !~ /^[0-9a-fA-F]+:[0-9a-fA-F]*:/) return -1
  split(a, h, ":"); if (length(h[1]) > 4 || length(h[2]) > 4) return -1
  return cdn_hex(h[1]) * 65536 + cdn_hex(h[2]) }
function cdn_load(list, v6,   p, i, n, q) { n = split(list, p, /[ \t\n,]+/)
  for (i = 1; i <= n; i++) { if (p[i] == "" || split(p[i], q, "/") != 2) continue
    cdn_n++; cdn_net[cdn_n] = v6 ? cdn_v6(q[1]) : cdn_v4(q[1]); cdn_blk[cdn_n] = 2 ^ (32 - q[2]); cdn_six[cdn_n] = v6 } }
function is_cdn(a,   x, v6, i) {
  if (!cdn_ready) { cdn_ready = 1; cdn_load(cdn4, 0); cdn_load(cdn6, 1) }
  sub(/^::ffff:/, "", a)
  if (a ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { v6 = 0; x = cdn_v4(a) }
  else if (a ~ /:/) { v6 = 1; x = cdn_v6(a) } else return 0
  if (x < 0) return 0
  for (i = 1; i <= cdn_n; i++)
    if (cdn_six[i] == v6 && int(x / cdn_blk[i]) == int(cdn_net[i] / cdn_blk[i])) return 1
  return 0 }
'

# --- Validation ---
valid_username() { [[ "$1" =~ ^[a-zA-Z0-9_]{3,32}$ ]]; }
valid_prefix()   { [[ "$1" =~ ^[a-zA-Z0-9_]{1,16}$ ]]; }
valid_number()   { [[ "$1" =~ ^[0-9]+$ ]]; }
# 10#: a leading zero must not make bash read the value as octal ("010" was
# 8 days, "08" was an error).
valid_days()     { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 3650 )); }
valid_duration() { [[ "$1" =~ ^[0-9]{1,6}[mhd]$ ]] && (( 10#${1%?} > 0 )); }
# Rule for a NEW password (create, trial, bulk). ZiVPN logs in with the
# password alone, so a short one is a guess away from the whole UDP service;
# the character set also keeps it safe in chpasswd, JSON, HTML and URLs.
# Secrets already stored in the database are not re-checked against it.
valid_password() { [[ "$1" =~ ^[A-Za-z0-9._-]{6,64}$ ]]; }
export PASSWORD_RULE="6-64 characters: letters, numbers, . _ -"
valid_domain()   { [[ "$1" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; }

gen_pass() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-10}"; }

# Known sha256 of the third-party binaries downloaded at install time; they
# run as root. ZiVPN: zahidbd2/udp-zivpn tag udp-zivpn_1.4.9. dnstt-server:
# upstream v1.20260501.0 built by this project (bin/dnstt/README.md);
# dnstt-client: net2share/dnstt tag "latest" (2026-01-24; GitHub's digests).
# A file that no longer matches is refused: a changed upload needs a new
# release of this project, not a silent swap. (Same table in install.sh.)
asset_sha256() {
  case "$1" in
    udp-zivpn-linux-amd64)    echo "df6658c195882ff2f6cefb44050e8cb2c238ceb2b6e3fbefb931698f4f0519cb" ;;
    udp-zivpn-linux-arm64)    echo "1bc3f0a46db2b4a4771dd08e68e2134c55d7c48874334ed7bba512d983bfa83a" ;;
    udp-zivpn-linux-arm)      echo "45671cdf1ee995a33273128f8c953747c003da7cdc228b9b34e68e080eb6a123" ;;
    dnstt-server-linux-amd64) echo "5d8cbd72abf12bd04a50649204d9013605eb35213ffc508c8909d5254d349493" ;;
    dnstt-server-linux-arm64) echo "463e5f56bbb21c74028bbd32b9c22f9a3a5e52a3120f92e51a8c5dd6e6bff2d2" ;;
    dnstt-client-linux-amd64) echo "ac260d65cb5805190ce9cce248075567e96f7da9b320666f5b9fdf58b802e2e1" ;;
    dnstt-client-linux-arm64) echo "c439c05bea5b591bf888ad91dd1d0baa1570fa7991ff647cdfb42209bf87eb30" ;;
    # nadiavpn/sshws commit 85f8f0f: the wild-HTTP engine (pure C), amd64
    ssh-ws-wild-amd64)        echo "04ee290e8b00c3e1f6e9c048879152df963158f26cf29377384a0ae1a43ebfaf" ;;
    *) return 1 ;;
  esac
}
# True when FILE has the known checksum of release asset NAME.
asset_ok() {
  local want
  want=$(asset_sha256 "$2") || return 1
  [[ "$(sha256sum <"$1" 2>/dev/null | cut -c1-64)" == "$want" ]]
}

ensure_nologin_shell() {
  local sh=""
  if [[ -x /usr/sbin/nologin ]]; then sh=/usr/sbin/nologin
  elif [[ -x /sbin/nologin ]]; then sh=/sbin/nologin
  fi
  [[ -z "$sh" ]] && { echo ""; return 1; }
  touch /etc/shells 2>/dev/null
  grep -qxF "$sh" /etc/shells 2>/dev/null || echo "$sh" >> /etc/shells
  if [[ "$sh" == /usr/sbin/nologin ]] && [[ -e /sbin/nologin ]]; then
    grep -qxF "/sbin/nologin" /etc/shells 2>/dev/null || echo "/sbin/nologin" >> /etc/shells
  fi
  echo "$sh"
  return 0
}

duration_to_seconds() {
  local v="${1%?}" u="${1: -1}"
  [[ "$v" =~ ^[0-9]+$ ]] || { echo 0; return; }
  case "$u" in
    m) echo $(( 10#$v * 60 ));;
    h) echo $(( 10#$v * 3600 ));;
    d) echo $(( 10#$v * 86400 ));;
    *) echo 0;;
  esac
}

# --- Telegram ---
tg_is_configured() {
  [[ -s "$AS_BOTKEY" && -s "$AS_CHATID" ]]
}

# Quote a value for a curl config file (curl --config -), so that tokens,
# passwords and message text go to curl on stdin instead of its command
# line, where any local process can read them in /proc.
curl_cfg_quote() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}

html_escape() {
  local s="$1"
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//>/&gt;}
  printf '%s' "$s"
}

_tg_raw() {
  local body="$1" mode="$2" token chat
  token=$(cat "$AS_BOTKEY" 2>/dev/null)
  chat=$(cat "$AS_CHATID" 2>/dev/null)
  [[ -z "$token" || -z "$chat" ]] && return 1
  {
    printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${token}/sendMessage")"
    printf 'data = %s\n' "$(curl_cfg_quote "chat_id=${chat}")"
    printf 'data = "disable_web_page_preview=true"\n'
    [[ -n "$mode" ]] && printf 'data = %s\n' "$(curl_cfg_quote "parse_mode=${mode}")"
    printf 'data-urlencode = %s\n' "$(curl_cfg_quote "text=${body}")"
  } | curl -s --max-time 25 -X POST --config - 2>/dev/null
}

# Capped: the minute jobs send these, and a flood wait of many minutes
# would hold back every job after them (expiry, quota, locks).
_tg_retry_after() {
  local n; n=$(printf '%s' "$1" | grep -o '"retry_after":[0-9]\+' | grep -o '[0-9]\+')
  [[ "$n" =~ ^[0-9]+$ ]] || n=2
  (( 10#$n > 30 )) && n=30
  echo "$n"
}

# Telegram refuses a message over 4096 characters. A longer one (an Xray
# account with a link per transport) goes out in parts, split between lines:
# every line of these messages closes the HTML tags it opens.
tg_send() {
  local text="$1" chunk="" line rc=0
  tg_is_configured || return 1
  text=${text//%0A/$'\n'}
  if (( ${#text} <= 3800 )); then _tg_send_one "$text"; return; fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$chunk" ]] && (( ${#chunk} + ${#line} + 1 > 3800 )); then
      _tg_send_one "$chunk" || rc=1
      chunk=""
    fi
    chunk+="${line}"$'\n'
  done <<<"$text"
  if [[ -n "$chunk" ]]; then _tg_send_one "$chunk" || rc=1; fi
  return "$rc"
}

_tg_send_one() {
  local text="$1" resp
  resp=$(_tg_raw "$text" "HTML")
  if [[ "$resp" == *'"error_code":429'* ]]; then
    sleep "$(_tg_retry_after "$resp")"
    resp=$(_tg_raw "$text" "HTML")
  fi
  [[ "$resp" == *'"ok":true'* ]] && return 0

  local plain; plain=$(printf '%s' "$text" | sed -e 's/<[^>]*>//g')
  resp=$(_tg_raw "$plain" "")
  if [[ "$resp" == *'"error_code":429'* ]]; then
    sleep "$(_tg_retry_after "$resp")"
    resp=$(_tg_raw "$plain" "")
  fi
  [[ "$resp" == *'"ok":true'* ]]
}

require_root() {
  if [[ $EUID -ne 0 ]]; then err "This must be run as root."; exit 1; fi
}

# Safety net: a menu that keeps asking with no usable terminal (stdin closed,
# piped, or no tty) would otherwise loop and spawn copies of itself until the
# host cannot fork any more - that is what left an SSH host unable to start a
# session. Each entry through the menu counts; past a small depth with no tty
# the menu stops instead of looping.
menu_depth_guard() {
  local d="${MENU_DEPTH:-0}"
  (( d >= 3 )) && ! [[ -t 0 ]] && return 1
  export MENU_DEPTH=$(( d + 1 ))
  return 0
}
