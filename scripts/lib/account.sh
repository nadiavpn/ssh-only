#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: High-level account service for SSH
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -n "${__AS_ACCOUNT_LOADED:-}" ]] && return 0
__AS_ACCOUNT_LOADED=1

LIBD="$(dirname "${BASH_SOURCE[0]}")"
. "$LIBD/common.sh"
. "$LIBD/db.sh"

# ---- ACCOUNT LOCK ----
# One lock for every change to accounts: create, trial, bulk, renew, delete,
# recover, restore, the per-minute expiry (xp-ssh) and the ZiVPN list.
# Without it a renewal could land between xp-ssh claiming a row and removing
# the Unix user, leaving a "renewed" customer with no login, and two ZiVPN
# syncs could overwrite each other.
# Nested calls in one process only count depth, so a function that holds the
# lock can call another that takes it. Callers release it before waiting on
# the operator or starting another menu, which would inherit the fd.
ACC_LOCK_FILE="${ACC_LOCK_FILE:-/run/ssh-only-accounts.lock}"
__ACC_LOCK_DEPTH=0
acc_lock() {
  if (( __ACC_LOCK_DEPTH > 0 )); then __ACC_LOCK_DEPTH=$(( __ACC_LOCK_DEPTH + 1 )); return 0; fi
  exec {__ACC_LOCK_FD}>>"$ACC_LOCK_FILE" || { err "cannot open ${ACC_LOCK_FILE}" >&2; return 1; }
  if ! flock -w 15 "$__ACC_LOCK_FD"; then
    exec {__ACC_LOCK_FD}>&-
    err "another account change is still running; try again in a moment" >&2
    return 1
  fi
  __ACC_LOCK_DEPTH=1
}
acc_unlock() {
  (( __ACC_LOCK_DEPTH > 0 )) || return 0
  __ACC_LOCK_DEPTH=$(( __ACC_LOCK_DEPTH - 1 ))
  if (( __ACC_LOCK_DEPTH == 0 )); then
    flock -u "$__ACC_LOCK_FD" 2>/dev/null
    exec {__ACC_LOCK_FD}>&-
  fi
  return 0
}
# Run a function under the lock and return its status.
acc_locked() { acc_lock || return 1; "$@"; local rc=$?; acc_unlock; return $rc; }

# ---- UDP (ZiVPN) ----
# ZiVPN logs in with a password only, checked against the list in its
# config.json. That list is rebuilt from the database: the password of every
# active SSH account, plus any set by hand in System -> 7 (ZIVPN_EXTRA). So
# an SSH account also works in the ZiVPN app with the same password, and
# stops working there when it expires or is deleted. ZiVPN has no usernames,
# so Limit IP cannot be enforced on it.
ZIVPN_CONF="/etc/zivpn/config.json"
ZIVPN_EXTRA="${AS_ETC}/zivpn-extra"   # manual passwords, one per line
ZIVPN_LOCK="${AS_ETC}/zivpn-lock"     # used when there is no password at all

zivpn_installed() { [[ -x /usr/local/bin/zivpn && -f "$ZIVPN_CONF" ]]; }
zivpn_port() { jq -r '.listen // empty' "$ZIVPN_CONF" 2>/dev/null | sed 's/^://'; }

