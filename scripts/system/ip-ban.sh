#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Anti-abuse: automatic and manual IP bans, a connection-flood
#              guard and an outgoing SMTP block (nftables table inet nadia_ban)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# Usage: ip-ban install              units + table (installer, menu-update); safe to re-run
#        ip-ban apply                load the table and the saved bans (boot, nftables reload)
#        ip-ban scan [--dry-run]     ban password guessers (timer, every minute)
#        ip-ban ban ADDR MINUTES     MINUTES 0 = permanent; ADDR an IP, or a CIDR (permanent)
#        ip-ban unban ADDR
#        ip-ban list                 "ADDR SECONDS_LEFT|perm SOURCE", one per line
#        ip-ban allow ADDR | disallow ADDR | allowlist
#        ip-ban set KEY VALUE        see CFG below
#        ip-ban status
#        ip-ban uninstall
#
# Who is banned automatically: an address with MAX_TRIES failed passwords
# within FIND_MIN minutes on OpenSSH or Dropbear, counting only attempts on
# accounts that exist and are no customer's: root above all (the names of
# customers, now and before, are kept in ${NAMES}). A customer who mistypes
# the password or the username ("Budi" for "budi": no such account), or
# whose app keeps retrying an expired or deleted account, is never counted:
# customers of one mobile operator often share one public address (CGNAT).
# Guesses at names that do not exist cannot succeed and are not counted
# either. The address is read from the end of a log line, which the client
# cannot shape: the username before it can hold spaces and a fake "from
# <someone else>". IPv6 is counted and banned per /64 (one attacker holds a
# whole /64). An automatic ban closes the SSH and Dropbear ports only, so
# anyone else behind the same address keeps every other service; a manual
# ban closes everything. A second automatic ban within 24 hours lasts
# REPEAT_MIN; an unban forgets the earlier ones.
# Root password logins that come from this server itself (Squid on 3128
# passing CONNECT to port 22, a customer's SSH tunnel to 127.0.0.1:22) show
# this server's address, which is never banned: OpenSSH refuses root
# passwords from those addresses and from the OpenVPN/WireGuard customers'
# subnets (${SSHD_DROPIN}; a key still works), so such guessing gets nowhere.
# The same file limits customers to tunnels (no listening ports, no Unix
# socket forwarding), and systemd's local sshd socket is masked.
# Never banned: loopback and private addresses, this server's own, the allow
# list, the website API's allowed single addresses (not its networks: one
# "0.0.0.0/0" there would switch every ban off), addresses root logged in
# from in the last 30 days (kept in ${ADMINS}: the journal holds less) or is
# logged in from now (who), and Cloudflare (CDN customers all come from its
# addresses). A ban or unban starts the count
# again: the failures logged before it are not counted a second time. Customers behind HAProxy or ssh-ws reach Dropbear from
# 127.0.0.1: their failures cannot be told apart and are not counted.
#
# Bans live in the kernel (nftables sets with a timeout, so nothing runs to
# lift them) and in ${BANS} for reboots. The flood guard drops new TCP
# connections from one address beyond FLOOD_RATE a second (a burst of three
# times that passes): a flood is cut, a busy app never reaches it. The SMTP
# block refuses outgoing connections to port 25, the usual reason a VPS
# provider suspends a VPN server (spam sent through it).
# ========================================================
. /usr/local/sbin/lib/common.sh
require_root

SELF="/usr/local/sbin/ip-ban"
TABLE="nadia_ban"
CONF="${AS_ETC}/ip-ban.conf"
BANS="${AS_ETC}/ip-ban.list"      # ADDR EXPIRY (epoch, 0 = permanent) SOURCE
HIST="${AS_ETC}/ip-ban.hist"      # ADDR EPOCH, one line per automatic ban (24 h)
ALLOW="${AS_ETC}/ip-ban.allow"    # an IP or CIDR per line
NAMES="${AS_ETC}/ip-ban.names"    # every customer username seen (never counted)
SINCE="${AS_ETC}/ip-ban.since"    # ADDR EPOCH: failures before it are not counted again
ADMINS="${AS_ETC}/ip-ban.admins"  # ADDR EPOCH: root logins, kept 30 days
TRUSTED="/run/ip-ban.trusted"     # admin addresses, rebuilt every 30 minutes
LOCK="/run/ip-ban.lock"
UNIT="/etc/systemd/system/nadia-ipban.service"
SCAN_UNIT="/etc/systemd/system/nadia-ipban-scan.service"
SCAN_TIMER="/etc/systemd/system/nadia-ipban-scan.timer"
NFT_DROPIN="/etc/systemd/system/nftables.service.d/nadia-ipban.conf"
API_ALLOW="/etc/nadia-api/allow"
SSHD_DROPIN="/etc/ssh/sshd_config.d/90-nadia-guard.conf"
OLD_DROPIN="/etc/ssh/sshd_config.d/90-nadia-local-root.conf"   # its name before
UNIX_SOCK_UNIT="sshd-unix-local.socket"

# Settings: name -> default, and the range accepted.
declare -A CFG=([AUTO]=1 [MAX_TRIES]=5 [FIND_MIN]=10 [BAN_MIN]=15 [REPEAT_MIN]=1440
                [FLOOD]=1 [FLOOD_RATE]=200 [SMTP]=1)
declare -A CFG_MIN=([AUTO]=0 [MAX_TRIES]=2 [FIND_MIN]=1 [BAN_MIN]=1 [REPEAT_MIN]=1
                    [FLOOD]=0 [FLOOD_RATE]=20 [SMTP]=0)
declare -A CFG_MAX=([AUTO]=1 [MAX_TRIES]=100 [FIND_MIN]=1440 [BAN_MIN]=525600 [REPEAT_MIN]=525600
                    [FLOOD]=1 [FLOOD_RATE]=10000 [SMTP]=1)

# Cloudflare's published ranges (www.cloudflare.com/ips-v4, ips-v6).
CDN4="173.245.48.0/20, 103.21.244.0/22, 103.22.200.0/22, 103.31.4.0/22, 141.101.64.0/18,
      108.162.192.0/18, 190.93.240.0/20, 188.114.96.0/20, 197.234.240.0/22, 198.41.128.0/17,
      162.158.0.0/15, 104.16.0.0/13, 104.24.0.0/14, 172.64.0.0/13, 131.0.72.0/22"
CDN6="2400:cb00::/32, 2606:4700::/32, 2803:f800::/32, 2405:b500::/32, 2405:8100::/32,
      2a06:98c0::/29, 2c0f:f248::/32"

