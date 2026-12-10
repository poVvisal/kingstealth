
# 🚀 VLESS + XHTTP + TLS over Cloudflare CDN (Docker + Web Control Plane / AWS EC2)

Lightweight, hardened **VLESS over XHTTP + TLS (Port 443)** proxy routed through **Cloudflare Edge** — available both as a **single multi-arch container image with a stealth Web Control Plane** (published to GHCR) and as **idempotent AWS EC2 bare-metal scripts**.

---

## 🐳 Container Image & Web Control Plane (GHCR / PaaS / Docker Compose)

KingStealth packages **Xray-core + a zero-buffer HTTP/2 & XHTTP reverse proxy + an embedded Web Control Plane** into a single non-root Alpine image (`linux/amd64` and `linux/arm64`).

### Features Included in the Web Panel
- **Single-port stealth routing:** `/` returns a `404` decoy (configurable), `${XHTTP_PATH}` relays XHTTP to Xray-core, and `${PANEL_PATH}` serves the login-protected control plane.
- **User management:** Add, pause/resume, rename, delete users, set optional **data quotas (GB)** and **expiry dates**, and track persistent per-user upload/download traffic via Xray's Stats API.
- **Instant client import:** Copy `vless://` links, offline SVG **QR codes**, **Base64 subscription URLs** (`/sub/<token>`), and switch between primary + backup **Cloudflare Edge IPs** directly in the UI.
- **Core VPN & routing settings:** Live-edit domain/SNI, Edge IPs, XHTTP path, decoy mode, optional **SOCKS5 / WARP outbound**, `geoip:private` / BitTorrent / Ads blocking, and Cloudflare Origin TLS certificates (all validated with `xray run -test` before applying).
- **Diagnostics & backups:** Egress IP test, live filterable Xray/panel logs, read-only Xray `config.json` viewer, and 1-click JSON backup/restore.

### 1. Publish to GitHub Container Registry (`ghcr.io`)

