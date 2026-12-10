#!/usr/bin/env bash
# =============================================================================
#  kingstealth.sh (installed as /usr/local/bin/kingstealth)
#  Friendly interactive terminal dashboard & management CLI for kingstealth.
#
#  Usage:
#    kingstealth              Open interactive dashboard menu
#    kingstealth status       Print live service & configuration summary
#    kingstealth health       Run one-click health check
#    kingstealth links        Print all VLESS links (+ QR if TTY)
# =============================================================================

set -euo pipefail

BOLD='\033[1m'; DIM='\033[2m'
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

RAW_BASE="https://raw.githubusercontent.com/poVvisal/kingstealth/main"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_SETTINGS="/usr/local/etc/xray/settings.env"
SLIPSTREAM_ENV="/etc/slipstream/dns-tunnel.env"
DDNS_ENV="/usr/local/etc/xray/cf-ddns.env"

SUDO=""
if [[ "${1:-}" != "-h" && "${1:-}" != "--help" && $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

REAL_USER="${SUDO_USER:-${USER:-$(id -un 2>/dev/null || echo root)}}"
REAL_HOME="$(awk -F: -v u="$REAL_USER" '$1 == u { print $6; exit }' /etc/passwd 2>/dev/null || echo "${HOME:-/root}")"
REAL_HOME="${REAL_HOME:-${HOME:-/root}}"
STATE_DIR="${REAL_HOME}/.vless-config"

usage() {
  cat <<EOF
Usage: $(basename "$0") [command]

Interactive terminal dashboard for kingstealth (VLESS + XHTTP + Cloudflare CDN
+ optional WARP, UFW Firewall, Slipstream UDP-53 DNS Tunnel, and Auto-DDNS).

Commands:
  (none)     Open interactive dashboard menu
  status     Show live service & configuration status
  health     Run one-click health check
  links      Print all VLESS / Green client links
  restart    Cleanly restart all installed kingstealth services (zero errors)
  nuke       Stop & wipe all kingstealth services/configs cleanly (keeps SSH)
  reboot     Reboot the EC2 instance (with confirmation)
  -h, --help Show this help message
EOF
}

# ---------- state loading & persistence --------------------------------------
load_state() {
  CARRIER_PRESET=""
  PROFILE_NAME=""
  CF_DOMAIN=""
  CF_EDGE_IP=""
  XHTTP_PATH=""
  XRAY_PORT="10000"
  ENABLE_WARP="false"
  WARP_PORT="40000"
  ENABLE_CF_FIREWALL="false"
  DNS_TUNNEL_DOMAIN=""
  DNS_LISTEN_PORT="53"

  if [[ -r "$XRAY_SETTINGS" ]]; then
    # shellcheck disable=SC1090
    source "$XRAY_SETTINGS"
  elif [[ -r "${STATE_DIR}/settings.env" ]]; then
    # shellcheck disable=SC1090
    source "${STATE_DIR}/settings.env"
  fi
  if [[ -r "$SLIPSTREAM_ENV" ]]; then
    # shellcheck disable=SC1090
    source "$SLIPSTREAM_ENV"
  fi
}

save_settings_env() {
  local tmp_file
  tmp_file="$(mktemp)"
  {
    printf 'CARRIER_PRESET=%q\n' "${CARRIER_PRESET:-orange}"
    printf 'GREEN_ENGINE=%q\n' "${GREEN_ENGINE:-hysteria2}"
    printf 'PROFILE_NAME=%q\n' "${PROFILE_NAME:-KingStealth}"
    printf 'CF_DOMAIN=%q\n' "${CF_DOMAIN:-}"
    printf 'CF_EDGE_IP=%q\n' "${CF_EDGE_IP:-104.18.6.105}"
    printf 'XHTTP_PATH=%q\n' "${XHTTP_PATH:-}"
    printf 'XRAY_PORT=%q\n' "${XRAY_PORT:-10000}"
    printf 'ENABLE_WARP=%q\n' "${ENABLE_WARP:-false}"
    printf 'WARP_PORT=%q\n' "${WARP_PORT:-40000}"
    printf 'ENABLE_CF_FIREWALL=%q\n' "${ENABLE_CF_FIREWALL:-false}"
  } > "$tmp_file"
  mkdir -p "$STATE_DIR"
  cp "$tmp_file" "${STATE_DIR}/settings.env"
  if [[ "$REAL_USER" != "root" ]]; then
    $SUDO chown -R "${REAL_USER}:${REAL_USER}" "$STATE_DIR" 2>/dev/null || true
  fi
  $SUDO install -m 644 "$tmp_file" "$XRAY_SETTINGS"
  rm -f "$tmp_file"
}

svc_badge() {
  local unit="$1"
  if ! command -v systemctl >/dev/null 2>&1; then
    printf '%b' "${DIM}unknown${NC}"
    return
  fi
  if systemctl is-active --quiet "$unit" 2>/dev/null; then
    printf '%b' "${GREEN}● active${NC}"
  elif systemctl list-unit-files 2>/dev/null | grep -q "^${unit}"; then
    printf '%b' "${YELLOW}○ stopped${NC}"
  else
    printf '%b' "${DIM}– not installed${NC}"
  fi
}

CACHED_PUBIP=""
get_pubip() {
  if [[ -z "$CACHED_PUBIP" ]]; then
    CACHED_PUBIP="$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null || echo "unknown")"
  fi
  printf '%s' "$CACHED_PUBIP"
}

run_remote_or_local() {
  local local_bin="$1"
  local script_name="$2"
  shift 2
  if [[ -x "$local_bin" ]]; then
    $SUDO "$local_bin" "$@"
  else
    info "Fetching ${script_name} from GitHub..."
    local tmp_script
    tmp_script="$(mktemp)"
    if curl -fsSL "${RAW_BASE}/${script_name}" -o "$tmp_script"; then
      $SUDO bash "$tmp_script" "$@"
      rm -f "$tmp_script"
    else
      rm -f "$tmp_script"
      warn "Failed to fetch ${script_name} from GitHub."
      return 1
    fi
  fi
}

pause_enter() {
  echo
  read -rp "Press Enter to return to menu..." _ || true
}

# ---------- status header ----------------------------------------------------
print_status_box() {
  load_state
  local pubip user_count ufw_cf_count ufw_dns_count
  pubip="$(get_pubip)"
  user_count="0"
  if [[ -f "$XRAY_CONFIG" ]] && command -v jq >/dev/null 2>&1; then
    user_count="$($SUDO jq '[.inbounds[]? | select(.protocol == "vless") | .settings.clients[]?] | length' "$XRAY_CONFIG" 2>/dev/null || echo 0)"
  fi
  ufw_cf_count="0"; ufw_dns_count="0"
  if command -v ufw >/dev/null 2>&1; then
    ufw_cf_count="$($SUDO ufw status numbered 2>/dev/null | grep -c '# kingstealth-cf' || true)"
    ufw_dns_count="$($SUDO ufw status numbered 2>/dev/null | grep -c '# kingstealth-dns-tunnel' || true)"
  fi

  echo
  echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}${BOLD}║                kingstealth — Control Center                  ║${NC}"
  echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
  echo -e "  ${BOLD}Profile:${NC} ${PROFILE_NAME:-KingStealth}  ${DIM}|${NC}  ${BOLD}Preset:${NC} ${CARRIER_PRESET:-custom}  ${DIM}|${NC}  ${BOLD}EC2 IP:${NC} ${pubip}"
  if [[ -n "${CF_DOMAIN:-}" ]]; then
    echo -e "  ${BOLD}CF Domain:${NC} ${CF_DOMAIN}  ${DIM}|${NC}  ${BOLD}Edge IP:${NC} ${CF_EDGE_IP:-unset}  ${DIM}|${NC}  ${BOLD}Users:${NC} ${user_count}"
  fi
  if [[ -n "${DNS_TUNNEL_DOMAIN:-}" ]]; then
    echo -e "  ${BOLD}Slipstream:${NC} ${DNS_TUNNEL_DOMAIN} (UDP ${DNS_LISTEN_PORT:-53})"
  fi
  echo -e "${DIM}────────────────────────────────────────────────────────────────${NC}"
  printf "  Xray-core   : %-26b  Nginx (:443) : %b\n" "$(svc_badge xray.service)" "$(svc_badge nginx.service)"
  printf "  Hysteria2   : %-26b  Slipstream   : %b\n" "$(svc_badge kingstealth-hysteria2.service)" "$(svc_badge kingstealth-dns-tunnel.service)"
  printf "  CF WARP     : %-26b  Auto-DDNS    : %b\n" "$(svc_badge warp-svc.service)" "$(svc_badge kingstealth-ddns.timer)"
  printf "  UFW Rules   : CF=%s / UDP-53=%s\n" "$ufw_cf_count" "$ufw_dns_count"
  echo -e "${DIM}────────────────────────────────────────────────────────────────${NC}"
}

# ---------- 1. Show links & QR -----------------------------------------------
action_show_links() {
  load_state
  if [[ -z "${CF_DOMAIN:-}" ]]; then
    if [[ -r /etc/hysteria/hysteria2.env ]]; then
      run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh --link
    elif [[ -x /usr/local/bin/vless-dns-tunnel ]]; then
      /usr/local/bin/vless-dns-tunnel --status
    else
      warn "No Cloudflare VLESS+XHTTP or Green UDP-53 setup detected."
    fi
    return
  fi

  echo
  echo -e "${BOLD}Choose Edge IP for generated links:${NC}"
  echo "  1) Saved Edge IP (${CF_EDGE_IP:-104.18.6.105})"
  echo "  2) 🟠 Orange (104.18.6.105)"
  echo "  3) 🔴 Red / General CF (172.64.151.167)"
  echo "  4) CF Backup IP (104.16.125.32)"
  echo "  5) Custom Edge IP"
  read -rp "Select [1-5, default 1]: " ip_choice
  local use_ip="${CF_EDGE_IP:-104.18.6.105}"
  case "${ip_choice:-1}" in
    1) ;;
    2) use_ip="104.18.6.105" ;;
    3) use_ip="172.64.151.167" ;;
    4) use_ip="104.16.125.32" ;;
    5) read -rp "Enter custom Cloudflare Edge IP: " custom_ip; [[ -n "$custom_ip" ]] && use_ip="$custom_ip" ;;
  esac

  echo
  CF_EDGE_IP="$use_ip" run_remote_or_local /usr/local/bin/vless-del-user del-user.sh --links --qr
}