# The key "=" value file is parsed, never sourced: only known names and
# plain numbers within range are taken.
load_conf() {
  local k v
  [[ -f "$CONF" ]] || return 0
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^[A-Z_]{1,12}$ && -n "${CFG[$k]+x}" && "$v" =~ ^[0-9]{1,6}$ ]] || continue
    v=$((10#$v))
    (( v >= CFG_MIN[$k] && v <= CFG_MAX[$k] )) && CFG[$k]=$v
  done <"$CONF"
}

save_conf() {
  local k tmp
  tmp=$(mktemp "${CONF}.XXXXXX") || return 1
  for k in AUTO MAX_TRIES FIND_MIN BAN_MIN REPEAT_MIN FLOOD FLOOD_RATE SMTP; do
    printf '%s=%s\n' "$k" "${CFG[$k]}"
  done >"$tmp"
  chmod 644 "$tmp"; mv -f "$tmp" "$CONF"
}

# Address checks in one small Python program (ipaddress handles IPv6, CIDR
# and ranges properly). Modes:
#   norm ADDR      -> "FAMILY ADDR GLOBAL": FAMILY 4, 6, 4n or 6n (a network)
#   collapse       stdin: addresses/networks, junk ignored -> "4 NET" / "6 NET"
#   filter FILE    stdin: "ADDR COUNT" -> the lines whose ADDR is a public
#                  address outside every network listed in FILE
#   events FILE SINCEFILE   see below; exact ADDR   no host bits set
ipy() {
  python3 -I -c '
import ipaddress, sys

def parse(s):
    s = s.strip().strip("()[]")
    if not s:
        return None
    try:
        if "/" in s:
            n = ipaddress.ip_network(s, strict=False)
        else:
            n = ipaddress.ip_network(ipaddress.ip_address(s))
    except ValueError:
        return None
    if n.version == 6 and n.prefixlen >= 96 and n.network_address.ipv4_mapped:
        a = n.network_address.ipv4_mapped
        n = ipaddress.ip_network(f"{a}/{n.prefixlen - 96}", strict=False)
    return n

mode = sys.argv[1]
if mode == "norm":
    n = parse(sys.argv[2])
    if n is None:
        sys.exit(1)
    single = n.prefixlen == n.max_prefixlen
    fam = str(n.version) + ("" if single else "n")
    addr = str(n.network_address) if single else str(n)
    print(fam, addr, 1 if n.is_global else 0, n.prefixlen)
elif mode == "collapse":
    # Networks wider than /16 (IPv4) or /48 (IPv6) are dropped: one such
    # line in the allow list would switch the bans off for a whole provider.
    nets = [n for n in (parse(l.split("#")[0]) for l in sys.stdin)
            if n is not None and n.prefixlen >= (16 if n.version == 4 else 48)]
    for v in (4, 6):
        for n in ipaddress.collapse_addresses(x for x in nets if x.version == v):
            print(v, n)
elif mode == "hosts":
    # stdin lines -> the single addresses among them (networks dropped)
    for l in sys.stdin:
        n = parse(l.split("#")[0])
        if n is not None and n.prefixlen == n.max_prefixlen:
            print(n.network_address)
elif mode == "overlap":
    # exit 0 when the network argv[3] overlaps a network listed in argv[2]
    n = parse(sys.argv[3])
    with open(sys.argv[2]) as f:
        prot = [x for x in (parse(l.split("#")[0]) for l in f) if x is not None]
    sys.exit(0 if n is not None and any(n.version == x.version and n.overlaps(x) for x in prot) else 1)
elif mode == "inside":
    # stdin addresses -> the single addresses among them inside network argv[2]
    net = parse(sys.argv[2])
    for l in sys.stdin:
        n = parse(l.split("#")[0])
        if net is not None and n is not None and n.prefixlen == n.max_prefixlen \
           and n.version == net.version and n.network_address in net:
            print(l.split()[0])
elif mode == "net64":
    # argv[2] an IPv6 address -> its /64 (nothing for anything else)
    n = parse(sys.argv[2])
    if n is not None and n.version == 6 and n.prefixlen == 128:
        print(ipaddress.ip_network(f"{n.network_address}/64", strict=False))
elif mode == "exact":
    # exit 0 when argv[2] is an address, or a network with no host bits set
    try:
        ipaddress.ip_network(sys.argv[2].strip(), strict=True)
    except ValueError:
        sys.exit(1)
elif mode == "events":
    # stdin "ADDR EPOCH", one failed login each; argv[2] the protected list,
    # argv[3] the SINCE file -> "KEY COUNT". KEY: an IPv4 address or an IPv6
    # /64. Only public addresses, none in or overlapping a protected entry,
    # and no failure from before the SINCE time of the key or the address.
    with open(sys.argv[2]) as f:
        prot = [n for n in (parse(l.split("#")[0]) for l in f) if n is not None]
    since = {}
    try:
        with open(sys.argv[3]) as f:
            for l in f:
                p = l.split()
                if len(p) == 2 and p[1].isdigit():
                    since[p[0]] = int(p[1])
    except OSError:
        pass
    cnt = {}
    for l in sys.stdin:
        p = l.split()
        if len(p) != 2 or not p[1].isdigit():
            continue
        n = parse(p[0])
        if n is None or n.prefixlen != n.max_prefixlen or not n.is_global:
            continue
        a = n.network_address
        key = str(a) if a.version == 4 else str(ipaddress.ip_network(f"{a}/64", strict=False))
        t = int(p[1])
        if t < since.get(str(a), 0) or t < since.get(key, 0):
            continue
        cnt[key] = cnt.get(key, 0) + 1
    for key, c in cnt.items():
        k = ipaddress.ip_network(key)
        if any(k.version == x.version and k.overlaps(x) for x in prot):
            continue
        print(key, c)
elif mode == "filter":
    prot = []
    with open(sys.argv[2]) as f:
        prot = [n for n in (parse(l.split("#")[0]) for l in f) if n is not None]
    for l in sys.stdin:
        p = l.split()
        if len(p) != 2:
            continue
        n = parse(p[0])
        if n is None or n.prefixlen != n.max_prefixlen or not n.is_global:
            continue
        a = n.network_address
        if any(a.version == x.version and a in x for x in prot):
            continue
        print(a, p[1])
' "$@"
}

lock() { exec 9>"$LOCK"; flock -w 60 9 || { err "ip-ban is busy (${LOCK})."; exit 1; }; }

table_loaded() { nft list table inet "$TABLE" >/dev/null 2>&1; }

rules() {
  local rate="${CFG[FLOOD_RATE]}" burst=$(( CFG[FLOOD_RATE] * 3 ))
  cat <<EOF
table inet ${TABLE}
delete table inet ${TABLE}
table inet ${TABLE} {
  set allow4 { type ipv4_addr; flags interval; auto-merge; }
  set allow6 { type ipv6_addr; flags interval; auto-merge; }
  set cdn4 { type ipv4_addr; flags interval; elements = { ${CDN4} } }
  set cdn6 { type ipv6_addr; flags interval; elements = { ${CDN6} } }
  set ban4 { type ipv4_addr; flags timeout; }
  set ban6 { type ipv6_addr; flags timeout; }
  set net4 { type ipv4_addr; flags interval; }
  set net6 { type ipv6_addr; flags interval; }
  set sban4 { type ipv4_addr; flags timeout; }
  set sban6 { type ipv6_addr; flags interval, timeout; }
  set sshports { type inet_service; }
  set flood4 { type ipv4_addr; size 65535; flags dynamic, timeout; timeout 1m; }
  set flood6 { type ipv6_addr; size 65535; flags dynamic, timeout; timeout 1m; }
  chain input {
    type filter hook input priority filter - 20; policy accept;
    iif "lo" accept
    ip saddr @allow4 accept
    ip6 saddr @allow6 accept
    ip saddr @cdn4 accept
    ip6 saddr @cdn6 accept
    ip saddr @ban4 counter drop
    ip saddr @net4 counter drop
    ip6 saddr @ban6 counter drop
    ip6 saddr @net6 counter drop
    ip saddr @sban4 tcp dport @sshports tcp flags & (fin | syn | rst | ack) == syn counter drop
    ip6 saddr @sban6 tcp dport @sshports tcp flags & (fin | syn | rst | ack) == syn counter drop
EOF
  if (( CFG[FLOOD] )); then
    cat <<EOF
    tcp flags & (fin | syn | rst | ack) == syn add @flood4 { ip saddr limit rate over ${rate}/second burst ${burst} packets } counter drop comment "flood"
    tcp flags & (fin | syn | rst | ack) == syn add @flood6 { ip6 saddr & ffff:ffff:ffff:ffff:: limit rate over ${rate}/second burst ${burst} packets } counter drop comment "flood"
EOF
  fi
  cat <<EOF
  }
  chain output {
    type filter hook output priority filter - 20; policy accept;
EOF
  (( CFG[SMTP] )) && echo '    oif != "lo" tcp dport 25 counter reject with tcp reset comment "smtp"'
  cat <<EOF
  }
}
EOF
}

# nft statements re-adding the saved bans that have not run out.
saved_elements() {
  local now a exp src fam addr glob plen left
  now=$(date +%s)
  [[ -f "$BANS" ]] || return 0
  local set
  while read -r a exp src; do
    [[ "$exp" =~ ^[0-9]{1,12}$ ]] || continue
    read -r fam addr glob plen < <(ipy norm "$a") || continue
    [[ -n "$fam" ]] || continue
    # An automatic IPv6 ban saved by an older version names one address:
    # banned as its /64, as now (one address in the set would block that).
    if [[ "${src:-}" == auto && "$fam" == 6 ]]; then
      addr=$(ipy net64 "$addr"); [[ -n "$addr" ]] || continue; fam=6n
    fi
    set=$(set_of "$fam" "${src:-manual}"); [[ -n "$set" ]] || continue
    if (( exp == 0 )); then
      echo "add element inet ${TABLE} ${set} { ${addr} }"
    elif (( exp > now )); then
      left=$(( exp - now ))
      [[ "$set" != net* ]] && echo "add element inet ${TABLE} ${set} { ${addr} timeout ${left}s }"
    fi
  done <"$BANS"
}

# set_of FAMILY [SOURCE]: the set a ban goes in. Automatic bans close the
# SSH ports only (sban4, sban6: IPv6 per /64); manual ones close everything.
set_of() {
  if [[ "${2:-manual}" == auto ]]; then
    case "$1" in 4) echo sban4 ;; 6|6n) echo sban6 ;; esac
  else
    case "$1" in 4) echo ban4 ;; 6) echo ban6 ;; 4n) echo net4 ;; 6n) echo net6 ;; esac
  fi
}
# Every set an address or network of FAMILY may be in.
sets_for() { case "$1" in 4) echo ban4 sban4 net4 ;; 6) echo ban6 sban6 net6 ;; 4n) echo net4 ;; 6n) echo net6 sban6 ;; esac; }

