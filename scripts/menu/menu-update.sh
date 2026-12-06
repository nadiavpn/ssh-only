#!/usr/bin/env bash
# ========================================================
# Project: Nadia VPN SSH Only
# Description: Self-update from GitHub (management scripts only)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/nadiavpn/ssh-only
# ========================================================
[[ -f /usr/local/sbin/lib/common.sh ]] && . /usr/local/sbin/lib/common.sh
require_root

# Repository the update is pulled from (this fork).
UREPO_OWNER="nadiavpn"
UREPO_NAME="ssh-only"
UREPO_BRANCH="main"
UTARBALL="https://github.com/${UREPO_OWNER}/${UREPO_NAME}/archive/refs/heads/${UREPO_BRANCH}.tar.gz"

last_commit_file() { cat /etc/ssh-only/.commit 2>/dev/null || echo "unknown"; }

repo_latest_commit() {
  local sha
  # 1) git ls-remote: no API rate limit, always current.
  sha=$(timeout 20 git ls-remote "https://github.com/${UREPO_OWNER}/${UREPO_NAME}.git" "refs/heads/${UREPO_BRANCH}" 2>/dev/null | awk '{print $1}' | head -1)
  if [[ -n "$sha" ]]; then echo "$sha"; return 0; fi
  # 2) GitHub API fallback (may be rate limited).
  curl -fsSL --max-time 15 \
    "https://api.github.com/repos/${UREPO_OWNER}/${UREPO_NAME}/commits/${UREPO_BRANCH}" 2>/dev/null \
    | grep -m1 '"sha"' | sed -E 's/.*"sha": *"([0-9a-f]+)".*/\1/'
}

# Deploy management scripts/libraries from a source directory.
# Mirrors the logic in install.sh so both stay in sync.
# $2 is the commit being deployed; it is what /etc/ssh-only/.commit records.
# Returns non-zero if any file failed to install; .commit is then left alone,
# since it would name a revision that is not (fully) deployed.
# One file, replaced by a rename: the minute jobs and the API source these
# files at any moment, and "install" alone rewrites the target in place, so
# they could read half a library.
put_file() {  # MODE SRC DEST
  local tmp="${3}.new.$$"
  if install -m "$1" "$2" "$tmp" && mv -f "$tmp" "$3"; then return 0; fi
  rm -f "$tmp"; err "Could not install $3"; return 1
}

deploy_from_dir() {
  local srcdir="$1" sha="${2:-}" failed=0 file name
  [[ -d "$srcdir/scripts/lib" ]] || { err "Invalid source package (no scripts/lib)."; return 1; }

  mkdir -p /usr/local/sbin/lib
  for file in "$srcdir/scripts/lib/"*.sh; do
    put_file 0644 "$file" "/usr/local/sbin/lib/$(basename "$file")" || failed=1
  done

  # Not a pipe: a "while" at the end of a pipe runs in a subshell, and its
  # failures never reached the caller.
  while IFS= read -r file; do
    name=$(basename "$file" .sh)
    put_file 0755 "$file" "/usr/local/sbin/$name" || failed=1
  done < <(find "$srcdir/scripts" -type f -name '*.sh' ! -path '*/lib/*')

  if [[ -f "$srcdir/scripts/menu/menu.sh" ]]; then
    put_file 0755 "$srcdir/scripts/menu/menu.sh" /usr/local/sbin/menu || failed=1
  fi
  if [[ -f "$srcdir/uninstall.sh" ]]; then
    put_file 0755 "$srcdir/uninstall.sh" /usr/local/sbin/uninstall || failed=1
  fi

  if (( failed )); then
    err "Some files could not be installed (see above); /etc/ssh-only/.commit was not updated."
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] update to ${sha:-unknown} FAILED part-way" >> /etc/ssh-only/.update.log 2>/dev/null
    return 1
  fi

  # Record the revision that was actually deployed, not whatever GitHub's
  # tip is now: the two differ for a local checkout that is ahead, or when
  # the branch moves during the download.
  if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "$sha" > /etc/ssh-only/.commit
  else
    warn "Could not tell which commit was deployed; /etc/ssh-only/.commit left unchanged."
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] updated to ${sha:-unknown} from ${UREPO_OWNER}/${UREPO_NAME}" >> /etc/ssh-only/.update.log 2>/dev/null
  return 0
}

