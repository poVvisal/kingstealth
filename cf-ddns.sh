#!/usr/bin/env bash
# =============================================================================
#  cf-ddns.sh (installed as /usr/local/bin/vless-cf-ddns)
#  Automatically updates Cloudflare DNS A record(s) with the EC2 instance's
#  current public IPv4 on boot and every 10 minutes — keeps kingstealth working
#  even after AWS EC2 Stop/Start changes the public IP.
#
#  Usage:
#    vless-cf-ddns [--token <cf_api_token>] [--domain <fqdn>] [--ns-domain <fqdn>]
#    vless-cf-ddns --sync
#    vless-cf-ddns --status
#    vless-cf-ddns --remove
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

BIN_PATH="/usr/local/bin/vless-cf-ddns"
RAW_URL="https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-ddns.sh"
DDNS_ENV="/usr/local/etc/xray/cf-ddns.env"
XRAY_SETTINGS="/usr/local/etc/xray/settings.env"
SLIPSTREAM_ENV="/etc/slipstream/dns-tunnel.env"
SERVICE_UNIT="/etc/systemd/system/kingstealth-ddns.service"
TIMER_UNIT="/etc/systemd/system/kingstealth-ddns.timer"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Automatically update Cloudflare A record(s) with your EC2 public IPv4 on boot
and every 10 minutes (ideal when stopping/starting EC2 without an Elastic IP).

Modes:
  (default)             Configure token/domains, sync immediately, and enable
                        boot service + 10-minute timer.
  --sync                Run a one-shot DNS check/update using saved config.
  --status              Show saved DDNS config, timer status, and last sync.
  --remove              Disable timer/service and delete saved token & helper.

Options:
  --token <token>       Cloudflare API Token (scoped to Zone:DNS:Edit).
  --domain <fqdn>       Proxied Cloudflare domain A record (default: CF_DOMAIN).
  --ns-domain <fqdn>    DNS-only NS host A record (default: ns.<base> if Slipstream is set).
  -h, --help            Show this help message.

Environment overrides:
  CF_API_TOKEN          Same as --token.
  DDNS_CF_DOMAIN        Same as --domain.
  DDNS_NS_DOMAIN        Same as --ns-domain.
EOF
}

