#!/usr/bin/env bash
# =============================================================================
#  dns-tunnel.sh (installed as /usr/local/bin/vless-dns-tunnel)
#  Deploys a Slipstream (QUIC-over-DNS, UDP 53) tunnel side-by-side with
#  kingstealth, forwarding into a local-only authenticated Xray SOCKS5 inbound
#  so it inherits Xray's geoip:private block and optional --warp egress.
#
#  Usage:
#    vless-dns-tunnel [--domain t.example.com] [--port 53] [--socks-port 10808]
#    vless-dns-tunnel --status
#    vless-dns-tunnel --remove
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

BIN_PATH="/usr/local/bin/vless-dns-tunnel"
SLIPSTREAM_BIN="/usr/local/bin/slipstream-server"
SLIPSTREAM_DIR="/etc/slipstream"
SLIPSTREAM_ENV="${SLIPSTREAM_DIR}/dns-tunnel.env"
SLIPSTREAM_CERT="${SLIPSTREAM_DIR}/cert.pem"
SLIPSTREAM_KEY="${SLIPSTREAM_DIR}/key.pem"
SLIPSTREAM_SEED="${SLIPSTREAM_DIR}/reset-seed"
SERVICE_NAME="kingstealth-dns-tunnel"
SERVICE_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
UFW_COMMENT="kingstealth-dns-tunnel"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_SETTINGS="/usr/local/etc/xray/settings.env"
XRAY_SOCKS_TAG="dns-tunnel-socks"
RAW_URL="https://raw.githubusercontent.com/poVvisal/kingstealth/main/dns-tunnel.sh"
SLIPSTREAM_REPO="Mygod/slipstream-rust"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Deploy or manage a Slipstream (QUIC-over-DNS) tunnel on UDP port 53 alongside
kingstealth, forwarding traffic into a local authenticated Xray SOCKS5 inbound.

Modes:
  (default)                Install/update Slipstream + Xray SOCKS5 inbound.
  --status                 Show Slipstream service, Xray inbound, and client info.
  --link                   Print Slipstream URI, QR code, and SlipNet fields.
  --remove                 Stop/remove Slipstream, Xray SOCKS5 inbound, and UFW rule.

Options:
  --domain <fqdn>          DNS tunnel subdomain (e.g., t.kingczin.me).
  --port <port>            UDP port for slipstream-server (default: 53).
  --listen-host <ip>       Bind IP for slipstream-server (default: primary non-loopback IPv4).
  --socks-port <port>      Local Xray SOCKS5 port (default: 10808).
  --socks-user <user>      Override local SOCKS5 username.
  --socks-pass <pass>      Override local SOCKS5 password.
  --rotate-creds           Generate fresh random SOCKS5 username & password.
  --update-binary          Re-download the latest slipstream-server release binary.
  -h, --help               Show this help message.

Environment overrides:
  DNS_TUNNEL_DOMAIN        Same as --domain.
  DNS_LISTEN_PORT          Same as --port.
  DNS_LISTEN_HOST          Same as --listen-host.
  SOCKS_PORT               Same as --socks-port.
  SOCKS_USER / SOCKS_PASS  Same as --socks-user / --socks-pass.
  SLIPSTREAM_BIN_URL       Direct URL to a slipstream-server binary or .tar.gz archive.
EOF
}

validate_port() {
  local val="$1"
  local name="$2"
  [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 )) \
    || die "Invalid ${name}: '${val}' (must be 1-65535)."
}

validate_domain() {
  local d="$1"
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]] \
    || die "Invalid DNS tunnel domain: '${d}' (expected FQDN like t.kingczin.me)."
}

