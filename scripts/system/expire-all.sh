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
[[ -x /usr/local/sbin/xp-wg ]] && xp-wg
# A version installed by an older menu-update did not get the steps a new
# version needs besides its files (menu-update --post-update): run them
# once, as their own unit, not inside this minute job.
if [[ -s /etc/ssh-only/.commit && -x /usr/local/sbin/menu-update ]] \
   && ! cmp -s /etc/ssh-only/.commit /etc/ssh-only/.post-update \
   && ! systemctl is-active --quiet nadia-post-update.service; then
  systemd-run --quiet --no-block --collect --unit=nadia-post-update \
    /usr/local/sbin/menu-update --post-update
fi
exit 0
