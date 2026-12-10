#!/usr/bin/env bash
# =============================================================================
#  setup.sh
#  All-in-one interactive installer for kingstealth:
#    - Orange / Red (VLESS + XHTTP + TLS over Cloudflare CDN + Nginx + BBR)
#    - Green (Hysteria2 UDP 53 + Salamander OR Slipstream QUIC-over-DNS UDP 53)
#    - Full Stack (Cloudflare CDN + Green UDP 53 together)
#    - Optional Cloudflare WARP egress, CF Port-443 UFW lock, & Auto-DDNS
#    - Installs the `kingstealth` interactive terminal dashboard
#  Works as root or non-root user with sudo on Debian/Ubuntu.
# =============================================================================

set -euo pipefail

# ---------- pretty output & terminal helpers ---------------------------------
BOLD='\033[1m'; DIM='\033[2m'
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }
hint()  { echo -e "    ${DIM}Hint: $*${NC}"; }
step()  { echo; echo -e "${CYAN}${BOLD}==> [$1] $2${NC}"; }

ask_yes_no() {
  local prompt="$1"
  local default_ans="$2" # y or n
  local suffix="[y/N]"
  [[ "$default_ans" == "y" ]] && suffix="[Y/n]"
  local ans=""
  read -rp "${prompt} ${suffix}: " ans || true
  ans="${ans:-$default_ans}"
  [[ "${ans,,}" =~ ^(y|yes)$ ]]
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

All-in-one installer for kingstealth (Cloudflare CDN VLESS+XHTTP+TLS, Green
UDP-53 Hysteria2/Slipstream, Cloudflare WARP, UFW Firewall, Auto-DDNS,
and the interactive 'kingstealth' terminal dashboard).

Options:
  --preset <mode>        Color preset: orange | red | green | fullstack.
  --green-engine <eng>   Green UDP-53 engine: hysteria2 | slipstream.
  --name <label>         Custom profile/server name (e.g., King-Orange-SG).
  --warp                 Install/enable Cloudflare WARP local SOCKS5 egress.
  --no-warp              Disable WARP egress and revert to direct outbound.
  --warp-port <port>     Local SOCKS5 port for warp-svc (default: 40000).
  --cf-firewall          Lock TCP 443 via UFW strictly to Cloudflare IPs (+ weekly timer).
  --no-cf-firewall       Remove Cloudflare UFW lock rules & weekly timer.
  --ddns                 Configure Cloudflare Auto-DDNS on boot (EC2 Stop/Start).
  --no-ddns              Skip Cloudflare Auto-DDNS prompt.
  --non-interactive      Skip interactive wizard prompts (use flags/env/defaults).
  -h, --help             Show this help message.

Environment overrides:
  CARRIER_PRESET         orange | red | green | fullstack
  GREEN_ENGINE           hysteria2 | slipstream
  PROFILE_NAME           Custom profile/link name (replaces default remark)
  CF_DOMAIN              Cloudflare domain / SNI / Host header
  CF_EDGE_IP             Cloudflare Edge IP (Orange: 104.18.6.105, Red: 172.64.151.167)
  DNS_TUNNEL_DOMAIN      Slipstream DNS tunnel domain (e.g., t.kingczin.me)
  XHTTP_PATH           XHTTP path (default: random /cdn-assets-XXXXXXXX)
  XRAY_PORT            Local Xray bind port (default: 10000)
  CF_CERT_FILE         Path to Cloudflare Origin Certificate PEM
  CF_KEY_FILE          Path to Cloudflare Origin Private Key PEM
  ENABLE_WARP          true|false (persisted across re-runs in settings.env)
  WARP_PORT            Local WARP SOCKS5 port (default: 40000)
  ENABLE_CF_FIREWALL   true|false (persisted across re-runs in settings.env)
EOF
}

normalize_bool() {
  local raw="${1,,}"
  case "$raw" in
    1|true|yes|on)  printf 'true' ;;
    0|false|no|off) printf 'false' ;;
    *) die "Invalid boolean value '$1' (expected true or false)." ;;
  esac
}

validate_port() {
  local val="$1"
  local name="$2"
  [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 )) || die "Invalid ${name}: '${val}' (must be 1-65535)."
}

normalize_preset() {
  case "${1,,}" in
    orange|cellcard) printf 'orange' ;;
    red|metfone)     printf 'red' ;;
    green|smart)     printf 'green' ;;
    fullstack)       printf 'fullstack' ;;
    *) die "Invalid --preset '${1}' (expected: orange, red, green, or fullstack)." ;;
  esac
}

validate_green_engine() {
  case "${1,,}" in
    hysteria2|slipstream) ;;
    *) die "Invalid --green-engine '${1}' (expected: hysteria2 or slipstream)." ;;
  esac
}

CLI_PRESET=""
CLI_GREEN_ENGINE=""
CLI_PROFILE_NAME=""
CLI_ENABLE_WARP=""
CLI_WARP_PORT=""
CLI_ENABLE_CF_FIREWALL=""
CLI_ENABLE_DDNS=""
NON_INTERACTIVE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preset)
      [[ $# -ge 2 ]] || die "--preset requires an argument."
      CLI_PRESET="$(normalize_preset "$2")"
      shift 2
      ;;
    --preset=*)
      CLI_PRESET="$(normalize_preset "${1#*=}")"
      shift
      ;;
    --green-engine)
      [[ $# -ge 2 ]] || die "--green-engine requires an argument."
      CLI_GREEN_ENGINE="${2,,}"
      validate_green_engine "$CLI_GREEN_ENGINE"
      shift 2
      ;;
    --green-engine=*)
      CLI_GREEN_ENGINE="${1#*=}"
      CLI_GREEN_ENGINE="${CLI_GREEN_ENGINE,,}"
      validate_green_engine "$CLI_GREEN_ENGINE"
      shift
      ;;
    --name)
      [[ $# -ge 2 ]] || die "--name requires an argument."
      CLI_PROFILE_NAME="$2"
      shift 2
      ;;
    --name=*)
      CLI_PROFILE_NAME="${1#*=}"
      shift
      ;;
    --warp)
      CLI_ENABLE_WARP="true"
      shift
      ;;
    --no-warp)
      CLI_ENABLE_WARP="false"
      shift
      ;;
    --warp-port)
      [[ $# -ge 2 ]] || die "--warp-port requires a port argument."
      CLI_WARP_PORT="$2"
      shift 2
      ;;
    --warp-port=*)
      CLI_WARP_PORT="${1#*=}"
      shift
      ;;
    --cf-firewall)
      CLI_ENABLE_CF_FIREWALL="true"
      shift
      ;;
    --no-cf-firewall)
      CLI_ENABLE_CF_FIREWALL="false"
      shift
      ;;
    --ddns)
      CLI_ENABLE_DDNS="true"
      shift
      ;;
    --no-ddns)
      CLI_ENABLE_DDNS="false"
      shift
      ;;
    --non-interactive)
      NON_INTERACTIVE=true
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