MODE="apply"
CLI_DOMAIN=""
CLI_PORT=""
CLI_LISTEN_HOST=""
CLI_SOCKS_PORT=""
CLI_SOCKS_USER=""
CLI_SOCKS_PASS=""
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
    --domain)
      [[ $# -ge 2 ]] || die "--domain requires an argument."
      CLI_DOMAIN="$2"
      shift 2
      ;;
    --domain=*)
      CLI_DOMAIN="${1#*=}"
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
    --socks-port)
      [[ $# -ge 2 ]] || die "--socks-port requires an argument."
      CLI_SOCKS_PORT="$2"
      shift 2
      ;;
    --socks-port=*)
      CLI_SOCKS_PORT="${1#*=}"
      shift
      ;;
    --socks-user)
      [[ $# -ge 2 ]] || die "--socks-user requires an argument."
      CLI_SOCKS_USER="$2"
      shift 2
      ;;
    --socks-user=*)
      CLI_SOCKS_USER="${1#*=}"
      shift
      ;;
    --socks-pass)
      [[ $# -ge 2 ]] || die "--socks-pass requires an argument."
      CLI_SOCKS_PASS="$2"
      shift 2
      ;;
    --socks-pass=*)
      CLI_SOCKS_PASS="${1#*=}"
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

# Preserve explicit env overrides before loading saved settings
OVERRIDE_DOMAIN="${DNS_TUNNEL_DOMAIN:-}"
OVERRIDE_PORT="${DNS_LISTEN_PORT:-}"
OVERRIDE_LISTEN_HOST="${DNS_LISTEN_HOST:-}"
OVERRIDE_SOCKS_PORT="${SOCKS_PORT:-}"
OVERRIDE_SOCKS_USER="${SOCKS_USER:-}"
OVERRIDE_SOCKS_PASS="${SOCKS_PASS:-}"

if [[ -r "$XRAY_SETTINGS" ]]; then
  # shellcheck disable=SC1090
  source "$XRAY_SETTINGS"
fi
if [[ -r "$SLIPSTREAM_ENV" ]]; then
  # shellcheck disable=SC1090
  source "$SLIPSTREAM_ENV"
fi

[[ -n "$OVERRIDE_DOMAIN" ]]      && DNS_TUNNEL_DOMAIN="$OVERRIDE_DOMAIN"
[[ -n "$OVERRIDE_PORT" ]]        && DNS_LISTEN_PORT="$OVERRIDE_PORT"
[[ -n "$OVERRIDE_LISTEN_HOST" ]] && DNS_LISTEN_HOST="$OVERRIDE_LISTEN_HOST"
[[ -n "$OVERRIDE_SOCKS_PORT" ]]  && SOCKS_PORT="$OVERRIDE_SOCKS_PORT"
[[ -n "$OVERRIDE_SOCKS_USER" ]]  && SOCKS_USER="$OVERRIDE_SOCKS_USER"
[[ -n "$OVERRIDE_SOCKS_PASS" ]]  && SOCKS_PASS="$OVERRIDE_SOCKS_PASS"

[[ -n "$CLI_DOMAIN" ]]      && DNS_TUNNEL_DOMAIN="$CLI_DOMAIN"
[[ -n "$CLI_PORT" ]]        && DNS_LISTEN_PORT="$CLI_PORT"
[[ -n "$CLI_LISTEN_HOST" ]] && DNS_LISTEN_HOST="$CLI_LISTEN_HOST"
[[ -n "$CLI_SOCKS_PORT" ]]  && SOCKS_PORT="$CLI_SOCKS_PORT"
[[ -n "$CLI_SOCKS_USER" ]]  && SOCKS_USER="$CLI_SOCKS_USER"
[[ -n "$CLI_SOCKS_PASS" ]]  && SOCKS_PASS="$CLI_SOCKS_PASS"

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

  local count=0
  local num
  for num in $rule_nums; do
    $SUDO ufw --force delete "$num" >/dev/null || true
    count=$((count + 1))
  done
  if (( count > 0 )); then
    if $SUDO ufw status 2>/dev/null | grep -q '^Status: active'; then
      $SUDO ufw reload >/dev/null || true
    fi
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
    local tmp_bin="${TMP_DIR}/dns-tunnel.sh"
    if curl -fsSL "$RAW_URL" -o "$tmp_bin"; then
      $SUDO install -m 755 "$tmp_bin" "$BIN_PATH"
      ok "Installed helper: $BIN_PATH"
    else
      warn "Could not fetch dns-tunnel.sh from GitHub (skipping ${BIN_PATH})."
    fi
  fi
}

