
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
   - Enable **Proxy (Orange Cloud)**.

2. **SSL/TLS → Overview**
   - Set encryption mode to **Full (Strict)**.

3. **SSL/TLS → Origin Server**
   - Create an Origin Certificate.
   - Generate a 15-year RSA Origin Certificate and Private Key.
   - You will paste both during `setup.sh`.

4. **Network**
   - Ensure HTTP/2 is enabled.

---

## 🛠️ Installation

SSH into your AWS EC2 instance and run:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/vless-bypass-ISP/main/setup.sh)
```

Works both with and without `sudo`.

Re-running `setup.sh` preserves existing users, paths, and certificates.

### Non-interactive / Pre-populated Certificate Files

You can provide the Cloudflare domain, Edge IP, certificate, and private key through environment variables:

```bash
CF_DOMAIN=kingczin.me CF_EDGE_IP=172.64.151.167 \
CF_CERT_FILE=/tmp/origin.pem CF_KEY_FILE=/tmp/origin.key \
bash setup.sh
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
| Address | Whitelisted Cloudflare Edge IP (e.g., `172.64.151.167` or `104.16.125.32`) |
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

`setup.sh` installs the following user management commands into `/usr/local/bin`:

- `vless-add-user`
- `vless-del-user`

### Add a User

Add a labeled user and print the import URL and QR code:

```bash
vless-add-user alice
```

### Add a User with a Backup Cloudflare Edge IP

```bash
CF_EDGE_IP=104.16.125.32 vless-add-user alice-backup
```

### List All Active Users

```bash
vless-del-user --list
```

### Print Import Links for All Users

```bash
vless-del-user --links
```

### Remove a User

Remove a user by label or UUID:

```bash
vless-del-user alice
```

---

## 🔍 Troubleshooting

| Issue | Cause & Fix |
|---|---|
| Cloudflare 530 | DNS record points to an inactive Cloudflare Tunnel instead of your EC2 A record. |
| Cloudflare 525 / 526 | SSL handshake failed or Origin Certificate is invalid. Check `/etc/ssl/cloudflare/origin.{pem,key}` and ensure Cloudflare SSL mode is **Full (Strict)**. |
| Cloudflare 522 | AWS Security Group is blocking TCP 443, EC2 is stopped, or the DNS A record IP is incorrect. |
| Cloudflare 521 | Nginx is stopped. Check with `sudo systemctl status nginx`. |
| 404 on `/` via curl | Expected behavior! This indicates TLS, Cloudflare, and the Nginx decoy are working. |
| Client connects, but no traffic | Ensure the client uses `mode=packet-up`, the exact `XHTTP_PATH`, and Xray-core v24.11+. |

### Quick Health Checks

Check service status:

```bash
sudo systemctl status xray nginx
```

Check listening ports:

```bash
sudo ss -tlnp | grep -E ':(443|10000)'
```

Monitor Xray logs:

```bash
sudo journalctl -u xray -f
```

---

## 🗑️ Uninstall

Run the uninstall script:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/vless-bypass-ISP/main/uninstall.sh)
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
```

---

## 💻 Quick Commit Tip (Windows 11)

After replacing the files in your repository, run the following commands in PowerShell to let Git re-normalize existing CRLF blobs before pushing:

```powershell
git add --renormalize .
git commit -m "feat: upgrade to VLESS XHTTP+TLS (Nginx+CF), add del-user & LF enforcement"
git push
```

---

