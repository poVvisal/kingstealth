#!/usr/bin/env bash
# =============================================================================
#  hysteria2.sh (installed as /usr/local/bin/vless-hysteria2)
#  Deploys official Hysteria2 (apernet/hysteria) on UDP port 53 (with optional
#  Salamander obfuscation, 8 MB UDP buffers, private-IP ACL block, and optional
#  Cloudflare WARP egress) — prints ready-to-import hysteria2:// link & QR.
#
#  Usage:
#    vless-hysteria2 [--port 53] [--sni bing.com] [--no-obfs] [--name King-Green-SG]
#    vless-hysteria2 --status
#    vless-hysteria2 --link
#    vless-hysteria2 --remove
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

BIN_PATH="/usr/local/bin/vless-hysteria2"
HY2_BIN="/usr/local/bin/hysteria"
HY2_DIR="/etc/hysteria"
HY2_CONFIG="${HY2_DIR}/config.yaml"
HY2_ENV="${HY2_DIR}/hysteria2.env"
HY2_CERT="${HY2_DIR}/cert.pem"
HY2_KEY="${HY2_DIR}/key.pem"
SERVICE_NAME="kingstealth-hysteria2"
SERVICE_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
UFW_COMMENT="kingstealth-hysteria2"
XRAY_SETTINGS="/usr/local/etc/xray/settings.env"
RAW_URL="https://raw.githubusercontent.com/poVvisal/kingstealth/main/hysteria2.sh"
HY2_REPO="apernet/hysteria"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Deploy or manage a Hysteria2 server on UDP port 53 (Green — fastest direct UDP)
with Salamander obfuscation, 8 MB UDP socket buffers, and hysteria2:// QR output.

Modes:
  (default)                Install/update Hysteria2 server and print link + QR.
  --status                 Show service status, listen port, and hysteria2:// link.
  --link                   Print hysteria2:// URI (+ QR if TTY).
  --remove                 Stop/remove Hysteria2 service, config, binary, and UFW rule.

Options:
  --port <port>            UDP port for Hysteria2 (default: 53).
  --listen-host <ip>       Bind IP (default: primary non-loopback IPv4).
  --sni <domain>           TLS SNI / self-signed CN (default: www.bing.com).
  --name <label>           Profile remark for hysteria2:// link (default: King-Green-SG).
  --obfs                   Enable Salamander UDP obfuscation (default).
  --no-obfs                Disable Salamander obfuscation (plain HTTP/3 QUIC).
  --rotate-creds           Generate fresh random auth & Salamander passwords.
  --update-binary          Re-download the latest official hysteria binary.
  -h, --help               Show this help message.
EOF
}

validate_port() {
  local val="$1"
  local name="$2"
  [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 )) \
    || die "Invalid ${name}: '${val}' (must be 1-65535)."
}

MODE="apply"
CLI_PORT=""
CLI_LISTEN_HOST=""
CLI_SNI=""
CLI_NAME=""
CLI_OBFS=""
ROTATE_CREDS=false
UPDATE_BINARY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --status)
      MODE="status"
      shift
      ;;
    --link)
      MODE="link"
      shift
      ;;
    --remove|--uninstall)
      MODE="remove"
      shift
      ;;
    --port)
      [[ $# -ge 2 ]] || die "--port requires an argument."
      CLI_PORT="$2"
      shift 2
      ;;
    --port=*)
      CLI_PORT="${1#*=}"
      shift
      ;;
    --listen-host)
      [[ $# -ge 2 ]] || die "--listen-host requires an argument."
      CLI_LISTEN_HOST="$2"
      shift 2
      ;;
    --listen-host=*)
      CLI_LISTEN_HOST="${1#*=}"
      shift
      ;;
    --sni)
      [[ $# -ge 2 ]] || die "--sni requires an argument."
      CLI_SNI="$2"
      shift 2
      ;;
    --sni=*)
      CLI_SNI="${1#*=}"
      shift
      ;;
    --name)
      [[ $# -ge 2 ]] || die "--name requires an argument."
      CLI_NAME="$2"
      shift 2
      ;;
    --name=*)
      CLI_NAME="${1#*=}"
      shift
      ;;
    --obfs)
      CLI_OBFS="true"
      shift
      ;;
    --no-obfs)
      CLI_OBFS="false"
      shift
      ;;
    --rotate-creds)
      ROTATE_CREDS=true
      shift
      ;;
    --update-binary)
      UPDATE_BINARY=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (use --help for usage)"
      ;;
  esac
done

