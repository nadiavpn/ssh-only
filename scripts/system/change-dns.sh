#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: DNS changer (Debian 13 / systemd-resolved)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
G='\033[0;32m'
: "${NC:=}"

# DNS_ADDRS from what was typed: one or two IPv4/IPv6 addresses (space or
# comma between). A name or a typo written to resolv.conf left the server
# without DNS: customers' browsing through Dropbear and OpenSSH, Telegram,
# certbot and apt all failed, and "permanent" then locked the file.
dns_parse() {
    local a n=0
    DNS_ADDRS=()
    for a in ${1//,/ }; do
        if [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            ip -4 route get "$a" >/dev/null 2>&1 || return 1
        elif [[ "$a" =~ ^[0-9A-Fa-f:]+$ && "$a" == *:* ]]; then
            ip -6 route get "$a" >/dev/null 2>&1 || return 1
        else
            return 1
        fi
        DNS_ADDRS+=("$a"); n=$((n + 1))
    done
    (( n >= 1 && n <= 2 ))
}

# Asks a test question to each server; true when one answers.
dns_answers() {
    local a
    command -v dig >/dev/null 2>&1 || return 0
    for a in "${DNS_ADDRS[@]}"; do
        [[ -n "$(dig +short +time=3 +tries=1 @"$a" google.com A 2>/dev/null | head -1)" ]] && return 0
    done
    return 1
}

# dns_apply lock|nolock
dns_apply() {
    local mode="$1" input a c
    read -rp "Insert DNS (e.g. 1.1.1.1 8.8.8.8): " input || return 1
    if ! dns_parse "$input"; then
        echo "Enter one or two IP addresses (IPv4 or IPv6), not a name."; sleep 2; return 1
    fi
    if ! dns_answers; then
        echo "No answer from ${DNS_ADDRS[*]}: with it, this server cannot resolve names."
        read -rp "Use it anyway? [y/N]: " c || return 1
        [[ "$c" =~ ^[Yy]$ ]] || return 1
    fi
    chattr -i /etc/resolv.conf 2>/dev/null
    { for a in "${DNS_ADDRS[@]}"; do echo "nameserver $a"; done; } >/etc/resolv.conf
    [[ "$mode" == lock ]] && chattr +i /etc/resolv.conf 2>/dev/null
    echo "${DNS_ADDRS[*]}" >/root/.dns
    if [[ "$mode" == lock ]]; then
        echo -e "${G}DNS ${DNS_ADDRS[*]} applied (locked against changes).${NC}"
    else
        echo -e "${G}DNS ${DNS_ADDRS[*]} applied.${NC}"
    fi
    sleep 1
}

mdns() {
    while true; do
        clear
        echo -e "\e[36m╒════════════════════════════════════════════╕\033[0m"
        echo -e " \E[0;41;36m                 DNS CHANGER                \E[0m"
        echo -e "\e[36m╘════════════════════════════════════════════╛\033[0m"
        if [[ -f /root/.dns ]]; then
            echo -e "   Active DNS : \033[1;37m$(cat /root/.dns)\033[0m"
        fi
        echo -e "
 [1]  Set DNS (other tools may change it later)
 [2]  Set DNS and lock it (chattr +i)
 [3]  Reset DNS to Default (8.8.8.8, 1.1.1.1)
 [4]  Back"
        echo ""
        # No input (stdin closed): leave instead of looping.
        read -rp "Select [1-4] : " dns || { clear; menu-system; return; }
        case $dns in
        1) dns_apply nolock ;;
        2) dns_apply lock ;;
        3)
            read -rp "Reset to default DNS? [Y/N]: " -e ans
            if [[ "$ans" =~ ^[Yy]$ ]]; then
                chattr -i /etc/resolv.conf 2>/dev/null
                rm -f /root/.dns
                printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' >/etc/resolv.conf
                echo -e "[ ${G}INFO${NC} ] Reset to default DNS (8.8.8.8, 1.1.1.1)"
            fi
            sleep 1
            ;;
        4) clear; menu-system; return ;;
        esac
    done
}

mdns