# ---------- 2. Add user ------------------------------------------------------
action_add_user() {
  echo
  read -rp "Enter label for new user (leave empty for default): " new_label
  if [[ -n "$new_label" ]]; then
    run_remote_or_local /usr/local/bin/vless-add-user add-user.sh "$new_label"
  else
    run_remote_or_local /usr/local/bin/vless-add-user add-user.sh
  fi
}

# ---------- 3. List / Delete users -------------------------------------------
action_manage_users() {
  echo
  run_remote_or_local /usr/local/bin/vless-del-user del-user.sh --list || return
  echo
  read -rp "Enter label or UUID to delete (or press Enter to cancel): " target
  if [[ -n "$target" ]]; then
    run_remote_or_local /usr/local/bin/vless-del-user del-user.sh "$target" || true
  fi
}

# ---------- 4. Switch Color / Edge IP ----------------------------------------
action_switch_carrier() {
  load_state
  echo
  echo -e "${BOLD}Switch default Color / Cloudflare Edge IP:${NC}"
  echo "  1) 🟠 Orange       — 104.18.6.105"
  echo "  2) 🔴 Red / CF     — 172.64.151.167"
  echo "  3) CF Backup       — 104.16.125.32"
  echo "  4) Custom Edge IP"
  read -rp "Select [1-4]: " c_choice
  case "${c_choice:-}" in
    1) CARRIER_PRESET="orange"; CF_EDGE_IP="104.18.6.105" ;;
    2) CARRIER_PRESET="red";    CF_EDGE_IP="172.64.151.167" ;;
    3) CF_EDGE_IP="104.16.125.32" ;;
    4)
      read -rp "Enter custom Cloudflare Edge IP: " custom_ip
      [[ -n "$custom_ip" ]] || { warn "Cancelled."; return; }
      CF_EDGE_IP="$custom_ip"
      ;;
    *) warn "Cancelled."; return ;;
  esac
  save_settings_env
  ok "Saved default Edge IP: ${CF_EDGE_IP} (preset: ${CARRIER_PRESET})."
  if [[ -n "${CF_DOMAIN:-}" ]]; then
    echo
    info "Updated links:"
    run_remote_or_local /usr/local/bin/vless-del-user del-user.sh --links || true
  fi
}

