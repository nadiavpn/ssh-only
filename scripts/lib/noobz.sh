#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: NoobzVPN accounts: the panel database is the source of
#              truth, NoobzVPN's own user list is synced to it
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# NoobzVPN (noobz-id; the server is a proprietary binary, pinned here by
# commit and sha256) listens on public ports of its own: NZ port TCP (plain)
# and SSL (TLS). It cannot share 80/443 behind HAProxy: its handshake looks
# like any WebSocket upgrade, so nothing tells it apart from SSH WS.
# It runs as the unprivileged user noobzvpns and may not connect to
# 127.0.0.1 (IPAddressDeny in its unit), so a customer's tunnel cannot reach
# the panel's local services through it. See noobz-setup.
#
# Accounts are rows with protocol 'noobzvpn' in the panel database, like
# Xray. _nz_sync makes NoobzVPN's list match them through "noobzvpns -j":
#   password  = secret
#   expired   = 0 (unlimited: the panel expires the account and blocks it)
#   bandwidth = quota in GB, 0 = unlimited (NoobzVPN stops it at once)
#   devices   = limit_ip, 0 = unlimited
#   blocked   = status is not 'active'
# A NoobzVPN user that has no row is removed: manage accounts in the menu.
#
# NoobzVPN blocks an account by itself when more devices log in than its
# limit, and keeps it blocked. _nz_sync tells that block from its own with
# NZ_BLOCKED (the users the panel blocked last time) and turns it into a
# Limit IP lock that xp-noobz lifts after NZ_LIMIT_LOCK_MIN minutes, like
# Xray's. xp-noobz also copies NoobzVPN's traffic counters into used_bytes
# every minute and locks an account whose quota is used up.
# ========================================================
[[ -n "${__AS_NOOBZ_LOADED:-}" ]] && return 0
__AS_NOOBZ_LOADED=1

. "$(dirname "${BASH_SOURCE[0]}")/account.sh"

NZ_PROTO="noobzvpn"
NZ_VERSION="3.3.1-b"
# github.com/noobz-id/noobzvpns, tag 3.3.1-b ("stable release v3.3.1b").
NZ_COMMIT="1fa45a5d1c2034631b8df1d42dd12d8b9ef74a0f"
NZ_SHA256_AMD64="43e21e6f148bf317c2ea704511fe6334cf58ab5750ebbbfd4c7877d13ede6777"
NZ_SHA256_ARM64="e611bf91c89cf23b2c778116c8f9efb363b0b7243662ee2139a1e556946b0b5d"

NZ_BIN="/usr/local/bin/noobzvpns"
NZ_DIR="/etc/noobzvpns"
NZ_CONF="${NZ_DIR}/config.toml"
NZ_UNIT="/etc/systemd/system/noobzvpns.service"
NZ_SERVICE="noobzvpns"
NZ_USER="noobzvpns"
NZ_SETTINGS="${AS_ETC}/noobz.conf"     # PORT_TCP=2086 / PORT_SSL=2087
NZ_BLOCKED="${AS_ETC}/noobz-blocked"   # users the panel blocked, one per line
NZ_GB=1073741824
NZ_LIMIT_LOCK_MIN="${NZ_LIMIT_LOCK_MIN:-15}"
NZ_DEFAULT_TCP=2086
NZ_DEFAULT_SSL=2087

# Users _nz_sync found blocked by NoobzVPN for too many devices (for the
# caller's notice).
NZ_DEVBLOCKED=()

nz_proto_ok() { [[ "$1" == "$NZ_PROTO" ]]; }
nz_label() { echo "NoobzVPN"; }
nz_installed() { [[ -x "$NZ_BIN" && -f "$NZ_UNIT" && -f "$NZ_CONF" ]]; }
nz_running() { systemctl is-active --quiet "$NZ_SERVICE"; }

# NoobzVPN takes 1-16 of [A-Za-z0-9._-]; the panel 3-32 of [A-Za-z0-9_].
nz_valid_username() { [[ "$1" =~ ^[a-zA-Z0-9_]{3,16}$ ]]; }

