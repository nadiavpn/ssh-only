#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: System Uninstaller for Nadia VPN SSH Only
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# clear(1) complains "TERM environment variable not set." without a terminal.
[[ -t 1 ]] && clear 2>/dev/null
echo ""
echo -e "\e[0;41;36m                 NADIA VPN SSH ONLY - UNINSTALLER                       \e[0m"
echo ""

if [[ $EUID -ne 0 ]]; then
    echo -e "\e[31mError: must be run as root.\e[0m"
    exit 1
fi

# The uninstaller stops Dropbear, HAProxy and the WS engine and removes the
# extra sshd ports. Run from a session on one of those, it would cut its own
# connection half-way, or leave the admin unable to log back in.
_session_port="${SSH_CONNECTION##* }"
case "$_session_port" in
    ""|22) ;;
    *)
        echo -e "\e[31mYou are connected on port ${_session_port}, which this uninstaller stops or removes.\e[0m"
        echo "Log in on port 22 (or the provider's console) and run it from there."
        exit 1 ;;
esac

echo -e "\e[31mWARNING: This removes ALL Nadia VPN SSH Only configs, accounts, and database!\e[0m"
read -rp "Type 'yes' to proceed: " confirm
if [[ "$confirm" != "yes" ]]; then
    echo "Uninstallation cancelled."
    exit 0
fi

echo "[1/8] Stopping and disabling services..."
SERVICES=(
    haproxy nginx dropbear ssh-ws slowdns badvpn badvpn@7100 badvpn@7200 badvpn@7300
    zivpn squid xray noobzvpns nadia-wg nadia-ovpn-net nadia-ipban nadia-ipban-scan.timer nadia-ipban-scan.service
    autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer clean.timer
    ssh-guard.timer
    nadia-api.service nadia-api.socket nadia-api-exec.socket
    openvpn-server@server-tcp-1194
    openvpn-server@server-udp-25000
)
for svc in "${SERVICES[@]}"; do
    systemctl stop "$svc" 2>/dev/null
    systemctl disable "$svc" 2>/dev/null
done

echo "[2/8] Removing systemd unit files..."
rm -f /etc/systemd/system/ssh-ws.service
rm -f /etc/systemd/system/slowdns.service
rm -f /etc/systemd/system/badvpn.service /etc/systemd/system/badvpn@.service
rm -f /etc/systemd/system/zivpn.service
rm -f /etc/systemd/system/xray.service
rm -f /etc/systemd/system/noobzvpns.service
rm -f /etc/systemd/system/nadia-wg.service /etc/sysctl.d/90-nadia-wg.conf
rm -f /etc/systemd/system/nadia-ipban.service /etc/systemd/system/nadia-ipban-scan.service \
      /etc/systemd/system/nadia-ipban-scan.timer /etc/systemd/system/nftables.service.d/nadia-ipban.conf
nft delete table inet nadia_ban 2>/dev/null
rm -f /etc/ssh/sshd_config.d/90-nadia-guard.conf /etc/ssh/sshd_config.d/90-nadia-local-root.conf
[[ "$(readlink /etc/systemd/system/sshd-unix-local.socket 2>/dev/null)" == /dev/null ]] \
    && systemctl unmask sshd-unix-local.socket >/dev/null 2>&1
rm -f /etc/systemd/system/nadia-ovpn-net.service \
      /etc/systemd/system/nftables.service.d/nadia-wg.conf \
      /etc/systemd/system/nftables.service.d/nadia-ovpn-net.conf
rm -f /etc/sysctl.d/90-nadia-conntrack.conf /etc/modules-load.d/nadia-conntrack.conf \
      /etc/modprobe.d/nadia-conntrack.conf
rm -f /etc/systemd/system/nadia-api.socket /etc/systemd/system/nadia-api.service \
      /etc/systemd/system/nadia-api-exec.socket /etc/systemd/system/nadia-api-exec@.service
rm -f /etc/systemd/system/dropbear.service
rm -f /etc/systemd/system/autoexpire.timer   /etc/systemd/system/autoexpire.service
rm -f /etc/systemd/system/limit-ip-ssh.timer /etc/systemd/system/limit-ip-ssh.service
rm -f /etc/systemd/system/backup.timer       /etc/systemd/system/backup.service
rm -f /etc/systemd/system/fixlog.timer       /etc/systemd/system/fixlog.service
rm -f /etc/systemd/system/clean.timer        /etc/systemd/system/clean.service
# fixlog --install: quiet drop-ins and the journal's caps (journald keeps
# running with its defaults after the restart below).
rm -rf /etc/systemd/system/autoexpire.service.d /etc/systemd/system/limit-ip-ssh.service.d \
       /etc/systemd/system/backup.service.d