# ---------- 5. WARP menu -----------------------------------------------------
action_warp_menu() {
  load_state
  echo
  echo -e "${BOLD}Cloudflare WARP Egress (currently: ${ENABLE_WARP:-false})${NC}"
  echo "  1) Enable WARP  (hide EC2 IP behind Cloudflare WARP)"
  echo "  2) Disable WARP (revert to direct EC2 egress — fixes CAPTCHAs)"
  echo "  3) Restart WARP tunnel & verify warp=on"
  echo "  4) Check current WARP trace"
  echo "  0) Back"
  read -rp "Select [0-4]: " w_choice
  case "${w_choice:-0}" in
    1) run_remote_or_local /usr/local/bin/kingstealth-setup-noop setup.sh --warp --non-interactive ;;
    2) run_remote_or_local /usr/local/bin/kingstealth-setup-noop setup.sh --no-warp --non-interactive ;;
    3)
      info "Restarting warp-svc and xray..."
      $SUDO systemctl restart warp-svc || true
      sleep 1
      command -v warp-cli >/dev/null 2>&1 && $SUDO warp-cli --accept-tos connect || true
      $SUDO systemctl restart xray || true
      curl -s --max-time 5 --socks5-hostname "127.0.0.1:${WARP_PORT:-40000}" https://www.cloudflare.com/cdn-cgi/trace | grep -E 'ip=|warp=' || warn "WARP trace failed."
      ;;
    4)
      curl -s --max-time 5 --socks5-hostname "127.0.0.1:${WARP_PORT:-40000}" https://www.cloudflare.com/cdn-cgi/trace | grep -E 'ip=|warp=|loc=' || warn "WARP SOCKS5 (127.0.0.1:${WARP_PORT:-40000}) not reachable."
      ;;
    *) ;;
  esac
}

