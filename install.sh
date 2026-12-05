#!/bin/bash
# ========================================================
# Project: SSH-Only VPN Script by risqinf
# Description: AutoScript SSH & Tunneling Management System
# Developed for Rocky Linux 9 / RHEL / CentOS
# Version: 1.0.0
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/risqinf/ssh-only
# ========================================================
AS_VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
[[ -z "$SCRIPT_DIR" ]] && SCRIPT_DIR="$(pwd)"

# --- Color Definitions ---
NC='\033[0m'
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
LIGHT='\033[0;37m'

# --- UI Helpers ---
print_header() {
  clear
  echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${PURPLE}         ◎ ENTERPRISE SSH-ONLY VPN INSTALLER ◎              ${NC}"
  echo -e "${PURPLE}                    version ${AS_VERSION}                     ${NC}"
  echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

print_success() { echo -e "${GREEN}[OK]${NC} $1"; }
print_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
print_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
print_error() { echo -e "${RED}[ERROR]${NC} $1"; }

check_service() {
  local svc="$1"
  local fatal="${2:-}"
  if systemctl is-active --quiet "$svc"; then
    print_success "Service '$svc' is active."
    return 0
  fi
  print_error "Service '$svc' failed to start."
  systemctl status "$svc" --no-pager -l 2>/dev/null | head -n 15
  if [[ "$fatal" == "fatal" ]]; then
    print_error "Critical service '$svc' is not running. Aborting installation."
    exit 1
  fi
  return 1
}

# --- Resource detection & auto-tuning ---
detect_resources() {
  CPU_CORES=$(nproc 2>/dev/null)
  [[ "$CPU_CORES" =~ ^[0-9]+$ ]] || CPU_CORES=1
  RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null)
  [[ "$RAM_MB" =~ ^[0-9]+$ ]] || RAM_MB=1024

  if ((RAM_MB <= 1280)); then
    TIER="1GB"
    NGX_CONN=4096
    HA_MAXCONN=8192
    NET_BUF=16777216
  elif ((RAM_MB <= 2560)); then
    TIER="2GB"
    NGX_CONN=16384
    HA_MAXCONN=32768
    NET_BUF=33554432
  elif ((RAM_MB <= 5120)); then
    TIER="4GB"
    NGX_CONN=65535
    HA_MAXCONN=100000
    NET_BUF=67108864
  else
    TIER="8GB+"
    NGX_CONN=131072
    HA_MAXCONN=200000
    NET_BUF=134217728
  fi

  NGX_RLIMIT=$((NGX_CONN + 1024))
  FILE_MAX=$(((NGX_CONN * CPU_CORES) + 100000))
  ((FILE_MAX < 262144)) && FILE_MAX=262144

  TCP_RMEM_MAX=$NET_BUF
  TCP_WMEM_MAX=$NET_BUF
}

if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}Error: This script must be run as root!${NC}"
  exit 1
fi

detect_resources

