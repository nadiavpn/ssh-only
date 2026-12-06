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

    command -v certbot >/dev/null 2>&1 || apt-get install -y certbot >/dev/null 2>&1
    /usr/local/sbin/cert-deploy --hooks >/dev/null 2>&1
    local webroot=/var/www/html/nadia rc=1 c
    local -a common=(--preferred-challenges http -d "$domain" --agree-tos
                     --email "admin@${domain}" --non-interactive --keep-until-expiring)

    # HAProxy sends /.well-known/acme-challenge/ on port 80 to nginx, which
    # serves it from the webroot: nothing has to stop, now or at renewal.
    if systemctl is-active --quiet haproxy && systemctl is-active --quiet nginx &&
       grep -qs 'is_acme req.payload(0,0)' /etc/haproxy/haproxy.cfg; then
        info "Requesting a certificate for ${domain} (customers stay connected)..."
        mkdir -p "${webroot}/.well-known/acme-challenge"
        certbot certonly --webroot -w "$webroot" "${common[@]}" \
            >>/var/log/ssh-only-certbot.log 2>&1 && rc=0
    fi

    # Fallback: certbot answers the challenge itself, which needs port 80.
    if (( rc != 0 )); then
        warn "The webroot check did not pass. Trying standalone instead:"
        warn "ports 80/443 stop for a few seconds; connected customers reconnect."
        read -rp " Continue? (y/N): " c
        [[ "$c" =~ ^[Yy]$ ]] || { info "Cancelled."; sleep 1; menu; exit 0; }
        local was_active=0
        systemctl is-active --quiet haproxy && was_active=1
        if (( was_active )); then
            # Bring HAProxy back in 3 minutes even if this session dies.
            systemd-run --quiet --unit=ssh-only-haproxy-guard --on-active=180 \
                /bin/systemctl start haproxy >/dev/null 2>&1
            systemctl stop haproxy
        fi
        rc=0
        certbot certonly --standalone "${common[@]}" \
            >>/var/log/ssh-only-certbot.log 2>&1 || rc=$?
        if (( was_active )); then
            systemctl start haproxy
            systemctl stop ssh-only-haproxy-guard.timer >/dev/null 2>&1
            systemctl is-active --quiet haproxy ||
                err "HAProxy did not come back: systemctl status haproxy --no-pager -l"
        fi
    fi

    if (( rc == 0 )); then
        /usr/local/sbin/cert-deploy
        # Issued --standalone: renewals use the webroot once it is proven to
        # work, so they do not stop HAProxy (no-op for a webroot certificate).
        /usr/local/sbin/cert-deploy --to-webroot
    else
        err "certbot could not issue a certificate. The current one is still in use."
        tail -n 6 /var/log/ssh-only-certbot.log 2>/dev/null | sed 's/^/    /'
        info "Check that ${domain} points to this server and that port 80 is reachable."
    fi
    ui_back
    menu
}

# Point nginx's server_name and the OpenVPN downloads at the new name:
# host_apply OLD NEW. HAProxy routes by payload, not by name, so it needs no
# change. If nginx rejects the result its config is put back, nothing is
# reloaded, and the domain file is not written.
host_apply() {
    local old="$1" new="$2" ng=/etc/nginx/nadia.conf f
    if [[ -f "$ng" ]]; then
        cp -f "$ng" "${ng}.bak-host"
        sed -i -E "s|^([[:space:]]*server_name)[[:space:]].*;|\1 ${new} www.${new};|" "$ng"
        if ! nginx -t >/dev/null 2>&1; then
            mv -f "${ng}.bak-host" "$ng"; warn "nginx rejected the change."; return 1
        fi
        rm -f "${ng}.bak-host"
        systemctl reload nginx 2>/dev/null
    fi
    echo "$new" > "${AS_DOMAIN_FILE}"

    # The .ovpn profiles customers download name the server in "remote".
    # Only the old domain, matched whole, is replaced (both are checked by
    # valid_domain, so they hold no sed metacharacters except dots).
    if valid_domain "$old"; then
        for f in /var/www/html/nadia/openvpn/tcp.ovpn /var/www/html/nadia/openvpn/udp.ovpn; do
            [[ -f "$f" ]] || continue
            sed -i -E "s|^remote[[:space:]]+${old//./\\.}([[:space:]]+[0-9]+)[[:space:]]*$|remote ${new}\1|" "$f"
            grep -qE "^remote[[:space:]]+${new//./\\.}[[:space:]]" "$f" \
                || warn "$(basename "$f"): its remote line is not ${old}; update it by hand."
        done
    else
        warn "Old domain unknown: check the remote line in /var/www/html/nadia/openvpn/*.ovpn."
    fi
    return 0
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
    local old; old=$(cat "${AS_DOMAIN_FILE}" 2>/dev/null)
    if [[ "$host" == "$old" ]]; then
        info "${host} is already the domain."
    elif ! host_apply "$old" "$host"; then
        err "Domain not changed; nginx keeps ${old:-its current name}."
        read -n 1 -s -r -p " Press any key to return..."
        menu; exit 0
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
        0|x|X) menu ; exit 0 ;;
        *) clear ; menu1 ;;
    esac
}

menu1
