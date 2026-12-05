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
deploy_from_dir() {
  local srcdir="$1"
  [[ -d "$srcdir/scripts/lib" ]] || { err "Invalid source package (no scripts/lib)."; return 1; }

  mkdir -p /usr/local/sbin/lib
  install -m 0644 "$srcdir/scripts/lib/"*.sh /usr/local/sbin/lib/ 2>/dev/null

  find "$srcdir/scripts" -type f -name '*.sh' ! -path '*/lib/*' | while read -r file; do
    name=$(basename "$file" .sh)
    install -m 0755 "$file" "/usr/local/sbin/$name"
  done

  [[ -f "$srcdir/scripts/menu/menu.sh" ]] && install -m 0755 "$srcdir/scripts/menu/menu.sh" /usr/local/sbin/menu
  [[ -f "$srcdir/uninstall.sh" ]]        && install -m 0755 "$srcdir/uninstall.sh" /usr/local/sbin/uninstall

  # Record the deployed revision for the "up to date" check.
  local sha; sha=$(repo_latest_commit)
  [[ -n "$sha" ]] && echo "$sha" > /etc/ssh-only/.commit
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] updated from ${UREPO_OWNER}/${UREPO_NAME}" >> /etc/ssh-only/.update.log 2>/dev/null
  return 0
}

do_update() {
  local srcdir="" tmpdir=""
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
    if ! git -C "$srcdir" pull --ff-only >/dev/null 2>&1; then
      warn "git pull failed (offline or local changes); downloading tarball instead."
      srcdir=""
    fi
  fi

  if [[ -z "$srcdir" ]]; then
    tmpdir=$(mktemp -d)
    info "Downloading package from GitHub..."
    if ! (wget -qO "$tmpdir/repo.tar.gz" "$UTARBALL" || curl -fsSL "$UTARBALL" -o "$tmpdir/repo.tar.gz"); then
      err "Download failed. Check internet connection."
      rm -rf "$tmpdir"
      ui_back; return 1
    fi
    tar -xzf "$tmpdir/repo.tar.gz" -C "$tmpdir" >/dev/null 2>&1
    srcdir="$tmpdir/${UREPO_NAME}-${UREPO_BRANCH}"
    [[ ! -d "$srcdir" ]] && srcdir=$(find "$tmpdir" -maxdepth 1 -type d ! -path "$tmpdir" | head -1)
  fi

  if ! deploy_from_dir "$srcdir"; then
    [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"
    ui_back; return 1
  fi
  [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"

  ok "Management scripts updated."
  info "Restarting affected timers so changes take effect..."
  systemctl daemon-reload >/dev/null 2>&1
  for t in autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer clean.timer; do
    systemctl is-active --quiet "$t" 2>/dev/null && systemctl restart "$t" >/dev/null 2>&1
  done
  systemctl restart dropbear >/dev/null 2>&1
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
  echo -e " ${YELLOW}They do NOT touch your accounts, database, certificates${NC}"
  echo -e " ${YELLOW}or installed services.${NC}"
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

menu_update
