#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Limit IP for Xray accounts; run every minute by expire-all
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Counts the client addresses each account connected from in the last
# XR_LIMIT_WINDOW seconds of the Xray access log. An account over its limit
# is locked (status 'suspended') for XR_LIMIT_LOCK_MIN minutes; xp-xray
# unlocks it. The lock removes the user from the running Xray through its
# API: new connections are refused at once (Xray apps open one per app
# connection), and nobody else is disconnected.
# Addresses come from X-Forwarded-For (WebSocket, set by HAProxy) and the
# PROXY protocol (REALITY). Connections from 127.0.0.1 (local tests) are
# not counted. Cloudflare's addresses (CDN and Onering customers) count as
# one: the edge, not the customer, is what this server sees.
# ========================================================
. /usr/local/sbin/lib/xray.sh

db_init
xr_installed || exit 0
[[ -s "$XR_ACCESS_LOG" ]] || exit 0

WINDOW="${XR_LIMIT_WINDOW:-120}"
LOCK_MIN="${XR_LIMIT_LOCK_MIN:-15}"
now=$(date +%s)
win=$(xr_log_window "$WINDOW") || exit 0
cutoff="${win%|*}"; upto="${win#*|}"

# "user@proto count" for every account seen in the window.
declare -A SEEN
while read -r em n; do
  [[ -n "$em" && "$n" =~ ^[0-9]+$ ]] && SEEN[$em]=$n
done < <(
  tail -n 50000 "$XR_ACCESS_LOG" 2>/dev/null \
    | awk -v c="$cutoff" -v t="$upto" -v cdn4="$AS_CDN4" -v cdn6="$AS_CDN6" "${AS_CDN_AWK}"'
    $3 == "from" && $5 == "accepted" && ($1 " " substr($2, 1, 8)) >= c && ($1 " " substr($2, 1, 8)) <= t {
      ip = $4; sub(/^(tcp|udp):/, "", ip); sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip)
      em = ""; for (i = 6; i <= NF; i++) if ($i == "email:") em = $(i + 1)
      # Behind the CDN one client shows up from many edge addresses.
      if (is_cdn(ip)) ip = "cdn"
      if (em != "" && ip != "127.0.0.1" && ip != "::1") print em, ip
    }' | sort -u | awk '{ c[$1]++ } END { for (e in c) print e, c[e] }'
)
(( ${#SEEN[@]} > 0 )) || exit 0

locked=()
run() {
  local rows p u lim n changed=0
  rows=$(db_query "SELECT protocol, username, limit_ip FROM accounts
                   WHERE protocol IN (${XR_PROTOS_SQL}) AND status='active' AND limit_ip > 0;" $'\x1f') || return 1
  while IFS=$'\x1f' read -r p u lim; do
    [[ -n "$u" ]] || continue
    xr_proto_ok "$p" && valid_username "$u" && [[ "$lim" =~ ^[0-9]{1,6}$ ]] || continue
    n=${SEEN["${u}@${p}"]:-0}
    (( n > 10#$lim )) || continue
    [[ "$(db_query "UPDATE accounts SET status='suspended',
                      note='iplimit-until:$(( now + LOCK_MIN * 60 ))', updated_at=strftime('%s','now')
                    WHERE protocol='${p}' AND username='$(sql_escape "$u")' AND status='active';
                    SELECT changes();")" == "1" ]] || continue
    db_audit "iplimit_lock" "$p" "$u" "ips=${n}/${lim} lock=${LOCK_MIN}m"
    locked+=("${p}|${u}|${n}|${lim}")
    changed=1
  done <<<"$rows"
  (( changed )) && _xr_sync
  return 0
}
acc_locked run

for e in "${locked[@]}"; do
  IFS='|' read -r p u n lim <<<"$e"
  tg_send "<b>[ $(xr_label "$p") IP LIMIT ]</b>%0AUsername: <code>${u}</code>%0AIPs: ${n}/${lim}%0AAction: locked ${LOCK_MIN} min"
done
exit 0