install_slipstream_binary() {
  if [[ -x "$SLIPSTREAM_BIN" && "$UPDATE_BINARY" != true ]]; then
    ok "slipstream-server already installed at ${SLIPSTREAM_BIN} (pass --update-binary to refresh)."
    return 0
  fi

  local arch arch_regex
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)  arch_regex='(x86_64|amd64)' ;;
    aarch64|arm64) arch_regex='(arm64|aarch64)' ;;
    *) die "Unsupported CPU architecture for prebuilt slipstream-server: ${arch}" ;;
  esac

  local dl_url="${SLIPSTREAM_BIN_URL:-}"
  local sha_url=""
  local release_tag="custom"

  if [[ -z "$dl_url" ]]; then
    info "Checking latest ${SLIPSTREAM_REPO} release for Linux (${arch})..."
    local rel_json="${TMP_DIR}/release.json"
    if ! curl -fsSL --max-time 20 -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${SLIPSTREAM_REPO}/releases/latest" -o "$rel_json" 2>/dev/null; then
      local rel_list="${TMP_DIR}/releases.json"
      curl -fsSL --max-time 20 -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${SLIPSTREAM_REPO}/releases?per_page=10" -o "$rel_list" \
        || die "Failed to query GitHub Releases for ${SLIPSTREAM_REPO}. Set SLIPSTREAM_BIN_URL manually if GitHub API is rate-limited."
      jq '.[0] // empty' "$rel_list" > "$rel_json"
    fi

    release_tag="$(jq -r '.tag_name // "unknown"' "$rel_json")"
    dl_url="$(jq -r --arg re "$arch_regex" '
      (.assets // [])
      | map(select((.name | test("linux"; "i")) and (.name | test($re; "i")) and (.name | test("\\.(sha256|asc|sig)$"; "i") | not)))
      | (map(select(.name | test("server"; "i"))) + map(select(.name | test("server"; "i") | not)))
      | .[0].browser_download_url // empty
    ' "$rel_json")"

    [[ -n "$dl_url" ]] \
      || die "Could not find a Linux ${arch} asset in ${SLIPSTREAM_REPO} (${release_tag}). Set SLIPSTREAM_BIN_URL to a direct archive/binary URL."

    local asset_name
    asset_name="$(basename "$dl_url")"
    sha_url="$(jq -r --arg name "${asset_name}.sha256" '
      (.assets // [])[] | select(.name == $name) | .browser_download_url // empty
    ' "$rel_json" | head -n1)"
  fi

  local dl_file="${TMP_DIR}/$(basename "$dl_url")"
  info "Downloading slipstream-server (${release_tag})..."
  curl -fsSL --max-time 60 "$dl_url" -o "$dl_file" \
    || die "Failed to download ${dl_url}."

  if [[ -n "$sha_url" ]] && command -v sha256sum >/dev/null 2>&1; then
    local sha_file="${TMP_DIR}/asset.sha256"
    if curl -fsSL --max-time 20 "$sha_url" -o "$sha_file"; then
      local expected_sha actual_sha
      expected_sha="$(awk '{ print tolower($1); exit }' "$sha_file")"
      actual_sha="$(sha256sum "$dl_file" | awk '{ print tolower($1) }')"
      if [[ -n "$expected_sha" && "$expected_sha" != "$actual_sha" ]]; then
        die "SHA-256 mismatch for $(basename "$dl_file") (expected ${expected_sha}, got ${actual_sha})."
      fi
      ok "SHA-256 checksum verified."
    fi
  fi

  local extracted_bin=""
  if [[ "$dl_file" == *.tar.gz || "$dl_file" == *.tgz ]]; then
    local extract_dir="${TMP_DIR}/extract"
    mkdir -p "$extract_dir"
    tar -xzf "$dl_file" -C "$extract_dir" || die "Failed to extract $(basename "$dl_file")."
    extracted_bin="$(find "$extract_dir" -type f -name 'slipstream-server' | head -n1 || true)"
    [[ -n "$extracted_bin" ]] || die "Archive did not contain a 'slipstream-server' binary."
  else
    extracted_bin="$dl_file"
  fi

  $SUDO install -m 755 "$extracted_bin" "$SLIPSTREAM_BIN"
  ok "Installed slipstream-server (${release_tag}) to ${SLIPSTREAM_BIN}."
}

build_slipstream_uri() {
  local pubip="$1"
  local enc_name enc_user enc_pass
  if command -v jq >/dev/null 2>&1; then
    enc_name="$(printf '%s' "${PROFILE_NAME:-King-Green-SG}" | jq -sRr @uri)"
    enc_user="$(printf '%s' "${SOCKS_USER:-}" | jq -sRr @uri)"
    enc_pass="$(printf '%s' "${SOCKS_PASS:-}" | jq -sRr @uri)"
  else
    enc_name="${PROFILE_NAME:-King-Green-SG}"
    enc_user="${SOCKS_USER:-}"
    enc_pass="${SOCKS_PASS:-}"
  fi
  printf 'slipstream://%s:%s@%s:%s/?domain=%s&resolver=8.8.8.8:53#%s' \
    "$enc_user" "$enc_pass" "$pubip" "${DNS_LISTEN_PORT:-53}" "${DNS_TUNNEL_DOMAIN:-}" "$enc_name"
}

# ---------- --link -----------------------------------------------------------
if [[ "$MODE" == "link" ]]; then
  [[ -r "$SLIPSTREAM_ENV" ]] || die "Slipstream is not configured yet. Run 'vless-dns-tunnel' first."
  PUBIP="$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "YOUR_EC2_PUBLIC_IP")"
  SLIP_URI="$(build_slipstream_uri "$PUBIP")"
  echo "=============================================================="
  echo -e "${CYAN} Slipstream Client Link & Details${NC}"
  echo "=============================================================="
  echo " Profile Name     : ${PROFILE_NAME:-King-Green-SG}"
  echo " Domain           : ${DNS_TUNNEL_DOMAIN}"
  echo " Direct (Fastest) : ${PUBIP}:${DNS_LISTEN_PORT:-53}"
  echo " Recursive (Alt)  : 8.8.8.8:53  /  1.1.1.1:53"
  echo " SOCKS5 User/Pass : ${SOCKS_USER}  /  ${SOCKS_PASS}"
  echo
  echo " Slipstream URI:"
  echo -e " ${YELLOW}${SLIP_URI}${NC}"
  echo
  if command -v qrencode >/dev/null 2>&1; then
    echo " QR Code:"
    qrencode -t ANSIUTF8 "$SLIP_URI"
    echo
  fi
  echo "=============================================================="
  exit 0
fi

# ---------- --status ---------------------------------------------------------
if [[ "$MODE" == "status" ]]; then
  echo "=============================================================="
  echo -e "${CYAN} Slipstream DNS Tunnel Status${NC}"
  echo "=============================================================="
  if [[ -x "$SLIPSTREAM_BIN" ]]; then
    echo " Binary          : ${SLIPSTREAM_BIN}"
  else
    echo " Binary          : not installed"
  fi
  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE_NAME}.service"; then
    SVC_STATE="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo 'inactive')"
    echo " Service         : ${SVC_STATE} (${SERVICE_NAME}.service)"
  else
    echo " Service         : not installed"
  fi
  echo " Tunnel domain   : ${DNS_TUNNEL_DOMAIN:-not configured}"
  echo " Listen address  : ${DNS_LISTEN_HOST:-unknown}:${DNS_LISTEN_PORT:-53}/udp"
  if [[ -f "$XRAY_CONFIG" ]] && command -v jq >/dev/null 2>&1; then
    SOCKS_PRESENT="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '[.inbounds[]? | select(.tag == $tag)] | length' "$XRAY_CONFIG" 2>/dev/null || echo 0)"
    if (( SOCKS_PRESENT > 0 )); then
      S_PORT="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '.inbounds[] | select(.tag == $tag) | .port' "$XRAY_CONFIG")"
      S_USER="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '.inbounds[] | select(.tag == $tag) | .settings.accounts[0].user // empty' "$XRAY_CONFIG")"
      S_PASS="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '.inbounds[] | select(.tag == $tag) | .settings.accounts[0].pass // empty' "$XRAY_CONFIG")"
      echo " Xray SOCKS5     : 127.0.0.1:${S_PORT} (user: ${S_USER}, pass: ${S_PASS})"
    else
      echo " Xray SOCKS5     : not configured"
    fi
  fi
  if command -v ufw >/dev/null 2>&1; then
    UFW_COUNT="$($SUDO ufw status numbered 2>/dev/null | grep -c "# ${UFW_COMMENT}" || true)"
    echo " UFW UDP rules   : ${UFW_COUNT} (${UFW_COMMENT})"
  fi
  echo "=============================================================="
  exit 0