# The ports an automatic ban closes: OpenSSH's and Dropbear's, from their
# configuration (at boot they may not listen yet) and from what listens
# now, and always 22. One transaction: the set is never empty.
ssh_ports() {
  {
    echo 22
    sshd -T 2>/dev/null | awk '$1 == "port" {print $2}'
    grep -h '^ExecStart=.*dropbear' /etc/systemd/system/dropbear.service 2>/dev/null \
      | grep -oE '(^| )-p +[^ ]+' | awk '{ n = split($NF, p, ":"); print p[n] }'
    ss -Htlnp 2>/dev/null | awk '/"(sshd|dropbear)"/ { n = split($4, p, ":"); print p[n] }'
  } | awk '/^[0-9]+$/ && $1 + 0 > 0 && $1 + 0 < 65536 { print $1 + 0 }' | sort -un | paste -sd, -
}
ssh_ports_elements() {
  echo "flush set inet ${TABLE} sshports"
  echo "add element inet ${TABLE} sshports { $(ssh_ports) }"
}

# Admin addresses: logged in as root now (who), or a root login in the last
# 30 days. The journal may keep only days, so every address seen is kept
# with its last time in ${ADMINS}. Rebuilt at most every 30 minutes.
trusted_refresh() {
  [[ -f "$TRUSTED" && -n "$(find "$TRUSTED" -mmin -30 2>/dev/null)" ]] && return 0
  local now; now=$(date +%s)
  {
    # Root's own sessions only: on systemd systems "who" lists logind
    # sessions, and every customer's OpenSSH tunnel is one. Last field
    # "(ADDR)".
    who 2>/dev/null | awk -v now="$now" '$1 == "root" {a = $NF; gsub(/[()]/, "", a); print a, now}'
    # short-unix "EPOCH HOST IDENT[PID]: msg". OpenSSH: "... from ADDR port
    # P"; Dropbear: "... from ADDR:PORT".
    journalctl -q -t sshd -t sshd-session -t dropbear --since "-30 days" -o short-unix --no-pager \
      --grep "^(Accepted [a-z-]+ for root from |Password auth succeeded for 'root' from )" 2>/dev/null \
      | awk '/^[0-9]+\.[0-9]+ / { t = $1; sub(/\..*/, "", t)
               if ($4 == "Accepted") { for (i = 5; i < NF; i++) if ($i == "from") { print $(i + 1), t; break } }
               else { a = $NF; sub(/:[0-9]+$/, "", a); gsub(/[][]/, "", a); print a, t } }'
    [[ -f "$ADMINS" ]] && cat "$ADMINS"
  } | awk -v cut=$(( now - 30 * 86400 )) '
        (($1 ~ /^[0-9.]+$/ && $1 ~ /\./) || ($1 ~ /^[0-9A-Fa-f:]+$/ && $1 ~ /:.*:/)) && length($1) <= 45 \
          && $2 ~ /^[0-9]{9,11}$/ && $2 + 0 > cut { if ($2 + 0 > m[$1] + 0) m[$1] = $2 }
        END { for (a in m) print a, m[a] }' | sort >"${ADMINS}.new" 2>/dev/null
  chmod 600 "${ADMINS}.new" 2>/dev/null
  if cmp -s "${ADMINS}.new" "$ADMINS"; then rm -f "${ADMINS}.new"; else mv -f "${ADMINS}.new" "$ADMINS"; fi
  awk '{print $1}' "$ADMINS" 2>/dev/null | sort -u >"${TRUSTED}.new"
  cmp -s "${TRUSTED}.new" "$TRUSTED" || TRUSTED_CHANGED=1
  mv -f "${TRUSTED}.new" "$TRUSTED"
}
TRUSTED_CHANGED=0

