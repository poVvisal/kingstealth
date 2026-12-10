# Tunneling Plans & Architecture Comparison (`kingstealth`)

This note maps the tunneling engines observed in multi-protocol Android VPN apps (from native `lib/arm64-v8a/*.so` libraries) and compares the **two main UDP-53 plans** (plus a direct-UDP alternative) against the current `kingstealth` setup.

---

## 1. What Multi-Protocol Apps Bundle (Native Core Breakdown)

From the shared library list (`lib/arm64-v8a/`), the app wraps several open-source tunneling cores behind one UI:

| Native Library | Engine / Role | Transport & Port |
|---|---|---|
| `libgojni.so` | **Xray-core / V2Ray** | TCP `443` / `8443` (VLESS/VMess/gRPC/WS over Cloudflare CDN) |
| `libslipstream.so` | **Slipstream** (`Mygod/slipstream-rust`) | **QUIC-over-DNS** on UDP `53` (fast DNS tunnel) |
| `libdnsttgojni.so` | **DNSTT** (SlowDNS) | **Classic DNS tunnel** on UDP `53` (widest compatibility, slower) |
| `libtkudp.so`, `libur.so` | **Direct UDP / UDP Request / Hysteria-style** | Raw UDP (port `53` or high UDP range, no DNS encoding overhead) |
| `libhev-socks5-tunnel.so`, `libmytun2socks.so`, `libpdnsd.so`, `libgvjni.so` | **Android VPN Plumbing** | `tun2socks` + local DNS proxy (`pdnsd`) |

---

## 2. The Two Plans for 🟢 Green (UDP `53`) — Plus Direct UDP

### Plan A — Slipstream (QUIC-over-DNS) *(Already built in `dns-tunnel.sh`)*
- **How it works:** Wraps QUIC streams inside DNS packets on **UDP `53`**, then forwards decoded traffic to your existing Xray-core's local authenticated SOCKS5 inbound (`127.0.0.1:10808`).
- **Pros:**
  - Much faster than traditional DNS tunnels (~3–4 MB/s in direct/authoritative mode vs. <1 MB/s on DNSTT).
  - Reuses your existing Xray routing (`geoip:private` block + `--warp` egress toggle).
  - Works in both **direct authoritative mode** (`<EC2_IP>:53`) and **recursive resolver mode** (`8.8.8.8:53` via `NS` delegation).
- **Cons:**
  - Newer ecosystem — primarily supported by **SlipNet** on Android (not HTTP Custom / HTTP Injector).
  - Strict carrier DNS resolvers can occasionally rate-limit or drop high-volume QUIC-over-DNS packets.

### Plan B — DNSTT / SlowDNS *(The "Other Way" — Universal Fallback)*
- **How it works:** Runs `dnstt-server` on **UDP `53`** using Curve25519 encryption + KCP/smux encoded into standard RFC 1035 DNS `TXT` queries (`A` + `NS` records, identical Cloudflare DNS-only setup to Plan A). Forwards to either:
  - your local Xray SOCKS5 inbound (`127.0.0.1:10808`), or
  - local SSH (`127.0.0.1:22`) for classic SlowDNS clients.
- **Pros:**
  - **Highest survival rate** through strict recursive DNS resolvers — standard DNS wire format that is very hard to block without breaking DNS itself.
  - **Widest Android client support:** works with **HTTP Custom**, **HTTP Injector**, **NPV Tunnel**, and **SlipNet**.
- **Cons:**
  - **Slow** (~0.5–1 MB/s max, higher latency). Best for messaging, light browsing, or as a reliable backup when Slipstream is throttled.

### Bonus Plan C — Hysteria2 on UDP `53` *(Only if 🟢 Green Allows Raw Non-DNS UDP `53`)*
- **How it works:** Runs **Hysteria2** (native QUIC/HTTP3 with Salamander obfuscation) directly on UDP `53` (or a high UDP range).
- **Pros:**
  - **Full line speed** (tens/hundreds of Mbps) and best packet-loss recovery.
  - Works in the **same clients** you already use for `kingstealth` (**v2rayNG**, **NekoBox**, **Streisand**, **Hiddify**).
- **Cons:**
  - **Does NOT pass through recursive DNS resolvers.** If the network inspects UDP `53` for valid DNS packets or forces traffic through its own DNS resolver, Hysteria2 will be dropped (whereas Plan A and Plan B still work).

---

## 3. Side-by-Side Comparison vs. Current `kingstealth` Setup

| Dimension | `kingstealth` Core (`setup.sh`) | Plan A: Slipstream (`dns-tunnel.sh`) | Plan B: DNSTT (Fallback) | Plan C: Hysteria2 (UDP `53`) |
|---|---|---|---|---|
| **Target Profile** | **🟠 Orange / 🔴 Red** (CF CDN, e.g. `104.18.6.105` / `172.64.151.167`) | **🟢 Green** (UDP `53` / DNS) | **🟢 Green** (strict DNS resolvers) | **🟢 Green** (only if raw UDP `53` is open) |
| **Protocol / Port** | VLESS + XHTTP (`packet-up`) / TCP `443` | QUIC-over-DNS / UDP `53` | Curve25519 + KCP over DNS / UDP `53` | QUIC + HTTP/3 (+ Salamander) / UDP `53` |
| **Cloudflare CDN?** | **Yes** (Full Strict, hides EC2 IP) | **No** (DNS-only `A`+`NS`, exposes EC2 IP) | **No** (DNS-only `A`+`NS`, exposes EC2 IP) | **No** (direct to EC2 IP) |
| **Typical Speed** | **Fast** (full CDN speed) | **Moderate–Fast** (~3–4 MB/s) | **Slow** (~0.5–1 MB/s) | **Very Fast** (full VPS speed) |
| **Stealth / Survival** | **Very High** (`fp=chrome`, random path, `404` decoy) | **High** (valid DNS framing) | **Highest** on DNS-only networks | **Low on UDP `53`** if DPI checks DNS format |
| **Client Apps** | v2rayNG, v2rayN, NekoBox, Streisand | SlipNet | HTTP Custom, HTTP Injector, NPV, SlipNet | v2rayNG, NekoBox, Hiddify, Streisand |
| **Inherits Xray `--warp`?** | **Yes** | **Yes** (via local Xray SOCKS5) | **Yes** (if aimed at Xray SOCKS5) | Separate outbound (unless chained to Xray) |
| **Status in Repo** | **Implemented** ([setup.sh](setup.sh)) | **Implemented** ([dns-tunnel.sh](dns-tunnel.sh)) | Not yet added | Not yet added |

---

## 4. How to Run Both Plan A & Plan B on One EC2

Because both Slipstream and DNSTT use **UDP port `53`**, you have two clean options:

1. **Simple Switch Mode (Lowest Complexity):**
   - Extend `dns-tunnel.sh` with `--engine slipstream|dnstt` so only one service binds UDP `53` at a time, both sharing the same local Xray SOCKS5 inbound (`127.0.0.1:10808`).
2. **Simultaneous Mode (Both Live at Once):**
   - Run a tiny DNS dispatcher (e.g., `dnsdist`) on **UDP `53`** that routes by subdomain:
     - `s.<domain>` → `slipstream-server` on `127.0.0.1:5301`
     - `d.<domain>` → `dnstt-server` on `127.0.0.1:5302`
   - Both forward into `127.0.0.1:10808` (Xray SOCKS5), so you can switch between Slipstream and DNSTT on your phone anytime without touching the server.
