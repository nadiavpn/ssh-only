# Nadia VPN SSH Only

Nadia VPN SSH Only management system for **Debian 13 (trixie)** and **Ubuntu 22.04 / 24.04**.

> The installer aborts on any other OS. RHEL / CentOS / AlmaLinux are not supported.

## Features

- **SSH Stack**: OpenSSH (22, 3303, 222, 2269, 777, 444, 555, 999), Dropbear SSH (90 and 109, built from source, 2019.78), GO-TUNNEL PRO SSH-WebSocket (80, 443, 8888), BadVPN UDPGW (7300), OpenVPN TCP (1194).

  Ports 80 and 443 are served by HAProxy, so SSH on those goes through it as
  WS/TLS rather than through sshd directly. Port 109 is kept because the SSH
  WebSocket proxy and SlowDNS forward into it. The installer skips any extra
  port another service already holds, and validates `sshd_config` with
  `sshd -t` before restarting — a bad file is rolled back automatically.
- **BadVPN UDPGW**: UDP gateway on `127.0.0.1:7300`, compiled from source (`ambrop72/badvpn`, tag 1.999.130, UDPGW-only build). Needed for UDP traffic — games, VoIP and DNS-over-UDP — inside an SSH tunnel. Managed as `badvpn.service`.

  Building it uses two methods in order: the repo's own gcc script
  (`compile-udpgw.sh`), then cmake with `-DCMAKE_POLICY_VERSION_MINIMUM=3.5`.
  The second flag exists because cmake 3.31+ (Debian 13, Ubuntu 24.04) rejects
  badvpn's `cmake_minimum_required(2.8)`. Output goes to
  `/var/log/badvpn-build.log`; if both builds fail, the installer prints the
  last lines and continues — only UDPGW stays unavailable.
- **SlowDNS (SSH over DNS)**: DNSTT server on udp/53 (udp/5300 is redirected to it) -> Dropbear, for networks that only allow DNS. Includes install/repair, key management, service control, and ready-to-share client config.
- **UDP Custom (ziVPN)**: UDP tunnelling server for the ziVPN Tunnel app. Menu: System -> 12. Binary from `zahidbd2/udp-zivpn` v1.4.9 (`/usr/local/bin/zivpn`), config in `/etc/zivpn/config.json`, service `zivpn.service`. Default `listen` is `:36712` (a single free high port). A range (e.g. `20000-30000`) also works; the menu refuses one that includes udp/53 or 5300, which SlowDNS needs. **Every SSH account works in ZiVPN too, with the same password**: the password list is rebuilt from the active SSH accounts whenever one is created, renewed, recovered, expired or deleted (`zivpn-sync` does it by hand), and the account details shown on screen and sent to Telegram include the ZiVPN block. ZiVPN has no usernames, so Limit IP is not enforced there. Extra passwords outside the SSH accounts are set in the menu (`/etc/ssh-only/zivpn-extra`); `zi`, the app's public default, is always refused. zivpn restarts only when the list changes, which drops connected ZiVPN users for a moment. The config holds customer passwords, so it is `chmod 600`.

  Note on `1-65535`: that range includes the ports SlowDNS and BadVPN use. The
  panel warns about it, and menu option 4 lets you set a narrower range (for
  example `36712` or `20000-30000`).
- **SSL/TLS & Reverse Proxy**: HAProxy SNI routing & Nginx enterprise routing with automatic Let's Encrypt SSL certificates. Falls back to a self-signed certificate if ACME fails, so TLS never blocks the install.

  On port 443 HAProxy reads the TLS ClientHello (SNI) and routes:
  our own hostnames (`domain`, `www.domain`) to the web/WebSocket stack,
  and any other SNI — including the hostname a VPN app invents — to SSH.
  Clients that do not send SNI still work through the HTTP sniff fallback.
- **Account Management**: Add SSH, Trial SSH (60m/2h/1d), Renew SSH, Delete SSH (soft-delete recovery), List SSH, Search & Config view, Recovery pass. One SSH account covers every transport: OpenSSH, Dropbear, WS/TLS, SlowDNS (forwards to Dropbear), BadVPN UDPGW and ZiVPN (same password).
- **Auto Bulk Generator**: Generate multiple SSH accounts at once.
- **Live Monitor & Enforcement**: Live session inspector with bandwidth correlation, strict IP limit enforcement (`limit-ip-ssh`), auto-expire daemon (`auto-expire`).
- **Automatic Cache & Log Cleaner**: daily systemd timer (`clean.timer`) that purges apt cache, vacuums the journal, trims tmp and oversized logs, deletes old backups, and drops the page cache. Manual menu: System -> Cache / Log Cleaner.
- **Self-Update**: pull the latest management scripts straight from GitHub without reinstalling. Menu: System -> Update Script (check / force update). Accounts, database, certificates and installed services are left untouched.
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

