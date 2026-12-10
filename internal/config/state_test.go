package config

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"strings"
	"testing"
	"time"
)

func TestStoreBootstrapAndPersistence(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("CF_DOMAIN", "vpn.example.com")
	t.Setenv("ADMIN_PASS", "super-secret-pass")
	t.Setenv("PANEL_PATH", "/secret-admin")

	store, err := LoadOrInit(dir)
	if err != nil {
		t.Fatalf("LoadOrInit failed: %v", err)
	}
	st := store.Snapshot()
	if st.Settings.CFDomain != "vpn.example.com" {
		t.Fatalf("expected CFDomain vpn.example.com, got %q", st.Settings.CFDomain)
	}
	if st.Settings.PanelPath != "/secret-admin" {
		t.Fatalf("expected PanelPath /secret-admin, got %q", st.Settings.PanelPath)
	}
	if len(st.Users) != 1 || !IsValidUUID(st.Users[0].ID) {
		t.Fatalf("expected 1 initial valid user, got %+v", st.Users)
	}
	if !VerifyPassword("super-secret-pass", st.Auth.PasswordHash) {
		t.Fatal("expected admin password verification to succeed")
	}
	if VerifyPassword("wrong-pass", st.Auth.PasswordHash) {
		t.Fatal("expected wrong password to fail verification")
	}

	// Reload from disk and verify persistence
	store2, err := LoadOrInit(dir)
	if err != nil {
		t.Fatalf("second LoadOrInit failed: %v", err)
	}
	if store2.Snapshot().Users[0].ID != st.Users[0].ID {
		t.Fatal("expected primary user UUID to persist across reloads")
	}
}

func TestBuildVLESSLink(t *testing.T) {
	u := User{ID: "3ab3a966-1234-4567-89ab-cdef01234567", Label: "alice"}
	st := Settings{
		CFDomain:          "kingczin.me",
		CFEdgeIP:          "172.64.151.167",
		XHTTPPath:         "/cdn-assets-deadbeef",
		XHTTPMode:         "packet-up",
		ClientPort:        443,
		ClientTLS:         true,
		ClientFingerprint: "chrome",
	}
	link := BuildVLESSLink(u, st, "")
	for _, want := range []string{
		"vless://3ab3a966-1234-4567-89ab-cdef01234567@172.64.151.167:443?",
		"encryption=none",
		"security=tls",
		"sni=kingczin.me",
		"type=xhttp",
		"mode=packet-up",
		"alpn=h2",
		"#alice",
	} {
		if !strings.Contains(link, want) {
			t.Errorf("expected link %q to contain %q", link, want)
		}
	}
}

func TestValidateCertPair(t *testing.T) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "vpn.example.com"},
		DNSNames:     []string{"vpn.example.com", "*.example.com"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})

	info, err := ValidateCertPair(certPEM, keyPEM)
	if err != nil {
		t.Fatalf("expected valid cert pair, got: %v", err)
	}
	if !info.Installed || len(info.DNSNames) != 2 {
		t.Fatalf("unexpected cert info: %+v", info)
	}
}
