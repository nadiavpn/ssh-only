#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Rebuild the Xray config from the account database
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Xray is restarted only when the config changed.
. /usr/local/sbin/lib/xray.sh
require_root
db_init
xr_installed || { echo "Xray is not installed (menu -> Xray Settings -> Install)."; exit 0; }
xr_sync || exit 1
exit 0
