#!/usr/bin/env bash
# =============================================================================
#  setup.sh (poVvisal/kingstealth)
#  VLESS + XHTTP + TLS (Cloudflare Full Strict + Nginx + Xray-core + BBR)
#  Works as root or non-root user with sudo on Debian/Ubuntu.
# =============================================================================

set -euo pipefail

# ---------- pretty output ----------------------------------------------------
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC}$*"; }
ok()    { echo -e "${GREEN}[+]${NC}$*"; }
warn()  { echo -e "${YELLOW}[!]${NC}$*"; }
die()   { echo -e "${RED}[x]${NC}$*" >&2; exit 1; }

# ---------- privileges & OS check --------------------------------------------
SUDO=""
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  SUDO="sudo"
fi

command -v apt-get >/dev/null 2>&1 || die "This script targets Debian/Ubuntu (apt-get not found)."

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" \vert{} cut -d: -f6 \vert{}\vert{} echo "$HOME")"

REPO_RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/poVvisal/kingstealth/main}"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_SETTINGS="/usr/local/etc/xray/settings.env"
CF_CERT_DIR="/etc/ssl/cloudflare"
CF_CERT="${CF_CERT_DIR}/origin.pem"
CF_KEY="${CF_CERT_DIR}/origin.key"
NGINX_SITE="/etc/nginx/sites-available/vless-xhttp.conf"
NGINX_LINK="/etc/nginx/sites-enabled/vless-xhttp.conf"
STATE_DIR="${REAL_HOME}/.vless-config"
XRAY_PORT="${XRAY_PORT:-10000}"

# Preserve explicit env overrides before loading saved settings
OVERRIDE_CF_DOMAIN="${CF_DOMAIN:-}"
OVERRIDE_CF_EDGE_IP="${CF_EDGE_IP:-}"
OVERRIDE_XHTTP_PATH="${XHTTP_PATH:-}"

if [[ -r "$XRAY_SETTINGS" ]]; then
  # shellcheck disable=SC1090
  source "$XRAY_SETTINGS"
elif [[ -r "${STATE_DIR}/settings.env" ]]; then
  # shellcheck disable=SC1090
  source "${STATE_DIR}/settings.env"
fi

[[ -n "$OVERRIDE_CF_DOMAIN" ]]  && CF_DOMAIN="$OVERRIDE_CF_DOMAIN"
[[ -n "$OVERRIDE_CF_EDGE_IP" ]] && CF_EDGE_IP="$OVERRIDE_CF_EDGE_IP"
[[ -n "$OVERRIDE_XHTTP_PATH" ]] && XHTTP_PATH="$OVERRIDE_XHTTP_PATH"

# ---------- 1. prerequisites -------------------------------------------------
info "Installing prerequisites..."
$SUDO apt-get update -y -qq$SUDO apt-get install -y -qq curl ca-certificates openssl nginx uuid-runtime jq qrencode >/dev/null
ok "Prerequisites installed."

# ---------- 2. interactive prompts -------------------------------------------
if [[ -z "${CF_DOMAIN:-}" ]]; then
  read -rp "Enter your Cloudflare Domain (e.g., kingczin.me): " CF_DOMAIN
fi
[[ -n "${CF_DOMAIN:-}" ]] || die "CF_DOMAIN cannot be empty."

if [[ -z "${CF_EDGE_IP:-}" ]]; then
  read -rp "Enter Cloudflare Edge IP [default: 172.64.151.167]: " CF_EDGE_IP
  CF_EDGE_IP="${CF_EDGE_IP:-172.64.151.167}"
fi

if [[ -z "${XHTTP_PATH:-}" ]]; then
  XHTTP_PATH="/cdn-assets-$(openssl rand -hex 4)"