# ---------- temp workspace (guaranteed .json filenames + auto-cleanup) -------
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# ---------- privileges & OS check --------------------------------------------
SUDO=""
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

command -v apt-get >/dev/null 2>&1 || die "This script targets Debian/Ubuntu (apt-get not found)."

REAL_USER="${SUDO_USER:-${USER:-$(id -un 2>/dev/null || echo root)}}"
REAL_HOME="$(awk -F: -v u="$REAL_USER" '$1 == u { print $6; exit }' /etc/passwd 2>/dev/null || echo "${HOME:-/root}")"
REAL_HOME="${REAL_HOME:-${HOME:-/root}}"

XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_SETTINGS="/usr/local/etc/xray/settings.env"
XRAY_WARP_DROPIN="/etc/systemd/system/xray.service.d/warp.conf"
CF_CERT_DIR="/etc/ssl/cloudflare"
CF_CERT="${CF_CERT_DIR}/origin.pem"
CF_KEY="${CF_CERT_DIR}/origin.key"
NGINX_SITE="/etc/nginx/sites-available/vless-xhttp.conf"
NGINX_LINK="/etc/nginx/sites-enabled/vless-xhttp.conf"
STATE_DIR="${REAL_HOME}/.vless-config"
SLIPSTREAM_ENV="/etc/slipstream/dns-tunnel.env"
DDNS_ENV="/usr/local/etc/xray/cf-ddns.env"

# Preserve explicit env overrides before loading saved settings
OVERRIDE_CARRIER_PRESET="${CARRIER_PRESET:-}"
OVERRIDE_GREEN_ENGINE="${GREEN_ENGINE:-}"
OVERRIDE_PROFILE_NAME="${PROFILE_NAME:-}"
OVERRIDE_CF_DOMAIN="${CF_DOMAIN:-}"
OVERRIDE_CF_EDGE_IP="${CF_EDGE_IP:-}"
OVERRIDE_DNS_TUNNEL_DOMAIN="${DNS_TUNNEL_DOMAIN:-}"
OVERRIDE_XHTTP_PATH="${XHTTP_PATH:-}"
OVERRIDE_XRAY_PORT="${XRAY_PORT:-}"
OVERRIDE_ENABLE_WARP="${ENABLE_WARP:-}"
OVERRIDE_WARP_PORT="${WARP_PORT:-}"
OVERRIDE_ENABLE_CF_FIREWALL="${ENABLE_CF_FIREWALL:-}"

IS_EXISTING_INSTALL=false
if [[ -r "$XRAY_SETTINGS" ]]; then
  IS_EXISTING_INSTALL=true
  # shellcheck disable=SC1090
  source "$XRAY_SETTINGS"
elif [[ -r "${STATE_DIR}/settings.env" ]]; then
  IS_EXISTING_INSTALL=true
  # shellcheck disable=SC1090
  source "${STATE_DIR}/settings.env"
fi
if [[ -r "$SLIPSTREAM_ENV" ]]; then
  # shellcheck disable=SC1090
  source "$SLIPSTREAM_ENV"
fi

PREV_ENABLE_WARP="${ENABLE_WARP:-false}"
PREV_ENABLE_CF_FIREWALL="${ENABLE_CF_FIREWALL:-false}"

[[ -n "$OVERRIDE_CARRIER_PRESET" ]]    && CARRIER_PRESET="$(normalize_preset "$OVERRIDE_CARRIER_PRESET")"
[[ -n "$OVERRIDE_GREEN_ENGINE" ]]      && GREEN_ENGINE="${OVERRIDE_GREEN_ENGINE,,}"
[[ -n "$OVERRIDE_PROFILE_NAME" ]]      && PROFILE_NAME="$OVERRIDE_PROFILE_NAME"
[[ -n "$OVERRIDE_CF_DOMAIN" ]]         && CF_DOMAIN="$OVERRIDE_CF_DOMAIN"
[[ -n "$OVERRIDE_CF_EDGE_IP" ]]        && CF_EDGE_IP="$OVERRIDE_CF_EDGE_IP"
[[ -n "$OVERRIDE_DNS_TUNNEL_DOMAIN" ]] && DNS_TUNNEL_DOMAIN="$OVERRIDE_DNS_TUNNEL_DOMAIN"
[[ -n "$OVERRIDE_XHTTP_PATH" ]]        && XHTTP_PATH="$OVERRIDE_XHTTP_PATH"
[[ -n "$OVERRIDE_XRAY_PORT" ]]         && XRAY_PORT="$OVERRIDE_XRAY_PORT"
[[ -n "$OVERRIDE_ENABLE_WARP" ]]       && ENABLE_WARP="$OVERRIDE_ENABLE_WARP"
[[ -n "$OVERRIDE_WARP_PORT" ]]         && WARP_PORT="$OVERRIDE_WARP_PORT"
[[ -n "$OVERRIDE_ENABLE_CF_FIREWALL" ]] && ENABLE_CF_FIREWALL="$OVERRIDE_ENABLE_CF_FIREWALL"

[[ -n "$CLI_PRESET" ]]             && CARRIER_PRESET="$CLI_PRESET"
[[ -n "$CLI_GREEN_ENGINE" ]]       && GREEN_ENGINE="$CLI_GREEN_ENGINE"
[[ -n "$CLI_PROFILE_NAME" ]]       && PROFILE_NAME="$CLI_PROFILE_NAME"
[[ -n "$CLI_ENABLE_WARP" ]]        && ENABLE_WARP="$CLI_ENABLE_WARP"
[[ -n "$CLI_WARP_PORT" ]]          && WARP_PORT="$CLI_WARP_PORT"
[[ -n "$CLI_ENABLE_CF_FIREWALL" ]] && ENABLE_CF_FIREWALL="$CLI_ENABLE_CF_FIREWALL"