if [[ -f /etc/systemd/journald.conf.d/90-nadia.conf ]]; then
  rm -f /etc/systemd/journald.conf.d/90-nadia.conf
  systemctl restart systemd-journald 2>/dev/null
fi
rm -f /etc/systemd/system/ssh-guard.timer    /etc/systemd/system/ssh-guard.service
# tmpfiles entry that re-creates /run/sshd on every boot.
rm -f /etc/tmpfiles.d/sshd.conf 2>/dev/null
systemctl daemon-reload

echo "[3/8] Removing binaries and runtime files..."
rm -f /usr/local/bin/ssh-ws
rm -f /usr/local/bin/dnstt-server /usr/local/bin/dnstt-client
rm -f /usr/local/bin/ssh-ws.prev /usr/local/bin/ssh-ws.go /usr/local/bin/ssh-ws.wild
# Rescue guard installed by install.sh (restores sshd_config if ssh dies).
rm -f /usr/local/sbin/ssh-guard
# RuntimeDirectory drop-in for sshd: leaving it behind keeps /run/sshd managed
# by a file this project no longer owns.
rm -f /etc/systemd/system/ssh.service.d/10-run-sshd.conf 2>/dev/null
rmdir /etc/systemd/system/ssh.service.d 2>/dev/null || true
# Banner and the extra Port lines this script appended to sshd_config. Only
# the exact values below are removed; port 22 and everything else the
# provider set stays untouched. Config is validated before the restart, and
# the known-good copy is restored if the edit somehow breaks it.
if [[ -f /etc/ssh/sshd_config ]]; then
    cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.uninstall-bak 2>/dev/null
    sed -i '/^Banner[[:space:]]\+\/etc\/issue\.net[[:space:]]*$/d' /etc/ssh/sshd_config
    for _p in 3303 222 2269 777 444 555 999 1000; do
        sed -i "/^Port[[:space:]]\+${_p}[[:space:]]*$/d" /etc/ssh/sshd_config
    done
    # /etc/issue.net is only removed when it still holds our own text.
    if [[ -f /etc/issue.net ]] && grep -q "Nadia VPN SSH Only" /etc/issue.net; then
        rm -f /etc/issue.net
    fi
    mkdir -p /run/sshd 2>/dev/null
    if command -v sshd >/dev/null 2>&1 && ! sshd -t >/dev/null 2>&1; then
        echo "  sshd_config no longer validates; restoring it untouched."
        cp -f /etc/ssh/sshd_config.uninstall-bak /etc/ssh/sshd_config
    fi
    rm -f /etc/ssh/sshd_config.uninstall-bak
    systemctl daemon-reload
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
    echo "  sshd_config cleaned (Banner + extra ports), port 22 kept."
    # The installer also turned on root and password logins. Turning them off
    # here could lock out an admin who has no key, so it is left to them.
    if [[ -f /etc/ssh/sshd_config.d/00-ssh-only.conf ]]; then
        echo "  /etc/ssh/sshd_config.d/00-ssh-only.conf keeps password login on;"
        echo "  delete it (then: systemctl reload ssh) to go back to the image's setting."
    fi
    if [[ -f /etc/ssh/sshd_config.ssh-only.bak ]]; then
        echo "  Root/password login is still allowed. Your pre-install settings:"
        grep -E '^[[:space:]]*#?[[:space:]]*(PermitRootLogin|PasswordAuthentication)[[:space:]]' \
            /etc/ssh/sshd_config.ssh-only.bak | sed 's/^/      /'
        echo "  (full copy: /etc/ssh/sshd_config.ssh-only.bak)"
    fi
fi
rm -rf /etc/slowdns
rm -rf /etc/badvpn
rm -rf /etc/zivpn
rm -f /usr/local/bin/zivpn
# Xray (xray-setup): binary, geo files, config, logs and its system user.
rm -f /usr/local/bin/xray
rm -rf /usr/local/share/xray /usr/local/etc/xray /var/log/xray
rm -f /etc/logrotate.d/xray
getent passwd xray >/dev/null && userdel xray 2>/dev/null
# WireGuard (wg-setup): the interface and its nftables table (the unit's
# stop already removed them; this covers a unit that was not running).
ip link del wg-nadia 2>/dev/null
nft delete table inet nadia_wg 2>/dev/null
nft delete table inet nadia_ovpn 2>/dev/null
# NoobzVPN (noobz-setup): binary, config, its users list and system user.
rm -f /usr/local/bin/noobzvpns
rm -rf /etc/noobzvpns
getent passwd noobzvpns >/dev/null && userdel noobzvpns 2>/dev/null
getent group noobzvpns >/dev/null && groupdel noobzvpns 2>/dev/null
# Website API (api-setup): server, Swagger UI, token and allowed IPs.
rm -rf /usr/local/lib/nadia-api /usr/local/share/nadia-api /etc/nadia-api
getent passwd nadia-api >/dev/null && userdel nadia-api 2>/dev/null
rm -f /var/log/ssh-ws.log
rm -f /etc/rsyslog.d/00-ssh-only-secure.conf
systemctl restart rsyslog 2>/dev/null

