#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Domain & SSL Certificate Manager
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }

green='\033[0;92m'
red='\033[0;91m'
yellow='\033[0;93m'

function install_acme() {
    if [ ! -f ~/.acme.sh/acme.sh ]; then
        echo -e "[ ${yellow}INFO${NC} ] acme.sh not found, installing..."
        curl https://get.acme.sh | sh
        export PATH=~/.acme.sh:$PATH
    fi

    random_prefix=$(tr -dc 'a-z' </dev/urandom | head -c5)
    random_number=$(shuf -i 1000-9999 -n 1)
    acme_email="${random_prefix}${random_number}@nadia.biz.id"

    if [ ! -f ~/.acme.sh/account.conf ]; then
        echo -e "[ ${green}INFO${NC} ] Registering new account with email: $acme_email"
        ~/.acme.sh/acme.sh --register-account -m "$acme_email" --agree-tos > /dev/null 2>&1
    else
        echo -e "[ ${green}INFO${NC} ] ACME account already exists. Using existing."
    fi
}

cert() {
    clear
    install_acme

    echo -e "[ ${green}INFO${NC} ] Start "
    sleep 0.5
    systemctl stop nginx haproxy

    domain=$(cat "${AS_DOMAIN_FILE}")
    rm -f "${AS_ETC}/xray.crt" "${AS_ETC}/xray.key"

    sleep 1
    echo -e "[ ${red}WARNING${NC} ] Stopping Nginx and HAProxy for SSL renewal... "
    sleep 1

    clear
    echo -e "[ ${green}INFO${NC} ] Starting cert renewal... "
    sleep 2
    clear

    ~/.acme.sh/acme.sh --set-default-ca --server letsencrypt
    ~/.acme.sh/acme.sh --issue -d "$domain" --standalone -k ec-256
    ~/.acme.sh/acme.sh --installcert -d "$domain" \
        --fullchainpath "${AS_ETC}/xray.crt" \
        --keypath "${AS_ETC}/xray.key" \
        --ecc

    cat "${AS_ETC}/xray.crt" "${AS_ETC}/xray.key" | tee /etc/haproxy/haproxy.pem > /dev/null
    chmod 600 "${AS_ETC}/xray.key" /etc/haproxy/haproxy.pem 2>/dev/null

    sleep 2
    clear
    echo -e "[ ${green}INFO${NC} ] Renew cert done... "
    sleep 2
    clear
    echo -e "[ ${green}INFO${NC} ] Restarting services... "
    sleep 2

    systemctl restart nginx haproxy
    sleep 0.5
    clear
    echo -e "[ ${green}INFO${NC} ] All finished... "
    echo ""
    read -n 1 -s -r -p "Press any key to back to menu"
    menu
}

addhost() {
    clear
    ui_header "CHANGE DOMAIN / HOST"
    echo -e " Current domain:"
    echo -e " ${green}$(cat "${AS_DOMAIN_FILE}" 2>/dev/null || echo "Not set")${NC}"
    echo ""
    read -rp " New Domain/Host: " -e host
    echo ""
    if [ -z "$host" ]; then
        warn "No change made."
        ui_rule
        read -n 1 -s -r -p " Press any key to return..."
        menu
    else
        cat "${AS_DOMAIN_FILE}" > "${AS_DOMAIN_FILE}.bak" 2>/dev/null
        echo "$host" > "${AS_DOMAIN_FILE}"
        old=$(cat "${AS_DOMAIN_FILE}.bak" 2>/dev/null)
        [[ -n "$old" ]] && sed -i "s|server_name ${old};|server_name ${host};|" /etc/nginx/nadia.conf 2>/dev/null
        rm -f "${AS_DOMAIN_FILE}.bak"
        ui_rule
        read -n 1 -s -r -p " Press any key to renew cert..."
        cert
    fi
}

menu1() {
    clear
    ui_header "DOMAIN & CERTIFICATE"
    ui_opt 1 "Change Hostname / Domain / Subdomain"
    ui_opt 2 "Renew Certificate (current domain)"
    ui_rule
    ui_opt 0 "Back to Menu"
    ui_foot
    read -rp " Select option : " ope
    # No input (stdin closed): leave instead of looping in place.
    if [[ -z "${opt:-}" && ! -t 0 ]]; then clear ; menu ; exit 0; fi
    case $ope in
        1) addhost ;;
        2) cert ;;
        0|x|X) menu ;;
        *) clear ; menu1 ;;
    esac
}

menu1
