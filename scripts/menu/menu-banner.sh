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

banner_installed() { [[ -f "$BAN" ]]; }

banner_backup() { [[ -f "$BAN" ]] && cp -f "$BAN" "$BAK" 2>/dev/null; }
banner_restore() {
  if [[ -f "$BAK" ]]; then
    cp -f "$BAK" "$BAN"; ok "Banner dikembalikan dari cadangan."
  else
    warn "Tidak ada cadangan banner."
  fi
  sleep 1
}

banner_apply() {
  # Enable the banner on both SSH servers so every client sees it.
  if [[ -f /etc/ssh/sshd_config ]]; then
    cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.bak-banner 2>/dev/null
    grep -qE '^Banner[[:space:]]' /etc/ssh/sshd_config || echo "Banner ${BAN}" >>/etc/ssh/sshd_config
    if sshd -t >/dev/null 2>&1; then systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
    else warn "sshd_config ditolak; banner OpenSSH tidak diubah."; fi
    rm -f /etc/ssh/sshd_config.bak-banner
  fi
  if systemctl is-active --quiet dropbear 2>/dev/null; then
    systemctl restart dropbear 2>/dev/null
  fi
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
  ui_kv "Ukuran" "$(wc -c < "$BAN" 2>/dev/null || echo 0) byte"
  ui_kv "Cadangan" "$([[ -f "$BAK" ]] && echo ada || echo '-')"
  ui_foot
  ui_back
}

banner_edit() {
  clear
  ui_header "EDIT BANNER (nano)"
  info "Menyunting ${BAN}. Simpan dengan Ctrl+O lalu Enter, keluar dengan Ctrl+X."
  banner_backup
  nano "$BAN" 2>/dev/null || vi "$BAN"
  banner_apply
  ok "Banner disimpan dan diterapkan."
  sleep 1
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
  banner_backup
  cp -f "$tmp" "$BAN"
  rm -f "$tmp"
  banner_apply
  ok "Banner baru diterapkan."
  sleep 1
}

banner_reset_default() {
  clear
  ui_header "KEMBALIKAN BANNER BAWAAN"
  warn "Mengembalikan banner Nadia VPN SSH Only bawaan."
  read -rp " Lanjut? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] || { warn "Dibatalkan."; sleep 1; return; }
  banner_backup
  cat > "$BAN" <<'ISSUE_EOF'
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
  banner_apply
  ok "Banner bawaan diterapkan."
  sleep 1
}

banner_status() {
  clear
  ui_header "STATUS BANNER"
  ui_kv "File banner" "$BAN" "$([[ -f "$BAN" ]] && echo "$GREEN" || echo "$RED")"
  ui_kv "Ukuran" "$(wc -c < "$BAN" 2>/dev/null || echo 0) byte"
  if [[ -f /etc/ssh/sshd_config ]] && grep -qE '^Banner[[:space:]]' /etc/ssh/sshd_config; then
    ok "OpenSSH memakai banner."
  else
    warn "OpenSSH belum memakai banner (menu -> 9 untuk menerapkan)."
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
  ui_kv "Ukuran" "$(wc -c < "$BAN" 2>/dev/null || echo 0) byte"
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
    6) banner_apply ; ok "Diterapkan." ; sleep 1 ;;
    7) banner_backup ; ok "Cadangan dibuat: $BAK" ; sleep 1 ;;
    8) banner_status ;;
    0|x|X) clear ; menu-system ;;
    *) err "Pilihan salah."; sleep 1 ;;
  esac
  menu_banner
}

menu_banner
