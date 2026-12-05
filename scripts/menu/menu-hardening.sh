#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Security hardening (fail2ban, PermitRootLogin, Squid auth)
#              Nothing here is applied automatically: every change is asked
#              for, because each one can lock an operator out or break a
#              client that already works.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

hs_fail2ban_status() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then echo "belum terpasang"; return; fi
  local st; st=$(systemctl is-active fail2ban 2>/dev/null || echo inactive)
  local banned; banned=$(fail2ban-client status sshd 2>/dev/null | sed -n 's/.*Currently banned:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)
  echo "${st}${banned:+, banned sekarang: $banned}"
}

# Tuned for a VPN box, not for a single-admin server: clients mistype
# passwords and share addresses, so a ban should be slower and shorter.
F2B_MAXRETRY=8
F2B_BANTIME=30m

hs_fail2ban_install() {
  clear
  ui_header "PASANG FAIL2BAN"
  echo -e " ${WHITE}Mengunci IP yang gagal login berulang ke SSH.${NC}"
  echo -e " ${YELLOW}Ini TIDAK memblokir IP Anda sekarang, dan tidak mengubah sshd_config.${NC}"
  # ONLY the admin port is banned. Banning the VPN ports as well means a
  # customer who mistypes their password a few times on a phone is locked out
  # of the service for an hour - that already happened on a live host, and it
  # looks exactly like "the VPN stopped working". Clients also share addresses
  # behind CGNAT, so one bad actor would take everyone on that address down.
  local ports="22"
  ui_rule
  ui_kv "Port diblokir" "$ports (hanya admin; port VPN tidak)"
  ui_kv "Batas"         "8 percobaan / 10 menit -> blokir 30 menit"
  ui_rule
  read -rp " Lanjut pasang? (y/N): " ok
  [[ "$ok" =~ ^[Yy]$ ]] || { warn "Dibatalkan."; sleep 1; return; }

  if ! apt-get install -y fail2ban >/dev/null 2>&1; then
    err "Gagal memasang fail2ban (repo tidak tersedia?)."
    warn "Coba: apt-get update && apt-get install -y fail2ban"
    ui_back; return
  fi

  # 'backend = systemd' reads the journal, which works no matter whether the
  # host writes /var/log/auth.log. ignoreip keeps this session's own address
  # (and the private ranges) out of the ban list.
  cat >/etc/fail2ban/jail.d/nadia-sshd.conf <<EOF
[DEFAULT]
backend = systemd
findtime = 10m
maxretry = ${F2B_MAXRETRY}
bantime = ${F2B_BANTIME}
ignoreip = 127.0.0.1/8 ::1 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16

[sshd]
enabled = true
mode = aggressive
# Hanya port admin. Port VPN (222/444/555/777/999/2269/3303) sengaja TIDAK
# diblokir: pelanggan yang salah password beberapa kali di HP tidak boleh
# kehilangan layanan, dan banyak pelanggan berbagi IP (CGNAT).
port = ${ports}
logpath = %(sshd_log)s
EOF

  if ! fail2ban-client -t >/dev/null 2>&1; then
    err "Konfigurasi fail2ban ditolak; file dihapus supaya tidak mengganggu."
    fail2ban-client -t 2>&1 | tail -3 | sed 's/^/    /'
    rm -f /etc/fail2ban/jail.d/nadia-sshd.conf
    ui_back; return
  fi

  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban >/dev/null 2>&1
  sleep 3
  if systemctl is-active --quiet fail2ban; then
    ok "fail2ban aktif."
    ui_kv "Jail sshd" "$(fail2ban-client status sshd 2>/dev/null | sed -n 's/.*Currently banned:[[:space:]]*\([0-9]*\).*/banned: \1/p' | head -1)"
    info "Cek status: fail2ban-client status sshd"
    info "Buka blokir: fail2ban-client set sshd unbanip <IP>"
  else
    err "fail2ban tidak aktif. Log:"
    journalctl -u fail2ban -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
  fi
  ui_back
}

hs_root_login_status() {
  local v; v=$(grep -iE '^[[:space:]]*PermitRootLogin' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -1)
  echo "${v:-default (prohibit-password)}"
}

