# Nadia VPN SSH Only

Nadia VPN SSH Only management system for **Debian 13 (trixie)** and **Ubuntu 22.04 / 24.04**.

> The installer aborts on any other OS. RHEL / CentOS / AlmaLinux are not supported.

## Features

- **SSH Stack**: OpenSSH (22, 3303, 222, 2269, 777, 444, 555, 999), Dropbear SSH (90 and 109, built from source, 2019.78), GO-TUNNEL PRO SSH-WebSocket (80, 443, 8888), BadVPN UDPGW (7100, 7200, 7300), OpenVPN TCP (1194).

  Ports 80 and 443 are served by HAProxy, so SSH on those goes through it as
  WS/TLS rather than through sshd directly. Port 109 is kept because the SSH
  WebSocket proxy and SlowDNS forward into it. The installer skips any extra
  port another service already holds, and validates `sshd_config` with
  `sshd -t` before restarting — a bad file is rolled back automatically.
- **BadVPN UDPGW**: UDP gateway on `127.0.0.1:7100`, `7200` and `7300` (apps differ in the port they expect; 7300 is the usual one), compiled from source (`ambrop72/badvpn`, tag 1.999.130, UDPGW-only build). Needed for UDP traffic — games, VoIP and DNS-over-UDP — inside an SSH tunnel. `udpgw-setup install` (run by the installer and by menu-update) starts one `badvpn@PORT.service` per port, as an unprivileged dynamic user that logs warnings and errors only. A port something else already serves is left to it: the SSH WS engine (`ssh-ws`) runs its own UDPGW on 7300, so on most servers 7300 is ssh-ws and 7100/7200 are BadVPN. `udpgw-setup status` shows who serves each port.

  Building it uses two methods in order: the repo's own gcc script
  (`compile-udpgw.sh`), then cmake with `-DCMAKE_POLICY_VERSION_MINIMUM=3.5`.
  The second flag exists because cmake 3.31+ (Debian 13, Ubuntu 24.04) rejects
  badvpn's `cmake_minimum_required(2.8)`. Output goes to
  `/var/log/badvpn-build.log`; if both builds fail, the installer prints the
  last lines and continues — only UDPGW stays unavailable.
- **SlowDNS (SSH over DNS)**: DNSTT server on udp/53 (udp/5300 is redirected to it) -> Dropbear, for networks that only allow DNS. Includes install/repair, key management, service control, and ready-to-share client config.
- **UDP Custom (ziVPN)**: UDP tunnelling server for the ziVPN Tunnel app. Menu: System -> 7. Binary from `zahidbd2/udp-zivpn` v1.4.9 (`/usr/local/bin/zivpn`), config in `/etc/zivpn/config.json`, service `zivpn.service`. Default `listen` is `:36712` (a single free high port). A range (e.g. `20000-30000`) also works; the menu refuses one that includes udp/53 or 5300, which SlowDNS needs. **Every SSH account works in ZiVPN too, with the same password**: the password list is rebuilt from the active SSH accounts whenever one is created, renewed, recovered, expired or deleted (`zivpn-sync` does it by hand), and the account details shown on screen and sent to Telegram include the ZiVPN block. ZiVPN has no usernames, so Limit IP is not enforced there. Extra passwords outside the SSH accounts are set in the menu (`/etc/ssh-only/zivpn-extra`); `zi`, the app's public default, is always refused. zivpn restarts only when the list changes, which drops connected ZiVPN users for a moment. The config holds customer passwords, so it is `chmod 600`.

  Note on `1-65535`: that range includes the ports SlowDNS and BadVPN use. The
  panel warns about it, and menu option 4 lets you set a narrower range (for
  example `36712` or `20000-30000`).
- **SSL/TLS & Reverse Proxy**: HAProxy SNI routing & Nginx enterprise routing with automatic Let's Encrypt SSL certificates. Falls back to a self-signed certificate if ACME fails, so TLS never blocks the install.

  HAProxy terminates TLS on 443/447/8443/2083 and routes the decrypted
  stream: a stream that starts with `SSH-` goes to Dropbear (SSH SSL /
  direct), `GET /nadia/` (the OpenVPN profile downloads) goes to nginx, and
  everything else - any SNI, any payload - goes to the WS engine, exactly as
  on the plain ports 80/8080/2082/8880. On port 80, `/.well-known/acme-challenge/`
  goes to nginx too, so certificates are issued and renewed without stopping
  anything.