# ---------- 6. CF Firewall menu ----------------------------------------------
action_firewall_menu() {
  echo
  echo -e "${BOLD}Cloudflare Port-443 UFW Firewall:${NC}"
  echo "  1) Apply / Sync Cloudflare IPs to UFW (+ weekly timer)"
  echo "  2) Show firewall status"
  echo "  3) Reset / Remove Cloudflare UFW rules (keeps SSH & UFW)"
  echo "  0) Back"
  read -rp "Select [0-3]: " f_choice
  case "${f_choice:-0}" in
    1) run_remote_or_local /usr/local/bin/vless-cf-firewall cf-firewall.sh ;;
    2) run_remote_or_local /usr/local/bin/vless-cf-firewall cf-firewall.sh --status ;;
    3) run_remote_or_local /usr/local/bin/vless-cf-firewall cf-firewall.sh --reset ;;
    *) ;;
  esac
}

# ---------- 7. Green UDP-53 menu (Hysteria2 / Slipstream switcher) -----------
troubleshoot_udp53() {
  echo
  info "Processes currently bound on UDP port 53:"
  $SUDO ss -ulnp 2>/dev/null | grep ':53\b' || echo "  (none)"
  echo
  echo -e "  ${DIM}Note: 127.0.0.53:53 / 127.0.0.54:53 (systemd-resolved) is loopback-only and does NOT conflict.${NC}"
  echo
  echo "  1) Stop kingstealth-hysteria2 & kingstealth-dns-tunnel (cleanly free UDP 53)"
  echo "  2) Force-kill any stray hysteria / slipstream processes"
  echo "  0) Back"
  read -rp "Select [0-2]: " t_choice
  case "${t_choice:-0}" in
    1)
      $SUDO systemctl stop kingstealth-hysteria2 kingstealth-dns-tunnel 2>/dev/null || true
      ok "Stopped both UDP-53 services."
      $SUDO ss -ulnp 2>/dev/null | grep ':53\b' || echo "  UDP 53 is completely free."
      ;;
    2)
      $SUDO systemctl stop kingstealth-hysteria2 kingstealth-dns-tunnel 2>/dev/null || true
      $SUDO pkill -9 -f 'slipstream-serv' 2>/dev/null || true
      $SUDO pkill -9 -x 'hysteria' 2>/dev/null || true
      ok "Killed any stray hysteria/slipstream processes."
      $SUDO ss -ulnp 2>/dev/null | grep ':53\b' || echo "  UDP 53 is completely free."
      ;;
    *) ;;
  esac
}

