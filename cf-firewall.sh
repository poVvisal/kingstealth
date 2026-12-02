#!/usr/bin/env bash
# =============================================================================
#  cf-firewall.sh (installed as /usr/local/bin/vless-cf-firewall)
#  Locks EC2 TCP port 443 strictly to Cloudflare's live IPv4 (+ IPv6) ranges
#  using UFW, while protecting SSH from lockout and keeping ranges fresh via
#  a weekly systemd timer.
#
#  Usage:
#    vless-cf-firewall [--no-auto-update] [--ipv4-only] [--ssh-from CIDR]
#    vless-cf-firewall --status
#    vless-cf-firewall --reset
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

BIN_PATH="/usr/local/bin/vless-cf-firewall"
RAW_URL="https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-firewall.sh"
SERVICE_UNIT="/etc/systemd/system/vless-cf-firewall.service"
TIMER_UNIT="/etc/systemd/system/vless-cf-firewall.timer"
RULE_COMMENT="kingstealth-cf"
SSH_COMMENT="kingstealth-ssh"
CF_IPV4_URL="https://www.cloudflare.com/ips-v4"
CF_IPV6_URL="https://www.cloudflare.com/ips-v6"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Lock TCP port 443 via UFW strictly to Cloudflare's published IP ranges while
preserving SSH access, and install a weekly systemd timer to auto-refresh IPs.

Modes:
  (default)            Sync Cloudflare IPs to UFW, enable UFW, and enable the
                       weekly auto-update timer.
  --sync               Sync UFW rules only (used by the weekly systemd timer).
  --status             Show UFW port-443 Cloudflare rule count and timer status.
  --reset              Remove all '${RULE_COMMENT}' UFW rules and the weekly timer
                       (keeps UFW and SSH rules intact).

Options:
  --no-auto-update     Skip (and disable if present) the weekly systemd timer.
  --ipv4-only          Only allow Cloudflare IPv4 ranges (skip IPv6).
  --ssh-from <cidr>    Restrict SSH allow rule to a specific IP/CIDR
                       (default: Anywhere).
  --ssh-port <port>    Override auto-detected SSH port (default: from sshd).
  -h, --help           Show this help message.
EOF
}

validate_port() {
  local val="$1"
  [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 )) || die "Invalid SSH port: '${val}' (must be 1-65535)."
}

validate_ipv4_cidr() {
  local cidr="$1"
  [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]
}

validate_ipv6_cidr() {
  local cidr="$1"
  [[ "$cidr" =~ ^[0-9a-fA-F:]+/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$ && "$cidr" == *:* ]]
}

validate_ssh_from() {
  local val="$1"
  if [[ "$val" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[12][0-9]|3[0-2]))?$ ]]; then
    return 0
  fi
  if [[ "$val" =~ ^[0-9a-fA-F:]+(/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8]))?$ && "$val" == *:* ]]; then
    return 0
  fi
  die "Invalid --ssh-from value: '${val}' (expected IP or CIDR, e.g., 203.0.113.10/32)."
}

