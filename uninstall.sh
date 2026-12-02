#!/usr/bin/env bash
# =============================================================================
#  uninstall.sh
#  Completely removes Xray-core, Nginx VLESS vhost, Cloudflare Origin Certs,
#  BBR sysctl config, helper scripts, and saved state installed by setup.sh.
#
#  Usage:
#    bash uninstall.sh [--yes]
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [-y|--yes]

Removes Xray-core, Nginx vless-xhttp site, /etc/ssl/cloudflare, BBR sysctl file,
helper commands (vless-add-user, vless-del-user), and ~/.vless-config.

Options:
  -y, --yes   Skip the confirmation prompt.
  -h, --help  Show this help message.
EOF
}

AUTO_YES=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) AUTO_YES=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help for usage)" ;;
  esac
done

SUDO=""
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

echo
echo "=============================================================="
echo -e "${YELLOW} VLESS + XHTTP + Nginx Uninstaller${NC}"
echo "=============================================================="
echo " This will stop and remove:"
echo "   - Xray-core service, binary, logs, and /usr/local/etc/xray"
echo "   - Nginx config: /etc/nginx/sites-{available,enabled}/vless-xhttp.conf"
echo "   - Cloudflare Origin Certs: /etc/ssl/cloudflare"
echo "   - BBR sysctl drop-in: /etc/sysctl.d/99-vless-bbr.conf"
echo "   - Helpers: /usr/local/bin/vless-add-user & vless-del-user"
echo "   - Saved state directory: ~/.vless-config"
echo
echo " Shared apt packages (nginx, curl, jq, openssl, uuid-runtime, qrencode)"
echo " will NOT be removed."
echo "=============================================================="
echo

if [[ "$AUTO_YES" != true ]]; then
  if [[ -t 0 ]]; then
    read -rp "Proceed with uninstall? [y/N] " ans || die "Uninstall aborted."
    [[ "$ans" =~ ^[Yy]$ ]] || die "Uninstall aborted."
  else
    die "Non-interactive shell detected. Re-run with --yes."
  fi
fi

# ---------- 1. stop & remove Xray --------------------------------------------
if command -v systemctl >/dev/null 2>&1; then
  systemctl is-active --quiet xray 2>/dev/null && { info "Stopping Xray..."; $SUDO systemctl stop xray; }
  systemctl is-enabled --quiet xray 2>/dev/null && $SUDO systemctl disable xray >/dev/null 2>&1 || true
fi

if command -v curl >/dev/null 2>&1; then
  info "Running official Xray uninstaller..."
  TMP_INSTALLER="$(mktemp)"
  trap 'rm -f "$TMP_INSTALLER"' EXIT
  if curl -fsSL --max-time 15 "https://github.com/XTLS/Xray-install/raw/main/install-release.sh" -o "$TMP_INSTALLER"; then
    $SUDO bash "$TMP_INSTALLER" remove --purge || warn "Official uninstaller errored; cleaning up manually."
  fi
  rm -f "$TMP_INSTALLER"
  trap - EXIT
fi

$SUDO rm -rf \
  /usr/local/bin/xray \
  /usr/local/share/xray \
  /usr/local/etc/xray \
  /var/log/xray \
  /etc/systemd/system/xray.service \
  /etc/systemd/system/xray@.service \
  /etc/systemd/system/xray.service.d \
  /etc/systemd/system/xray@.service.d

if command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl daemon-reload || true
  $SUDO systemctl reset-failed xray 2>/dev/null || true
fi
ok "Xray-core removed."

# ---------- 2. remove Nginx vhost & certs ------------------------------------
$SUDO rm -f /etc/nginx/sites-enabled/vless-xhttp.conf /etc/nginx/sites-available/vless-xhttp.conf
if command -v nginx >/dev/null 2>&1 && systemctl is-active --quiet nginx 2>/dev/null; then
  if $SUDO nginx -t >/dev/null 2>&1; then
    $SUDO systemctl reload nginx || true
  else
    $SUDO systemctl stop nginx || true
  fi
fi
$SUDO rm -rf /etc/ssl/cloudflare
ok "Nginx vhost and Cloudflare Origin certs removed."

# ---------- 3. remove BBR drop-in & helpers ----------------------------------
if [[ -f /etc/sysctl.d/99-vless-bbr.conf ]]; then
  $SUDO rm -f /etc/sysctl.d/99-vless-bbr.conf
  $SUDO sysctl --system >/dev/null 2>&1 || true
  ok "Removed BBR sysctl config."
fi

for bin in /usr/local/bin/vless-add-user /usr/local/bin/vless-del-user; do
  if [[ -e "$bin" || -L "$bin" ]]; then
    $SUDO rm -f "$bin"
    ok "Removed $bin."
  fi
done

# ---------- 4. remove saved state --------------------------------------------
STATE_DIRS=("${HOME}/.vless-config")
if [[ -n "${SUDO_USER:-}" ]]; then
  SUDO_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6 || true)"
  [[ -n "$SUDO_HOME" ]] && STATE_DIRS+=("${SUDO_HOME}/.vless-config")
fi
STATE_DIRS+=("/home/ubuntu/.vless-config")

for dir in "${STATE_DIRS[@]}"; do
  if [[ -d "$dir" ]]; then
    $SUDO rm -rf "$dir"
    ok "Removed $dir."
  fi
done

echo
echo "=============================================================="
echo -e "${GREEN} Uninstall Complete${NC}"
echo "=============================================================="
echo " Remember to remove your Cloudflare DNS record and revoke the"
echo " Origin Certificate + close AWS Security Group TCP 443."
echo "=============================================================="
