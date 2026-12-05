#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Restore backup (SQLite DB + config), then recreate SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

require_root
backup_dir="/root"

clear
line
echo -e "${WHITE}  RESTORE BACKUP${NC}"
line

backup_file=$(find "$backup_dir" -maxdepth 1 -name 'backup-*.zip' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
if [[ -z "$backup_file" ]]; then
  read -rp "Path to backup .zip: " backup_file
fi
[[ -f "$backup_file" ]] || { err "Backup file not found."; exit 1; }

# The stored password only opens backups made on this server. A backup from
# another server (migration) has that server's password, so ask for it.
PASSWORD=$(cat "${AS_ETC}/backup.pass" 2>/dev/null)
if [[ -z "$PASSWORD" ]] || ! unzip -t -P "$PASSWORD" "$backup_file" &>/dev/null; then
  read -rsp "Backup password (shown in the Telegram caption): " PASSWORD; echo
  [[ -z "$PASSWORD" ]] && { err "Password cannot be empty."; exit 1; }
  if ! unzip -t -P "$PASSWORD" "$backup_file" &>/dev/null; then
    err "Invalid archive or wrong password."; exit 1
  fi
fi

warn "This replaces the account database and Telegram settings with the backup's."
read -rp "Continue? (y/N): " c
[[ "$c" =~ ^[Yy]$ ]] || { info "Restore cancelled."; exit 0; }

work="/root/.restore_work"
rm -rf "$work"; mkdir -p "$work"; chmod 700 "$work"
unzip -o -P "$PASSWORD" "$backup_file" -d "$work" >/dev/null 2>&1

info "Restoring data..."
mkdir -p "$AS_ETC"; chmod 700 "$AS_ETC"
[[ -f "$work/etc/ssh.db" ]]      && { cp -f "$work/etc/ssh.db" "$AS_DB"; chmod 600 "$AS_DB"; ok "database restored"; }
[[ -f "$work/etc/domain" ]]      && cp -f "$work/etc/domain" "$AS_DOMAIN_FILE"
[[ -f "$work/etc/bot.key" ]]     && { cp -f "$work/etc/bot.key" "$AS_BOTKEY"; chmod 600 "$AS_BOTKEY"; }
[[ -f "$work/etc/client.id" ]]   && { cp -f "$work/etc/client.id" "$AS_CHATID"; chmod 600 "$AS_CHATID"; }
rm -rf "$work"

# Older backups also hold /etc/passwd, shadow and group. Copying those over
# the live files removed system users created since (haproxy, polkitd, ...)
# and reset root's password, so they are ignored. Customer accounts are
# rebuilt from the database instead, which stores each password.
db_init
info "Recreating active SSH accounts from the database..."
nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
n=0
while IFS=$'\x1f' read -r u p e; do
  [[ -z "$u" ]] && continue
  valid_username "$u" || { warn "Skipping invalid username '$u'."; continue; }
  if id "$u" &>/dev/null; then
    # Never set a password on a system account that shares the name.
    if (( $(id -u "$u") < 1000 )); then warn "Skipping '$u': it is a system user here."; continue; fi
    chage -E "$(acc_shadow_date "$e")" "$u" 2>/dev/null
  else
    useradd -e "$(acc_shadow_date "$e")" -M -N -s "$nologin" "$u" || { warn "useradd failed for '$u'."; continue; }
  fi
  echo "${u}:${p}" | chpasswd || warn "chpasswd failed for '$u'."
  n=$((n+1))
done < <(db_query "SELECT username, secret, expired_at FROM accounts
                   WHERE protocol='ssh' AND status='active';" $'\x1f')
ok "${n} SSH account(s) active."
zivpn_sync

line
ok "Restore complete."
line