INTERACTIVE=false
if [[ -t 0 && "$NON_INTERACTIVE" != true ]]; then
  INTERACTIVE=true
fi

# ---------- interactive guided wizard ----------------------------------------
ENABLE_DDNS="false"
[[ -n "$CLI_ENABLE_DDNS" ]] && ENABLE_DDNS="$CLI_ENABLE_DDNS"

if [[ "$INTERACTIVE" == true ]]; then
  echo
  echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}${BOLD}║            kingstealth — Guided All-in-One Setup             ║${NC}"
  echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"

  # Step 1: Color Preset (config options follow based on color)
  if [[ -z "${CARRIER_PRESET:-}" ]]; then
    step "1" "Choose Color Preset"
    echo -e "  ${BOLD}1) 🟠 Orange${NC}     — Cloudflare CDN (VLESS + XHTTP + TLS :443, Edge 104.18.6.105)"
    hint "Curated CF Edge IP. Tip: add a Cloudflare Origin Rule if port 8443 is ever needed."
    echo -e "  ${BOLD}2) 🔴 Red${NC}        — Cloudflare CDN (VLESS + XHTTP + TLS :443, Edge 172.64.151.167)"
    hint "Standard CF Edge IP (backup: 104.16.125.32)."
    echo -e "  ${BOLD}3) 🟢 Green${NC}      — Direct UDP 53 (Hysteria2 [Fastest] or Slipstream [DNS-encoded])"
    hint "No CF Origin Cert or Nginx needed. Requires AWS Security Group UDP 53."
    echo -e "  ${BOLD}4) 🌈 Full Stack${NC} — Cloudflare CDN (:443) + 🟢 Green (UDP 53) together"
    hint "Deploys both TCP 443 CDN and UDP 53 on this EC2."
    echo
    read -rp "Select color [1-4, default 1]: " preset_choice
    case "${preset_choice:-1}" in
      1) CARRIER_PRESET="orange" ;;
      2) CARRIER_PRESET="red" ;;
      3) CARRIER_PRESET="green" ;;
      4) CARRIER_PRESET="fullstack" ;;
      *) die "Invalid selection: ${preset_choice}" ;;
    esac
  fi
fi

CARRIER_PRESET="$(normalize_preset "${CARRIER_PRESET:-orange}")"

NEEDS_CF_CDN=true
NEEDS_GREEN_UDP=false
case "$CARRIER_PRESET" in
  orange|red) NEEDS_CF_CDN=true;  NEEDS_GREEN_UDP=false ;;
  green)      NEEDS_CF_CDN=false; NEEDS_GREEN_UDP=true ;;
  fullstack)  NEEDS_CF_CDN=true;  NEEDS_GREEN_UDP=true ;;
esac

# Choose Green UDP-53 engine (Hysteria2 vs Slipstream)
if [[ "$NEEDS_GREEN_UDP" == true && "$INTERACTIVE" == true && -z "${GREEN_ENGINE:-}" ]]; then
  echo
  echo -e "${CYAN}${BOLD}==> Choose 🟢 Green Engine (UDP 53)${NC}"
  echo -e "  ${BOLD}1) Hysteria2 + Salamander${NC} — Fastest direct UDP 53 (50-200+ Mbps, v2rayNG/NekoBox/Streisand)"
  hint "Best choice when direct UDP 53 to EC2 IP works. Generates a hysteria2:// link + QR."
  echo -e "  ${BOLD}2) Slipstream (QUIC-over-DNS)${NC} — DNS-disguised UDP 53 (works via resolvers or direct, SlipNet)"
  hint "Best fallback if strict DNS-format DPI blocks raw QUIC on UDP 53."
  echo
  read -rp "Select engine [1-2, default 1]: " eng_choice
  case "${eng_choice:-1}" in
    1) GREEN_ENGINE="hysteria2" ;;
    2) GREEN_ENGINE="slipstream" ;;
    *) die "Invalid engine selection: ${eng_choice}" ;;
  esac
fi

GREEN_ENGINE="${GREEN_ENGINE:-hysteria2}"
[[ "$NEEDS_GREEN_UDP" == true ]] && validate_green_engine "$GREEN_ENGINE"

NEEDS_SLIPSTREAM=false
NEEDS_HYSTERIA2=false
if [[ "$NEEDS_GREEN_UDP" == true ]]; then
  if [[ "$GREEN_ENGINE" == "hysteria2" ]]; then
    NEEDS_HYSTERIA2=true
  else
    NEEDS_SLIPSTREAM=true
  fi
fi
NEEDS_XRAY=true
if [[ "$NEEDS_CF_CDN" != true && "$NEEDS_SLIPSTREAM" != true ]]; then
  NEEDS_XRAY=false
fi

# Default suggestions based on color preset
case "$CARRIER_PRESET" in
  orange)    SUGGESTED_NAME="King-Orange-SG"; SUGGESTED_EDGE_IP="104.18.6.105" ;;
  red)       SUGGESTED_NAME="King-Red-SG";    SUGGESTED_EDGE_IP="172.64.151.167" ;;
  green)     SUGGESTED_NAME="King-Green-SG";  SUGGESTED_EDGE_IP="172.64.151.167" ;;
  fullstack) SUGGESTED_NAME="King-Full-SG";   SUGGESTED_EDGE_IP="104.18.6.105" ;;
esac

TOTAL_STEPS=6
[[ "$NEEDS_CF_CDN" != true ]] && TOTAL_STEPS=5
CUR_STEP=1