fi
[[ "$XHTTP_PATH" == /* ]] \vert{}\vert{} XHTTP_PATH="/$XHTTP_PATH"

# ---------- 3. Cloudflare Origin Certificate ---------------------------------
read_pem_block() {
  local end_marker="$1"
  local dest="$2"
  local line=""
  : > "$dest"
  while IFS= read -r line; do
    line="${line\%$'\r'}"
    printf '%s\n' "$line" >> "$dest"
    [[ "$line" == *"$end_marker"* ]] && break
  done
}

$SUDO install -d -m 755 "$CF_CERT_DIR"

if [[ -n "${CF_CERT_FILE:-}" && -n "${CF_KEY_FILE:-}" ]]; then
  [[ -r "$CF_CERT_FILE" ]] || die "Cannot read CF_CERT_FILE: $CF_CERT_FILE"
  [[ -r "$CF_KEY_FILE" ]]  || die "Cannot read CF_KEY_FILE: $CF_KEY_FILE"
  $SUDO install -m 644 "$CF_CERT_FILE" "$CF_CERT"
  $SUDO install -m 600 "$CF_KEY_FILE" "$CF_KEY"
elif [[ -s "$CF_CERT" && -s "$CF_KEY" ]]; then
  ok "Existing Cloudflare Origin Certificate found at $CF_CERT_DIR (reusing)."
else
  TMP_CERT="$(mktemp)"
  TMP_KEY="$(mktemp)"
  trap 'rm -f "$TMP_CERT" "$TMP_KEY"' EXIT

  echo
  info "Paste your Cloudflare Origin Certificate (ends with -----END CERTIFICATE-----):"
  read_pem_block "-----END CERTIFICATE-----" "$TMP_CERT"

  echo
  info "Paste your Cloudflare Origin Private Key (ends with -----END PRIVATE KEY-----):"
  read_pem_block "-----END " "$TMP_KEY"

  $SUDO install -m 644 "$TMP_CERT" "$CF_CERT"
  $SUDO install -m 600 "$TMP_KEY" "$CF_KEY"
  rm -f "$TMP_CERT" "$TMP_KEY"
  trap - EXIT
fi

info "Validating Cloudflare Origin Certificate & Key..."
$SUDO openssl x509 -in "$CF_CERT" -noout >/dev/null 2>&1 || die "Invalid certificate at $CF_CERT."
$SUDO openssl pkey -in "$CF_KEY" -noout >/dev/null 2>&1  || die "Invalid private key at $CF_KEY."

CERT_PUB="$($SUDO openssl x509 -in "$CF_CERT" -pubkey -noout)"
KEY_PUB="$($SUDO openssl pkey -in "$CF_KEY" -pubout)"
[[ "$CERT_PUB" == "$KEY_PUB" ]] || die "Origin certificate and private key do NOT match."
ok "Cloudflare Origin Certificate verified."

# ---------- 4. install / update Xray-core ------------------------------------
if command -v xray >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^xray.service'; then
  ok "Xray-core already installed: $(xray version | head -n1)"
else
  info "Installing Xray-core via official installer..."
  $SUDO bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
  ok "Xray-core installed: $(xray version | head -n1)"
fi

# ---------- 5. preserve existing clients or generate initial UUID ------------
EXISTING_CLIENTS="[]"
if $SUDO test -f "$XRAY_CONFIG"; then
  EXISTING_CLIENTS="$($SUDO jq -c '.inbounds[0].settings.clients // []' "$XRAY_CONFIG" 2>/dev/null || echo '[]')"
fi

if [[ "$EXISTING_CLIENTS" != "[]" && -n "$EXISTING_CLIENTS" ]]; then
  CLIENT_COUNT="$(printf '\%s' "$EXISTING_CLIENTS" | jq 'length')"
  PRIMARY_UUID="$(printf '\%s' "$EXISTING_CLIENTS" | jq -r '.[0].id')"
  ok "Preserving ${CLIENT_COUNT} existing user(s) from$XRAY_CONFIG."
else
  PRIMARY_UUID="$(uuidgen)"
  EXISTING_CLIENTS="$(jq -nc --arg id "$PRIMARY_UUID" '[{"id": $id, "flow": ""}]')"
  ok "Generated primary UUID: $PRIMARY_UUID"
fi

# ---------- 6. write hardened Xray config ------------------------------------
info "Writing Xray config to $XRAY_CONFIG..."
$SUDO install -d -m 755 /usr/local/etc/xray

TMP_XRAY="$(mktemp)"
trap 'rm -f "$TMP_XRAY"' EXIT

jq -n \
  --argjson port "$XRAY_PORT" \
  --argjson clients "$EXISTING_CLIENTS" \
  --arg path "$XHTTP_PATH" \
  '{
    log: { loglevel: "warning" },
    inbounds: [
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
    ],
    outbounds: [
      { protocol: "freedom", tag: "direct" },
      { protocol: "blackhole", tag: "block" }
    ],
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

if getent group xray >/dev/null 2>&1; then
  $SUDO install -o root -g xray -m 640 "$TMP_XRAY" "$XRAY_CONFIG"
else
  $SUDO install -m 644 "$TMP_XRAY" "$XRAY_CONFIG"
fi
rm -f "$TMP_XRAY"
trap - EXIT
ok "Xray config validated and installed."

# Save settings for add-user / del-user helpers
mkdir -p "$STATE_DIR"
{
  printf 'CF_DOMAIN=%q\n' "$CF_DOMAIN"
  printf 'CF_EDGE_IP=%q\n' "$CF_EDGE_IP"
  printf 'XHTTP_PATH=%q\n' "$XHTTP_PATH"
  printf 'XRAY_PORT=%q\n' "$XRAY_PORT"
} > "${STATE_DIR}/settings.env"

if [[ "$REAL_USER" != "root" ]]; then
  $SUDO chown -R "${REAL_USER}:${REAL_USER}" "$STATE_DIR" 2>/dev/null || true
fi
$SUDO install -m 644 "${STATE_DIR}/settings.env" "$XRAY_SETTINGS"

# ---------- 7. configure Nginx (TLS 443 + XHTTP proxy + 404 decoy) -----------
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
    ${HTTP2_LISTEN}${HTTP2_DIRECTIVE}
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

# ---------- 8. enable TCP BBR ------------------------------------------------
info "Enabling TCP BBR..."
$SUDO tee /etc/sysctl.d/99-vless-bbr.conf > /dev/null <<EOF
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
$SUDO sysctl --system >/dev/null 2>&1 || warn "Could not reload sysctl (BBR may require kernel support)."
ok "TCP congestion control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'unknown')"

# ---------- 9. start services ------------------------------------------------
info "Starting Xray and Nginx..."
$SUDO systemctl enable xray nginx >/dev/null 2>&1
$SUDO systemctl restart xray$SUDO systemctl restart nginx
sleep 1

if ! systemctl is-active --quiet xray; then
  $SUDO journalctl -u xray -n 40 --no-pager || true
  die "Xray failed to start."
fi
if ! systemctl is-active --quiet nginx; then
  $SUDO journalctl -u nginx -n 40 --no-pager || true
  die "Nginx failed to start."
fi
ok "Xray (127.0.0.1:${XRAY_PORT}) and Nginx (:443) are running."

# ---------- 10. install helper commands --------------------------------------
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
fi

install_helper() {
  local script_name="$1"
  local bin_path="$2"
  local raw_url="${REPO_RAW_BASE}/${script_name}"

  if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/${script_name}" ]]; then
    $SUDO install -m 755 "${SCRIPT_DIR}/${script_name}" "$bin_path"
    ok "Installed helper: $bin_path"
  else
    local tmp_bin
    tmp_bin="$(mktemp)"
    if curl -fsSL "$raw_url" -o "$tmp_bin"; then
      $SUDO install -m 755 "$tmp_bin" "$bin_path"
      ok "Installed helper: $bin_path"
    else
      warn "Could not fetch ${script_name} from ${raw_url} (skipping${bin_path})."
    fi
    rm -f "$tmp_bin"
  fi
}

install_helper "add-user.sh" "/usr/local/bin/vless-add-user"
install_helper "del-user.sh" "/usr/local/bin/vless-del-user"

# ---------- 11. summary ------------------------------------------------------
PUBIP="$(curl -s --max-time 5 https://api.ipify.org || echo "YOUR_VPS_IP")"
ENCODED_PATH="$(printf '\%s' "$XHTTP_PATH" | jq -sRr @uri)"
VLESS_URL="vless://${PRIMARY_UUID}@${CF_EDGE_IP}:443?encryption=none&security=tls&sni=${CF_DOMAIN}&fp=chrome&alpn=h2&type=xhttp&host=${CF_DOMAIN}&path=${ENCODED_PATH}&mode=packet-up#AWS-VLESS-XHTTP-CF"

echo
echo "=============================================================="
echo -e "${GREEN} KingStealth (VLESS + XHTTP + TLS) — Setup Complete${NC}"
echo "=============================================================="
echo " Origin public IP : ${PUBIP}"
echo " Nginx TLS port   : 443 (Full Strict / CF Origin Cert)"
echo " Xray bind        : 127.0.0.1:${XRAY_PORT} (local only)"
echo " XHTTP path       : ${XHTTP_PATH}"
echo " Primary UUID     : ${PRIMARY_UUID}"
echo
echo "------------------------- CLIENT -----------------------------"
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
echo "------------------------- NEXT STEPS -------------------------"
echo " 1. Cloudflare SSL/TLS -> Overview -> Full (Strict)."
echo " 2. Cloudflare DNS -> A record (${CF_DOMAIN} ->${PUBIP}) Proxied ON."
echo " 3. AWS Security Group -> Allow TCP 443 (restrict to CF IPs); close port 80."
echo " 4. Manage users: vless-add-user [label] | vless-del-user --list"
echo "=============================================================="