SUDO=""
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Preserve env overrides
OVERRIDE_PORT="${HY2_PORT:-}"
OVERRIDE_HOST="${HY2_LISTEN_HOST:-}"
OVERRIDE_SNI="${HY2_SNI:-}"
OVERRIDE_NAME="${HY2_NAME:-}"
OVERRIDE_OBFS="${HY2_OBFS:-}"

ENABLE_WARP="false"
WARP_PORT="40000"
PROFILE_NAME=""
if [[ -r "$XRAY_SETTINGS" ]]; then
  # shellcheck disable=SC1090
  source "$XRAY_SETTINGS"
fi
if [[ -r "$HY2_ENV" ]]; then
  # shellcheck disable=SC1090
  source "$HY2_ENV"
fi

[[ -n "$OVERRIDE_PORT" ]] && HY2_PORT="$OVERRIDE_PORT"
[[ -n "$OVERRIDE_HOST" ]] && HY2_LISTEN_HOST="$OVERRIDE_HOST"
[[ -n "$OVERRIDE_SNI" ]]  && HY2_SNI="$OVERRIDE_SNI"
[[ -n "$OVERRIDE_NAME" ]] && HY2_NAME="$OVERRIDE_NAME"
[[ -n "$OVERRIDE_OBFS" ]] && HY2_OBFS="$OVERRIDE_OBFS"

[[ -n "$CLI_PORT" ]]        && HY2_PORT="$CLI_PORT"
[[ -n "$CLI_LISTEN_HOST" ]] && HY2_LISTEN_HOST="$CLI_LISTEN_HOST"
[[ -n "$CLI_SNI" ]]         && HY2_SNI="$CLI_SNI"
[[ -n "$CLI_NAME" ]]        && HY2_NAME="$CLI_NAME"
[[ -n "$CLI_OBFS" ]]        && HY2_OBFS="$CLI_OBFS"

# ---------- helpers ----------------------------------------------------------
detect_primary_ipv4() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
  fi
  if [[ -z "$ip" ]] && command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
  fi
  printf '%s' "$ip"
}

get_public_ipv4() {
  curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "YOUR_EC2_PUBLIC_IP"
}

uri_encode() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -sRr @uri
  else
    printf '%s' "$1"
  fi
}

build_hy2_uri() {
  local pubip="$1"
  local enc_name
  enc_name="$(uri_encode "${HY2_NAME:-King-Green-SG}")"
  local query="sni=${HY2_SNI:-www.bing.com}&insecure=1"
  if [[ "${HY2_OBFS:-true}" == "true" && -n "${HY2_OBFS_PASS:-}" ]]; then
    query+="&obfs=salamander&obfs-password=${HY2_OBFS_PASS}"
  fi
  printf 'hysteria2://%s@%s:%s/?%s#%s' "${HY2_PASS:-}" "$pubip" "${HY2_PORT:-53}" "$query" "$enc_name"
}

remove_ufw_rules() {
  command -v ufw >/dev/null 2>&1 || return 0
  local rule_nums
  rule_nums="$($SUDO ufw status numbered 2>/dev/null | awk -v tag="# ${UFW_COMMENT}" '
    index($0, tag) > 0 && /^\[[[:space:]]*[0-9]+\]/ {
      n = $0
      sub(/^\[[[:space:]]*/, "", n)
      sub(/\].*$/, "", n)
      print n
    }' | sort -nr || true)"
  local count=0 num
  for num in $rule_nums; do
    $SUDO ufw --force delete "$num" >/dev/null || true
    count=$((count + 1))
  done
  if (( count > 0 )); then
    $SUDO ufw status 2>/dev/null | grep -q '^Status: active' && $SUDO ufw reload >/dev/null || true
    ok "Removed ${count} UFW rule(s) (${UFW_COMMENT})."
  fi
}

install_self_helper() {
  local script_path="${BASH_SOURCE[0]:-}"
  if [[ -n "$script_path" && -f "$script_path" ]]; then
    if [[ "$(readlink -f "$script_path" 2>/dev/null || echo "$script_path")" != "$BIN_PATH" ]]; then
      $SUDO install -m 755 "$script_path" "$BIN_PATH"
      ok "Installed helper: $BIN_PATH"
    fi
  elif [[ ! -x "$BIN_PATH" ]] && command -v curl >/dev/null 2>&1; then
    local tmp_bin="${TMP_DIR}/hysteria2.sh"
    if curl -fsSL "$RAW_URL" -o "$tmp_bin"; then
      $SUDO install -m 755 "$tmp_bin" "$BIN_PATH"
      ok "Installed helper: $BIN_PATH"
    else
      warn "Could not fetch hysteria2.sh from GitHub (skipping ${BIN_PATH})."
    fi
  fi
}