fi

# ---------- --remove ---------------------------------------------------------
if [[ "$MODE" == "remove" ]]; then
  info "Removing Slipstream DNS tunnel..."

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

  if [[ -f "$XRAY_CONFIG" ]] && command -v jq >/dev/null 2>&1; then
    HAS_INBOUND="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '[.inbounds[]? | select(.tag == $tag)] | length' "$XRAY_CONFIG" 2>/dev/null || echo 0)"
    if (( HAS_INBOUND > 0 )); then
      TMP_XRAY="${TMP_DIR}/config.json"
      $SUDO jq --arg tag "$XRAY_SOCKS_TAG" '.inbounds |= map(select(.tag != $tag))' "$XRAY_CONFIG" > "$TMP_XRAY"
      if command -v xray >/dev/null 2>&1 && $SUDO xray run -test -config "$TMP_XRAY" >/dev/null 2>&1; then
        $SUDO install -m 644 "$TMP_XRAY" "$XRAY_CONFIG"
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet xray 2>/dev/null; then
          $SUDO systemctl restart xray || warn "Failed to restart xray after removing SOCKS5 inbound."
        fi
        ok "Removed '${XRAY_SOCKS_TAG}' inbound from Xray config."
      else
        warn "Skipping Xray config update (xray validation failed or xray not installed)."
      fi
    fi
  fi

  remove_ufw_rules

  $SUDO rm -rf "$SLIPSTREAM_DIR" "$SLIPSTREAM_BIN"
  if [[ -e "$BIN_PATH" || -L "$BIN_PATH" ]]; then
    $SUDO rm -f "$BIN_PATH"
  fi
  ok "Slipstream DNS tunnel removed."
  exit 0
