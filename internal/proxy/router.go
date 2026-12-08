package proxy

import (
	"context"
	"crypto/tls"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/poVvisal/kingstealth/internal/config"
)

// Default Cloudflare IPv4 & IPv6 ranges (fallback if live fetch is unreachable).
var defaultCloudflareCIDRs = []string{
	"173.245.48.0/20",
	"103.21.244.0/22",
	"103.22.200.0/22",
	"103.31.4.0/22",
	"141.101.64.0/18",
	"108.162.192.0/18",
	"190.93.240.0/20",
	"188.114.96.0/20",
	"197.234.240.0/22",
	"198.41.128.0/17",
	"162.158.0.0/15",
	"104.16.0.0/13",
	"104.24.0.0/14",
	"172.64.0.0/13",
	"131.0.72.0/22",
	"2400:cb00::/32",
	"2606:4700::/32",
	"2803:f800::/32",
	"2405:b500::/32",
	"2405:8100::/32",
	"2a06:98c0::/29",
	"2c0f:f248::/32",
}

// ListenerInfo describes how the HTTP/HTTPS listener is currently serving traffic.
type ListenerInfo struct {
	ListenAddr string `json:"listenAddr"`
	TLSEnabled bool   `json:"tlsEnabled"`
	Mode       string `json:"mode"` // "tls-origin" or "http-paas"
}

// Router dispatches incoming requests across Xray XHTTP, the secret admin panel,
// per-user subscriptions, optional health probes, and the decoy fallback.
type Router struct {
	store        *config.Store
	panelHandler http.Handler
	listenerInfo ListenerInfo

	mu          sync.RWMutex
	xrayProxy   *httputil.ReverseProxy
	xrayPort    int
	tlsCert     *tls.Certificate
	cfPrefixes  []netip.Prefix
	logFn       func(source, msg string)
}

// NewRouter creates a dynamic stealth router backed by Store.
func NewRouter(store *config.Store, panelHandler http.Handler, logFn func(source, msg string)) *Router {
	r := &Router{
		store:        store,
		panelHandler: panelHandler,
		logFn:        logFn,
	}
	r.cfPrefixes = parseCIDRs(defaultCloudflareCIDRs)
	r.ReloadCert()
	r.rebuildXrayProxy(store.Snapshot().Settings.XrayPort)
	return r
}

func (r *Router) SetListenerInfo(info ListenerInfo) {
	r.mu.Lock()
	r.listenerInfo = info
	r.mu.Unlock()
}

func (r *Router) ListenerInfo() ListenerInfo {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.listenerInfo
}

// ReloadCert reloads the Origin TLS certificate from disk into memory.
func (r *Router) ReloadCert() bool {
	pair, err := r.store.LoadTLSKeyPair()
	r.mu.Lock()
	if err == nil {
		r.tlsCert = pair
	} else {
		r.tlsCert = nil
	}
	r.mu.Unlock()
	return err == nil
}

// HasCert reports whether a valid TLS certificate is currently loaded.
func (r *Router) HasCert() bool {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.tlsCert != nil
}

// GetCertificate satisfies tls.Config.GetCertificate for zero-downtime cert updates.
func (r *Router) GetCertificate(*tls.ClientHelloInfo) (*tls.Certificate, error) {
	r.mu.RLock()
	cert := r.tlsCert
	r.mu.RUnlock()
	if cert == nil {
		return nil, fmt.Errorf("no TLS certificate installed")
	}
	return cert, nil
}

// RefreshCloudflareIPs updates the in-memory Cloudflare CIDR list in the background.
func (r *Router) RefreshCloudflareIPs(ctx context.Context) {
	client := &http.Client{Timeout: 8 * time.Second}
	var cidrs []string
	for _, endpoint := range []string{
		"https://www.cloudflare.com/ips-v4",
		"https://www.cloudflare.com/ips-v6",
	} {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			continue
		}
		resp, err := client.Do(req)
		if err != nil {
			continue
		}
		body, err := io.ReadAll(io.LimitReader(resp.Body, 32768))
		resp.Body.Close()
		if err != nil || resp.StatusCode != http.StatusOK {
			continue
		}
		for _, line := range strings.Split(string(body), "\n") {
			line = strings.TrimSpace(line)
			if line != "" {
				cidrs = append(cidrs, line)
			}
		}
	}
	parsed := parseCIDRs(cidrs)
	if len(parsed) >= 10 {
		r.mu.Lock()
		r.cfPrefixes = parsed
		r.mu.Unlock()
		if r.logFn != nil {
			r.logFn("router", fmt.Sprintf("Synced %d Cloudflare IP ranges", len(parsed)))
		}
	}
}

func (r *Router) rebuildXrayProxy(port int) {
	target, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", port))
	rp := &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(target)
			// Preserve original Host header (matching Nginx `proxy_set_header Host $host`)
			pr.Out.Host = pr.In.Host
			pr.SetXForwarded()
		},
		// Flush immediately for full-duplex XHTTP packet-up / stream-up without buffering
		FlushInterval: -1,
		Transport: &http.Transport{
			Proxy:                 nil,
			DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			ForceAttemptHTTP2:     false,
			MaxIdleConns:          256,
			MaxIdleConnsPerHost:   256,
			IdleConnTimeout:       300 * time.Second,
			ResponseHeaderTimeout: 0,
			DisableCompression:    true,
		},
		ErrorHandler: func(w http.ResponseWriter, req *http.Request, err error) {
			if r.logFn != nil && req.Context().Err() == nil {
				r.logFn("proxy", "XHTTP upstream error: "+err.Error())
			}
			w.WriteHeader(http.StatusBadGateway)
		},
	}

	r.mu.Lock()
	r.xrayProxy = rp
	r.xrayPort = port
	r.mu.Unlock()
}

