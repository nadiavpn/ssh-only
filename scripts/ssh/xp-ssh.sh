#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Auto-expire SSH accounts (DB-driven)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

db_init
now=$(date +%s)

# Read the list first so no read transaction is open while rows are updated.
# Locked accounts ('suspended') expire too: their Unix user goes away.
mapfile -t due < <(db_query "SELECT username FROM accounts
                             WHERE protocol='ssh' AND status IN ('active','suspended')
                               AND expired_at < ${now};")

expired=0
for user in "${due[@]}"; do
  [[ -z "$user" ]] && continue
  valid_username "$user" || continue
  # Claim, kick and remove under the account lock, so a renewal cannot land
  # between the claim and userdel (it would re-activate a row whose Unix
  # user is about to disappear). A renewal that ran first has moved
  # expired_at forward, and then the claim changes nothing.
  acc_lock || continue
  claimed=$(db_query "UPDATE accounts SET status='expired', note='', updated_at=strftime('%s','now')
                      WHERE protocol='ssh' AND username='$(sql_escape "$user")'
                        AND status IN ('active','suspended') AND expired_at < ${now};
                      SELECT changes();")
  if [[ "$claimed" != "1" ]]; then acc_unlock; continue; fi
  # Kick only this customer. Restarting Dropbear here dropped every WS/SSL
  # customer each time any single account expired.
  acc_ssh_kick "$user"
  id "$user" &>/dev/null && userdel --force "$user" >/dev/null 2>&1
  db_audit "expire" "ssh" "$user" ""
  acc_unlock
  expired=$((expired+1))
  tg_send "<b>[ SSH EXPIRED ]</b>%0AUsername: <code>${user}</code>"
done
# Expired passwords stop working in ZiVPN too (one restart for the batch).
(( expired > 0 )) && zivpn_sync
exit 0
