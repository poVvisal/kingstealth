#!/usr/bin/env bash
# =============================================================================
#  add-user.sh (installed as /usr/local/bin/vless-add-user)
#  Adds a new VLESS client UUID to Xray-core and prints the XHTTP+TLS link & QR.
#
#  Usage:
#    vless-add-user [label]
#    CF_EDGE_IP=104.16.125.32 vless-add-user alice
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [label]

Generate a new VLESS UUID, add it to Xray-core, validate & restart Xray, and
print the vless:// XHTTP+TLS import link + QR code.

Arguments:
  label          Optional user label (e.g., alice). Stored as "email" in Xray
                 config and used as the link title (#<label>, or your saved
                 PROFILE_NAME when unlabeled).

Environment overrides:
  CF_DOMAIN      Override Cloudflare domain / SNI / Host header.
  CF_EDGE_IP     Override Cloudflare Edge IP (e.g., 104.16.125.32).
  XHTTP_PATH     Override XHTTP path.
EOF
}

USER_LABEL=""
if [[ $# -gt 0 ]]; then
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -*) die "Unknown option: $1 (use --help for usage)" ;;
    *) USER_LABEL="$1" ;;
  esac
fi
[[ $# -le 1 ]] || die "Too many arguments. Usage: $(basename "$0") [label]"

OVERRIDE_CF_DOMAIN="${CF_DOMAIN:-}"
OVERRIDE_CF_EDGE_IP="${CF_EDGE_IP:-}"
OVERRIDE_XHTTP_PATH="${XHTTP_PATH:-}"

SUDO=""
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

for cmd in jq uuidgen xray systemctl; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '$cmd' not found."
done

XRAY_CONFIG="/usr/local/etc/xray/config.json"
[[ -f "$XRAY_CONFIG" ]] || die "Xray config not found at $XRAY_CONFIG. Run setup.sh first."

SETTINGS_CANDIDATES=(
  "/usr/local/etc/xray/settings.env"
  "${HOME}/.vless-config/settings.env"
)
if [[ -n "${SUDO_USER:-}" ]]; then
  SUDO_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6 || true)"
  [[ -n "$SUDO_HOME" ]] && SETTINGS_CANDIDATES+=("${SUDO_HOME}/.vless-config/settings.env")
fi
SETTINGS_CANDIDATES+=("/home/ubuntu/.vless-config/settings.env")

for candidate in "${SETTINGS_CANDIDATES[@]}"; do
  if [[ -r "$candidate" ]]; then
    # shellcheck disable=SC1090
    source "$candidate"
    break
  fi
done

[[ -n "$OVERRIDE_CF_DOMAIN" ]]  && CF_DOMAIN="$OVERRIDE_CF_DOMAIN"
[[ -n "$OVERRIDE_CF_EDGE_IP" ]] && CF_EDGE_IP="$OVERRIDE_CF_EDGE_IP"
[[ -n "$OVERRIDE_XHTTP_PATH" ]] && XHTTP_PATH="$OVERRIDE_XHTTP_PATH"

if [[ "$($SUDO jq -r '.inbounds[0].protocol // empty' "$XRAY_CONFIG")" != "vless" ]]; then
  die "No VLESS+XHTTP inbound found in $XRAY_CONFIG (Smart-only mode?). Run setup.sh with a Cloudflare CDN preset first."
fi

if [[ -z "${XHTTP_PATH:-}" ]]; then
  XHTTP_PATH="$($SUDO jq -r '.inbounds[0].streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG")"
