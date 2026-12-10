#!/usr/bin/env bash
# =============================================================================
#  uninstall.sh
#  Completely removes Xray-core, optional Cloudflare WARP, Nginx VLESS vhost,
#  Cloudflare Origin Certs, BBR sysctl config, helper scripts, and saved state
#  installed by setup.sh.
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

Removes Xray-core, Cloudflare WARP (if installed), Cloudflare UFW rules &
weekly sync timer (if installed), Nginx vless-xhttp site, /etc/ssl/cloudflare,
BBR sysctl file, helper commands (vless-add-user, vless-del-user,
vless-cf-firewall), and ~/.vless-config.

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

WARP_PRESENT=false
if command -v warp-cli >/dev/null 2>&1 \
  || dpkg -s cloudflare-warp >/dev/null 2>&1 \
  || [[ -f /etc/apt/sources.list.d/cloudflare-client.list ]] \
  || [[ -f /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg ]]; then
  WARP_PRESENT=true
fi

CF_FW_PRESENT=false
if [[ -e /usr/local/bin/vless-cf-firewall ]] \
  || [[ -f /etc/systemd/system/vless-cf-firewall.timer ]] \
  || [[ -f /etc/systemd/system/vless-cf-firewall.service ]] \
  || (command -v ufw >/dev/null 2>&1 && $SUDO ufw status numbered 2>/dev/null | grep -q '# kingstealth-cf'); then
  CF_FW_PRESENT=true
fi

DNS_TUNNEL_PRESENT=false
if [[ -e /usr/local/bin/slipstream-server ]] \
  || [[ -e /usr/local/bin/vless-dns-tunnel ]] \
  || [[ -d /etc/slipstream ]] \
  || [[ -f /etc/systemd/system/kingstealth-dns-tunnel.service ]] \
  || (command -v ufw >/dev/null 2>&1 && $SUDO ufw status numbered 2>/dev/null | grep -q '# kingstealth-dns-tunnel'); then
  DNS_TUNNEL_PRESENT=true
fi

DDNS_PRESENT=false
if [[ -e /usr/local/bin/vless-cf-ddns ]] \
  || [[ -f /usr/local/etc/xray/cf-ddns.env ]] \
  || [[ -f /etc/systemd/system/kingstealth-ddns.timer ]] \
  || [[ -f /etc/systemd/system/kingstealth-ddns.service ]]; then
  DDNS_PRESENT=true
fi

HY2_PRESENT=false
if [[ -e /usr/local/bin/hysteria ]] \
  || [[ -e /usr/local/bin/vless-hysteria2 ]] \
  || [[ -d /etc/hysteria ]] \
  || [[ -f /etc/systemd/system/kingstealth-hysteria2.service ]] \
  || (command -v ufw >/dev/null 2>&1 && $SUDO ufw status numbered 2>/dev/null | grep -q '# kingstealth-hysteria2'); then
  HY2_PRESENT=true
fi

echo
echo "=============================================================="
echo -e "${YELLOW} VLESS + XHTTP + Nginx Uninstaller${NC}"
echo "=============================================================="
echo " This will stop and remove:"
echo "   - Xray-core service, binary, logs, and /usr/local/etc/xray"
if [[ "$WARP_PRESENT" == true ]]; then
  echo "   - Cloudflare WARP (warp-svc, cloudflare-warp package, apt repo & keyring)"
fi
if [[ "$CF_FW_PRESENT" == true ]]; then
  echo "   - Cloudflare UFW 443 rules (kingstealth-cf) & weekly sync timer (SSH/UFW kept)"
fi
if [[ "$DNS_TUNNEL_PRESENT" == true ]]; then
  echo "   - Slipstream DNS tunnel (kingstealth-dns-tunnel.service, /etc/slipstream, UDP 53 UFW rule)"
fi
if [[ "$DDNS_PRESENT" == true ]]; then
  echo "   - Cloudflare Auto-DDNS (kingstealth-ddns.{service,timer}, cf-ddns.env)"
fi
if [[ "$HY2_PRESENT" == true ]]; then
  echo "   - Hysteria2 (kingstealth-hysteria2.service, /etc/hysteria, UDP 53 UFW rule)"