# What a new version needs besides its files; every step is safe to run
# again and keeps customers connected (Xray restarts only when its config
# changed). Run as "menu-update --post-update" by do_update, and by
# expire-all once for a version installed by an older menu-update (which
# did not know these steps). Records the commit it ran for.
post_update() {
  systemctl daemon-reload >/dev/null 2>&1
  for t in autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer clean.timer; do
    systemctl is-active --quiet "$t" 2>/dev/null && systemctl restart "$t" >/dev/null 2>&1
  done
  # Security pieces that older installs lack. Both are idempotent and do not
  # disconnect anyone. Dropbear is no longer restarted here: that dropped
  # every connected WS/SSL/SlowDNS customer for a script update.
  [[ -x /usr/local/sbin/net-guard ]] && /usr/local/sbin/net-guard install >/dev/null 2>&1
  [[ -x /usr/local/sbin/cert-deploy && -d /etc/letsencrypt ]] && /usr/local/sbin/cert-deploy --hooks >/dev/null 2>&1
  # The website API's server code lives inside api-setup: write the new one
  # (nothing happens when the API is not installed).
  [[ -x /usr/local/sbin/api-setup ]] && /usr/local/sbin/api-setup refresh >/dev/null 2>&1
  # NoobzVPN, when installed: restarted only if its config or unit changed.
  [[ -x /usr/local/sbin/noobz-setup ]] && /usr/local/sbin/noobz-setup refresh >/dev/null 2>&1
  # OpenVPN customers' NAT and isolation (no restart while anyone is on it).
  [[ -x /usr/local/sbin/ovpn-net ]] && /usr/local/sbin/ovpn-net install >/dev/null 2>&1
  # Conntrack sized for a VPN server (raises only; nobody is disconnected).
  [[ -x /usr/local/sbin/sys-tune ]] && /usr/local/sbin/sys-tune >/dev/null 2>&1
  # Anti-abuse (auto IP ban, flood guard, SMTP block): units and table; the
  # settings and bans already there are kept.
  [[ -x /usr/local/sbin/ip-ban ]] && /usr/local/sbin/ip-ban install >/dev/null 2>&1
  # A certificate issued --standalone renews without stopping HAProxy once
  # the webroot is proven to work (a no-op otherwise).
  [[ -x /usr/local/sbin/cert-deploy ]] && /usr/local/sbin/cert-deploy --to-webroot >/dev/null 2>&1
  # Dropbear: no root password logins (customers never log in as root, and
  # nothing rate-limits guesses there). Takes effect at its next restart;
  # nobody is disconnected now.
  local db_unit=/etc/systemd/system/dropbear.service
  if [[ -f "$db_unit" ]] && grep -q '^ExecStart=/usr/sbin/dropbear ' "$db_unit" \
     && ! grep -qE '^ExecStart=/usr/sbin/dropbear .*-g( |$)' "$db_unit"; then
    sed -i 's|^ExecStart=/usr/sbin/dropbear |ExecStart=/usr/sbin/dropbear -g |' "$db_unit" && systemctl daemon-reload
  fi
  # ...and no listening ports opened by customers (-k: remote forwarding;
  # tunnels use local forwarding). Also at the next restart.
  if [[ -f "$db_unit" ]] && grep -q '^ExecStart=/usr/sbin/dropbear ' "$db_unit" \
     && ! grep -qE '^ExecStart=/usr/sbin/dropbear .*-k( |$)' "$db_unit"; then
    sed -i 's|^ExecStart=/usr/sbin/dropbear |ExecStart=/usr/sbin/dropbear -k |' "$db_unit" && systemctl daemon-reload
  fi
  # ...and no blank-password logins (-B; every account has a password).
  if [[ -f "$db_unit" ]] && grep -qE '^ExecStart=/usr/sbin/dropbear .*-B( |$)' "$db_unit"; then
    sed -i -E '/^ExecStart=\/usr\/sbin\/dropbear /s/ -B( |$)/\1/' "$db_unit" && systemctl daemon-reload
  fi
  # Squid's cache manager closed to customers' tunnels (only when Debian's
  # line is still there; "squid -k reconfigure" keeps clients connected, and
  # a stopped Squid stays stopped).
  if [[ -x /usr/local/sbin/squid-rules && -f /etc/squid/squid.conf ]] \
     && grep -qE '^[[:space:]]*http_access[[:space:]]+allow[[:space:]]+localhost[[:space:]]+manager[[:space:]]*$' /etc/squid/squid.conf; then
    /usr/local/sbin/squid-rules --no-start >/dev/null 2>&1 || warn "Squid rules not rewritten; run: squid-rules"
  fi
  # Log size caps (hourly), journal caps, quiet per-minute jobs.
  [[ -x /usr/local/sbin/fixlog ]] && /usr/local/sbin/fixlog --install >/dev/null 2>&1
  # WireGuard, when installed: its unit and firewall table again; the
  # interface stays up, so nobody is disconnected.
  [[ -x /usr/local/sbin/wg-setup ]] && /usr/local/sbin/wg-setup refresh >/dev/null 2>&1
  # UDPGW on 7100 and 7200 as well as 7300. Not where BadVPN was never
  # built: that would install compilers here (menu -> install it by hand).
  [[ -x /usr/local/sbin/udpgw-setup && -x /etc/badvpn/badvpn-udpgw ]] && /usr/local/sbin/udpgw-setup install >/dev/null 2>&1
  # Xray, when installed: its config from the new version (new transports),
  # then HAProxy's routes to them. xray-sync restarts Xray only when the
  # config changed (the minute job would do it anyway); haproxy-cfg checks
  # the new config and reloads HAProxy, which keeps every connection.
  if [[ -f /usr/local/etc/xray/config.json && -x /usr/local/sbin/xray-sync ]]; then
    /usr/local/sbin/xray-sync >/dev/null 2>&1 || warn "Xray config not rebuilt; run: xray-sync"
    [[ -x /usr/local/sbin/haproxy-cfg ]] && { /usr/local/sbin/haproxy-cfg >/dev/null 2>&1 || warn "HAProxy config not rebuilt; run: haproxy-cfg"; }
  fi
  cp -f /etc/ssh-only/.commit /etc/ssh-only/.post-update 2>/dev/null
  return 0
}

