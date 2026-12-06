#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Count Xray traffic per account and lock accounts over quota
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Run every minute by expire-all. Xray counts each user's traffic
# (StatsService, policy statsUserUplink/Downlink); the counters are read and
# reset in one call, and added to accounts.used_bytes. An account whose
# quota (quota_bytes > 0) is used up is locked: status 'suspended', note
# 'quota'. A renewal, a higher quota or a usage reset (API changelimbw,
# reset_bw "yes") makes it active again.
#
# Xray loses its counters when it restarts: traffic since the last run is
# then not counted. Account changes never restart Xray (see lib/xray.sh).
. /usr/local/sbin/lib/xray.sh

db_init
xr_installed || exit 0
systemctl is-active --quiet "$XR_SERVICE" || exit 0

locked=()
run() {
  local stats sql n rows p u q used spool="${XR_STATE}/quota-pending.sql"
  # {"stat":[{"name":"user>>>EMAIL>>>traffic>>>uplink","value":N}, ...]};
  # a counter at 0 has no "value".
  stats=$(xr_api statsquery -pattern 'user>>>' -reset 2>/dev/null) || stats=""
  # The names are checked against [A-Za-z0-9_] before they reach the SQL.
  sql=$(jq -r --arg protos "vmess vless trojan shadowsocks" --arg q "'" '
    ($protos | split(" ")) as $ok |
    [.stat[]? | select(.name | test("^user>>>.+>>>traffic>>>(up|down)link$"))
              | {e: (.name | split(">>>")[1]), v: ((.value // 0) | tonumber? // 0)}]
    | group_by(.e)[]
    | {e: .[0].e, v: (map(.v) | add)}
    | select(.v > 0)
    | (.e | capture("^(?<u>[A-Za-z0-9_]{3,32})@(?<p>[a-z]+)$")?) as $m
    | select($m != null and ($ok | index($m.p)) != null)
    | "UPDATE accounts SET used_bytes = used_bytes + \(.v | floor)
         WHERE protocol=\($q)\($m.p)\($q) AND username=\($q)\($m.u)\($q) AND status!=\($q)deleted\($q);"
  ' <<<"$stats") || sql=""
  # Xray has already reset its counters: traffic that could not be stored
  # (database busy, disk full) is kept for the next run instead of lost, and
  # goes in with that run's, in one transaction (all or nothing: never
  # counted twice). The statements come from the jq above only.
  [[ -s "$spool" ]] && sql="$(cat "$spool")"$'\n'"${sql}"
  if [[ -n "${sql//[[:space:]]/}" ]]; then
    if printf 'BEGIN;\n%s\nCOMMIT;\n' "$sql" \
         | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB" >/dev/null 2>&1; then
      rm -f "$spool"
    else
      mkdir -p "$XR_STATE"; chmod 700 "$XR_STATE"
      ( umask 077; printf '%s\n' "$sql" >"${spool}.tmp" && mv -f "${spool}.tmp" "$spool" )
      echo "quota-xray: database update failed; the traffic is kept in ${spool} for the next run" >&2
    fi
  fi

  rows=$(db_query "SELECT protocol, username, quota_bytes, used_bytes FROM accounts
                   WHERE protocol IN (${XR_PROTOS_SQL}) AND status='active'
                     AND quota_bytes > 0 AND used_bytes >= quota_bytes;" $'\x1f') || return 1
  n=0
  while IFS=$'\x1f' read -r p u q used; do
    [[ "$q" =~ ^[0-9]{1,18}$ ]] || continue
    [[ -n "$u" ]] || continue
    xr_proto_ok "$p" && valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='suspended', note='quota', updated_at=strftime('%s','now')
                    WHERE protocol='${p}' AND username='$(sql_escape "$u")' AND status='active'
                      AND quota_bytes > 0 AND used_bytes >= quota_bytes;
                    SELECT changes();")" == "1" ]] || continue
    db_audit "quota_lock" "$p" "$u" "used=${used} quota=${q}"
    locked+=("${p}|${u}|$(( 10#$q / XR_GB ))")
    n=$((n+1))
  done <<<"$rows"
  (( n > 0 )) && _xr_sync
  return 0
}
acc_locked run

for e in "${locked[@]}"; do
  IFS='|' read -r p u q <<<"$e"
  tg_send "<b>[ $(xr_label "$p") QUOTA ]</b>%0AUsername: <code>${u}</code>%0AQuota: ${q} GB used up%0AAction: locked"
done
exit 0