if [[ "$INTERACTIVE" == true ]]; then
  # Step 2: Profile / Link Name
  CUR_STEP=$((CUR_STEP + 1))
  if [[ -z "${PROFILE_NAME:-}" && -z "$OVERRIDE_PROFILE_NAME" && -z "$CLI_PROFILE_NAME" ]]; then
    step "${CUR_STEP}/${TOTAL_STEPS}" "Name Your Server / Profile"
    hint "Shown as the link title (#Name) in v2rayNG / NekoBox / Streisand instead of a generic label."
    read -rp "Profile name [default: ${SUGGESTED_NAME}]: " PROFILE_NAME
    PROFILE_NAME="${PROFILE_NAME:-$SUGGESTED_NAME}"
  fi

  # Step 3: Network & Domain Configuration (tailored by color + engine)
  CUR_STEP=$((CUR_STEP + 1))
  step "${CUR_STEP}/${TOTAL_STEPS}" "Network & Domain Configuration (${CARRIER_PRESET})"
  if [[ "$NEEDS_CF_CDN" == true ]]; then
    if [[ -z "${CF_DOMAIN:-}" ]]; then
      hint "Proxied (Orange Cloud) A record in Cloudflare pointing to this EC2."
      read -rp "Cloudflare Domain (e.g., kst.kingczin.me): " CF_DOMAIN
    fi
    if [[ -z "${CF_EDGE_IP:-}" ]]; then
      if [[ "$CARRIER_PRESET" == "orange" || "$CARRIER_PRESET" == "fullstack" ]]; then
        hint "104.18.6.105 is the Orange curated CF IP; 172.64.151.167 / 104.16.125.32 work for Red/general."
      else
        hint "172.64.151.167 is the default Red CF Edge IP (backup: 104.16.125.32)."
      fi
      read -rp "Cloudflare Edge IP [default: ${SUGGESTED_EDGE_IP}]: " CF_EDGE_IP
      CF_EDGE_IP="${CF_EDGE_IP:-$SUGGESTED_EDGE_IP}"
    fi
  fi

  if [[ "$NEEDS_SLIPSTREAM" == true ]]; then
    if [[ -z "${DNS_TUNNEL_DOMAIN:-}" ]]; then
      local_def_dns=""
      [[ -n "${CF_DOMAIN:-}" ]] && local_def_dns="t.${CF_DOMAIN}"
      hint "Needs Cloudflare DNS-only (Gray Cloud): A ns.<base> -> EC2 IP, NS ${local_def_dns:-t.<base>} -> ns.<base>."
      if [[ -n "$local_def_dns" ]]; then
        read -rp "Slipstream DNS domain [default: ${local_def_dns}]: " DNS_TUNNEL_DOMAIN
        DNS_TUNNEL_DOMAIN="${DNS_TUNNEL_DOMAIN:-$local_def_dns}"
      else
        read -rp "Slipstream DNS domain (e.g., t.kingczin.me): " DNS_TUNNEL_DOMAIN
      fi
    fi
  elif [[ "$NEEDS_HYSTERIA2" == true && "$NEEDS_CF_CDN" != true ]]; then
    info "Hysteria2 connects directly to your EC2 Public IP on UDP 53 (no domain required)."
  fi

  # Step 4: Cloudflare WARP egress (default: No)
  CUR_STEP=$((CUR_STEP + 1))
  if [[ -z "$CLI_ENABLE_WARP" && -z "$OVERRIDE_ENABLE_WARP" ]]; then
    step "${CUR_STEP}/${TOTAL_STEPS}" "Cloudflare WARP Outbound Egress"
    hint "Hides your EC2 IP behind Cloudflare WARP, but shared WARP IPs can trigger more CAPTCHAs."
    hint "You can toggle WARP on/off anytime later from the 'kingstealth' dashboard."
    if ask_yes_no "Route outbound traffic through Cloudflare WARP?" "n"; then
      ENABLE_WARP="true"
    else
      ENABLE_WARP="false"
    fi
  fi

  # Step 5: Cloudflare Port-443 UFW Firewall (CF CDN presets only, default: No)
  if [[ "$NEEDS_CF_CDN" == true ]]; then
    CUR_STEP=$((CUR_STEP + 1))
    if [[ -z "$CLI_ENABLE_CF_FIREWALL" && -z "$OVERRIDE_ENABLE_CF_FIREWALL" ]]; then
      step "${CUR_STEP}/${TOTAL_STEPS}" "Cloudflare-Only Port 443 Firewall (UFW)"
      hint "Blocks direct IP scans on TCP 443 (Cloudflare IPs only + weekly auto-sync; SSH is auto-preserved)."
      if ask_yes_no "Lock TCP port 443 to Cloudflare IP ranges via UFW?" "n"; then
        ENABLE_CF_FIREWALL="true"
      else
        ENABLE_CF_FIREWALL="false"
      fi
    fi
  fi

  # Final Step: Optional Cloudflare Auto-DDNS (EC2 Stop/Start IP persistence, default: No)
  CUR_STEP=$((CUR_STEP + 1))
  if [[ -z "$CLI_ENABLE_DDNS" && ! -r "$DDNS_ENV" ]]; then
    step "${CUR_STEP}/${TOTAL_STEPS}" "Cloudflare Auto-DDNS (for EC2 Stop/Start)"
    hint "Stopping & starting EC2 without an Elastic IP changes your public IP. Auto-DDNS updates Cloudflare on boot."
    hint "Requires a scoped Cloudflare API Token (Zone:DNS:Edit). You can also set this up later in 'kingstealth'."
    if ask_yes_no "Configure Cloudflare Auto-DDNS now?" "n"; then
      ENABLE_DDNS="true"
    fi
  fi
fi

PROFILE_NAME="${PROFILE_NAME:-$SUGGESTED_NAME}"
if [[ "$NEEDS_CF_CDN" == true ]]; then
  [[ -n "${CF_DOMAIN:-}" ]] || die "CF_DOMAIN cannot be empty for preset '${CARRIER_PRESET}'."
  CF_EDGE_IP="${CF_EDGE_IP:-$SUGGESTED_EDGE_IP}"
fi
if [[ "$NEEDS_SLIPSTREAM" == true ]]; then
  [[ -n "${DNS_TUNNEL_DOMAIN:-}" ]] || die "DNS_TUNNEL_DOMAIN cannot be empty for Slipstream."
fi

XRAY_PORT="${XRAY_PORT:-10000}"
ENABLE_WARP="$(normalize_bool "${ENABLE_WARP:-false}")"
WARP_PORT="${WARP_PORT:-40000}"
ENABLE_CF_FIREWALL="$(normalize_bool "${ENABLE_CF_FIREWALL:-false}")"
[[ "$NEEDS_CF_CDN" != true ]] && ENABLE_CF_FIREWALL="false"

