# SSH-Only VPN & Tunneling AutoScript

Enterprise-grade SSH management system for Rocky Linux 9, RHEL, and CentOS. Designed as a 1:1 dedicated SSH-only edition of `autoscript`.

## Features

- **SSH Stack**: OpenSSH (22, 3303), Dropbear SSH (109), GO-TUNNEL PRO SSH-WebSocket (80, 443, 8888), BadVPN UDPGW (7300), OpenVPN TCP (1194).
- **SSL/TLS & Reverse Proxy**: HAProxy SNI multiplexing & Nginx enterprise routing with automatic Let's Encrypt SSL certificates.
- **Account Management**: Add SSH, Trial SSH (60m/2h/1d), Renew SSH, Delete SSH (soft-delete recovery), List SSH, Search & Config view, Recovery pass.
- **Auto Bulk Generator**: Generate multiple SSH accounts at once.
- **Live Monitor & Enforcement**: Live session inspector with bandwidth correlation, strict IP limit enforcement (`limit-ip-ssh`), auto-expire daemon (`auto-expire`).
- **SQLite Database**: Native SQLite storage (`/etc/ssh-only/ssh.db`) with WAL journal mode and full audit logging.
- **System Tools**: Dynamic RAM-aware swap management, DNS Changer, Timezone Changer, Dropbear Version Compiler, Service Status Inspector, Telegram Notification setup, Encrypted Backup & Restore.

## Installation

### Fast Install (Git Clone)

```bash
sudo dnf update -y
sudo dnf install git screen -y
git clone https://github.com/nadiavpn/ssh-only
cd ssh-only
chmod +x install.sh
screen -S install ./install.sh
```

### Manual Install

Simply upload the `ssh-only` folder to your VPS, enter the directory, and run:

```bash
chmod +x install.sh
./install.sh
```

### Kalau Disconnect
```bash
screen -r install
```


### Uninstall
```bash
git clone https://github.com/nadiavpn/ssh-only
cd ssh-only
chmod +x install.sh
screen -S install ./install.sh
```

### Command Usage

After installation, access the management panel anytime by running:

```bash
menu
```

## Supported OS

- Rocky Linux 9 (Recommended)
- AlmaLinux 9 / RHEL 9 / CentOS Stream 9

## License

Apache License 2.0
