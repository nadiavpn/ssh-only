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
    [[ "$(db_query "UPDATE accounts SET status='expired', note=CASE WHEN note='locked' THEN 'locked' ELSE '' END, updated_at=strftime('%s','now')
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
  if nz_running; then
    # Usage resets NoobzVPN could not take before (it was down): again now.
    local pu
    while IFS= read -r pu; do
      [[ -n "$pu" ]] || continue
      if ! nz_valid_username "$pu" || nz_cli reset "$pu" >/dev/null 2>&1; then _nz_pending_del "$pu"; fi
    done < <(cat "$NZ_RESET_PENDING" 2>/dev/null)
  fi
  if nz_running && have=$(nz_cli print-all 2>/dev/null) && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$have"; then
    # Added as the difference from the counter seen last time (kept in
    # $state), not copied: a reset NoobzVPN missed no longer brought back the
    # traffic of a period the customer had renewed past (and quota-locked
    # them again), and a counter NoobzVPN lost (reinstall) no longer erased
    # the panel's. A counter lower than last time was reset: all of it is
    # new. The first run only takes the counters as they are.
    # Names are checked against [A-Za-z0-9_] before they reach the SQL.
    local state="${AS_ETC}/noobz-counters" prev first=false out
    [[ -f "$state" ]] || first=true
    prev=$(jq -Rn '[inputs | split(" ") | select(length == 2 and (.[1] | test("^[0-9]+$")))
                    | {(.[0]): (.[1] | tonumber)}] | add // {}' "$state" 2>/dev/null) || prev='{}'
    [[ -n "$prev" ]] || prev='{}'
    # A user NoobzVPN does not list this time (it was just restarting, say)
    # keeps the counter seen last: dropping it would count all of their
    # traffic again when they are back.
    out=$(jq -r --arg q "'" --argjson prev "$prev" --argjson first "$first" '
      ( to_entries[] | select(.key | test("^[A-Za-z0-9_]{3,16}$"))
        | (((.value.statistic.bytes_usage.up // 0) + (.value.statistic.bytes_usage.down // 0)) | floor) as $t
        | $prev[.key] as $p
        | (if $p == null then (if $first then 0 else $t end) elif $t >= $p then $t - $p else $t end) as $d
        | "S \(.key) \($t)",
          (if $d > 0 then "Q UPDATE accounts SET used_bytes = used_bytes + \($d) WHERE protocol=\($q)noobzvpn\($q) AND username=\($q)\(.key)\($q) AND status!=\($q)deleted\($q);" else empty end) ),
      ( . as $h | $prev | to_entries[] | .key as $k
        | select(($k | test("^[A-Za-z0-9_]{3,16}$")) and ($h | has($k) | not))
        | "S \($k) \(.value)" )
    ' <<<"$have") || out=""
    sql=$(sed -n 's/^Q //p' <<<"$out")
    # The new counters are kept only once their traffic is stored: a failed
    # write is counted again next run, never lost.
    if [[ -z "$sql" ]] || printf 'BEGIN;\n%s\nCOMMIT;\n' "$sql" \
         | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB" >/dev/null 2>&1; then
      ( umask 077; sed -n 's/^S //p' <<<"$out" >"${state}.tmp" && mv -f "${state}.tmp" "$state" )
    else
      echo "xp-noobz: could not store the traffic used; counted again next run" >&2
    fi
  fi

  # 4. Quota used up.
  rows=$(db_query "SELECT username, quota_bytes, used_bytes FROM accounts
                   WHERE protocol='${NZ_PROTO}' AND status='active'
                     AND quota_bytes > 0 AND used_bytes >= quota_bytes;" $'\x1f') || return 1
  while IFS=$'\x1f' read -r u q used; do
    [[ "$q" =~ ^[0-9]{1,18}$ ]] || continue
    nz_valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='suspended', note='quota', updated_at=strftime('%s','now')
                    WHERE protocol='${NZ_PROTO}' AND username='${u}' AND status='active'
                      AND quota_bytes > 0 AND used_bytes >= quota_bytes;
                    SELECT changes();")" == "1" ]] || continue
    db_audit "quota_lock" "$NZ_PROTO" "$u" "used=${used} quota=${q}"
    locked+=("${u}|$(( 10#$q / NZ_GB ))")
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