# Rebuild the password list. zivpn is restarted only when the list changed,
# since a restart drops connected ZiVPN users for a moment. Bulk runs set
# ZIVPN_DEFER_SYNC=1 and sync once at the end.
zivpn_sync() {
  [[ -n "${ZIVPN_DEFER_SYNC:-}" ]] && return 0
  zivpn_installed || return 0
  command -v jq >/dev/null 2>&1 || return 0
  acc_locked _zivpn_sync
}
_zivpn_sync() {
  # First run: the passwords already in the config become the manual ones.
  if [[ ! -f "$ZIVPN_EXTRA" ]]; then
    ( umask 077; jq -r '.auth.config // [] | .[]' "$ZIVPN_CONF" 2>/dev/null | grep -vx 'zi' >"$ZIVPN_EXTRA" )
  fi
  local want have tmp rows
  # A failed read is not "no accounts": treating it so cut the list down to
  # the manual passwords and locked out every ZiVPN customer.
  if ! rows=$(db_query "SELECT secret FROM accounts WHERE protocol='ssh' AND status='active';"); then
    echo "zivpn_sync: could not read the account database; ZiVPN list left unchanged" >&2
    return 1
  fi
  # "zi" is the app's public default: never accept it, whoever set it.
  want=$( { [[ -n "$rows" ]] && printf '%s\n' "$rows"
            cat "$ZIVPN_EXTRA" 2>/dev/null; } | grep -vx 'zi' \
          | jq -Rsc 'split("\n") | map(select(length > 0)) | unique') || return 1
  [[ -n "$want" ]] || return 1
  if [[ "$want" == "[]" ]]; then
    # An empty list must not mean "no password needed": keep one that
    # nobody knows, generated once so it does not cause a restart each time.
    [[ -s "$ZIVPN_LOCK" ]] || ( umask 077; gen_pass 32 >"$ZIVPN_LOCK" )
    want=$(jq -Rsc 'rtrimstr("\n") | [.]' <"$ZIVPN_LOCK")
  fi
  have=$(jq -c '.auth.config // [] | unique' "$ZIVPN_CONF" 2>/dev/null)
  [[ "$want" == "$have" ]] && return 0
  tmp=$(mktemp "${ZIVPN_CONF}.XXXXXX") || return 1
  # The list reaches jq on stdin, not on its command line (readable in /proc).
  if jq --slurpfile pw /dev/stdin '.auth.mode = "passwords" | .auth.config = $pw[0]' "$ZIVPN_CONF" \
       <<<"$want" >"$tmp" 2>/dev/null; then
    chmod 600 "$tmp"; mv -f "$tmp" "$ZIVPN_CONF"
  else
    rm -f "$tmp"; return 1
  fi
  systemctl is-active --quiet zivpn && systemctl restart zivpn >/dev/null 2>&1
  return 0
}