install_hysteria_binary() {
  if [[ -x "$HY2_BIN" && "$UPDATE_BINARY" != true ]]; then
    ok "hysteria binary already installed at ${HY2_BIN} (pass --update-binary to refresh)."
    return 0
  fi

  local arch asset_name
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)  asset_name="hysteria-linux-amd64" ;;
    aarch64|arm64) asset_name="hysteria-linux-arm64" ;;
    *) die "Unsupported CPU architecture for Hysteria2: ${arch}" ;;
  esac

  info "Downloading latest official ${asset_name} from ${HY2_REPO}..."
  local dl_url="https://github.com/${HY2_REPO}/releases/latest/download/${asset_name}"
  local tmp_hy2="${TMP_DIR}/hysteria"
  curl -fsSL --max-time 60 "$dl_url" -o "$tmp_hy2" \
    || die "Failed to download ${dl_url}."
  $SUDO install -m 755 "$tmp_hy2" "$HY2_BIN"
  ok "Installed Hysteria2: $($HY2_BIN version 2>/dev/null | head -n1 || echo "$HY2_BIN")"
}

# ---------- --link -----------------------------------------------------------
if [[ "$MODE" == "link" ]]; then
  [[ -r "$HY2_ENV" ]] || die "Hysteria2 is not configured yet. Run 'vless-hysteria2' first."
  PUBIP="$(get_public_ipv4)"
  URI="$(build_hy2_uri "$PUBIP")"
  echo "$URI"
  if [[ -t 1 ]] && command -v qrencode >/dev/null 2>&1; then
    echo
    qrencode -t ANSIUTF8 "$URI"
  fi
  exit 0
fi

# ---------- --status ---------------------------------------------------------
if [[ "$MODE" == "status" ]]; then
  echo "=============================================================="
  echo -e "${CYAN} Hysteria2 (UDP ${HY2_PORT:-53}) Status${NC}"
  echo "=============================================================="
  if [[ -x "$HY2_BIN" ]]; then
    echo " Binary          : ${HY2_BIN} ($($HY2_BIN version 2>/dev/null | awk '/Version:/ {print $2; exit}' || echo 'installed'))"
  else
    echo " Binary          : not installed"
  fi
  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE_NAME}.service"; then
    SVC_STATE="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo 'inactive')"
    echo " Service         : ${SVC_STATE} (${SERVICE_NAME}.service)"
  else
    echo " Service         : not installed"
  fi
  echo " Listen address  : ${HY2_LISTEN_HOST:-unknown}:${HY2_PORT:-53}/udp"
  echo " TLS SNI         : ${HY2_SNI:-www.bing.com}"
  echo " Salamander obfs : ${HY2_OBFS:-true}"
  if [[ -r "$HY2_ENV" ]]; then
    PUBIP="$(get_public_ipv4)"
    echo
    echo " Import URL:"
    echo -e " ${YELLOW}$(build_hy2_uri "$PUBIP")${NC}"
  fi
  echo "=============================================================="
  exit 0
fi

# ---------- --remove ---------------------------------------------------------
if [[ "$MODE" == "remove" ]]; then
  info "Removing Hysteria2..."
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && $SUDO systemctl stop "$SERVICE_NAME" || true
    systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && $SUDO systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
  fi
  if [[ -f "$SERVICE_UNIT" ]]; then
    $SUDO rm -f "$SERVICE_UNIT"
    if command -v systemctl >/dev/null 2>&1; then
      $SUDO systemctl daemon-reload || true
      $SUDO systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
    fi
    ok "Removed ${SERVICE_NAME}.service."
  fi
  remove_ufw_rules
  $SUDO rm -rf "$HY2_DIR" "$HY2_BIN"
  if [[ -e "$BIN_PATH" || -L "$BIN_PATH" ]]; then
    $SUDO rm -f "$BIN_PATH"
  fi
  ok "Hysteria2 removed."
  exit 0
fi

# ---------- apply (install / update) -----------------------------------------
for cmd in curl openssl systemctl; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '${cmd}' not found."
done

HY2_PORT="${HY2_PORT:-53}"
HY2_SNI="${HY2_SNI:-www.bing.com}"
HY2_OBFS="${HY2_OBFS:-true}"
HY2_NAME="${HY2_NAME:-${PROFILE_NAME:-King-Green-SG}}"
validate_port "$HY2_PORT" "HY2_PORT"