Push this repository to GitHub — the included workflow [`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml) runs `go test` and automatically builds & pushes multi-arch images to:

```text
ghcr.io/povvisal/kingstealth:main
ghcr.io/povvisal/kingstealth:latest
ghcr.io/povvisal/kingstealth:vX.Y.Z   # on git tags
```

> **Tip:** On GitHub, open **Packages → kingstealth → Package settings** and set visibility to **Public** if you want PaaS hosts (Railway, Render, Fly.io, Koyeb, Coolify) to pull the image without configuring a registry token.

### 2. Deploy Mode A — PaaS / Container Hosting (HTTP `$PORT`)

Works out-of-the-box on **Railway, Render, Fly.io, Koyeb, Zeabur, Cloud Run, Coolify**, or any container host that terminates HTTPS on `:443` and forwards HTTP to `$PORT` (`8080`):

1. Deploy image `ghcr.io/povvisal/kingstealth:main`.
2. Mount a persistent volume at `/data` (preserves users, traffic stats, and credentials across redeploys).
3. Set environment variables:
   - `CF_DOMAIN=your-domain.com` *(your Cloudflare proxied domain or PaaS domain)*
   - `CF_EDGE_IP=172.64.151.167` *(or your preferred Cloudflare clean IP)*
   - `PANEL_PATH=/panel-your-secret` *(optional; auto-generated and printed in logs if omitted)*
   - `ADMIN_PASS=your-strong-password` *(optional; auto-generated and printed once in logs if omitted)*
   - `TLS_MODE=off` *(or leave `auto` with no Origin Cert installed)*
   - `HEALTH_PATH=/healthz` *(optional — only if your PaaS requires an HTTP health check URL)*
4. Check container logs for your secret Admin Panel URL and open `https://your-domain.com<PANEL_PATH>/`.

### 3. Deploy Mode B — VPS / EC2 with Docker Compose (HTTPS `:443` Full Strict)

```bash
cp .env.example .env
# Edit .env: set CF_DOMAIN, ADMIN_PASS, HOST_BIND=0.0.0.0, HOST_PORT=443, PORT=8443
# Add CF_CERT_PEM and CF_KEY_PEM (or install them in the Web UI under Configuration → TLS)
docker compose up -d
docker compose logs -f kingstealth
```

### Container Environment Variables

| Variable | Default | Description |
|---|---|---|
| `CF_DOMAIN` | *(empty)* | Cloudflare domain used as SNI / Host header in client links |
| `CF_EDGE_IP` | `172.64.151.167` | Primary Cloudflare Edge IP for generated `vless://` links |
| `XHTTP_PATH` | `/cdn-assets-<rand>` | Secret XHTTP path relayed to Xray-core |
| `PANEL_PATH` | `/panel-<rand>` | Secret URL prefix for the Web Control Plane |
| `ADMIN_USER` | `admin` | Web panel admin username |
| `ADMIN_PASS` | *(auto-generated)* | Admin password (printed once on first boot if unset) |
| `TLS_MODE` | `auto` | `auto` (TLS if Origin Cert installed, else HTTP), `on`, or `off` |
| `PORT` | `8080` / `8443` | Container listen port (`8080` HTTP, `8443` TLS) |
| `CF_CERT_PEM` / `CF_KEY_PEM` | *(empty)* | Optional Cloudflare Origin Cert & Key PEM (`\n` escapes supported) |
| `CF_CERT_FILE` / `CF_KEY_FILE` | *(empty)* | Alternative file paths for mounted Origin Cert & Key |
| `CF_ONLY_PROXY` | `false` | Reject non-Cloudflare source IPs (recommended `true` on direct VPS) |
| `DECOY_MODE` | `404` | Root/unknown path response: `404`, `nginx`, or `blank` |
| `ENABLE_WARP` / `WARP_PROXY_ADDR` | `false` / `127.0.0.1:40000` | Optional SOCKS5 / Cloudflare WARP outbound proxy |
| `HEALTH_PATH` | *(disabled)* | Optional HTTP probe path for PaaS platforms (Docker uses built-in `kingstealth healthcheck`) |

---

## 📋 Bare-Metal Prerequisites (AWS EC2 Scripts)

### AWS EC2

- Ubuntu 20.04 / 22.04 / 24.04.
- AWS Security Group:
  - Allow inbound TCP `443`.
  - Restrict the source to Cloudflare IPv4 ranges once verified.
  - Keep port `80` closed.

### Cloudflare Dashboard

1. **DNS**
   - Add an `A` record (e.g., `kingczin.me`) pointing to your EC2 Public IP.
   - Enable Proxy (Orange Cloud).

2. **SSL/TLS → Overview**
   - Set encryption mode to **Full (Strict)**.

3. **SSL/TLS → Origin Server**
   - Create an Origin Certificate.
   - Generate a 15-year RSA Origin Certificate and Private Key.
   - You will paste both during `setup.sh`.

4. **Speed → Settings → Protocol Optimization**
   - Enable HTTP/2.
   - Enable HTTP/2 to Origin.
   - HTTP/3 is optional.

---

## 🛠️ One-Link Guided Installation

SSH into your AWS EC2 instance (or open AWS EC2 Instance Connect) and run:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh)
```

Works as root or as a non-root user with `sudo`. The interactive wizard guides you through:

1. **Network Preset (with hints):**
   - **1) 🟠 Orange** — Cloudflare CDN (`VLESS + XHTTP + TLS :443`) with curated Edge IP (`104.18.6.105`).
   - **2) 🔴 Red / General CF CDN** — Cloudflare CDN (`VLESS + XHTTP + TLS :443`) with standard Edge IP (`172.64.151.167`).
   - **3) 🟢 Green (Slipstream UDP 53)** — QUIC-over-DNS tunnel → local Xray SOCKS5 (skips Nginx & CF Origin Cert).
   - **4) Full Stack** — Deploys both Cloudflare CDN TCP `443` and 🟢 Green Slipstream UDP `53`.
2. **Custom Profile Name** — Choose your own link title (e.g., `King-Orange-SG`) instead of a generic default.
3. **Cloudflare WARP Egress** — Choose direct EC2 egress or Cloudflare WARP (with boot-reconnect hardening).
4. **Cloudflare Port-443 UFW Firewall** — Optional Cloudflare-only TCP `443` lock with weekly auto-sync.
5. **Cloudflare Auto-DDNS** — Optional automatic `A` record updates on boot (keeps DNS working if you stop/start EC2 without an Elastic IP).

Re-running `setup.sh` preserves existing users, paths, certificates, and settings.

### Terminal Dashboard (`kingstealth`)

After installation, type **`kingstealth`** anytime in your EC2 terminal to open the interactive control center:

```bash
kingstealth          # Open interactive dashboard menu
kingstealth status   # Live service & IP summary
kingstealth health   # One-click HTTP/2, ports, WARP & Slipstream check
kingstealth links    # Print all VLESS links
```

From the dashboard you can show links + QR codes, add/delete users, switch Edge IP presets (`🟠 Orange` / `🔴 Red`), toggle/restart WARP, sync UFW firewall, manage `🟢 Green` Slipstream, configure Cloudflare Auto-DDNS, **back up / restore configs (`.tar.gz`)**, and view live logs.

### Hide Origin IP Behind Cloudflare WARP (`--warp`)

To route Xray's outbound traffic through a local Cloudflare WARP SOCKS5 proxy (`127.0.0.1:40000`) so destination sites only see a Cloudflare IP instead of your EC2 IP:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh) --warp
```