nz_setting() { grep -E "^$1=[0-9]{1,5}$" "$NZ_SETTINGS" 2>/dev/null | tail -1 | cut -d= -f2; }
nz_port_tcp() { local p; p=$(nz_setting PORT_TCP); echo "${p:-$NZ_DEFAULT_TCP}"; }
nz_port_ssl() { local p; p=$(nz_setting PORT_SSL); echo "${p:-$NZ_DEFAULT_SSL}"; }

# The CLI talks to the running server over ${NZ_DIR}/db.socket.
# Bounded: xp-noobz calls it under the account lock, and a NoobzVPN that
# stopped answering would otherwise hold that lock (and every expiry) forever.
nz_cli() { timeout 60 "$NZ_BIN" -j "$@"; }

# NoobzVPN tells "Bob" and "bob" apart, but customers would not: keep the
# names unique ignoring case, as for Xray.
nz_user_taken() {
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='${NZ_PROTO}'
                  AND lower(username)=lower('$(sql_escape "$1")') AND status!='deleted';")
  [[ "$c" != "0" ]]
}

# ---- SYNC ----
# Bulk callers set NZ_DEFER_SYNC=1 and sync once at the end.
nz_sync() {
  [[ -n "${NZ_DEFER_SYNC:-}" ]] && return 0
  nz_installed || return 0
  acc_locked _nz_sync
}