fi
[[ -n "${XHTTP_PATH:-}" ]] || die "Could not determine XHTTP_PATH from settings or config."
[[ "$XHTTP_PATH" == /* ]] || XHTTP_PATH="/$XHTTP_PATH"

if [[ -z "${CF_DOMAIN:-}" && -t 0 ]]; then
  read -rp "Enter your Cloudflare Domain (e.g., kingczin.me): " CF_DOMAIN
fi
[[ -n "${CF_DOMAIN:-}" ]] || die "CF_DOMAIN is not set. Pass CF_DOMAIN=... or run setup.sh first."

if [[ -z "${CF_EDGE_IP:-}" ]]; then
  if [[ -t 0 ]]; then
    read -rp "Enter Cloudflare Edge IP [default: 172.64.151.167]: " CF_EDGE_IP
  fi
  CF_EDGE_IP="${CF_EDGE_IP:-172.64.151.167}"
fi

DEFAULT_REMARK="${PROFILE_NAME:-KingStealth}"
if [[ -z "$USER_LABEL" && -t 0 ]]; then
  read -rp "Enter user/profile name [default: ${DEFAULT_REMARK}]: " USER_LABEL
fi

if [[ -n "$USER_LABEL" ]]; then
  if $SUDO jq -e --arg label "$USER_LABEL" '.inbounds[0].settings.clients[] | select(.email == $label)' "$XRAY_CONFIG" >/dev/null 2>&1; then
    die "A user with label '$USER_LABEL' already exists. Choose a different label."
  fi
fi

NEW_UUID="$(uuidgen)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TMP_CONFIG="${TMP_DIR}/config.json"

if [[ -n "$USER_LABEL" ]]; then
  $SUDO jq --arg id "$NEW_UUID" --arg email "$USER_LABEL" \
    '.inbounds[0].settings.clients += [{"id": $id, "flow": "", "email": $email}]' \
    "$XRAY_CONFIG" > "$TMP_CONFIG"
  REMARK="${USER_LABEL}"
else
  $SUDO jq --arg id "$NEW_UUID" \
    '.inbounds[0].settings.clients += [{"id": $id, "flow": ""}]' \
    "$XRAY_CONFIG" > "$TMP_CONFIG"
  REMARK="${DEFAULT_REMARK}"
fi

info "Validating updated Xray config..."
if ! $SUDO xray run -test -config "$TMP_CONFIG" >/dev/null 2>&1; then
  $SUDO xray run -test -config "$TMP_CONFIG" || true
  die "Updated Xray config failed validation. Existing config was NOT modified."
fi

$SUDO install -m 644 "$TMP_CONFIG" "$XRAY_CONFIG"
ok "Added UUID to $XRAY_CONFIG."

info "Restarting Xray service..."
$SUDO systemctl restart xray
sleep 1

if ! systemctl is-active --quiet xray; then
  $SUDO journalctl -u xray -n 40 --no-pager || true
  die "Xray failed to restart."
fi
ok "Xray is running."

ENCODED_PATH="$(printf '%s' "$XHTTP_PATH" | jq -sRr @uri)"
ENCODED_REMARK="$(printf '%s' "$REMARK" | jq -sRr @uri)"
VLESS_URL="vless://${NEW_UUID}@${CF_EDGE_IP}:443?encryption=none&security=tls&sni=${CF_DOMAIN}&fp=chrome&alpn=h2&type=xhttp&host=${CF_DOMAIN}&path=${ENCODED_PATH}&mode=packet-up#${ENCODED_REMARK}"

echo
echo "=============================================================="
echo -e "${GREEN} New VLESS User Added${NC}"
echo "=============================================================="
[[ -n "$USER_LABEL" ]] && echo " Label    : ${USER_LABEL}"
echo " UUID     : ${NEW_UUID}"
echo " Address  : ${CF_EDGE_IP}:443 (Cloudflare Edge IP)"
echo " SNI/Host : ${CF_DOMAIN}"
echo " Path     : ${XHTTP_PATH} (xhttp / packet-up)"
echo
echo " Import URL:"
echo -e "${YELLOW}${VLESS_URL}${NC}"
echo
if command -v qrencode >/dev/null 2>&1; then
  echo " QR Code:"
  qrencode -t ANSIUTF8 "$VLESS_URL"
  echo
else
  warn "Install 'qrencode' to display a QR code."
  echo
fi
echo "=============================================================="