- **Xray (VMess, VLESS, Trojan, Shadowsocks)**: separate accounts per protocol, each with its own expiry and Limit IP (menu 7-10). WebSocket on every HAProxy port with any path that contains the protocol name (custom path), any Host/SNI (bug host) and an optional payload request first; REALITY on 443 for VLESS, Trojan and VMess. SlowDNS is SSH only (no Xray over SlowDNS). See [Xray](#xray-vmess-vless-trojan-shadowsocks).
- **Anti-Abuse / Auto Ban IP** (menu 17): bans addresses guessing SSH/Dropbear passwords automatically (5 failures in 10 minutes -> 15 minutes, again within 24 h -> 24 h), manual bans of 5 min / 15 min / 1 h / 6 h / 24 h / 7 days / permanent / custom, a whitelist, a per-address connection-flood guard, an outgoing SMTP (port 25) block, and an optional BitTorrent block for Xray. See [Anti-Abuse](#anti-abuse-auto-ban-ip).
- **NoobzVPN**: accounts for the NoobzVPN app (menu 5) on TCP 2086 and SSL 2087, with expiry, device limit, quota, lock and trial, also in the website API. See [NoobzVPN](#noobzvpn).
- **WireGuard**: kernel WireGuard on udp 51820 (menu 6): one key pair per account, client config and QR code, expiry, quota, lock, new keys and trial, also in the website API. See [WireGuard](#wireguard).
- **Account Management**: Add SSH, Trial SSH (60m/2h/1d), Renew SSH, Delete SSH (soft-delete recovery), List SSH, Search & Config view, Recovery pass. One SSH account covers every transport: OpenSSH, Dropbear, WS/TLS, SlowDNS (forwards to Dropbear), BadVPN UDPGW and ZiVPN (same password).
- **Auto Bulk Generator**: Generate multiple SSH accounts at once.
- **Live Monitor & Enforcement**: Live session inspector with bandwidth correlation, strict IP limit enforcement (`limit-ip-ssh`: every 2 minutes each Dropbear/OpenSSH session is traced through HAProxy and the WS engine to the customer's real address; over the limit, the sessions from the extra addresses with the oldest connections are ended, so a phone that changed network keeps its new connection; `limit-ip-ssh --dry-run` shows what it sees), auto-expire daemon (`auto-expire`).
- **Automatic Cache & Log Cleaner**: daily systemd timer (`clean.timer`) that purges apt cache, vacuums the journal, trims tmp and oversized logs, deletes old backups, and drops the page cache. Manual menu: System -> Cache / Log Cleaner.
- **Self-Update**: pull the latest management scripts straight from GitHub without reinstalling. Menu: System -> Update Script (check / force update). Accounts, database and certificates are left untouched; see [Updating](#updating) for what else an update applies.
- **SQLite Database**: Native SQLite storage (`/etc/ssh-only/ssh.db`) with WAL journal mode and full audit logging.
- **System Tools**: Dynamic RAM-aware swap management, DNS Changer, Timezone Changer, Dropbear Version Compiler, Service Status Inspector, Telegram Notification setup, Encrypted Backup & Restore.

## Installation

### Fast Install (Git Clone)

```bash
apt update -y
apt install git screen -y
git clone https://github.com/nadiavpn/ssh-only
cd ssh-only
chmod +x install.sh
screen -S install ./install.sh
```

### Manual Install

Upload the `ssh-only` folder to your VPS, enter the directory, and run:

```bash
chmod +x install.sh
./install.sh
```

### Kalau Disconnect
```bash
screen -r install
```

### During installation

The installer does **not** ask for any password:

- The **root password is left unchanged**. Changing it over SSH can lock you out,
  so the script never touches it.
- The **backup encryption password is generated automatically** into
  `/etc/ssh-only/backup.pass` (chmod 600). Read it with:

  ```bash
  cat /etc/ssh-only/backup.pass
  ```

  Backups hold the account database and Telegram settings, not
  `/etc/passwd` or `/etc/shadow`: restore recreates the active SSH accounts
  from the database instead of overwriting the system's user files. Restoring
  a backup from another server asks for that server's password (it is in the
  Telegram caption of each backup). Without Telegram configured the hourly
  backup is skipped, not failed.

The only thing it asks for is the domain name used for TLS and routing.

### Command Usage

After installation, access the management panel anytime by running:

```bash
menu
```

## SlowDNS (SSH over DNS)

SlowDNS lets users connect over UDP port 53 using DNSTT, useful when only DNS
traffic is allowed. The server is DNSTT (`dnstt-server`), forwarding the tunnel
to Dropbear on `127.0.0.1:109`.

### Setup

1. Open the panel: `menu` -> `18` (SlowDNS) -> `1` (Install / Repair).
2. Set the NS zone, e.g. a subdomain you control such as `sd.example.com`
   (menu -> `2`).
3. Point DNS at this server (at your domain provider):

   | Type | Name                | Value                          |
   |------|---------------------|--------------------------------|
   | A    | `ns-slow.example.com` | your VPS IP                  |
   | NS   | `sd.example.com`    | `ns-slow.example.com`          |

   NS changes may take up to a few hours to propagate.

### Client config

Menu -> `3` (Show Client Config) prints the public key and the exact commands.
Users run:

```bash
dnstt-client -udp <SERVER_IP>:53 -pubkey <PUBLIC_KEY> sd.example.com 127.0.0.1:2222
ssh <username>@127.0.0.1 -p 2222
```

Download the client binary for your users via menu -> `7`.

### Notes

- `dnstt-server` listens on `udp/53` (the NS delegation target). It accepts
  only one `-udp` address (the last one wins), so `udp/5300` is redirected
  to 53 by [net-guard](#net-guard) instead of being a second listener. If
  your provider firewall blocks these ports, open them there.
- Keys live in `/etc/slowdns/` (`server.key`, `server.pub`). Regenerating keys
  invalidates existing client configs.
- `dnstt-server` is upstream dnstt v1.20260501.0, built by this project
  ([bin/dnstt](bin/dnstt/README.md), checksums pinned). Older builds could
  keep running without answering after a send error; the SlowDNS panel shows
  which build is installed, and option `6` replaces an older one (it restarts
  SlowDNS, so connected SlowDNS users reconnect).
- With Cloudflare DNS, the name server's A record must be **DNS only** (grey
  cloud).

## Port map

| Service | Ports |
|---------|-------|
| OpenSSH | 22, 3303, 222, 2269, 777, 444, 555, 999 |
| Dropbear | 90, 109, 143 (109 is where WS/SlowDNS forward) |
| WS / Any TLS | 443, 8443, 2083 |
| SSH Direct (TLS) | 443, 447 (stream starting with `SSH-` goes to Dropbear) |
| WS / Any plain | 80, 8080, 2082, 8880 |
| SSH-WebSocket direct | 8888 |
| BadVPN UDPGW | 7100, 7200, 7300 (local only: clients reach it inside the SSH tunnel) |
| SlowDNS (DNSTT, udp) | 53 (5300 redirected to 53) |
| OpenVPN TCP | 1194 |
| OpenVPN UDP | 25000 |
| Squid Proxy | 3128 (relays to this server only) |
| ssh-ws REST API | 8081 (local only, see [net-guard](#net-guard)) |
| UDP Custom (ziVPN) | udp 36712 by default (any port/range you set) |
| Xray WS, HTTPUpgrade, gRPC, XHTTP (VMess/VLESS/Trojan; WS also SS) | 443, 447, 8443, 2083 (TLS); 80, 8080, 2082, 8880 |
| Xray TCP (VLESS/Trojan) | the same ports |
| Xray REALITY (VLESS/Trojan/VMess) | 443 (split by SNI before TLS) |
| Xray mKCP | udp 7101 (VMess), 7102 (VLESS, TLS), 7103 (Trojan, TLS) |
| Xray internal | 10001-10007, 10011-10013, 10031-10033, 10041-10043, 10443 (Xray); 10022, 10080, 10082, 10444 (HAProxy); 127.0.0.1 only |
| NoobzVPN | 2086 (TCP), 2087 (SSL); changeable in menu 5 -> 11 |
| WireGuard | udp 51820; changeable in menu 6 -> 11 (clients use 10.66.0.0/16) |

Not yet included (needs its own component): OHP (9080/9088).

## WS engine (mesin WS)

There is one WS engine: the pure-C `ssh-ws` from `nadiavpn/sshws` (glibc
x86_64). It answers a normal WebSocket upgrade and any odd payload (any
method, path and HTTP version, e.g. `GET /cdn-cgi/trace HTTP/69`) with 101 and
connects it to Dropbear 109. The installer puts it in place automatically on
amd64; other architectures keep the standard Go engine
(`SSH_ONLY_WILD=0 ./install.sh` also keeps it). It is downloaded from a fixed
`nadiavpn/sshws` commit and checked against its sha256 (`asset_sha256`, in
`install.sh` and `lib/common.sh`): a new engine build needs both bumped.

HAProxy sends every port to it (`default_backend ssh_ws` -> 127.0.0.1:8888):
plain 80/8080/2082/8880 and, after TLS, 443/447/8443/2083.

`menu` -> `12` -> `9` (Mesin WS):

- option 1 sends a normal WebSocket request, an `HTTP/69` request and an odd
  method to ports 80 and 443 and shows whether SSH answered behind each
- option 2 repairs the engine only when it is missing, stopped or still the Go
  build (from the local copy `/usr/local/bin/ssh-ws.wild`, else a download);
  a healthy engine is never replaced, because a restart drops every WS customer

There is no longer an option to switch between engines.

This is third-party software running as root. Install it only if you trust it.

## Menu map

The main menu is a wide (landscape) screen on terminals of 78 columns or
more: server facts in two columns, every service on two lines, the options in
three columns. Narrower terminals (a phone held upright) get the one-column
screen. The same keys work on both.

Main menu:

| Key | Panel |
|-----|-------|
| 1 | SSH / OpenVPN Panel |
| 2 | Auto Bulk Create (SSH) |
| 3 | Account Cleaner |
| 4 | User Checker |
| 5 | NoobzVPN (accounts, install, ports) |
| 6 | WireGuard (accounts, config / QR, install, port) |
| 7 | VMess |
| 8 | VLESS |
| 9 | Trojan |
| 10 | Shadowsocks |
| 11 | Xray Settings (install / repair, REALITY SNI, status, Onering bug host) |
| 12 | System Menu |
| 13 | Backup / Restore |
| 14 | Dropbear Manager |
| 15 | Domain & Certificate |
| 16 | Website API (install, token, allowed IPs) |
| 17 | Anti-Abuse (auto / manual IP ban, flood guard, SMTP and torrent block) |
| 18 | SlowDNS (SSH over DNS) |
| 19 | UDP Custom (ziVPN) |
| 20 | Banner SSH (/etc/issue.net) |
| 21 | Update Script (same as System -> 12) |

The numbers run in the order shown: down the ACCOUNTS column (1-6), then
XRAY (7-11), SERVER (12-17) and the bottom row (18-21). They changed in
2026-12; before that, for example, System was 5 and SlowDNS 9.

Each Xray panel (7-10) has: create, trial (60m/2h/1d), delete, renew, list,
details with share links, live logins, lock / unlock, and quota / usage
reset.

System menu (`12`):

| Key | Item |
|-----|------|
| 1 | Change Domain / Renew SSL |
| 2 | Change DNS |
| 3 | Change Timezone |
| 4 | Telegram Setup |
| 5 | Dropbear Version |
| 6 | SlowDNS |
| 7 | UDP Custom (ziVPN) |
| 8 | Banner SSH |
| 9 | Mesin WS (check / test / repair) |
| 10 | Speedtest |
| 11 | Cache / Log Cleaner |
| 12 | Update Script (scripts only, no reinstall) |
| 13 | Service Status |
| 14 | **Diagnosa Koneksi** (ports, services, firewall, key files) |
| 15 | Security Hardening (fail2ban / root login / squid) |
| 16 | Anti-Abuse / Auto Ban IP (same as main menu 17) |
| 17 | Reinstall Script (re-run the full installer) |
| 18 | Uninstall Script |

If a VPN client cannot connect, run `menu` -> `12` -> `14` first: that screen shows
which service is down or which port is not listening.

## HAProxy routing and certificates

**Routing (verified on HAProxy 3.0.11, 6 Dec 2026).** Both frontends start
routing as soon as the client has sent anything (`req.len gt 0`) and match on
`req.payload(0,0)`, i.e. whatever has arrived. The earlier rules asked for a
fixed length (`req.payload(0,512)`), which never matched a shorter request, so
ACME challenges reached the WS engine; and the TLS frontend waited for a
ClientHello that never comes after termination, which held every TLS
connection for 500 ms and then sent all HTTP to nginx, whose parser answered
odd payloads such as `HTTP/69` with 505.

**Issuing a certificate.** Let's Encrypt validates HTTP-01 on port 80 only.
HAProxy sends `/.well-known/acme-challenge/` there to nginx, which serves it
from `/var/www/html/nadia`, so:

```bash
certbot certonly --webroot -w /var/www/html/nadia --preferred-challenges http \
  -d <domain> --agree-tos --email admin@<domain> --non-interactive
cert-deploy
```

needs nothing stopped, and neither do its renewals. `menu` -> Domain &
Certificate -> Renew does exactly this; only if the webroot check fails does it
offer the old standalone way (HAProxy stopped for a few seconds, with a timer
that starts it again after 3 minutes if the session dies). The installer does
the same, and does not touch a certificate with more than 30 days left.

DNS-01 with the Cloudflare API also works, if the domain is on Cloudflare:

```bash
apt-get install -y python3-certbot-dns-cloudflare
printf 'dns_cloudflare_api_token = <TOKEN>\n' > /etc/letsencrypt/cf.ini
chmod 600 /etc/letsencrypt/cf.ini
certbot certonly --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cf.ini \
  -d <domain> --agree-tos --email admin@<domain> --non-interactive
cert-deploy
```

`cert-deploy` checks the certificate and key, copies them to
`/etc/ssh-only/xray.*` and `/etc/haproxy/haproxy.pem`, validates the HAProxy
config (putting the old file back if it fails) and **reloads** HAProxy, so
nobody is disconnected. It also runs after every automatic renewal, through
`/etc/letsencrypt/renewal-hooks/deploy/ssh-only.sh`; the matching `pre` and
`post` hooks stop and start HAProxy only for a certificate that was issued
standalone.

## Xray (VMess, VLESS, Trojan, Shadowsocks)

Installed by the installer, or on an existing server from `menu` -> `11` ->
`1` (`xray-setup install`). It downloads Xray-core v26.11.9 and refuses it
unless the sha256 matches the value pinned in `scripts/lib/xray.sh`. Xray runs as
the unprivileged `xray` user and listens on 127.0.0.1 only; HAProxy keeps
every public port, so the SSH stack does not move.

Accounts are separate per protocol (`protocol` column in the same database),
with their own expiry and Limit IP. VMess and VLESS log in with a UUID, Trojan
and Shadowsocks (`aes-128-gcm`) with a password. The Xray config
(`/usr/local/etc/xray/config.json`) is rebuilt from the database
(`xray-sync`) after every change, and the running Xray gets the same change
through its API: creating, deleting, renewing, expiring or IP-locking an
account disconnects nobody. A removed account cannot open new connections;
ones already open last until the app closes them (apps open one per app
connection, so that is soon). Xray is restarted only when something else in
the config changes (REALITY names, a new panel version) or the API call
fails. The API listens on a Unix socket (`/run/xray/api.sock`, directory mode
0750, owner `xray`): customers' SSH tunnels reach TCP ports on 127.0.0.1, but
not this socket. `xp-xray` syncs every minute, so a sync that failed once
(Xray down, disk full) is retried and an expiry is never left unenforced.
Usernames are unique per protocol ignoring case, as Xray compares them.

**WebSocket (custom path, custom payload).** On 80/8080/2082/8880 and, after
TLS, on 443/447/8443/2083, a request line whose path contains `vmess`,
`vless`, `trojan` or `ss-ws`/`shadowsocks` goes to Xray; everything else
still goes to the SSH WS engine. HAProxy rewrites the path to the inbound's
own (`/vmess`, `/vless`, `/trojan-ws`, `/ss-ws`), so `/vmess`,
`/apa-saja/vmess` and `/vmess-xyz?ed=2048` all work. Host and SNI are free (bug
host). A dummy request sent first ("payload", e.g.
`GET / HTTP/1.1[crlf]Host: bug.com[crlf][crlf]`) is answered `200` on the same
connection, then the WebSocket request is served. Only the path of a request
line counts: a `Host: vmess.example.com` header, the host of an absolute URI
(`GET http://sg.trojan-vpn.id/`), a `CONNECT` line or a query string does not
send SSH traffic to Xray.

**Other transports.** VMess, VLESS and Trojan also run over HTTPUpgrade,
gRPC, XHTTP, TCP and mKCP. Every account works on all of them; the account
details and the API list one link per transport. Nothing changes for WS or
SSH clients: HAProxy tells the transports apart by the first bytes a client
sends, never by the port.

| Transport | Ports | Path / service | Notes |
|-----------|-------|----------------|-------|
| WebSocket | all HAProxy ports | any path containing the word | see above |
| HTTPUpgrade | all HAProxy ports | exactly `/vmess-up`, `/vless-up`, `/trojan-up` | any Host; do not add `?ed=` (Xray's early data for HTTPUpgrade loses data) |
| gRPC | TLS ports (h2), or the HTTP ports as h2c | any service name containing the word (`vless-grpc`, `cdn-vless`, ...) | multi mode works too |
| XHTTP | all HAProxy ports, HTTP/1.1 or HTTP/2 | `/vmess-xhttp`, `/vless-xhttp`, `/trojan-xhttp` | mode `auto` |
| TCP (raw) | all HAProxy ports, plain or TLS | - | VLESS and Trojan only: VMess has no header that tells it from SSH, so VMess TCP is REALITY only |
| mKCP | udp 7101 / 7102 / 7103 | - | VMess without TLS, VLESS and Trojan with the panel's certificate; header `none` |
| REALITY | 443 | - | VLESS flow `xtls-rprx-vision`, or `xtls-rprx-vision-udp443` (lets QUIC/UDP 443 through) |
| Onering | 443 (WS TLS) | the WS path | VMess, VLESS, Trojan for the Onering build of v2rayNG: address = bug host, SNI `onering:<domain>:<bug host>`; the domain must be on Cloudflare (proxied, WebSockets on). Bug host: Xray Settings -> 5 (default `support.zoom.us`) |

How HAProxy routes them: TLS offers ALPN `h2` first (gRPC needs it, and
browser-like apps offer both), but only a stream that starts with the
HTTP/2 preface goes to the HTTP/2 frontend (`127.0.0.1:10082`), which sends
gRPC by content type and XHTTP by path to Xray, `/vps/` to the website API
and `/nadia/` to nginx; anything else gets 404. A client that negotiates h2
and then sends an HTTP/1 payload or SSH is routed exactly as before.
HTTPUpgrade request lines are matched in TCP mode and passed on unparsed
(PROXY protocol), since apps send it with or without `Sec-WebSocket-Key`.
VLESS (first byte 0) and Trojan (56 hex digits, CRLF) are matched before
the SSH default. mKCP is direct UDP; it is left out (no links either) while
a UDP Custom range or another program holds one of its ports, since Xray
would not start; UDP Custom's range check refuses those ports.
The TLS that Xray serves itself (mKCP) uses a copy of the panel certificate
(`/usr/local/etc/xray/tls.crt`, `tls.key`), read again hourly, so renewals
need no restart.

**REALITY on 443.** HAProxy reads the SNI before TLS: a REALITY name goes to
Xray, anything else is TLS-terminated by HAProxy exactly as before. The
inbound is VLESS (flow `xtls-rprx-vision`); a Trojan or VMess client over
REALITY falls back from it to Trojan and then VMess. Xray's REALITY target is
HAProxy's own TLS (`127.0.0.1:10444`), so a normal TLS client that happens to
use a REALITY name (an SSH customer with the same bug host) still connects;
it then runs through Xray, so prefer names your SSH customers do not use.
While Xray is down, HAProxy sends REALITY names straight to its own TLS (a
backup server), so those SSH customers keep connecting.
Set the names in `menu` -> `11` -> `2`; the keys
(`/etc/ssh-only/xray/reality.conf`) are made once and kept in backups, since
every REALITY client depends on them. VMess over REALITY needs an Xray-core
app.

**SlowDNS.** SSH only: Xray over SlowDNS was removed (2026-12), so Xray
accounts have no SlowDNS link. Where dnstt still forwards to HAProxy's
`dns_mux` (127.0.0.1:10022), it hands every stream to Dropbear; `haproxy-cfg`
keeps `dns_mux` while `/etc/slowdns/slowdns.conf` forwards there, with or
without Xray, and new SlowDNS installs forward to Dropbear (109) directly.
The API keeps `link.slowdns` and `port.slowdns` for compatibility, always
empty.

**TLS certificate and `allowInsecure`.** The TLS links use SNI = the domain.
Customers who put a bug host as SNI fail the certificate check unless the app
is told otherwise, so every TLS link also carries:

- `allowInsecure=1`, for apps on an Xray core older than v26.2.6 (v26.1.23 is
  the last release that accepts it; later ones refuse it).
- `vcn=<domain>` when the certificate is CA-signed (Let's Encrypt): newer apps
  verify it against the domain whatever the SNI, and it survives renewals.
- `pcs=<sha256>` when the certificate is self-signed: newer apps pin that
  certificate. When a new certificate is installed (Let's Encrypt issued
  later), hand out the links again (menu -> account details).

`allowInsecure` only matters to apps. The server's Xray never reads it (HAProxy
terminates TLS), so the server stays on the current release.

Recent Xray cores in apps (v26.11.9 tested; v26.1.23 still allowed it) refuse
VLESS and Trojan without TLS to a public address, so the VLESS/Trojan links
for the HTTP ports (80, 8080, 2082, 8880) only work in older apps; newer ones
use WS TLS or REALITY. VMess and Shadowsocks work on the HTTP ports in every
app.

**Limit IP.** `limit-ip-xray` (every minute, from `expire-all`) counts the
client addresses each account used in the last 2 minutes of
`/var/log/xray/access.log`. Over the limit, the account is locked for 15
minutes, then unlocked by `xp-xray`. Addresses come from `X-Forwarded-For`,
set by HAProxy (a client's own header is dropped), from the PROXY protocol
(REALITY, TCP, HTTPUpgrade) and from the packets themselves (mKCP);
connections from 127.0.0.1 (local tests) are not counted. Cloudflare's
addresses count as one: a customer behind the CDN (WS CDN, Onering) arrives
from many edge addresses at once (one account showed about 200 in a
minute), so devices behind the CDN cannot be told apart. `limit-ip-ssh`
does the same for SSH over the CDN.

**Quota.** Xray counts each account's traffic (StatsService). `quota-xray`
(every minute, from `expire-all`) adds it to the account and locks an account
that has used up its quota (`kuota`, in GB; 0 = unlimited). Raising the quota,
resetting the usage (panel option 9, or the API's `changelimbw` with
`reset_bw: "yes"`) or renewing the account unlocks it; a renewal starts the
count from 0. Traffic is not counted while Xray is down, and Xray loses the
last minute's count when it restarts. A locked or expired account cannot open
new connections; one already open runs until it closes. SSH has no quota:
its traffic is not counted per account.

**Account states.** `active`; `locked` (lock in the panel or the API, until
unlocked; a renewal keeps it locked); `quota`; `iplimit` (15 minutes);
`expired`.

Customers cannot reach this server's local services through Xray: private and
loopback addresses are blocked in Xray's routing.

## NoobzVPN

Accounts for the NoobzVPN app (Play Store, `com.noobz.id.noobzvpn`), in
menu 5. The server is NoobzVPN-Server 3.3.1-b by Noobz-ID: a proprietary
binary from `github.com/noobz-id/noobzvpns`, pinned to the release commit
and its sha256 (`noobz-setup` refuses any other download).

- **Ports**: 2086 TCP (plain) and 2087 SSL (TLS), on IPv4 and IPv6. It
  cannot share 80/443 behind HAProxy: its handshake looks like any WebSocket
  upgrade, so nothing tells it apart from SSH WS. Change them in
  menu 5 -> 11 (`noobz-setup ports TCP SSL`); customers then change the port
  in the app.
- **Certificate**: the panel's (Let's Encrypt once installed). `cert-deploy`
  copies each renewal in and restarts NoobzVPN, which reconnects its users
  only. The key pair shipped in NoobzVPN's repository is never used: its
  private key is public.
- **Isolation**: it runs as the user `noobzvpns` with a sandboxed unit, and
  may not connect to 127.0.0.1, link-local or multicast addresses
  (`IPAddressDeny`), so a customer cannot reach this server's local services
  through it.
- **Accounts** live in the panel database (protocol `noobzvpn`), like Xray.
  `noobz-sync` makes NoobzVPN's own list (`/etc/noobzvpns/db_user.json`)
  match it, so manage them in the menu or the API only: a NoobzVPN user made
  with `noobzvpns add` by hand is removed at the next sync. Usernames are
  3-16 characters (NoobzVPN's limit).
- **Expiry**: checked every minute by `xp-noobz` (from `expire-all`); an
  expired account is blocked in NoobzVPN.
- **Device limit** (Limit IP in the API): NoobzVPN counts devices itself and
  blocks an account that has too many. The panel turns that block into a
  15-minute lock, then lifts it, like Xray's Limit IP.
- **Quota**: NoobzVPN stops an account at its bandwidth limit (the quota in
  GB); its traffic counter is copied into the panel every minute. Renewing,
  raising the quota or resetting the usage makes the account work again.
- **Restarts**: account changes never restart NoobzVPN. It restarts only for
  a new binary, config, port or certificate, which reconnects NoobzVPN users
  and nobody else.

## WireGuard

Accounts for the WireGuard app (any platform), in menu 6. It is the
kernel's WireGuard (`wireguard-tools` to manage it) on its own interface,
`wg-nadia` (10.66.0.1/16), udp 51820.

- **Accounts** live in the panel database (protocol `wireguard`). Each is one
  peer with its own key pair, a preshared key and one address (10.66.x.y/32),
  so one account is one device. The panel makes the whole client config
  (menu: details shows it with a QR code; the API returns it); the client's
  private key is the account's secret and goes into backups with the rest.
  "New keys" (menu 6 -> 8, API `rekeywireguard`) stops a leaked config.
- **Sync**: `wg syncconf` makes the interface's peers match the active
  accounts after every change and every minute (`xp-wg`, from `expire-all`).
  Only what differs changes, so nobody else is disconnected. An expired,
  locked or over-quota account is simply not a peer.
- **Quota**: WireGuard's per-peer counters are added to the account every
  minute; at the quota the account is locked, until the quota is raised, the
  usage reset or the account renewed.
- **Isolation** (`nftables` table `inet nadia_wg`): customers reach the
  internet through NAT, but not this server itself, private, link-local or
  CGNAT networks (the provider's private network and metadata address
  included), each other, or SMTP (port 25: spam would get the server's address
  listed). TCP MSS is clamped to the tunnel's MTU (1420).
- **Endpoint**: the domain when it points to this server, else its IP (a
  domain behind a CDN proxy would not carry UDP). The provider's firewall
  must let udp/51820 in.
- **Service**: `nadia-wg.service` brings the interface up at boot (`wg-setup
  up`); `wg-setup install` installs or repairs it and is safe to run again.
  A port change (`wg-setup port N`) keeps every session, but customers need
  their config again.

## Website API (`/vps/`)

An HTTP API for selling accounts from your own website, with the same paths
and fields as the Potato Tunneling API (`/vps/sshvpn`, `/vps/vmessall`,
`/vps/checkconfigvless/{username}`, `/vps/renewtrojan/{username}/{expired}`,
...), plus Shadowsocks (`/vps/shadowsocksall`, ...), NoobzVPN (`/vps/noobzvpn`,
`/vps/trialnoobzvpn`, `/vps/checkconfignoobzvpn/{username}`, ...), WireGuard
(`/vps/wireguard`, `/vps/trialwireguard`, `/vps/checkconfigwireguard/{username}`,
`/vps/rekeywireguard/{username}`, ...) and `/vps/info`.

Install it from `menu` -> `16` -> `1`, then add your website server's IP
(`16` -> `4`). Documentation with every endpoint (Swagger UI, try-it-out):
`https://<domain>/vps/docs/index.html`.

- **Base URL**: `https://<domain>/vps/` or `http://<domain>/vps/`, on every
  HTTP and TLS port (80, 8080, 2082, 8880, 443, 447, 8443, 2083).
- **Token**: header `Authorization: Bearer <token>`. The menu shows it and
  makes a new one (the old one stops working at once).
- **Allowed IPs**: calls from any other address get 403, before the token is
  even checked. `0.0.0.0/0` allows everyone (then only the token protects the
  API). Do not add `127.0.0.1` or this server's own IP: customers' SSH
  tunnels come from those. 20 bad tokens from one address block it for 10
  minutes.
- **Call it from your server, not from the browser**: the token must stay
  secret, and the browser's IP is not on the list.
- **Answers**: `{"meta": {"code", "status", "message", "ip_address"}, "data": {...}}`;
  `meta.code` is also the HTTP status (200, 400, 401, 403, 404, 409, 429, 5xx).
- **Units**: `expired` = days (1-3650), `kuota` = GB, `limitip` = devices at
  once (0 = unlimited for both), `timelimit` = `30m` / `2h` / `1d` (trials, up
  to 7 days). Dates are in the server's time zone (`expired`, `time`) and as
  Unix time (`expired_at`).

```bash
curl -X POST https://<domain>/vps/vlessall \
  -H "Authorization: Bearer <token>" -H "Content-Type: application/json" \
  -d '{"username":"budi01","expired":30,"limitip":2,"kuota":100}'
```

With a self-signed certificate (before Let's Encrypt) use `http://`, or the
website has to skip certificate checks.

How it is built (`api-setup`):

- HAProxy sends `/vps/` requests (before the Xray rule, since API paths
  contain "vmess", "vless" ...) to `/run/nadia-api.sock`, a Unix socket only
  HAProxy can open, and sets `X-Nadia-Client` to the real client address. One
  request per connection.
- `nadia-api.service`: a Python (standard library) HTTP server running as the
  user `nadia-api`, without network access and with a read-only file system.
  It checks the IP and the token (only its SHA-256 is readable,
  `/etc/nadia-api/token.sha256`) and the input.
- Each account change goes to `/run/nadia-api-exec.sock` (group `nadia-api`):
  systemd starts `api-exec` as root for that one request. It checks every
  value again and uses the same functions as the menu (account lock, rollback,
  Xray API, ZiVPN sync). The audit log names the actor `api`.
- `/etc/nadia-api/allow` and the token are read on every call: changes apply
  without a restart. Both are in the backup.
- Swagger UI 5.36.0 is downloaded at install and checked against its npm
  hash; if that fails, the docs page loads it from jsDelivr with SRI hashes.

## Logs, cache and tuning

Nothing here may fill the disk:

- **Logs** (`fixlog`, every hour): a log over 10 MB keeps its last 5000
  lines, in place (syslog, auth, HAProxy, ssh-ws, nginx, Squid, Xray,
  OpenVPN); rotated logs older than 7 days are deleted.
- **Journal**: capped at 200 MB and 7 days by journald itself
  (`/etc/systemd/journald.conf.d/90-nadia.conf`). The per-minute jobs
  (`autoexpire`, `limit-ip-ssh`) and the hourly backup keep only warnings and
  errors there. BadVPN logs warnings only, and a UDPGW port something else
  holds is left alone (the old single BadVPN unit crash-looped there every
  3 seconds and filled the journal).
- **Cache** (`clean`, daily): apt cache and unused packages, `/tmp` entries
  older than 2 days, old backups, the kernel's page cache. Run it by hand
  from the system menu.
- Override the numbers in `/etc/ssh-only/clean.conf` (`LOG_MAX_MB`,
  `LOG_KEEP_LINES`, `ROTATED_KEEP_DAYS`, `JOURNAL_MAX`, `JOURNAL_DAYS`, ...).

**Connection tracking** (`sys-tune`; `sys-tune status` shows it): up to
65536 tracked connections (the kernel's default on a 1 GB VPS is 8192, and a
full table drops new connections), and an idle established TCP entry is
forgotten after 7440 s instead of 5 days (7440 s is the shortest RFC 5382
allows NAT, so idle tunnels keep working). BBR and fq are set by the
installer.

## Security hardening

Everything in this section is optional and is **never applied by the
installer**. It changes system security in ways that can affect existing
clients, so it lives behind a menu you have to walk through:

`menu` -> `12` (System) -> `15` (Security Hardening)

| Option | What it does | Risk |
|--------|--------------|------|
| 1. fail2ban | Bans an IP for 1 hour after 5 failed SSH logins in 10 minutes. Watches exactly the SSH ports in `sshd_config`, uses the systemd journal as backend, and always ignores loopback and the private ranges. | Low. It cannot lock you out of a session that is already open, and `fail2ban-client set sshd unbanip <IP>` undoes a ban. |
| 2. Root login | Sets `PermitRootLogin`. "Key only" is the recommended setting. | **Read the warning.** If the provider panel logs in as root with a password, key-only closes that door too. The script refuses the change when `/root/.ssh/authorized_keys` is empty and rolls back a config `sshd` rejects. |
| 3. Squid 3128 | Adds a login on top of the default (which already relays only to this server and its customer ports), with the username and password you type. | Medium. Clients have to be given the credentials, otherwise their proxy stops working. The old rules stay if `squid -k parse` rejects the new ones. |

`fail2ban` is installed on demand; if the package is unavailable the install
is aborted with a message instead of leaving a broken jail behind.

The VPN accounts themselves always use the `nologin` shell, so
`PermitRootLogin` has no effect on them.

## Anti-Abuse (Auto Ban IP)

`menu` -> `17` (or System -> `16`). Everything runs in one nftables table,
`inet nadia_ban`, loaded by `nadia-ipban.service`; the command behind the
menu is `ip-ban` (`ip-ban status`, `ip-ban list`, `ip-ban ban 1.2.3.4 15`,
`ip-ban unban 1.2.3.4`). Bans are kernel set elements with a timeout, so
nothing has to run to lift them; they are also saved in
`/etc/ssh-only/ip-ban.list` and come back after a reboot.

| Part | Default | What it does |
|------|---------|--------------|
| Auto-ban | on | Every minute (`nadia-ipban-scan.timer`) the SSH and Dropbear logs of the last 10 minutes are read: an address with 5 failed logins **on root or another account that exists and is no customer's** is refused new connections to the SSH and Dropbear ports for 15 minutes, for 24 hours if it was banned before within 24 hours. Connections already open and all its other traffic (WS, Xray, OpenVPN...) still pass, so customers sharing that address are not cut. IPv6 is counted and banned per /64 (unbanning one address lifts its /64). |
| Manual ban | - | 5 min, 15 min, 1 h, 6 h, 24 h, 7 days, permanent or any number of minutes; closes every port. A network (`1.2.3.0/24`, at most /16 for IPv4 or /32 for IPv6, typed exactly) can be banned permanently. |
| Whitelist | - | Addresses or networks that are never banned. |
| Flood guard | on, 200/s | New TCP connections from one address beyond 200 a second (bursts of 600 pass) are dropped, not banned. |
| SMTP block | on | Outgoing connections to port 25 are refused: spam sent through a VPN is the usual reason a provider suspends the server. |
| Torrent block | off | Xray refuses BitTorrent (sniffing on its inbounds). Turning it on or off restarts Xray once. |

Customers are protected on purpose: a customer who mistypes the password
or the username (no such account: guesses at names that do not exist cannot
succeed and are never counted), or whose app keeps retrying an expired or
deleted account (every customer name ever seen is kept in
`/etc/ssh-only/ip-ban.names`), is never counted,
because the customers of one mobile operator often share one public address
(CGNAT) and a ban would cut all of them. Customers behind HAProxy or the WS
engine reach Dropbear from 127.0.0.1 and are not counted either. Never
banned: loopback and private addresses, this server's own addresses, the
whitelist, the website API's allowed single addresses, every address root
logged in from in the last 30 days (kept in `/etc/ssh-only/ip-ban.admins`,
since the journal may hold only a week) or is logged in from now, and
Cloudflare (CDN and Onering customers all arrive from its addresses, which
the flood guard skips too). A ban or an unban starts the count again, so an
unbanned address is not banned again for the same old failures. The
address is taken from the end of each log line: a username cannot get
someone else's address banned. Since root password guessing that arrives
from this server itself (through Squid or a customer's SSH tunnel) cannot be
banned, while root may log in with a password (`PermitRootLogin yes`),
OpenSSH refuses root *passwords* from loopback, this server's own
addresses and the OpenVPN/WireGuard customers' subnets
(`/etc/ssh/sshd_config.d/90-nadia-guard.conf`; a root SSH key still
works there). The same file gives customers tunnels only: forwarding to an
address (`-L`/`-D`, what VPN apps use) works, while listening ports on the
server, Unix socket, agent and X11 forwarding are refused (Dropbear runs
with `-g -k`: no root password, no remote forwarding). systemd's local sshd
socket (`sshd-unix-local.socket`) is masked, Squid's cache manager is closed
to `localhost` (customers' tunnels arrive from there), and nginx on 81 takes
connections from HAProxy only. Root may still log in with a password on
OpenSSH from anywhere else; Dropbear refuses root passwords everywhere
(once it has been restarted with `-g`). An admin connected to this server's
own VPN or tunnel must disconnect it (or use a key) to log in as root with a
password.

Bans are logged as `ip-ban` in the journal (menu `11`, or
`journalctl -t ip-ban`). fail2ban (Security hardening) can run beside it.

## /run/sshd

Debian and Ubuntu drop `/run/sshd` on every boot because `/run` is a tmpfs.
`sshd.service` normally re-creates it through `RuntimeDirectory`, but when
`sshd` is started outside systemd nothing does — and then every `sshd` restart
fails with *Missing privilege separation directory: /run/sshd*, which is what
several "could not restart SSH" reports come from.

This project provides it three ways: the installer creates it and writes
`/etc/tmpfiles.d/sshd.conf`, `ssh-guard.timer` runs 30 seconds after boot, and
`ssh-guard` creates it before doing anything. Keep the timer enabled.

On some provider images `ssh.socket` is disabled *and* systemd cannot start
`sshd` at all - the unit fails with `exit-code` even when `sshd -t` succeeds
and `/run/sshd` exists. Verified on one host: enabling `ssh.socket`, restarting
`ssh.service` and starting `sshd -D` by hand all ended immediately. There,
`ssh-guard` is the recovery path: it starts `/usr/sbin/sshd` directly (the
daemon double-forks, so it outlives the script). If that happens, do not
follow it with `systemctl restart ssh`, because that kills the daemon
`ssh-guard` just started.

## Testing the ports

A normal browser/curl test only proves the port answers HTTP. Inside the
tunnel, port 80/443 speak WebSocket, and the old config returned `444`
(connection closed with no reply) for anything else — which looks exactly
like a dead port. That is fixed: the site now serves a small landing page
(`/var/www/html/nadia/index.html`), so plain HTTP gets a real response.

```bash
# HTTP on 80 (and on 443 with a hostname that matches the certificate)
curl -sI http://SERVER_IP/            # expect HTTP/1.1 200 OK
curl -skI https://YOUR_DOMAIN/        # expect HTTP/1.1 200 OK

# WebSocket endpoint used by the VPN apps
curl -sI -H 'Upgrade: websocket' -H 'Connection: Upgrade' http://SERVER_IP/ssh

# What is actually listening
ss -tulpn | grep -E ':(80|443|8888)\b'
```

`menu` -> `12` -> `14` (Diagnosa Koneksi) shows the same information per port.

## Supported OS

Focused on these releases:

| Debian | Ubuntu |
|--------|--------|
| 11 (bullseye) | 20.04 LTS |
| 12 (bookworm) | 22.04 LTS |
| 13 (trixie) | 24.04 LTS |
| | 26.04 LTS |

Anything else (derivatives, newer point releases) still works with:

```bash
SSH_ONLY_ALLOW_OS=1 ./install.sh
```

Version differences are handled so the same config runs on all of them:

- **OpenVPN**: no `comp-lzo` (removed in OpenVPN 2.7, shipped by Ubuntu 26.04),
  GCM ciphers only, `data-ciphers` plus legacy `cipher` for older clients
- **nginx**: no `limit_nofile` (needs 1.19.10+) and no `worker_cpu_affinity`,
  so the config is accepted by nginx 1.18 (Ubuntu 20.04/22.04) and newer
- **speedtest**: uses the Ookla repo when it supports the release, otherwise
  falls back to the distro `speedtest-cli` package
- **sshd**: validates with `sshd -t` and keeps a known-good copy, so a
  difference between releases cannot lock you out

## REST API (ssh-ws, closed)

The ssh-ws engine opens a JSON REST API on port **8081** (`/api/status`,
`/api/sessions`, `/api/users`, `/api/stats`, and `/api/account/*` and
`/api/disconnect`, which create, renew, lock and delete accounts and end
sessions). It asks for a key from other addresses but answers `127.0.0.1`
without one, and every customer can reach `127.0.0.1` through an SSH tunnel.
Nothing in this project uses it, so [net-guard](#net-guard) closes it
completely, loopback included. `--api-port 0` in the ssh-ws unit should switch
it off at the source as well (not tested here: it needs a restart of the
engine, which drops every WS customer).

### net-guard

`net-guard.service` loads one nftables table of its own,
`inet ssh_only_guard`, which:

- refuses every connection to tcp/8081 (the API), loopback included;
- drops tcp/7100, 7200, 7300 (UDPGW) and tcp/81 (nginx behind HAProxy)
  unless they come from the server itself (tunnel clients reach UDPGW as
  `127.0.0.1:7300`, so they are unaffected);
- redirects SlowDNS's udp/5300 to udp/53;
- lets only HAProxy, Xray and root connect to the internal ports that take
  the client's address from the connection (PROXY protocol,
  X-Forwarded-For): HAProxy's 10080, 10082 and 10444 and Xray's inbounds
  (10001-10007, 10011-10043, 10443). A customer's SSH port forward runs as
  the customer and could otherwise claim any address there (the API's
  allowed IPs, Xray's Limit IP).

Nothing else in the firewall is read or changed: fail2ban's and your
provider's rules stay as they are. `nftables.service` flushes every table when
it starts, reloads or stops, so a drop-in
(`nftables.service.d/ssh-only-net-guard.conf`) applies net-guard again after
each of those. Commands: `net-guard status`, `net-guard check` (print and
validate without applying), `net-guard flush` (remove until the next boot or
apply).

`API_ALLOW` in `/etc/ssh-only/net-guard.conf` still lets listed outside
addresses reach 8081; the engine then wants its key.

## OpenVPN logins

OpenVPN checks username and password through its own PAM service,
`/etc/pam.d/openvpn`: customer accounts only (uid 1000-59999 with a nologin
shell). Root and system accounts are refused before any password is checked;
with the generic `login` service they could be guessed without limit, since
fail2ban watches sshd only.

**Customers' internet** (`ovpn-net`, `nadia-ovpn-net.service`): OpenVPN
sends a customer's whole traffic through the tunnel, so the server
translates it to its own address (NAT; earlier versions left this to the
operator, and customers connected without internet). The nftables table
`inet nadia_ovpn` also keeps them off this server itself, private,
link-local and CGNAT networks, each other, and SMTP (port 25), like
WireGuard. The TCP server uses 10.9.0.0/24 and the UDP server 10.9.1.0/24
(both used 10.9.0.0/24, so one server's replies went to the other's tunnel);
an update moves an old UDP server when nobody is connected to it. The
tables of WireGuard, OpenVPN and net-guard come back by themselves after
`systemctl restart nftables` (whose config flushes every table).

## Squid (3128)

`squid-rules` writes `/etc/squid/conf.d/nadia.conf`: Squid relays only to this
server's own addresses, and only to the ports customers use (22, 80, 90, 109,
143, 443, the extra SSH ports, 1194 and the HAProxy ports). `CONNECT ip:22`,
`:109`, `:143` payloads work (Debian's default allowed CONNECT to 443 only);
internal ports (81, 7300, 8081) and the rest of the internet are refused.
Login mode (Security Hardening -> 3) adds a user and password on top.
Changes are checked with `squid -k parse` and applied with
`squid -k reconfigure`, so connected clients stay connected.

## Cache & Log Cleaner

Runs automatically every day through `clean.timer`. To run it manually or toggle
the timer: `menu` -> `12` (System) -> `11` (Cache / Log Cleaner). Tunables live in
`/etc/ssh-only/clean.conf` (log retention, tmp age, backup retention, journal cap).

## Updating

Once installed on a VPS you do not need to reinstall to get new versions. Open
`menu` -> `12` (System) -> `12` (Update Script) and choose:

- **Check for update** — compares the installed revision with GitHub `main`;
  offers to update when a newer one exists.
- **Update now (force)** — pulls and deploys regardless.
- **Update info** — shows what an update replaces.

Update sources, in order: the local git checkout (if present, via `git pull`),
otherwise the GitHub tarball of the exact commit that was checked. A checkout
with uncommitted changes is refused rather than deployed. `/etc/ssh-only/.commit`
records the commit that was actually deployed. The management scripts
(`/usr/local/sbin`) and libraries (`/usr/local/sbin/lib`) are replaced, then
the new version's own steps run (`menu-update --post-update`): timers,
net-guard, certbot hooks, the API (restarted only when its code changed),
NoobzVPN, OpenVPN's NAT, conntrack, the anti-abuse table and its sshd rules
(`ip-ban install`; sshd is reloaded, sessions stay), Squid's cache manager
closed, `-g -k` added to Dropbear's unit (in effect at its next restart:
Dropbear is never restarted by an update), a standalone certificate moved
to webroot renewal, log caps, WireGuard, UDPGW, and Xray's config with
HAProxy's routes. Each is safe to run again; HAProxy is reloaded, not
restarted. Accounts, the SQLite
database and TLS certificates are not modified. Xray restarts once when the
new version changes its config (its users reconnect); nobody else is
disconnected. An update made by an older menu-update, which does not know
these steps, gets them within a minute (`expire-all` runs them once per
commit, as `nadia-post-update.service`).

If Xray will not start with a new config (a port taken since it was
checked), the previous config is put back at once and the failed one kept
as `/usr/local/etc/xray/.config.failed.json`; `xray-sync` tries again after
the cause is fixed.

## Reinstalling

`Update Script` replaces only the scripts. Use **Reinstall Script**
(`menu` -> `12` -> `17`) when you actually want the installer to run again and
reconfigure the machine: packages, SSH ports, Dropbear, Nginx, HAProxy (SNI),
certificates, SlowDNS, BadVPN UDPGW, OpenVPN, Telegram and the timers.

The reinstall downloads a fresh package from GitHub and runs `install.sh`, so
you answer the same prompts (domain, then 1=skip or 2=overwrite). Delete
nothing on purpose: accounts, `/etc/ssh-only/ssh.db`, SlowDNS keys and the
backup password are all kept.

## License

Apache License 2.0
