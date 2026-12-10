package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/poVvisal/kingstealth/internal/api"
	"github.com/poVvisal/kingstealth/internal/config"
	"github.com/poVvisal/kingstealth/internal/proxy"
	"github.com/poVvisal/kingstealth/internal/web"
	"github.com/poVvisal/kingstealth/internal/xray"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		os.Exit(runHealthcheck())
	}

	dataDir := strings.TrimSpace(os.Getenv("DATA_DIR"))
	if dataDir == "" {
		dataDir = "/data"
	}

	store, err := config.LoadOrInit(dataDir)
	if err != nil {
		log.Fatalf("kingstealth: failed to initialize state: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	xrayMgr := xray.NewManager(store)
	if err := xrayMgr.Start(ctx); err != nil {
		log.Fatalf("kingstealth: failed to start xray manager: %v", err)
	}
	defer xrayMgr.Stop()

	staticFS, err := fs.Sub(web.StaticFS, "static")
	if err != nil {
		log.Fatalf("kingstealth: embedded web assets missing: %v", err)
	}

	var router *proxy.Router
	apiServer := api.NewServer(store, xrayMgr, staticFS, func() *proxy.Router { return router })
	router = proxy.NewRouter(store, apiServer, xrayMgr.AppendLog)

	// Background Cloudflare IP sync (every 24h)
	go func() {
		router.RefreshCloudflareIPs(ctx)
		ticker := time.NewTicker(24 * time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				router.RefreshCloudflareIPs(ctx)
			}
		}
	}()

	st := store.Snapshot()
	useTLS, addr := resolveListener(st.Settings.TLSMode, router.HasCert())

	modeLabel := "http-paas"
	if useTLS {
		modeLabel = "tls-origin"
	}
	router.SetListenerInfo(proxy.ListenerInfo{
		ListenAddr: addr,
		TLSEnabled: useTLS,
		Mode:       modeLabel,
	})

	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	if useTLS {
		protocols.SetHTTP2(true)
	} else {
		protocols.SetUnencryptedHTTP2(true)
	}

	httpServer := &http.Server{
		Addr:              addr,
		Handler:           router,
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       300 * time.Second,
		// ReadTimeout and WriteTimeout intentionally 0 so long-lived XHTTP streams stay open
		Protocols: protocols,
	}

	if useTLS {
		httpServer.TLSConfig = &tls.Config{
			MinVersion:     tls.VersionTLS12,
			GetCertificate: router.GetCertificate,
			NextProtos:     []string{"h2", "http/1.1"},
		}
	}

	printBanner(store, addr, useTLS, modeLabel)

	errCh := make(chan error, 1)
	go func() {
		var serveErr error
		if useTLS {
			serveErr = httpServer.ListenAndServeTLS("", "")
		} else {
			serveErr = httpServer.ListenAndServe()
		}
		if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			errCh <- serveErr
		}
		close(errCh)
	}()

	select {
	case <-ctx.Done():
		log.Println("kingstealth: shutting down gracefully...")
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = httpServer.Shutdown(shutdownCtx)
	case serveErr := <-errCh:
		if serveErr != nil {
			log.Fatalf("kingstealth: listener failed: %v", serveErr)
		}
	}
}

func resolveListener(tlsMode string, hasCert bool) (useTLS bool, addr string) {
	switch strings.ToLower(strings.TrimSpace(tlsMode)) {
	case "on", "true", "tls":
		useTLS = true
	case "off", "false", "http":
		useTLS = false
	default: // "auto"
		useTLS = hasCert
	}

	port := strings.TrimSpace(os.Getenv("PORT"))
	if port == "" {
		if useTLS {
			port = "8443"
		} else {
			port = "8080"
		}
	}
	bind := strings.TrimSpace(os.Getenv("BIND_ADDR"))
	if bind == "" {
		bind = "0.0.0.0"
	}
	return useTLS, net.JoinHostPort(bind, port)
}

func printBanner(store *config.Store, addr string, useTLS bool, mode string) {
	st := store.Snapshot()
	boot := store.BootInfo()
	scheme := "http"
	if useTLS {
		scheme = "https"
	}
	host := st.Settings.CFDomain
	if host == "" {
		host = addr
	}

	fmt.Println("==============================================================")
	fmt.Println("  KingStealth — VLESS + XHTTP + Control Plane")
	fmt.Println("==============================================================")
	fmt.Printf("  Listener Mode  : %s (%s)\n", mode, addr)
	fmt.Printf("  XHTTP Path     : %s (mode: %s)\n", st.Settings.XHTTPPath, st.Settings.XHTTPMode)
	fmt.Printf("  Admin Panel    : %s://%s%s/\n", scheme, host, st.Settings.PanelPath)
	fmt.Printf("  Admin User     : %s\n", st.Auth.Username)
	if boot.GeneratedPassword != "" {
		fmt.Printf("  Admin Password : %s  (auto-generated — save this!)\n", boot.GeneratedPassword)
	}
	if boot.GeneratedPrimary != "" {
		fmt.Printf("  Primary UUID   : %s\n", boot.GeneratedPrimary)
	}
	fmt.Println("==============================================================")
}

func runHealthcheck() int {
	dataDir := strings.TrimSpace(os.Getenv("DATA_DIR"))
	if dataDir == "" {
		dataDir = "/data"
	}
	store, err := config.LoadOrInit(dataDir)
	if err != nil {
		fmt.Fprintf(os.Stderr, "healthcheck: state error: %v\n", err)
		return 1
	}
	st := store.Snapshot()
	_, certErr := store.LoadTLSKeyPair()
	useTLS, addr := resolveListener(st.Settings.TLSMode, certErr == nil)
	_, port, _ := net.SplitHostPort(addr)
	if port == "" {
		port = "8080"
	}

	scheme := "http"
	if useTLS {
		scheme = "https"
	}
	client := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, // loopback probe only
		},
	}
	probeURL := fmt.Sprintf("%s://127.0.0.1:%s/", scheme, port)
	resp, err := client.Get(probeURL)
	if err != nil {
		fmt.Fprintf(os.Stderr, "healthcheck: listener unreachable: %v\n", err)
		return 1
	}
	resp.Body.Close()

	// Also verify Xray loopback inbound is accepting TCP connections
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", st.Settings.XrayPort), 2*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "healthcheck: xray inbound unreachable: %v\n", err)
		return 1
	}
	conn.Close()
	return 0
}