validate_port "$XRAY_PORT" "XRAY_PORT"
validate_port "$WARP_PORT" "WARP_PORT"
if [[ "$ENABLE_WARP" == "true" && "$WARP_PORT" == "$XRAY_PORT" ]]; then
  die "WARP_PORT ($WARP_PORT) cannot be the same as XRAY_PORT ($XRAY_PORT)."
fi

# ---------- 1. prerequisites -------------------------------------------------
info "Installing prerequisites..."
$SUDO apt-get update -y -qq
if [[ "$NEEDS_CF_CDN" == true ]]; then
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates openssl nginx uuid-runtime jq qrencode tar unzip >/dev/null
else
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates openssl uuid-runtime jq qrencode tar unzip >/dev/null
fi
ok "Prerequisites installed."

if [[ "$NEEDS_CF_CDN" == true ]]; then
  if [[ -z "${XHTTP_PATH:-}" ]]; then
    XHTTP_PATH="/cdn-assets-$(openssl rand -hex 4)"
  fi
  [[ "$XHTTP_PATH" == /* ]] || XHTTP_PATH="/$XHTTP_PATH"
fi

# ---------- 2. Cloudflare Origin Certificate (CF CDN presets only) -----------
read_pem_block() {
  local end_marker="$1"
  local dest="$2"
  local line=""
  : > "$dest"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    printf '%s\n' "$line" >> "$dest"
    [[ "$line" == *"$end_marker"* ]] && break
  done
}

if [[ "$NEEDS_CF_CDN" == true ]]; then
  $SUDO install -d -m 755 "$CF_CERT_DIR"

  if [[ -n "${CF_CERT_FILE:-}" && -n "${CF_KEY_FILE:-}" ]]; then
    [[ -r "$CF_CERT_FILE" ]] || die "Cannot read CF_CERT_FILE: $CF_CERT_FILE"
    [[ -r "$CF_KEY_FILE" ]]  || die "Cannot read CF_KEY_FILE: $CF_KEY_FILE"
    $SUDO install -m 644 "$CF_CERT_FILE" "$CF_CERT"
    $SUDO install -m 600 "$CF_KEY_FILE" "$CF_KEY"
  elif [[ -s "$CF_CERT" && -s "$CF_KEY" ]]; then
    ok "Existing Cloudflare Origin Certificate found at $CF_CERT_DIR (reusing)."
  else
    TMP_CERT="${TMP_DIR}/origin.pem"
    TMP_KEY="${TMP_DIR}/origin.key"

    echo
    info "Paste your Cloudflare Origin Certificate (ends with -----END CERTIFICATE-----):"
    read_pem_block "-----END CERTIFICATE-----" "$TMP_CERT"

    echo
    info "Paste your Cloudflare Origin Private Key (ends with -----END PRIVATE KEY-----):"
    read_pem_block "-----END " "$TMP_KEY"

    $SUDO install -m 644 "$TMP_CERT" "$CF_CERT"
    $SUDO install -m 600 "$TMP_KEY" "$CF_KEY"
  fi

  info "Validating Cloudflare Origin Certificate & Key..."
  $SUDO openssl x509 -in "$CF_CERT" -noout >/dev/null 2>&1 || die "Invalid certificate at $CF_CERT."
  $SUDO openssl pkey -in "$CF_KEY" -noout >/dev/null 2>&1  || die "Invalid private key at $CF_KEY."

  CERT_PUB="$($SUDO openssl x509 -in "$CF_CERT" -pubkey -noout)"
  KEY_PUB="$($SUDO openssl pkey -in "$CF_KEY" -pubout)"
  [[ "$CERT_PUB" == "$KEY_PUB" ]] || die "Origin certificate and private key do NOT match."
  ok "Cloudflare Origin Certificate verified."
fi

# ---------- 3. install / update Xray-core ------------------------------------
if [[ "$NEEDS_XRAY" == true ]]; then
  if command -v xray >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^xray.service'; then
    ok "Xray-core already installed: $(xray version | head -n1)"
  else
    info "Installing Xray-core via official installer..."
    $SUDO bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
    ok "Xray-core installed: $(xray version | head -n1)"
  fi
fi

# ---------- 4. preserve existing clients or generate initial UUID ------------
EXISTING_CLIENTS="[]"
PRIMARY_UUID=""
PRIMARY_LABEL=""
if [[ "$NEEDS_CF_CDN" == true ]]; then
  if [[ -f "$XRAY_CONFIG" ]]; then
    EXISTING_CLIENTS="$($SUDO jq -c '[.inbounds[]? | select(.protocol == "vless") | .settings.clients[]?]' "$XRAY_CONFIG" 2>/dev/null || echo '[]')"
  fi

  if [[ "$EXISTING_CLIENTS" != "[]" && -n "$EXISTING_CLIENTS" ]]; then
    CLIENT_COUNT="$(printf '%s' "$EXISTING_CLIENTS" | jq 'length')"
    PRIMARY_UUID="$(printf '%s' "$EXISTING_CLIENTS" | jq -r '.[0].id')"
    PRIMARY_LABEL="$(printf '%s' "$EXISTING_CLIENTS" | jq -r '.[0].email // empty')"
    ok "Preserving ${CLIENT_COUNT} existing user(s) from $XRAY_CONFIG."
  else
    PRIMARY_UUID="$(uuidgen)"
    PRIMARY_LABEL="$PROFILE_NAME"
    EXISTING_CLIENTS="$(jq -nc --arg id "$PRIMARY_UUID" --arg email "$PRIMARY_LABEL" '[{"id": $id, "flow": "", "email": $email}]')"
    ok "Generated primary UUID for '${PRIMARY_LABEL}': $PRIMARY_UUID"
  fi
fi

# ---------- 5. optional Cloudflare WARP local SOCKS5 egress ------------------
WARP_IP=""
if [[ "$ENABLE_WARP" == "true" ]]; then
  info "Setting up Cloudflare WARP local SOCKS5 proxy (127.0.0.1:${WARP_PORT})..."

  if ! command -v warp-cli >/dev/null 2>&1; then
    command -v gpg >/dev/null 2>&1 || $SUDO apt-get install -y -qq gnupg >/dev/null

    OS_CODENAME="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}")"
    [[ -n "$OS_CODENAME" ]] || die "Could not determine Debian/Ubuntu VERSION_CODENAME from /etc/os-release."

    curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
      | $SUDO gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${OS_CODENAME} main" \
      | $SUDO tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null
    $SUDO apt-get update -y -qq
    $SUDO apt-get install -y -qq cloudflare-warp >/dev/null
    ok "Installed cloudflare-warp."
  else
    ok "cloudflare-warp already installed."
  fi

  $SUDO systemctl enable --now warp-svc >/dev/null 2>&1
  WARP_DAEMON_READY=false
  for _ in $(seq 1 10); do
    if systemctl is-active --quiet warp-svc && $SUDO warp-cli --accept-tos status >/dev/null 2>&1; then
      WARP_DAEMON_READY=true
      break
    fi
    sleep 1
  done
  if [[ "$WARP_DAEMON_READY" != true ]]; then
    $SUDO journalctl -u warp-svc -n 30 --no-pager || true
    die "warp-svc failed to become ready. Existing Xray config was NOT modified."
  fi

  if $SUDO warp-cli --accept-tos registration show >/dev/null 2>&1; then
    ok "Cloudflare WARP registration already exists (reusing)."
  else
    info "Registering Cloudflare WARP client..."
    $SUDO warp-cli --accept-tos registration new >/dev/null
  fi

  $SUDO warp-cli --accept-tos mode proxy >/dev/null
  $SUDO warp-cli --accept-tos proxy port "$WARP_PORT" >/dev/null
  $SUDO warp-cli --accept-tos connect >/dev/null

  info "Verifying Cloudflare WARP tunnel (warp=on on 127.0.0.1:${WARP_PORT})..."
  for _ in $(seq 1 15); do
    WARP_TRACE="$(curl -fsSL --max-time 5 --socks5-hostname "127.0.0.1:${WARP_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    if printf '%s\n' "$WARP_TRACE" | grep -qx 'warp=on'; then
      WARP_IP="$(printf '%s\n' "$WARP_TRACE" | awk -F= '$1 == "ip" { print $2; exit }')"
      break
    fi
    sleep 1
  done

  if [[ -z "$WARP_IP" ]]; then
    $SUDO warp-cli --accept-tos status || true
    $SUDO journalctl -u warp-svc -n 30 --no-pager || true
    die "Cloudflare WARP verification failed (warp=on not detected on 127.0.0.1:${WARP_PORT}). Existing Xray config was NOT modified."
  fi
  ok "Cloudflare WARP proxy active on 127.0.0.1:${WARP_PORT} (egress IP: ${WARP_IP})."
fi

# ---------- 6. write hardened Xray config ------------------------------------
$SUDO install -d -m 755 /usr/local/etc/xray
EXTRA_INBOUNDS="[]"
if [[ "$NEEDS_XRAY" == true ]]; then
  info "Writing Xray config to $XRAY_CONFIG..."
  TMP_XRAY="${TMP_DIR}/config.json"

  if [[ "$ENABLE_WARP" == "true" ]]; then
    OUTBOUNDS_JSON="$(jq -nc --argjson warp_port "$WARP_PORT" '[
      {
        tag: "warp",
        protocol: "socks",
        settings: {
          servers: [
            { address: "127.0.0.1", port: $warp_port }
          ]
        }
      },
      { protocol: "freedom", tag: "direct" },
      { protocol: "blackhole", tag: "block" }
    ]')"
  else
    OUTBOUNDS_JSON='[
      { "protocol": "freedom", "tag": "direct" },
      { "protocol": "blackhole", "tag": "block" }
    ]'
  fi

  if [[ -f "$XRAY_CONFIG" ]]; then
    EXTRA_INBOUNDS="$($SUDO jq -c '[.inbounds[]? | select(.tag == "dns-tunnel-socks")]' "$XRAY_CONFIG" 2>/dev/null || echo '[]')"
  fi

  if [[ "$NEEDS_CF_CDN" == true ]]; then
    PRIMARY_INBOUNDS="$(jq -nc \
      --argjson port "$XRAY_PORT" \
      --argjson clients "$EXISTING_CLIENTS" \
      --arg path "$XHTTP_PATH" \
      '[
        {
          listen: "127.0.0.1",
          port: $port,
          protocol: "vless",
          settings: {
            clients: $clients,
            decryption: "none"
          },
          streamSettings: {
            network: "xhttp",
            security: "none",
            xhttpSettings: {
              path: $path,
              mode: "auto"
            }
          }
        }
      ]')"
  else
    PRIMARY_INBOUNDS="[]"
  fi

  jq -n \
    --argjson primary_inbounds "$PRIMARY_INBOUNDS" \
    --argjson extra_inbounds "$EXTRA_INBOUNDS" \
    --argjson outbounds "$OUTBOUNDS_JSON" \
    '{
      log: { loglevel: "warning" },
      inbounds: ($primary_inbounds + $extra_inbounds),
      outbounds: $outbounds,
      routing: {
        domainStrategy: "IPIfNonMatch",
        rules: [
          {
            type: "field",
            ip: ["geoip:private"],
            outboundTag: "block"
          }
        ]
      }
    }' > "$TMP_XRAY"

  info "Validating Xray config..."
  if ! $SUDO xray run -test -config "$TMP_XRAY" >/dev/null 2>&1; then
    $SUDO xray run -test -config "$TMP_XRAY" || true
    die "Xray config validation failed. Existing config was NOT modified."
  fi

  $SUDO install -m 644 "$TMP_XRAY" "$XRAY_CONFIG"
  ok "Xray config validated and installed."
fi

# Configure systemd boot ordering & reconnect hardening for WARP
if [[ "$ENABLE_WARP" == "true" ]]; then
  $SUDO install -d -m 755 /etc/systemd/system/xray.service.d
  $SUDO tee "$XRAY_WARP_DROPIN" > /dev/null <<EOF
[Unit]
After=network-online.target warp-svc.service
Wants=network-online.target warp-svc.service

[Service]
ExecStartPre=-/bin/bash -c 'for i in \$(seq 1 10); do /usr/bin/warp-cli --accept-tos connect >/dev/null 2>&1 && break; sleep 1; done'
EOF
  $SUDO systemctl daemon-reload
  ok "Configured xray.service with WARP boot-reconnect hardening."
else
  if [[ -f "$XRAY_WARP_DROPIN" ]]; then
    $SUDO rm -f "$XRAY_WARP_DROPIN"
    $SUDO systemctl daemon-reload
  fi
  if [[ "$CLI_ENABLE_WARP" == "false" || "$PREV_ENABLE_WARP" == "true" ]]; then
    if command -v warp-cli >/dev/null 2>&1; then
      $SUDO warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
    fi
    if systemctl list-unit-files 2>/dev/null | grep -q '^warp-svc.service'; then
      $SUDO systemctl disable --now warp-svc >/dev/null 2>&1 || true
      ok "Cloudflare WARP disconnected and warp-svc stopped/disabled."
    fi
  fi
fi

# Save settings for helpers, dashboard, and idempotent re-runs
mkdir -p "$STATE_DIR"
{
  printf 'CARRIER_PRESET=%q\n' "$CARRIER_PRESET"
  printf 'GREEN_ENGINE=%q\n' "$GREEN_ENGINE"
  printf 'PROFILE_NAME=%q\n' "$PROFILE_NAME"
  printf 'CF_DOMAIN=%q\n' "${CF_DOMAIN:-}"
  printf 'CF_EDGE_IP=%q\n' "${CF_EDGE_IP:-$SUGGESTED_EDGE_IP}"
  printf 'XHTTP_PATH=%q\n' "${XHTTP_PATH:-}"
  printf 'XRAY_PORT=%q\n' "$XRAY_PORT"
  printf 'ENABLE_WARP=%q\n' "$ENABLE_WARP"
  printf 'WARP_PORT=%q\n' "$WARP_PORT"
  printf 'ENABLE_CF_FIREWALL=%q\n' "$ENABLE_CF_FIREWALL"
} > "${STATE_DIR}/settings.env"

if [[ "$REAL_USER" != "root" ]]; then
  $SUDO chown -R "${REAL_USER}:${REAL_USER}" "$STATE_DIR" 2>/dev/null || true
fi
$SUDO install -m 644 "${STATE_DIR}/settings.env" "$XRAY_SETTINGS"

# ---------- 7. configure Nginx (CF CDN presets only) -------------------------
if [[ "$NEEDS_CF_CDN" == true ]]; then
  info "Configuring Nginx reverse proxy on port 443..."

  NGINX_VER="$(nginx -v 2>&1 | sed -n 's/.*nginx\/\([0-9.]*\).*/\1/p')"
  if [[ -n "$NGINX_VER" ]] && dpkg --compare-versions "$NGINX_VER" ge "1.25.1"; then
    HTTP2_LISTEN="listen 443 ssl;"
    HTTP2_DIRECTIVE="    http2 on;"
  else
    HTTP2_LISTEN="listen 443 ssl http2;"
    HTTP2_DIRECTIVE=""
  fi

  $SUDO rm -f /etc/nginx/sites-enabled/default

  $SUDO tee "$NGINX_SITE" > /dev/null <<EOF
server {
    ${HTTP2_LISTEN}
${HTTP2_DIRECTIVE}
    server_name ${CF_DOMAIN};

    ssl_certificate     ${CF_CERT};
    ssl_certificate_key ${CF_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;

    # Decoy response for random scanners/probes
    location / {
        return 404;
    }

    # XHTTP relay to local Xray-core
    location ^~ ${XHTTP_PATH} {
        proxy_pass http://127.0.0.1:${XRAY_PORT};
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_request_buffering off;
        client_max_body_size 0;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }
}
EOF

  $SUDO ln -sf "$NGINX_SITE" "$NGINX_LINK"
  $SUDO nginx -t || die "Nginx config test failed."
fi

# ---------- 8. enable TCP BBR ------------------------------------------------
info "Enabling TCP BBR..."
$SUDO tee /etc/sysctl.d/99-vless-bbr.conf > /dev/null <<EOF
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
$SUDO sysctl --system >/dev/null 2>&1 || warn "Could not reload sysctl (BBR may require kernel support)."
ok "TCP congestion control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'unknown')"

# ---------- 9. start services ------------------------------------------------
if [[ "$NEEDS_XRAY" == true || "$NEEDS_CF_CDN" == true ]]; then
  info "Starting services..."
  if [[ "$NEEDS_XRAY" == true ]]; then
    $SUDO systemctl enable xray >/dev/null 2>&1
    if [[ "$NEEDS_CF_CDN" == true || "$EXTRA_INBOUNDS" != "[]" ]]; then
      $SUDO systemctl restart xray
    fi
  fi
  if [[ "$NEEDS_CF_CDN" == true ]]; then
    $SUDO systemctl enable nginx >/dev/null 2>&1
    $SUDO systemctl restart nginx
  fi
  sleep 1

  if [[ "$NEEDS_XRAY" == true && ( "$NEEDS_CF_CDN" == true || "$EXTRA_INBOUNDS" != "[]" ) ]] && ! systemctl is-active --quiet xray; then
    $SUDO journalctl -u xray -n 40 --no-pager || true
    die "Xray failed to start."
  fi
  if [[ "$NEEDS_CF_CDN" == true ]] && ! systemctl is-active --quiet nginx; then
    $SUDO journalctl -u nginx -n 40 --no-pager || true
    die "Nginx failed to start."
  fi
  ok "Core services are running."
fi

# ---------- 10. install helper commands & dashboard --------------------------
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
fi

install_helper() {
  local script_name="$1"
  local bin_path="$2"
  local raw_url="https://raw.githubusercontent.com/poVvisal/kingstealth/main/${script_name}"

  if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/${script_name}" ]]; then
    $SUDO install -m 755 "${SCRIPT_DIR}/${script_name}" "$bin_path"
    ok "Installed helper: $bin_path"
  else
    local tmp_bin="${TMP_DIR}/${script_name}"
    if curl -fsSL "$raw_url" -o "$tmp_bin"; then
      $SUDO install -m 755 "$tmp_bin" "$bin_path"
      ok "Installed helper: $bin_path"
    else
      warn "Could not fetch ${script_name} from GitHub (skipping ${bin_path})."
    fi
  fi
}

install_helper "add-user.sh" "/usr/local/bin/vless-add-user"
install_helper "del-user.sh" "/usr/local/bin/vless-del-user"
install_helper "cf-firewall.sh" "/usr/local/bin/vless-cf-firewall"
install_helper "cf-ddns.sh" "/usr/local/bin/vless-cf-ddns"
install_helper "dns-tunnel.sh" "/usr/local/bin/vless-dns-tunnel"
install_helper "hysteria2.sh" "/usr/local/bin/vless-hysteria2"
install_helper "kingstealth.sh" "/usr/local/bin/kingstealth"

# ---------- 10b. optional Cloudflare UFW firewall lock -----------------------
if [[ "$NEEDS_CF_CDN" == true ]]; then
  if [[ "$ENABLE_CF_FIREWALL" == "true" ]]; then
    [[ -x "/usr/local/bin/vless-cf-firewall" ]] \
      || die "vless-cf-firewall helper could not be installed; cannot apply --cf-firewall."
    info "Applying Cloudflare-only UFW lock on TCP port 443..."
    $SUDO /usr/local/bin/vless-cf-firewall
  elif [[ "$CLI_ENABLE_CF_FIREWALL" == "false" || "$PREV_ENABLE_CF_FIREWALL" == "true" ]]; then
    if [[ -x "/usr/local/bin/vless-cf-firewall" ]]; then
      info "Removing Cloudflare-only UFW lock (--no-cf-firewall)..."
      $SUDO /usr/local/bin/vless-cf-firewall --reset
    fi
  fi
fi

# ---------- 10c. Green UDP-53 engine (Hysteria2 or Slipstream) ---------------
if [[ "$NEEDS_HYSTERIA2" == true ]]; then
  [[ -x "/usr/local/bin/vless-hysteria2" ]] \
    || die "vless-hysteria2 helper could not be installed."
  info "Setting up Green Hysteria2 (UDP 53 + Salamander)..."
  $SUDO /usr/local/bin/vless-hysteria2 --name "$PROFILE_NAME"
elif [[ "$NEEDS_SLIPSTREAM" == true ]]; then
  [[ -x "/usr/local/bin/vless-dns-tunnel" ]] \
    || die "vless-dns-tunnel helper could not be installed."
  info "Setting up Green Slipstream DNS Tunnel (UDP 53)..."
  $SUDO /usr/local/bin/vless-dns-tunnel --domain "$DNS_TUNNEL_DOMAIN"
fi

# ---------- 10d. optional Cloudflare Auto-DDNS -------------------------------
if [[ "$ENABLE_DDNS" == "true" ]]; then
  if [[ -x "/usr/local/bin/vless-cf-ddns" ]]; then
    $SUDO /usr/local/bin/vless-cf-ddns || warn "Auto-DDNS setup skipped/failed (you can retry anytime inside 'kingstealth')."
  fi
fi

# ---------- 11. summary ------------------------------------------------------
PUBIP="$(curl -4 -s --max-time 5 https://api.ipify.org || echo "YOUR_VPS_IP")"

echo
echo "=============================================================="
echo -e "${GREEN}${BOLD} kingstealth Setup Complete (${CARRIER_PRESET} / ${PROFILE_NAME})${NC}"
echo "=============================================================="
echo " Origin public IP : ${PUBIP}"
if [[ "$ENABLE_WARP" == "true" ]]; then
  echo " Outbound egress  : Cloudflare WARP (127.0.0.1:${WARP_PORT} -> ${WARP_IP})"
else
  echo " Outbound egress  : Direct (${PUBIP})"
fi

if [[ "$NEEDS_CF_CDN" == true ]]; then
  ENCODED_PATH="$(printf '%s' "$XHTTP_PATH" | jq -sRr @uri)"
  PRIMARY_REMARK="${PRIMARY_LABEL:-$PROFILE_NAME}"
  ENCODED_REMARK="$(printf '%s' "$PRIMARY_REMARK" | jq -sRr @uri)"
  VLESS_URL="vless://${PRIMARY_UUID}@${CF_EDGE_IP}:443?encryption=none&security=tls&sni=${CF_DOMAIN}&fp=chrome&alpn=h2&type=xhttp&host=${CF_DOMAIN}&path=${ENCODED_PATH}&mode=packet-up#${ENCODED_REMARK}"

  if [[ "$ENABLE_CF_FIREWALL" == "true" ]]; then
    echo " CF Firewall (UFW): Enabled (TCP 443 locked to Cloudflare IPs, weekly sync)"
  else
    echo " CF Firewall (UFW): Not enabled (enable anytime in 'kingstealth')"
  fi
  echo " Nginx TLS port   : 443 (Full Strict / CF Origin Cert)"
  echo " XHTTP path       : ${XHTTP_PATH}"
  echo " Primary UUID     : ${PRIMARY_UUID}"
  echo
  echo "------------------------- CLIENT -----------------------------"
  echo " Name     : ${PRIMARY_REMARK}"
  echo " Address  : ${CF_EDGE_IP} (Cloudflare Edge IP)"
  echo " Port     : 443"
  echo " Protocol : VLESS (XHTTP / packet-up)"
  echo " TLS/SNI  : tls / ${CF_DOMAIN} (uTLS: chrome, ALPN: h2)"
  echo
  echo " Import URL:"
  echo -e "${YELLOW}${VLESS_URL}${NC}"
  echo
  if command -v qrencode >/dev/null 2>&1; then
    echo " QR Code:"
    qrencode -t ANSIUTF8 "$VLESS_URL"
    echo
  fi
fi

echo "------------------------- NEXT STEPS -------------------------"
echo -e " Run ${CYAN}${BOLD}kingstealth${NC} anytime in SSH/EC2 terminal to open the dashboard!"
if [[ "$NEEDS_CF_CDN" == true ]]; then
  echo " - Cloudflare SSL/TLS -> Overview -> Full (Strict)."
  echo " - Cloudflare DNS -> A record (${CF_DOMAIN} -> ${PUBIP}) Proxied ON."
  echo " - AWS Security Group -> Allow TCP 443; keep port 80 closed."
fi
if [[ "$NEEDS_HYSTERIA2" == true ]]; then
  echo " - Green Hysteria2 -> Ensure AWS SG UDP 53 is open; import the hysteria2:// link above."
elif [[ "$NEEDS_SLIPSTREAM" == true ]]; then
  echo " - Green Slipstream -> Ensure CF DNS-only A+NS records & AWS SG UDP 53 are open."
fi
echo "=============================================================="

if [[ "$INTERACTIVE" == true && -x "/usr/local/bin/kingstealth" ]]; then
  echo
  if ask_yes_no "Open the kingstealth dashboard now?" "y"; then
    exec /usr/local/bin/kingstealth
  fi
fi