MODE="apply"
CLI_TOKEN=""
CLI_DOMAIN=""
CLI_NS_DOMAIN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sync)
      MODE="sync"
      shift
      ;;
    --status)
      MODE="status"
      shift
      ;;
    --remove|--reset)
      MODE="remove"
      shift
      ;;
    --token)
      [[ $# -ge 2 ]] || die "--token requires an argument."
      CLI_TOKEN="$2"
      shift 2
      ;;
    --token=*)
      CLI_TOKEN="${1#*=}"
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
    --ns-domain)
      [[ $# -ge 2 ]] || die "--ns-domain requires an argument."
      CLI_NS_DOMAIN="$2"
      shift 2
      ;;
    --ns-domain=*)
      CLI_NS_DOMAIN="${1#*=}"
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

# Preserve env overrides before loading saved files
OVERRIDE_TOKEN="${CF_API_TOKEN:-}"
OVERRIDE_DOMAIN="${DDNS_CF_DOMAIN:-}"
OVERRIDE_NS_DOMAIN="${DDNS_NS_DOMAIN:-}"

CF_DOMAIN=""
DNS_TUNNEL_DOMAIN=""
if [[ -r "$XRAY_SETTINGS" ]]; then
  # shellcheck disable=SC1090
  source "$XRAY_SETTINGS"
fi
if [[ -r "$SLIPSTREAM_ENV" ]]; then
  # shellcheck disable=SC1090
  source "$SLIPSTREAM_ENV"
fi
if [[ -r "$DDNS_ENV" ]]; then
  # shellcheck disable=SC1090
  source "$DDNS_ENV"
fi

[[ -n "$OVERRIDE_TOKEN" ]]     && CF_API_TOKEN="$OVERRIDE_TOKEN"
[[ -n "$OVERRIDE_DOMAIN" ]]    && DDNS_CF_DOMAIN="$OVERRIDE_DOMAIN"
[[ -n "$OVERRIDE_NS_DOMAIN" ]] && DDNS_NS_DOMAIN="$OVERRIDE_NS_DOMAIN"

[[ -n "$CLI_TOKEN" ]]     && CF_API_TOKEN="$CLI_TOKEN"
[[ -n "$CLI_DOMAIN" ]]    && DDNS_CF_DOMAIN="$CLI_DOMAIN"
[[ -n "$CLI_NS_DOMAIN" ]] && DDNS_NS_DOMAIN="$CLI_NS_DOMAIN"

# Default target domains from kingstealth settings
if [[ -z "${DDNS_CF_DOMAIN:-}" && -n "${CF_DOMAIN:-}" ]]; then
  DDNS_CF_DOMAIN="$CF_DOMAIN"
fi
if [[ -z "${DDNS_NS_DOMAIN:-}" && -n "${DNS_TUNNEL_DOMAIN:-}" ]]; then
  DDNS_NS_DOMAIN="ns.${DNS_TUNNEL_DOMAIN#*.}"
fi

# ---------- helpers ----------------------------------------------------------
get_public_ipv4() {
  local ip=""
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ip="$(curl -4 -fsSL --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

cf_api() {
  local method="$1"
  local endpoint="$2"
  local data="${3:-}"
  if [[ -n "$data" ]]; then
    curl -fsSL --max-time 15 -X "$method" \
      "https://api.cloudflare.com/client/v4${endpoint}" \
      -H "Authorization: Bearer ${CF_API_TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$data"
  else
    curl -fsSL --max-time 15 -X "$method" \
      "https://api.cloudflare.com/client/v4${endpoint}" \
      -H "Authorization: Bearer ${CF_API_TOKEN}" \
      -H "Content-Type: application/json"
  fi
}

find_zone_id() {
  local fqdn="$1"
  local candidate="$fqdn"
  local resp zone_id
  while [[ "$candidate" == *.* ]]; do
    resp="$(cf_api GET "/zones?name=${candidate}&status=active" 2>/dev/null || true)"
    zone_id="$(printf '%s' "$resp" | jq -r '.result[0].id // empty' 2>/dev/null || true)"
    if [[ -n "$zone_id" ]]; then
      printf '%s' "$zone_id"
      return 0
    fi
    candidate="${candidate#*.}"
  done
  return 1
}

sync_record() {
  local fqdn="$1"
  local default_proxied="$2"
  local pub_ip="$3"

  local zone_id
  zone_id="$(find_zone_id "$fqdn")" || die "Could not find an active Cloudflare zone for '${fqdn}'. Check your API token permissions (Zone:Read + Zone:DNS:Edit)."

  local list_resp rec_id rec_ip rec_proxied rec_ttl
  list_resp="$(cf_api GET "/zones/${zone_id}/dns_records?type=A&name=${fqdn}")" \
    || die "Cloudflare API query failed for ${fqdn}."

  if [[ "$(printf '%s' "$list_resp" | jq -r '.success')" != "true" ]]; then
    die "Cloudflare API error for ${fqdn}: $(printf '%s' "$list_resp" | jq -c '.errors')"
  fi

  rec_id="$(printf '%s' "$list_resp" | jq -r '.result[0].id // empty')"
  rec_ip="$(printf '%s' "$list_resp" | jq -r '.result[0].content // empty')"
  rec_proxied="$(printf '%s' "$list_resp" | jq -r '.result[0].proxied // empty')"
  rec_ttl="$(printf '%s' "$list_resp" | jq -r '.result[0].ttl // 1')"

  if [[ -n "$rec_id" && "$rec_ip" == "$pub_ip" ]]; then
    ok "DNS A ${fqdn} already points to ${pub_ip} (no change needed)."
    return 0
  fi

  local payload resp
  if [[ -n "$rec_id" ]]; then
    local use_proxied="${rec_proxied:-$default_proxied}"
    payload="$(jq -nc \
      --arg name "$fqdn" \
      --arg content "$pub_ip" \
      --argjson proxied "$use_proxied" \
      --argjson ttl "$rec_ttl" \
      '{type: "A", name: $name, content: $content, ttl: $ttl, proxied: $proxied}')"
    resp="$(cf_api PUT "/zones/${zone_id}/dns_records/${rec_id}" "$payload")" \
      || die "Failed to update A record for ${fqdn}."
    [[ "$(printf '%s' "$resp" | jq -r '.success')" == "true" ]] \
      || die "Cloudflare update failed for ${fqdn}: $(printf '%s' "$resp" | jq -c '.errors')"
    ok "Updated DNS A ${fqdn}: ${rec_ip} -> ${pub_ip} (proxied=${use_proxied})."
  else
    payload="$(jq -nc \
      --arg name "$fqdn" \
      --arg content "$pub_ip" \
      --argjson proxied "$default_proxied" \
      '{type: "A", name: $name, content: $content, ttl: 1, proxied: $proxied}')"
    resp="$(cf_api POST "/zones/${zone_id}/dns_records" "$payload")" \
      || die "Failed to create A record for ${fqdn}."
    [[ "$(printf '%s' "$resp" | jq -r '.success')" == "true" ]] \
      || die "Cloudflare create failed for ${fqdn}: $(printf '%s' "$resp" | jq -c '.errors')"
    ok "Created DNS A ${fqdn} -> ${pub_ip} (proxied=${default_proxied})."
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
    local tmp_bin="${TMP_DIR}/cf-ddns.sh"
    if curl -fsSL "$RAW_URL" -o "$tmp_bin"; then
      $SUDO install -m 755 "$tmp_bin" "$BIN_PATH"
      ok "Installed helper: $BIN_PATH"
    else
      warn "Could not fetch cf-ddns.sh from GitHub (skipping ${BIN_PATH})."
    fi
  fi
}

install_units() {
  command -v systemctl >/dev/null 2>&1 || { warn "systemctl not found; skipping boot service/timer."; return 0; }
  install_self_helper

  $SUDO tee "$SERVICE_UNIT" >/dev/null <<EOF
[Unit]
Description=Sync EC2 public IPv4 to Cloudflare DNS (kingstealth)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${BIN_PATH} --sync

[Install]
WantedBy=multi-user.target
EOF

  $SUDO tee "$TIMER_UNIT" >/dev/null <<EOF
[Unit]
Description=Periodic Cloudflare Auto-DDNS check (kingstealth)

[Timer]
OnBootSec=30s
OnUnitActiveSec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF

  $SUDO systemctl daemon-reload
  $SUDO systemctl enable kingstealth-ddns.service >/dev/null 2>&1
  $SUDO systemctl enable --now kingstealth-ddns.timer >/dev/null 2>&1
  ok "Enabled kingstealth-ddns.service (on boot) + kingstealth-ddns.timer (every 10m)."
}

# ---------- --status ---------------------------------------------------------
if [[ "$MODE" == "status" ]]; then
  echo "=============================================================="
  echo -e "${CYAN} Cloudflare Auto-DDNS Status${NC}"
  echo "=============================================================="
  if [[ -r "$DDNS_ENV" ]]; then
    echo " Config file     : ${DDNS_ENV} (present)"
  else
    echo " Config file     : not configured"
  fi
  echo " Proxied A record: ${DDNS_CF_DOMAIN:-none}"
  echo " NS A record     : ${DDNS_NS_DOMAIN:-none}"
  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^kingstealth-ddns.timer'; then
    T_STATE="$(systemctl is-active kingstealth-ddns.timer 2>/dev/null || echo 'inactive')"
    NEXT_RUN="$(systemctl list-timers kingstealth-ddns.timer --no-pager --no-legend 2>/dev/null | awk '{print $1, $2, $3}' || true)"
    echo " Auto-DDNS timer : ${T_STATE}${NEXT_RUN:+ (next: ${NEXT_RUN})}"
  else
    echo " Auto-DDNS timer : not installed"
  fi
  echo "=============================================================="
  exit 0
fi

# ---------- --remove ---------------------------------------------------------
if [[ "$MODE" == "remove" ]]; then
  info "Removing Cloudflare Auto-DDNS..."
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl disable --now kingstealth-ddns.timer >/dev/null 2>&1 || true
    $SUDO systemctl disable kingstealth-ddns.service >/dev/null 2>&1 || true
  fi
  $SUDO rm -f "$SERVICE_UNIT" "$TIMER_UNIT" "$DDNS_ENV"
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl daemon-reload || true
    $SUDO systemctl reset-failed kingstealth-ddns.service kingstealth-ddns.timer 2>/dev/null || true
  fi
  ok "Cloudflare Auto-DDNS removed."
  exit 0
fi

# ---------- apply / --sync ---------------------------------------------------
for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '${cmd}' not found."
done

if [[ "$MODE" == "apply" ]]; then
  if [[ -z "${CF_API_TOKEN:-}" ]]; then
    if [[ -t 0 ]]; then
      echo
      info "Create a scoped token in Cloudflare Dashboard -> My Profile -> API Tokens"
      info "  Template: 'Edit zone DNS' (Zone:Read + Zone:DNS:Edit for your domain only)"
      read -rsp "Paste Cloudflare API Token (hidden): " CF_API_TOKEN
      echo
    fi
  fi
  [[ -n "${CF_API_TOKEN:-}" ]] || die "CF_API_TOKEN is required (pass --token <token>)."

  if [[ -z "${DDNS_CF_DOMAIN:-}" && -z "${DDNS_NS_DOMAIN:-}" ]]; then
    if [[ -t 0 ]]; then
      read -rp "Enter Cloudflare Domain A record to auto-update (e.g., kst.kingczin.me): " DDNS_CF_DOMAIN
    fi
  fi
  [[ -n "${DDNS_CF_DOMAIN:-}" || -n "${DDNS_NS_DOMAIN:-}" ]] \
    || die "No domain configured for DDNS (pass --domain or --ns-domain)."
else
  [[ -n "${CF_API_TOKEN:-}" ]] || die "CF_API_TOKEN not configured in ${DDNS_ENV}."
  [[ -n "${DDNS_CF_DOMAIN:-}" || -n "${DDNS_NS_DOMAIN:-}" ]] || die "No DDNS domain configured in ${DDNS_ENV}."
fi

PUB_IP="$(get_public_ipv4)" || die "Failed to determine EC2 public IPv4."
info "Current EC2 public IPv4: ${PUB_IP}"

if [[ -n "${DDNS_CF_DOMAIN:-}" ]]; then
  sync_record "$DDNS_CF_DOMAIN" "true" "$PUB_IP"
fi
if [[ -n "${DDNS_NS_DOMAIN:-}" && "${DDNS_NS_DOMAIN}" != "${DDNS_CF_DOMAIN:-}" ]]; then
  sync_record "$DDNS_NS_DOMAIN" "false" "$PUB_IP"
fi

if [[ "$MODE" == "apply" ]]; then
  $SUDO install -d -m 755 /usr/local/etc/xray
  TMP_ENV="${TMP_DIR}/cf-ddns.env"
  {
    printf 'CF_API_TOKEN=%q\n' "$CF_API_TOKEN"
    printf 'DDNS_CF_DOMAIN=%q\n' "${DDNS_CF_DOMAIN:-}"
    printf 'DDNS_NS_DOMAIN=%q\n' "${DDNS_NS_DOMAIN:-}"
  } > "$TMP_ENV"
  $SUDO install -m 600 "$TMP_ENV" "$DDNS_ENV"
  install_units
fi
