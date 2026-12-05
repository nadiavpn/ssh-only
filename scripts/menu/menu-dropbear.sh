#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Dropbear SSH Manager & Compiler
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
BIGreen='\033[1;92m'
BIRed='\033[1;91m'
BIWhite='\033[1;97m'
DROPBEAR_BIN="/usr/sbin/dropbear"
DROPBEAR_LIB="/usr/lib/dropbear"
DROPBEAR_CONFIG="/etc/dropbear"
DROPBEAR_URL="https://matt.ucc.asn.au/dropbear/releases"
clear
ui_header "DROPBEAR MANAGER"
echo -e " Current: ${GREEN}$(/usr/sbin/dropbear -V 2>&1)${NC}"
ui_rule
ui_opt 1 "Version 2018.76  (Recommended)"
ui_opt 2 "Version 2019.78  (Recommended)"
ui_opt 3 "Version 2020.81  (Stable)"
ui_opt 4 "Version 2022.82  (Stable)"
ui_opt 5 "Version 2024.86  (New)"
ui_rule
ui_opt 0 "Back to Menu"
ui_foot
read -rp " Select menu : " opt
# No input (stdin closed): leave instead of looping in place.
if [[ -z "${opt:-}" && ! -t 0 ]]; then clear ; menu ; exit 0; fi
echo -e ""
case $opt in
1) DROPBEAR_VERSION="2018.76" ;;
2) DROPBEAR_VERSION="2019.78" ;;
3) DROPBEAR_VERSION="2020.81" ;;
4) DROPBEAR_VERSION="2022.82" ;;
5) DROPBEAR_VERSION="2024.86" ;;
0|x|X) clear ; menu ; exit ;;
*) err "Invalid option." ; sleep 1 ; menu ; exit ;;
esac

# The build runs while Dropbear keeps serving, but the swap stops it, and
# that ends every session behind it (WS, TLS, SSH direct and SlowDNS all end
# at Dropbear). Say so before anything is downloaded.
warn "Dropbear ${DROPBEAR_VERSION} will be compiled and installed. Installing it stops"
warn "Dropbear: EVERY connected Dropbear / WS / TLS / SlowDNS customer is disconnected."
read -rp " Continue? (y/N): " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
  info "Cancelled. Dropbear was not changed."; sleep 1; menu; exit 0
fi

# Every early return goes through here and EXITS. A bare "menu" used to fall
# through once that menu closed, into the code below with no version set,
# which stopped Dropbear and deleted its binary and host keys.
back_to_menu() {
  echo -e "${BIWhite}Press any key to menu${NC}"
  read -n 1 -s -r
  cd / || true
  menu
  exit 1
}

dropbear_up() {
  { systemctl start dropbear 2>/dev/null || service dropbear start 2>/dev/null; } &&
    sleep 1 && systemctl is-active --quiet dropbear
}

clear
ui_header "INSTALLING DROPBEAR ${DROPBEAR_VERSION}"

# Download and build first, while the running Dropbear keeps serving
# customers. It is stopped only once a new binary has been built.
apt-get install -y build-essential zlib1g-dev bzip2 wget
build=$(mktemp -d /usr/local/src/dropbear-build.XXXXXX) || back_to_menu
trap 'rm -rf "$build"' EXIT
tarball="$build/dropbear.tar.bz2"

echo -e "${BIGreen}Downloading Dropbear version $DROPBEAR_VERSION...${BIWhite}"
if ! wget -O "$tarball" "$DROPBEAR_URL/dropbear-$DROPBEAR_VERSION.tar.bz2" &&
   ! wget -O "$tarball" "https://dropbear.nl/mirror/releases/dropbear-$DROPBEAR_VERSION.tar.bz2"; then
    echo -e "${BIRed}Download failed. The running Dropbear was not changed.${BIWhite}"
    back_to_menu
fi

if ! tar -xjf "$tarball" -C "$build" || ! cd "$build/dropbear-$DROPBEAR_VERSION"; then
    echo -e "${BIRed}Could not unpack the download. The running Dropbear was not changed.${BIWhite}"
    back_to_menu
fi

clear
if ./configure --prefix=/usr && make; then
    echo -e "${BIGreen}Compilation successful.${BIWhite}"
else
    echo -e "${BIRed}Compilation failed. The running Dropbear was not changed.${BIWhite}"
    back_to_menu
fi

# Swap the binary. Host keys in /etc/dropbear are kept, so clients see no
# host key change; only missing ones are generated.
systemctl stop dropbear 2>/dev/null || service dropbear stop 2>/dev/null
[[ -f "$DROPBEAR_BIN" ]] && cp -f "$DROPBEAR_BIN" /usr/sbin/dropbear.bak
if ! make install; then
    echo -e "${BIRed}Install failed; putting the previous Dropbear back.${BIWhite}"
    [[ -f /usr/sbin/dropbear.bak ]] && cp -f /usr/sbin/dropbear.bak "$DROPBEAR_BIN"
    dropbear_up
    back_to_menu
fi
# Some releases install the server into /usr/bin.
[[ -f /usr/bin/dropbear ]] && mv -f /usr/bin/dropbear "$DROPBEAR_BIN"
mkdir -p "$DROPBEAR_LIB" "$DROPBEAR_CONFIG"
for t in rsa ecdsa; do
    k="$DROPBEAR_CONFIG/dropbear_${t}_host_key"
    [[ -s "$k" ]] || dropbearkey -t "$t" -f "$k" >/dev/null 2>&1
    chmod 600 "$k" 2>/dev/null
done

clear
if dropbear_up; then
    echo -e "${BIGreen}Dropbear started successfully.${BIWhite}"
else
    echo -e "${BIRed}The new Dropbear did not start; putting the previous one back.${BIWhite}"
    [[ -f /usr/sbin/dropbear.bak ]] && cp -f /usr/sbin/dropbear.bak "$DROPBEAR_BIN"
    dropbear_up || echo -e "${BIRed}Dropbear is still down: journalctl -u dropbear -n 20${BIWhite}"
    back_to_menu
fi

ui_rule
echo -e "${BIGreen}$("$DROPBEAR_BIN" -V 2>&1 | head -1)${NC}"
echo -e "${BIGreen}Dropbear version $DROPBEAR_VERSION installed successfully!${NC}"
echo -e ""
read -n 1 -s -r -p " Press any key to return..."
cd / || true
menu