- Uses official `warp-cli` in local `proxy` mode (zero SSH lockout risk).
- Verifies `warp=on` before updating Xray config so your EC2 IP is never silently leaked.
- Adds a systemd drop-in (`/etc/systemd/system/xray.service.d/warp.conf`) so `xray` starts after `warp-svc` on reboot.
- Persists `ENABLE_WARP` and `WARP_PORT` in `settings.env` across re-runs.
- Pass `--warp-port <port>` to use a custom local port.

#### Disable / Ditch WARP (`--no-warp`)

If many sites block/CAPTCHA shared Cloudflare WARP exit IPs and you want to revert to direct EC2 egress on the same server (preserves all users, UUIDs, XHTTP path, certs, and `--cf-firewall` rules—no client `vless://` link changes needed):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh) --no-warp
```

This switches Xray back to `direct` outbound, removes the `xray.service.d/warp.conf` drop-in, disconnects WARP, stops/disables `warp-svc`, and saves `ENABLE_WARP=false` in `settings.env`.

Optionally, purge the `cloudflare-warp` package from disk too (since `--no-warp` leaves it installed in case you re-enable it later):

```bash
sudo apt-get purge -y cloudflare-warp && sudo apt-get autoremove -y
sudo rm -rf /var/lib/cloudflare-warp /etc/apt/sources.list.d/cloudflare-client.list /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
```

#### Restart WARP Tunnel

If traffic stalls completely while `--warp` is enabled, restart `warp-svc` and `xray`, then re-verify `warp=on`:

```bash
sudo systemctl restart warp-svc
sudo warp-cli --accept-tos connect
sudo systemctl restart xray
curl -s --max-time 5 --socks5-hostname 127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace | grep -E 'ip=|warp='
```

### Lock Port 443 Strictly to Cloudflare IPs (`--cf-firewall`)

To lock EC2 TCP port `443` via UFW so only Cloudflare's published IPv4 (and IPv6, when enabled) ranges can reach Nginx—combinable with `--warp`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh) --warp --cf-firewall
```

Or run the installed helper directly at any time:

```bash
# Apply/sync Cloudflare IPs to UFW + enable weekly auto-refresh timer
vless-cf-firewall

# Inspect current rule count & timer schedule
vless-cf-firewall --status

# Restrict SSH to a specific IP/CIDR or skip IPv6 / weekly timer
vless-cf-firewall --ssh-from 203.0.113.10/32 --ipv4-only --no-auto-update

# Remove Cloudflare UFW rules & weekly timer (keeps UFW and SSH intact)
vless-cf-firewall --reset
```

- Auto-detects your active SSH port(s) and ensures SSH is allowed **before** enabling UFW.
- Validates fetched Cloudflare CIDR lists before modifying any existing UFW rules, prunes stale CIDRs with zero downtime, and removes broad `443/tcp Anywhere` rules.
- Persists `ENABLE_CF_FIREWALL` in `settings.env` (pass `--no-cf-firewall` to `setup.sh` to undo).

### Optional Slipstream DNS Tunnel (UDP 53 — Companion Script)