fi
echo "   - Nginx config: /etc/nginx/sites-{available,enabled}/vless-xhttp.conf"
echo "   - Cloudflare Origin Certs: /etc/ssl/cloudflare"
echo "   - BBR & UDP sysctl drop-ins: /etc/sysctl.d/99-{vless-bbr,kingstealth-udp}.conf"
echo "   - Helpers: /usr/local/bin/{kingstealth,vless-add-user,vless-del-user,vless-cf-firewall,vless-cf-ddns,vless-dns-tunnel,vless-hysteria2}"
echo "   - Saved state directory: ~/.vless-config"
echo
echo " Shared apt packages (nginx, curl, jq, openssl, uuid-runtime, qrencode, ufw)"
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

# ---------- 1b. stop & remove Cloudflare WARP (if installed) -----------------
if [[ "$WARP_PRESENT" == true ]]; then
  info "Removing Cloudflare WARP..."
  if command -v warp-cli >/dev/null 2>&1; then
    $SUDO warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet warp-svc 2>/dev/null && $SUDO systemctl stop warp-svc || true
    systemctl is-enabled --quiet warp-svc 2>/dev/null && $SUDO systemctl disable warp-svc >/dev/null 2>&1 || true
  fi
  if command -v apt-get >/dev/null 2>&1 && dpkg -s cloudflare-warp >/dev/null 2>&1; then
    $SUDO apt-get purge -y -qq cloudflare-warp >/dev/null 2>&1 || warn "Failed to purge cloudflare-warp package."
    $SUDO apt-get autoremove -y -qq >/dev/null 2>&1 || true
  fi
  $SUDO rm -f \
    /etc/apt/sources.list.d/cloudflare-client.list \
    /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
  $SUDO rm -rf /var/lib/cloudflare-warp
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl daemon-reload || true
    $SUDO systemctl reset-failed warp-svc 2>/dev/null || true
  fi
  ok "Cloudflare WARP removed."
fi

# ---------- 1c. stop & remove Slipstream DNS tunnel (if installed) -----------
if [[ "$DNS_TUNNEL_PRESENT" == true ]]; then
  info "Removing Slipstream DNS tunnel..."
  if [[ -x /usr/local/bin/vless-dns-tunnel ]]; then
    $SUDO /usr/local/bin/vless-dns-tunnel --remove || warn "vless-dns-tunnel --remove errored; cleaning up manually."
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet kingstealth-dns-tunnel 2>/dev/null && $SUDO systemctl stop kingstealth-dns-tunnel || true
    systemctl is-enabled --quiet kingstealth-dns-tunnel 2>/dev/null && $SUDO systemctl disable kingstealth-dns-tunnel >/dev/null 2>&1 || true
  fi
  $SUDO rm -rf /etc/slipstream /usr/local/bin/slipstream-server /usr/local/bin/vless-dns-tunnel /etc/systemd/system/kingstealth-dns-tunnel.service
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl daemon-reload || true
    $SUDO systemctl reset-failed kingstealth-dns-tunnel 2>/dev/null || true
  fi
  if command -v ufw >/dev/null 2>&1; then
    DNS_RULE_NUMS="$($SUDO ufw status numbered 2>/dev/null | awk '
      index($0, "# kingstealth-dns-tunnel") > 0 && /^\[[[:space:]]*[0-9]+\]/ {
        n = $0
        sub(/^\[[[:space:]]*/, "", n)
        sub(/\].*$/, "", n)
        print n
      }' | sort -nr || true)"
    for num in $DNS_RULE_NUMS; do
      $SUDO ufw --force delete "$num" >/dev/null || true
    done
    $SUDO ufw status 2>/dev/null | grep -q '^Status: active' && $SUDO ufw reload >/dev/null || true
  fi
  ok "Slipstream DNS tunnel removed."
fi

