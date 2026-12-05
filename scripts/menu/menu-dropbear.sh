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
BIYellow='\033[1;93m'
BIWhite='\033[1;97m'
DROPBEAR_BIN="/usr/sbin/dropbear"
DROPBEAR_LIB="/usr/lib/dropbear"
DROPBEAR_CONFIG="/etc/dropbear"
DROPBEAR_MAN="/usr/share/man/man8/dropbear.8.gz"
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
1) clear ; DROPBEAR_VERSION="2018.76" ;;
2) clear ; DROPBEAR_VERSION="2019.78" ;;
3) clear ; DROPBEAR_VERSION="2020.81" ;;
4) clear ; DROPBEAR_VERSION="2022.82" ;;
5) clear ; DROPBEAR_VERSION="2024.86" ;;
0|x|X) clear ; menu ; exit ;;
*) err "Invalid option." ; sleep 1 ; menu ;;
esac

clear
ui_header "INSTALLING DROPBEAR ${DROPBEAR_VERSION}"

if systemctl stop dropbear || service dropbear stop; then
    echo -e "${BIGreen}Dropbear stopped.${BIWhite}"
else
    echo -e "${BIRed}Failed to stop Dropbear.${BIWhite}"
fi

clear
if [ -f "$DROPBEAR_BIN" ]; then
    echo -e "${BIGreen}Backing up old Dropbear version...${BIWhite}"
    cp $DROPBEAR_BIN /usr/sbin/dropbear.bak
fi

rm -f "$DROPBEAR_BIN"; rm -f "${DROPBEAR_LIB:?}"/*; rm -f "${DROPBEAR_CONFIG:?}"/*; rm -f "$DROPBEAR_MAN"
clear

apt-get install -y build-essential zlib1g-dev bzip2 wget
clear

echo -e "${BIGreen}Downloading Dropbear version $DROPBEAR_VERSION...${BIWhite}"
wget --no-check-certificate -O dropbear.tar.bz2 "$DROPBEAR_URL/dropbear-$DROPBEAR_VERSION.tar.bz2" || \
wget --no-check-certificate -O dropbear.tar.bz2 "https://dropbear.nl/mirror/releases/dropbear-$DROPBEAR_VERSION.tar.bz2"

if [ ! -f "dropbear.tar.bz2" ]; then
    echo -e "${BIRed}Download failed. Check URL or internet connection.${BIWhite}"
    echo -e "${BIWhite}Press any key to menu${NC}"
    read -n 1 -s -r
    menu
fi

tar -xjf dropbear.tar.bz2
cd "dropbear-$DROPBEAR_VERSION" || exit

clear
if ./configure --prefix=/usr && make && make install; then
    echo -e "${BIGreen}Compilation successful.${BIWhite}"
else
    echo -e "${BIRed}Compilation failed.${BIWhite}"
    echo -e "${BIWhite}Press any key to menu${NC}"
    read -n 1 -s -r
    menu
fi

clear
mv /usr/bin/dropbear $DROPBEAR_BIN
mkdir -p $DROPBEAR_LIB
mkdir -p $DROPBEAR_CONFIG
if [ -f "/usr/share/man/man8/dropbear.8.gz" ]; then
    mv /usr/share/man/man8/dropbear.8.gz $DROPBEAR_MAN
else
    echo -e "${BIYellow}Man file not found.${BIWhite}"
fi

clear
rm -f /etc/dropbear/dropbear_rsa_host_key
rm -f /etc/dropbear/dropbear_dss_host_key
rm -f /etc/dropbear/dropbear_ecdsa_host_key

dropbearkey -t rsa -f /etc/dropbear/dropbear_rsa_host_key
dropbearkey -t dss -f /etc/dropbear/dropbear_dss_host_key
dropbearkey -t ecdsa -f /etc/dropbear/dropbear_ecdsa_host_key

chmod 600 /etc/dropbear/dropbear_rsa_host_key
chmod 600 /etc/dropbear/dropbear_dss_host_key
chmod 600 /etc/dropbear/dropbear_ecdsa_host_key

clear
if systemctl start dropbear || service dropbear start; then
    echo -e "${BIGreen}Dropbear started successfully.${BIWhite}"
else
    echo -e "${BIRed}Failed to start Dropbear.${BIWhite}"
fi

clear
if dropbear -V; then
    echo -e "${BIGreen}Dropbear version $DROPBEAR_VERSION is installed.${BIWhite}"
else
    echo -e "${BIRed}Verification failed, Dropbear may not be installed properly.${BIWhite}"
fi

clear
cd ..
rm -rf dropbear.tar.bz2 "dropbear-$DROPBEAR_VERSION"

ui_rule
echo -e "${BIGreen}Dropbear version $DROPBEAR_VERSION installed successfully!${NC}"
echo -e ""
read -n 1 -s -r -p " Press any key to return..."
menu
