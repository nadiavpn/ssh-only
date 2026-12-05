#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Rebuild ZiVPN's password list from the active SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Every account script already does this when an account changes; run it by
# hand after editing the database, or from the installer.
. /usr/local/sbin/lib/account.sh
require_root
db_init >/dev/null
if ! zivpn_installed; then
  info "ZiVPN (UDP Custom) is not installed; nothing to sync."; exit 0
fi
if zivpn_sync; then
  n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND status='active';")
  ok "ZiVPN accepts the passwords of ${n} active SSH account(s), plus the manual ones."
else
  err "Could not update ${ZIVPN_CONF}."; exit 1
fi