# The rows as a JSON array; fails (and is never "no accounts") when the
# database cannot be read.
_nz_rows_json() {
  local j
  j=$(sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" -json "$AS_DB" \
        "SELECT username AS u, secret AS p, quota_bytes / ${NZ_GB} AS b, limit_ip AS d,
                status AS s, quota_bytes AS q
         FROM accounts WHERE protocol='${NZ_PROTO}' AND status!='deleted' ORDER BY id;") || return 1
  [[ -n "$j" ]] || j='[]'
  printf '%s\n' "$j"
}

_nz_sync() {
  local rows have mine first=0 u line act p b d rc=0 now
  local -a failed_unblock=()
  NZ_DEVBLOCKED=()
  if ! rows=$(_nz_rows_json); then
    echo "nz_sync: could not read the account database; NoobzVPN left unchanged" >&2; return 1
  fi
  if ! have=$(nz_cli print-all 2>/dev/null) || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$have"; then
    echo "nz_sync: NoobzVPN did not answer (is it running? systemctl status ${NZ_SERVICE})" >&2; return 1
  fi
  [[ -f "$NZ_BLOCKED" ]] || first=1
  mine=$(jq -Rnc '[inputs | select(length > 0)]' "$NZ_BLOCKED" 2>/dev/null) || mine='[]'

  # 1. Blocked by NoobzVPN itself, not by the panel: too many devices.
  #    (An account over its quota is NoobzVPN's "limited", not blocked;
  #    it is left out here anyway, so it cannot become an IP lock.)
  if (( first == 0 )); then
    now=$(date +%s)
    while IFS= read -r u; do
      nz_valid_username "$u" || continue
      [[ "$(db_query "UPDATE accounts SET status='suspended',
                        note='iplimit-until:$(( now + NZ_LIMIT_LOCK_MIN * 60 ))',
                        updated_at=strftime('%s','now')
                      WHERE protocol='${NZ_PROTO}' AND username='${u}' AND status='active';
                      SELECT changes();")" == "1" ]] || continue
      db_audit "iplimit_lock" "$NZ_PROTO" "$u" "devices over the limit (NoobzVPN) lock=${NZ_LIMIT_LOCK_MIN}m"
      NZ_DEVBLOCKED+=("$u")
    done < <(jq -r '.mine as $mine | .have as $have |
      .rows[] | select(.s == "active" and .d > 0) | . as $r | $have[$r.u] as $h
      | select($h != null and $h.blocked == true and ($mine | index($r.u)) == null)
      | select($r.q == 0 or (($h.statistic.bytes_usage.up // 0) + ($h.statistic.bytes_usage.down // 0)) < $r.q)
      | $r.u' <<<"{\"rows\":${rows},\"have\":${have},\"mine\":${mine}}")
    (( ${#NZ_DEVBLOCKED[@]} > 0 )) && { rows=$(_nz_rows_json) || return 1; }
  fi

  # 2. Make NoobzVPN match the rows. One line per change:
  #    add|edit USER PASS GB DEVICES, block|unblock|remove USER.
  while IFS=$'\t' read -r act u p b d; do
    [[ -n "$u" ]] || continue
    case "$act" in
      add|edit)
        # A row NoobzVPN can never take (restored from elsewhere, or a
        # password starting with "-", which its CLI reads as an option) is
        # skipped, not failed: otherwise every create and delete after it
        # would be rolled back as "NoobzVPN did not take it".
        if ! nz_valid_username "$u" || ! valid_password "$p" || [[ "$p" == -* ]] \
           || ! [[ "$b$d" =~ ^[0-9]+$ ]]; then
          echo "nz_sync: skipped ${u}: its name or password is not one NoobzVPN accepts" >&2
          continue
        fi
        nz_cli "$act" "$u" -p "$p" -e 0 -b "$b" -d "$d" >/dev/null 2>&1 \
          || { echo "nz_sync: NoobzVPN refused to ${act} ${u}" >&2; rc=1; } ;;
      block)
        nz_cli block "$u" >/dev/null 2>&1 || { echo "nz_sync: could not block ${u}" >&2; rc=1; } ;;
      unblock)
        nz_cli unblock "$u" >/dev/null 2>&1 \
          || { echo "nz_sync: could not unblock ${u}" >&2; failed_unblock+=("$u"); rc=1; } ;;
      remove)
        # Any name NoobzVPN holds, even one the panel would not accept.
        [[ "$u" =~ ^[a-zA-Z0-9._-]{1,16}$ ]] || continue
        nz_cli remove "$u" >/dev/null 2>&1 || { echo "nz_sync: could not remove ${u}" >&2; rc=1; } ;;
    esac
  # The JSON goes in on stdin: as an argument it could pass the kernel's
  # 128 KiB limit for one argument on a server with many accounts.
  done < <(jq -r '.rows as $rows | .have as $have |
    ($rows | map({key: .u, value: 1}) | from_entries) as $want |
    ( $rows[] | . as $r | $have[$r.u] as $h |
      (if $h == null then "add\t\($r.u)\t\($r.p)\t\($r.b)\t\($r.d)"
       elif ($h.password != $r.p or $h.expired != 0 or $h.bandwidth != $r.b or $h.devices != $r.d)
         then "edit\t\($r.u)\t\($r.p)\t\($r.b)\t\($r.d)"
       else empty end),
      (($r.s != "active") as $wb | (($h.blocked // false) == true) as $hb |
       if $wb and ($hb | not) then "block\t\($r.u)"
       elif ($wb | not) and $hb then "unblock\t\($r.u)"
       else empty end) ),
    ($have | keys[] | select($want[.] == null) | "remove\t\(.)")' <<<"{\"rows\":${rows},\"have\":${have}}")

  # 3. Remember what the panel blocked. A failed unblock stays listed, or
  #    the next sync would take that block for a device-limit block.
  {
    jq -r '.[] | select(.s != "active") | .u' <<<"$rows"
    (( ${#failed_unblock[@]} > 0 )) && printf '%s\n' "${failed_unblock[@]}"
  } | sort -u >"${NZ_BLOCKED}.tmp" && mv -f "${NZ_BLOCKED}.tmp" "$NZ_BLOCKED"
  chmod 600 "$NZ_BLOCKED" 2>/dev/null
  return $rc
}

# ---- ACCOUNTS ----
# Same arguments as the xr_* functions (the protocol first), so the API and
# the menu call both the same way. Return codes: 4 not found, 8 bad secret,
# 9 name taken. Notes that keep an account 'suspended' are the same as
# Xray's: locked, quota, iplimit-until:<epoch>.

# nz_create_at PROTO USER PASSWORD LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL] [QUOTA_GB]
nz_create_at() { acc_locked _nz_create_at "$@"; }
_nz_create_at() {
  local proto="$1" user="$2" secret="$3" limit_ip="$4" exp_epoch="$5" detail="${6:-}" quota="${7:-0}"
  nz_proto_ok "$proto" || { err "unknown protocol" >&2; return 1; }
  nz_valid_username "$user" || { err "invalid username (NoobzVPN: 3-16 letters, numbers, _)" >&2; return 1; }
  valid_password "$secret" || { err "invalid password" >&2; return 8; }
  # NoobzVPN's CLI takes it as "-p PASS": one starting with "-" reads as an option.
  [[ "$secret" == -* ]] && { err "a NoobzVPN password cannot start with '-'" >&2; return 8; }
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  [[ "$exp_epoch" =~ ^[0-9]{1,12}$ ]] || { err "invalid expiry" >&2; return 1; }
  [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  nz_installed || { err "NoobzVPN is not installed" >&2; return 1; }
  if nz_user_taken "$user"; then err "username '$user' already exists" >&2; return 9; fi
  db_purge_deleted "$proto" "$user"
  db_insert_account "$proto" "$user" "$secret" "$(( 10#$quota * NZ_GB ))" "$(( 10#$limit_ip ))" "$exp_epoch" \
    || { err "database insert failed; account not created" >&2; return 1; }
  if ! nz_sync; then
    # Never tell the operator "created" for an account NoobzVPN does not have.
    db_exec "DELETE FROM accounts WHERE protocol='${NZ_PROTO}'
               AND username='$(sql_escape "$user")' AND status='active';"
    nz_sync >/dev/null 2>&1
    err "NoobzVPN did not take the new account; account not created" >&2; return 1
  fi
  db_audit "create" "$proto" "$user" "$detail"
  return 0
}

nz_delete() { acc_locked _nz_delete "$@"; }
_nz_delete() {
  local proto="$1" user="$2" prev
  nz_proto_ok "$proto" || return 1
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  prev=$(db_get_field "$proto" "$user" "status")
  db_set_status "$proto" "$user" "deleted" || { err "database update failed; account not deleted" >&2; return 1; }
  if ! nz_sync; then
    db_set_status "$proto" "$user" "${prev:-active}"
    err "NoobzVPN did not take the change; account not deleted" >&2; return 1
  fi
  db_audit "delete" "$proto" "$user" ""
  return 0
}

# NoobzVPN's traffic counter for USER back to 0 (its "reset" also forgets
# the devices it saw, and its own quota counts from there). When NoobzVPN is
# down or refuses, the user is listed in NZ_RESET_PENDING and xp-noobz tries
# again every minute. The panel counts NoobzVPN's traffic as differences
# (xp-noobz), so a late reset never brings old traffic back.
NZ_RESET_PENDING="${AS_ETC}/noobz-reset-pending"
_nz_pending_del() {
  [[ -f "$NZ_RESET_PENDING" ]] || return 0
  local tmp; tmp=$(mktemp "${NZ_RESET_PENDING}.XXXXXX") || return 1
  grep -vxF -- "$1" "$NZ_RESET_PENDING" >"$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$NZ_RESET_PENDING"
}
_nz_reset_usage() {
  nz_installed || return 0
  if nz_running && nz_cli reset "$1" >/dev/null 2>&1; then
    _nz_pending_del "$1"; return 0
  fi
  grep -qxF -- "$1" "$NZ_RESET_PENDING" 2>/dev/null || ( umask 077; printf '%s\n' "$1" >>"$NZ_RESET_PENDING" )
  warn "NoobzVPN did not reset its counter for '$1' now; it is retried every minute" >&2
  return 0
}

# nz_renew PROTO USER DAYS [QUOTA_GB]: prints the new expiry (epoch). Like
# xr_renew: a new period with the traffic used reset; an expired, IP-locked
# or quota-locked account is active again, one locked by the operator not.
nz_renew() { acc_locked _nz_renew "$@"; }
_nz_renew() {
  local proto="$1" user="$2" days="$3" quota="${4:-}" cur now base new qsql=""
  nz_proto_ok "$proto" || return 1
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  if [[ -n "$quota" ]]; then
    [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
    qsql=", quota_bytes=$(( 10#$quota * NZ_GB ))"
  fi
  cur=$(db_get_field "$proto" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  db_exec "UPDATE accounts SET used_bytes=0${qsql},
             note=CASE WHEN note='locked' THEN note ELSE '' END
           WHERE protocol='${NZ_PROTO}' AND username='$(sql_escape "$user")'
             AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_set_expired "$proto" "$user" "$new" || { err "database update failed" >&2; return 1; }
  _nz_reset_usage "$user"
  nz_sync >&2 || err "the new expiry is saved, but NoobzVPN did not take it; run: noobz-sync" >&2
  db_audit "renew" "$proto" "$user" "+$((10#$days))d${quota:+ quota=${quota}GB}"
  echo "$new"
  return 0
}

_nz_row() {
  db_query "SELECT status, note, expired_at FROM accounts WHERE protocol='${NZ_PROTO}'
              AND username='$(sql_escape "$1")' AND status!='deleted';" $'\x1f'
}

nz_lock() { acc_locked _nz_lock "$@"; }
_nz_lock() {
  local proto="$1" user="$2" row st
  nz_proto_ok "$proto" || return 1
  row=$(_nz_row "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ _ <<<"$row"
  [[ "$st" == "expired" ]] && { err "account has expired" >&2; return 1; }
  db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE protocol='${NZ_PROTO}' AND username='$(sql_escape "$user")'
             AND status IN ('active','suspended');" || return 1
  nz_sync || { err "locked in the database, but NoobzVPN did not take it; run: noobz-sync" >&2; return 1; }
  db_audit "lock" "$proto" "$user" ""
}

nz_unlock() { acc_locked _nz_unlock "$@"; }
_nz_unlock() {
  local proto="$1" user="$2" row st exp
  nz_proto_ok "$proto" || return 1
  row=$(_nz_row "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ exp <<<"$row"
  if [[ "$st" == "expired" || ! "$exp" =~ ^[0-9]{1,12}$ ]] || (( 10#$exp <= $(date +%s) )); then
    err "account has expired; renew it instead" >&2; return 1
  fi
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE protocol='${NZ_PROTO}' AND username='$(sql_escape "$user")'
             AND status='suspended';" || return 1
  nz_sync || { err "unlocked in the database, but NoobzVPN did not take it; run: noobz-sync" >&2; return 1; }
  db_audit "unlock" "$proto" "$user" ""
}

nz_set_secret() { acc_locked _nz_set_secret "$@"; }
_nz_set_secret() {
  local proto="$1" user="$2" secret="$3" old
  nz_proto_ok "$proto" || return 1
  valid_password "$secret" || { err "invalid password" >&2; return 8; }
  # NoobzVPN's CLI takes it as "-p PASS": one starting with "-" reads as an option.
  [[ "$secret" == -* ]] && { err "a NoobzVPN password cannot start with '-'" >&2; return 8; }
  old=$(db_get_field "$proto" "$user" "secret")
  [[ -n "$old" ]] && db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  [[ "$old" == "$secret" ]] && return 0
  db_exec "UPDATE accounts SET secret='$(sql_escape "$secret")', updated_at=strftime('%s','now')
           WHERE protocol='${NZ_PROTO}' AND username='$(sql_escape "$user")'
             AND status!='deleted';" || return 1
  if ! nz_sync; then
    db_exec "UPDATE accounts SET secret='$(sql_escape "$old")' WHERE protocol='${NZ_PROTO}'
               AND username='$(sql_escape "$user")' AND status!='deleted';"
    nz_sync >/dev/null 2>&1
    err "NoobzVPN did not take the new password; nothing changed" >&2; return 1
  fi
  db_audit "modify" "$proto" "$user" "secret"
}

# nz_set_limitip PROTO USER|"*" N: NoobzVPN's device limit.
nz_set_limitip() { acc_locked _nz_set_limitip "$@"; }
_nz_set_limitip() {
  local proto="$1" user="$2" n="$3" where
  nz_proto_ok "$proto" || return 1
  [[ "$n" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  where="protocol='${NZ_PROTO}' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET limit_ip=$(( 10#$n )), updated_at=strftime('%s','now') WHERE ${where};" || return 1
  nz_sync || { err "saved, but NoobzVPN did not take it; run: noobz-sync" >&2; return 1; }
  db_audit "limitip" "$proto" "$user" "ip=$(( 10#$n ))"
}

# nz_set_quota PROTO USER|"*" GB RESET(yes|no): 0 GB = unlimited. A quota
# lock is lifted when the account is back under its quota.
nz_set_quota() { acc_locked _nz_set_quota "$@"; }
_nz_set_quota() {
  local proto="$1" user="$2" gb="$3" reset="${4:-no}" where u rc=0
  nz_proto_ok "$proto" || return 1
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  [[ "$reset" == yes || "$reset" == no ]] || { err "reset_bw must be yes or no" >&2; return 1; }
  where="protocol='${NZ_PROTO}' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET quota_bytes=$(( 10#$gb * NZ_GB ))$([[ "$reset" == yes ]] && echo ", used_bytes=0"),
             updated_at=strftime('%s','now') WHERE ${where};" || return 1
  if [[ "$reset" == yes ]]; then
    while IFS= read -r u; do
      [[ -n "$u" ]] && { _nz_reset_usage "$u" || rc=1; }
    done < <(db_query "SELECT username FROM accounts WHERE ${where};")
  fi
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE ${where} AND status='suspended' AND note='quota'
             AND (quota_bytes=0 OR used_bytes < quota_bytes) AND expired_at > strftime('%s','now');"
  nz_sync || { err "saved, but NoobzVPN did not take it; run: noobz-sync" >&2; return 1; }
  db_audit "quota" "$proto" "$user" "${gb}GB reset=${reset}"
  return $rc
}

# ---- DISPLAY ----
nz_print_cli() {
  local user="$1" secret="$2" ip_disp="$3" exp_disp="$4" title="$5" quota="${6:-0}"
  local d sip
  d=$(get_domain); sip=$(get_ip)
  ui_header "$title"
  ui_kv "Username"  "$user" "$CYAN"
  ui_kv "Password"  "$secret" "$CYAN"
  ui_kv "Host"      "$d"
  ui_kv "IP"        "$sip"
  ui_kv "Port TCP"  "$(nz_port_tcp)"
  ui_kv "Port SSL"  "$(nz_port_ssl)"
  ui_kv "Devices"   "$ip_disp"
  ui_kv "Quota"     "$([[ "$quota" == 0 ]] && echo Unlimited || echo "${quota} GB")"
  ui_kv "Expired"   "$exp_disp"
  ui_rule
  echo -e " ${WHITE}App: NoobzVPN (Play Store). Server = host or IP, port TCP"
  echo -e " (plain) or SSL (TLS), then username and password.${NC}"
  ui_foot
}

nz_tg_text() {
  local user="$1" secret="$2" ip_disp="$3" exp_disp="$4" title="$5" quota="${6:-0}"
  cat <<EOF
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>      ⊹ ${title} ⊹</b>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
<b>Username :</b> <code>$(html_escape "$user")</code>
<b>Password :</b> <code>$(html_escape "$secret")</code>
<b>Host     :</b> <code>$(html_escape "$(get_domain)")</code>
<b>Port TCP :</b> <code>$(nz_port_tcp)</code>
<b>Port SSL :</b> <code>$(nz_port_ssl)</code>
<b>Devices  :</b> <code>${ip_disp}</code>
<b>Quota    :</b> <code>$([[ "$quota" == 0 ]] && echo Unlimited || echo "${quota} GB")</code>
<b>Expired  :</b> <code>${exp_disp}</code>
<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>
EOF
}
