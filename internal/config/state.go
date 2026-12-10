package config

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	DefaultEdgeIP      = "172.64.151.167"
	DefaultXrayPort    = 10000
	DefaultXrayAPIPort = 10085
	DefaultAdminUser   = "admin"
	pbkdf2Iterations   = 210000
	pbkdf2KeyLen       = 32
)

var (
	uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	pathPattern = regexp.MustCompile(`^/[a-zA-Z0-9._~/-]+$`)
)

// User represents a single VLESS client account managed by KingStealth.
type User struct {
	ID            string     `json:"id"`
	Label         string     `json:"label"`
	Enabled       bool       `json:"enabled"`
	CreatedAt     time.Time  `json:"createdAt"`
	ExpiresAt     *time.Time `json:"expiresAt,omitempty"`
	QuotaBytes    int64      `json:"quotaBytes,omitempty"`
	UsedUpBytes   int64      `json:"usedUpBytes"`
	UsedDownBytes int64      `json:"usedDownBytes"`
	SubToken      string     `json:"subToken"`
	Note          string     `json:"note,omitempty"`
}

// Settings holds runtime VPN, stealth, outbound, and panel settings.
type Settings struct {
	CFDomain         string   `json:"cfDomain"`
	CFEdgeIP         string   `json:"cfEdgeIP"`
	BackupEdgeIPs    []string `json:"backupEdgeIPs"`
	XHTTPPath        string   `json:"xhttpPath"`
	XHTTPMode        string   `json:"xhttpMode"`
	PanelPath        string   `json:"panelPath"`
	DecoyMode        string   `json:"decoyMode"` // "404", "blank", "nginx"
	TLSMode          string   `json:"tlsMode"`   // "auto", "on", "off"
	LogLevel         string   `json:"logLevel"`  // "warning", "error", "info", "none"
	EnableWarp       bool     `json:"enableWarp"`
	WarpProxyAddr    string   `json:"warpProxyAddr"` // e.g., "127.0.0.1:40000" or "warp:1080"
	BlockPrivateIP   bool     `json:"blockPrivateIP"`
	BlockBitTorrent  bool     `json:"blockBitTorrent"`
	BlockAds         bool     `json:"blockAds"`
	CFOnlyProxy      bool     `json:"cfOnlyProxy"`
	EnableSubLink    bool     `json:"enableSubLink"`
	XrayPort         int      `json:"xrayPort"`
	XrayAPIPort      int      `json:"xrayAPIPort"`
	HealthPath       string   `json:"healthPath"`
	ClientPort       int      `json:"clientPort"`       // External port shown in vless:// links (default 443)
	ClientTLS        bool     `json:"clientTLS"`        // External TLS in vless:// links (default true)
	ClientFingerprint string  `json:"clientFingerprint"` // default "chrome"
}

// AuthState stores admin credentials and signing key.
type AuthState struct {
	Username      string `json:"username"`
	PasswordHash  string `json:"passwordHash"` // base64(salt):base64(hash)
	SessionSecret string `json:"sessionSecret"`
}

// State is the full persisted configuration file (/data/state.json).
type State struct {
	Version   int       `json:"version"`
	UpdatedAt time.Time `json:"updatedAt"`
	Auth      AuthState `json:"auth"`
	Settings  Settings  `json:"settings"`
	Users     []User    `json:"users"`
}

// CertInfo describes an installed Cloudflare Origin / TLS certificate.
type CertInfo struct {
	Installed bool      `json:"installed"`
	Subject   string    `json:"subject,omitempty"`
	Issuer    string    `json:"issuer,omitempty"`
	DNSNames  []string  `json:"dnsNames,omitempty"`
	NotBefore time.Time `json:"notBefore,omitempty"`
	NotAfter  time.Time `json:"notAfter,omitempty"`
	CertPath  string    `json:"certPath,omitempty"`
}

// BootInfo captures generated first-boot secrets so startup logs can display them once.
type BootInfo struct {
	GeneratedPassword string
	GeneratedPanel    bool
	GeneratedPrimary  string
}

