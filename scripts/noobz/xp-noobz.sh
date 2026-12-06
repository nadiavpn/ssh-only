#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: NoobzVPN accounts every minute (run by expire-all): expiry,
#              the end of Limit IP locks, traffic used and quota
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# NoobzVPN keeps each user's traffic (up + down since its last reset) and
# saves it every 30 s; it is copied into accounts.used_bytes here. A renewal
# or a usage reset sets both back to 0 (lib/noobz.sh). An account whose
# quota is used up is locked (note 'quota'); NoobzVPN itself already stops
# it at its bandwidth limit, which is the same quota.
# Then _nz_sync applies every change, and turns a block NoobzVPN made for
# too many devices into a Limit IP lock of NZ_LIMIT_LOCK_MIN minutes.
. /usr/local/sbin/lib/noobz.sh

db_init
nz_installed || exit 0
now=$(date +%s)
expired=() locked=() devblocked=()

run() {
  local rows u have sql q used
  # 1. Expiry: claimed in one UPDATE each, so a renewal that ran first wins.
  rows=$(db_query "SELECT username FROM accounts WHERE protocol='${NZ_PROTO}'
                     AND status IN ('active','suspended') AND expired_at < ${now};") || return 1
  while IFS= read -r u; do
    nz_valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='expired', note='', updated_at=strftime('%s','now')
                    WHERE protocol='${NZ_PROTO}' AND username='${u}'
                      AND status IN ('active','suspended') AND expired_at < ${now};
                    SELECT changes();")" == "1" ]] || continue
    db_audit "expire" "$NZ_PROTO" "$u" ""
    expired+=("$u")
  done <<<"$rows"

  # 2. Limit IP locks end on their own.
  local note until
  rows=$(db_query "SELECT username, note FROM accounts WHERE protocol='${NZ_PROTO}'
                     AND status='suspended' AND note LIKE 'iplimit-until:%';" $'\x1f') || return 1
  while IFS=$'\x1f' read -r u note; do
    nz_valid_username "$u" || continue
    until=${note#iplimit-until:}
    [[ "$until" =~ ^[0-9]{1,12}$ ]] || until=0
    (( 10#$until <= now )) || continue
    db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
             WHERE protocol='${NZ_PROTO}' AND username='${u}' AND status='suspended'
               AND note='$(sql_escape "$note")';"
    db_audit "iplimit_unlock" "$NZ_PROTO" "$u" ""
  done <<<"$rows"

  # 3. Traffic used, from NoobzVPN's counters (when it answers).
  if nz_running && have=$(nz_cli print-all 2>/dev/null) && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$have"; then
    # Names are checked against [A-Za-z0-9_] before they reach the SQL.
    sql=$(jq -r --arg q "'" '
      to_entries[] | select(.key | test("^[A-Za-z0-9_]{3,16}$"))
      | (((.value.statistic.bytes_usage.up // 0) + (.value.statistic.bytes_usage.down // 0)) | floor) as $t
      | "UPDATE accounts SET used_bytes=\($t) WHERE protocol=\($q)noobzvpn\($q)
           AND username=\($q)\(.key)\($q) AND status!=\($q)deleted\($q) AND used_bytes!=\($t);"
    ' <<<"$have") || sql=""
    [[ -n "$sql" ]] && db_exec "BEGIN; ${sql} COMMIT;"
  fi

  # 4. Quota used up.
  rows=$(db_query "SELECT username, quota_bytes, used_bytes FROM accounts
                   WHERE protocol='${NZ_PROTO}' AND status='active'
                     AND quota_bytes > 0 AND used_bytes >= quota_bytes;" $'\x1f') || return 1
  while IFS=$'\x1f' read -r u q used; do
    nz_valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='suspended', note='quota', updated_at=strftime('%s','now')
                    WHERE protocol='${NZ_PROTO}' AND username='${u}' AND status='active'
                      AND quota_bytes > 0 AND used_bytes >= quota_bytes;
                    SELECT changes();")" == "1" ]] || continue
    db_audit "quota_lock" "$NZ_PROTO" "$u" "used=${used} quota=${q}"
    locked+=("${u}|$(( q / NZ_GB ))")
  done <<<"$rows"

  # 5. Every run, not only after a change: a sync that failed before
  #    (NoobzVPN restarting) is retried. Nothing is sent when all matches.
  nz_running && _nz_sync >/dev/null 2>&1
  devblocked=("${NZ_DEVBLOCKED[@]}")
  return 0
}
acc_locked run

for u in "${expired[@]}"; do
  tg_send "<b>[ NoobzVPN EXPIRED ]</b>%0AUsername: <code>${u}</code>"
done
for e in "${locked[@]}"; do
  tg_send "<b>[ NoobzVPN QUOTA ]</b>%0AUsername: <code>${e%%|*}</code>%0AQuota: ${e#*|} GB used up%0AAction: locked"
done
for u in "${devblocked[@]}"; do
  tg_send "<b>[ NoobzVPN DEVICE LIMIT ]</b>%0AUsername: <code>${u}</code>%0AAction: locked ${NZ_LIMIT_LOCK_MIN} min"
done
exit 0
