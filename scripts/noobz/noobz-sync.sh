#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Make NoobzVPN's user list match the account database
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Only the accounts that differ are changed; nobody is disconnected for it.
. /usr/local/sbin/lib/noobz.sh
require_root
db_init
nz_installed || { echo "NoobzVPN is not installed (menu -> NoobzVPN -> Install)."; exit 0; }
nz_sync || exit 1
exit 0