// Store provides thread-safe access to State and TLS certificate files on disk.
type Store struct {
	mu       sync.RWMutex
	dataDir  string
	state    State
	bootInfo BootInfo
}

// LoadOrInit initializes the Store from dataDir/state.json or bootstraps from env vars.
func LoadOrInit(dataDir string) (*Store, error) {
	if err := os.MkdirAll(dataDir, 0o750); err != nil {
		return nil, fmt.Errorf("create data dir: %w", err)
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "certs"), 0o750); err != nil {
		return nil, fmt.Errorf("create certs dir: %w", err)
	}

	s := &Store{dataDir: dataDir}
	statePath := s.StatePath()

	if raw, err := os.ReadFile(statePath); err == nil {
		if err := json.Unmarshal(raw, &s.state); err != nil {
			return nil, fmt.Errorf("parse %s: %w", statePath, err)
		}
		s.applyDefaultsAndEnvOverrides(false)
	} else if errors.Is(err, os.ErrNotExist) {
		s.state = State{Version: 1}
		s.applyDefaultsAndEnvOverrides(true)
	} else {
		return nil, fmt.Errorf("read %s: %w", statePath, err)
	}

	if err := s.importEnvCertsIfPresent(); err != nil {
		return nil, err
	}

	if err := s.saveLocked(); err != nil {
		return nil, err
	}
	return s, nil
}

func (s *Store) DataDir() string       { return s.dataDir }
func (s *Store) StatePath() string     { return filepath.Join(s.dataDir, "state.json") }
func (s *Store) XrayConfigPath() string { return filepath.Join(s.dataDir, "xray-config.json") }
func (s *Store) CertPath() string      { return filepath.Join(s.dataDir, "certs", "origin.pem") }
func (s *Store) KeyPath() string       { return filepath.Join(s.dataDir, "certs", "origin.key") }
func (s *Store) BootInfo() BootInfo    { return s.bootInfo }