do_update() {
  local srcdir="" tmpdir="" sha=""
  clear
  ui_header "UPDATE FROM GITHUB"
  info "Fetching ${UREPO_OWNER}/${UREPO_NAME} (${UREPO_BRANCH})..."

  # Prefer a local git checkout if this script lives inside one.
  local self_dir; self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
  local cand=""
  for cand in "$self_dir/.." "/root/${UREPO_NAME}" "/opt/${UREPO_NAME}" "/usr/local/src/${UREPO_NAME}"; do
    if [[ -d "$cand/.git" && -d "$cand/scripts" ]]; then
      srcdir="$(cd "$cand" && pwd)"
      break
    fi
  done

  if [[ -n "$srcdir" ]]; then
    info "Using local git checkout: $srcdir"
    # Uncommitted edits would be deployed under a commit id that does not
    # contain them. They are the operator's own work, so stop rather than
    # deploy them or silently replace them with GitHub's copy. Untracked
    # files count under scripts/ only: deploy_from_dir installs every .sh
    # found there, committed or not.
    local dirty
    dirty=$( { git -C "$srcdir" status --porcelain --untracked-files=no
               git -C "$srcdir" status --porcelain --untracked-files=all -- scripts uninstall.sh; } 2>/dev/null | sort -u)
    if [[ -n "$dirty" ]]; then
      err "The checkout has uncommitted changes:"
      sed 's/^/    /' <<<"$dirty"
      info "Commit or discard them in $srcdir, then update again."
      ui_back; return 1
    fi
    local pull_out
    if pull_out=$(git -C "$srcdir" pull --ff-only 2>&1); then
      sha=$(git -C "$srcdir" rev-parse HEAD 2>/dev/null)
    else
      # Deploying GitHub's tip instead would silently undo every commit that
      # exists only here (and a diverged checkout has some). Stop instead.
      err "git pull failed in $srcdir; nothing was deployed:"
      tail -n 4 <<<"$pull_out" | sed 's/^/    /'
      if [[ -n "$(git -C "$srcdir" rev-list -1 '@{u}..HEAD' 2>/dev/null)" ]]; then
        info "The checkout has commits GitHub does not have (diverged)."
        info "Push them, or rebase onto origin/${UREPO_BRANCH}, then update again."
      else
        info "Check the server's internet connection, then update again."
      fi
      ui_back; return 1
    fi
  fi

  if [[ -z "$srcdir" ]]; then
    tmpdir=$(mktemp -d)
    # Download the exact commit that is recorded afterwards.
    sha=$(repo_latest_commit)
    local url="$UTARBALL"
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && url="https://github.com/${UREPO_OWNER}/${UREPO_NAME}/archive/${sha}.tar.gz"
    info "Downloading package from GitHub..."
    if ! (wget -qO "$tmpdir/repo.tar.gz" "$url" || curl -fsSL "$url" -o "$tmpdir/repo.tar.gz"); then
      err "Download failed. Check internet connection."
      rm -rf "$tmpdir"
      ui_back; return 1
    fi
    if ! tar -xzf "$tmpdir/repo.tar.gz" -C "$tmpdir" >/dev/null 2>&1; then
      err "The downloaded package could not be unpacked; nothing was deployed."
      rm -rf "$tmpdir"; ui_back; return 1
    fi
    srcdir=$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d | head -1)
  fi

  if ! deploy_from_dir "$srcdir" "$sha"; then
    [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"
    ui_back; return 1
  fi
  [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"

  ok "Management scripts updated (${sha:0:12})."
  info "Applying the new version (timers, firewall, Xray, HAProxy, ...)..."
  # The new copy of this script: this running one is the old version, read
  # into memory before the update, and would run the old steps.
  if [[ -x /usr/local/sbin/menu-update ]]; then
    /usr/local/sbin/menu-update --post-update
  else
    post_update
  fi
  ok "Done."
  echo ""
  warn "Returning to the update menu to use the new version."
  ui_back
}

check_update() {
  clear
  ui_header "CHECK FOR UPDATE"
  local local_sha remote_sha
  local_sha=$(last_commit_file)
  info "Checking GitHub..."
  remote_sha=$(repo_latest_commit)

  if [[ -z "$remote_sha" ]]; then
    err "Could not reach GitHub (offline or rate limited)."
    ui_back; return 1
  fi

  ui_kv "Installed" "${local_sha:0:12}"
  ui_kv "Latest"    "${remote_sha:0:12}"
  ui_rule

  if [[ "$local_sha" == "$remote_sha" ]]; then
    ok "You are on the latest version."
  else
    warn "A newer version is available."
    read -rp " Update now? (y/N): " c
    if [[ "$c" =~ ^[Yy]$ ]]; then
      do_update
      return 0
    fi
    info "Update skipped."
  fi
  ui_back
}

show_info() {
  clear
  ui_header "UPDATE INFO"
  ui_kv "Repository" "${UREPO_OWNER}/${UREPO_NAME}"
  ui_kv "Branch"     "${UREPO_BRANCH}"
  ui_kv "Installed"  "$(last_commit_file)"
  ui_rule
  echo -e " ${WHITE}Updates replace the management scripts in /usr/local/sbin${NC}"
  echo -e " ${WHITE}and their libraries in /usr/local/sbin/lib.${NC}"
  echo -e " ${YELLOW}They do NOT touch your accounts, database or certificates.${NC}"
  echo -e " ${YELLOW}Xray restarts once when a new version changes its config${NC}"
  echo -e " ${YELLOW}(its users reconnect); nobody else is disconnected.${NC}"
  ui_rule
  if [[ -f /etc/ssh-only/.update.log ]]; then
    echo -e " ${WHITE}Last updates:${NC}"
    tail -n 5 /etc/ssh-only/.update.log
  fi
  ui_foot
  ui_back
}

menu_update() {
  # Bound the depth: see menu_depth_guard in lib/common.sh.
  menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
  clear
  ui_header "UPDATE PANEL"
  ui_kv "Installed" "$(last_commit_file | cut -c1-12)"
  ui_rule
  ui_opt 1 "Check for update"
  ui_opt 2 "Update now (force)"
  ui_opt 3 "Update info / what gets updated"
  ui_opt 4 "Reinstall (jalankan installer penuh)"
  ui_rule
  ui_opt 0 "Back to System Menu"
  ui_foot
  # No input (stdin closed): leave instead of looping back here.
  if ! read -rp " Select option : " opt; then
      clear ; menu ; exit 0
  fi
  case "$opt" in
    1) check_update ; menu_update ;;
    2) do_update ; menu_update ;;
    3) show_info ; menu_update ;;
    4) menu-reinstall ;;
    0|x|X) clear ; menu-system ;;
    *) err "Invalid option."; sleep 1; menu_update ;;
  esac
}

if [[ "${1:-}" == "--post-update" ]]; then
  post_update
  exit 0
fi
menu_update