hs_root_login_change() {
  clear
  ui_header "LOGIN ROOT LANGSUNG (OpenSSH)"
  ui_kv "Sekarang" "$(hs_root_login_status)"
  ui_rule
  echo -e " ${YELLOW}PERINGATAN${NC}"
  echo -e " Jika VPS ini dikelola lewat panel/konsol provider dengan user root,"
  echo -e " menonaktifkan login root lewat password bisa membuat Anda tidak bisa"
  echo -e " masuk lewat cara itu. Password akun SSH (VPN) tidak terpengaruh."
  ui_rule
  ui_opt 1 "Nonaktifkan password root (kunci saja)  [paling aman]"
  ui_opt 2 "Izinkan root dengan password (kondisi sekarang)"
  ui_opt 0 "Batal"
  ui_foot
  read -rp " Select option : " opt
  # No input (stdin closed): treat as "Batal" instead of continuing.
  [[ -z "${opt:-}" && ! -t 0 ]] && { warn "Dibatalkan."; sleep 1; return; }
  case "$opt" in
    1) local want="prohibit-password" ;;
    2) local want="yes" ;;
    *) warn "Dibatalkan."; sleep 1; return ;;
  esac

  cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.bak-hardening 2>/dev/null
  if grep -qiE '^[[:space:]]*PermitRootLogin' /etc/ssh/sshd_config; then
    sed -i -E "s|^[[:space:]]*PermitRootLogin.*|PermitRootLogin ${want}|I" /etc/ssh/sshd_config
  else
    echo "PermitRootLogin ${want}" >>/etc/ssh/sshd_config
  fi

  # Never restart on a config sshd rejects; and never leave the operator
  # without a way in: a login key must exist before password login is closed.
  mkdir -p /run/sshd
  if ! sshd -T -C user=root,host=localhost,addr=127.0.0.1 >/dev/null 2>&1; then
    err "sshd menolak konfigurasi baru; dikembalikan."
    cp -f /etc/ssh/sshd_config.bak-hardening /etc/ssh/sshd_config
    rm -f /etc/ssh/sshd_config.bak-hardening
    ui_back; return
  fi
  if [[ "$want" == "prohibit-password" && ! -s /root/.ssh/authorized_keys ]]; then
    err "Tidak ada kunci di /root/.ssh/authorized_keys, jadi dikembalikan:"
    warn "tanpa kunci, login root akan mustahil lewat SSH."
    cp -f /etc/ssh/sshd_config.bak-hardening /etc/ssh/sshd_config
    rm -f /etc/ssh/sshd_config.bak-hardening
    ui_back; return
  fi
  rm -f /etc/ssh/sshd_config.bak-hardening

  if systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; then
    ok "PermitRootLogin diset ke '${want}' dan sshd direstart."
  else
    err "sshd gagal restart. Cek: /var/log/ssh-only-restart.log"
    warn "Jalankan ssh-guard dari konsol bila perlu: /usr/local/sbin/ssh-guard"
    return
  fi
  info "Sesi yang sedang terbuka tetap jalan."
  ui_back
}

hs_squid_status() {
  if ! command -v squid >/dev/null 2>&1; then echo "belum terpasang"; return; fi
  if grep -q "nadia_all" /etc/squid/squid.conf 2>/dev/null || \
     grep -rqs "nadia_all" /etc/squid/conf.d/ 2>/dev/null; then
    echo "terbuka (siapa pun bisa memakai 3128)"
  elif grep -rqs "nadia_auth" /etc/squid/conf.d/ /etc/squid/squid.conf 2>/dev/null; then
    echo "butuh login"
  else
    echo "hanya ke server ini"
  fi
}