func (s *Store) applyDefaultsAndEnvOverrides(firstBoot bool) {
	st := &s.state.Settings

	// First-boot defaults
	if st.CFEdgeIP == "" {
		st.CFEdgeIP = DefaultEdgeIP
	}
	if st.BackupEdgeIPs == nil {
		st.BackupEdgeIPs = []string{"104.16.125.32", "104.18.32.7"}
	}
	if st.XHTTPPath == "" {
		st.XHTTPPath = "/cdn-assets-" + RandomHex(4)
	}
	if st.XHTTPMode == "" {
		st.XHTTPMode = "packet-up"
	}
	if st.PanelPath == "" {
		st.PanelPath = "/panel-" + RandomHex(5)
		s.bootInfo.GeneratedPanel = true
	}
	if st.DecoyMode == "" {
		st.DecoyMode = "404"
	}
	if st.TLSMode == "" {
		st.TLSMode = "auto"
	}
	if st.LogLevel == "" {
		st.LogLevel = "warning"
	}
	if st.WarpProxyAddr == "" {
		st.WarpProxyAddr = "127.0.0.1:40000"
	}
	if st.XrayPort == 0 {
		st.XrayPort = DefaultXrayPort
	}
	if st.XrayAPIPort == 0 {
		st.XrayAPIPort = DefaultXrayAPIPort
	}
	if st.ClientPort == 0 {
		st.ClientPort = 443
	}
	if st.ClientFingerprint == "" {
		st.ClientFingerprint = "chrome"
	}
	if firstBoot {
		st.BlockPrivateIP = true
		st.EnableSubLink = true
		st.ClientTLS = true
	}

	// Environment variable overrides (applied on first boot or when explicitly set)
	if v := strings.TrimSpace(os.Getenv("CF_DOMAIN")); v != "" && (firstBoot || st.CFDomain == "") {
		st.CFDomain = v
	}
	if v := strings.TrimSpace(os.Getenv("CF_EDGE_IP")); v != "" && firstBoot {
		st.CFEdgeIP = v
	}
	if v := strings.TrimSpace(os.Getenv("XHTTP_PATH")); v != "" && firstBoot {
		st.XHTTPPath = NormalizePath(v)
	}
	if v := strings.TrimSpace(os.Getenv("PANEL_PATH")); v != "" {
		st.PanelPath = NormalizePath(v)
		s.bootInfo.GeneratedPanel = false
	}
	if v := strings.TrimSpace(os.Getenv("DECOY_MODE")); v != "" && firstBoot {
		st.DecoyMode = v
	}
	if v := strings.TrimSpace(os.Getenv("TLS_MODE")); v != "" {
		st.TLSMode = strings.ToLower(v)
	}
	if v := strings.TrimSpace(os.Getenv("HEALTH_PATH")); v != "" {
		st.HealthPath = NormalizePath(v)
	}
	if v := strings.TrimSpace(os.Getenv("ENABLE_WARP")); v != "" && firstBoot {
		st.EnableWarp = parseBoolEnv(v)
	}
	if v := strings.TrimSpace(os.Getenv("WARP_PROXY_ADDR")); v != "" && firstBoot {
		st.WarpProxyAddr = v
	}
	if v := strings.TrimSpace(os.Getenv("CF_ONLY_PROXY")); v != "" && firstBoot {
		st.CFOnlyProxy = parseBoolEnv(v)
	}

	// Auth initialization
	if s.state.Auth.Username == "" {
		s.state.Auth.Username = DefaultAdminUser
	}
	if v := strings.TrimSpace(os.Getenv("ADMIN_USER")); v != "" && firstBoot {
		s.state.Auth.Username = v
	}
	if s.state.Auth.SessionSecret == "" {
		s.state.Auth.SessionSecret = RandomHex(32)
	}
	if s.state.Auth.PasswordHash == "" {
		pw := strings.TrimSpace(os.Getenv("ADMIN_PASS"))
		if pw == "" {
			pw = RandomToken(14)
			s.bootInfo.GeneratedPassword = pw
		}
		hash, err := HashPassword(pw)
		if err == nil {
			s.state.Auth.PasswordHash = hash
		}
	} else if v := strings.TrimSpace(os.Getenv("ADMIN_PASS_RESET")); v != "" {
		if hash, err := HashPassword(v); err == nil {
			s.state.Auth.PasswordHash = hash
		}
	}

	// Ensure at least one initial user on first boot
	if firstBoot && len(s.state.Users) == 0 {
		id := strings.TrimSpace(os.Getenv("INITIAL_UUID"))
		if !IsValidUUID(id) {
			id = NewUUID()
		}
		label := strings.TrimSpace(os.Getenv("INITIAL_USER_LABEL"))
		if label == "" {
			label = "primary"
		}
		s.state.Users = []User{{
			ID:        id,
			Label:     label,
			Enabled:   true,
			CreatedAt: time.Now().UTC(),
			SubToken:  RandomHex(16),
		}}
		s.bootInfo.GeneratedPrimary = id
	}

	// Ensure all existing users have SubToken
	for i := range s.state.Users {
		if s.state.Users[i].SubToken == "" {
			s.state.Users[i].SubToken = RandomHex(16)
		}
	}
}

func (s *Store) importEnvCertsIfPresent() error {
	certFile := strings.TrimSpace(os.Getenv("CF_CERT_FILE"))
	keyFile := strings.TrimSpace(os.Getenv("CF_KEY_FILE"))
	certPEM := os.Getenv("CF_CERT_PEM")
	keyPEM := os.Getenv("CF_KEY_PEM")

	if certPEM != "" && keyPEM != "" {
		// Support escaped \n in single-line env vars (common on Railway/Render/Fly)
		certBytes := []byte(strings.ReplaceAll(certPEM, `\n`, "\n"))
		keyBytes := []byte(strings.ReplaceAll(keyPEM, `\n`, "\n"))
		return s.SaveCertBytes(certBytes, keyBytes)
	}
	if certFile != "" && keyFile != "" {
		certBytes, err := os.ReadFile(certFile)
		if err != nil {
			return fmt.Errorf("read CF_CERT_FILE: %w", err)
		}
		keyBytes, err := os.ReadFile(keyFile)
		if err != nil {
			return fmt.Errorf("read CF_KEY_FILE: %w", err)
		}
		return s.SaveCertBytes(certBytes, keyBytes)
	}
	return nil
}

