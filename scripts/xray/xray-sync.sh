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
# Asked by hand (or by an update): try again a config Xray once failed
# to start with (lib/xray.sh), e.g. after freeing the port it wanted.
rm -f "$XR_FAILED"
xr_sync || exit 1
exit 0