action_slipstream_menu() {
  echo
  echo -e "${BOLD}🟢 Green UDP 53 (Hysteria2 / Slipstream Switcher):${NC}"
  echo "  1) Install / Switch to Hysteria2 (UDP 53 + Salamander — Fastest)"
  echo "  2) Switch Hysteria2 Mode (Plain QUIC --no-obfs vs Salamander --obfs)"
  echo "  3) Show Hysteria2 Link & QR Code"
  echo "  4) Install / Switch to Slipstream (QUIC-over-DNS UDP 53 — Auto-installs Xray if needed)"
  echo "  5) Show Slipstream Status & SlipNet Credentials"
  echo "  6) Rotate Hysteria2 or Slipstream Credentials"
  echo "  7) Troubleshoot & Free UDP Port 53"
  echo "  8) Remove Hysteria2 or Slipstream"
  echo "  0) Back"
  read -rp "Select [0-8]: " s_choice
  case "${s_choice:-0}" in
    1) run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh ;;
    2)
      echo "  a) Plain QUIC (--no-obfs)   b) Salamander obfuscation (--obfs)"
      read -rp "Choose [a/b]: " om
      [[ "${om,,}" == "a" ]] && run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh --no-obfs
      [[ "${om,,}" == "b" ]] && run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh --obfs
      ;;
    3) run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh --link ;;
    4) run_remote_or_local /usr/local/bin/vless-dns-tunnel dns-tunnel.sh ;;
    5) run_remote_or_local /usr/local/bin/vless-dns-tunnel dns-tunnel.sh --link ;;
    6)
      echo "  a) Rotate Hysteria2 creds   b) Rotate Slipstream creds"
      read -rp "Choose [a/b]: " rc
      [[ "${rc,,}" == "a" ]] && run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh --rotate-creds
      [[ "${rc,,}" == "b" ]] && run_remote_or_local /usr/local/bin/vless-dns-tunnel dns-tunnel.sh --rotate-creds
      ;;
    7) troubleshoot_udp53 ;;
    8)
      echo "  a) Remove Hysteria2   b) Remove Slipstream"
      read -rp "Choose [a/b]: " rm_c
      [[ "${rm_c,,}" == "a" ]] && run_remote_or_local /usr/local/bin/vless-hysteria2 hysteria2.sh --remove
      [[ "${rm_c,,}" == "b" ]] && run_remote_or_local /usr/local/bin/vless-dns-tunnel dns-tunnel.sh --remove
      ;;
    *) ;;
  esac
}

# ---------- 8. Cloudflare Auto-DDNS menu -------------------------------------
action_ddns_menu() {
  echo
  echo -e "${BOLD}Cloudflare Auto-DDNS (EC2 Stop/Start IP Persistence):${NC}"
  echo "  1) Configure / Enable Auto-DDNS (requires scoped CF DNS-Edit token)"
  echo "  2) Sync DNS Now"
  echo "  3) Show Auto-DDNS Status"
  echo "  4) Remove Auto-DDNS"
  echo "  0) Back"
  read -rp "Select [0-4]: " d_choice
  case "${d_choice:-0}" in
    1) run_remote_or_local /usr/local/bin/vless-cf-ddns cf-ddns.sh ;;
    2) run_remote_or_local /usr/local/bin/vless-cf-ddns cf-ddns.sh --sync ;;
    3) run_remote_or_local /usr/local/bin/vless-cf-ddns cf-ddns.sh --status ;;
    4) run_remote_or_local /usr/local/bin/vless-cf-ddns cf-ddns.sh --remove ;;
    *) ;;
  esac
}