hs_squid_restrict() {
  clear
  ui_header "BATASI SQUID PROXY (3128)"
  ui_kv "Sekarang" "$(hs_squid_status)"
  ui_rule
  echo -e " ${WHITE}Bawaan: Squid hanya meneruskan ke server ini sendiri (payload).${NC}"
  echo -e " ${WHITE}Mode login menambah user+password di atas itu, dan${NC}"
  echo -e " ${YELLOW}klien lama harus dimasukkan user+password.${NC}"
  ui_rule
  echo -e " ${WHITE}Isi user dan password yang mau dipakai klien, contoh: nadia rahasia123${NC}"
  read -rp " User password : " u p
  if [[ -z "${u:-}" || -z "${p:-}" ]]; then
    warn "Dibatalkan (keduanya harus diisi)."; sleep 1; return
  fi

  # htpasswd needs apache2-utils; fall back to openssl if it is missing.
  if command -v htpasswd >/dev/null 2>&1; then
    htpasswd -bc /etc/squid/passwd "$u" "$p" >/dev/null 2>&1
  else
    apt-get install -y apache2-utils >/dev/null 2>&1
    if command -v htpasswd >/dev/null 2>&1; then
      htpasswd -bc /etc/squid/passwd "$u" "$p" >/dev/null 2>&1
    else
      printf '%s:%s\n' "$u" "$(openssl passwd -crypt "$p" 2>/dev/null || openssl passwd -1 "$p")" >/etc/squid/passwd
    fi
  fi
  chmod 640 /etc/squid/passwd 2>/dev/null
  chown root:proxy /etc/squid/passwd 2>/dev/null || chown root:root /etc/squid/passwd 2>/dev/null

  # Whichever file holds our rules, replace them with the authenticated ones.
  local target=""
  if [[ -f /etc/squid/conf.d/nadia.conf ]]; then target=/etc/squid/conf.d/nadia.conf
  elif [[ -f /etc/squid/squid.conf ]]; then target=/etc/squid/squid.conf; fi
  if [[ -z "$target" ]]; then err "Konfigurasi squid tidak ditemukan."; ui_back; return; fi
  # Back up the file that is about to be rewritten, so a rejected change can
  # really be undone (this used to back up squid.conf even when the rules
  # live in conf.d/nadia.conf).
  local bak="${target}.bak-hardening"
  cp -f "$target" "$bak" 2>/dev/null

  if [[ "$target" == "/etc/squid/squid.conf" ]]; then
    # Old layout: drop our lines and append the login rules, never replace
    # the whole packaged file.
    sed -i '/nadia_all\|nadia_self/d' "$target"
    cat >>"$target" <<'SQ'
auth_param basic program /usr/lib/squid/basic_ncsa_auth /etc/squid/passwd
auth_param basic realm Nadia VPN Proxy
auth_param basic credentialsttl 2 hours
acl nadia_auth proxy_auth REQUIRED
http_access allow nadia_auth
SQ
  else
  cat >"$target" <<'SQ'
# Nadia VPN SSH Only: Squid requires a login (set from the hardening menu).
auth_param basic program /usr/lib/squid/basic_ncsa_auth /etc/squid/passwd
auth_param basic realm Nadia VPN Proxy
auth_param basic credentialsttl 2 hours
acl nadia_auth proxy_auth REQUIRED
http_port 3128
http_access allow nadia_auth
http_access deny all
SQ
  fi

  if squid -k parse >/dev/null 2>&1; then
    systemctl enable squid >/dev/null 2>&1
    systemctl restart squid >/dev/null 2>&1
    if systemctl is-active --quiet squid; then
      ok "Squid sekarang butuh login (user: ${u})."
      warn "Klien yang belum diisi user/password tidak bisa lagi memakai 3128."
    else
      err "Squid tidak aktif setelah perubahan; dikembalikan."
      cp -f "$bak" "$target" 2>/dev/null
      systemctl restart squid >/dev/null 2>&1
    fi
  else
    err "Konfigurasi squid ditolak; dikembalikan."
    squid -k parse 2>&1 | tail -3 | sed 's/^/    /'
    cp -f "$bak" "$target" 2>/dev/null
    systemctl restart squid >/dev/null 2>&1
  fi
  rm -f "$bak"
  ui_back
}

hs_show() {
  clear
  ui_header "KEAMANAN / HARDENING"
  ui_label "STATUS"
  ui_kv "fail2ban"        "$(hs_fail2ban_status)"
  ui_kv "Login root"      "$(hs_root_login_status)"
  ui_kv "Squid 3128"      "$(hs_squid_status)"
  ui_kv "Firewall filter" "$(nft list ruleset 2>/dev/null | grep -c 'hook input') aturan input nftables"
  ui_rule
  ui_label "CATATAN"
  echo -e " ${WHITE}Tidak ada di sini yang mengubah SSH Port, Banner, atau config VPN.${NC}"
  echo -e " ${WHITE}/run/sshd disediakan oleh timer ssh-guard; jangan dimatikan.${NC}"
  ui_foot
  ui_back
}

menu_hardening() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
  while true; do
    clear
    ui_header "SECURITY HARDENING"
    ui_opt 1 "Pasang / perbarui fail2ban"
    ui_opt 2 "Login root langsung (password / kunci)"
    ui_opt 3 "Batasi Squid 3128 (wajib login)"
    ui_opt 4 "Lihat status keamanan"
    ui_rule
    ui_opt 0 "Kembali ke System"
    ui_foot
    read -rp " Select option : " opt
    # No input (stdin closed): leave instead of looping in place.
    if [[ -z "${opt:-}" && ! -t 0 ]]; then clear ; menu-system ; return; fi
    case "$opt" in
      1) hs_fail2ban_install ;;
      2) hs_root_login_change ;;
      3) hs_squid_restrict ;;
      4) hs_show ;;
      0|x|X) clear ; menu-system ; return ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

menu_hardening