func (r *Router) getXrayProxy(port int) *httputil.ReverseProxy {
	r.mu.RLock()
	rp := r.xrayProxy
	curPort := r.xrayPort
	r.mu.RUnlock()
	if rp == nil || curPort != port {
		r.rebuildXrayProxy(port)
		r.mu.RLock()
		rp = r.xrayProxy
		r.mu.RUnlock()
	}
	return rp
}

// ServeHTTP routes incoming requests stealthily on a single port.
func (r *Router) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	st := r.store.Snapshot()
	settings := st.Settings

	// 1. Optional PaaS HTTP health probe (only active when HEALTH_PATH is explicitly set)
	if settings.HealthPath != "" && req.URL.Path == settings.HealthPath {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"status":"ok"}`))
		return
	}

	// 2. Optional Cloudflare-only IP filter (always permits loopback healthchecks)
	if settings.CFOnlyProxy && !r.isAllowedClient(req.RemoteAddr) {
		r.serveDecoy(w, settings.DecoyMode)
		return
	}

	// 3. Xray XHTTP relay (exact match or prefix match like /cdn-assets-xxxx/<session>/<seq>)
	if matchesPathPrefix(req.URL.Path, settings.XHTTPPath) {
		r.getXrayProxy(settings.XrayPort).ServeHTTP(w, req)
		return
	}

	// 4. Secret Admin Panel path
	if matchesPathPrefix(req.URL.Path, settings.PanelPath) {
		r.servePanel(w, req, settings.PanelPath)
		return
	}

	// 5. Optional per-user subscription endpoint (/sub/<token>)
	if settings.EnableSubLink && strings.HasPrefix(req.URL.Path, "/sub/") {
		token := strings.TrimPrefix(req.URL.Path, "/sub/")
		if token != "" && !strings.Contains(token, "/") {
			if r.serveSubscription(w, st, token) {
				return
			}
		}
	}

	// 6. Decoy fallback for scanners and root probes
	r.serveDecoy(w, settings.DecoyMode)
}

func (r *Router) servePanel(w http.ResponseWriter, req *http.Request, panelPath string) {
	// Ensure trailing slash on base panel URL so relative assets resolve properly
	if req.URL.Path == panelPath {
		http.Redirect(w, req, panelPath+"/", http.StatusMovedPermanently)
		return
	}
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "no-referrer")

	http.StripPrefix(panelPath, r.panelHandler).ServeHTTP(w, req)
}

func (r *Router) serveSubscription(w http.ResponseWriter, st config.State, token string) bool {
	now := time.Now().UTC()
	for _, u := range st.Users {
		if u.SubToken != token {
			continue
		}
		if !u.Enabled {
			return false
		}
		if u.ExpiresAt != nil && now.After(*u.ExpiresAt) {
			return false
		}
		if u.QuotaBytes > 0 && (u.UsedUpBytes+u.UsedDownBytes) >= u.QuotaBytes {
			return false
		}

		links := []string{config.BuildVLESSLink(u, st.Settings, st.Settings.CFEdgeIP)}
		seen := map[string]bool{st.Settings.CFEdgeIP: true}
		for _, ip := range st.Settings.BackupEdgeIPs {
			ip = strings.TrimSpace(ip)
			if ip == "" || seen[ip] {
				continue
			}
			seen[ip] = true
			links = append(links, config.BuildVLESSLink(u, st.Settings, ip))
		}

		encoded := base64.StdEncoding.EncodeToString([]byte(strings.Join(links, "\n")))
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Profile-Update-Interval", "12")
		if u.QuotaBytes > 0 || u.ExpiresAt != nil {
			expireUnix := int64(0)
			if u.ExpiresAt != nil {
				expireUnix = u.ExpiresAt.Unix()
			}
			w.Header().Set("Subscription-Userinfo", fmt.Sprintf(
				"upload=%d; download=%d; total=%d; expire=%d",
				u.UsedUpBytes, u.UsedDownBytes, u.QuotaBytes, expireUnix,
			))
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(encoded))
		return true
	}
	return false
}

func (r *Router) serveDecoy(w http.ResponseWriter, mode string) {
	switch mode {
	case "blank":
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("<!doctype html><html><head><title>Welcome</title></head><body></body></html>"))
	case "nginx":
		w.Header().Set("Content-Type", "text/html")
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte("<html>\r\n<head><title>404 Not Found</title></head>\r\n<body>\r\n<center><h1>404 Not Found</h1></center>\r\n<hr><center>nginx</center>\r\n</body>\r\n</html>\r\n"))
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func (r *Router) isAllowedClient(remoteAddr string) bool {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = remoteAddr
	}
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return false
	}
	addr = addr.Unmap()
	if addr.IsLoopback() || addr.IsPrivate() {
		return true
	}
	r.mu.RLock()
	prefixes := r.cfPrefixes
	r.mu.RUnlock()
	for _, p := range prefixes {
		if p.Contains(addr) {
			return true
		}
	}
	return false
}

func matchesPathPrefix(reqPath, basePath string) bool {
	if basePath == "" || basePath == "/" {
		return false
	}
	return reqPath == basePath || strings.HasPrefix(reqPath, basePath+"/")
}

func parseCIDRs(raw []string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(raw))
	for _, s := range raw {
		if p, err := netip.ParsePrefix(strings.TrimSpace(s)); err == nil {
			out = append(out, p)
		}
	}
	return out
}