if [[ -z "${HY2_LISTEN_HOST:-}" ]]; then
  HY2_LISTEN_HOST="$(detect_primary_ipv4)"
fi
[[ -n "${HY2_LISTEN_HOST:-}" ]] \
  || die "Could not detect primary IPv4 address. Pass --listen-host <IP>."

# Auto-stop Slipstream if it is currently occupying the same UDP port
if systemctl is-active --quiet kingstealth-dns-tunnel 2>/dev/null; then
  if command -v ss >/dev/null 2>&1 && $SUDO ss -H -ulnp 2>/dev/null | grep -q ":${HY2_PORT} .*slipstream-serv"; then
    info "Stopping Slipstream (kingstealth-dns-tunnel) to free UDP port ${HY2_PORT} for Hysteria2..."
    $SUDO systemctl stop kingstealth-dns-tunnel || true
    $SUDO systemctl disable kingstealth-dns-tunnel >/dev/null 2>&1 || true
    ok "Slipstream stopped cleanly."
  fi
fi

# Check for any other UDP port conflict on the exact bind IP (use $SUDO so process names are visible)
if command -v ss >/dev/null 2>&1; then
  CONFLICT="$($SUDO ss -H -ulnp 2>/dev/null | awk -v host="$HY2_LISTEN_HOST" -v port="$HY2_PORT" '
    $4 == host ":" port || $4 == "0.0.0.0:" port || $4 == "*:" port || $4 == "[::]:" port {
      if ($0 !~ /hysteria/) print $0
    }' || true)"
  if [[ -n "$CONFLICT" ]]; then
    warn "Another process appears to be bound on UDP port ${HY2_PORT}:"
    printf '%s\n' "$CONFLICT"
    die "Free UDP port ${HY2_PORT} (or use 'kingstealth' -> 7 -> Troubleshoot UDP 53) or pass --port / --listen-host."
  fi
fi

# 1. Install official Hysteria2 binary
install_hysteria_binary

# 2. Tune UDP socket buffers (8 MB) for high-speed QUIC throughput
info "Tuning kernel UDP socket buffers (8 MB)..."
$SUDO tee /etc/sysctl.d/99-kingstealth-udp.conf >/dev/null <<'EOF'
net.core.rmem_max=8388608
net.core.wmem_max=8388608
EOF
$SUDO sysctl --system >/dev/null 2>&1 || warn "Could not reload sysctl UDP buffer settings."
ok "UDP socket buffers set to 8 MB."

# 3. Generate/reuse ECDSA P-256 self-signed cert & credentials
$SUDO install -d -m 750 "$HY2_DIR"
if [[ -s "$HY2_CERT" && -s "$HY2_KEY" ]]; then
  ok "Reusing existing Hysteria2 TLS certificate in ${HY2_DIR}."
else
  info "Generating ECDSA P-256 self-signed certificate (CN=${HY2_SNI})..."
  TMP_CERT="${TMP_DIR}/cert.pem"
  TMP_KEY="${TMP_DIR}/key.pem"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -nodes -days 3650 -subj "/CN=${HY2_SNI}" \
    -keyout "$TMP_KEY" -out "$TMP_CERT" >/dev/null 2>&1 \
    || die "Failed to generate Hysteria2 TLS certificate."
  $SUDO install -m 644 "$TMP_CERT" "$HY2_CERT"
  $SUDO install -m 600 "$TMP_KEY" "$HY2_KEY"
  ok "Generated Hysteria2 TLS certificate."
fi

if [[ "$ROTATE_CREDS" == true || -z "${HY2_PASS:-}" ]]; then
  HY2_PASS="$(openssl rand -hex 16)"
fi
if [[ "$ROTATE_CREDS" == true || -z "${HY2_OBFS_PASS:-}" ]]; then
  HY2_OBFS_PASS="$(openssl rand -hex 12)"
fi