# ---- SSH ACCOUNTS ----
# The expiry to give useradd/chage -E, as a day number (days since
# 1970-01-01 UTC; both take one). PAM treats an account as expired from 00:00
# UTC on that day, so the real date cut customers off early and made a
# 60m/2h trial dead on arrival over OpenSSH and OpenVPN. Use the UTC day after
# the expiry: a date in the server's time zone was still early west of UTC.
# xp-ssh removes the account at the exact time.
# Prints nothing and fails for anything but a plain epoch: values come from
# the database, and bash would run a command hidden in one ("a[$(cmd)]")
# during the arithmetic.
acc_shadow_date() {
  [[ "$1" =~ ^[0-9]{1,12}$ ]] || return 1
  echo $(( 10#$1 / 86400 + 1 ))
}

# Names a customer may not have: root and the service users this project
# creates (one made before its service was installed would be adopted as
# the service's user, then killed and deleted when the customer expires).
AS_RESERVED_USERS="root xray noobzvpns badvpn haproxy dropbear nobody"
acc_reserved_name() { [[ " ${AS_RESERVED_USERS} " == *" ${1,,} "* ]]; }

# True for a local user that is a customer's: uid 1000-59999 and a nologin
# shell, as useradd makes them here. Everything that kills, locks, changes or
# deletes a Unix user checks this first, so a database row named after a
# system user (root, xray, haproxy) never reaches pkill -u, chpasswd or
# userdel.
acc_is_customer_user() {
  local ent uid shell
  ent=$(getent passwd "$1") || return 1
  uid=$(cut -d: -f3 <<<"$ent"); shell=$(cut -d: -f7 <<<"$ent")
  [[ "$uid" =~ ^[0-9]{1,9}$ ]] && (( uid >= 1000 && uid < 60000 )) || return 1
  [[ "$shell" == */nologin || "$shell" == */false ]]
}

# Set a Unix password. A stored secret with a control character (a newline
# would add a second "user:password" line, e.g. for root) is refused, and so
# is any user that is not a customer's.
acc_set_password() {
  local user="$1" pass="$2"
  valid_username "$user" || return 1
  acc_is_customer_user "$user" || { err "'${user}' is not a customer account" >&2; return 1; }
  [[ -n "$pass" && "$pass" != *[[:cntrl:]]* ]] || { err "unusable password stored for '${user}'" >&2; return 1; }
  printf '%s:%s\n' "$user" "$pass" | chpasswd
}

# A new password must not be one another account (or a manual ZiVPN
# password) already uses: ZiVPN has no usernames, so a shared password keeps
# working there after one of the accounts expires.
acc_password_taken() {
  local pass="$1"
  db_secret_in_use "$pass" && return 0
  # -f: the password stays off grep's command line (any local user can read
  # that in /proc).
  [[ -f "$ZIVPN_EXTRA" ]] && grep -qxF -f <(printf '%s\n' "$pass") "$ZIVPN_EXTRA" && return 0
  return 1
}

# Disconnect one customer without restarting Dropbear for everyone.
# OpenSSH sessions run under the customer's uid, so pkill -u reaches them.
# Dropbear 2019.78 keeps tunnel-only sessions as root: find those by the PID
# that logged "Password auth succeeded for '<user>'". The journal is read
# (8 days) as well as auth.log, which fixlog trims to 2000 lines every day.
# A PID is killed only when its latest successful login is this user's, it
# is still a child of the running Dropbear listener, and the process started
# before that login was logged: a PID reused by another customer's session
# fails the last test.
acc_ssh_kick() {
  local user="$1" main
  valid_username "$user" || return 1
  # A system user (a row named root or xray) is never touched.
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || return 1
    pkill -KILL -u "$user" 2>/dev/null
  fi
  main=$(systemctl show -p MainPID --value dropbear 2>/dev/null)
  [[ "$main" =~ ^[1-9][0-9]*$ ]] || return 0
  local -A live last_ts last_user
  local ts pid u line now start et
  # Only the listener's children can be sessions: the logs are read for
  # those PIDs alone (a busy auth.log has thousands of logins, and each one
  # took a date process, under the account lock).
  while read -r pid; do
    [[ "$pid" =~ ^[0-9]+$ ]] && live[$pid]=1
  done < <(ps -o pid= --ppid "$main" 2>/dev/null)
  (( ${#live[@]} > 0 )) || return 0
  # "<epoch> <pid> <user>" for every Dropbear password login.
  while read -r ts pid u; do
    [[ "$ts" =~ ^[0-9]+$ && "$pid" =~ ^[0-9]+$ && -n "$u" ]] || continue
    [[ -n "${live[$pid]:-}" ]] || continue
    if [[ -z "${last_ts[$pid]:-}" ]] || (( ts >= ${last_ts[$pid]} )); then
      last_ts[$pid]=$ts; last_user[$pid]=$u
    fi
  done < <(
    { journalctl -q -t dropbear --since "-8 days" -o short-unix --no-pager \
        --grep "^Password auth succeeded for '" 2>/dev/null \
        | sed -nE "s/^([0-9]+)[.0-9]* [^ ]+ dropbear\[([0-9]+)\]: Password auth succeeded for '([A-Za-z0-9_]+)' from .*/\1 \2 \3/p"
      re="^[^]]* dropbear\\[([0-9]+)\\]: Password auth succeeded for '([A-Za-z0-9_]+)' from "
      grep -hsF "Password auth succeeded for '" /var/log/auth.log /var/log/auth.log.1 \
        | while IFS= read -r line; do
            # Anchored on the first "IDENT[PID]:" of the line: Dropbear logs a
            # client's version string verbatim ("Incompatible remote version
            # '...'"), which could otherwise carry a forged login line.
            [[ "$line" =~ $re ]] || continue
            pid=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}
            [[ -n "${live[$pid]:-}" ]] || continue
            # RFC 3339 ("2026-12-06T05:59:39.49+07:00 host ...") or classic
            # syslog ("Dec  6 05:59:39 host ...") timestamps.
            if [[ "$line" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[^ ]+) ]]; then
              ts=$(date -d "${BASH_REMATCH[1]}" +%s 2>/dev/null)
            else
              ts=$(date -d "${line:0:15}" +%s 2>/dev/null)
            fi
            [[ -n "$ts" ]] && echo "$ts $pid $u"
          done
    } )
  now=$(date +%s)
  for pid in "${!last_user[@]}"; do
    [[ "${last_user[$pid]}" == "$user" ]] || continue
    [[ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" == "$main" ]] || continue
    et=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
    [[ "$et" =~ ^[0-9]+$ ]] || continue
    start=$(( now - et ))
    # 2 s of slack for clock rounding between ps and the log timestamp.
    (( start <= ${last_ts[$pid]} + 2 )) || continue
    kill -KILL "$pid" 2>/dev/null
  done
  return 0
}

# acc_ssh_create USER PASS LIMIT_IP DAYS
acc_ssh_create() {
  local days="$4"
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days"; return 1; }
  acc_ssh_create_at "$1" "$2" "$3" "$(( $(date +%s) + 10#$days * 86400 ))" "ip=${3} days=$((10#$days))"
}

# acc_ssh_create_at USER PASS LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL]
# Used directly by trial accounts, which expire in minutes or hours.
acc_ssh_create_at() { acc_locked _acc_ssh_create_at "$@"; }
_acc_ssh_create_at() {
  local user="$1" pass="$2" limit_ip="$3" exp_epoch="$4" detail="${5:-}"
  local exp_system
  valid_username "$user" || { err "invalid username"; return 1; }
  acc_reserved_name "$user" && { err "username '$user' is reserved for the system"; return 9; }
  valid_password "$pass" || { err "password must be ${PASSWORD_RULE}"; return 8; }
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit"; return 1; }
  limit_ip=$(( 10#$limit_ip ))
  exp_system=$(acc_shadow_date "$exp_epoch") || { err "invalid expiry"; return 1; }

  if db_account_exists "ssh" "$user" || id "$user" &>/dev/null; then
    err "username '$user' already exists"; return 9
  fi
  if acc_password_taken "$pass"; then
    err "that password is already used by another account (ZiVPN logs in by password alone)"; return 8
  fi
  local nologin
  nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
  useradd -e "$exp_system" -M -N -s "$nologin" "$user" || { err "useradd failed"; return 1; }
  acc_set_password "$user" "$pass" || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed"; return 1; }
  # A row left behind by a deleted account with the same name makes the
  # INSERT fail on UNIQUE(protocol, username). Unchecked, that left a Unix
  # user the database did not know about, so it never expired.
  db_purge_deleted "ssh" "$user"
  if ! db_insert_account "ssh" "$user" "$pass" 0 "$limit_ip" "$exp_epoch"; then
    userdel --force "$user" >/dev/null 2>&1
    err "database insert failed; account not created"; return 1
  fi
  db_audit "create" "ssh" "$user" "$detail"
  zivpn_sync
  return 0
}

acc_ssh_delete() { acc_locked _acc_ssh_delete "$@"; }
_acc_ssh_delete() {
  local user="$1" prev
  db_account_exists "ssh" "$user" || { err "account not found"; return 4; }
  prev=$(db_get_field "ssh" "$user" "status")
  # Mark it deleted first: if the database cannot be written, nothing else
  # is touched and the caller is told so.
  db_set_status "ssh" "$user" "deleted" || { err "database update failed; account not deleted"; return 1; }
  # A system user with this name (root, xray) is never deleted.
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    db_set_status "ssh" "$user" "${prev:-active}"
    err "'$user' is a system user, not a customer account; nothing deleted"; return 1
  fi
  # Password locked first: an app that reconnects at once must not log in
  # again between the kick and userdel (Dropbear never checks again).
  id "$user" &>/dev/null && usermod -L "$user" >/dev/null 2>&1
  # Kick only this customer; restarting Dropbear dropped every customer.
  acc_ssh_kick "$user"
  if id "$user" &>/dev/null && ! userdel --force "$user" >/dev/null 2>&1; then
    # Unlocked again only if it was open: a locked account stays locked.
    [[ "${prev:-active}" == "active" ]] && usermod -U "$user" >/dev/null 2>&1
    db_set_status "ssh" "$user" "${prev:-active}"
    err "userdel failed for '$user'; account not deleted"; return 1
  fi
  db_audit "delete" "ssh" "$user" ""
  zivpn_sync
  return 0
}

# Prints the new expiry (epoch) on success. Errors go to stderr so a caller
# that captures the output never mistakes a message for a date.
acc_ssh_renew() { acc_locked _acc_ssh_renew "$@"; }
_acc_ssh_renew() {
  local user="$1" days="$2"
  local cur now base new exp_system
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  cur=$(db_get_field "ssh" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  exp_system=$(acc_shadow_date "$new")
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || { err "'$user' is a system user, not a customer account" >&2; return 1; }
    chage -E "$exp_system" "$user" 2>/dev/null || { err "chage failed for '$user'" >&2; return 1; }
  else
    # xp-ssh removed the Unix user when the account expired. Put it back
    # with the stored password, or the customer is told "renewed" and still
    # cannot log in.
    local pass nologin
    pass=$(db_get_field "ssh" "$user" "secret")
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$exp_system" -M -N -s "$nologin" "$user" >&2 || { err "useradd failed" >&2; return 1; }
    acc_set_password "$user" "$pass" >&2 || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed" >&2; return 1; }
    # A locked account stays locked (db_set_expired keeps it suspended).
    [[ "$(db_get_field "ssh" "$user" "note")" == "locked" ]] && usermod -L "$user" >/dev/null 2>&1
  fi
  db_set_expired "ssh" "$user" "$new" || { err "database update failed" >&2; return 1; }
  db_audit "renew" "ssh" "$user" "+$((10#$days))d"
  zivpn_sync >&2
  echo "$new"
  return 0
}

# acc_ssh_lock USER: the account stops working (SSH, OpenVPN, ZiVPN) until
# acc_ssh_unlock; its sessions are dropped. Status 'suspended', note 'locked'.
acc_ssh_lock() { acc_locked _acc_ssh_lock "$@"; }
_acc_ssh_lock() {
  local user="$1" st
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  st=$(db_get_field "ssh" "$user" "status")
  case "$st" in
    active|suspended) ;;
    expired) err "account has expired" >&2; return 1 ;;
    *) err "account not found" >&2; return 4 ;;
  esac
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    err "'$user' is a system user, not a customer account" >&2; return 1
  fi
  db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status IN ('active','suspended');" \
    || { err "database update failed" >&2; return 1; }
  id "$user" &>/dev/null && usermod -L "$user" >/dev/null 2>&1
  acc_ssh_kick "$user"
  db_audit "lock" "ssh" "$user" ""
  zivpn_sync >&2
  return 0
}

# acc_ssh_unlock USER [NEW_PASSWORD]
acc_ssh_unlock() { acc_locked _acc_ssh_unlock "$@"; }
_acc_ssh_unlock() {
  local user="$1" pass="${2:-}" st exp
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  st=$(db_get_field "ssh" "$user" "status"); exp=$(db_get_field "ssh" "$user" "expired_at")
  case "$st" in
    active|suspended) ;;
    expired) err "account has expired; renew it instead" >&2; return 1 ;;
    *) err "account not found" >&2; return 4 ;;
  esac
  [[ "$exp" =~ ^[0-9]{1,12}$ ]] && (( 10#$exp > $(date +%s) )) \
    || { err "account has expired; renew it instead" >&2; return 1; }
  if [[ -n "$pass" ]]; then
    _acc_ssh_set_password "$user" "$pass" || return $?
  fi
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    err "'$user' is a system user, not a customer account" >&2; return 1
  fi
  if ! id "$user" &>/dev/null; then
    # Gone (a restore rebuilds only active accounts): put it back.
    local nologin
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$(acc_shadow_date "$exp")" -M -N -s "$nologin" "$user" >&2 || { err "useradd failed" >&2; return 1; }
    acc_set_password "$user" "$(db_get_field "ssh" "$user" "secret")" >&2 \
      || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed" >&2; return 1; }
  fi
  usermod -U "$user" >/dev/null 2>&1
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status='suspended';" \
    || { err "database update failed" >&2; return 1; }
  db_audit "unlock" "ssh" "$user" ""
  zivpn_sync >&2
  return 0
}

# acc_ssh_set_password USER PASSWORD (same rules as a new account)
acc_ssh_set_password() { acc_locked _acc_ssh_set_password "$@"; }
_acc_ssh_set_password() {
  local user="$1" pass="$2" old
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  valid_password "$pass" || { err "password must be ${PASSWORD_RULE}" >&2; return 8; }
  db_account_exists "ssh" "$user" || { err "account not found" >&2; return 4; }
  old=$(db_get_field "ssh" "$user" "secret")
  [[ "$old" == "$pass" ]] && return 0
  if acc_password_taken "$pass"; then
    err "that password is already used by another account (ZiVPN logs in by password alone)" >&2; return 8
  fi
  if id "$user" &>/dev/null; then
    acc_set_password "$user" "$pass" || { err "chpasswd failed" >&2; return 1; }
    # chpasswd drops the "!" of a lock: keep a locked account locked.
    [[ "$(db_get_field "ssh" "$user" "status")" == "suspended" ]] && usermod -L "$user" >/dev/null 2>&1
  fi
  db_exec "UPDATE accounts SET secret='$(sql_escape "$pass")', updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_audit "modify" "ssh" "$user" "password"
  zivpn_sync >&2
  return 0
}

# acc_ssh_set_limitip USER|"*" N (limit-ip-ssh reads it from the database)
acc_ssh_set_limitip() {
  local user="$1" n="$2" where="protocol='ssh' AND status!='deleted'"
  [[ "$n" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  if [[ "$user" != "*" ]]; then
    db_account_exists "ssh" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET limit_ip=$(( 10#$n )), updated_at=strftime('%s','now') WHERE ${where};" || return 1
  db_audit "limitip" "ssh" "$user" "ip=$(( 10#$n ))"
}

# ---- SLOWDNS HELPERS ----
# Read the public key / NS zone written by the SlowDNS module (if installed).
sd_pubkey()   { cat /etc/slowdns/server.pub 2>/dev/null; }
sd_nsdomain() { grep -E '^NSDOMAIN=' /etc/slowdns/slowdns.conf 2>/dev/null | cut -d= -f2-; }

# ---- DISPLAY HELPERS ----
ssh_print_cli() {
  local user="$1" pass="$2" ip_disp="$3" exp_disp="$4" title="${5:-SSH ACCOUNT}"
  local d; d=$(get_domain); local sip; sip=$(get_ip)
  ui_header "$title"
  ui_kv "Username"  "$user" "$CYAN"
  ui_kv "Password"  "$pass" "$CYAN"
  ui_kv "Host / IP" "${d} / ${sip}"
  ui_kv "Limit IP"  "$ip_disp"
  ui_kv "Expired"   "$exp_disp"
  ui_rule
  ui_kv "OpenSSH"   "22, 3303, 222, 2269, 777, 444, 555, 999"
  ui_kv "Dropbear"  "90, 109, 143"
  ui_kv "WS HTTP"   "80, 8080, 2082, 8880, 8888"
  ui_kv "WS TLS"    "443, 8443, 2083"
  ui_kv "SSH SSL"   "443, 447 (direct)"
  ui_kv "BadVPN"    "7100, 7200, 7300 (UDPGW)"
  ui_kv "OpenVPN"   "1194 (TCP), 25000 (UDP)"
  ui_rule
  echo -e " ${WHITE}Config HTTP Custom :${NC}"
  # printf, not echo -e: a stored "\c" or "\n" in a password was interpreted.
  printf " ${GREEN}%s${NC}\n" "${d}:1-65535@${user}:${pass}"
  ui_rule
  echo -e " ${WHITE}Payload (WS) :${NC}"
  echo -e " ${GREEN}GET /ssh HTTP/1.1[crlf]Host: ${d}[crlf]Upgrade: websocket[crlf][crlf]${NC}"
  ui_rule
  ui_kv "OVPN TCP"    "https://${d}/nadia/openvpn/tcp.ovpn"
  ui_kv "OVPN UDP"    "https://${d}/nadia/openvpn/udp.ovpn"
  local npk; npk=$(sd_pubkey)
  if [[ -n "$npk" ]]; then
    local ns; ns=$(sd_nsdomain)
    ui_rule
    ui_kv "SlowDNS"     "SSH over DNS (udp 53)"
    ui_kv "NS Zone"     "${ns:-not set}" "$CYAN"
    echo -e " ${WHITE}SlowDNS Public Key :${NC}"
    echo -e " ${GREEN}${npk}${NC}"
    echo -e " ${WHITE}SlowDNS Client :${NC}"
    echo -e " ${GREEN}dnstt-client -udp ${sip}:53 -pubkey ${npk} ${ns} 127.0.0.1:2222${NC}"
  fi
  if zivpn_installed; then
    ui_rule
    ui_kv "ZiVPN UDP"   "${d} / ${sip}"
    ui_kv "Port UDP"    "$(zivpn_port)"
    ui_kv "Password"    "$pass (same as SSH)" "$CYAN"
    ui_kv "Obfs"        "zivpn"
  fi
  ui_foot
}

ssh_tg_text() {
  local user="$1" pass="$2" ip_disp="$3" exp_disp="$4" title="${5:-SSH ACCOUNT}"
  local d; d=$(get_domain); local sip; sip=$(get_ip)
  # Sent with parse_mode=HTML: "<" or "&" in a stored password broke the
  # message, and the plain-text retry then cut the password short.
  user=$(html_escape "$user"); pass=$(html_escape "$pass"); d=$(html_escape "$d")
  cat <<EOF
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>      ⊹ ${title} ⊹</b>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Username  :</b> <code>${user}</code>
<b>Password  :</b> <code>${pass}</code>
<b>Host/IP   :</b> <code>${d}</code> / <code>${sip}</code>
<b>Limit IP  :</b> <code>${ip_disp}</code>
<b>Expired   :</b> <code>${exp_disp}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Port OpenSSH :</b> <code>22, 3303, 222, 2269, 777, 444, 555, 999</code>
<b>Port Dropbear :</b> <code>90, 109, 143</code>
<b>Port WS HTTP :</b> <code>80, 8888</code>
<b>Port WS TLS  :</b> <code>443</code>
<b>Port SSH SSL :</b> <code>443, 447 (direct)</code>
<b>Port BadVPN  :</b> <code>7100, 7200, 7300</code>
<b>Port OpenVPN :</b> <code>1194 (TCP), 25000 (UDP)</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Config HTTP Custom :</b>
<code>${d}:1-65535@${user}:${pass}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Payload :</b>
<code>GET /ssh HTTP/1.1[crlf]Host: ${d}[crlf]Upgrade: websocket[crlf][crlf]</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>OVPN TCP :</b> <code>https://${d}/nadia/openvpn/tcp.ovpn</code>
<b>OVPN UDP :</b> <code>https://${d}/nadia/openvpn/udp.ovpn</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  # SlowDNS block is appended only when the module has been installed.
  local npk; npk=$(sd_pubkey)
  if [[ -n "$npk" ]]; then
    local ns; ns=$(sd_nsdomain)
    cat <<EOF
<b>⊹ SLOWDNS (SSH over DNS) ⊹</b>
<b>NS Zone    :</b> <code>${ns:-not set}</code>
<b>Public Key :</b> <code>${npk}</code>
<b>Client     :</b>
<code>dnstt-client -udp ${sip}:53 -pubkey ${npk} ${ns} 127.0.0.1:2222</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  fi
  # ZiVPN block: same password as the SSH account.
  if zivpn_installed; then
    cat <<EOF
<b>⊹ ZIVPN (UDP) ⊹</b>
<b>Host     :</b> <code>${d}</code> / <code>${sip}</code>
<b>Port UDP :</b> <code>$(zivpn_port)</code>
<b>Password :</b> <code>${pass}</code>
<b>Obfs     :</b> <code>zivpn</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
  fi
}