echo "[4/8] Removing management scripts and libraries..."
rm -rf /usr/local/sbin/lib
for cmd in menu menu-ssh menu-system menu-backup menu-dropbear menu-host \
    add-ssh trial-ssh delete-ssh renew-ssh recovery-ssh cek-ssh config-ssh list-ssh limit-ip-ssh \
    add-bulk xp-ssh menu-slowdns clean menu-update menu-reinstall menu-udpcustom menu-banner menu-wildhttp menu-hardening diag backup restore fixlog change-domain change-dns change-timezone status set-telegram uninstall \
    cek-user cert-deploy expire-all net-guard zivpn-sync squid-rules \
    haproxy-cfg menu-xray xray-setup xray-sync xp-xray limit-ip-xray quota-xray \
    api-setup api-exec menu-api \
    menu-noobz noobz-setup noobz-sync xp-noobz udpgw-setup menu-wg wg-setup xp-wg sys-tune ovpn-net \
    ssh-guard ip-ban menu-ipban; do
    rm -f "/usr/local/sbin/$cmd"
done

echo "[5/8] Removing SSH system users created by the script..."
if [[ -f /etc/ssh-only/ssh.db ]] && command -v sqlite3 >/dev/null 2>&1; then
    mapfile -t _ssh_users < <(sqlite3 /etc/ssh-only/ssh.db \
        "SELECT username FROM accounts WHERE protocol='ssh';" 2>/dev/null | sort -u)
    for u in "${_ssh_users[@]}"; do
        [[ -z "$u" ]] && continue
        if id "$u" &>/dev/null; then
            pkill -KILL -u "$u" 2>/dev/null
            userdel --force "$u" >/dev/null 2>&1 && echo "  - removed user: $u"
        fi
    done
fi

echo "[6/8] Removing configs, database, and directories..."
# Read before /etc/ssh-only goes: was systemd-resolved in use before install?
_resolved_was=$(cat /etc/ssh-only/resolved-was-enabled 2>/dev/null)
rm -rf /etc/ssh-only
rm -f  /etc/nginx/nadia.conf
if [[ -f /etc/nginx/nginx.conf ]] && grep -q "nadia.conf" /etc/nginx/nginx.conf; then
    # Debian has no .rpmsave: put back the copy the installer saved, if it is
    # the packaged one, otherwise let dpkg write the stock file again.
    if [[ -f /etc/nginx/nginx.conf.orig ]] && ! grep -q "nadia.conf" /etc/nginx/nginx.conf.orig; then
        mv -f /etc/nginx/nginx.conf.orig /etc/nginx/nginx.conf
    else
        rm -f /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig
        apt-get install -y --reinstall -o Dpkg::Options::=--force-confmiss nginx-common >/dev/null 2>&1
    fi
fi
rm -f  /etc/haproxy/haproxy.cfg
rm -f  /etc/haproxy/haproxy.pem
# Only the host keys the installer generated: /etc/dropbear/initramfs belongs
# to dropbear-initramfs (remote unlock of an encrypted disk at boot).
rm -f /etc/dropbear/dropbear_{rsa,dss,ecdsa,ed25519}_host_key /etc/dropbear/localoptions.h
rmdir /etc/dropbear 2>/dev/null
# Only what the installer put under /etc/openvpn: the package's own files and
# any configs of the admin's stay.
rm -rf /etc/openvpn/easy-rsa
rm -f  /etc/openvpn/server/{ca.crt,dh.pem,server.crt,server.key,ta.key} \
       /etc/openvpn/server/server-tcp-1194.conf /etc/openvpn/server/server-udp-25000.conf \
       /etc/openvpn/server/openvpn-status-tcp.log /etc/openvpn/server/openvpn-status-udp.log
rm -f  /etc/pam.d/openvpn
rm -rf /var/www/html/nadia
# Settings the installer changed system-wide.
rm -f /etc/sysctl.d/99-ssh-only.conf /etc/sysctl.d/99-ssh-only-swap.conf
sysctl --system >/dev/null 2>&1
if [[ -f /etc/NetworkManager/conf.d/90-dns-none.conf ]]; then
    rm -f /etc/NetworkManager/conf.d/90-dns-none.conf
    systemctl restart NetworkManager >/dev/null 2>&1