# 4. Write Hysteria2 server config
info "Writing Hysteria2 config to ${HY2_CONFIG}..."
TMP_CFG="${TMP_DIR}/config.yaml"
{
  echo "listen: ${HY2_LISTEN_HOST}:${HY2_PORT}"
  echo ""
  echo "tls:"
  echo "  cert: ${HY2_CERT}"
  echo "  key: ${HY2_KEY}"
  echo ""
  echo "auth:"
  echo "  type: password"
  echo "  password: ${HY2_PASS}"
  if [[ "$HY2_OBFS" == "true" ]]; then
    echo ""
    echo "obfs:"
    echo "  type: salamander"
    echo "  salamander:"
    echo "    password: ${HY2_OBFS_PASS}"
  fi
  echo ""
  echo "masquerade:"
  echo "  type: proxy"
  echo "  proxy:"
  echo "    url: https://${HY2_SNI}/"
  echo "    rewriteHost: true"
  if [[ "${ENABLE_WARP:-false}" == "true" ]]; then
    echo ""
    echo "outbounds:"
    echo "  - name: warp"
    echo "    type: socks5"
    echo "    socks5:"
    echo "      addr: 127.0.0.1:${WARP_PORT:-40000}"
  fi
  echo ""
  echo "acl:"
  echo "  inline:"
  echo "    - reject(127.0.0.0/8)"
  echo "    - reject(10.0.0.0/8)"
  echo "    - reject(172.16.0.0/12)"
  echo "    - reject(192.168.0.0/16)"
  echo "    - reject(169.254.0.0/16)"
  echo "    - reject(::1/128)"
  echo "    - reject(fc00::/7)"
} > "$TMP_CFG"
$SUDO install -m 600 "$TMP_CFG" "$HY2_CONFIG"

# 5. Save env state
TMP_ENV="${TMP_DIR}/hysteria2.env"
{
  printf 'HY2_PORT=%q\n' "$HY2_PORT"
  printf 'HY2_LISTEN_HOST=%q\n' "$HY2_LISTEN_HOST"
  printf 'HY2_SNI=%q\n' "$HY2_SNI"
  printf 'HY2_NAME=%q\n' "$HY2_NAME"
  printf 'HY2_OBFS=%q\n' "$HY2_OBFS"
  printf 'HY2_PASS=%q\n' "$HY2_PASS"
  printf 'HY2_OBFS_PASS=%q\n' "$HY2_OBFS_PASS"
} > "$TMP_ENV"
$SUDO install -m 600 "$TMP_ENV" "$HY2_ENV"

# 6. Install & start systemd unit
info "Configuring ${SERVICE_NAME}.service..."
$SUDO tee "$SERVICE_UNIT" >/dev/null <<EOF
[Unit]
Description=Hysteria2 QUIC Proxy Server (kingstealth)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${HY2_BIN} server -c ${HY2_CONFIG}
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

$SUDO systemctl daemon-reload
$SUDO systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
$SUDO systemctl restart "$SERVICE_NAME"
sleep 1

if ! systemctl is-active --quiet "$SERVICE_NAME"; then
  $SUDO journalctl -u "$SERVICE_NAME" -n 40 --no-pager || true
  die "${SERVICE_NAME}.service failed to start."
fi
ok "Hysteria2 listening on ${HY2_LISTEN_HOST}:${HY2_PORT}/udp (obfs=${HY2_OBFS})."

# 7. Allow UDP port in UFW if UFW is active
if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q '^Status: active'; then
  remove_ufw_rules
  $SUDO ufw allow "${HY2_PORT}/udp" comment "$UFW_COMMENT" >/dev/null
  $SUDO ufw reload >/dev/null
  ok "UFW rule added: allow ${HY2_PORT}/udp (${UFW_COMMENT})."
fi

# 8. Install self helper
install_self_helper

# 9. Summary & QR
PUBIP="$(get_public_ipv4)"
HY2_URI="$(build_hy2_uri "$PUBIP")"

echo
echo "=============================================================="
echo -e "${GREEN} Hysteria2 (UDP ${HY2_PORT}) — Setup Complete${NC}"
echo "=============================================================="
echo " Server Public IP : ${PUBIP}"
echo " Listen Address   : ${HY2_LISTEN_HOST}:${HY2_PORT}/udp"
echo " TLS SNI          : ${HY2_SNI} (self-signed, insecure=1)"
echo " Salamander Obfs  : ${HY2_OBFS}"
if [[ "${ENABLE_WARP:-false}" == "true" ]]; then
  echo " Outbound Egress  : Cloudflare WARP (127.0.0.1:${WARP_PORT:-40000})"
else
  echo " Outbound Egress  : Direct EC2 (${PUBIP})"
fi
echo
echo " Import URL (v2rayNG / NekoBox / Streisand / Hiddify):"
echo -e " ${YELLOW}${HY2_URI}${NC}"
echo
if command -v qrencode >/dev/null 2>&1; then
  echo " QR Code:"
  qrencode -t ANSIUTF8 "$HY2_URI"
  echo
fi
echo " AWS Security Group: Allow Inbound UDP ${HY2_PORT} (0.0.0.0/0)."
echo " Manage: vless-hysteria2 --status | vless-hysteria2 --link | vless-hysteria2 --remove"
echo "=============================================================="