# ---------- 9. Backup / Restore (.tar.gz) ------------------------------------
action_backup_restore() {
  echo
  echo -e "${BOLD}Config Backup & Restore (.tar.gz):${NC}"
  echo "  1) Create Backup (saves Xray, CF Certs, Nginx vhost, Slipstream to ~/)"
  echo "  2) Restore from Backup archive"
  echo "  0) Back"
  read -rp "Select [0-2]: " b_choice
  case "${b_choice:-0}" in
    1)
      local ts out_file paths=()
      ts="$(date +%Y%m%d-%H%M%S)"
      out_file="${REAL_HOME}/kingstealth-backup-${ts}.tar.gz"
      for p in /usr/local/etc/xray /etc/ssl/cloudflare /etc/slipstream /etc/hysteria /etc/nginx/sites-available/vless-xhttp.conf; do
        [[ -e "$p" ]] && paths+=("${p#/}")
      done
      if (( ${#paths[@]} == 0 )); then
        warn "Nothing to back up."
        return
      fi
      $SUDO tar -czf "$out_file" -C / "${paths[@]}"
      $SUDO chmod 600 "$out_file"
      if [[ "$REAL_USER" != "root" ]]; then
        $SUDO chown "${REAL_USER}:${REAL_USER}" "$out_file" 2>/dev/null || true
      fi
      ok "Backup saved to: ${out_file} (chmod 600)"
      info "Copy it off EC2 with: scp ubuntu@$(get_pubip):${out_file} ."
      ;;
    2)
      read -rp "Enter path to backup .tar.gz file: " in_file
      [[ -r "$in_file" ]] || { warn "Cannot read file: ${in_file}"; return; }
      info "Extracting backup to /..."
      $SUDO tar -xzf "$in_file" -C /
      if [[ -f /etc/nginx/sites-available/vless-xhttp.conf ]]; then
        $SUDO ln -sf /etc/nginx/sites-available/vless-xhttp.conf /etc/nginx/sites-enabled/vless-xhttp.conf
      fi
      if command -v xray >/dev/null 2>&1 && [[ -f "$XRAY_CONFIG" ]]; then
        $SUDO xray run -test -config "$XRAY_CONFIG" && $SUDO systemctl restart xray && ok "Xray validated & restarted."
      fi
      if command -v nginx >/dev/null 2>&1 && [[ -f /etc/nginx/sites-enabled/vless-xhttp.conf ]]; then
        $SUDO nginx -t && $SUDO systemctl restart nginx && ok "Nginx validated & restarted."
      fi
      if systemctl list-unit-files 2>/dev/null | grep -q '^kingstealth-dns-tunnel.service'; then
        $SUDO systemctl restart kingstealth-dns-tunnel || true
      fi
      if systemctl list-unit-files 2>/dev/null | grep -q '^kingstealth-hysteria2.service'; then
        $SUDO systemctl restart kingstealth-hysteria2 || true
      fi
      ok "Restore complete."
      ;;
    *) ;;
  esac
}

# ---------- 10. Health Check & Live Logs -------------------------------------
run_health_check() {
  load_state
  echo
  echo -e "${CYAN}${BOLD}=== kingstealth Health Check ===${NC}"
  printf "  Xray-core   : %b\n" "$(svc_badge xray.service)"
  printf "  Nginx       : %b\n" "$(svc_badge nginx.service)"
  printf "  Hysteria2   : %b\n" "$(svc_badge kingstealth-hysteria2.service)"
  printf "  Slipstream  : %b\n" "$(svc_badge kingstealth-dns-tunnel.service)"
  printf "  WARP        : %b\n" "$(svc_badge warp-svc.service)"
  printf "  Auto-DDNS   : %b\n" "$(svc_badge kingstealth-ddns.timer)"
  echo
  info "Listening sockets (443, 10000, 10808, 40000, 53):"
  $SUDO ss -tulnp 2>/dev/null | grep -E ':(443|10000|10808|40000|53)\b' || warn "No matching sockets found."

  if [[ -n "${CF_DOMAIN:-}" ]]; then
    echo
    info "Testing HTTP/2 + decoy 404 on https://${CF_DOMAIN} ..."
    curl -sS --max-time 8 -o /dev/null \
      -w "  HTTP Version: %{http_version}  |  HTTP Code: %{http_code}  (expected: 2 / 404)\n" \
      --http2 "https://${CF_DOMAIN}" || warn "HTTPS check failed."
  fi

  if [[ "${ENABLE_WARP:-false}" == "true" ]]; then
    echo
    info "Checking Cloudflare WARP SOCKS5 (127.0.0.1:${WARP_PORT:-40000})..."
    curl -s --max-time 5 --socks5-hostname "127.0.0.1:${WARP_PORT:-40000}" https://www.cloudflare.com/cdn-cgi/trace | grep -E 'ip=|warp=' | sed 's/^/  /' || warn "WARP check failed."
  fi

  echo
  info "TCP Congestion Control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
}

