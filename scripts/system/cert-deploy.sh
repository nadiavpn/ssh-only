#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Install this domain's Let's Encrypt certificate into
#              /etc/ssh-only and HAProxy, then reload HAProxy
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Run by the installer, by the certificate menu, and by certbot after every
# renewal (/etc/letsencrypt/renewal-hooks/deploy/ssh-only.sh). The running
# files are only replaced once the new certificate has been checked, and
# HAProxy is reloaded, not restarted, so connected customers stay connected.
# ========================================================
. /usr/local/sbin/lib/common.sh
require_root

# --hooks: make certbot's scheduled renewals work on this stack.
#  - deploy: copy every renewed certificate into HAProxy (without this the
#    copies in haproxy.pem were never refreshed and expired at day 90);
#  - pre/post: a certificate issued with --webroot (the default now: HAProxy
#    sends port 80's /.well-known/acme-challenge/ to nginx) renews without
#    stopping anything. One issued --standalone renews the same way, which
#    needs port 80: HAProxy is stopped for those renewals only.
if [[ "${1:-}" == "--hooks" ]]; then
  h=/etc/letsencrypt/renewal-hooks
  mkdir -p "$h/deploy" "$h/pre" "$h/post"
  cat >"$h/deploy/ssh-only.sh" <<'EOF'
#!/bin/sh
# Nadia VPN SSH Only: install the renewed certificate into HAProxy.
exec /usr/local/sbin/cert-deploy
EOF
  cat >"$h/pre/ssh-only.sh" <<'EOF'
#!/bin/sh
# Nadia VPN SSH Only: a standalone renewal needs port 80, which HAProxy holds.
d=$(cat /etc/ssh-only/domain 2>/dev/null)
if grep -qs '^authenticator = standalone' "/etc/letsencrypt/renewal/${d}.conf"; then
  systemctl stop haproxy
fi
exit 0
EOF
  cat >"$h/post/ssh-only.sh" <<'EOF'
#!/bin/sh
# Nadia VPN SSH Only: bring HAProxy back if the pre hook stopped it.
systemctl is-enabled --quiet haproxy && systemctl start haproxy
exit 0
EOF
  chmod 755 "$h/deploy/ssh-only.sh" "$h/pre/ssh-only.sh" "$h/post/ssh-only.sh"
  exit 0
fi

domain=$(cat "$AS_DOMAIN_FILE" 2>/dev/null)
[[ -n "$domain" ]] || { err "No domain set in ${AS_DOMAIN_FILE}."; exit 1; }
live="/etc/letsencrypt/live/${domain}"

# certbot names the renewed lineage; another certificate on this host is not ours.
if [[ -n "${RENEWED_LINEAGE:-}" && "$RENEWED_LINEAGE" != "$live" ]]; then exit 0; fi

crt="${live}/fullchain.pem"
key="${live}/privkey.pem"
if [[ ! -s "$crt" || ! -s "$key" ]]; then
  err "No Let's Encrypt certificate for ${domain}; nothing changed."; exit 1
fi
if ! openssl x509 -noout -checkend 0 -in "$crt" >/dev/null 2>&1; then
  err "The certificate for ${domain} is unreadable or expired; nothing changed."; exit 1
fi
# The key must belong to the certificate, or HAProxy refuses to start.
if [[ "$(openssl x509 -noout -pubkey -in "$crt" 2>/dev/null | openssl sha256)" != \
      "$(openssl pkey -pubout -in "$key" 2>/dev/null | openssl sha256)" ]]; then
  err "Certificate and key for ${domain} do not match; nothing changed."; exit 1
fi

umask 077
mkdir -p "$AS_ETC" /etc/haproxy
install -m 0644 "$crt" "${AS_ETC}/xray.crt"
install -m 0600 "$key" "${AS_ETC}/xray.key"

pem=/etc/haproxy/haproxy.pem
tmp=$(mktemp /etc/haproxy/.haproxy.pem.XXXXXX) || exit 1
cat "$crt" "$key" >"$tmp"
[[ -f "$pem" ]] && cp -fp "$pem" "${pem}.prev"
mv -f "$tmp" "$pem"

if [[ -f /etc/haproxy/haproxy.cfg ]] && ! haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1; then
  err "HAProxy rejected the new certificate; the previous one was put back."
  [[ -f "${pem}.prev" ]] && mv -f "${pem}.prev" "$pem"
  exit 1
fi
rm -f "${pem}.prev"

if systemctl is-active --quiet haproxy; then
  systemctl reload haproxy && ok "Certificate for ${domain} installed; HAProxy reloaded."
else
  ok "Certificate for ${domain} installed (HAProxy is not running)."
fi
# NoobzVPN serves TLS itself (its SSL port) and reads the certificate when
# it starts: it is restarted, which reconnects its users only.
[[ -x /usr/local/sbin/noobz-setup ]] && /usr/local/sbin/noobz-setup cert
exit 0
