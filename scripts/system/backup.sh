#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Encrypted backup (SQLite DB + config), kept on this server
#              and sent to Telegram
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/common.sh

require_root

# Every run keeps its archive here (the newest $KEEP), whether or not
# Telegram is configured: before, a server without Telegram had no backup at
# all while the hourly timer still reported success.
BACKUP_DIR="/root/ssh-only-backups"
KEEP=48

domain=$(get_domain)
ts=$(date +"%d-%m-%Y")
tm=$(date +"%H-%M-%S")
code=$(openssl rand -hex 4)
zip_file="${BACKUP_DIR}/backup-${ts}-${tm}-${code}.zip"

umask 077
pass_file="${AS_ETC}/backup.pass"
if [[ -s "$pass_file" ]]; then
  PASSWORD=$(cat "$pass_file")
else
  PASSWORD=$(openssl rand -base64 18)
  printf '%s' "$PASSWORD" > "$pass_file"; chmod 600 "$pass_file"
fi

command -v zip >/dev/null 2>&1 || apt-get install -y zip >/dev/null 2>&1
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
work=$(mktemp -d /root/.backup_work.XXXXXX) || { err "Cannot create a work directory."; exit 1; }
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/etc"

info "Preparing backup..."
# .backup takes a consistent copy of the live database, WAL included; a cp
# of the file could catch it in the middle of a write.
if ! sqlite3 -cmd ".timeout 8000" "$AS_DB" ".backup '${work}/etc/ssh.db'" 2>/dev/null; then
  err "Could not copy the account database."; exit 1
fi
cp -f "$AS_DOMAIN_FILE" "$work/etc/" 2>/dev/null
cp -f "$AS_BOTKEY" "$AS_CHATID" "$work/etc/" 2>/dev/null
# REALITY keys: every REALITY client depends on them, so a restore on a new
# server must bring the same ones back.
if [[ -s "${AS_ETC}/xray/reality.conf" ]]; then
  mkdir -p "$work/etc/xray"; cp -f "${AS_ETC}/xray/reality.conf" "$work/etc/xray/"
fi
# Website API token and allowed IPs: the website keeps working after a
# restore on a new server.
# WireGuard's server key and port: every client config depends on them.
if [[ -s "${AS_ETC}/wg/server.key" ]]; then
  mkdir -p "$work/etc/wg"; cp -f "${AS_ETC}/wg/server.key" "$work/etc/wg/"
  cp -f "${AS_ETC}/wg.conf" "$work/etc/" 2>/dev/null
fi
if [[ -s /etc/nadia-api/token ]]; then
  mkdir -p "$work/etc/nadia-api"; cp -f /etc/nadia-api/token /etc/nadia-api/allow "$work/etc/nadia-api/" 2>/dev/null
fi
# SlowDNS key pair: every SlowDNS client is set up with its public key.
if [[ -s /etc/slowdns/server.key && -s /etc/slowdns/server.pub ]]; then
  mkdir -p "$work/etc/slowdns"; cp -f /etc/slowdns/server.key /etc/slowdns/server.pub "$work/etc/slowdns/"
fi
# OpenVPN's CA, server key and tls-auth key: every .ovpn given out embeds
# ca.crt and ta.key, so a new server needs the same ones.
if [[ -s /etc/openvpn/server/ca.crt && -s /etc/openvpn/server/ta.key ]]; then
  mkdir -p "$work/etc/openvpn"
  cp -f /etc/openvpn/server/{ca.crt,server.crt,server.key,ta.key,dh.pem} "$work/etc/openvpn/" 2>/dev/null
fi
# ZiVPN's manual passwords (the SSH accounts' come from the database).
[[ -s "${AS_ETC}/zivpn-extra" ]] && cp -f "${AS_ETC}/zivpn-extra" "$work/etc/"
# Anti-abuse settings and whitelist, Onering bug host, torrent block flag.
for f in ip-ban.conf ip-ban.allow ip-ban.names xray-onering-bug xray-block-torrent; do
  [[ -f "${AS_ETC}/${f}" ]] && cp -f "${AS_ETC}/${f}" "$work/etc/"
done
# /etc/passwd, shadow and group are deliberately left out: they carried
# root's password hash to Telegram every hour, and restoring them broke
# system users. restore rebuilds customer accounts from the database.

# zip cannot read the password from stdin or a file (-e asks on the
# terminal), so -P shows it on zip's command line while the archive is made.
if ! ( cd "$work" && zip -rqP "$PASSWORD" "$zip_file" . ) || [[ ! -s "$zip_file" ]]; then
  rm -f "$zip_file"; err "Failed to create backup archive."; exit 1
fi
chmod 600 "$zip_file"
find "$BACKUP_DIR" -maxdepth 1 -type f -name 'backup-*.zip' -printf '%T@ %p\n' \
  | sort -rn | tail -n +$(( KEEP + 1 )) | cut -d' ' -f2- | xargs -r -d '\n' rm -f --
ok "Backup saved: ${zip_file}"

botToken=$(cat "$AS_BOTKEY" 2>/dev/null)
chatId=$(cat "$AS_CHATID" 2>/dev/null)
if [[ -z "$botToken" || -z "$chatId" ]]; then
  # Not an error: the hourly timer runs whether or not Telegram is set up.
  info "Telegram not configured (System -> Telegram Setup); backup kept on this server only."
  exit 0
fi

ipsaya=$(curl -s --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]')
caption="[OK] Backup Nadia VPN SSH Only
File   : $(basename "$zip_file")
Domain : ${domain}
IP     : ${ipsaya}
Date   : ${ts} ${tm}
Code   : ${code}
Pass   : ${PASSWORD}"

info "Sending backup to Telegram..."
# Token and caption (which holds the password) go to curl on stdin, not on
# its command line, where any local process could read them.
resp=$( {
  printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${botToken}/sendDocument")"
  printf 'form-string = %s\n' "$(curl_cfg_quote "chat_id=${chatId}")"
  printf 'form-string = %s\n' "$(curl_cfg_quote "caption=${caption}")"
} | curl -s --max-time 120 --config - -F "document=@${zip_file}" 2>/dev/null )

if [[ "$resp" == *'"ok":true'* ]]; then
  ok "Backup sent to Telegram."
else
  # Fail the run so the timer shows it; the archive above is kept.
  err "Telegram send failed; the backup is kept in ${BACKUP_DIR}."
  exit 1
fi
ok "Backup complete."
