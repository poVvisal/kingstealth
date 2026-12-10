#!/usr/bin/env bash
# =============================================================================
#  del-user.sh (installed as /usr/local/bin/vless-del-user)
#  Lists, exports VLESS links for, or removes VLESS client UUIDs in Xray-core.
#
#  Usage:
#    vless-del-user --list
#    vless-del-user --links
#    vless-del-user <label|uuid> [-y|--yes] [--force]
#    CF_EDGE_IP=104.16.125.32 vless-del-user --links
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage:
  $(basename "$0") --list
  $(basename "$0") --links
  $(basename "$0") <label|uuid> [-y|--yes] [--force]

Manage existing VLESS users in Xray-core.

Options:
  -l, --list     List all configured users (label and UUID).
      --links    Print vless:// import URLs for all configured users.
                 Uses #<label> as the link title (or your saved PROFILE_NAME).
      --qr       Also print terminal QR codes when used with --links.
  -y, --yes      Skip confirmation prompt when deleting a user.
      --force    Allow deleting the last remaining user.
  -h, --help     Show this help message.

Environment overrides (used with --links):
  CF_DOMAIN      Override Cloudflare domain / SNI / Host header.
  CF_EDGE_IP     Override Cloudflare Edge IP (e.g., 104.16.125.32).
  XHTTP_PATH     Override XHTTP path.
EOF
}

MODE=""
TARGET=""
AUTO_YES=false
FORCE=false
SHOW_QR=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -l|--list)
      [[ -z "$MODE" || "$MODE" == "list" ]] || die "Cannot combine --list with --${MODE}."
      MODE="list"
      shift
      ;;
    --links)
      [[ -z "$MODE" || "$MODE" == "links" ]] || die "Cannot combine --links with --${MODE}."
      MODE="links"
      shift
      ;;
    --qr)
      SHOW_QR=true
      shift
      ;;
    -y|--yes)
      AUTO_YES=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      die "Unknown option: $1 (use --help for usage)"
      ;;
    *)
      [[ -z "$TARGET" ]] || die "Too many arguments. Use --help for usage."
      TARGET="$1"
      shift
      ;;
  esac
done

if [[ -n "$MODE" && -n "$TARGET" ]]; then
  die "Cannot pass a user target together with --${MODE}."
fi

if [[ -z "$MODE" && -z "$TARGET" ]]; then
  usage
  exit 1
fi

OVERRIDE_CF_DOMAIN="${CF_DOMAIN:-}"
OVERRIDE_CF_EDGE_IP="${CF_EDGE_IP:-}"
OVERRIDE_XHTTP_PATH="${XHTTP_PATH:-}"

SUDO=""
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

command -v jq >/dev/null 2>&1 || die "Required command 'jq' not found."

XRAY_CONFIG="/usr/local/etc/xray/config.json"
[[ -f "$XRAY_CONFIG" ]] || die "Xray config not found at $XRAY_CONFIG. Run setup.sh first."

