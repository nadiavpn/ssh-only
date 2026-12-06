#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Anti-Abuse menu: automatic and manual IP bans, flood guard,
#              SMTP block, BitTorrent block (Xray); see ip-ban
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
# xray.sh brings common.sh, db.sh and account.sh (the torrent option rebuilds
# Xray's config).
. /usr/local/sbin/lib/xray.sh

require_root

pause() { echo ""; read -n 1 -s -r -p " Tekan tombol apa saja untuk lanjut..." || exit 0; }
cfg() { ip-ban get "$1"; }
onoff() { if [[ "$1" == 1 ]]; then echo -e "${GREEN}ON${NC}"; else echo -e "${RED}OFF${NC}"; fi; }

# Minutes as "15 menit", "1 jam", "1 hari 2 jam".
fmt_min() {
  local m="$1" out=""
  [[ "$m" =~ ^[0-9]+$ ]] || { echo "$m"; return; }
  (( m == 0 )) && { echo "permanen"; return; }
  (( m >= 1440 )) && { out="$(( m / 1440 )) hari "; m=$(( m % 1440 )); }
  (( m >= 60 )) && { out+="$(( m / 60 )) jam "; m=$(( m % 60 )); }
  (( m > 0 )) && out+="${m} menit"
  echo "${out% }"
}
fmt_left() {
  [[ "$1" == perm ]] && { echo "permanen"; return; }
  [[ "$1" =~ ^[0-9]+$ ]] || { echo "?"; return; }
  if (( $1 < 60 )); then echo "$1 detik"; else fmt_min $(( ($1 + 59) / 60 )); fi
}

# A duration picked from the list, in minutes (0 = permanent), in REPLY_MIN.
# $1 = "perm" when "permanent" is offered.
pick_minutes() {
  local c m
  echo ""
  ui_opt 1 "5 menit"
  ui_opt 2 "15 menit"
  ui_opt 3 "1 jam"
  ui_opt 4 "6 jam"
  ui_opt 5 "24 jam"
  ui_opt 6 "7 hari"
  [[ "${1:-}" == perm ]] && ui_opt 7 "Permanen"
  ui_opt 8 "Custom (menit)"
  read -rp " Pilih durasi : " c || exit 0
  case "$c" in
    1) REPLY_MIN=5 ;; 2) REPLY_MIN=15 ;; 3) REPLY_MIN=60 ;; 4) REPLY_MIN=360 ;;
    5) REPLY_MIN=1440 ;; 6) REPLY_MIN=10080 ;;
    7) [[ "${1:-}" == perm ]] || { err "Pilihan tidak valid."; return 1; }; REPLY_MIN=0 ;;
    8) read -rp " Berapa menit (1-525600) : " m || exit 0
       [[ "$m" =~ ^[0-9]{1,6}$ ]] && (( 10#$m >= 1 && 10#$m <= 525600 )) || { err "Angka 1 sampai 525600."; return 1; }
       REPLY_MIN=$(( 10#$m )) ;;
    *) err "Pilihan tidak valid."; return 1 ;;
  esac
}

show_list() {
  clear
  ui_header "IP YANG SEDANG DIBAN"
  local lines a left src n=0
  lines=$(ip-ban list)
  if [[ -z "$lines" ]]; then
    echo " Tidak ada IP yang diban."
  else
    printf " ${WHITE}%-3s %-40s %-18s %s${NC}\n" "No" "IP" "Sisa waktu" "Sumber"
    while read -r a left src; do
      n=$(( n + 1 ))
      printf " %-3s %-40s %-18s %s\n" "$n" "$a" "$(fmt_left "$left")" "$([[ "$src" == auto ]] && echo "otomatis (port SSH)" || echo "manual (semua port)")"
    done <<<"$lines"
  fi
  pause
}

do_ban() {
  clear
  ui_header "BAN IP MANUAL"
  echo " Contoh: 1.2.3.4 atau 2001:db8::1"
  echo " Ban manual menutup semua port. Satu jaringan (contoh 1.2.3.0/24, paling"
  echo " lebar /16) hanya bisa diban permanen dan harus diketik persis."
  echo " Tidak bisa diban: IP server ini, IP admin, whitelist, IP website API,"
  echo " dan Cloudflare."
  ui_rule
  local ip
  read -rp " IP : " ip || exit 0
  ip="${ip// /}"
  [[ -z "$ip" ]] && return
  pick_minutes perm || { pause; return; }
  ip-ban ban "$ip" "$REPLY_MIN"
  pause
}

do_unban() {
  clear
  ui_header "UNBAN IP"
  local -a ips=()
  local a left src n=0 c
  while read -r a left src; do
    [[ -n "$a" ]] || continue
    ips+=("$a"); n=$(( n + 1 ))
    printf " %-3s %-40s %s\n" "$n" "$a" "$(fmt_left "$left")"
  done < <(ip-ban list)
  (( n )) || { echo " Tidak ada IP yang diban."; pause; return; }
  ui_rule
  read -rp " Nomor atau IP (all = semua) : " c || exit 0
  c="${c// /}"
  [[ -z "$c" ]] && return
  if [[ "$c" == all ]]; then
    for a in "${ips[@]}"; do ip-ban unban "$a"; done
  elif [[ "$c" =~ ^[0-9]{1,4}$ ]] && (( 10#$c >= 1 && 10#$c <= n )); then
    ip-ban unban "${ips[$(( 10#$c - 1 ))]}"
  else
    ip-ban unban "$c"
  fi
  pause
}

allow_menu() {
  local c ip
  while true; do
    clear
    ui_header "WHITELIST (TIDAK PERNAH DIBAN)"
    local list; list=$(ip-ban allowlist)
    if [[ -n "$list" ]]; then sed 's/^/  /' <<<"$list"; else echo "  (kosong)"; fi
    echo ""
    echo " Otomatis juga aman: IP admin yang login root, IP website API,"
    echo " IP server ini dan Cloudflare."
    ui_rule
    ui_opt 1 "Tambah IP / jaringan"
    ui_opt 2 "Hapus"
    ui_opt 0 "Kembali"
    read -rp " Pilih : " c || exit 0
    case "$c" in
      1) read -rp " IP atau jaringan : " ip || exit 0; ip="${ip// /}"
         [[ -n "$ip" ]] && ip-ban allow "$ip"; pause ;;
      2) read -rp " IP atau jaringan yang dihapus : " ip || exit 0; ip="${ip// /}"
         [[ -n "$ip" ]] && ip-ban disallow "$ip"; pause ;;
      0|"") return ;;
      *) err "Pilihan tidak valid."; sleep 1 ;;
    esac
  done
}