// Snapshot returns a deep copy of the current State.
func (s *Store) Snapshot() State {
	s.mu.RLock()
	defer s.mu.RUnlock()
	cp := s.state
	cp.Users = make([]User, len(s.state.Users))
	copy(cp.Users, s.state.Users)
	cp.Settings.BackupEdgeIPs = append([]string(nil), s.state.Settings.BackupEdgeIPs...)
	return cp
}

// Update atomically mutates State under lock and writes it to disk.
func (s *Store) Update(fn func(st *State) error) (State, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	// Work on a deep copy so failed mutations never corrupt memory.
	raw, _ := json.Marshal(s.state)
	var draft State
	_ = json.Unmarshal(raw, &draft)

	if err := fn(&draft); err != nil {
		return s.state, err
	}
	draft.UpdatedAt = time.Now().UTC()
	s.state = draft
	if err := s.saveLocked(); err != nil {
		return s.state, err
	}
	return s.state, nil
}

func (s *Store) saveLocked() error {
	raw, err := json.MarshalIndent(s.state, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal state: %w", err)
	}
	tmp := s.StatePath() + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return fmt.Errorf("write temp state: %w", err)
	}
	if err := os.Rename(tmp, s.StatePath()); err != nil {
		return fmt.Errorf("rename state: %w", err)
	}
	return nil
}

// SaveCertBytes validates and persists a TLS certificate/key pair.
func (s *Store) SaveCertBytes(certPEM, keyPEM []byte) error {
	if _, err := ValidateCertPair(certPEM, keyPEM); err != nil {
		return err
	}
	if err := os.WriteFile(s.CertPath(), certPEM, 0o644); err != nil {
		return fmt.Errorf("write cert: %w", err)
	}
	if err := os.WriteFile(s.KeyPath(), keyPEM, 0o600); err != nil {
		return fmt.Errorf("write key: %w", err)
	}
	return nil
}

// ClearCerts removes stored Origin certificate & key.
func (s *Store) ClearCerts() error {
	_ = os.Remove(s.CertPath())
	_ = os.Remove(s.KeyPath())
	return nil
}

// LoadTLSKeyPair loads the stored TLS certificate if present and valid.
func (s *Store) LoadTLSKeyPair() (*tls.Certificate, error) {
	certBytes, err := os.ReadFile(s.CertPath())
	if err != nil {
		return nil, err
	}
	keyBytes, err := os.ReadFile(s.KeyPath())
	if err != nil {
		return nil, err
	}
	pair, err := tls.X509KeyPair(certBytes, keyBytes)
	if err != nil {
		return nil, err
	}
	return &pair, nil
}

// CertInfo returns metadata about the installed certificate, if any.
func (s *Store) CertInfo() CertInfo {
	certBytes, err := os.ReadFile(s.CertPath())
	if err != nil {
		return CertInfo{Installed: false}
	}
	keyBytes, err := os.ReadFile(s.KeyPath())
	if err != nil {
		return CertInfo{Installed: false}
	}
	info, err := ValidateCertPair(certBytes, keyBytes)
	if err != nil {
		return CertInfo{Installed: false}
	}
	info.CertPath = s.CertPath()
	return info
}

