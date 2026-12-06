#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: WireGuard accounts every minute (run by expire-all): expiry,
#              traffic used and quota
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# The traffic of each peer since the last run is added to used_bytes
# (lib/wg.sh, wg_collect_usage). An account whose quota is used up is locked
# (note 'quota'); an expired one is marked expired. _wg_sync then takes
# both off the interface. A renewal or a usage reset counts from 0 again.
. /usr/local/sbin/lib/wg.sh

db_init
wg_installed || exit 0
now=$(date +%s)
expired=() locked=()

run() {
  local rows u q used
  # 1. Expiry: claimed in one UPDATE each, so a renewal that ran first wins.
  rows=$(db_query "SELECT username FROM accounts WHERE protocol='${WG_PROTO}'
                     AND status IN ('active','suspended') AND expired_at < ${now};") || return 1
  while IFS= read -r u; do
    wg_valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='expired', note=CASE WHEN note='locked' THEN 'locked' ELSE '' END, updated_at=strftime('%s','now')
                    WHERE protocol='${WG_PROTO}' AND username='${u}'
                      AND status IN ('active','suspended') AND expired_at < ${now};
                    SELECT changes();")" == "1" ]] || continue
    db_audit "expire" "$WG_PROTO" "$u" ""
    expired+=("$u")
  done <<<"$rows"

  # 2. Traffic used.
  wg_collect_usage

  # Addresses of accounts gone from the database (the main menu's "delete
  # expired accounts" removes their rows): free for new accounts.
  db_exec "DELETE FROM wg_peers WHERE username NOT IN
             (SELECT username FROM accounts WHERE protocol='${WG_PROTO}' AND status!='deleted');"

  # 3. Quota used up.
  rows=$(db_query "SELECT username, quota_bytes, used_bytes FROM accounts
                   WHERE protocol='${WG_PROTO}' AND status='active'
                     AND quota_bytes > 0 AND used_bytes >= quota_bytes;" $'\x1f') || return 1
  while IFS=$'\x1f' read -r u q used; do
    [[ "$q" =~ ^[0-9]{1,18}$ ]] || continue
    wg_valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='suspended', note='quota', updated_at=strftime('%s','now')
                    WHERE protocol='${WG_PROTO}' AND username='${u}' AND status='active'
                      AND quota_bytes > 0 AND used_bytes >= quota_bytes;
                    SELECT changes();")" == "1" ]] || continue
    db_audit "quota_lock" "$WG_PROTO" "$u" "used=${used} quota=${q}"
    locked+=("${u}|$(( 10#$q / WG_GB ))")
  done <<<"$rows"

  # 4. Every run, not only after a change: a sync that failed before is
  #    retried. "wg syncconf" changes nothing when all matches.
  wg_running && _wg_sync >/dev/null 2>&1
  return 0
}
acc_locked run

for u in "${expired[@]}"; do
  tg_send "<b>[ WireGuard EXPIRED ]</b>%0AUsername: <code>${u}</code>"
done
for e in "${locked[@]}"; do
  tg_send "<b>[ WireGuard QUOTA ]</b>%0AUsername: <code>${e%%|*}</code>%0AQuota: ${e#*|} GB used up%0AAction: locked"
done
exit 0