load_settings() {
  local settings_candidates=(
    "/usr/local/etc/xray/settings.env"
    "${HOME}/.vless-config/settings.env"
  )
  if [[ -n "${SUDO_USER:-}" ]]; then
    local sudo_home
    sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6 || true)"
    [[ -n "$sudo_home" ]] && settings_candidates+=("${sudo_home}/.vless-config/settings.env")
  fi
  settings_candidates+=("/home/ubuntu/.vless-config/settings.env")

  local candidate
  for candidate in "${settings_candidates[@]}"; do
    if [[ -r "$candidate" ]]; then
      # shellcheck disable=SC1090
      source "$candidate"
      break
    fi
  done

  [[ -n "$OVERRIDE_CF_DOMAIN" ]]  && CF_DOMAIN="$OVERRIDE_CF_DOMAIN"
  [[ -n "$OVERRIDE_CF_EDGE_IP" ]] && CF_EDGE_IP="$OVERRIDE_CF_EDGE_IP"
  [[ -n "$OVERRIDE_XHTTP_PATH" ]] && XHTTP_PATH="$OVERRIDE_XHTTP_PATH"

  if [[ -z "${XHTTP_PATH:-}" ]]; then
    XHTTP_PATH="$($SUDO jq -r '.inbounds[0].streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG")"
  fi
  [[ -n "${XHTTP_PATH:-}" ]] || die "Could not determine XHTTP_PATH from settings or config."
  [[ "$XHTTP_PATH" == /* ]] || XHTTP_PATH="/$XHTTP_PATH"

  if [[ -z "${CF_DOMAIN:-}" && -t 0 ]]; then
    read -rp "Enter your Cloudflare Domain (e.g., kst.kingczin.me): " CF_DOMAIN
  fi
  [[ -n "${CF_DOMAIN:-}" ]] || die "CF_DOMAIN is not set. Pass CF_DOMAIN=... or run setup.sh first."

  if [[ -z "${CF_EDGE_IP:-}" ]]; then
    if [[ -t 0 ]]; then
      read -rp "Enter Cloudflare Edge IP [default: 172.64.151.167]: " CF_EDGE_IP
    fi
    CF_EDGE_IP="${CF_EDGE_IP:-172.64.151.167}"
  fi
}

CLIENTS_JSON="$($SUDO jq -c '.inbounds[0].settings.clients // []' "$XRAY_CONFIG")"
CLIENT_COUNT="$(printf '%s' "$CLIENTS_JSON" | jq 'length')"

# ---------- --list -----------------------------------------------------------
if [[ "$MODE" == "list" ]]; then
  if [[ "$CLIENT_COUNT" -eq 0 ]]; then
    warn "No VLESS users configured in $XRAY_CONFIG."
    exit 0
  fi

  echo
  printf "%-4s %-24s %s\n" "#" "LABEL" "UUID"
  printf "%-4s %-24s %s\n" "---" "------------------------" "------------------------------------"
  idx=0
  while IFS=$'\t' read -r uuid label; do
    idx=$((idx + 1))
    display_label="${label:-"(unlabeled)"}"
    printf "%-4s %-24s %s\n" "$idx" "$display_label" "$uuid"
  done < <(printf '%s' "$CLIENTS_JSON" | jq -r '.[] | [.id, (.email // "")] | @tsv')
  echo
  echo "Total users: ${CLIENT_COUNT}"
  exit 0
fi

# ---------- --links ----------------------------------------------------------
if [[ "$MODE" == "links" ]]; then
  if [[ "$CLIENT_COUNT" -eq 0 ]]; then
    warn "No VLESS users configured in $XRAY_CONFIG."
    exit 0
  fi

  load_settings
  ENCODED_PATH="$(printf '%s' "$XHTTP_PATH" | jq -sRr @uri)"
  DEFAULT_REMARK="${PROFILE_NAME:-KingStealth}"

  while IFS=$'\t' read -r uuid label; do
    remark="${label:-$DEFAULT_REMARK}"
    encoded_remark="$(printf '%s' "$remark" | jq -sRr @uri)"
    vless_url="vless://${uuid}@${CF_EDGE_IP}:443?encryption=none&security=tls&sni=${CF_DOMAIN}&fp=chrome&alpn=h2&type=xhttp&host=${CF_DOMAIN}&path=${ENCODED_PATH}&mode=packet-up#${encoded_remark}"
    if [[ "$SHOW_QR" == true ]]; then
      echo -e "${CYAN}--- ${remark} (${CF_EDGE_IP}) ---${NC}"
      echo -e "${YELLOW}${vless_url}${NC}"
      if command -v qrencode >/dev/null 2>&1; then
        qrencode -t ANSIUTF8 "$vless_url"
      fi
      echo
    else
      echo "${vless_url}"
    fi
  done < <(printf '%s' "$CLIENTS_JSON" | jq -r '.[] | [.id, (.email // "")] | @tsv')
  exit 0
fi

# ---------- delete user by label or UUID -------------------------------------
for cmd in xray systemctl; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '$cmd' not found."
done

MATCHES_JSON="$(printf '%s' "$CLIENTS_JSON" | jq -c --arg t "$TARGET" '[.[] | select(.id == $t or (.email // "") == $t)]')"
MATCH_COUNT="$(printf '%s' "$MATCHES_JSON" | jq 'length')"

if [[ "$MATCH_COUNT" -eq 0 ]]; then
  die "No user found matching '${TARGET}'. Run '$(basename "$0") --list' to see configured users."
fi

if [[ "$MATCH_COUNT" -gt 1 ]]; then
  warn "Multiple users match '${TARGET}':"
  printf '%s' "$MATCHES_JSON" | jq -r '.[] | "  - \(.email // "(unlabeled)")  \(.id)"' >&2
  die "Specify the exact UUID to delete."
fi

MATCH_UUID="$(printf '%s' "$MATCHES_JSON" | jq -r '.[0].id')"
MATCH_LABEL="$(printf '%s' "$MATCHES_JSON" | jq -r '.[0].email // empty')"
REMAINING_COUNT=$((CLIENT_COUNT - MATCH_COUNT))

if [[ "$REMAINING_COUNT" -eq 0 && "$FORCE" != true ]]; then
  die "Refusing to delete the last remaining user (${MATCH_LABEL:-unlabeled} / ${MATCH_UUID}). Re-run with --force to override."
fi

if [[ "$AUTO_YES" != true ]]; then
  echo "User to delete:"
  echo "  Label : ${MATCH_LABEL:-"(unlabeled)"}"
  echo "  UUID  : ${MATCH_UUID}"
  if [[ "$REMAINING_COUNT" -eq 0 ]]; then
    warn "This is the LAST remaining user in Xray config (--force set)."
  fi
  if [[ -t 0 ]]; then
    read -rp "Delete this user? [y/N] " ans || die "Deletion aborted."
    [[ "$ans" =~ ^[Yy]$ ]] || die "Deletion aborted."
  else
    die "Non-interactive shell detected. Re-run with -y/--yes to confirm deletion."
  fi
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TMP_CONFIG="${TMP_DIR}/config.json"

$SUDO jq --arg id "$MATCH_UUID" \
  '.inbounds[0].settings.clients |= map(select(.id != $id))' \
  "$XRAY_CONFIG" > "$TMP_CONFIG"

info "Validating updated Xray config..."
if ! $SUDO xray run -test -config "$TMP_CONFIG" >/dev/null 2>&1; then
  $SUDO xray run -test -config "$TMP_CONFIG" || true
  die "Updated Xray config failed validation. Existing config was NOT modified."
fi

$SUDO install -m 644 "$TMP_CONFIG" "$XRAY_CONFIG"
ok "Removed user ${MATCH_LABEL:-"(unlabeled)"} (${MATCH_UUID}) from $XRAY_CONFIG."

info "Restarting Xray service..."
$SUDO systemctl restart xray
sleep 1

if ! systemctl is-active --quiet xray; then
  $SUDO journalctl -u xray -n 40 --no-pager || true
  die "Xray failed to restart."
fi
ok "Xray is running (${REMAINING_COUNT} user(s) remaining)."