# Every address that is never banned (networks allowed), one per line.
protected() {
  # This server's own addresses, not their subnets (other customers of the
  # provider live there).
  ip -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'
  [[ -f "$ALLOW" ]] && cat "$ALLOW"
  [[ -f "$API_ALLOW" ]] && ipy hosts <"$API_ALLOW"
  cat "$TRUSTED" 2>/dev/null
  tr ',' '\n' <<<"${CDN4}, ${CDN6}"
}

# The allow sets: the allow list and the admins' addresses. Not the API list
# (see the header); its single addresses are only never banned.
allow_elements() {
  local fam net
  local -a a4=() a6=()
  while read -r fam net; do
    case "$fam" in 4) a4+=("$net") ;; 6) a6+=("$net") ;; esac
  done < <({ [[ -f "$ALLOW" ]] && cat "$ALLOW"; cat "$TRUSTED" 2>/dev/null; } | ipy collapse)
  echo "flush set inet ${TABLE} allow4"
  echo "flush set inet ${TABLE} allow6"
  (( ${#a4[@]} )) && echo "add element inet ${TABLE} allow4 { $(IFS=,; echo "${a4[*]}") }"
  (( ${#a6[@]} )) && echo "add element inet ${TABLE} allow6 { $(IFS=,; echo "${a6[*]}") }"
  return 0
}

# OpenSSH: customers get tunnels only, and no root password login from
# loopback, this server's own addresses, or the subnets of its OpenVPN/
# WireGuard customers (tun*, wg*: private addresses, never banned). Checked
# every scan; rewritten only when something changed, and sshd reloaded
# (sessions stay) only when "sshd -t" accepts the result, otherwise the old
# file is put back.
sshd_local_guard() {
  command -v sshd >/dev/null 2>&1 && [[ -f /etc/ssh/sshd_config ]] || return 0
  grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config || return 0
  local own vpn new old="" legacy="" g
  mkdir -p /run/sshd
  # Root's setting for everyone else decides (this file never matches the
  # address or user asked about). "yes": key only from here, so an admin
  # with a key still gets in through their own tunnel. Anything stricter
  # (key only, forced commands, no) already stops password guessing.
  # sshd unable to answer: nothing is changed.
  g=$(sshd -T -C user=root,host=nadia-check,addr=192.0.2.1,laddr=192.0.2.2,lport=22 2>/dev/null \
        | awk '$1 == "permitrootlogin" {print $2}')
  [[ -n "$g" ]] || return 0
  # Customers (every account but root) get tunnels only. Forwarding to an
  # address (-L, -D: what VPN apps use) stays. Refused: listening ports here
  # (-R: one could take an internal port while Xray restarts), Unix socket
  # forwarding (systemd's local sshd socket logs root in with no address to
  # ban), agent, X11 and tun forwarding.
  new=$(printf '%s\n' "# Nadia VPN SSH Only (ip-ban): customers get tunnels only; no root" \
          "# password login from this server itself. Rewritten by ip-ban." \
          "Match User *,!root" "    AllowTcpForwarding local" "    AllowStreamLocalForwarding no" \
          "    X11Forwarding no" "    AllowAgentForwarding no" "    PermitTunnel no")
  if [[ "$g" == yes ]]; then
    own=$(ip -o addr show scope global 2>/dev/null | grep -v ' temporary' | awk '{sub(/\/.*/, "", $4); print $4}' | sort -u | paste -sd, -)
    vpn=$(ip -o addr show 2>/dev/null | awk '$2 ~ /^(tun|wg)/ {print $4}' | ipy collapse | awk '{print $2}' | paste -sd, -)
    own="${own}${vpn:+${own:+,}${vpn}}"
    new+=$'\n'"Match Address 127.0.0.0/8,::1${own:+,${own}}"$'\n'"    PermitRootLogin prohibit-password"
  fi
  [[ -f "$SSHD_DROPIN" ]] && old=$(cat "$SSHD_DROPIN")
  [[ -f "$OLD_DROPIN" ]] && legacy=$(cat "$OLD_DROPIN")
  [[ "$old" == "$new" && ! -f "$OLD_DROPIN" ]] && return 0
  mkdir -p "${SSHD_DROPIN%/*}"
  printf '%s\n' "$new" >"$SSHD_DROPIN"; chmod 644 "$SSHD_DROPIN"
  rm -f "$OLD_DROPIN"
  if ! sshd -t >/dev/null 2>&1; then
    if [[ -n "$old" ]]; then printf '%s\n' "$old" >"$SSHD_DROPIN"; else rm -f "$SSHD_DROPIN"; fi
    [[ -n "$legacy" ]] && printf '%s\n' "$legacy" >"$OLD_DROPIN"
    warn "sshd refused the new rules; left as they were."
    return 0
  fi
  sshd_reload
  return 0
}

# Reload OpenSSH (it re-reads its config; sessions stay). Not under systemd
# (ssh-guard may start it by hand): HUP to the listener named in its pid
# file, which only the listening daemon writes.
sshd_reload() {
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null && return 0
  local p; p=$(cat /run/sshd.pid 2>/dev/null)
  [[ "$p" =~ ^[0-9]+$ && "$(cat "/proc/${p}/comm" 2>/dev/null)" == sshd ]] && kill -HUP "$p" 2>/dev/null
  return 0
}

apply() {
  load_conf
  command -v nft >/dev/null 2>&1 || { err "nft is missing (apt-get install nftables)."; return 1; }
  trusted_refresh
  local saved allow
  saved=$(saved_elements); allow=$(allow_elements; ssh_ports_elements)
  # One transaction: the table never exists without its bans. Should a
  # saved line be refused, the table loads without them and each is added
  # on its own.
  if ! { rules; printf '%s\n' "$allow" "$saved"; } | nft -f - 2>/dev/null; then
    rules | nft -f - || { err "nftables refused the anti-abuse rules."; return 1; }
    printf '%s\n' "$allow" | nft -f - 2>/dev/null || warn "The allow list or SSH ports could not be loaded."
    local line
    while IFS= read -r line; do
      [[ -n "$line" ]] && { nft "$line" 2>/dev/null || warn "Skipped a saved ban: ${line}"; }
    done <<<"$saved"
  fi
  return 0
}

# Rewrite the saved bans without ADDR (and without those run out), then add
# "ADDR EXPIRY SOURCE" when given.
state_put() {
  local addr="$1" line="${2:-}" now tmp
  now=$(date +%s)
  tmp=$(mktemp "${BANS}.XXXXXX") || return 1
  [[ -f "$BANS" ]] && awk -v a="$addr" -v now="$now" \
    '$1 != a && $2 ~ /^[0-9]+$/ && ($2 == 0 || $2 > now)' "$BANS" >"$tmp"
  [[ -n "$line" ]] && echo "$line" >>"$tmp"
  chmod 600 "$tmp"; mv -f "$tmp" "$BANS"
}

# Failures of ADDR logged before now are not counted any more.
since_put() {
  local addr="$1" now tmp
  now=$(date +%s)
  tmp=$(mktemp "${SINCE}.XXXXXX") || return 1
  [[ -f "$SINCE" ]] && awk -v a="$addr" -v t=$(( now - 86400 )) '$1 != a && $2 ~ /^[0-9]+$/ && $2 > t' "$SINCE" >"$tmp"
  echo "${addr} ${now}" >>"$tmp"
  chmod 600 "$tmp"; mv -f "$tmp" "$SINCE"
}

# ban_addr FAMILY ADDR MINUTES SOURCE
ban_addr() {
  local fam="$1" addr="$2" min="$3" src="$4" set exp=0 s
  set=$(set_of "$fam" "$src"); [[ -n "$set" ]] || return 1
  table_loaded || apply || return 1
  # A manual ban replaces an automatic one; an automatic ban never touches
  # a manual one (the scan skips what any ban covers already).
  if [[ "$src" == auto ]]; then
    nft delete element inet "$TABLE" "$set" "{ ${addr} }" 2>/dev/null
  else
    for s in $(sets_for "$fam"); do nft delete element inet "$TABLE" "$s" "{ ${addr} }" 2>/dev/null; done
  fi
  if (( min > 0 )); then
    nft add element inet "$TABLE" "$set" "{ ${addr} timeout $(( min * 60 ))s }" || return 1
    exp=$(( $(date +%s) + min * 60 ))
  else
    nft add element inet "$TABLE" "$set" "{ ${addr} }" || return 1
  fi
  state_put "$addr" "${addr} ${exp} ${src}"
  since_put "$addr"
  return 0
}

do_ban() {
  local in="$1" min="${2:-}" fam addr glob plen
  [[ "$min" =~ ^[0-9]{1,6}$ ]] && (( 10#$min <= 525600 )) || { err "Minutes: 0 (permanent) to 525600."; return 2; }
  min=$((10#$min))
  read -r fam addr glob plen < <(ipy norm "$in") || true
  [[ -n "${fam:-}" ]] || { err "Not an IP address or network: ${in}"; return 2; }
  [[ "$glob" == 1 ]] || { err "${addr} is a private or reserved address; not banned."; return 2; }
  [[ "$fam" == *n && "$min" -ne 0 ]] && { err "A network can only be banned permanently (0)."; return 2; }
  if [[ "$fam" == *n ]]; then
    # "36.68.10.0/3" is 32.0.0.0/3, an eighth of the internet: refused,
    # with the network it would have been.
    ipy exact "$in" || { err "${in// /} is not a network start (that would be ${addr}); type the network exactly."; return 2; }
    if { [[ "$fam" == 4n ]] && (( plen < 16 )); } || { [[ "$fam" == 6n ]] && (( plen < 32 )); }; then
      err "${addr} is too wide to ban (at most /16 for IPv4, /32 for IPv6)."; return 2
    fi
  fi
  lock
  trusted_refresh
  local why="is on the allow list, the API list, an admin address, this server or Cloudflare; not banned."
  if [[ "$fam" == *n ]]; then
    if ipy overlap <(protected) "$addr"; then err "${addr} covers an address that ${why}"; return 3; fi
  elif [[ -z "$(echo "${addr} 1" | ipy filter <(protected))" ]]; then
    err "${addr} ${why}"; return 3
  fi
  # The admins' addresses in the kernel's allow sets are current before any
  # ban goes in (a network ban could otherwise cover a new one).
  table_loaded || apply || return 1
  allow_elements | nft -f - 2>/dev/null
  ban_addr "$fam" "$addr" "$min" manual || { err "nftables refused ${addr} (overlaps a network already banned?)."; return 1; }
  logger -t ip-ban -p auth.warning "banned ${addr} $( ((min)) && echo "for ${min} min" || echo permanently) (manual)"
  ok "${addr} banned $( ((min)) && echo "for ${min} minutes" || echo permanently)."
}

do_unban() {
  local in="$1" fam addr glob plen
  read -r fam addr glob plen < <(ipy norm "$in") || true
  [[ -n "${fam:-}" ]] || { err "Not an IP address or network: ${in}"; return 2; }
  lock
  local s
  if table_loaded; then
    for s in $(sets_for "$fam"); do nft delete element inet "$TABLE" "$s" "{ ${addr} }" 2>/dev/null; done
  fi
  local keys="$addr" k n64=""
  # A customer reports their own IPv6 address; automatic bans hold its /64.
  if [[ "$fam" == 6 ]]; then
    n64=$(ipy net64 "$addr")
    if [[ -n "$n64" ]]; then
      keys+=" ${n64}"
      table_loaded && nft delete element inet "$TABLE" sban6 "{ ${n64} }" 2>/dev/null
    fi
  fi
  # Lines an older version saved for single addresses of an automatic /64.
  if [[ "$fam" == 6n && -f "$BANS" ]]; then
    while read -r k; do [[ -n "$k" ]] && keys+=" ${k}"; done < <(awk 'NF {print $1}' "$BANS" | ipy inside "$addr")
  fi
  for k in $keys; do
    state_put "$k"
    since_put "$k"
    # Forgiven: a later automatic ban starts again at BAN_MIN.
    if [[ -f "$HIST" ]] && awk -v a="$k" '$1 == a {f = 1} END {exit !f}' "$HIST"; then
      awk -v a="$k" '$1 != a' "$HIST" >"${HIST}.new" && chmod 600 "${HIST}.new" && mv -f "${HIST}.new" "$HIST"
    fi
  done
  logger -t ip-ban -p auth.notice "unbanned ${addr}${n64:+ (and ${n64})}"
  ok "${addr} unbanned${n64:+ (and its network ${n64})}."
  # Still inside a network banned by hand: that ban stays until it is lifted.
  local cover=""
  if table_loaded && [[ "$fam" == 4 || "$fam" == 6 ]]; then
    cover=$(nft get element inet "$TABLE" "net${fam}" "{ ${addr} }" 2>/dev/null \
              | grep -oE '[0-9a-fA-F.:]+/[0-9]+' | head -1)
    [[ -n "$cover" ]] && warn "${addr} is inside the banned network ${cover}: unban that network to let it in."
  fi
  return 0
}

# "ADDR LEFT SOURCE": LEFT in seconds, or "perm". From the kernel (the
# truth), the source from the saved list.
do_list() {
  table_loaded || return 0
  local -A srcof=()
  local a exp src
  if [[ -f "$BANS" ]]; then
    while read -r a exp src; do [[ -n "$a" ]] && srcof[$a]="${src:-manual}"; done <"$BANS"
  fi
  local s
  for s in ban4 ban6 net4 net6 sban4 sban6; do
    nft -j list set inet "$TABLE" "$s" 2>/dev/null | jq -r --arg s "$s" '
      .nftables[] | select(.set) | .set.elem[]? |
      (if type == "object" and has("elem") then
        (.elem.val | if type == "object" then "\(.prefix.addr)/\(.prefix.len)" else tostring end)
          + " " + (if (.elem.expires // 0) > 0 then (.elem.expires | tostring) else "perm" end)
      elif type == "object" and has("prefix") then "\(.prefix.addr)/\(.prefix.len) perm"
      else "\(.) perm" end) + " " + $s'
  done | while read -r a exp s; do
    # The SSH-only sets hold automatic bans only, the others manual ones.
    if [[ "$s" == sban* ]]; then echo "${a} ${exp} auto"; else echo "${a} ${exp} ${srcof[$a]:-manual}"; fi
  done
}

do_allow() {
  local in="$1" fam addr glob plen
  read -r fam addr glob plen < <(ipy norm "$in") || true
  [[ -n "${fam:-}" ]] || { err "Not an IP address or network: ${in}"; return 2; }
  # A network as wide as a whole provider (or 0.0.0.0/0) would switch the
  # bans and the flood guard off for everyone in it.
  if { [[ "$fam" == 4n ]] && (( plen < 16 )); } || { [[ "$fam" == 6n ]] && (( plen < 48 )); }; then
    err "${addr} is too wide (at most /16 for IPv4, /48 for IPv6)."; return 2
  fi
  lock
  touch "$ALLOW"; chmod 644 "$ALLOW"
  grep -qxF "$addr" "$ALLOW" || echo "$addr" >>"$ALLOW"
  # An allowed address is not banned any more.
  if [[ "$fam" != *n ]]; then
    local s
    if table_loaded; then
      for s in $(sets_for "$fam"); do nft delete element inet "$TABLE" "$s" "{ ${addr} }" 2>/dev/null; done
    fi
    state_put "$addr"
  fi
  if table_loaded; then allow_elements | nft -f - || warn "Saved, but nftables refused the list."; fi
  ok "${addr} is on the allow list (never banned)."
}

do_disallow() {
  local in="$1" fam addr glob tmp plen
  read -r fam addr glob plen < <(ipy norm "$in") || true
  [[ -n "${fam:-}" ]] || { err "Not an IP address or network: ${in}"; return 2; }
  # The line as it is stored, or as typed (an older file may hold 1.2.3.4/24).
  local raw="${in// /}"
  [[ -f "$ALLOW" ]] && grep -qxF -e "$addr" -e "$raw" "$ALLOW" || { warn "${addr} is not on the allow list."; return 1; }
  lock
  tmp=$(mktemp "${ALLOW}.XXXXXX") || return 1
  grep -vxF -e "$addr" -e "$raw" "$ALLOW" >"$tmp"; chmod 644 "$tmp"; mv -f "$tmp" "$ALLOW"
  if table_loaded; then allow_elements | nft -f - || warn "Saved, but nftables refused the list."; fi
  ok "${addr} removed from the allow list."
}

# The failed logins that count (see the header), as "ADDR EPOCH" each.
failures() {
  local log
  log=$(journalctl -q -t dropbear -t sshd -t sshd-session --since "-${CFG[FIND_MIN]} min" -o short-unix \
      --no-pager --grep "(Failed password for |Bad password attempt for )" 2>/dev/null)
  [[ -n "$log" ]] || return 0
  names_update
  # short-unix: "EPOCH HOST IDENT[PID]: message". A message that spans lines
  # (a username with a newline) continues on lines that start with spaces:
  # only lines that start with the timestamp are read.
  printf '%s\n' "$log" | awk -v names="$NAMES" '
    function ev(a, u, hasport,   t) {
      if (hasport) sub(/:[0-9]+$/, "", a)
      gsub(/[][]/, "", a); sub(/^::ffff:/, "", a)
      if (a == "" || a ~ /^127\./ || a == "::1") return
      if (u != "root" && (u in known)) return
      t = $1; sub(/\..*/, "", t)
      print a, t
    }
    function join(from, to,   i, out) { out = ""; for (i = from; i <= to; i++) out = out (out == "" ? "" : " ") $i; return out }
    BEGIN { while ((getline n < names) > 0) known[n] = 1 }
    !/^[0-9]+\.[0-9]+ / { next }
    $3 ~ /^dropbear\[[0-9]+\]:$/ {
      # Bad password attempt for '"'"'U'"'"' from A:P
      if ($4 == "Bad" && $5 == "password" && $6 == "attempt" && $7 == "for" && $(NF - 1) == "from") {
        u = join(8, NF - 2); sub(/^\047/, "", u); sub(/\047$/, "", u)
        ev($NF, u, 1)
      }
      next
    }
    $3 ~ /^sshd(-session)?\[[0-9]+\]:$/ {
      # Failed password for U from A port P ssh2. "for invalid user U": no
      # such account (a guess that cannot work, or a typo by a customer): not
      # counted. Only a name that does not exist is logged that way.
      if ($4 == "Failed" && $5 == "password" && $6 == "for" && $NF == "ssh2" && $(NF - 2) == "port" && $(NF - 4) == "from") {
        if ($7 == "invalid" && $8 == "user") next
        ev($(NF - 3), join(7, NF - 5), 0)
      }
    }'
}

# Customer usernames, now and before (the database's deleted rows are purged
# in time, and an old customer's app may keep trying for months): added to
# ${NAMES}, never removed. Rewritten only when a name is new.
names_update() {
  local cur
  cur=$({
    if [[ -f /usr/local/sbin/lib/db.sh ]]; then
      ( . /usr/local/sbin/lib/db.sh >/dev/null 2>&1
        db_query "SELECT username FROM accounts UNION SELECT username FROM audit_log WHERE username IS NOT NULL;" 2>/dev/null )
    fi
    getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 ~ /(nologin|false)$/ {print $1}'
  } | grep -E '^[A-Za-z0-9._-]{1,64}$' | sort -u)
  [[ -n "$cur" ]] || return 0
  if [[ -f "$NAMES" ]] && [[ -z "$(comm -23 <(printf '%s\n' "$cur") <(sort -u "$NAMES"))" ]]; then return 0; fi
  { [[ -f "$NAMES" ]] && cat "$NAMES"; printf '%s\n' "$cur"; } | sort -u >"${NAMES}.new" && chmod 600 "${NAMES}.new" \
    && mv -f "${NAMES}.new" "$NAMES"
}

do_scan() {
  local dry=0; [[ "${1:-}" == "--dry-run" ]] && dry=1
  load_conf
  (( dry )) || lock
  # Prune what ran out (the kernel already lifted those bans); the files are
  # only rewritten when there is something to drop.
  local now; now=$(date +%s)
  if (( ! dry )); then
    if [[ -f "$BANS" ]] && awk -v now="$now" '!($2 ~ /^[0-9]+$/ && ($2 == 0 || $2 > now)) {f = 1} END {exit !f}' "$BANS"; then
      state_put "::none::"
    fi
    if [[ -f "$SINCE" ]] && awk -v t=$(( now - 86400 )) '!($2 ~ /^[0-9]+$/ && $2 > t) {f = 1} END {exit !f}' "$SINCE"; then
      awk -v t=$(( now - 86400 )) '$2 ~ /^[0-9]+$/ && $2 > t' "$SINCE" >"${SINCE}.new" && chmod 600 "${SINCE}.new" && mv -f "${SINCE}.new" "$SINCE"
    fi
    if [[ -f "$HIST" ]] && awk -v t=$(( now - 86400 )) '!($2 ~ /^[0-9]+$/ && $2 > t) {f = 1} END {exit !f}' "$HIST"; then
      awk -v t=$(( now - 86400 )) '$2 ~ /^[0-9]+$/ && $2 > t' "$HIST" >"${HIST}.new" && chmod 600 "${HIST}.new" && mv -f "${HIST}.new" "$HIST"
    fi
  fi
  if (( ! dry )); then
    # Admin addresses (cached 30 minutes) and this server's addresses in
    # the sshd rule: kept current here, both cheap when nothing changed.
    trusted_refresh
    if (( TRUSTED_CHANGED )) && table_loaded; then allow_elements | nft -f - 2>/dev/null; fi
    sshd_local_guard
  fi
  (( CFG[AUTO] )) || return 0
  (( dry )) || table_loaded || apply || return 1
  # The SSH ports as they are now (a port changed in a menu, or the table
  # was loaded at boot before the daemons): one cheap transaction.
  (( dry )) || ssh_ports_elements | nft -f - 2>/dev/null
  trusted_refresh
  local cand
  cand=$(failures | ipy events <(protected) "$SINCE" | awk -v m="${CFG[MAX_TRIES]}" '$2 >= m')
  [[ -n "$cand" ]] || return 0
  local a n fam addr glob plen min set s covered
  while read -r a n; do
    [[ -n "$a" ]] || continue
    read -r fam addr glob plen < <(ipy norm "$a") || continue
    [[ "$fam" == 4 || "$fam" == 6n ]] || continue
    set=$(set_of "$fam" auto)
    # Already banned, automatically or by hand (a manual ban, a network
    # covering it): nothing to do, and a dry run says nothing about it.
    covered=0
    for s in $(sets_for "$fam"); do
      nft get element inet "$TABLE" "$s" "{ ${addr} }" >/dev/null 2>&1 && { covered=1; break; }
    done
    (( covered )) && continue
    min=${CFG[BAN_MIN]}
    [[ -f "$HIST" ]] && grep -q "^${addr//./\\.} " "$HIST" && min=${CFG[REPEAT_MIN]}
    if (( dry )); then
      echo "would ban ${addr} from the SSH ports for ${min} min (${n} failed logins in ${CFG[FIND_MIN]} min)"
      continue
    fi
    ban_addr "$fam" "$addr" "$min" auto || continue
    echo "${addr} ${now}" >>"$HIST"; chmod 600 "$HIST"
    logger -t ip-ban -p auth.warning "banned ${addr} from the SSH ports for ${min} min (${n} failed logins in ${CFG[FIND_MIN]} min)"
  done <<<"$cand"
  return 0
}

install_units() {
  local changed=0 new
  new=$(cat <<EOF
[Unit]
Description=Nadia VPN SSH Only: IP bans and anti-abuse rules
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF} apply
ExecStop=-/usr/sbin/nft delete table inet ${TABLE}

[Install]
WantedBy=multi-user.target
EOF
)
  if [[ "$(cat "$UNIT" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$UNIT"; changed=1; fi
  new=$(cat <<EOF
[Unit]
Description=Nadia VPN SSH Only: ban addresses guessing SSH passwords

[Service]
Type=oneshot
ExecStart=${SELF} scan
Nice=10
IOSchedulingClass=idle
# Bans are logged as warnings; systemd's own lines about the run are not.
SyslogLevel=warning
LogLevelMax=notice
EOF
)
  if [[ "$(cat "$SCAN_UNIT" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$SCAN_UNIT"; changed=1; fi
  new=$(cat <<EOF
[Unit]
Description=Nadia VPN SSH Only: auto IP ban every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
)
  if [[ "$(cat "$SCAN_TIMER" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$SCAN_TIMER"; changed=1; fi
  # nftables.service runs "flush ruleset" on start, reload and stop.
  new=$(cat <<EOF
# Nadia VPN SSH Only: nftables.conf flushes every table; restore the bans.
[Service]
ExecStartPost=-${SELF} apply
ExecReload=-${SELF} apply
ExecStopPost=-${SELF} apply
EOF
)
  mkdir -p "${NFT_DROPIN%/*}"
  if [[ "$(cat "$NFT_DROPIN" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$NFT_DROPIN"; changed=1; fi
  (( changed )) && systemctl daemon-reload
  return 0
}

do_install() {
  if ! command -v nft >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nftables >/dev/null 2>&1 \
      || { err "apt-get could not install nftables."; return 1; }
  fi
  command -v python3 >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y python3 >/dev/null 2>&1
  [[ -f "$CONF" ]] || { load_conf; save_conf; }
  install_units
  # Under the lock: a scan running now rewrites the same sshd file.
  lock
  sshd_local_guard
  # systemd's own local sshd socket (any local process may connect; a login
  # there has no address, so password guessing on it cannot be banned).
  # Nothing in this panel uses it.
  if [[ ! -L "/etc/systemd/system/${UNIX_SOCK_UNIT}" ]] && systemctl cat "$UNIX_SOCK_UNIT" >/dev/null 2>&1; then
    systemctl mask --now "$UNIX_SOCK_UNIT" >/dev/null 2>&1
  fi
  apply || return 1
  # The unit's own "ip-ban apply" takes the lock too: let it go first.
  exec 9>&-
  # Started (RemainAfterExit) so that "stop" removes the table.
  systemctl enable --quiet nadia-ipban.service nadia-ipban-scan.timer 2>/dev/null
  systemctl start nadia-ipban.service nadia-ipban-scan.timer 2>/dev/null
  ok "Anti-abuse active (table inet ${TABLE})."
}

do_uninstall() {
  systemctl disable --now --quiet nadia-ipban-scan.timer nadia-ipban.service 2>/dev/null
  nft delete table inet "$TABLE" 2>/dev/null
  rm -f "$UNIT" "$SCAN_UNIT" "$SCAN_TIMER" "$NFT_DROPIN" "$TRUSTED" "$LOCK"
  systemctl daemon-reload
  if [[ -f "$SSHD_DROPIN" || -f "$OLD_DROPIN" ]]; then
    rm -f "$SSHD_DROPIN" "$OLD_DROPIN"; sshd_reload
  fi
  [[ "$(readlink "/etc/systemd/system/${UNIX_SOCK_UNIT}" 2>/dev/null)" == /dev/null ]] \
    && systemctl unmask "$UNIX_SOCK_UNIT" >/dev/null 2>&1
  return 0
}

# Packets counted by a rule with this comment.
rule_count() {
  nft list chain inet "$TABLE" "$2" 2>/dev/null | awk -v c="\"$1\"" '
    $0 ~ "comment " c { for (i = 1; i < NF; i++) if ($i == "packets") s += $(i + 1) } END { print s + 0 }'
}

do_status() {
  load_conf
  if table_loaded; then ok "table inet ${TABLE} loaded"; else warn "table inet ${TABLE} missing (ip-ban install)"; fi
  echo "auto-ban    : $( ((CFG[AUTO])) && echo on || echo off) (${CFG[MAX_TRIES]} failures / ${CFG[FIND_MIN]} min -> ${CFG[BAN_MIN]} min, again within 24 h -> ${CFG[REPEAT_MIN]} min)"
  echo "flood guard : $( ((CFG[FLOOD])) && echo "on (${CFG[FLOOD_RATE]} new connections/s per address; dropped: $(rule_count flood input))" || echo off)"
  echo "SMTP block  : $( ((CFG[SMTP])) && echo "on (port 25 out; refused: $(rule_count smtp output))" || echo off)"
  echo "banned now  : $(do_list | wc -l)"
  echo "scan timer  : $(systemctl is-active nadia-ipban-scan.timer 2>/dev/null)"
}

do_set() {
  local k="${1:-}" v="${2:-}"
  [[ "$k" =~ ^[A-Z_]{1,12}$ && -n "${CFG[$k]+x}" ]] || { err "Unknown setting: ${k}"; return 2; }
  [[ "$v" =~ ^[0-9]{1,6}$ ]] || { err "${k}: a number."; return 2; }
  v=$((10#$v))
  (( v >= CFG_MIN[$k] && v <= CFG_MAX[$k] )) || { err "${k}: ${CFG_MIN[$k]} to ${CFG_MAX[$k]}."; return 2; }
  lock
  load_conf
  CFG[$k]=$v
  save_conf || return 1
  # The flood guard and the SMTP block are rules: reload the table (the bans
  # go back in the same transaction).
  case "$k" in FLOOD|FLOOD_RATE|SMTP) apply || return 1 ;; esac
  ok "${k}=${v}"
}

case "${1:-}" in
  install)   do_install ;;
  apply)     lock; apply ;;
  scan)      do_scan "${2:-}" ;;
  ban)       [[ $# -ge 3 ]] || { echo "Usage: ip-ban ban ADDR MINUTES"; exit 2; }; do_ban "$2" "$3" ;;
  unban)     [[ $# -ge 2 ]] || { echo "Usage: ip-ban unban ADDR"; exit 2; }; do_unban "$2" ;;
  list)      do_list ;;
  allow)     [[ $# -ge 2 ]] || { echo "Usage: ip-ban allow ADDR"; exit 2; }; do_allow "$2" ;;
  disallow)  [[ $# -ge 2 ]] || { echo "Usage: ip-ban disallow ADDR"; exit 2; }; do_disallow "$2" ;;
  allowlist) [[ -f "$ALLOW" ]] && grep -vE '^[[:space:]]*(#|$)' "$ALLOW"; exit 0 ;;
  set)       do_set "${2:-}" "${3:-}" ;;
  get)       load_conf; [[ -n "${2:-}" && "$2" =~ ^[A-Z_]{1,12}$ && -n "${CFG[$2]+x}" ]] && echo "${CFG[$2]}" ;;
  status)    do_status ;;
  uninstall) do_uninstall ;;
  *) echo "Usage: ip-ban install | apply | scan [--dry-run] | ban ADDR MIN | unban ADDR | list"
     echo "              | allow ADDR | disallow ADDR | allowlist | set KEY VALUE | get KEY | status | uninstall"
     exit 1 ;;
esac