fi
if [[ "$_resolved_was" == enabled ]] && systemctl cat systemd-resolved >/dev/null 2>&1; then
    systemctl enable --now systemd-resolved >/dev/null 2>&1
    if systemctl is-active --quiet systemd-resolved && [[ -e /run/systemd/resolve/stub-resolv.conf ]]; then
        ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
        echo "  systemd-resolved re-enabled (it was in use before the install)."
    fi
fi

echo "[7/8] Cleaning up crontab and profile..."
# Match only our commands: "/ backup/" also deleted the admin's own jobs.
for pat in xp-ssh limit-ip-ssh backup fixlog; do
    sed -i "\\#/usr/local/sbin/${pat}\\([[:space:]]\\|\$\\)#d" /etc/crontab 2>/dev/null
done
systemctl restart crond 2>/dev/null || true
# Put back the stock Debian login profile. Emptying the file would stop SSH
# logins from loading ~/.bashrc, and with it PATH and aliases.
if [[ -f /root/.profile ]] && grep -q "menu" /root/.profile; then
    cat >/root/.profile <<'PROFILE_EOF'
# ~/.profile: executed by Bourne-compatible login shells.

if [ "$BASH" ]; then
  if [ -f ~/.bashrc ]; then
    . ~/.bashrc
  fi
fi

mesg n 2> /dev/null || true
PROFILE_EOF
fi

if [[ -f /swapfile ]]; then
    read -rp "Remove /swapfile too? (y/N): " rmswap
    if [[ "$rmswap" =~ ^[Yy]$ ]]; then
        swapoff /swapfile 2>/dev/null
        sed -i '\#^/swapfile[[:space:]]#d' /etc/fstab 2>/dev/null
        rm -f /swapfile
        echo "  Swap removed."
    fi
fi

echo "[7b/8] Removing hardening files (fail2ban jail, squid auth)..."
# Only the files this project created; fail2ban itself and its other jails are
# left alone in case the host uses them for something else.
rm -f /etc/fail2ban/jail.d/nadia-sshd.conf 2>/dev/null
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet fail2ban 2>/dev/null; then
    systemctl restart fail2ban >/dev/null 2>&1
fi
rm -f /etc/squid/passwd 2>/dev/null
if [[ -f /etc/squid/conf.d/nadia.conf ]]; then
    # Squid was stopped and disabled in step 1: restarting it here started it
    # again, as a proxy nobody manages any more.
    rm -f /etc/squid/conf.d/nadia.conf
fi

echo "[8/8] Cleaning up leftover firewall rules from older versions..."
# Older versions installed an nftables filter/NAT. Remove only those tables;
# the rest of the system firewall is left alone. Nothing is re-applied.
nft delete table inet ssh_only 2>/dev/null
nft delete table ip ssh_only_nat 2>/dev/null
rm -f /etc/nftables.d/ssh-only-filter.nft /etc/nftables.d/ssh-only-nat.nft 2>/dev/null
# net-guard's own table and service.
systemctl disable --now net-guard.service 2>/dev/null
nft delete table inet ssh_only_guard 2>/dev/null
rm -f /etc/systemd/system/net-guard.service /etc/systemd/system/nftables.service.d/ssh-only-net-guard.conf
rmdir /etc/systemd/system/nftables.service.d 2>/dev/null
systemctl daemon-reload 2>/dev/null
# nftables.service is NOT stopped: its ExecStop flushes the whole ruleset,
# fail2ban's and the provider's rules included.
rm -f /etc/letsencrypt/renewal-hooks/{deploy,pre,post}/ssh-only.sh 2>/dev/null
echo "  done (firewall left as your provider set it)."

echo ""
echo -e "\e[0;42;30m              UNINSTALLATION COMPLETE                       \e[0m"
echo ""

INSTALLED_CMD="/usr/local/sbin/uninstall"
[[ -f "$INSTALLED_CMD" ]] && rm -f "$INSTALLED_CMD" 2>/dev/null
# Not a file of a git checkout (./uninstall.sh run from the repo): deleting
# it there left the checkout dirty, and menu-update refuses a dirty one.
self=$(readlink -f -- "$0" 2>/dev/null)
if [[ -n "$self" && -f "$self" ]] && ! git -C "$(dirname "$self")" rev-parse --git-dir >/dev/null 2>&1; then
  rm -f -- "$self" 2>/dev/null
fi
exit 0