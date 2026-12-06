#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Per-minute account pass, invoked by the autoexpire.timer
#              systemd unit: SSH expiry, then Xray expiry and Limit IP,
#              then NoobzVPN.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
xp-ssh
# Each exits at once on a server without Xray.
[[ -x /usr/local/sbin/xp-xray ]] && xp-xray
[[ -x /usr/local/sbin/limit-ip-xray ]] && limit-ip-xray
[[ -x /usr/local/sbin/quota-xray ]] && quota-xray
[[ -x /usr/local/sbin/xp-noobz ]] && xp-noobz
exit 0
