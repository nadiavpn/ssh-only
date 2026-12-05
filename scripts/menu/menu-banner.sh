#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SSH banner manager (/etc/issue.net)
# License: Apache License 2.0 (see LICENSE file)
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
require_root

BAN="/etc/issue.net"
BAK="/etc/issue.net.bak"
# Dropbear 2019.78 reads the banner once, at startup, and exits when it is
# larger than this (MAX_BANNER_SIZE, compared as 0x7d0 in the binary): a
# bigger banner left every Dropbear/WS/TLS/SlowDNS port down.
BANNER_MAX=2000

banner_installed() { [[ -f "$BAN" ]]; }

banner_backup() { [[ -f "$BAN" ]] && cp -f "$BAN" "$BAK" 2>/dev/null; }
banner_restore() {
  clear
  ui_header "KEMBALIKAN DARI CADANGAN"
  if [[ ! -f "$BAK" ]]; then
    warn "Tidak ada cadangan banner."; sleep 1; return
  fi
  # banner_set refreshes the backup from the current banner, so work on a copy.
  local tmp; tmp=$(mktemp); cp -f "$BAK" "$tmp"
  if banner_set "$tmp"; then ok "Banner dikembalikan dari cadangan."; fi
  rm -f "$tmp"
  ui_back
}

banner_size() { wc -c < "${1:-$BAN}" 2>/dev/null || echo 0; }
banner_size_ok() {
  local n; n=$(banner_size "$1")
  (( n <= BANNER_MAX )) && return 0
  err "Banner ${n} byte; Dropbear hanya menerima maksimal ${BANNER_MAX} byte"
  err "dan tidak akan mau jalan dengan banner sebesar itu. Tidak ada yang diubah."
  return 1
}

# Dropbear only reads the banner at startup, so applying one restarts it,
# and a restart ends every session behind it (KillMode=control-group).
banner_confirm() {
  if systemctl is-active --quiet dropbear 2>/dev/null; then
    warn "Dropbear akan di-restart untuk memuat banner: SEMUA pelanggan"
    warn "Dropbear / WS / TLS / SlowDNS yang tersambung akan terputus."
  fi
  read -rp " Terapkan banner? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]]
}

# $1: copy of the banner Dropbear was running with, put back if it does not
# come up with the new one. Returns non-zero when Dropbear is left down.
banner_apply() {
  local prev="${1:-}"
  # OpenSSH reads the banner file at every login: it only needs the Banner
  # line once, and a reload (not a restart) to pick that up.
  if [[ -f /etc/ssh/sshd_config ]] && ! grep -qE '^Banner[[:space:]]' /etc/ssh/sshd_config; then
    cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.bak-banner 2>/dev/null
    echo "Banner ${BAN}" >>/etc/ssh/sshd_config
    if sshd -t >/dev/null 2>&1; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null
    else
      cp -f /etc/ssh/sshd_config.bak-banner /etc/ssh/sshd_config
      warn "sshd_config ditolak; banner OpenSSH tidak diubah."
    fi
    rm -f /etc/ssh/sshd_config.bak-banner
  fi
  systemctl is-active --quiet dropbear 2>/dev/null || return 0
  systemctl restart dropbear 2>/dev/null
  sleep 2
  systemctl is-active --quiet dropbear 2>/dev/null && return 0
  err "Dropbear tidak mau jalan dengan banner ini."
  if [[ -n "$prev" && -f "$prev" ]]; then
    cp -f "$prev" "$BAN"
    systemctl restart dropbear 2>/dev/null
    sleep 2
    if systemctl is-active --quiet dropbear 2>/dev/null; then
      warn "Banner sebelumnya dipulihkan; Dropbear aktif lagi."
      return 1
    fi
  fi
  err "Dropbear masih mati: journalctl -u dropbear -n 20 --no-pager"
  return 1
}

# Put the banner in $1 in place and apply it, after the size check and the
# operator's confirmation.
banner_set() {
  local new="$1" prev="" rc=0
  banner_size_ok "$new" || return 1
  banner_confirm || { warn "Dibatalkan."; return 1; }
  if [[ -f "$BAN" ]]; then
    prev=$(mktemp); cp -f "$BAN" "$prev"
    banner_backup
  fi
  install -m 0644 "$new" "$BAN"
  banner_apply "$prev" || rc=1
  [[ -n "$prev" ]] && rm -f "$prev"
  return $rc
}

banner_show() {
  clear
  ui_header "BANNER SEKARANG"
  if banner_installed; then
    echo ""
    cat "$BAN"
    echo ""
  else
    warn "Belum ada banner (${BAN} tidak ditemukan)."
  fi
  ui_rule
  ui_kv "File"  "$BAN"
  ui_kv "Ukuran" "$(banner_size) byte (maks ${BANNER_MAX})"
  ui_kv "Cadangan" "$([[ -f "$BAK" ]] && echo ada || echo '-')"
  ui_foot
  ui_back
}

banner_edit() {
  clear
  ui_header "EDIT BANNER (nano)"
  info "Menyunting ${BAN}. Simpan dengan Ctrl+O lalu Enter, keluar dengan Ctrl+X."
  # Edit a copy: the live file only changes once it passed the checks.
  local tmp; tmp=$(mktemp)
  [[ -f "$BAN" ]] && cat "$BAN" >"$tmp"
  nano "$tmp" 2>/dev/null || vi "$tmp"
  if [[ ! -s "$tmp" ]] || { [[ -f "$BAN" ]] && cmp -s "$tmp" "$BAN"; }; then
    rm -f "$tmp"; info "Tidak ada perubahan."; sleep 1; return
  fi
  if banner_set "$tmp"; then ok "Banner disimpan dan diterapkan."; fi
  rm -f "$tmp"
  ui_back
}