ask_number() { # PROMPT MIN MAX -> REPLY_NUM
  local v
  read -rp " $1 ($2-$3) : " v || exit 0
  [[ "$v" =~ ^[0-9]{1,6}$ ]] && (( 10#$v >= $2 && 10#$v <= $3 )) || { err "Angka $2 sampai $3."; return 1; }
  REPLY_NUM=$(( 10#$v ))
}

settings_menu() {
  local c
  while true; do
    clear
    ui_header "PENGATURAN AUTO-BAN & ANTI-FLOOD"
    ui_kv "Batas gagal login" "$(cfg MAX_TRIES) kali"
    ui_kv "Dalam waktu"       "$(fmt_min "$(cfg FIND_MIN)")"
    ui_kv "Lama ban"          "$(fmt_min "$(cfg BAN_MIN)")"
    ui_kv "Ban ulang (24 jam)" "$(fmt_min "$(cfg REPEAT_MIN)")"
    ui_kv "Batas anti-flood"  "$(cfg FLOOD_RATE) koneksi baru/detik per IP"
    ui_rule
    ui_opt 1 "Ubah batas gagal login"
    ui_opt 2 "Ubah jendela waktu"
    ui_opt 3 "Ubah lama ban"
    ui_opt 4 "Ubah lama ban ulang"
    ui_opt 5 "Ubah batas anti-flood"
    ui_opt 0 "Kembali"
    read -rp " Pilih : " c || exit 0
    case "$c" in
      1) ask_number "Gagal login sebelum diban" 2 100 && ip-ban set MAX_TRIES "$REPLY_NUM"; pause ;;
      2) ask_number "Dihitung dalam berapa menit" 1 1440 && ip-ban set FIND_MIN "$REPLY_NUM"; pause ;;
      3) pick_minutes && ip-ban set BAN_MIN "$REPLY_MIN"; pause ;;
      4) pick_minutes && ip-ban set REPEAT_MIN "$REPLY_MIN"; pause ;;
      5) echo " Aplikasi biasa jauh di bawah 100/detik; terlalu kecil bisa memperlambat"
         echo " pelanggan yang banyak koneksi (Xray tanpa mux)."
         ask_number "Koneksi baru per detik per IP" 20 10000 && ip-ban set FLOOD_RATE "$REPLY_NUM"; pause ;;
      0|"") return ;;
      *) err "Pilihan tidak valid."; sleep 1 ;;
    esac
  done
}

