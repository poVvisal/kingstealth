
# 🚀 VLESS + XHTTP + TLS over Cloudflare CDN (AWS + Nginx + Xray-core)

Lightweight, idempotent automation for deploying a hardened **VLESS over XHTTP + TLS (Port 443)** proxy routed through **Cloudflare Edge (Full Strict)** to an **AWS EC2** origin running **Nginx + Xray-core + TCP BBR**.

---

## 📋 Prerequisites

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

## 🛠️ Installation

SSH into your AWS EC2 instance and run:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh)
```

Works as root or as a non-root user with `sudo`.

Re-running `setup.sh` preserves existing users, paths, certificates, and WARP mode.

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
| Setup | https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh |
| Add User | https://raw.githubusercontent.com/poVvisal/kingstealth/main/add-user.sh |
| Delete / List Users | https://raw.githubusercontent.com/poVvisal/kingstealth/main/del-user.sh |
| CF Port-443 Firewall | https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-firewall.sh |
| Uninstall | https://raw.githubusercontent.com/poVvisal/kingstealth/main/uninstall.sh |

---

## 📄 License

Apache-2.0
