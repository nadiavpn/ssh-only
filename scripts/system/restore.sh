#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Restore backup (SQLite DB + config), then recreate SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# An archive from another server (migration) is trusted only as far as it is
# checked here: its database reaches chpasswd, useradd and bash arithmetic
# that run as root, so anything that is not plain data is refused.
# ========================================================
. /usr/local/sbin/lib/xray.sh
. /usr/local/sbin/lib/noobz.sh
. /usr/local/sbin/lib/wg.sh

require_root

clear
line
echo -e "${WHITE}  RESTORE BACKUP${NC}"
line

# Archives kept by backup (/root/ssh-only-backups) or copied to /root by
# hand, newest first.
mapfile -t found < <(find /root/ssh-only-backups /root -maxdepth 1 -type f -name 'backup-*.zip' \
                       -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -10 | cut -d' ' -f2-)
if (( ${#found[@]} > 0 )); then
  for i in "${!found[@]}"; do printf " %2d) %s\n" "$(( i + 1 ))" "${found[$i]}"; done
  echo "  p) another file"
  read -rp "Select backup [1]: " sel
  sel=${sel:-1}
  if [[ "$sel" =~ ^[pP]$ ]]; then
    read -rp "Path to backup .zip: " backup_file
  elif [[ "$sel" =~ ^[0-9]{1,2}$ ]] && (( 10#$sel >= 1 && 10#$sel <= ${#found[@]} )); then
    backup_file="${found[$(( 10#$sel - 1 ))]}"
  else
    err "Invalid choice."; exit 1
  fi
else
  read -rp "Path to backup .zip: " backup_file
fi
[[ -f "$backup_file" ]] || { err "Backup file not found."; exit 1; }

# The stored password only opens backups made on this server. A backup from
# another server (migration) has that server's password, so ask for it.
# (unzip takes the password only as -P or from the terminal prompt.)
PASSWORD=$(cat "${AS_ETC}/backup.pass" 2>/dev/null)
if [[ -z "$PASSWORD" ]] || ! unzip -t -P "$PASSWORD" "$backup_file" &>/dev/null; then
  read -rsp "Backup password (shown in the Telegram caption): " PASSWORD; echo
  [[ -z "$PASSWORD" ]] && { err "Password cannot be empty."; exit 1; }
  if ! unzip -t -P "$PASSWORD" "$backup_file" &>/dev/null; then
    err "Invalid archive or wrong password."; exit 1
  fi
fi

# Nothing is extracted from an archive with absolute paths, ".." or links.
entries=$(unzip -Z1 "$backup_file" 2>/dev/null) || { err "Cannot list the archive."; exit 1; }
if grep -qE '(^/|(^|/)\.\.(/|$))' <<<"$entries"; then
  err "The archive has paths outside its own folder; refused."; exit 1
fi
if unzip -Z "$backup_file" 2>/dev/null | grep -q '^l'; then
  err "The archive contains symbolic links; refused."; exit 1
fi

warn "This replaces the account database and Telegram settings with the backup's."
read -rp "Continue? (y/N): " c
[[ "$c" =~ ^[Yy]$ ]] || { info "Restore cancelled."; exit 0; }

umask 077
work=$(mktemp -d /root/.restore_work.XXXXXX) || { err "Cannot create a work directory."; exit 1; }
trap 'rm -rf "$work"' EXIT
if ! unzip -o -P "$PASSWORD" "$backup_file" -d "$work" >/dev/null 2>&1; then
  err "Extraction failed; nothing changed."; exit 1
fi
if [[ -n "$(find "$work" -type l -print -quit)" ]]; then
  err "The archive contains symbolic links; nothing changed."; exit 1
fi

# Every account row must be plain data: integers where bash does arithmetic,
# names useradd accepts, passwords without control characters (a newline in
# one would give chpasswd a second "user:password" line, root's included).
check_db() {
  local f="$1" ctl="" n bad
  [[ "$(sqlite3 -readonly "$f" "PRAGMA quick_check;" 2>/dev/null)" == "ok" ]] \
    || { err "The backup database is damaged."; return 1; }
  for n in {1..31} 127; do ctl+=" OR instr(secret, char(${n})) > 0"; done
  # Xray secrets reach JSON and share links: UUIDs for VMess/VLESS, the SSH
  # password character set for Trojan/Shadowsocks/NoobzVPN.
  bad=$(sqlite3 -readonly "$f" "SELECT COUNT(*) FROM accounts WHERE
          protocol NOT IN (${AS_PROTOCOLS_SQL})
          OR (protocol IN ('vmess','vless')
              AND (length(secret) != 36 OR secret GLOB '*[^0-9a-f-]*'))
          OR (protocol IN ('trojan','shadowsocks','noobzvpn')
              AND (length(secret) NOT BETWEEN 6 AND 64 OR secret GLOB '*[^A-Za-z0-9._-]*'))
          OR (protocol = 'wireguard' AND status != 'deleted'
              AND (length(secret) != 44 OR secret GLOB '*[^A-Za-z0-9+/=]*'))
          OR status NOT IN ('active','suspended','expired','deleted')
          OR typeof(expired_at) != 'integer' OR expired_at < 0
          OR typeof(limit_ip) != 'integer' OR limit_ip < 0
          OR typeof(username) != 'text' OR length(username) NOT BETWEEN 3 AND 32
          OR username GLOB '*[^A-Za-z0-9_]*'
          OR typeof(secret) != 'text' OR length(secret) = 0 OR length(secret) > 128
          ${ctl};" 2>/dev/null)
  if [[ "$bad" != "0" ]]; then
    err "The backup database has ${bad:-unreadable} invalid account row(s); nothing changed."
    return 1
  fi
}
db_new="$work/etc/ssh.db"
if [[ -f "$db_new" ]] && ! check_db "$db_new"; then exit 1; fi

# Recreate the active accounts. Only customer-style users are touched: an
# existing local user with that name but another shell, or outside the
# normal uid range (nobody is 65534), is left alone.
recreate_accounts() {
  local nologin u p e shadow uid shell n=0
  nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
  while IFS=$'\x1f' read -r u p e; do
    [[ -z "$u" ]] && continue
    valid_username "$u" || { warn "Skipping invalid username '$u'."; continue; }
    shadow=$(acc_shadow_date "$e") || { warn "Skipping '$u': bad expiry."; continue; }
    if id "$u" &>/dev/null; then
      uid=$(id -u "$u"); shell=$(getent passwd "$u" | cut -d: -f7)
      if (( uid < 1000 || uid >= 60000 )) || [[ "$shell" != */nologin ]]; then
        warn "Skipping '$u': a local user with that name is not a customer account."; continue
      fi
      chage -E "$shadow" "$u" 2>/dev/null
    else
      useradd -e "$shadow" -M -N -s "$nologin" "$u" || { warn "useradd failed for '$u'."; continue; }
    fi
    acc_set_password "$u" "$p" || { warn "chpasswd failed for '$u'."; continue; }
    n=$(( n + 1 ))
  done < <(db_query "SELECT username, secret, expired_at FROM accounts
                     WHERE protocol='ssh' AND status='active';" $'\x1f')
  ok "${n} SSH account(s) active."
}

restore_data() {
  info "Restoring data..."
  mkdir -p "$AS_ETC"; chmod 700 "$AS_ETC"
  if [[ -f "$db_new" ]]; then
    # .restore writes through SQLite, so the live WAL files stay consistent
    # (copying over ssh.db while ssh.db-wal exists could corrupt it).
    if ! sqlite3 -cmd ".timeout 8000" "$AS_DB" ".restore '${db_new}'" 2>/dev/null; then
      err "Database restore failed."; return 1
    fi
    ok "database restored"
  fi
  local v
  if [[ -f "$work/etc/domain" ]]; then
    v=$(tr -d '[:space:]' <"$work/etc/domain")
    if valid_domain "$v"; then printf '%s\n' "$v" >"$AS_DOMAIN_FILE"; else warn "Ignoring the backup's domain: not a domain name."; fi
  fi
  if [[ -f "$work/etc/bot.key" ]]; then
    v=$(tr -d '[:space:]' <"$work/etc/bot.key")
    if [[ "$v" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then printf '%s' "$v" >"$AS_BOTKEY"; chmod 600 "$AS_BOTKEY"
    else warn "Ignoring the backup's Telegram token: wrong format."; fi
  fi
  if [[ -f "$work/etc/client.id" ]]; then
    v=$(tr -d '[:space:]' <"$work/etc/client.id")
    if [[ "$v" =~ ^-?[0-9]+$ ]]; then printf '%s' "$v" >"$AS_CHATID"; chmod 600 "$AS_CHATID"
    else warn "Ignoring the backup's Telegram chat id: wrong format."; fi
  fi
  # REALITY keys, checked like everything else before they are used.
  if [[ -f "$work/etc/xray/reality.conf" ]]; then
    if xr_reality_valid "$work/etc/xray/reality.conf"; then
      mkdir -p "$XR_STATE"; chmod 700 "$XR_STATE"
      install -m 0600 "$work/etc/xray/reality.conf" "$XR_REALITY"
      ok "REALITY keys restored"
    else
      warn "Ignoring the backup's REALITY settings: not valid."
    fi
  fi
  # WireGuard server key and port, checked before they are used.
  if [[ -f "$work/etc/wg/server.key" ]]; then
    v=$(tr -d '[:space:]' <"$work/etc/wg/server.key")
    if wg_valid_key "$v"; then
      mkdir -p "$WG_DIR"; chmod 700 "$WG_DIR"
      ( umask 077; printf '%s\n' "$v" >"$WG_KEY" )
      if [[ -f "$work/etc/wg.conf" ]] && grep -qE '^PORT=[0-9]{1,5}$' "$work/etc/wg.conf"; then
        grep -E '^PORT=[0-9]{1,5}$' "$work/etc/wg.conf" | tail -1 >"$WG_SETTINGS"
      fi
      ok "WireGuard server key restored"
    else
      warn "Ignoring the backup's WireGuard key: wrong format."
    fi
  fi
  # Website API token and allowed IPs (api-setup), checked line by line.
  if [[ -f "$work/etc/nadia-api/token" ]]; then
    v=$(tr -d '[:space:]' <"$work/etc/nadia-api/token")
    if [[ "$v" =~ ^[A-Za-z0-9_]{16,128}$ ]]; then
      install -d -m 0750 /etc/nadia-api
      ( umask 077; printf '%s\n' "$v" >/etc/nadia-api/token )
      if [[ -f "$work/etc/nadia-api/allow" ]]; then
        ( umask 027; grep -E '^[[:space:]]*(#.*)?$|^[0-9A-Fa-f:./]+$' "$work/etc/nadia-api/allow" \
            >/etc/nadia-api/allow.new ) && mv -f /etc/nadia-api/allow.new /etc/nadia-api/allow
      fi
      # Installed: set the owners and the token hash, restart the API.
      [[ -x /usr/local/sbin/api-setup ]] && /usr/local/sbin/api-setup refresh >/dev/null 2>&1
      ok "Website API token and allowed IPs restored"
    else
      warn "Ignoring the backup's API token: wrong format."
    fi
  fi
  # Older backups also hold /etc/passwd, shadow and group. Copying those over
  # the live files removed system users created since (haproxy, polkitd, ...)
  # and reset root's password, so they are ignored. Customer accounts are
  # rebuilt from the database instead, which stores each password.
  db_init
  info "Recreating active SSH accounts from the database..."
  recreate_accounts
}

acc_locked restore_data || { err "Restore failed."; exit 1; }

# Customer users the restored database does not know as active (made after
# the backup was taken, or expired in it) would keep working over Dropbear
# and never expire. Offer to remove them.
active=$(db_query "SELECT username FROM accounts WHERE protocol='ssh' AND status='active';")
mapfile -t orphans < <(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 ~ /nologin$/ {print $1}' \
                         | grep -vxF -f <(printf '%s\n' "$active"))
if (( ${#orphans[@]} > 0 )); then
  warn "These local customer users are not active in the restored database:"
  printf '   %s\n' "${orphans[@]}"
  read -rp "Disconnect and remove them? (y/N): " c
  if [[ "$c" =~ ^[Yy]$ ]]; then
    remove_orphans() {
      local u
      for u in "${orphans[@]}"; do
        valid_username "$u" || continue
        acc_ssh_kick "$u"
        if userdel --force "$u" >/dev/null 2>&1; then ok "removed ${u}"; else warn "userdel failed for '${u}'."; fi
      done
    }
    acc_locked remove_orphans
  else
    info "Left in place."
  fi
fi
zivpn_sync
# Xray accounts and REALITY names (HAProxy routes the names).
if xr_installed; then
  xr_sync || warn "Xray config not rebuilt; run: xray-sync"
  /usr/local/sbin/haproxy-cfg >/dev/null || warn "HAProxy config not rebuilt; run: haproxy-cfg"
fi
# NoobzVPN keeps its own user list: rebuilt from the restored database
# (the traffic used starts again from 0 there).
if nz_installed; then
  nz_sync || warn "NoobzVPN accounts not rebuilt; run: noobz-sync"
fi
# WireGuard: the restored key and peers (port changes need the unit again).
if wg_installed; then
  /usr/local/sbin/wg-setup refresh >/dev/null 2>&1 || warn "WireGuard not rebuilt; run: wg-setup install"
fi

line
ok "Restore complete."
line