To run a **Slipstream** (QUIC-over-DNS) tunnel on **UDP port `53`** alongside your Cloudflare TCP `443` setup—useful on carriers that allow DNS/UDP `53` without a Cloudflare CDN whitelist—run the companion script after `setup.sh`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/dns-tunnel.sh)
```

- Downloads the prebuilt Linux `slipstream-server` release from `Mygod/slipstream-rust` (with SHA-256 verification).
- Binds UDP `53` to the EC2 primary non-loopback IP (zero conflict with Ubuntu's `systemd-resolved` on `127.0.0.53:53`).
- Forwards traffic into a local-only authenticated Xray SOCKS5 inbound (`127.0.0.1:10808`), inheriting Xray's `geoip:private` block and `--warp` egress (preserved across `setup.sh` re-runs).
- Adds `53/udp` to UFW if UFW is active (leaving your TCP `443` Cloudflare lock intact).

#### DNS & AWS Prerequisites for Slipstream

1. **Cloudflare DNS (DNS-Only / Gray Cloud — NOT Proxied):**
   - `A` record: `ns.yourdomain.com` → `<EC2 Public IP>`
   - `NS` record: `t.yourdomain.com` → `ns.yourdomain.com`
2. **AWS Security Group:** Allow inbound **UDP `53`** (`0.0.0.0/0`).
   *(Note: Unlike your TCP `443` Cloudflare path, UDP `53` / DNS-only records expose your EC2's public IP.)*

#### Managing Slipstream & SlipNet Client

```bash
# Show service status, Xray SOCKS5 credentials, and UFW rule count
vless-dns-tunnel --status

# Rotate SOCKS5 credentials or update slipstream-server binary
vless-dns-tunnel --rotate-creds
vless-dns-tunnel --update-binary

# Remove Slipstream, its Xray SOCKS5 inbound, and UDP 53 UFW rule
vless-dns-tunnel --remove
```

On Android, use **SlipNet** with Transport `Slipstream`, your tunnel domain (`t.yourdomain.com`), a DNS resolver (`8.8.8.8:53` or direct `<EC2 Public IP>:53`), and the SOCKS5 username/password printed by `vless-dns-tunnel --status`.

### Non-interactive / Pre-populated Certificate Files

You can provide the Cloudflare domain, Edge IP, certificate, private key, WARP, and firewall toggles through environment variables:

```bash
CF_DOMAIN=kingczin.me \
CF_EDGE_IP=172.64.151.167 \
CF_CERT_FILE=/tmp/origin.pem \
CF_KEY_FILE=/tmp/origin.key \
ENABLE_WARP=true \
ENABLE_CF_FIREWALL=true \
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh)
```

---

## 📱 Client Configuration

Requires a client running **Xray-core v24.11+**, such as:

- v2rayNG
- v2rayN
- NekoBox
- Streisand

Import the generated `vless://` link directly, or configure the connection manually:

| Setting | Value |
|---|---|
| Address | Cloudflare Edge IP (e.g., `172.64.151.167` or `104.16.125.32`) |
| Port | `443` |
| Protocol | VLESS |
| Transport | XHTTP |
| XHTTP Mode | `packet-up` |
| Path | Generated random path (e.g., `/cdn-assets-a1b2c3d4`) |
| Host / SNI | Your Cloudflare domain (e.g., `kingczin.me`) |
| TLS | `tls` |
| Fingerprint | `chrome` |
| ALPN | `h2` |

**Important:** Use `packet-up` mode to help prevent CDN idle-stream timeouts.

---

## 👥 Managing Users

The setup script installs the following commands:

- `vless-add-user`
- `vless-del-user`

When a user has a label (e.g., `alice`), the generated `vless://` link uses `#alice` as its title (falling back to `#AWS-VLESS-XHTTP-CF` for unlabeled users).

### Add a User

Add a labeled user and print the import URL and QR code:

```bash
vless-add-user alice
```

### Add a User with a Backup Cloudflare Edge IP

```bash
CF_EDGE_IP=104.16.125.32 vless-add-user alice-backup
```

### Add a User Without a Label

```bash
vless-add-user
```

### Day-to-day Commands (on EC2)

| Goal | Command |
| --- | --- |
| **See all users & UUIDs** | `vless-del-user --list` |
| **Dump all `vless://` links** | `vless-del-user --links` |
| **Delete by label** | `vless-del-user alice` |
| **Delete by UUID** | `vless-del-user 3ab3a966-...` |
| **Delete without prompt** | `vless-del-user alice --yes` |
| **Allow deleting last user** | `vless-del-user alice --force` |
| **Links w/ backup Edge IP** | `CF_EDGE_IP=104.16.125.32 vless-del-user --links` |

---

## 🔍 Troubleshooting