# Password Root Change
print_header
echo -e "${LIGHT}Preparation: Security Hardening${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
while true; do
  read -rsp "Enter new root password: " root_pass
  echo
  if [[ -z "$root_pass" ]]; then
    print_error "Root password cannot be empty."
    continue
  fi
  if [[ ${#root_pass} -lt 8 ]]; then
    print_warn "Password is shorter than 8 characters. Use a stronger one."
  fi
  read -rsp "Confirm new root password: " root_pass2
  echo
  [[ "$root_pass" == "$root_pass2" ]] && break
  print_error "Passwords do not match. Try again."
done
echo "root:$root_pass" | chpasswd
print_success "Root password updated successfully."

# Backup encryption password (stored securely in /etc/ssh-only)
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
mkdir -p /etc/ssh-only
chmod 700 /etc/ssh-only
while true; do
  read -rsp "Enter backup encryption password: " backup_pass
  echo
  if [[ -z "$backup_pass" ]]; then
    print_error "Backup password cannot be empty."
    continue
  fi
  if [[ ${#backup_pass} -lt 8 ]]; then
    print_warn "Backup password is shorter than 8 characters. Use a stronger one."
  fi
  read -rsp "Confirm backup encryption password: " backup_pass2
  echo
  [[ "$backup_pass" == "$backup_pass2" ]] && break
  print_error "Passwords do not match. Try again."
done
printf '%s' "$backup_pass" >/etc/ssh-only/backup.pass
chmod 600 /etc/ssh-only/backup.pass
unset root_pass root_pass2 backup_pass backup_pass2
print_success "Backup password saved to /etc/ssh-only/backup.pass (chmod 600)."
sleep 1

print_info "Updating system repositories..."
dnf install epel-release -y >/dev/null 2>&1
dnf makecache >/dev/null 2>&1

print_info "Installing core dependencies..."
dnf install wget curl openssl sudo binutils coreutils gnupg2 bc vnstat htop lsof jq sqlite tar gzip python3 ruby rubygems -y >/dev/null 2>&1
gem install lolcat >/dev/null 2>&1

systemctl enable vnstat --now >/dev/null 2>&1
systemctl restart vnstat >/dev/null 2>&1
print_success "Core packages installed."

print_info "Optimizing DNS resolution..."
# Lock resolv.conf so NetworkManager / dhclient do not overwrite it on reboot.
if command -v nmcli >/dev/null 2>&1; then
  for c in $(nmcli -t -f NAME connection show 2>/dev/null); do
    nmcli connection modify "$c" ipv4.dns "8.8.8.8,1.1.1.1" ipv4.ignore-auto-dns yes ipv4.dns-priority -1 >/dev/null 2>&1
  done
fi
mkdir -p /etc/NetworkManager/conf.d 2>/dev/null
if [ -d /etc/NetworkManager/conf.d ]; then
  printf '[main]\ndns=none\n' >/etc/NetworkManager/conf.d/90-dns-none.conf
  systemctl restart NetworkManager >/dev/null 2>&1
fi
if [ -w /etc/resolv.conf ] || [ ! -L /etc/resolv.conf ]; then
  printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' >/etc/resolv.conf
fi
systemctl disable --now systemd-resolved >/dev/null 2>&1
OUTIFACE=$(ip -4 route ls 2>/dev/null | grep default | grep -Po '(?<=dev )(\S+)' | head -1)
[[ -n "$OUTIFACE" ]] && echo "$OUTIFACE" >/etc/ssh-only/iface 2>/dev/null
print_success "DNS configured (locked against NetworkManager override here)."

print_info "Configuring SSH Access..."
cd /etc/ssh || exit 1
sed -i 's/#Port 22/Port 22/g' sshd_config
sed -i 's/#PermitRootLogin.*/PermitRootLogin yes/g' sshd_config
sed -i 's/#PasswordAuthentication.*/PasswordAuthentication yes/g' sshd_config
sed -i 's/PasswordAuthentication no/PasswordAuthentication yes/g' sshd_config
grep -q "Port 3303" sshd_config || echo -e "Port 3303" >>sshd_config
cd /root || exit 1
systemctl daemon-reload
systemctl restart sshd
print_success "SSH Hardening complete (Port 22, 3303)."

print_info "Registering nologin shell in /etc/shells..."
touch /etc/shells
for s in /usr/sbin/nologin /sbin/nologin /bin/false; do
  [[ -e "$s" ]] && { grep -qxF "$s" /etc/shells || echo "$s" >>/etc/shells; }
done
print_success "nologin shell registered."

print_info "Configuring rsyslog for /var/log/secure..."
dnf install rsyslog -y >/dev/null 2>&1
if ! grep -rqs 'authpriv\.\*' /etc/rsyslog.conf /etc/rsyslog.d/ 2>/dev/null; then
  echo 'authpriv.*    /var/log/secure' >/etc/rsyslog.d/00-ssh-only-secure.conf
fi
systemctl enable rsyslog --now >/dev/null 2>&1
systemctl restart rsyslog >/dev/null 2>&1
print_success "rsyslog active (authpriv -> /var/log/secure)."

print_info "Preparing system directories..."
mkdir -p /etc/ssh-only/limit/ip/ssh
mkdir -p /etc/ssh-only/limit/database/ssh
mkdir -p /etc/ssh-only/recovery/ssh
print_success "Directories created."

# Copy Menu & Scripts Logic (Supports local git clone or manual folder upload out-of-the-box!)
REPO_OWNER="risqinf"
REPO_NAME="ssh-only"
REPO_BRANCH="main"
REPO_TARBALL="https://github.com/${REPO_OWNER}/${REPO_NAME}/archive/refs/heads/${REPO_BRANCH}.tar.gz"

menu_install_logic() {
  print_info "Installing SSH-Only management scripts & libraries..."

  local srcdir=""
  local tmpdir=""

  if [[ -n "$SCRIPT_DIR" && -d "$SCRIPT_DIR/scripts" ]]; then
    srcdir="$SCRIPT_DIR"
    print_success "Detected local installation files from: $srcdir"
  elif [[ -d "$(pwd)/scripts" ]]; then
    srcdir="$(pwd)"
    print_success "Detected local installation files from: $srcdir"
  elif [[ -d "./scripts" ]]; then
    srcdir="$(pwd)"
    print_success "Detected local installation files from: $srcdir"
  else
    tmpdir=$(mktemp -d)
    print_info "Downloading management package from GitHub..."
    wget -qO "$tmpdir/repo.tar.gz" "$REPO_TARBALL" || curl -fsSL "$REPO_TARBALL" -o "$tmpdir/repo.tar.gz"
    tar -xzf "$tmpdir/repo.tar.gz" -C "$tmpdir" >/dev/null 2>&1
    srcdir="$tmpdir/${REPO_NAME}-${REPO_BRANCH}"
    [[ ! -d "$srcdir" ]] && srcdir=$(find "$tmpdir" -maxdepth 1 -type d ! -path "$tmpdir" | head -1)
  fi

  if [[ -z "$srcdir" || ! -d "$srcdir" ]]; then
    print_error "Failed to locate installation scripts directory."
    exit 1
  fi

  mkdir -p /usr/local/sbin/lib

  if [[ -d "$srcdir/scripts/lib" ]]; then
    install -m 0644 "$srcdir/scripts/lib/"*.sh /usr/local/sbin/lib/ 2>/dev/null
  fi

  # Install command scripts into /usr/local/sbin (strip .sh extension)
  if [[ -d "$srcdir/scripts" ]]; then
    find "$srcdir/scripts" -type f -name '*.sh' ! -path '*/lib/*' | while read -r file; do
      name=$(basename "$file" .sh)
      install -m 0755 "$file" "/usr/local/sbin/$name"
    done
  fi

  # Install main menu command
  if [[ -f "$srcdir/scripts/menu/menu.sh" ]]; then
    install -m 0755 "$srcdir/scripts/menu/menu.sh" /usr/local/sbin/menu
  fi

  # Install uninstaller command
  [[ -f "$srcdir/uninstall.sh" ]] && install -m 0755 "$srcdir/uninstall.sh" /usr/local/sbin/uninstall

  [[ -n "$tmpdir" && -d "$tmpdir" ]] && rm -rf "$tmpdir"
  print_success "Menu scripts and libraries integrated."
}

if [[ -f "/usr/local/sbin/menu" ]]; then
  print_warn "Menu scripts already exist."
  echo -e "1) Skip\n2) Update Menu"
  read -rp "Select [1-2]: " menu_choice
  [[ "$menu_choice" == "2" ]] && menu_install_logic
else
  menu_install_logic
fi

print_info "Initializing account database (SQLite)..."
if [[ -f /usr/local/sbin/lib/db.sh ]]; then
  . /usr/local/sbin/lib/db.sh
  db_init
  print_success "Database initialized at /etc/ssh-only/ssh.db."
else
  print_error "Database library missing; menu may not function."
fi

print_info "Hardening Firewall (firewalld - strict allowlist)..."
dnf install firewalld -y >/dev/null 2>&1
systemctl enable firewalld --now >/dev/null 2>&1

firewall-cmd --set-default-zone=public >/dev/null 2>&1
firewall-cmd --permanent --zone=public --set-target=default >/dev/null 2>&1

firewall-cmd --permanent --zone=public --remove-port=1-65535/tcp >/dev/null 2>&1
firewall-cmd --permanent --zone=public --remove-port=1-65535/udp >/dev/null 2>&1

firewall-cmd --permanent --zone=public --add-port=22/tcp >/dev/null 2>&1   # OpenSSH
firewall-cmd --permanent --zone=public --add-port=3303/tcp >/dev/null 2>&1 # OpenSSH (alt)
firewall-cmd --permanent --zone=public --add-port=109/tcp >/dev/null 2>&1  # Dropbear
firewall-cmd --permanent --zone=public --add-port=80/tcp >/dev/null 2>&1   # HTTP
firewall-cmd --permanent --zone=public --add-port=443/tcp >/dev/null 2>&1  # HTTPS/TLS
firewall-cmd --permanent --zone=public --add-port=7300/udp >/dev/null 2>&1 # BadVPN UDPGW
firewall-cmd --permanent --zone=public --add-port=1194/tcp >/dev/null 2>&1 # OpenVPN TCP

firewall-cmd --reload >/dev/null 2>&1
print_success "Firewall locked down (allowlist only)."

print_info "Applying network tuning for ${TIER} tier (${RAM_MB} MB RAM, ${CPU_CORES} CPU)..."
# Use a dedicated drop-in: survives unrelated packages that rewrite /etc/sysctl.conf.
cat >/etc/sysctl.d/99-ssh-only.conf <<EOF
net.ipv4.ip_forward = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = ${TCP_RMEM_MAX}
net.core.wmem_max = ${TCP_WMEM_MAX}
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_rmem = 4096 87380 ${TCP_RMEM_MAX}
net.ipv4.tcp_wmem = 4096 65536 ${TCP_WMEM_MAX}
net.ipv4.tcp_low_latency = 1
net.ipv4.tcp_max_syn_backlog = 8192
fs.file-max = ${FILE_MAX}
EOF
sysctl --system >/dev/null 2>&1
print_success "Network stack optimized."

print_header
echo -e "${LIGHT}Step 2: Server Identification${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
while true; do
  read -rp "Input Domain Name: " domain
  if [[ -n "$domain" ]]; then break; else print_error "Domain cannot be empty."; fi
done
echo -e "$domain" >/etc/ssh-only/domain
print_success "Domain set to: $domain"
sleep 1

# Install Dropbear 2019
dropbear_install_logic() {
  print_info "Compiling Dropbear 2019.78 for Rocky Linux 9..."
  dnf groupinstall "Development Tools" -y >/dev/null 2>&1
  dnf install zlib-devel wget bzip2 -y >/dev/null 2>&1
  cd /usr/local/src || exit 1
  wget -q --no-check-certificate https://matt.ucc.asn.au/dropbear/releases/dropbear-2019.78.tar.bz2 ||
    wget -q --no-check-certificate https://dropbear.nl/mirror/releases/dropbear-2019.78.tar.bz2
  tar xjf dropbear-2019.78.tar.bz2 >/dev/null 2>&1
  cd dropbear-2019.78 || exit 1
  ./configure --prefix=/usr --sysconfdir=/etc/dropbear >/dev/null 2>&1
  make -j"$(nproc)" >/dev/null 2>&1
  make install >/dev/null 2>&1
  cd ..
  rm -fr dropbear*

  cat >/etc/systemd/system/dropbear.service <<'EOF'
[Unit]
Description=Dropbear SSH Server
After=network.target rsyslog.service

[Service]
Type=simple
ExecStart=/usr/sbin/dropbear -F -p 109 -b /etc/issue.net -r /etc/dropbear/dropbear_rsa_host_key -W 65536
Restart=always

[Install]
WantedBy=multi-user.target
EOF

  mkdir -p /etc/dropbear
  [ -f /etc/dropbear/dropbear_rsa_host_key ] || dropbearkey -t rsa -f /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1
  cat >/etc/issue.net <<'ISSUE_EOF'

<p style="text-align:left"><b><font color="green">MANTAP BERHASIL CONECT VPN NYA


<p style="text-align:left"><b><font color="green">kalau lelet beli premium biar lancar dan stabil ya joint grup TELEGRAM
👇
https://t.me/channel_Nadia_Store

<p style="text-align:left"><b><font color="green">telegram channel
https://t.me/channel_Nadia_Store

<p style="text-align:left"><b><font color="green"> ingat beli vpn nya di
👇
https://www.nadiavpn.web.id/login
ISSUE_EOF
  echo "clear ; menu" > ~/.profile
  systemctl daemon-reload
  systemctl enable dropbear --now >/dev/null 2>&1
  check_service dropbear
  print_success "Dropbear installed and running on port 109."
}

print_header
echo -e "${LIGHT}Step 3: Component Installation${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

if systemctl is-active dropbear &>/dev/null; then
  print_success "Dropbear is already running."
else
  dropbear_install_logic
fi
cd /root || exit 1
rm -fr dropbear*

# Install SSH-over-WebSocket proxy: GO-TUNNEL PRO
SSHWS_VERSION="v1.3.0"
sshws_install_logic() {
  print_info "Installing SSH-WebSocket proxy (GO-TUNNEL PRO ${SSHWS_VERSION})..."

  local arch asset
  case "$(uname -m)" in
  x86_64) arch="linux-amd64" ;;
  aarch64) arch="linux-arm64" ;;
  armv7l) arch="linux-armv7" ;;
  *)
    print_error "Unsupported architecture: $(uname -m)"
    return 1
    ;;
  esac
  asset="ssh-ws-${SSHWS_VERSION}-${arch}.tar.gz"

  local base="https://github.com/risqinf/websocket-proxy/releases/download/${SSHWS_VERSION}"
  local tmp
  tmp="$(mktemp -d)"

  if ! wget -qO "${tmp}/ssh-ws.tar.gz" "${base}/${asset}"; then
    print_error "Failed to download ${asset}."
    rm -rf "$tmp"
    return 1
  fi

  tar -xzf "${tmp}/ssh-ws.tar.gz" -C "$tmp" >/dev/null 2>&1
  local bin
  bin=$(find "$tmp" -maxdepth 1 -type f -name 'ssh-ws-*' ! -name '*.tar.gz' ! -name '*.sha256' | head -1)
  [[ -z "$bin" ]] && bin=$(find "$tmp" -maxdepth 1 -type f -name 'ssh-ws' | head -1)

  if [[ -z "$bin" ]]; then
    print_error "ssh-ws binary not found in archive."
    rm -rf "$tmp"
    return 1
  fi
  install -m 0755 "$bin" /usr/local/bin/ssh-ws
  rm -rf "$tmp"

  cat >/etc/systemd/system/ssh-ws.service <<'EOF'
[Unit]
Description=GO-TUNNEL PRO SSH WebSocket Proxy
After=network.target dropbear.service
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/ssh-ws -b 0.0.0.0 -p 8888 -t 127.0.0.1:109 \
  -l /var/log/ssh-ws.log --auth-log /var/log/secure --api-port 8081
Restart=always
RestartSec=5
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable ssh-ws --now >/dev/null 2>&1
  check_service ssh-ws
  print_success "SSH-WebSocket proxy running on port 8888 (-> SSH 109)."
}

if systemctl is-active ssh-ws &>/dev/null; then
  print_success "SSH-WebSocket proxy already running."
else
  sshws_install_logic
fi

print_info "Configuring SELinux booleans for the proxy stack..."
if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" != "Disabled" ]]; then
  dnf install -y policycoreutils >/dev/null 2>&1 || true
  setsebool -P httpd_can_network_connect 1 2>/dev/null
  setsebool -P httpd_can_network_connect_db 1 2>/dev/null
  setsebool -P httpd_can_network_relay 1 2>/dev/null
  print_success "SELinux booleans applied."
fi

print_info "Obtaining SSL Certificates (Let's Encrypt)..."
dnf install socat lsof certbot -y >/dev/null 2>&1
systemctl stop httpd nginx >/dev/null 2>&1
certbot certonly --standalone --preferred-challenges http --agree-tos --email "admin@${domain}" -d "$domain" --non-interactive --keep-until-expiring || true

if [[ -f /etc/letsencrypt/live/$domain/fullchain.pem && -f /etc/letsencrypt/live/$domain/privkey.pem ]]; then
  cp "/etc/letsencrypt/live/$domain/fullchain.pem" /etc/ssh-only/xray.crt
  cp "/etc/letsencrypt/live/$domain/privkey.pem" /etc/ssh-only/xray.key
  chmod 644 /etc/ssh-only/xray.crt
  chmod 600 /etc/ssh-only/xray.key
  print_success "Let's Encrypt certificates issued."
else
  print_warn "Let's Encrypt failed for ${domain} (DNS/port 80 not ready?)."
  print_info "Generating a self-signed certificate instead so TLS keeps working..."
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650     -keyout /etc/ssh-only/xray.key -out /etc/ssh-only/xray.crt     -subj "/C=ID/ST=Jakarta/L=Jakarta/O=ssh-only/CN=${domain}" >/dev/null 2>&1
  chmod 644 /etc/ssh-only/xray.crt
  chmod 600 /etc/ssh-only/xray.key
  print_success "Self-signed certificate created."
  print_info "Re-run 'menu > 8 > 2' (Domain & Certificate > Renew) later for a real one."
fi

nginx_install_logic() {
  print_info "Configuring Nginx Enterprise Node..."
  dnf install nginx -y >/dev/null 2>&1

  cat >/etc/nginx/nginx.conf <<EOF
user nginx;
worker_processes auto;
worker_cpu_affinity auto;
worker_rlimit_nofile ${NGX_RLIMIT};

events {
    worker_connections ${NGX_CONN};
    multi_accept on;
    use epoll;
}

http {
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 300;
    keepalive_requests 10000;
    server_tokens off;

    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    access_log off;
    error_log /var/log/nginx/error.log crit;

    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;

    include /etc/nginx/risqinf.conf;
}
EOF

  cat >/etc/nginx/risqinf.conf <<EOF
upstream ssh_ws {
    server 127.0.0.1:8888;
    keepalive 32;
}

map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 127.0.0.1:81 default_server proxy_protocol;
    server_name ${domain};

    location /ssh {
        if (\$http_upgrade != "websocket") { return 444; }
        proxy_pass http://ssh_ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 7d;
        proxy_send_timeout 7d;
        proxy_buffering off;
    }

    location /risqinf/ {
        alias /var/www/html/risqinf/;
        autoindex on;
    }

    location / {
        if (\$http_upgrade != "websocket") { return 444; }
        proxy_pass http://ssh_ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 7d;
        proxy_send_timeout 7d;
        proxy_buffering off;
    }
}
EOF
  systemctl daemon-reload
  systemctl enable nginx --now >/dev/null 2>&1
  check_service nginx
  print_success "Nginx configuration complete."
}

if [[ -f "/etc/nginx/risqinf.conf" ]]; then
  print_warn "Nginx is already configured."
  echo -e "1) Skip\n2) Overwrite"
  read -rp "Select [1-2]: " nginx_choice
  [[ "$nginx_choice" == "2" ]] && nginx_install_logic
else
  nginx_install_logic
fi

haproxy_install_logic() {
  print_info "Configuring HAProxy Enterprise Balancing..."
  dnf install haproxy -y >/dev/null 2>&1

  mkdir -p /etc/haproxy
  cat /etc/ssh-only/xray.crt /etc/ssh-only/xray.key | tee /etc/haproxy/haproxy.pem >/dev/null
  chmod 600 /etc/haproxy/haproxy.pem

  cat >/etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    maxconn ${HA_MAXCONN}
    user haproxy
    group haproxy
    daemon
    tune.ssl.default-dh-param 2048

defaults
    log global
    mode tcp
    option tcplog
    timeout connect 5s
    timeout client 30m
    timeout server 30m

frontend http_in
    bind *:80
    mode tcp
    default_backend nginx_http

frontend tls_in
    bind *:443 ssl crt /etc/haproxy/haproxy.pem
    mode tcp
    tcp-request inspect-delay 5s
    acl is_http req.payload(0,10) -m reg -i ^(GET|POST|HEAD|PUT|OPTIONS|DELETE|PATCH|TRACE|CONNECT)
    tcp-request content accept if { req.len gt 0 }
    use_backend nginx_http if is_http
    default_backend ssh_direct

backend nginx_http
    mode tcp
    server nginx_node 127.0.0.1:81 send-proxy check

backend ssh_direct
    mode tcp
    server dropbear_node 127.0.0.1:109 check
EOF
  systemctl enable haproxy --now >/dev/null 2>&1
  check_service haproxy
  print_success "HAProxy Balancing complete."
}

if [[ -f "/etc/haproxy/haproxy.cfg" ]]; then
  print_warn "HAProxy is already configured."
  echo -e "1) Skip\n2) Overwrite"
  read -rp "Select [1-2]: " haproxy_choice
  [[ "$haproxy_choice" == "2" ]] && haproxy_install_logic
else
  haproxy_install_logic
fi

# Timers
cat >/etc/systemd/system/autoexpire.service <<'EOF'
[Unit]
Description=Auto-expire accounts (SSH)
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/expire-all
EOF

cat >/etc/systemd/system/autoexpire.timer <<'EOF'
[Unit]
Description=Run account auto-expire every minute

[Timer]
OnBootSec=60
OnUnitActiveSec=60
AccuracySec=15s
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat >/etc/systemd/system/limit-ip-ssh.service <<'EOF'
[Unit]
Description=SSH IP-limit enforcement
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/limit-ip-ssh
EOF

cat >/etc/systemd/system/limit-ip-ssh.timer <<'EOF'
[Unit]
Description=Run SSH IP-limit enforcement every 2 minutes

[Timer]
OnBootSec=90
OnUnitActiveSec=120
AccuracySec=15s
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat >/etc/systemd/system/backup.service <<'EOF'
[Unit]
Description=Account/database backup

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/backup
EOF

cat >/etc/systemd/system/backup.timer <<'EOF'
[Unit]
Description=Run backup hourly

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat >/etc/systemd/system/fixlog.service <<'EOF'
[Unit]
Description=Log maintenance
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fixlog
EOF

cat >/etc/systemd/system/fixlog.timer <<'EOF'
[Unit]
Description=Run log maintenance daily

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer

# Extra utilities
curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.rpm.sh | sudo bash >/dev/null 2>&1
sudo dnf install speedtest -y >/dev/null 2>&1

clear
echo -e "clear ; menu" >/root/.profile

# Dynamic Swap Management
swap_install_logic() {
  echo -e "-------------------------------------------------------"
  echo -e "            CONFIGURING DYNAMIC SWAP (RAM-aware)"
  echo -e "-------------------------------------------------------"

  FREE_DISK=$(df -k / | awk 'NR==2 {print $4}')
  if ((RAM_MB <= 1280)); then
    SWAP_SIZE_GB=2
  elif ((RAM_MB <= 2560)); then
    SWAP_SIZE_GB=2
  elif ((RAM_MB <= 5120)); then
    SWAP_SIZE_GB=4
  else
    SWAP_SIZE_GB=4
  fi

  NEED_KB=$(((SWAP_SIZE_GB * 1024 * 1024) + (5 * 1024 * 1024)))
  while ((SWAP_SIZE_GB > 0)) && ((FREE_DISK < NEED_KB)); do
    SWAP_SIZE_GB=$((SWAP_SIZE_GB - 1))
    NEED_KB=$(((SWAP_SIZE_GB * 1024 * 1024) + (5 * 1024 * 1024)))
  done

  if [ "$SWAP_SIZE_GB" -gt 0 ]; then
    echo -e "\e[32m[INFO]\e[0m RAM ${RAM_MB} MB -> creating ${SWAP_SIZE_GB}GB swapfile..."
    swapoff -a >/dev/null 2>&1
    sed -i '/swapfile/d' /etc/fstab >/dev/null 2>&1
    rm -f /swapfile >/dev/null 2>&1

    if command -v fallocate >/dev/null 2>&1; then
      fallocate -l ${SWAP_SIZE_GB}G /swapfile
    else
      dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_SIZE_GB * 1024))
    fi

    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1
    swapon /swapfile >/dev/null 2>&1
    echo "/swapfile none swap defaults 0 0" >>/etc/fstab

    if ((RAM_MB <= 1280)); then SWAPPINESS=60; else SWAPPINESS=15; fi
    sysctl -w vm.swappiness=${SWAPPINESS} >/dev/null 2>&1
    echo "vm.swappiness=${SWAPPINESS}" >>/etc/sysctl.d/99-ssh-only.conf

    echo -e "\e[32m[OK]\e[0m ${SWAP_SIZE_GB}GB swap active (swappiness=${SWAPPINESS})."
  fi
  echo -e "-------------------------------------------------------"
}