banner_paste() {
  clear
  ui_header "TEMPEL BANNER BARU"
  info "Tempel isi banner, lalu tekan Ctrl+D untuk selesai."
  echo -e "${WHITE}(Ctrl+D = simpan, Ctrl+C = batal)${NC}"
  ui_rule
  local tmp; tmp=$(mktemp)
  if ! cat > "$tmp"; then
    rm -f "$tmp"; warn "Dibatalkan."; sleep 1; return
  fi
  if [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"; warn "Kosong, tidak ada yang diubah."; sleep 1; return
  fi
  if banner_set "$tmp"; then ok "Banner baru diterapkan."; fi
  rm -f "$tmp"
  ui_back
}

banner_reset_default() {
  clear
  ui_header "KEMBALIKAN BANNER BAWAAN"
  warn "Mengembalikan banner Nadia VPN SSH Only bawaan."
  local tmp; tmp=$(mktemp)
  cat > "$tmp" <<'ISSUE_EOF'
<p>
<font color="#00FF88"><b>━━━━━━━━━━━━━━━━━━━━━</b></font><br>
<b><font color="#00FF66">🇲🇨 TERHUBUNG KE SERVER 🇲🇨</font></b><br>
<font color="#00FF88"><b>━━━━━━━━━━━━━━━━━━━━━</b></font><br>
<br>
<small><font color="#FFA500">⚡ <b>KONEKSI LEMOT / SERING DC?</b> ⚡</font></small><br>
<font color="#444444"><small>Upgrade ke akun VIP Premium<br>agar full speed &amp; stabil!</small></font><br>
<br>
<font color="#00D2FF">👥 <b>Grup Diskusi Telegram:</b></font><br>
<small>👉 <b>https://t.me/Nadia_Store_Chat</b></small><br>
<br>
<font color="#00D2FF">📢 <b>Channel Info &amp; Update:</b></font><br>
<small>👉 <b>https://t.me/channel_Nadia_Store</b></small><br>
<br>
<font color="#FF5555">🛒 <b>Web Resmi Pembelian:</b></font><br>
<small>👉 <b>https://www.nadiavpn.web.id/login</b></small><br>
<br>
<font color="#3DDC84">📲 <b>Download Aplikasi Play Store:</b>&nbsp;👇</font><br>
<small><b>https://play.google.com/store/apps/details?id=com.nadia.store</b></small><br>
<br>
<font color="#00FF88"><b>━━━━━━━━━━━━━━━━━━━━━</b></font><br>
<small><font color="#888888"><i>Terima kasih telah berlangganan</i></font></small>
</p>
ISSUE_EOF
  if banner_set "$tmp"; then ok "Banner bawaan diterapkan."; fi
  rm -f "$tmp"
  ui_back
}

banner_status() {
  clear
  ui_header "STATUS BANNER"
  ui_kv "File banner" "$BAN" "$([[ -f "$BAN" ]] && echo "$GREEN" || echo "$RED")"
  ui_kv "Ukuran" "$(banner_size) byte (maks ${BANNER_MAX})"
  (( $(banner_size) > BANNER_MAX )) && err "Terlalu besar: Dropbear tidak akan jalan setelah restart/reboot."
  if [[ -f /etc/ssh/sshd_config ]] && grep -qE '^Banner[[:space:]]' /etc/ssh/sshd_config; then
    ok "OpenSSH memakai banner."
  else
    warn "OpenSSH belum memakai banner (opsi 6 untuk menerapkan)."
  fi
  if systemctl is-active --quiet dropbear 2>/dev/null; then
    ok "Dropbear memakai /etc/issue.net."
  else
    warn "Dropbear tidak aktif."
  fi
  ui_foot
  ui_back
}

menu_banner() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
  clear
  ui_header "SSH BANNER PANEL"
  ui_kv "File" "$BAN"
  ui_kv "Ukuran" "$(banner_size) byte (maks ${BANNER_MAX})"
  ui_rule
  ui_opt 1 "Lihat banner sekarang"
  ui_opt 2 "Edit banner (nano)"
  ui_opt 3 "Tempel banner baru (paste + Ctrl+D)"
  ui_opt 4 "Kembalikan banner bawaan"
  ui_opt 5 "Kembalikan dari cadangan"
  ui_opt 6 "Terapkan ke OpenSSH + Dropbear"
  ui_opt 7 "Backup banner sekarang"
  ui_opt 8 "Status banner"
  ui_rule
  ui_opt 0 "Back to System Menu"
  ui_foot
  # No input (stdin closed): leave instead of looping back here.
  if ! read -rp " Select option : " opt; then
      clear ; menu ; exit 0
  fi
  case "$opt" in
    1) banner_show ;;
    2) banner_edit ;;
    3) banner_paste ;;
    4) banner_reset_default ;;
    5) banner_restore ;;
    6) clear ; ui_header "TERAPKAN BANNER"
       if banner_size_ok "$BAN" && banner_confirm; then
         banner_apply && ok "Diterapkan."
       fi
       ui_back ;;
    7) banner_backup ; ok "Cadangan dibuat: $BAK" ; sleep 1 ;;
    8) banner_status ;;
    0|x|X) clear ; menu-system ; exit 0 ;;
    *) err "Pilihan salah."; sleep 1 ;;
  esac
  menu_banner
}

menu_banner
