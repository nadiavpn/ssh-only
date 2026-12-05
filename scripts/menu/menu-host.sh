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

# Let's Encrypt validates HTTP-01 on port 80 only, and on this stack port 80
# always reaches the WS engine (HAProxy's ACME rule does not take effect; see
# README "Issuing a certificate"). So certbot runs standalone while HAProxy
# is stopped for a few seconds. What changed: the current certificate is no
# longer deleted first, HAProxy always comes back, and the new certificate is
# installed only after it has been issued and checked (cert-deploy). The old
# flow piped get.acme.sh into sh, and any failed issuance left an empty
# haproxy.pem and every TLS/WS port down.
cert() {
    clear
    ui_header "RENEW CERTIFICATE"
    local domain; domain=$(cat "${AS_DOMAIN_FILE}" 2>/dev/null)
    if ! valid_domain "$domain"; then
        err "No valid domain is set; change it first (option 1)."
        ui_back; menu; exit 0
    fi
    warn "Ports 80/443 stop for a few seconds; connected customers reconnect."
    read -rp " Continue? (y/N): " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Cancelled."; sleep 1; menu; exit 0; }

    command -v certbot >/dev/null 2>&1 || apt-get install -y certbot >/dev/null 2>&1
    /usr/local/sbin/cert-deploy --hooks >/dev/null 2>&1

    info "Requesting a certificate for ${domain}..."
    local was_active=0 rc=0
    systemctl is-active --quiet haproxy && was_active=1
    (( was_active )) && systemctl stop haproxy
    certbot certonly --standalone --preferred-challenges http -d "$domain" \
        --agree-tos --email "admin@${domain}" --non-interactive \
        --keep-until-expiring >>/var/log/ssh-only-certbot.log 2>&1 || rc=$?
    (( was_active )) && systemctl start haproxy

    if (( rc == 0 )); then
        /usr/local/sbin/cert-deploy
    else
        err "certbot could not issue a certificate. The current one is still in use."
        tail -n 6 /var/log/ssh-only-certbot.log 2>/dev/null | sed 's/^/    /'
        info "Check that ${domain} points to this server and that port 80 is reachable."
    fi
    if (( was_active )) && ! systemctl is-active --quiet haproxy; then
        err "HAProxy did not come back: systemctl status haproxy --no-pager -l"
    fi
    ui_back
    menu
}

addhost() {
    clear
    ui_header "CHANGE DOMAIN / HOST"
    echo -e " Current domain:"
    echo -e " ${green}$(cat "${AS_DOMAIN_FILE}" 2>/dev/null || echo "Not set")${NC}"
    echo ""
    read -rp " New Domain/Host: " -e host
    host="${host// /}"; host="${host,,}"
    echo ""
    if [ -z "$host" ]; then
        warn "No change made."
        ui_rule
        read -n 1 -s -r -p " Press any key to return..."
        menu; exit 0
    fi
    # Checked before it reaches sed, nginx and HAProxy: a URL or a stray
    # character broke certificate issuance and could inject config.
    if ! valid_domain "$host"; then
        err "Not a domain name: ${host} (example: vpn.example.com)."
        read -n 1 -s -r -p " Press any key to return..."
        menu; exit 0
    fi
    echo "$host" > "${AS_DOMAIN_FILE}"

    # Point nginx and HAProxy's SNI rule at the new name, keeping the old
    # files if the result does not validate.
    if [[ -f /etc/nginx/nadia.conf ]]; then
        cp -f /etc/nginx/nadia.conf /etc/nginx/nadia.conf.bak-host
        sed -i -E "s|^([[:space:]]*server_name)[[:space:]].*;|\1 ${host} www.${host};|" /etc/nginx/nadia.conf
        if nginx -t >/dev/null 2>&1; then systemctl reload nginx 2>/dev/null
        else mv -f /etc/nginx/nadia.conf.bak-host /etc/nginx/nadia.conf; warn "nginx rejected the change; kept the old server_name."; fi
        rm -f /etc/nginx/nadia.conf.bak-host
    fi
    if [[ -f /etc/haproxy/haproxy.cfg ]]; then
        cp -f /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.bak-host
        sed -i -E "s|^([[:space:]]*acl sni_our_host[[:space:]]+req_ssl_sni -i).*|\1 ${host} www.${host}|" /etc/haproxy/haproxy.cfg
        if haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1; then systemctl reload haproxy 2>/dev/null
        else mv -f /etc/haproxy/haproxy.cfg.bak-host /etc/haproxy/haproxy.cfg; warn "HAProxy rejected the change; kept the old SNI rule."; fi
        rm -f /etc/haproxy/haproxy.cfg.bak-host
    fi
    ok "Domain set to ${host}."
    ui_rule
    read -n 1 -s -r -p " Press any key to request a certificate..."
    cert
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
    if [[ -z "${ope:-}" && ! -t 0 ]]; then clear ; menu ; exit 0; fi
    case $ope in
        1) addhost ;;
        2) cert ;;
        0|x|X) menu ;;
        *) clear ; menu1 ;;
    esac
}

menu1