// ValidateCertPair verifies PEM encoding and that certificate & private key match.
func ValidateCertPair(certPEM, keyPEM []byte) (CertInfo, error) {
	if _, err := tls.X509KeyPair(certPEM, keyPEM); err != nil {
		return CertInfo{}, fmt.Errorf("invalid certificate/key pair: %w", err)
	}
	block, _ := pem.Decode(certPEM)
	if block == nil {
		return CertInfo{}, errors.New("certificate PEM block not found")
	}
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return CertInfo{}, fmt.Errorf("parse x509 certificate: %w", err)
	}
	return CertInfo{
		Installed: true,
		Subject:   leaf.Subject.String(),
		Issuer:    leaf.Issuer.String(),
		DNSNames:  leaf.DNSNames,
		NotBefore: leaf.NotBefore,
		NotAfter:  leaf.NotAfter,
	}, nil
}

// BuildVLESSLink constructs the canonical vless:// import URL matching kingstealth scripts.
func BuildVLESSLink(u User, st Settings, edgeIPOverride string) string {
	edgeIP := strings.TrimSpace(edgeIPOverride)
	if edgeIP == "" {
		edgeIP = st.CFEdgeIP
	}
	if edgeIP == "" {
		edgeIP = st.CFDomain
	}
	if edgeIP == "" {
		edgeIP = DefaultEdgeIP
	}
	port := st.ClientPort
	if port <= 0 {
		port = 443
	}
	remark := u.Label
	if remark == "" {
		remark = "KingStealth-VLESS-XHTTP"
	}
	if edgeIPOverride != "" && edgeIPOverride != st.CFEdgeIP {
		remark = remark + "-" + edgeIPOverride
	}

	mode := st.XHTTPMode
	if mode == "" {
		mode = "packet-up"
	}
	fp := st.ClientFingerprint
	if fp == "" {
		fp = "chrome"
	}

	q := url.Values{}
	q.Set("encryption", "none")
	if st.ClientTLS {
		q.Set("security", "tls")
		if st.CFDomain != "" {
			q.Set("sni", st.CFDomain)
		}
		q.Set("fp", fp)
		q.Set("alpn", "h2")
	} else {
		q.Set("security", "none")
	}
	q.Set("type", "xhttp")
	if st.CFDomain != "" {
		q.Set("host", st.CFDomain)
	}
	q.Set("path", st.XHTTPPath)
	q.Set("mode", mode)

	hostPort := fmt.Sprintf("%s:%d", edgeIP, port)
	if strings.Contains(edgeIP, ":") && !strings.HasPrefix(edgeIP, "[") {
		hostPort = fmt.Sprintf("[%s]:%d", edgeIP, port)
	}

	return fmt.Sprintf("vless://%s@%s?%s#%s",
		u.ID,
		hostPort,
		q.Encode(),
		url.PathEscape(remark),
	)
}

// HashPassword hashes a plaintext password with PBKDF2-HMAC-SHA256.
func HashPassword(password string) (string, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	dk, err := pbkdf2.Key(sha256.New, password, salt, pbkdf2Iterations, pbkdf2KeyLen)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(salt) + ":" + base64.StdEncoding.EncodeToString(dk), nil
}

// VerifyPassword checks a plaintext password against a stored PBKDF2 hash.
func VerifyPassword(password, encoded string) bool {
	parts := strings.Split(encoded, ":")
	if len(parts) != 2 {
		return false
	}
	salt, err := base64.StdEncoding.DecodeString(parts[0])
	if err != nil {
		return false
	}
	expected, err := base64.StdEncoding.DecodeString(parts[1])
	if err != nil {
		return false
	}
	dk, err := pbkdf2.Key(sha256.New, password, salt, pbkdf2Iterations, len(expected))
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare(dk, expected) == 1
}

// NewUUID generates a random RFC 4122 UUIDv4.
func NewUUID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func IsValidUUID(s string) bool {
	return uuidPattern.MatchString(s)
}

func RandomHex(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func RandomToken(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func NormalizePath(p string) string {
	p = strings.TrimSpace(p)
	if p == "" {
		return "/"
	}
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	for len(p) > 1 && strings.HasSuffix(p, "/") {
		p = strings.TrimSuffix(p, "/")
	}
	return p
}

func IsValidPath(p string) bool {
	return p != "/" && pathPattern.MatchString(p) && !strings.Contains(p, "..")
}

func parseBoolEnv(v string) bool {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}