fi

# ---------- apply (install / update) -----------------------------------------
# Auto-install missing prerequisites (so switching from Green Hysteria2 works seamlessly)
MISSING_PKGS=()
for pair in "curl:curl" "jq:jq" "openssl:openssl" "tar:tar" "unzip:unzip"; do
  cmd="${pair%%:*}"
  pkg="${pair##*:}"
  command -v "$cmd" >/dev/null 2>&1 || MISSING_PKGS+=("$pkg")
done
if (( ${#MISSING_PKGS[@]} > 0 )); then
  command -v apt-get >/dev/null 2>&1 || die "Missing commands (${MISSING_PKGS[*]}) and apt-get not found."
  info "Auto-installing missing prerequisites: ${MISSING_PKGS[*]}..."
  $SUDO apt-get update -y -qq
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING_PKGS[@]}" >/dev/null
  ok "Prerequisites installed."
fi

command -v systemctl >/dev/null 2>&1 || die "Required command 'systemctl' not found."

# Auto-install Xray-core if not installed yet (e.g., Green Hysteria2-only setup)
if ! command -v xray >/dev/null 2>&1 || ! systemctl list-unit-files 2>/dev/null | grep -q '^xray.service'; then
  info "Xray-core not found — auto-installing via official installer..."
  $SUDO bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
  $SUDO systemctl enable xray >/dev/null 2>&1 || true
  ok "Xray-core installed: $(xray version | head -n1)"
fi

# Bootstrap minimal Xray config if missing
if [[ ! -f "$XRAY_CONFIG" ]]; then
  info "Creating base Xray config at ${XRAY_CONFIG}..."
  $SUDO install -d -m 755 /usr/local/etc/xray
  TMP_BASE_XRAY="${TMP_DIR}/base-config.json"
  if [[ "${ENABLE_WARP:-false}" == "true" ]]; then
    jq -nc --argjson warp_port "${WARP_PORT:-40000}" '{
      log: { loglevel: "warning" },
      inbounds: [],
      outbounds: [
        { tag: "warp", protocol: "socks", settings: { servers: [{ address: "127.0.0.1", port: $warp_port }] } },
        { protocol: "freedom", tag: "direct" },
        { protocol: "blackhole", tag: "block" }
      ],
      routing: { domainStrategy: "IPIfNonMatch", rules: [{ type: "field", ip: ["geoip:private"], outboundTag: "block" }] }
    }' > "$TMP_BASE_XRAY"
  else
    jq -nc '{
      log: { loglevel: "warning" },
      inbounds: [],
      outbounds: [
        { protocol: "freedom", tag: "direct" },
        { protocol: "blackhole", tag: "block" }
      ],
      routing: { domainStrategy: "IPIfNonMatch", rules: [{ type: "field", ip: ["geoip:private"], outboundTag: "block" }] }
    }' > "$TMP_BASE_XRAY"
  fi
  $SUDO install -m 644 "$TMP_BASE_XRAY" "$XRAY_CONFIG"
  ok "Base Xray config created."
fi

# 1. Resolve domain, ports, listen host
if [[ -z "${DNS_TUNNEL_DOMAIN:-}" ]]; then
  DEFAULT_DOMAIN=""
  [[ -n "${CF_DOMAIN:-}" ]] && DEFAULT_DOMAIN="t.${CF_DOMAIN}"
  if [[ -t 0 ]]; then
    if [[ -n "$DEFAULT_DOMAIN" ]]; then
      read -rp "Enter DNS tunnel domain [default: ${DEFAULT_DOMAIN}]: " DNS_TUNNEL_DOMAIN
      DNS_TUNNEL_DOMAIN="${DNS_TUNNEL_DOMAIN:-$DEFAULT_DOMAIN}"
    else
      read -rp "Enter DNS tunnel domain (e.g., t.kingczin.me): " DNS_TUNNEL_DOMAIN
    fi
  elif [[ -n "$DEFAULT_DOMAIN" ]]; then
    DNS_TUNNEL_DOMAIN="$DEFAULT_DOMAIN"
  fi