# ---------- 1d. stop & remove Cloudflare Auto-DDNS (if installed) ------------
if [[ "$DDNS_PRESENT" == true ]]; then
  info "Removing Cloudflare Auto-DDNS..."
  if [[ -x /usr/local/bin/vless-cf-ddns ]]; then
    $SUDO /usr/local/bin/vless-cf-ddns --remove || true
  fi
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl disable --now kingstealth-ddns.timer >/dev/null 2>&1 || true
    $SUDO systemctl disable kingstealth-ddns.service >/dev/null 2>&1 || true
  fi
  $SUDO rm -f /etc/systemd/system/kingstealth-ddns.service /etc/systemd/system/kingstealth-ddns.timer /usr/local/etc/xray/cf-ddns.env /usr/local/bin/vless-cf-ddns
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl daemon-reload || true
    $SUDO systemctl reset-failed kingstealth-ddns.service kingstealth-ddns.timer 2>/dev/null || true
  fi
  ok "Cloudflare Auto-DDNS removed."
fi

# ---------- 1e. stop & remove Hysteria2 (if installed) -----------------------
if [[ "$HY2_PRESENT" == true ]]; then
  info "Removing Hysteria2..."
  if [[ -x /usr/local/bin/vless-hysteria2 ]]; then
    $SUDO /usr/local/bin/vless-hysteria2 --remove || true
  fi
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl disable --now kingstealth-hysteria2 >/dev/null 2>&1 || true
  fi
  $SUDO rm -rf /etc/hysteria /usr/local/bin/hysteria /usr/local/bin/vless-hysteria2 /etc/systemd/system/kingstealth-hysteria2.service
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl daemon-reload || true
    $SUDO systemctl reset-failed kingstealth-hysteria2 2>/dev/null || true
  fi
  ok "Hysteria2 removed."
fi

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

# ---------- 3. remove Cloudflare UFW rules, timer, BBR drop-in & helpers -----
if [[ "$CF_FW_PRESENT" == true ]]; then
  info "Removing Cloudflare UFW rules and weekly sync timer (keeping UFW & SSH intact)..."
  if [[ -x /usr/local/bin/vless-cf-firewall ]]; then
    $SUDO /usr/local/bin/vless-cf-firewall --reset || warn "vless-cf-firewall --reset errored; cleaning up manually."
  else
    if command -v ufw >/dev/null 2>&1; then
      CF_RULE_NUMS="$($SUDO ufw status numbered 2>/dev/null | awk '
        index($0, "# kingstealth-cf") > 0 && /^\[[[:space:]]*[0-9]+\]/ {
          n = $0
          sub(/^\[[[:space:]]*/, "", n)
          sub(/\].*$/, "", n)
          print n
        }' | sort -nr || true)"
      for num in $CF_RULE_NUMS; do
        $SUDO ufw --force delete "$num" >/dev/null || true
      done
      $SUDO ufw status 2>/dev/null | grep -q '^Status: active' && $SUDO ufw reload >/dev/null || true
    fi
    if command -v systemctl >/dev/null 2>&1; then
      $SUDO systemctl disable --now vless-cf-firewall.timer >/dev/null 2>&1 || true
    fi
    $SUDO rm -f /etc/systemd/system/vless-cf-firewall.timer /etc/systemd/system/vless-cf-firewall.service
    if command -v systemctl >/dev/null 2>&1; then
      $SUDO systemctl daemon-reload || true
      $SUDO systemctl reset-failed vless-cf-firewall.service vless-cf-firewall.timer 2>/dev/null || true
    fi
  fi
  ok "Cloudflare firewall rules and timer removed."
fi

if [[ -f /etc/sysctl.d/99-vless-bbr.conf || -f /etc/sysctl.d/99-kingstealth-udp.conf ]]; then
  $SUDO rm -f /etc/sysctl.d/99-vless-bbr.conf /etc/sysctl.d/99-kingstealth-udp.conf
  $SUDO sysctl --system >/dev/null 2>&1 || true
  ok "Removed BBR/UDP sysctl configs."
fi

for bin in /usr/local/bin/kingstealth /usr/local/bin/vless-add-user /usr/local/bin/vless-del-user /usr/local/bin/vless-cf-firewall /usr/local/bin/vless-cf-ddns /usr/local/bin/vless-dns-tunnel /usr/local/bin/vless-hysteria2; do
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
