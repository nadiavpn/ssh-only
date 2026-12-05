#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: SSH live session monitor (WS bandwidth correlation)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
. /usr/local/sbin/lib/account.sh

db_init

WSLOG="/var/log/ssh-ws.log"
if   [ -e /var/log/auth.log ]; then SECLOG=/var/log/auth.log
elif [ -e /var/log/secure ];   then SECLOG=/var/log/secure
else SECLOG=""
fi

# --- 1) proxy-port -> username map ---
declare -A PORT2USER
if [[ -n "$SECLOG" ]]; then
  while read -r port user; do
    [[ -n "$port" && -n "$user" ]] && PORT2USER[$port]="$user"
  done < <(
    awk '
      /dropbear\[/ && /Password auth succeeded/ {
        f=$NF; n=split(f,a,":"); port=a[n]; u="";
        for(i=1;i<=NF;i++){ if($i ~ /^\047.*\047$/){ u=$i; gsub(/\047/,"",u) } }
        if(port ~ /^[0-9]+$/ && u!="") print port, u
      }
      /sshd\[/ && /Accepted / {
        u=""; port="";
        for(i=1;i<=NF;i++){ if($i=="for") u=$(i+1); if($i=="port") port=$(i+1) }
        if(port ~ /^[0-9]+$/ && u!="") print port, u
      }
    ' "$SECLOG" 2>/dev/null
  )
fi

# --- 2) ssh-ws.log -> per session info ---
declare -A S_PORT S_CIP S_TX S_RX S_TOT S_UP S_TS
if [[ -f "$WSLOG" ]]; then
  while IFS='|' read -r pport cip tx rx tot up ts; do
    [[ -z "$pport" ]] && continue
    S_PORT[$pport]=1
    S_CIP[$pport]="$cip"; S_TX[$pport]="$tx"; S_RX[$pport]="$rx"
    S_TOT[$pport]="$tot"; S_UP[$pport]="$up"; S_TS[$pport]="$ts"
  done < <(
    awk '
      function sid_from_line(   i,t){
        for(i=1;i<=NF;i++){
          t=$i;
          if(t ~ /^\[/ && t !~ /CONNECT/ && t !~ /MONITOR/){ gsub(/[][]/,"",t); return t }
        }
        return "";
      }
      function client_ip(   i){
        for(i=1;i<=NF;i++){ if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) return $i }
        return "";
      }
      {
        line=$0; gsub(/\033\[[0-9;]*m/,"",line); $0=line;
      }
      /\[CONNECT\]/ && /proxy-port:/ {
        s=sid_from_line(); if(s==""){ next }
        pp=$0; sub(/.*proxy-port:/,"",pp); gsub(/[^0-9]/,"",pp);
        ip=client_ip();
        SIDPP[s]=pp; if(ip!="") SIDCIP[s]=ip; SIDTS[s]=$1" "$2;
        next;
      }
      /\[MONITOR\]/ {
        s=sid_from_line(); if(s==""){ next }
        tx=""; rx=""; tot=""; upv="";
        for(i=1;i<=NF;i++){
          if($i ~ /^up:/)    upv=substr($i,4);
          if($i ~ /^TX:/)    tx=substr($i,4)" "$(i+1);
          if($i ~ /^RX:/)    rx=substr($i,4)" "$(i+1);
          if($i ~ /^Total:/) tot=substr($i,7)" "$(i+1);
        }
        if(tx!="")  SIDTX[s]=tx;
        if(rx!="")  SIDRX[s]=rx;
        if(tot!="") SIDTOT[s]=tot;
        if(upv!="") SIDUP[s]=upv;
        ip=client_ip(); if(ip!="") SIDCIP[s]=ip;
        SIDTS[s]=$1" "$2;
        next;
      }
      END {
        for(s in SIDPP){
          pp=SIDPP[s];
          print pp"|"SIDCIP[s]"|"SIDTX[s]"|"SIDRX[s]"|"SIDTOT[s]"|"SIDUP[s]"|"SIDTS[s]
        }
      }
    ' "$WSLOG" 2>/dev/null
  )
fi

# --- 3) active sessions window ---
LIVE_WINDOW=45
now_epoch=$(date +%s)
declare -A ACTIVEPORT
for pport in "${!S_PORT[@]}"; do
  ts="${S_TS[$pport]}"
  [[ -z "$ts" ]] && continue
  e=$(date -d "$ts" +%s 2>/dev/null) || continue
  [[ -z "$e" ]] && continue
  if (( now_epoch - e <= LIVE_WINDOW )); then
    ACTIVEPORT[$pport]=1
  fi
done

clear
ui_header "SSH LIVE SESSION MONITOR"

declare -A USER_SESS
total_live=0

for pport in "${!ACTIVEPORT[@]}"; do
  user="${PORT2USER[$pport]}"
  [[ -z "$user" ]] && user="(detecting)"
  cip="${S_CIP[$pport]}"; cip="${cip%%:*}"; [[ -z "$cip" ]] && cip="(detecting)"
  up="${S_UP[$pport]}";  [[ -z "$up" ]] && up="-"
  tx="${S_TX[$pport]:--}"; rx="${S_RX[$pport]:--}"; tot="${S_TOT[$pport]:--}"
  USER_SESS[$user]=$(( ${USER_SESS[$user]:-0} + 1 ))
  total_live=$((total_live+1))
  ui_rule
  ui_kv "Username"  "$user" "$CYAN"
  ui_kv "Client IP" "$cip"
  ui_kv "Uptime"    "$up"
  ui_kv "Bandwidth" "TX ${tx} | RX ${rx} | Total ${tot}"
done

if [[ $total_live -eq 0 ]]; then
  ui_rule
  echo -e " ${YELLOW}No active SSH sessions.${NC}"
fi

ui_rule
echo -e " ${WHITE}PER-USER SESSIONS (vs IP limit)${NC}"
ui_rule
shown_users=0
while IFS='|' read -r u limit; do
  [[ -z "$u" ]] && continue
  cnt=${USER_SESS[$u]:-0}
  [[ "$cnt" -le 0 ]] && continue
  col="$GREEN"
  if [[ ! "$limit" =~ ^[0-9]{1,6}$ ]]; then
    limd="?"
  elif (( 10#$limit == 0 )); then
    limd="Unlimited"
  else
    limd="$(( 10#$limit ))"
    (( cnt > 10#$limit )) && col="$RED"
  fi
  printf " ${WHITE}%-14s${NC} ${col}%s / %s${NC}\n" "$u" "$cnt" "$limd"
  shown_users=$((shown_users+1))
done < <(db_query "SELECT username, limit_ip FROM accounts WHERE protocol='ssh' AND status='active' ORDER BY username;")
if [[ $shown_users -eq 0 ]]; then
  echo -e " ${YELLOW}No users with active connections.${NC}"
fi
ui_rule
echo -e " Total live sessions : ${GREEN}${total_live}${NC}"
ui_foot
ui_back
menu