fi
[[ -n "${DNS_TUNNEL_DOMAIN:-}" ]] || die "DNS_TUNNEL_DOMAIN is required (pass --domain t.example.com)."
validate_domain "$DNS_TUNNEL_DOMAIN"

DNS_LISTEN_PORT="${DNS_LISTEN_PORT:-53}"
SOCKS_PORT="${SOCKS_PORT:-10808}"
validate_port "$DNS_LISTEN_PORT" "DNS_LISTEN_PORT"
validate_port "$SOCKS_PORT" "SOCKS_PORT"

if [[ "$SOCKS_PORT" == "${XRAY_PORT:-10000}" ]]; then
  die "SOCKS_PORT (${SOCKS_PORT}) cannot equal XRAY_PORT (${XRAY_PORT:-10000})."
fi
if [[ "${ENABLE_WARP:-false}" == "true" && "$SOCKS_PORT" == "${WARP_PORT:-40000}" ]]; then
  die "SOCKS_PORT (${SOCKS_PORT}) cannot equal WARP_PORT (${WARP_PORT:-40000})."
fi

if [[ -z "${DNS_LISTEN_HOST:-}" ]]; then
  DNS_LISTEN_HOST="$(detect_primary_ipv4)"
fi
[[ -n "${DNS_LISTEN_HOST:-}" ]] \
  || die "Could not detect primary IPv4 address. Pass --listen-host <IP>."

# Auto-stop Hysteria2 if it is currently occupying the same UDP port
if systemctl is-active --quiet kingstealth-hysteria2 2>/dev/null; then
  if command -v ss >/dev/null 2>&1 && $SUDO ss -H -ulnp 2>/dev/null | grep -q ":${DNS_LISTEN_PORT} .*hysteria"; then
    info "Stopping Hysteria2 (kingstealth-hysteria2) to free UDP port ${DNS_LISTEN_PORT} for Slipstream..."
    $SUDO systemctl stop kingstealth-hysteria2 || true
    $SUDO systemctl disable kingstealth-hysteria2 >/dev/null 2>&1 || true
    ok "Hysteria2 stopped cleanly."
  fi
fi

# Check for UDP port conflict on the exact bind IP (use $SUDO so process names are visible)
if command -v ss >/dev/null 2>&1; then
  CONFLICT="$($SUDO ss -H -ulnp 2>/dev/null | awk -v host="$DNS_LISTEN_HOST" -v port="$DNS_LISTEN_PORT" '
    $4 == host ":" port || $4 == "0.0.0.0:" port || $4 == "*:" port || $4 == "[::]:" port {
      if ($0 !~ /slipstream-serv/) print $0
    }' || true)"
  if [[ -n "$CONFLICT" ]]; then
    warn "Another process appears to be bound on UDP port ${DNS_LISTEN_PORT}:"
    printf '%s\n' "$CONFLICT"
    die "Free UDP port ${DNS_LISTEN_PORT} (or use 'kingstealth' -> 7 -> Troubleshoot UDP 53) or pass --port / --listen-host."
  fi
fi

# 1b. Tune kernel UDP socket buffers (8 MB) for QUIC-over-DNS throughput
info "Tuning kernel UDP socket buffers (8 MB)..."
$SUDO tee /etc/sysctl.d/99-kingstealth-udp.conf >/dev/null <<'EOF'
net.core.rmem_max=8388608
net.core.wmem_max=8388608
EOF
$SUDO sysctl --system >/dev/null 2>&1 || warn "Could not reload sysctl UDP buffer settings."
ok "UDP socket buffers set to 8 MB."

# 2. Install slipstream-server binary
install_slipstream_binary

# 3. Generate/reuse TLS cert, key, and stateless reset seed
$SUDO install -d -m 750 "$SLIPSTREAM_DIR"

if [[ -s "$SLIPSTREAM_CERT" && -s "$SLIPSTREAM_KEY" ]]; then
  ok "Reusing existing Slipstream TLS certificate in ${SLIPSTREAM_DIR}."
