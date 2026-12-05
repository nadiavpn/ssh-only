#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SSH rescue guard: brings sshd back if it is not listening
#              Installed to /usr/local/sbin/ssh-guard by install.sh, run
#              2 minutes after the install, on every boot (ssh-guard.timer)
#              and manually from the diagnosis menu.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# NOTE: this file is the single source of truth. install.sh installs this copy
# (from the checkout, or from raw.githubusercontent when run standalone).
# Do not keep a second copy of this logic inside install.sh.
# Rescue net: run a couple of minutes after the install and on every boot.
# The real test is "is something listening on port 22", not "is the unit
# active": on some provider images sshd runs outside systemd, where the unit
# is inactive/disabled while SSH works fine. Asking the unit would then
# neither detect a real outage nor fix one.
#
# Installed by install.sh. Nothing else on the host writes /run/sshd, which
# is why a plain sshd restart fails with "Missing privilege separation
# directory: /run/sshd" after every reboot on those images.
mkdir -p /run/sshd 2>/dev/null
chmod 0755 /run/sshd 2>/dev/null
ssh_ok() { ss -tlnH 2>/dev/null | grep -qE '[:.]22([[:space:]]|$)'; }
under_systemd() { [[ -d /run/systemd/system ]] && ! grep -qa 'container=' /proc/1/environ 2>/dev/null; }

# The config is only worth reverting when sshd itself rejects it. "sshd -t"
# alone is not a good test: it also prints "Missing privilege separation
# directory", which the mkdir above has just fixed and which has nothing to do
# with the file's content. "sshd -T" prints the effective config, so its
# stderr carries real complaints only - and it also catches a config that
# "sshd -t" accepts but the sshd.service unit cannot start.
config_ok() {
  command -v sshd >/dev/null 2>&1 || return 0
  [[ -z "$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>&1 >/dev/null)" ]]
}

# sshd takes at most 16 listen sockets and every "Port" line costs two (IPv4
# and IPv6). More lines than that make it refuse to start with "fatal: Too
# many listen sockets", and "sshd -t" does not catch it. Restoring the backup
# in that case would not help either, because the backup has the same lines,
# so the extra Port lines are trimmed first, newest ones last kept.
sockets_ok() {
  local n; n=$(grep -cE '^Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null || echo 0)
  (( n <= 8 ))
}

trim_extra_ports() {
  local n; n=$(grep -cE '^Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null || echo 0)
  (( n <= 8 )) && return 0
  local p
  # keep port 22 unconditionally, then the first configured ones
  local lines; lines=$(grep -E '^Port[[:space:]]' /etc/ssh/sshd_config | awk '{print $2}')
  local out="22" c=1
  for p in $lines; do
    [[ "$p" == "22" ]] && continue
    (( c >= 8 )) && break
    out="$out $p"; c=$(( c + 1 ))
  done
  sed -i '/^Port[[:space:]]/d' /etc/ssh/sshd_config
  for p in $out; do echo "Port $p" >>/etc/ssh/sshd_config; done
  grep -qE '^Port[[:space:]]+22$' /etc/ssh/sshd_config || echo 'Port 22' >>/etc/ssh/sshd_config
  logger -t ssh-guard "trimmed Port lines to $(grep -cE '^Port[[:space:]]' /etc/ssh/sshd_config) (sshd socket limit)"
  return 0
}

ssh_ok && exit 0

# 1) The unit may just be stopped (or never enabled). Try it first.
if under_systemd; then
  systemctl unmask ssh sshd >/dev/null 2>&1
  systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1
  systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1
  sleep 2
  ssh_ok && { logger -t ssh-guard "sshd restarted through its unit"; exit 0; }

  # The unit did not help and the config is fine: the unit itself is the
  # problem, so further systemctl attempts are pointless. Go straight to the
  # direct start below instead of needlessly throwing away a good config.
  if config_ok; then
    ssh_ok && exit 0
  fi
fi

# 2) Still down AND the config is actually rejected: put the known-good one
# back. Never touch a healthy sshd_config (the earlier guard did, which is how
# a working install ended up with bare OpenSSH defaults: no Port lines, no
# Banner; port 22 survived only through systemd socket activation).
# Too many Port lines is not a broken config in the usual sense: the file is
# fine, there are just more ports than sshd can open. Trim instead of
# reverting, otherwise the (good) config is replaced by an older good one and
# the extra ports silently disappear.
if ! sockets_ok; then
  trim_extra_ports
fi

if ! config_ok; then
  for bak in /etc/ssh/sshd_config.ssh-only.bak /etc/ssh/sshd_config.dpkg-old \
             /etc/ssh/sshd_config.orig /etc/ssh/sshd_config.bak-ssh-only; do
    if [[ -f "$bak" ]]; then
      cp -f "$bak" /etc/ssh/sshd_config
      logger -t ssh-guard "sshd_config was rejected; restored $bak"
      break
    fi
  done
  grep -qE '^Port[[:space:]]+22$' /etc/ssh/sshd_config 2>/dev/null || echo 'Port 22' >>/etc/ssh/sshd_config
  mkdir -p /run/sshd 2>/dev/null
fi
if under_systemd; then
  systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1
fi
sleep 2
ssh_ok && exit 0

# 3) Last resort, so the operator is never locked out: start sshd directly.
# A plain login task has no controlling terminal and double-forks itself, so
# it survives this script exiting. The next reboot uses the unit again.
#
# Only kill a running sshd when the config is fine; if it is broken, stopping
# the working daemon first would turn a restart problem into a lockout. In
# that case sshd is asked to reload instead (it keeps serving if it refuses).
if pgrep -x sshd >/dev/null 2>&1; then
  if config_ok; then
    pkill -x sshd >/dev/null 2>&1
    sleep 1
  else
    kill -HUP "$(pgrep -o -x sshd)" >/dev/null 2>&1
    sleep 2
    ssh_ok && { logger -t ssh-guard "sshd kept running (config rejected, reload not applied)"; exit 0; }
  fi
fi
setsid /usr/sbin/sshd >/dev/null 2>&1 || command sshd >/dev/null 2>&1
sleep 2
if ssh_ok; then
  logger -t ssh-guard "sshd started directly (systemd unit is not usable on this host)"
  exit 0
fi
logger -t ssh-guard "could not restore sshd; manual fix required"
exit 1