toggle() { # KEY
  if [[ "$(cfg "$1")" == 1 ]]; then ip-ban set "$1" 0; else ip-ban set "$1" 1; fi
  pause
}

toggle_torrent() {
  xr_installed || { warn "Xray belum terpasang."; pause; return; }
  local c on=0
  [[ -f "$XR_BT_FILE" ]] && on=1
  warn "Xray di-restart sekali untuk ini: pengguna Xray tersambung ulang otomatis."
  read -rp " $( ((on)) && echo Matikan || echo Nyalakan) blokir torrent? (y/N): " c || exit 0
  [[ "$c" =~ ^[Yy]$ ]] || return
  if (( on )); then rm -f "$XR_BT_FILE"; else : >"$XR_BT_FILE"; fi
  if xr_sync; then
    ok "Blokir torrent Xray: $( ((on)) && echo OFF || echo ON)"
  else
    # Put the setting back as it was, with the config that goes with it.
    if (( on )); then : >"$XR_BT_FILE"; else rm -f "$XR_BT_FILE"; fi
    xr_sync
    err "Xray menolak perubahan; pengaturan dikembalikan."
  fi
  pause
}

show_history() {
  clear
  ui_header "RIWAYAT BAN (30 TERAKHIR)"
  journalctl -q -t ip-ban -n 30 --no-pager -o short-iso 2>/dev/null | sed -E 's/^([0-9T:-]{19})[^ ]* [^ ]+ ip-ban\[[0-9]+\]: /\1  /; s/T/ /'
  pause
}

menu_depth_guard || exit 0
while true; do
  clear
  ui_header "ANTI-ABUSE / AUTO BAN IP"
  if ! systemctl is-active --quiet nadia-ipban.service 2>/dev/null; then
    ui_kv "Status" "tidak aktif (pilih 9 untuk memasang)" "$YELLOW"
  fi
  ui_kv "Auto-ban"      "$(onoff "$(cfg AUTO)")  $(cfg MAX_TRIES)x gagal / $(fmt_min "$(cfg FIND_MIN)") -> ban $(fmt_min "$(cfg BAN_MIN)") (port SSH)"
  ui_kv "Anti-flood"    "$(onoff "$(cfg FLOOD)")  maks $(cfg FLOOD_RATE) koneksi baru/detik per IP"
  ui_kv "Blokir SMTP"   "$(onoff "$(cfg SMTP)")  port 25 keluar (anti spam)"
  if xr_installed; then
    ui_kv "Blokir torrent" "$(onoff "$([[ -f "$XR_BT_FILE" ]] && echo 1 || echo 0)")  lewat Xray"
  fi
  ui_kv "IP terban"     "$(ip-ban list | wc -l)"
  ui_rule
  ui_opt 1  "Lihat IP yang diban"
  ui_opt 2  "Ban IP (5 menit / 15 menit / 1 jam / ...)"
  ui_opt 3  "Unban IP"
  ui_opt 4  "Whitelist"
  ui_opt 5  "Auto-ban ON/OFF"
  ui_opt 6  "Anti-flood ON/OFF"
  ui_opt 7  "Blokir SMTP ON/OFF"
  ui_opt 8  "Blokir torrent Xray ON/OFF"
  ui_opt 9  "Pasang / perbaiki"
  ui_opt 10 "Pengaturan (batas, durasi)"
  ui_opt 11 "Riwayat ban"
  ui_rule
  ui_opt 0  "Kembali ke Menu Utama"
  ui_foot
  read -rp " Pilih : " opt || exit 0
  case "$opt" in
    1) show_list ;;
    2) do_ban ;;
    3) do_unban ;;
    4) allow_menu ;;
    5) toggle AUTO ;;
    6) toggle FLOOD ;;
    7) toggle SMTP ;;
    8) toggle_torrent ;;
    9) clear; ip-ban install; pause ;;
    10) settings_menu ;;
    11) show_history ;;
    0|x|X) menu; exit 0 ;;
    *) err "Pilihan tidak valid."; sleep 1 ;;
  esac
done