else
  info "Generating ECDSA P-256 self-signed certificate for ${DNS_TUNNEL_DOMAIN}..."
  TMP_CERT="${TMP_DIR}/cert.pem"
  TMP_KEY="${TMP_DIR}/key.pem"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -nodes -days 3650 -subj "/CN=${DNS_TUNNEL_DOMAIN}" \
    -keyout "$TMP_KEY" -out "$TMP_CERT" >/dev/null 2>&1 \
    || die "Failed to generate Slipstream TLS certificate."
  $SUDO install -m 644 "$TMP_CERT" "$SLIPSTREAM_CERT"
  $SUDO install -m 600 "$TMP_KEY" "$SLIPSTREAM_KEY"
  ok "Generated Slipstream TLS certificate and key."
fi

# Let slipstream-server create & persist its own UTF-8 reset-seed file;
# clean up any non-UTF-8/binary seed left over from an earlier run.
if [[ -f "$SLIPSTREAM_SEED" ]] && LC_ALL=C grep -q '[^[:print:][:space:]]' "$SLIPSTREAM_SEED" 2>/dev/null; then
  warn "Removing invalid binary reset-seed at ${SLIPSTREAM_SEED} (slipstream-server will regenerate it)."
  $SUDO rm -f "$SLIPSTREAM_SEED"
fi

# 4. Preserve or generate local SOCKS5 credentials & upsert Xray inbound
if [[ "$ROTATE_CREDS" != true ]]; then
  if [[ -z "${SOCKS_USER:-}" ]]; then
    SOCKS_USER="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '.inbounds[]? | select(.tag == $tag) | .settings.accounts[0].user // empty' "$XRAY_CONFIG" 2>/dev/null || true)"
  fi
  if [[ -z "${SOCKS_PASS:-}" ]]; then
    SOCKS_PASS="$($SUDO jq -r --arg tag "$XRAY_SOCKS_TAG" '.inbounds[]? | select(.tag == $tag) | .settings.accounts[0].pass // empty' "$XRAY_CONFIG" 2>/dev/null || true)"
  fi
fi

if [[ "$ROTATE_CREDS" == true || -z "${SOCKS_USER:-}" ]]; then
  SOCKS_USER="ks-$(openssl rand -hex 4)"
fi
if [[ "$ROTATE_CREDS" == true || -z "${SOCKS_PASS:-}" ]]; then
  SOCKS_PASS="$(openssl rand -hex 12)"
fi