action_health_and_logs() {
  echo
  echo -e "${BOLD}Diagnostics & Live Logs:${NC}"
  echo "  1) Run One-Click Health Check"
  echo "  2) Live Logs: xray (Ctrl+C to stop)"
  echo "  3) Live Logs: nginx"
  echo "  4) Live Logs: kingstealth-hysteria2 (Hysteria2)"
  echo "  5) Live Logs: kingstealth-dns-tunnel (Slipstream)"
  echo "  6) Live Logs: warp-svc"
  echo "  0) Back"
  read -rp "Select [0-6]: " l_choice
  case "${l_choice:-0}" in
    1) run_health_check ;;
    2) (trap 'exit 0' INT; $SUDO journalctl -u xray -f -n 30) || true ;;
    3) (trap 'exit 0' INT; $SUDO journalctl -u nginx -f -n 30) || true ;;
    4) (trap 'exit 0' INT; $SUDO journalctl -u kingstealth-hysteria2 -f -n 30) || true ;;
    5) (trap 'exit 0' INT; $SUDO journalctl -u kingstealth-dns-tunnel -f -n 30) || true ;;
    6) (trap 'exit 0' INT; $SUDO journalctl -u warp-svc -f -n 30) || true ;;
    *) ;;
  esac
}

# ---------- 11. Server Control (Restart All / Nuke / Reboot) -----------------
restart_all_services() {
  info "Restarting all installed kingstealth services cleanly..."
  local restarted=0
  local unit
  for unit in warp-svc xray nginx kingstealth-hysteria2 kingstealth-dns-tunnel; do
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q "^${unit}.service"; then
      if systemctl is-enabled --quiet "${unit}.service" 2>/dev/null || systemctl is-active --quiet "${unit}.service" 2>/dev/null; then
        $SUDO systemctl restart "${unit}.service" 2>/dev/null \
          && ok "Restarted ${unit}.service" \
          || warn "Could not restart ${unit}.service (check logs)"
        if [[ "$unit" == "warp-svc" ]] && command -v warp-cli >/dev/null 2>&1; then
          $SUDO warp-cli --accept-tos connect >/dev/null 2>&1 || true
        fi
        restarted=$((restarted + 1))
      fi
    fi
  done
  if (( restarted == 0 )); then
    warn "No active kingstealth services found to restart."
  else
    ok "Done (${restarted} service(s) restarted cleanly)."
  fi
}

nuke_kingstealth() {
  local reinstall="${1:-false}"
  echo
  warn "NUKE will stop and remove ALL kingstealth services, configs, certs, binaries, and proxy UFW rules (SSH stays safe)."
  if [[ -t 0 ]]; then
    read -rp "Type 'NUKE' to confirm: " confirm || return
    [[ "$confirm" == "NUKE" ]] || { info "Cancelled."; return; }
  fi

  info "Stopping services & clearing any stray processes..."
  for unit in kingstealth-hysteria2 kingstealth-dns-tunnel kingstealth-ddns.timer kingstealth-ddns xray nginx warp-svc; do
    $SUDO systemctl stop "$unit" 2>/dev/null || true
  done
  $SUDO pkill -9 -f 'slipstream-serv' 2>/dev/null || true
  $SUDO pkill -9 -x 'hysteria' 2>/dev/null || true

  run_remote_or_local /usr/local/bin/kingstealth-uninstall-noop uninstall.sh --yes || true
  ok "EC2 kingstealth stack nuked cleanly (SSH untouched)."

  if [[ "$reinstall" == "true" ]]; then
    info "Launching fresh setup.sh..."
    local tmp_setup
    tmp_setup="$(mktemp)"
    curl -fsSL "${RAW_BASE}/setup.sh" -o "$tmp_setup" && bash "$tmp_setup"
    rm -f "$tmp_setup"
  fi
}