if [[ -f "/swapfile" ]]; then
  echo -e "\e[32m[SKIP]\e[0m Swapfile is already configured."
else
  swap_install_logic
fi

curl https://rclone.org/install.sh | bash >/dev/null 2>&1

# Setup OpenVPN TCP
WEB_DIR="/var/www/html/risqinf/openvpn"
EASYRSA_DIR="/etc/openvpn/easy-rsa"
ovpn_install_logic() {
  print_info "Installing OpenVPN TCP..."
  dnf install -y openvpn easy-rsa iptables-services >/dev/null 2>&1
  mkdir -p $WEB_DIR $EASYRSA_DIR /etc/openvpn/server
  cp -R /usr/share/easy-rsa/3/* "$EASYRSA_DIR"/
  cd "$EASYRSA_DIR" || exit 1

  export EASYRSA_BATCH=1
  export EASYRSA_REQ_CN="SSHOnlyCA"
  export EASYRSA_REQ_COUNTRY="ID"
  export EASYRSA_REQ_PROVINCE="Jakarta"
  export EASYRSA_REQ_CITY="Jakarta"
  export EASYRSA_REQ_ORG="risqinf"
  export EASYRSA_REQ_EMAIL="admin@${domain}"
  export EASYRSA_REQ_OU="VPN"
  export EASYRSA_ALGO="rsa"
  export EASYRSA_KEY_SIZE=2048

  ./easyrsa init-pki >/dev/null 2>&1
  ./easyrsa --batch build-ca nopass >/dev/null 2>&1
  ./easyrsa --batch gen-req server nopass >/dev/null 2>&1
  ./easyrsa --batch sign-req server server >/dev/null 2>&1
  ./easyrsa gen-dh >/dev/null 2>&1
  openvpn --genkey secret ta.key >/dev/null 2>&1

  cp pki/ca.crt pki/issued/server.crt pki/private/server.key pki/dh.pem ta.key /etc/openvpn/server/

  PLUGIN_PAM="/usr/lib64/openvpn/plugins/openvpn-plugin-auth-pam.so"

  cat >/etc/openvpn/server/server-tcp-1194.conf <<EOF
port 1194
proto tcp
dev tun
ca ca.crt
cert server.crt
key server.key
dh dh.pem
tls-auth ta.key 0
topology subnet
server 10.9.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 8.8.8.8"
push "dhcp-option DNS 1.1.1.1"
socket-flags TCP_NODELAY
push "socket-flags TCP_NODELAY"
keepalive 10 120
comp-lzo no
push "comp-lzo no"
cipher AES-128-GCM
data-ciphers AES-128-GCM:AES-256-GCM
auth SHA256
plugin $PLUGIN_PAM login
verify-client-cert none
username-as-common-name
persist-key
persist-tun
status openvpn-status-tcp.log
verb 3
EOF

  CA_DATA=$(cat /etc/openvpn/server/ca.crt)
  TA_DATA=$(cat /etc/openvpn/server/ta.key)

  cat >$WEB_DIR/tcp.ovpn <<EOF
client
dev tun
proto tcp
remote $domain 1194
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
key-direction 1
setenv CLIENT_CERT 0
setenv FRIENDLY_NAME "OpenVPN TCP"
socket-flags TCP_NODELAY
cipher AES-128-GCM
auth SHA256
auth-user-pass
comp-lzo no
verb 3
<ca>
$CA_DATA
</ca>
<tls-auth>
$TA_DATA
</tls-auth>
EOF

  echo 1 >/proc/sys/net/ipv4/ip_forward
  sed -i 's/#net.ipv4.ip_forward=1/net.ipv4.ip_forward=1/g' /etc/sysctl.d/99-ssh-only.conf 2>/dev/null
  sysctl --system >/dev/null 2>&1
  firewall-cmd --zone=public --add-port=1194/tcp --permanent >/dev/null 2>&1
  firewall-cmd --add-masquerade --permanent >/dev/null 2>&1
  firewall-cmd --reload >/dev/null 2>&1

  systemctl enable openvpn-server@server-tcp-1194 >/dev/null 2>&1
  systemctl restart openvpn-server@server-tcp-1194 >/dev/null 2>&1
  check_service "openvpn-server@server-tcp-1194" || print_warn "OpenVPN TCP not active."
}

if [[ -f "/etc/openvpn/server/server-tcp-1194.conf" ]]; then
  if grep -q "$domain" "$WEB_DIR/tcp.ovpn" 2>/dev/null; then
    echo -e "\e[32m[SKIP]\e[0m OpenVPN is already installed."
  else
    ovpn_install_logic
  fi
else
  ovpn_install_logic
fi

clear
echo ""
echo -e "\e[0;42;30m              INSTALLATION COMPLETE                         \e[0m"
echo ""
echo -e " Run 'menu' to open the SSH management panel."
echo -e " Tip: configure Telegram (System -> Telegram Setup) for notifications."
echo ""

SELF="$(readlink -f "$0" 2>/dev/null)"
cd /root || exit 1
[[ -n "$SELF" && -f "$SELF" ]] && rm -f "$SELF" 2>/dev/null
rm -f /root/install.sh /root/uninstall.sh 2>/dev/null
exit 0