info "Configuring local Xray SOCKS5 inbound (127.0.0.1:${SOCKS_PORT})..."
TMP_XRAY="${TMP_DIR}/config.json"
$SUDO jq \
  --arg tag "$XRAY_SOCKS_TAG" \
  --argjson port "$SOCKS_PORT" \
  --arg user "$SOCKS_USER" \
  --arg pass "$SOCKS_PASS" \
  '
  .inbounds = ((.inbounds // []) | map(select(.tag != $tag))) + [
    {
      tag: $tag,
      listen: "127.0.0.1",
      port: $port,
      protocol: "socks",
      settings: {
        auth: "password",
        accounts: [
          { user: $user, pass: $pass }
        ],
        udp: true
      }
    }
  ]
  ' "$XRAY_CONFIG" > "$TMP_XRAY"

info "Validating updated Xray config..."
if ! $SUDO xray run -test -config "$TMP_XRAY" >/dev/null 2>&1; then
  $SUDO xray run -test -config "$TMP_XRAY" || true
  die "Updated Xray config failed validation. Existing config was NOT modified."
fi

$SUDO install -m 644 "$TMP_XRAY" "$XRAY_CONFIG"
$SUDO systemctl restart xray
sleep 1
if ! systemctl is-active --quiet xray; then
  $SUDO journalctl -u xray -n 30 --no-pager || true
  die "Xray failed to restart after adding SOCKS5 inbound."
fi
ok "Xray SOCKS5 inbound active on 127.0.0.1:${SOCKS_PORT}."

# 5. Save Slipstream settings
TMP_ENV="${TMP_DIR}/dns-tunnel.env"
{
  printf 'DNS_TUNNEL_DOMAIN=%q\n' "$DNS_TUNNEL_DOMAIN"
  printf 'DNS_LISTEN_PORT=%q\n' "$DNS_LISTEN_PORT"
  printf 'DNS_LISTEN_HOST=%q\n' "$DNS_LISTEN_HOST"
  printf 'SOCKS_PORT=%q\n' "$SOCKS_PORT"
  printf 'SOCKS_USER=%q\n' "$SOCKS_USER"
  printf 'SOCKS_PASS=%q\n' "$SOCKS_PASS"
} > "$TMP_ENV"
$SUDO install -m 600 "$TMP_ENV" "$SLIPSTREAM_ENV"

# 6. Write & start systemd unit
info "Configuring ${SERVICE_NAME}.service..."
$SUDO tee "$SERVICE_UNIT" >/dev/null <<EOF
[Unit]
Description=Slipstream QUIC-over-DNS Tunnel Server (kingstealth)
After=network-online.target xray.service
Wants=network-online.target xray.service

[Service]
Type=simple
ExecStart=${SLIPSTREAM_BIN} --dns-listen-host ${DNS_LISTEN_HOST} --dns-listen-port ${DNS_LISTEN_PORT} --target-address 127.0.0.1:${SOCKS_PORT} --domain ${DNS_TUNNEL_DOMAIN} --cert ${SLIPSTREAM_CERT} --key ${SLIPSTREAM_KEY} --reset-seed ${SLIPSTREAM_SEED}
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
ok "Slipstream listening on ${DNS_LISTEN_HOST}:${DNS_LISTEN_PORT}/udp -> 127.0.0.1:${SOCKS_PORT}."

# 7. Allow UDP port in UFW if UFW is active (preserves CF TCP 443 lock)
if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q '^Status: active'; then
  remove_ufw_rules
  $SUDO ufw allow "${DNS_LISTEN_PORT}/udp" comment "$UFW_COMMENT" >/dev/null
  $SUDO ufw reload >/dev/null
  ok "UFW rule added: allow ${DNS_LISTEN_PORT}/udp (${UFW_COMMENT})."
fi

# 8. Install self as /usr/local/bin/vless-dns-tunnel
install_self_helper

# 9. Summary
PUBIP="$(curl -s --max-time 5 https://api.ipify.org || echo "YOUR_EC2_PUBLIC_IP")"
BASE_DOMAIN="${DNS_TUNNEL_DOMAIN#*.}"
NS_HOST="ns.${BASE_DOMAIN}"

echo
echo "=============================================================="
echo -e "${GREEN} Slipstream DNS Tunnel (UDP ${DNS_LISTEN_PORT}) — Setup Complete${NC}"
echo "=============================================================="
echo " Server Public IP : ${PUBIP}"
echo " Listen Address   : ${DNS_LISTEN_HOST}:${DNS_LISTEN_PORT}/udp"
echo " Tunnel Domain    : ${DNS_TUNNEL_DOMAIN}"
echo " Local Target     : 127.0.0.1:${SOCKS_PORT} (Xray SOCKS5)"
if [[ "${ENABLE_WARP:-false}" == "true" ]]; then
  echo " Outbound Egress  : Cloudflare WARP (inherited from Xray)"
else
  echo " Outbound Egress  : Direct EC2 (${PUBIP})"
fi
echo
SLIP_URI="$(build_slipstream_uri "$PUBIP")"

echo "------------------- SLIPNET CLIENT CONFIG --------------------"
echo " Profile Name     : ${PROFILE_NAME:-King-Green-SG}"
echo " Transport        : Slipstream (QUIC-over-DNS)"
echo " Domain           : ${DNS_TUNNEL_DOMAIN}"
echo " Direct (Fastest) : ${PUBIP}:${DNS_LISTEN_PORT}"
echo " Recursive (Alt)  : 8.8.8.8:53  /  1.1.1.1:53"
echo " SOCKS5 Auth User : ${SOCKS_USER}"
echo " SOCKS5 Auth Pass : ${SOCKS_PASS}"
echo
echo " Slipstream URI:"
echo -e " ${YELLOW}${SLIP_URI}${NC}"
echo
if command -v qrencode >/dev/null 2>&1; then
  echo " QR Code:"
  qrencode -t ANSIUTF8 "$SLIP_URI"
  echo
fi
echo
echo "------------------- REQUIRED DNS & FIREWALL ------------------"
echo " 1. Cloudflare DNS (DNS-Only / Gray Cloud — NOT Proxied):"
echo "      A   ${NS_HOST}  ->  ${PUBIP}"
echo "      NS  ${DNS_TUNNEL_DOMAIN}  ->  ${NS_HOST}"
echo " 2. AWS Security Group: Allow Inbound UDP ${DNS_LISTEN_PORT} (0.0.0.0/0)."
echo " 3. Manage: vless-dns-tunnel --status | vless-dns-tunnel --remove"
echo "=============================================================="
