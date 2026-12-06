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
  # An operator's lock (note 'locked') outlives the expiry: a renewal must
  # not reopen an account that was locked on purpose (db_set_expired).
  claimed=$(db_query "UPDATE accounts SET status='expired',
                        note=CASE WHEN note='locked' THEN 'locked' ELSE '' END,
                        updated_at=strftime('%s','now')
                      WHERE protocol='ssh' AND username='$(sql_escape "$user")'
                        AND status IN ('active','suspended') AND expired_at < ${now};
                      SELECT changes();")
  if [[ "$claimed" != "1" ]]; then acc_unlock; continue; fi
  # Password locked first, so a reconnect between the kick and userdel
  # fails. Kick only this customer: restarting Dropbear here dropped every
  # WS/SSL customer each time any single account expired.
  acc_is_customer_user "$user" && usermod -L "$user" >/dev/null 2>&1
  acc_ssh_kick "$user"
  acc_is_customer_user "$user" && userdel --force "$user" >/dev/null 2>&1
  db_audit "expire" "ssh" "$user" ""
  acc_unlock
  expired=$((expired+1))
  tg_send "<b>[ SSH EXPIRED ]</b>%0AUsername: <code>${user}</code>"
done
# An expired account whose Unix user is still here (userdel failed: a locked
# /etc/passwd, a full disk) would keep working over Dropbear, which does not
# read the shadow expiry. Try again each run.
mapfile -t stale < <(grep -xF -f <(db_query "SELECT username FROM accounts WHERE protocol='ssh' AND status='expired';") \
                       <(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 ~ /(nologin|false)$/ {print $1}'))
for user in "${stale[@]}"; do
  valid_username "$user" || continue
  acc_lock || continue
  if [[ "$(db_get_field "ssh" "$user" "status")" == "expired" ]] && acc_is_customer_user "$user"; then
    acc_ssh_kick "$user"
    userdel --force "$user" >/dev/null 2>&1 && db_audit "expire" "ssh" "$user" "unix user removed on retry"
  fi
  acc_unlock
done
# Every run, not only after an expiry: a sync that failed before (the
# account lock was busy) is retried, so an expired password never keeps
# working in ZiVPN. Nothing is restarted when the list already matches.
zivpn_sync
exit 0
