#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SQLite3 database access layer for SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -n "${__AS_DB_LOADED:-}" ]] && return 0
__AS_DB_LOADED=1

[[ -n "${__AS_COMMON_LOADED:-}" ]] || . "$(dirname "${BASH_SOURCE[0]}")/common.sh"

AS_SQLITE_TIMEOUT=8000
# Every protocol an account row may have. A database made by an older
# version allows fewer; db_migrate_protocols rebuilds its table once.
AS_PROTOCOLS_SQL="'ssh','vmess','vless','trojan','shadowsocks','noobzvpn','wireguard'"

# The SQL goes to sqlite3 on stdin, not as an argument: it can hold a
# customer's password, and any local user can read a command line in /proc.
# -bail stops at the first failed statement, as an argument did (on stdin
# sqlite3 would carry on, and a COMMIT after a failed UPDATE would run).
db_exec() {
  local sql="$1"
  if [[ -n "$sql" ]]; then
    printf '%s\n' "$sql" | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB"
  else
    sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB"
  fi
}

db_query() {
  local sql="$1" sep="${2:-|}"
  printf '%s\n' "$sql" | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" -separator "$sep" "$AS_DB"
}

sql_escape() { printf "%s" "$1" | sed "s/'/''/g"; }

db_init() {
  mkdir -p "$AS_ETC"
  chmod 700 "$AS_ETC" 2>/dev/null
  db_exec "
PRAGMA journal_mode=WAL;
PRAGMA foreign_keys=ON;

CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS accounts (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  protocol     TEXT NOT NULL CHECK (protocol IN (${AS_PROTOCOLS_SQL})),
  username     TEXT NOT NULL,
  secret       TEXT NOT NULL,                 -- password, or UUID (vmess/vless)
  quota_bytes  INTEGER NOT NULL DEFAULT 0,    -- 0 = unlimited
  used_bytes   INTEGER NOT NULL DEFAULT 0,
  limit_ip     INTEGER NOT NULL DEFAULT 0,    -- 0 = unlimited
  expired_at   INTEGER NOT NULL,              -- unix epoch
  status       TEXT NOT NULL DEFAULT 'active'
                 CHECK (status IN ('active','suspended','expired','deleted')),
  created_at   INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  updated_at   INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  note         TEXT NOT NULL DEFAULT '',
  UNIQUE (protocol, username)
);

CREATE INDEX IF NOT EXISTS idx_accounts_proto_status ON accounts(protocol,status);
CREATE INDEX IF NOT EXISTS idx_accounts_expired ON accounts(expired_at);

-- WireGuard: the address and keys of each account (lib/wg.sh). The
-- client's private key is accounts.secret.
CREATE TABLE IF NOT EXISTS wg_peers (
  username  TEXT PRIMARY KEY,
  ip        TEXT NOT NULL UNIQUE,
  pubkey    TEXT NOT NULL,
  psk       TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS audit_log (
  id        INTEGER PRIMARY KEY AUTOINCREMENT,
  ts        INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  actor     TEXT NOT NULL DEFAULT 'system',
  action    TEXT NOT NULL,
  protocol  TEXT,
  username  TEXT,
  detail    TEXT NOT NULL DEFAULT ''
);

INSERT OR IGNORE INTO meta(key,value) VALUES ('schema_version','1');
" >/dev/null 2>&1
  db_migrate_protocols
  chmod 600 "$AS_DB" 2>/dev/null
  [[ -f "${AS_DB}-wal" ]] && chmod 600 "${AS_DB}-wal" 2>/dev/null
  [[ -f "${AS_DB}-shm" ]] && chmod 600 "${AS_DB}-shm" 2>/dev/null
}

# SQLite cannot change a CHECK constraint in place: copy the rows into a
# table with the new one, in one transaction, so a failure changes nothing.
# Two processes racing here both rebuild; the second copy is identical.
db_migrate_protocols() {
  local sql
  local p missing=0
  sql=$(db_query "SELECT sql FROM sqlite_master WHERE type='table' AND name='accounts';" 2>/dev/null) || return 0
  [[ -n "$sql" ]] || return 0
  # Any protocol of this version the table does not allow yet.
  for p in ${AS_PROTOCOLS_SQL//,/ }; do [[ "$sql" == *"$p"* ]] || missing=1; done
  (( missing )) || return 0
  # -bail: without it sqlite3 carries on after a failed statement, and the
  # DROP TABLE would run even if the copy had failed.
  sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB" "
BEGIN IMMEDIATE;
DROP TABLE IF EXISTS accounts_v2;
CREATE TABLE accounts_v2 (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  protocol     TEXT NOT NULL CHECK (protocol IN (${AS_PROTOCOLS_SQL})),
  username     TEXT NOT NULL,
  secret       TEXT NOT NULL,
  quota_bytes  INTEGER NOT NULL DEFAULT 0,
  used_bytes   INTEGER NOT NULL DEFAULT 0,
  limit_ip     INTEGER NOT NULL DEFAULT 0,
  expired_at   INTEGER NOT NULL,
  status       TEXT NOT NULL DEFAULT 'active'
                 CHECK (status IN ('active','suspended','expired','deleted')),
  created_at   INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  updated_at   INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  note         TEXT NOT NULL DEFAULT '',
  UNIQUE (protocol, username)
);
INSERT INTO accounts_v2 (id, protocol, username, secret, quota_bytes, used_bytes,
                         limit_ip, expired_at, status, created_at, updated_at, note)
  SELECT id, protocol, username, secret, quota_bytes, used_bytes,
         limit_ip, expired_at, status, created_at, updated_at, note FROM accounts;
DROP TABLE accounts;
ALTER TABLE accounts_v2 RENAME TO accounts;
CREATE INDEX IF NOT EXISTS idx_accounts_proto_status ON accounts(protocol,status);
CREATE INDEX IF NOT EXISTS idx_accounts_expired ON accounts(expired_at);
INSERT OR REPLACE INTO meta(key,value) VALUES ('schema_version','3');
COMMIT;" >/dev/null 2>&1 || echo "db: could not extend the protocol list of ${AS_DB}" >&2
}

db_audit() {
  # AS_ACTOR names the caller in the log (the HTTP API sets "api").
  local action="$1" proto="$2" user="$3" detail="$4" actor="${5:-${AS_ACTOR:-$(whoami)}}"
  db_exec "INSERT INTO audit_log(actor,action,protocol,username,detail)
           VALUES ('$(sql_escape "$actor")','$(sql_escape "$action")',
                   '$(sql_escape "$proto")','$(sql_escape "$user")',
                   '$(sql_escape "$detail")');"
}

db_account_exists() {
  local proto="$1" user="$2"
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts
                WHERE protocol='$(sql_escape "$proto")'
                  AND username='$(sql_escape "$user")'
                  AND status!='deleted';")
  [[ "$c" -gt 0 ]]
}

# SSH passwords only: ZiVPN logs in by password alone, so two SSH accounts
# must not share one. An Xray UUID or password is a different namespace.
db_secret_in_use() {
  local secret="$1"
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts
                WHERE protocol='ssh' AND secret='$(sql_escape "$secret")' AND status!='deleted';")
  [[ "$c" -gt 0 ]]
}

# The numeric fields go into the SQL unquoted: refuse anything else.
db_insert_account() {
  [[ "$4" =~ ^[0-9]+$ && "$5" =~ ^[0-9]+$ && "$6" =~ ^[0-9]+$ ]] || return 1
  db_exec "INSERT INTO accounts(protocol,username,secret,quota_bytes,limit_ip,expired_at,status)
           VALUES ('$(sql_escape "$1")','$(sql_escape "$2")','$(sql_escape "$3")',
                   $4, $5, $6, 'active');"
}

# Drop the row of a deleted account so the name can be used again.
db_purge_deleted() {
  db_exec "DELETE FROM accounts WHERE protocol='$(sql_escape "$1")'
             AND username='$(sql_escape "$2")' AND status='deleted';"
}

db_get_field() {
  local proto="$1" user="$2" field="$3"
  db_query "SELECT ${field} FROM accounts
            WHERE protocol='$(sql_escape "$proto")'
              AND username='$(sql_escape "$user")'
              AND status!='deleted' LIMIT 1;"
}

db_set_status() {
  local proto="$1" user="$2" status="$3"
  db_exec "UPDATE accounts SET status='$(sql_escape "$status")',
             updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")'
             AND username='$(sql_escape "$user")';"
}

# A renewal makes the account active again, except one the operator locked
# (note 'locked'): that stays suspended until it is unlocked.
db_set_expired() {
  local proto="$1" user="$2" epoch="$3"
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  db_exec "UPDATE accounts SET expired_at=${epoch},
             status=CASE WHEN note='locked' THEN 'suspended' ELSE 'active' END,
             updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")'
             AND username='$(sql_escape "$user")';"
}