| Issue | Cause & Fix |
|---|---|
| Cloudflare 530 | DNS record points to an inactive Cloudflare Tunnel instead of your EC2 A record. |
| Cloudflare 525 / 526 | SSL handshake failed or Origin Certificate is invalid. Check `/etc/ssl/cloudflare/origin.{pem,key}` and ensure Cloudflare SSL mode is Full (Strict). |
| Cloudflare 522 | AWS Security Group is blocking TCP 443, EC2 is stopped, or the DNS A record IP is incorrect. |
| Cloudflare 521 | Nginx is stopped. Check with `sudo systemctl status nginx`. |
| DNS resolution failed | Verify your Cloudflare A record, domain nameservers, and domain activation status. |
| 404 on `/` via curl | Expected behavior! This indicates TLS, Cloudflare, and the Nginx decoy are working. |
| Client connects, but no traffic | Ensure the client uses `mode=packet-up`, the exact `XHTTP_PATH`, and Xray-core v24.11+. |
| Many sites blocked / CAPTCHAs / stalled with `--warp` | Shared Cloudflare WARP exit IPs are blocked by some sites, or `warp-svc` stalled. Restart WARP (`sudo systemctl restart warp-svc && sudo warp-cli --accept-tos connect && sudo systemctl restart xray`) or revert to direct egress with `setup.sh --no-warp` (no client link changes needed). |

### Quick Health Checks

Check service status:

```bash
sudo systemctl status xray nginx
# If --warp is enabled:
sudo systemctl status warp-svc
```

Check listening ports:

```bash
sudo ss -tlnp | grep -E ':(443|10000|40000)'
```

Verify Cloudflare WARP egress (when `--warp` is enabled):

```bash
curl -s --socks5-hostname 127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace | grep -E 'ip=|warp='
```

Check Cloudflare UFW firewall status (when `--cf-firewall` is enabled):

```bash
vless-cf-firewall --status
```

Monitor Xray logs:

```bash
sudo journalctl -u xray -f
```

Test HTTP/2:

```bash
curl -sS -o /dev/null \
-w "HTTP Version: %{http_version}\nHTTP Code: %{http_code}\n" \
--http2 https://YOUR_DOMAIN
```

Expected HTTP version:

```text
2
```

A `404` response on `/` is expected.

---

## 🗑️ Uninstall

Run the uninstall script (also removes Cloudflare WARP and Cloudflare UFW rules/timer if installed, while keeping UFW and SSH intact):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/uninstall.sh)
```

Pass `--yes` or `-y` to skip confirmation.

---

## 🏗️ Architecture

```text
[Client (uTLS Chrome / H2)]
       |
       | HTTPS :443 (packet-up XHTTP)
       ▼
[Cloudflare Edge IP (e.g. 172.64.151.167)]
       |
       | HTTPS :443 (Full Strict / CF Origin Cert)
       ▼
[AWS EC2 Nginx (:443, decoy 404 on /)]
       |
       | HTTP 127.0.0.1:10000 (local only)
       ▼
[Xray-core (VLESS + XHTTP, geoip:private -> blackhole)]
       |
       | (optional --warp) SOCKS5 127.0.0.1:40000
       ▼
[Cloudflare WARP (warp-svc) -> Cloudflare Egress IP]
```

---

## 💻 Quick Commit Tip (Windows 11)

After replacing the files in your repository, run the following commands in PowerShell to let Git re-normalize existing CRLF blobs before pushing:

```powershell
git add --renormalize .
git commit -m "docs: update README for kingstealth repository"
git push
```

---

## 📦 Repository

GitHub: https://github.com/poVvisal/kingstealth

### Raw Installation Scripts

| Script | Raw URL |
|---|---|
| Setup (All-in-One) | https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh |
| Terminal Dashboard | https://raw.githubusercontent.com/poVvisal/kingstealth/main/kingstealth.sh |
| Add User | https://raw.githubusercontent.com/poVvisal/kingstealth/main/add-user.sh |
| Delete / List Users | https://raw.githubusercontent.com/poVvisal/kingstealth/main/del-user.sh |
| CF Port-443 Firewall | https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-firewall.sh |
| CF Auto-DDNS | https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-ddns.sh |
| Slipstream DNS Tunnel | https://raw.githubusercontent.com/poVvisal/kingstealth/main/dns-tunnel.sh |
| Uninstall | https://raw.githubusercontent.com/poVvisal/kingstealth/main/uninstall.sh |

---

## 📄 License

Apache-2.0
