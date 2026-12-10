# 🚀 kingstealth

Lightweight, idempotent **VLESS + XHTTP + TLS (Cloudflare CDN)** and **Slipstream (QUIC-over-DNS, UDP `53`)** proxy toolkit for Ubuntu/Debian (AWS EC2), complete with an interactive **`kingstealth`** terminal dashboard.

---

## 🛠️ One-Link Guided Setup

SSH into your server (or open AWS EC2 Instance Connect) and run:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh)
```

Works as root or non-root with `sudo`. Re-running preserves existing users, paths, certificates, and settings.

### Presets in the Wizard

| Preset | Transport | Notes |
|---|---|---|
| **1) 🟠 Orange** | VLESS + XHTTP + TLS (`:443`) | Cloudflare CDN with curated Edge IP (`104.18.6.105`) |
| **2) 🔴 Red** | VLESS + XHTTP + TLS (`:443`) | Cloudflare CDN with standard Edge IP (`172.64.151.167`) |
| **3) 🟢 Green** | Hysteria2 (`UDP 53`) or Slipstream (`UDP 53`) | Pick **Hysteria2 + Salamander** (fastest direct UDP) or **Slipstream** (DNS-encoded fallback) — no Nginx or Origin Cert needed |
| **4) 🌈 Full Stack** | Both `:443` CDN + `UDP 53` | Runs Cloudflare CDN and 🟢 Green UDP `53` side-by-side on one server |

The wizard also lets you set a **custom profile name** (e.g. `King-Orange-SG`), and optionally enable **Cloudflare WARP**, **UFW Port-443 Lock**, and **Cloudflare Auto-DDNS** (all default to `No` and can be toggled anytime).

---

## 🖥️ Terminal Dashboard (`kingstealth`)

After setup, type **`kingstealth`** anytime in SSH / EC2 terminal:

```bash
kingstealth          # Interactive dashboard menu
kingstealth status   # Live service & IP summary
kingstealth health   # One-click HTTP/2, ports, WARP & Slipstream check
kingstealth links    # Print all VLESS links
```

From the menu you can:
- Show `vless://` links & QR codes (or switch between `🟠 Orange` / `🔴 Red` / custom Edge IPs)
- Add, list, and delete users (`vless-add-user`, `vless-del-user`)
- Toggle or restart **Cloudflare WARP** (`setup.sh --warp` / `--no-warp`)
- Lock TCP `443` to Cloudflare IP ranges via **UFW** (`vless-cf-firewall`)
- Switch **🟢 Green** UDP `53` between **Hysteria2** (`vless-hysteria2`) and **Slipstream** (`vless-dns-tunnel`) cleanly
- Enable **Cloudflare Auto-DDNS** (`vless-cf-ddns`) so EC2 Stop/Start IP changes update DNS automatically on boot
- **Back up / restore** all configs & certs to a `chmod 600` `.tar.gz` archive
- Run health checks and tail live `journalctl` logs

---

## 📋 Prerequisites

### For `🟠 Orange` / `🔴 Red` (Cloudflare CDN `:443`)
- **AWS Security Group:** Allow inbound **TCP `443`**; keep port `80` closed.
- **Cloudflare DNS:** `A` record (`your.domain.com` → EC2 Public IP) with **Proxy ON (Orange Cloud)**.
- **Cloudflare SSL/TLS:** Mode **Full (Strict)** + create a 15-year **Origin Certificate** (pasted during setup).
- **Cloudflare Speed:** Enable **HTTP/2** and **HTTP/2 to Origin**.

### For `🟢 Green` (`UDP 53`)
- **AWS Security Group:** Allow inbound **UDP `53`**.
- **Hysteria2 (Fastest):** No DNS records required — connects directly to `<EC2 Public IP>:53` via `hysteria2://` link/QR in **v2rayNG / NekoBox / Streisand / Hiddify**.
- **Slipstream (DNS-encoded fallback):** Add two **DNS-Only (Gray Cloud)** Cloudflare records (`A ns.yourdomain.com -> <EC2 IP>` and `NS t.yourdomain.com -> ns.yourdomain.com`) and connect via **SlipNet**.

---

## 📱 Client Apps

- **`🟠 Orange` / `🔴 Red` (XHTTP + TLS):** Requires **Xray-core v24.11+** (**v2rayNG**, **v2rayN**, **NekoBox**, **Streisand**). Import the generated `vless://` link or QR code (`type=xhttp`, `mode=packet-up`, `fp=chrome`, `alpn=h2`).
- **`🟢 Green` (Slipstream UDP 53):** Use **SlipNet** with Transport `Slipstream`, your tunnel domain (`t.yourdomain.com`), resolver `8.8.8.8:53` (or direct `<EC2 IP>:53`), and the SOCKS5 username/password shown by `vless-dns-tunnel --status`.

---

## 🐳 Optional: Docker + Web Control Plane

Prefer a container with a built-in Web UI instead of bare-metal scripts? Multi-arch images (`linux/amd64`, `linux/arm64`) are published to `ghcr.io/povvisal/kingstealth:main` (supports PaaS hosts like Railway/Render/Fly.io or VPS via Docker Compose):

```bash
cp .env.example .env   # set CF_DOMAIN, ADMIN_PASS, and optional Origin Cert
docker compose up -d
```

See [`.env.example`](.env.example) and [`compose.yaml`](compose.yaml) for available environment variables.

---

## 🔍 Quick Troubleshooting

| Issue | Fix |
|---|---|
| Cloudflare `522` | EC2 stopped, Security Group blocks TCP `443`, or EC2 IP changed after Stop/Start (enable Auto-DDNS in `kingstealth`). |
| Cloudflare `525` / `526` | Verify `/etc/ssl/cloudflare/origin.{pem,key}` and Cloudflare SSL mode **Full (Strict)**. |
| `404` on `/` | Expected — confirms TLS, Cloudflare, and the Nginx decoy are working. |
| WARP CAPTCHAs / stall | Toggle WARP off or restart it from `kingstealth` (option `5`) — no client link changes needed. |
| Slipstream won't connect | Check AWS SG **UDP `53`**, verify gray-cloud `A` + `NS` records, and run `vless-dns-tunnel --status`. |

---

## 🗑️ Uninstall

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/poVvisal/kingstealth/main/uninstall.sh)
```

Pass `-y` / `--yes` to skip confirmation. Removes Xray, WARP, Slipstream, Auto-DDNS, Nginx vhost, CF certs, UFW rules, and helpers while keeping SSH and UFW intact.

---

## 📦 Raw Scripts

| Script | URL |
|---|---|
| Setup (All-in-One) | https://raw.githubusercontent.com/poVvisal/kingstealth/main/setup.sh |
| Terminal Dashboard | https://raw.githubusercontent.com/poVvisal/kingstealth/main/kingstealth.sh |
| Add User | https://raw.githubusercontent.com/poVvisal/kingstealth/main/add-user.sh |
| Delete / List Users | https://raw.githubusercontent.com/poVvisal/kingstealth/main/del-user.sh |
| CF Port-443 Firewall | https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-firewall.sh |
| CF Auto-DDNS | https://raw.githubusercontent.com/poVvisal/kingstealth/main/cf-ddns.sh |
| Slipstream DNS Tunnel | https://raw.githubusercontent.com/poVvisal/kingstealth/main/dns-tunnel.sh |
| Hysteria2 (UDP 53) | https://raw.githubusercontent.com/poVvisal/kingstealth/main/hysteria2.sh |
| Uninstall | https://raw.githubusercontent.com/poVvisal/kingstealth/main/uninstall.sh |

---

## 📄 License

Apache-2.0