MODE="apply"
AUTO_UPDATE=true
IPV4_ONLY=false
SSH_FROM=""
SSH_PORT_OVERRIDE=""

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
    --reset)
      MODE="reset"
      shift
      ;;
    --no-auto-update)
      AUTO_UPDATE=false
      shift
      ;;
    --ipv4-only)
      IPV4_ONLY=true
      shift
      ;;
    --ssh-from)
      [[ $# -ge 2 ]] || die "--ssh-from requires a CIDR/IP argument."
      SSH_FROM="$2"
      validate_ssh_from "$SSH_FROM"
      shift 2
      ;;
    --ssh-from=*)
      SSH_FROM="${1#*=}"
      validate_ssh_from "$SSH_FROM"
      shift
      ;;
    --ssh-port)
      [[ $# -ge 2 ]] || die "--ssh-port requires a port argument."
      SSH_PORT_OVERRIDE="$2"
      validate_port "$SSH_PORT_OVERRIDE"
      shift 2
      ;;
    --ssh-port=*)
      SSH_PORT_OVERRIDE="${1#*=}"
      validate_port "$SSH_PORT_OVERRIDE"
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

# ---------- helpers ----------------------------------------------------------
detect_ssh_ports() {
  if [[ -n "$SSH_PORT_OVERRIDE" ]]; then
    printf '%s\n' "$SSH_PORT_OVERRIDE"
    return
  fi

  local ports=""
  if command -v sshd >/dev/null 2>&1; then
    ports="$($SUDO sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -nu || true)"
  fi
  if [[ -z "$ports" && -r /etc/ssh/sshd_config ]]; then
    ports="$(awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2 }' /etc/ssh/sshd_config | sort -nu || true)"
  fi
  if [[ -z "$ports" ]]; then
    ports="22"
  fi
  printf '%s\n' "$ports"
}

ufw_ipv6_enabled() {
  [[ -r /etc/default/ufw ]] && grep -qiE '^[[:space:]]*IPV6=yes([[:space:]]|$)' /etc/default/ufw
}

remove_timer() {
  local changed=false
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet vless-cf-firewall.timer 2>/dev/null; then
      $SUDO systemctl stop vless-cf-firewall.timer || true
      changed=true
    fi
    if systemctl is-enabled --quiet vless-cf-firewall.timer 2>/dev/null; then
      $SUDO systemctl disable vless-cf-firewall.timer >/dev/null 2>&1 || true
      changed=true
    fi
  fi
  if [[ -f "$TIMER_UNIT" || -f "$SERVICE_UNIT" ]]; then
    $SUDO rm -f "$TIMER_UNIT" "$SERVICE_UNIT"
    changed=true
  fi
  if [[ "$changed" == true ]] && command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl daemon-reload || true
    $SUDO systemctl reset-failed vless-cf-firewall.service vless-cf-firewall.timer 2>/dev/null || true
    ok "Removed weekly vless-cf-firewall systemd timer."
  fi
}

ensure_installed_binary() {
  if [[ -x "$BIN_PATH" ]]; then
    return 0
  fi

  local script_path="${BASH_SOURCE[0]:-}"
  if [[ -n "$script_path" && -f "$script_path" ]]; then
    $SUDO install -m 755 "$script_path" "$BIN_PATH"
    ok "Installed helper: $BIN_PATH"
  elif command -v curl >/dev/null 2>&1; then
    local tmp_bin="${TMP_DIR}/cf-firewall.sh"
    if curl -fsSL "$RAW_URL" -o "$tmp_bin"; then
      $SUDO install -m 755 "$tmp_bin" "$BIN_PATH"
      ok "Installed helper: $BIN_PATH"
    else
      die "Could not install ${BIN_PATH} needed for systemd auto-update timer."
    fi
  else
    die "Cannot install ${BIN_PATH} (neither local script file nor curl available)."
  fi
}

install_timer() {
  command -v systemctl >/dev/null 2>&1 || { warn "systemctl not found; skipping weekly timer."; return 0; }
  ensure_installed_binary

  local exec_args="--sync"
  [[ "$IPV4_ONLY" == true ]] && exec_args+=" --ipv4-only"
  [[ -n "$SSH_FROM" ]] && exec_args+=" --ssh-from ${SSH_FROM}"
  [[ -n "$SSH_PORT_OVERRIDE" ]] && exec_args+=" --ssh-port ${SSH_PORT_OVERRIDE}"

  $SUDO tee "$SERVICE_UNIT" >/dev/null <<EOF
[Unit]
Description=Sync Cloudflare IP ranges into UFW for port 443 (kingstealth)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${BIN_PATH} ${exec_args}
EOF

  $SUDO tee "$TIMER_UNIT" >/dev/null <<EOF
[Unit]
Description=Weekly refresh of Cloudflare IP ranges in UFW (kingstealth)

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF

  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now vless-cf-firewall.timer >/dev/null 2>&1
  ok "Enabled weekly Cloudflare IP auto-refresh timer (vless-cf-firewall.timer)."
}

remove_all_cf_rules() {
  command -v ufw >/dev/null 2>&1 || return 0
  local rule_nums
  rule_nums="$($SUDO ufw status numbered | awk -v tag="# ${RULE_COMMENT}" '
    index($0, tag) > 0 && /^\[[[:space:]]*[0-9]+\]/ {
      n = $0
      sub(/^\[[[:space:]]*/, "", n)
      sub(/\].*$/, "", n)
      print n
    }' | sort -nr || true)"

  local count=0
  local num
  for num in $rule_nums; do
    $SUDO ufw --force delete "$num" >/dev/null
    count=$((count + 1))
  done

  if (( count > 0 )); then
    ok "Removed ${count} Cloudflare UFW rule(s) (${RULE_COMMENT})."
  else
    info "No '${RULE_COMMENT}' UFW rules found."
  fi
}

# ---------- --status ---------------------------------------------------------
if [[ "$MODE" == "status" ]]; then
  echo "=============================================================="
  echo -e "${CYAN} Cloudflare Port 443 Firewall Status${NC}"
  echo "=============================================================="
  if command -v ufw >/dev/null 2>&1; then
    UFW_OUT="$($SUDO ufw status verbose || true)"
    UFW_STATE="$(printf '%s\n' "$UFW_OUT" | awk '/^Status:/ { print $2; exit }')"
    CF_RULE_COUNT="$(printf '%s\n' "$UFW_OUT" | grep -c "# ${RULE_COMMENT}" || true)"
    OPEN_443_COUNT="$(printf '%s\n' "$UFW_OUT" | awk -v tag="# ${RULE_COMMENT}" '
      index($0, tag) == 0 && /ALLOW IN/ && /Anywhere/ && ($1 ~ /^(443|443\/tcp)$/ || $0 ~ /^(Nginx HTTPS|Nginx Full|WWW Secure|WWW Full)[[:space:]]/) { c++ }
      END { print c + 0 }
    ')"
    echo " UFW status              : ${UFW_STATE:-unknown}"
    echo " Cloudflare 443 rules    : ${CF_RULE_COUNT}"
    echo " Broad 443 Anywhere rules: ${OPEN_443_COUNT}"
  else
    echo " UFW status              : not installed"
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^vless-cf-firewall.timer'; then
    TIMER_STATE="$(systemctl is-active vless-cf-firewall.timer 2>/dev/null || echo 'inactive')"
    NEXT_RUN="$(systemctl list-timers vless-cf-firewall.timer --no-pager --no-legend 2>/dev/null | awk '{print $1, $2, $3}' || true)"
    echo " Weekly auto-update timer: ${TIMER_STATE}${NEXT_RUN:+ (next: ${NEXT_RUN})}"
  else
    echo " Weekly auto-update timer: not installed"
  fi
  echo "=============================================================="
  exit 0
fi

# ---------- --reset ----------------------------------------------------------
if [[ "$MODE" == "reset" ]]; then
  info "Removing Cloudflare-only UFW rules and weekly timer (keeping UFW and SSH intact)..."
  remove_all_cf_rules
  remove_timer
  if command -v ufw >/dev/null 2>&1 && $SUDO ufw status | grep -q '^Status: active'; then
    $SUDO ufw reload >/dev/null || true
  fi
  ok "Cloudflare firewall rules reset."
  exit 0
fi

# ---------- apply / --sync ---------------------------------------------------
for cmd in curl; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '$cmd' not found."
done

if ! command -v ufw >/dev/null 2>&1; then
  command -v apt-get >/dev/null 2>&1 || die "ufw is not installed and apt-get was not found."
  info "Installing ufw..."
  $SUDO apt-get update -y -qq
  $SUDO apt-get install -y -qq ufw >/dev/null
  ok "ufw installed."
fi

# 1. Fetch & strictly validate Cloudflare IP ranges BEFORE modifying any rules
info "Fetching Cloudflare IP ranges..."
IPV4_FILE="${TMP_DIR}/ips-v4.txt"
IPV6_FILE="${TMP_DIR}/ips-v6.txt"
: > "$IPV4_FILE"
: > "$IPV6_FILE"

curl -fsSL --max-time 15 "$CF_IPV4_URL" | tr -d '\r' | sed '/^[[:space:]]*$/d' > "$IPV4_FILE" \
  || die "Failed to fetch Cloudflare IPv4 ranges from ${CF_IPV4_URL}. Existing UFW rules were NOT modified."

IPV4_CIDRS=()
while IFS= read -r cidr; do
  validate_ipv4_cidr "$cidr" || die "Unexpected entry in Cloudflare IPv4 list: '${cidr}'. Aborting safely."
  IPV4_CIDRS+=("$cidr")
done < "$IPV4_FILE"

(( ${#IPV4_CIDRS[@]} >= 5 )) \
  || die "Cloudflare IPv4 list looks too short (${#IPV4_CIDRS[@]} entries). Aborting safely."

INCLUDE_IPV6=false
IPV6_CIDRS=()
if [[ "$IPV4_ONLY" != true ]] && ufw_ipv6_enabled; then
  INCLUDE_IPV6=true
  curl -fsSL --max-time 15 "$CF_IPV6_URL" | tr -d '\r' | sed '/^[[:space:]]*$/d' > "$IPV6_FILE" \
    || die "Failed to fetch Cloudflare IPv6 ranges from ${CF_IPV6_URL}. Existing UFW rules were NOT modified."

  while IFS= read -r cidr; do
    validate_ipv6_cidr "$cidr" || die "Unexpected entry in Cloudflare IPv6 list: '${cidr}'. Aborting safely."
    IPV6_CIDRS+=("$cidr")
  done < "$IPV6_FILE"

  (( ${#IPV6_CIDRS[@]} >= 3 )) \
    || die "Cloudflare IPv6 list looks too short (${#IPV6_CIDRS[@]} entries). Aborting safely."
fi

ok "Fetched ${#IPV4_CIDRS[@]} IPv4 and ${#IPV6_CIDRS[@]} IPv6 Cloudflare CIDR(s)."

# 2. Ensure safe defaults + SSH access BEFORE enabling UFW (anti-lockout)
if $SUDO ufw status | grep -q '^Status: inactive'; then
  info "Setting UFW default policies (deny incoming, allow outgoing)..."
  $SUDO ufw default deny incoming >/dev/null
  $SUDO ufw default allow outgoing >/dev/null
fi

SSH_PORTS=()
while IFS= read -r p; do
  [[ -n "$p" ]] && SSH_PORTS+=("$p")
done < <(detect_ssh_ports)

for port in "${SSH_PORTS[@]}"; do
  if [[ -n "$SSH_FROM" ]]; then
    $SUDO ufw allow from "$SSH_FROM" to any port "$port" proto tcp comment "$SSH_COMMENT" >/dev/null
  else
    $SUDO ufw allow "${port}/tcp" comment "$SSH_COMMENT" >/dev/null
  fi
done
ok "Ensured SSH access on port(s): ${SSH_PORTS[*]}${SSH_FROM:+ (from ${SSH_FROM})}."

# 3. Add current Cloudflare CIDRs first (zero-downtime during syncs)
declare -A VALID_CIDRS=()
for cidr in "${IPV4_CIDRS[@]}"; do
  VALID_CIDRS["${cidr,,}"]=1
  $SUDO ufw allow proto tcp from "$cidr" to any port 443 comment "$RULE_COMMENT" >/dev/null
done
if [[ "$INCLUDE_IPV6" == true ]]; then
  for cidr in "${IPV6_CIDRS[@]}"; do
    VALID_CIDRS["${cidr,,}"]=1
    $SUDO ufw allow proto tcp from "$cidr" to any port 443 comment "$RULE_COMMENT" >/dev/null
  done
fi

# 4. Remove stale Cloudflare-tagged rules no longer published by Cloudflare
STALE_NUMS=()
while IFS=$'\t' read -r rule_num rule_src; do
  [[ -n "$rule_num" ]] || continue
  if [[ -z "${VALID_CIDRS[${rule_src,,}]:-}" ]]; then
    STALE_NUMS+=("$rule_num")
  fi
done < <($SUDO ufw status numbered | awk -v tag="# ${RULE_COMMENT}" '
  index($0, tag) > 0 && /^\[[[:space:]]*[0-9]+\]/ {
    n = $0
    sub(/^\[[[:space:]]*/, "", n)
    sub(/\].*$/, "", n)
    line = $0
    sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line)
    sub(/[[:space:]]*#.*$/, "", line)
    if (index(line, "ALLOW IN") > 0) {
      sub(/^.*ALLOW IN[[:space:]]+/, "", line)
      sub(/[[:space:]]+.*$/, "", line)
      if (line != "") print n "\t" line
    }
  }' | sort -t$'\t' -k1,1nr || true)

if (( ${#STALE_NUMS[@]} > 0 )); then
  for num in "${STALE_NUMS[@]}"; do
    $SUDO ufw --force delete "$num" >/dev/null
  done
  ok "Pruned ${#STALE_NUMS[@]} stale Cloudflare CIDR rule(s)."
fi

# 5. Remove any broad 443/tcp Anywhere allow rules so non-CF traffic is blocked
BROAD_443_NUMS="$($SUDO ufw status numbered | awk -v tag="# ${RULE_COMMENT}" '
  index($0, tag) == 0 && /ALLOW IN/ && /Anywhere/ && /^\[[[:space:]]*[0-9]+\]/ {
    n = $0
    sub(/^\[[[:space:]]*/, "", n)
    sub(/\].*$/, "", n)
    rest = $0
    sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", rest)
    if (rest ~ /^(443(\/tcp)?([[:space:]]+\(v6\))?|Nginx HTTPS([[:space:]]+\(v6\))?|Nginx Full([[:space:]]+\(v6\))?|WWW Secure([[:space:]]+\(v6\))?|WWW Full([[:space:]]+\(v6\))?)[[:space:]]+ALLOW IN/) {
      print n
    }
  }' | sort -nr || true)"

BROAD_REMOVED=0
for num in $BROAD_443_NUMS; do
  $SUDO ufw --force delete "$num" >/dev/null
  BROAD_REMOVED=$((BROAD_REMOVED + 1))
done
if (( BROAD_REMOVED > 0 )); then
  ok "Removed ${BROAD_REMOVED} broad port 443 Anywhere rule(s)."
fi

# 6. Enable & reload UFW
$SUDO ufw --force enable >/dev/null
$SUDO ufw reload >/dev/null
ok "UFW active: TCP port 443 locked to ${#VALID_CIDRS[@]} Cloudflare CIDR(s)."

# 7. Manage weekly systemd timer (only in interactive/apply mode, not --sync)
if [[ "$MODE" == "apply" ]]; then
  if [[ "$AUTO_UPDATE" == true ]]; then
    install_timer
  else
    remove_timer
  fi
fi