1. Open the panel: `menu` -> `9` (SlowDNS) -> `1` (Install / Repair).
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

## Port map

| Service | Ports |
|---------|-------|
| OpenSSH | 22, 3303, 222, 2269, 777, 444, 555, 999 |
| Dropbear | 90, 109, 143 (109 is where WS/SlowDNS forward) |
| WS / Any TLS | 443, 8443, 2083 |
| SSH Direct (TLS) | 443, 447 (stream starting with `SSH-` goes to Dropbear) |
| WS / Any plain | 80, 8080, 2082, 8880 |
| SSH-WebSocket direct | 8888 |
| BadVPN UDPGW | 7300 (local only: clients reach it inside the SSH tunnel) |
| SlowDNS (DNSTT, udp) | 53 (5300 redirected to 53) |
| OpenVPN TCP | 1194 |
| OpenVPN UDP | 25000 |
| Squid Proxy | 3128 (relays to this server only) |
| ssh-ws REST API | 8081 (local only, see [net-guard](#net-guard)) |
| UDP Custom (ziVPN) | udp 36712 by default (any port/range you set) |

Not yet included (needs its own component): OHP (9080/9088).

## Wild HTTP payloads (mesin WS)

The default WS engine is nginx + `ssh-ws` (Go). It only accepts real
WebSocket upgrades, so an odd payload such as `GET /cdn-cgi/trace HTTP/69`
is rejected.

The repository `nadiavpn/sshws` carries a pure-C `ssh-ws` that accepts **any**
method, path and HTTP version and answers 200 OK / 101. It is glibc x86_64
(not musl), so it runs on Debian/Ubuntu.

Engine versions: `nadiavpn/sshws` holds v1.4.0 while the upstream project it
was forked from shipped v1.3.1. The installer pulls the `nadiavpn` build, and
`menu` -> `5` -> `15` (Mesin WS) shows and can swap the active engine, keeping
the Go engine on disk for rollback.

It is installed **automatically by the installer** (amd64 hosts): the Go engine
is kept as `/usr/local/bin/ssh-ws.go`, and if the C binary fails to start the
Go engine is restored and the install continues. Skip it with
`SSH_ONLY_WILD=0 ./install.sh`.

HAProxy now routes WS/wild traffic straight to the engine (`default_backend
ssh_ws` -> 127.0.0.1:8888), the way that project does, instead of through
nginx. nginx still serves ACME, the REST API and the landing page.

- option 1 installs the C binary (amd64 only) and keeps the Go one as
  `/usr/local/bin/ssh-ws.go`; if it fails to start, the Go engine is restored
  automatically
- option 3 sends a deliberate `HTTP/69` request to port 8888 so you can see
  the difference
- option 4 goes back to the Go engine

This is third-party software running as root. Install it only if you trust it.

## Menu map

Main menu:

| Key | Panel |
|-----|-------|
| 1 | SSH / OpenVPN Panel |
| 2 | Auto Bulk Create (SSH) |
| 3 | Account Cleaner |
| 4 | User Checker |
| 5 | System Menu |
| 6 | Backup / Restore |
| 7 | Dropbear Manager |
| 8 | Domain & Certificate |
| 9 | SlowDNS (SSH over DNS) |
| 00 | Banner SSH (/etc/issue.net) |
| 10 | Update Script (same as System -> 11) |

System menu (`5`):

| Key | Item |
|-----|------|
| 1 | Change Domain / Renew SSL |
| 2 | Change DNS |
| 3 | Speedtest |
| 4 | Dropbear Version |
| 5 | Change Timezone |
| 6 | Service Status |
| 7 | **Diagnosa Koneksi** (ports, services, firewall, key files) |
| 8 | Telegram Setup |
| 9 | SlowDNS |
| 10 | Cache / Log Cleaner |
| 11 | Update Script (scripts only, no reinstall) |
| 12 | UDP Custom (ziVPN) |
| 13 | Banner SSH |
| 14 | Reinstall Script (re-run the full installer) |
| 15 | Mesin WS / Wild HTTP |
| 16 | Security Hardening (fail2ban / root login / squid) |
| 17 | Uninstall Script |

If a VPN client cannot connect, run `menu` -> `5` -> `7` first: that screen shows
which service is down or which port is not listening.

## Which WS engine is active, and what it does to port 80

`menu` -> `5` -> `15` (Mesin WS) installs and switches the pure-C engine.
Confirmed behaviour on the live host, worth knowing before switching:

| Engine | Plain HTTP `GET /` on port 80 | Port 80/443 for clients |
|--------|-------------------------------|--------------------------|
| Go (GO-TUNNEL, engine v1.3.1) | real landing page (nginx, via HAProxy) | WebSocket + HTTP |
| Pure C (`nadiavpn/sshws`, v1.4.0) | **`101 Switching Protocols` for any request** | WebSocket only |

With the C engine active the landing page and the ACME validation files are no
longer reachable on port 80.

**Issuing a certificate.** Let's Encrypt validates the HTTP-01 challenge on
port 80 only - the port cannot be moved, so `--http-01-port` is no help here.
Because HAProxy owns port 80 and the nginx fallback does not take effect, the
installer frees port 80 for a few seconds:

```bash
systemctl stop haproxy
certbot certonly --standalone --preferred-challenges http -d <domain> \
  --agree-tos --email admin@<domain> --non-interactive
systemctl start haproxy
```

That interrupts 80/443 for a few seconds (fine weekly). To avoid any
interruption, use DNS-01 with the Cloudflare API instead, since this domain
already runs on Cloudflare nameservers:

```bash
apt-get install -y python3-certbot-dns-cloudflare
printf 'dns_cloudflare_api_token = <TOKEN>\n' > /etc/letsencrypt/cf.ini
chmod 600 /etc/letsencrypt/cf.ini
certbot certonly --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cf.ini \
  -d <domain> --agree-tos --email admin@<domain> --non-interactive
```

The token is created in the Cloudflare dashboard (My Profile -> API Tokens,
"Edit zone DNS" for the domain) and never has to touch the server otherwise.
After either method, install it with:

```bash
cert-deploy
```

`cert-deploy` checks the certificate and key, copies them to
`/etc/ssh-only/xray.*` and `/etc/haproxy/haproxy.pem`, validates the HAProxy
config (putting the old file back if it fails) and **reloads** HAProxy, so
nobody is disconnected. It also runs after every automatic renewal, through
`/etc/letsencrypt/renewal-hooks/deploy/ssh-only.sh`; the matching `pre` and
`post` hooks stop and start HAProxy around standalone renewals only. The
installer does not stop HAProxy at all while the current certificate has more
than 30 days left. `menu` -> Domain & Certificate -> Renew does the standalone
issuance above, asks first, and never deletes the certificate in use.

The nginx fallback in the HAProxy `http_in` frontend (`use_backend nginx_http
if is_acme`) does not take effect on this setup. Verified on HAProxy 3.0.11 by
removing the unchained `tcp-request content accept` and adding
`check-send-proxy` to the nginx backend: port 80 still reaches the WS engine.
The rule is kept in the config with a comment so it is ready if the routing is
ever reworked, and the working renewal command is recorded next to it.

## Security hardening

Everything in this section is optional and is **never applied by the
installer**. It changes system security in ways that can affect existing
clients, so it lives behind a menu you have to walk through:

`menu` -> `5` (System) -> `16` (Security Hardening)

| Option | What it does | Risk |
|--------|--------------|------|
| 1. fail2ban | Bans an IP for 1 hour after 5 failed SSH logins in 10 minutes. Watches exactly the SSH ports in `sshd_config`, uses the systemd journal as backend, and always ignores loopback and the private ranges. | Low. It cannot lock you out of a session that is already open, and `fail2ban-client set sshd unbanip <IP>` undoes a ban. |
| 2. Root login | Sets `PermitRootLogin`. "Key only" is the recommended setting. | **Read the warning.** If the provider panel logs in as root with a password, key-only closes that door too. The script refuses the change when `/root/.ssh/authorized_keys` is empty and rolls back a config `sshd` rejects. |
| 3. Squid 3128 | Adds a login on top of the default (which already relays only to this server), with the username and password you type. | Medium. Clients have to be given the credentials, otherwise their proxy stops working. The old config is restored automatically if `squid -k parse` or the restart fails. |

`fail2ban` is installed on demand; if the package is unavailable the install
is aborted with a message instead of leaving a broken jail behind.

The VPN accounts themselves always use the `nologin` shell, so
`PermitRootLogin` has no effect on them.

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

`menu` -> `5` -> `7` (Diagnosa Koneksi) shows the same information per port.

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

## REST API (ssh-ws)

The SSH-WebSocket proxy ships a JSON REST API, reachable on the server IP at
port **8081**:

| Endpoint | Contents |
|----------|----------|
| `/api/status` | proxy status |
| `/api/sessions` | all sessions |
| `/api/sessions/active` | sessions active now |
| `/api/users` | users seen |
| `/api/stats` | totals |

Example:

```bash
curl -s http://YOUR_SERVER_IP:8081/api/status | jq
curl -s http://YOUR_SERVER_IP:8081/api/sessions/active | jq
```

Run these on the server (or through an SSH tunnel: `ssh -L 8081:127.0.0.1:8081
root@YOUR_SERVER_IP`). `--api-port 0` in the service disables the API entirely.

> **The API has no authentication.** Besides listing usernames, client IPs
> and bandwidth, it has endpoints that create, renew, lock and delete
> accounts and disconnect sessions (`/api/account/*`, `/api/disconnect`).
> It is therefore **not reachable from the internet**: [net-guard](#net-guard)
> drops port 8081 from anything but the server itself.

### net-guard

The ssh-ws engine binds the API (8081) and its UDPGW (7300) on every
interface. `net-guard.service` loads one nftables table of its own,
`inet ssh_only_guard`, which:

- drops tcp/8081 and tcp/7300 unless they come from the server itself
  (tunnel clients reach UDPGW as `127.0.0.1:7300`, so they are unaffected);
- redirects SlowDNS's udp/5300 to udp/53.

Nothing else in the firewall is read or changed: fail2ban's and your
provider's rules stay as they are. Commands: `net-guard status`, `net-guard
check` (print and validate without applying), `net-guard flush` (remove until
the next boot or apply).

To let a dashboard on another server use the API, list its address in
`/etc/ssh-only/net-guard.conf` and apply:

```bash
echo 'API_ALLOW="203.0.113.7"' > /etc/ssh-only/net-guard.conf
net-guard
```

## Cache & Log Cleaner

Runs automatically every day through `clean.timer`. To run it manually or toggle
the timer: `menu` -> `5` (System) -> `10` (Cache / Log Cleaner). Tunables live in
`/etc/ssh-only/clean.conf` (log retention, tmp age, backup retention, journal cap).

## Updating

Once installed on a VPS you do not need to reinstall to get new versions. Open
`menu` -> `5` (System) -> `11` (Update Script) and choose:

- **Check for update** — compares the installed revision with GitHub `main`;
  offers to update when a newer one exists.
- **Update now (force)** — pulls and deploys regardless.
- **Update info** — shows what an update replaces.

Update sources, in order: the local git checkout (if present, via `git pull`),
otherwise the GitHub tarball of the exact commit that was checked. A checkout
with uncommitted changes is refused rather than deployed. `/etc/ssh-only/.commit`
records the commit that was actually deployed. Only the management scripts
(`/usr/local/sbin`) and libraries (`/usr/local/sbin/lib`) are replaced, and
net-guard and the certbot hooks are (re)applied; accounts, the SQLite
database, TLS certificates and running services are not modified, and nobody
is disconnected.

## Reinstalling

`Update Script` replaces only the scripts. Use **Reinstall Script**
(`menu` -> `5` -> `12`) when you actually want the installer to run again and
reconfigure the machine: packages, SSH ports, Dropbear, Nginx, HAProxy (SNI),
certificates, SlowDNS, BadVPN UDPGW, OpenVPN, Telegram and the timers.

The reinstall downloads a fresh package from GitHub and runs `install.sh`, so
you answer the same prompts (domain, then 1=skip or 2=overwrite). Delete
nothing on purpose: accounts, `/etc/ssh-only/ssh.db`, SlowDNS keys and the
backup password are all kept.

## License

Apache License 2.0