action_server_control() {
  echo
  echo -e "${BOLD}Server Control (EC2):${NC}"
  echo "  1) Restart All Installed Services (clean, zero errors)"
  echo "  2) Reboot EC2 Instance (sudo reboot)"
  echo "  3) Nuke kingstealth (wipe everything cleanly, keep SSH)"
  echo "  4) Nuke & Fresh Reinstall (wipe + launch setup.sh)"
  echo "  0) Back"
  read -rp "Select [0-4]: " sc_choice
  case "${sc_choice:-0}" in
    1) restart_all_services ;;
    2)
      read -rp "Reboot this EC2 instance now? [y/N]: " rb
      [[ "${rb,,}" =~ ^(y|yes)$ ]] && { info "Rebooting EC2..."; $SUDO reboot; }
      ;;
    3) nuke_kingstealth false; exit 0 ;;
    4) nuke_kingstealth true; exit 0 ;;
    *) ;;
  esac
}

# ---------- direct subcommand dispatch ---------------------------------------
if [[ $# -gt 0 ]]; then
  case "$1" in
    status)  print_status_box; exit 0 ;;
    health)  run_health_check; exit 0 ;;
    links)   run_remote_or_local /usr/local/bin/vless-del-user del-user.sh --links; exit 0 ;;
    restart) restart_all_services; exit 0 ;;
    nuke)    nuke_kingstealth false; exit 0 ;;
    reboot)
      read -rp "Reboot this EC2 instance now? [y/N]: " rb
      [[ "${rb,,}" =~ ^(y|yes)$ ]] && { info "Rebooting EC2..."; $SUDO reboot; }
      exit 0
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown command: $1 (use --help for usage)" ;;
  esac
fi

# ---------- main interactive loop --------------------------------------------
while true; do
  print_status_box
  echo -e "  ${BOLD}1)${NC} Show Links & QR Codes"
  echo -e "  ${BOLD}2)${NC} Add User"
  echo -e "  ${BOLD}3)${NC} List / Delete Users"
  echo -e "  ${BOLD}4)${NC} Switch Color / Cloudflare Edge IP (🟠 Orange / 🔴 Red)"
  echo -e "  ${BOLD}5)${NC} Cloudflare WARP (Enable / Disable / Restart)"
  echo -e "  ${BOLD}6)${NC} Cloudflare Port-443 Firewall (UFW)"
  echo -e "  ${BOLD}7)${NC} 🟢 Green UDP 53 (Hysteria2 / Slipstream)"
  echo -e "  ${BOLD}8)${NC} Cloudflare Auto-DDNS (EC2 Stop/Start)"
  echo -e "  ${BOLD}9)${NC} Backup / Restore Config (.tar.gz)"
  echo -e "  ${BOLD}10)${NC} Health Check & Live Logs"
  echo -e "  ${BOLD}11)${NC} Server Control (Restart All / Nuke & Reinstall / Reboot EC2)"
  echo -e "  ${BOLD}0)${NC} Uninstall kingstealth"
  echo -e "  ${DIM}q) Quit${NC}"
  echo
  read -rp "Choose an option: " choice || break
  case "$choice" in
    1)  action_show_links; pause_enter ;;
    2)  action_add_user; pause_enter ;;
    3)  action_manage_users; pause_enter ;;
    4)  action_switch_carrier; pause_enter ;;
    5)  action_warp_menu; pause_enter ;;
    6)  action_firewall_menu; pause_enter ;;
    7)  action_slipstream_menu; pause_enter ;;
    8)  action_ddns_menu; pause_enter ;;
    9)  action_backup_restore; pause_enter ;;
    10) action_health_and_logs; pause_enter ;;
    11) action_server_control; pause_enter ;;
    0)  run_remote_or_local /usr/local/bin/kingstealth-uninstall-noop uninstall.sh; exit 0 ;;
    q|Q) echo "Bye!"; exit 0 ;;
    *)  warn "Invalid option: $choice"; sleep 1 ;;
  esac
done
