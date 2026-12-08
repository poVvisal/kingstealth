package api

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/poVvisal/kingstealth/internal/config"
	"github.com/poVvisal/kingstealth/internal/proxy"
	"github.com/poVvisal/kingstealth/internal/xray"
)

const (
	sessionCookieName = "ks_session"
	sessionTTL        = 24 * time.Hour
	maxBodyBytes      = 1 << 20 // 1 MiB
)

// Server handles Panel REST API endpoints and serves the embedded static frontend.
type Server struct {
	store     *config.Store
	xrayMgr   *xray.Manager
	routerFn  func() *proxy.Router
	startedAt time.Time
	webFS     fs.FS
	mux       *http.ServeMux
	limiter   *rateLimiter
}

// NewServer constructs the Panel API & static web server.
func NewServer(store *config.Store, xrayMgr *xray.Manager, webFS fs.FS, routerFn func() *proxy.Router) *Server {
	s := &Server{
		store:     store,
		xrayMgr:   xrayMgr,
		routerFn:  routerFn,
		startedAt: time.Now().UTC(),
		webFS:     webFS,
		mux:       http.NewServeMux(),
		limiter:   newRateLimiter(8, 5*time.Minute),
	}
	s.registerRoutes()
	return s
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.mux.ServeHTTP(w, r)
}

func (s *Server) registerRoutes() {
	// Auth endpoints (public inside secret PANEL_PATH)
	s.mux.HandleFunc("GET /api/auth/me", s.handleAuthMe)
	s.mux.HandleFunc("POST /api/auth/login", s.handleLogin)
	s.mux.HandleFunc("POST /api/auth/logout", s.handleLogout)
	s.mux.HandleFunc("POST /api/auth/password", s.requireAuth(s.handleChangePassword))

	// Status & diagnostics
	s.mux.HandleFunc("GET /api/status", s.requireAuth(s.handleStatus))
	s.mux.HandleFunc("GET /api/egress", s.requireAuth(s.handleEgress))
	s.mux.HandleFunc("GET /api/logs", s.requireAuth(s.handleLogs))
	s.mux.HandleFunc("GET /api/xray/config", s.requireAuth(s.handleXrayConfig))
	s.mux.HandleFunc("POST /api/xray/restart", s.requireAuth(s.handleXrayRestart))

	// Users CRUD
	s.mux.HandleFunc("GET /api/users", s.requireAuth(s.handleListUsers))
	s.mux.HandleFunc("POST /api/users", s.requireAuth(s.handleCreateUser))
	s.mux.HandleFunc("PATCH /api/users/{id}", s.requireAuth(s.handleUpdateUser))
	s.mux.HandleFunc("DELETE /api/users/{id}", s.requireAuth(s.handleDeleteUser))
	s.mux.HandleFunc("POST /api/users/{id}/reset-stats", s.requireAuth(s.handleResetUserStats))

	// Core Settings & Certs
	s.mux.HandleFunc("GET /api/settings", s.requireAuth(s.handleGetSettings))
	s.mux.HandleFunc("PUT /api/settings", s.requireAuth(s.handleUpdateSettings))
	s.mux.HandleFunc("GET /api/certs", s.requireAuth(s.handleGetCerts))
	s.mux.HandleFunc("PUT /api/certs", s.requireAuth(s.handleSaveCerts))
	s.mux.HandleFunc("DELETE /api/certs", s.requireAuth(s.handleDeleteCerts))

	// Backup & Restore
	s.mux.HandleFunc("GET /api/backup", s.requireAuth(s.handleBackup))
	s.mux.HandleFunc("POST /api/restore", s.requireAuth(s.handleRestore))

	// Static SPA assets
	fileServer := http.FileServer(http.FS(s.webFS))
	s.mux.Handle("/", fileServer)
}

// ---------- Auth & Sessions --------------------------------------------------

func (s *Server) makeSessionToken(username, secret string, exp time.Time) string {
	payload := fmt.Sprintf("%s|%d", username, exp.Unix())
	encoded := base64.RawURLEncoding.EncodeToString([]byte(payload))
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(encoded))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return encoded + "." + sig
}

func (s *Server) verifySession(r *http.Request) (string, bool) {
	cookie, err := r.Cookie(sessionCookieName)
	if err != nil || cookie.Value == "" {
		return "", false
	}
	parts := strings.Split(cookie.Value, ".")
	if len(parts) != 2 {
		return "", false
	}
	st := s.store.Snapshot()
	mac := hmac.New(sha256.New, []byte(st.Auth.SessionSecret))
	mac.Write([]byte(parts[0]))
	expectedSig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	if !hmac.Equal([]byte(parts[1]), []byte(expectedSig)) {
		return "", false
	}
	rawPayload, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return "", false
	}
	user, expStr, ok := strings.Cut(string(rawPayload), "|")
	if !ok || user != st.Auth.Username {
		return "", false
	}
	expUnix, err := strconv.ParseInt(expStr, 10, 64)
	if err != nil || time.Now().Unix() > expUnix {
		return "", false
	}
	return user, true
}

func (s *Server) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if _, ok := s.verifySession(r); !ok {
			writeError(w, http.StatusUnauthorized, "Authentication required")
			return
		}
		next(w, r)
	}
}

func (s *Server) handleAuthMe(w http.ResponseWriter, r *http.Request) {
	user, ok := s.verifySession(r)
	writeJSON(w, http.StatusOK, map[string]any{
		"authenticated": ok,
		"username":      user,
	})
}

func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if !s.limiter.allow(ip) {
		writeError(w, http.StatusTooManyRequests, "Too many failed login attempts. Wait a few minutes and try again.")
		return
	}

	var req struct {
		Username string `json:"username"`
		Password string `json:"password"`
	}
	if err := readJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid JSON request body")
		return
	}

	st := s.store.Snapshot()
	if strings.TrimSpace(req.Username) != st.Auth.Username || !config.VerifyPassword(req.Password, st.Auth.PasswordHash) {
		s.limiter.recordFailure(ip)
		writeError(w, http.StatusUnauthorized, "Invalid username or password")
		return
	}

	s.limiter.reset(ip)
	exp := time.Now().Add(sessionTTL)
	token := s.makeSessionToken(st.Auth.Username, st.Auth.SessionSecret, exp)

	secure := r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    token,
		Path:     st.Settings.PanelPath,
		Expires:  exp,
		MaxAge:   int(sessionTTL.Seconds()),
		HttpOnly: true,
		Secure:   secure,
		SameSite: http.SameSiteLaxMode,
	})

	writeJSON(w, http.StatusOK, map[string]any{
		"authenticated": true,
		"username":      st.Auth.Username,
	})
}

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	st := s.store.Snapshot()
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    "",
		Path:     st.Settings.PanelPath,
		MaxAge:   -1,
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleChangePassword(w http.ResponseWriter, r *http.Request) {
	var req struct {
		CurrentPassword string `json:"currentPassword"`
		NewUsername     string `json:"newUsername"`
		NewPassword     string `json:"newPassword"`
	}
	if err := readJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid JSON body")
		return
	}
	if len(req.NewPassword) < 8 {
		writeError(w, http.StatusBadRequest, "New password must be at least 8 characters")
		return
	}

	newHash, err := config.HashPassword(req.NewPassword)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "Failed to hash password")
		return
	}

	updated, err := s.store.Update(func(draft *config.State) error {
		if !config.VerifyPassword(req.CurrentPassword, draft.Auth.PasswordHash) {
			return errors.New("current password is incorrect")
		}
		if u := strings.TrimSpace(req.NewUsername); u != "" {
			draft.Auth.Username = u
		}
		draft.Auth.PasswordHash = newHash
		draft.Auth.SessionSecret = config.RandomHex(32)
		return nil
	})
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	// Issue fresh cookie under the rotated signing secret so current session stays valid.
	exp := time.Now().Add(sessionTTL)
	token := s.makeSessionToken(updated.Auth.Username, updated.Auth.SessionSecret, exp)
	secure := r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    token,
		Path:     updated.Settings.PanelPath,
		Expires:  exp,
		MaxAge:   int(sessionTTL.Seconds()),
		HttpOnly: true,
		Secure:   secure,
		SameSite: http.SameSiteLaxMode,
	})

	s.xrayMgr.AppendLog("panel", "Admin credentials updated")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "username": updated.Auth.Username})
}

// ---------- Status, Logs, Egress ---------------------------------------------

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	st := s.store.Snapshot()
	var totalUp, totalDown int64
	activeUsers := 0
	for _, u := range st.Users {
		totalUp += u.UsedUpBytes
		totalDown += u.UsedDownBytes
		if u.Enabled {
			activeUsers++
		}
	}

	var listener proxy.ListenerInfo
	if s.routerFn != nil {
		if rt := s.routerFn(); rt != nil {
			listener = rt.ListenerInfo()
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"uptimeSeconds": int64(time.Since(s.startedAt).Seconds()),
		"startedAt":     s.startedAt,
		"listener":      listener,
		"xray":          s.xrayMgr.Status(),
		"cert":          s.store.CertInfo(),
		"summary": map[string]any{
			"totalUsers":  len(st.Users),
			"activeUsers": activeUsers,
			"totalUp":     totalUp,
			"totalDown":   totalDown,
		},
		"settings": st.Settings,
	})
}

func (s *Server) handleEgress(w http.ResponseWriter, r *http.Request) {
	res := s.xrayMgr.CheckEgress(r.Context())
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleLogs(w http.ResponseWriter, r *http.Request) {
	limit := 150
	if q := r.URL.Query().Get("limit"); q != "" {
		if n, err := strconv.Atoi(q); err == nil && n > 0 && n <= 400 {
			limit = n
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"logs": s.xrayMgr.Logs(limit),
	})
}

func (s *Server) handleXrayConfig(w http.ResponseWriter, r *http.Request) {
	raw, err := xray.BuildXrayConfig(s.store.Snapshot())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"config": string(raw),
	})
}

func (s *Server) handleXrayRestart(w http.ResponseWriter, r *http.Request) {
	if err := s.xrayMgr.ApplyAndReload(s.store.Snapshot()); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---------- Users CRUD -------------------------------------------------------

type userDTO struct {
	config.User
	VlessLink string `json:"vlessLink"`
	SubPath   string `json:"subPath"`
}

func buildUserDTO(u config.User, st config.Settings, edgeIP string) userDTO {
	return userDTO{
		User:      u,
		VlessLink: config.BuildVLESSLink(u, st, edgeIP),
		SubPath:   "/sub/" + u.SubToken,
	}
}

func (s *Server) handleListUsers(w http.ResponseWriter, r *http.Request) {
	// Refresh stats synchronously when user opens/refreshes Users tab
	s.xrayMgr.CollectStatsAndEnforce()

	st := s.store.Snapshot()
	edgeIP := strings.TrimSpace(r.URL.Query().Get("edgeIP"))
	items := make([]userDTO, 0, len(st.Users))
	for _, u := range st.Users {
		items = append(items, buildUserDTO(u, st.Settings, edgeIP))
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"users":    items,
		"settings": st.Settings,
	})
}

func (s *Server) handleCreateUser(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Label      string     `json:"label"`
		UUID       string     `json:"uuid"`
		QuotaGB    float64    `json:"quotaGB"`
		ExpiresAt  *time.Time `json:"expiresAt"`
		Note       string     `json:"note"`
		Enabled    *bool      `json:"enabled"`
	}
	if err := readJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid JSON body")
		return
	}

	label := strings.TrimSpace(req.Label)
	if label == "" {
		writeError(w, http.StatusBadRequest, "User label is required")
		return
	}
	if len(label) > 64 {
		writeError(w, http.StatusBadRequest, "User label must be 64 characters or fewer")
		return
	}

	uid := strings.TrimSpace(req.UUID)
	if uid == "" {
		uid = config.NewUUID()
	} else if !config.IsValidUUID(uid) {
		writeError(w, http.StatusBadRequest, "Invalid UUID format")
		return
	}

	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}

	var quotaBytes int64
	if req.QuotaGB > 0 {
		quotaBytes = int64(req.QuotaGB * 1024 * 1024 * 1024)
	}

	newUser := config.User{
		ID:         uid,
		Label:      label,
		Enabled:    enabled,
		CreatedAt:  time.Now().UTC(),
		ExpiresAt:  req.ExpiresAt,
		QuotaBytes: quotaBytes,
		SubToken:   config.RandomHex(16),
		Note:       strings.TrimSpace(req.Note),
	}

	// Validate candidate Xray config BEFORE committing to store.
	candidate := s.store.Snapshot()
	for _, u := range candidate.Users {
		if strings.EqualFold(u.Label, label) {
			writeError(w, http.StatusConflict, fmt.Sprintf("A user labeled %q already exists", label))
			return
		}
		if strings.EqualFold(u.ID, uid) {
			writeError(w, http.StatusConflict, "That UUID is already assigned to another user")
			return
		}
	}
	candidate.Users = append(candidate.Users, newUser)
	if err := s.validateStateConfig(candidate); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	updated, err := s.store.Update(func(draft *config.State) error {
		draft.Users = append(draft.Users, newUser)
		return nil
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	if err := s.xrayMgr.ApplyAndReload(updated); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.xrayMgr.AppendLog("panel", fmt.Sprintf("Added user %q (%s)", newUser.Label, newUser.ID))
	writeJSON(w, http.StatusCreated, map[string]any{
		"user": buildUserDTO(newUser, updated.Settings, ""),
	})
}

func (s *Server) handleUpdateUser(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var req struct {
		Label         *string    `json:"label"`
		Enabled       *bool      `json:"enabled"`
		QuotaGB       *float64   `json:"quotaGB"`
		ExpiresAt     *time.Time `json:"expiresAt"`
		ClearExpiry   bool       `json:"clearExpiry"`
		Note          *string    `json:"note"`
		RotateSubToken bool      `json:"rotateSubToken"`
	}
	if err := readJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid JSON body")
		return
	}

	var updatedUser config.User
	updated, err := s.store.Update(func(draft *config.State) error {
		idx := -1
		for i, u := range draft.Users {
			if u.ID == id {
				idx = i
				break
			}
		}
		if idx == -1 {
			return errors.New("user not found")
		}

		u := draft.Users[idx]
		if req.Label != nil {
			lbl := strings.TrimSpace(*req.Label)
			if lbl == "" || len(lbl) > 64 {
				return errors.New("label must be 1–64 characters")
			}
			for j, other := range draft.Users {
				if j != idx && strings.EqualFold(other.Label, lbl) {
					return fmt.Errorf("a user labeled %q already exists", lbl)
				}
			}
			u.Label = lbl
		}
		if req.Enabled != nil {
			u.Enabled = *req.Enabled
		}
		if req.QuotaGB != nil {
			if *req.QuotaGB <= 0 {
				u.QuotaBytes = 0
			} else {
				u.QuotaBytes = int64(*req.QuotaGB * 1024 * 1024 * 1024)
			}
		}
		if req.ClearExpiry {
			u.ExpiresAt = nil
		} else if req.ExpiresAt != nil {
			t := req.ExpiresAt.UTC()
			u.ExpiresAt = &t
		}
		if req.Note != nil {
			u.Note = strings.TrimSpace(*req.Note)
		}
		if req.RotateSubToken {
			u.SubToken = config.RandomHex(16)
		}

		draft.Users[idx] = u
		updatedUser = u
		return s.validateStateConfig(*draft)
	})
	if err != nil {
		code := http.StatusBadRequest
		if err.Error() == "user not found" {
			code = http.StatusNotFound
		}
		writeError(w, code, err.Error())
		return
	}

	if err := s.xrayMgr.ApplyAndReload(updated); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"user": buildUserDTO(updatedUser, updated.Settings, ""),
	})
}

func (s *Server) handleDeleteUser(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	force := r.URL.Query().Get("force") == "true"

	var removedLabel string
	updated, err := s.store.Update(func(draft *config.State) error {
		if len(draft.Users) <= 1 && !force {
			return errors.New("cannot delete the last remaining user without force=true")
		}
		next := make([]config.User, 0, len(draft.Users))
		found := false
		for _, u := range draft.Users {
			if u.ID == id {
				found = true
				removedLabel = u.Label
				continue
			}
			next = append(next, u)
		}
		if !found {
			return errors.New("user not found")
		}
		draft.Users = next
		return s.validateStateConfig(*draft)
	})
	if err != nil {
		code := http.StatusBadRequest
		if err.Error() == "user not found" {
			code = http.StatusNotFound
		}
		writeError(w, code, err.Error())
		return
	}

	if err := s.xrayMgr.ApplyAndReload(updated); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.xrayMgr.AppendLog("panel", fmt.Sprintf("Deleted user %q (%s)", removedLabel, id))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleResetUserStats(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	updated, err := s.store.Update(func(draft *config.State) error {
		for i := range draft.Users {
			if draft.Users[i].ID == id {
				draft.Users[i].UsedUpBytes = 0
				draft.Users[i].UsedDownBytes = 0
				return nil
			}
		}
		return errors.New("user not found")
	})
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	for _, u := range updated.Users {
		if u.ID == id {
			writeJSON(w, http.StatusOK, map[string]any{
				"user": buildUserDTO(u, updated.Settings, ""),
			})
			return
		}
	}
}

// ---------- Settings & Certs -------------------------------------------------

func (s *Server) handleGetSettings(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"settings": s.store.Snapshot().Settings,
	})
}

func (s *Server) handleUpdateSettings(w http.ResponseWriter, r *http.Request) {
	var in config.Settings
	if err := readJSON(r, &in); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid JSON body")
		return
	}

	var prevPanelPath string
	updated, err := s.store.Update(func(draft *config.State) error {
		prevPanelPath = draft.Settings.PanelPath

		xhttpPath := config.NormalizePath(in.XHTTPPath)
		if !config.IsValidPath(xhttpPath) {
			return errors.New("XHTTP path must start with '/' and contain only URL-safe characters")
		}
		panelPath := config.NormalizePath(in.PanelPath)
		if !config.IsValidPath(panelPath) {
			return errors.New("Panel path must start with '/' and contain only URL-safe characters")
		}
		if panelPath == xhttpPath || strings.HasPrefix(panelPath, xhttpPath+"/") || strings.HasPrefix(xhttpPath, panelPath+"/") {
			return errors.New("Panel path and XHTTP path must not overlap")
		}

		switch in.DecoyMode {
		case "404", "blank", "nginx":
		default:
			in.DecoyMode = "404"
		}
		switch in.TLSMode {
		case "auto", "on", "off":
		default:
			in.TLSMode = "auto"
		}
		switch in.LogLevel {
		case "warning", "error", "info", "none":
		default:
			in.LogLevel = "warning"
		}
		switch in.XHTTPMode {
		case "packet-up", "stream-up", "auto":
		default:
			in.XHTTPMode = "packet-up"
		}

		if in.ClientPort < 1 || in.ClientPort > 65535 {
			in.ClientPort = 443
		}
		if in.ClientFingerprint == "" {
			in.ClientFingerprint = "chrome"
		}

		// Clean backup IPs list
		cleanBackups := make([]string, 0, len(in.BackupEdgeIPs))
		seen := map[string]bool{}
		for _, ip := range in.BackupEdgeIPs {
			ip = strings.TrimSpace(ip)
			if ip != "" && !seen[ip] {
				seen[ip] = true
				cleanBackups = append(cleanBackups, ip)
			}
		}

		// Preserve internal loopback ports unless unchanged
		in.XrayPort = draft.Settings.XrayPort
		in.XrayAPIPort = draft.Settings.XrayAPIPort
		in.XHTTPPath = xhttpPath
		in.PanelPath = panelPath
		in.CFDomain = strings.TrimSpace(in.CFDomain)
		in.CFEdgeIP = strings.TrimSpace(in.CFEdgeIP)
		in.WarpProxyAddr = strings.TrimSpace(in.WarpProxyAddr)
		in.BackupEdgeIPs = cleanBackups
		if strings.TrimSpace(in.HealthPath) != "" {
			in.HealthPath = config.NormalizePath(in.HealthPath)
		} else {
			in.HealthPath = ""
		}

		draft.Settings = in
		return s.validateStateConfig(*draft)
	})
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	if err := s.xrayMgr.ApplyAndReload(updated); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	// If panel path changed, reissue the session cookie for the new path.
	panelPathChanged := prevPanelPath != updated.Settings.PanelPath
	if panelPathChanged {
		exp := time.Now().Add(sessionTTL)
		token := s.makeSessionToken(updated.Auth.Username, updated.Auth.SessionSecret, exp)
		secure := r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
		http.SetCookie(w, &http.Cookie{
			Name:     sessionCookieName,
			Value:    token,
			Path:     updated.Settings.PanelPath,
			Expires:  exp,
			MaxAge:   int(sessionTTL.Seconds()),
			HttpOnly: true,
			Secure:   secure,
			SameSite: http.SameSiteLaxMode,
		})
	}

	s.xrayMgr.AppendLog("panel", "Updated VPN & stealth settings")
	writeJSON(w, http.StatusOK, map[string]any{
		"settings":         updated.Settings,
		"panelPathChanged": panelPathChanged,
	})
}

func (s *Server) handleGetCerts(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"cert": s.store.CertInfo(),
	})
}

func (s *Server) handleSaveCerts(w http.ResponseWriter, r *http.Request) {
	var req struct {
		CertPEM string `json:"certPem"`
		KeyPEM  string `json:"keyPem"`
	}
	if err := readJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid JSON body")
		return
	}
	if err := s.store.SaveCertBytes([]byte(strings.TrimSpace(req.CertPEM)+"\n"), []byte(strings.TrimSpace(req.KeyPEM)+"\n")); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if s.routerFn != nil {
		if rt := s.routerFn(); rt != nil {
			rt.ReloadCert()
		}
	}
	s.xrayMgr.AppendLog("panel", "Installed and verified TLS Origin Certificate")
	writeJSON(w, http.StatusOK, map[string]any{
		"cert":           s.store.CertInfo(),
		"restartAdvised": s.routerFn != nil && s.routerFn() != nil && !s.routerFn().ListenerInfo().TLSEnabled,
	})
}

func (s *Server) handleDeleteCerts(w http.ResponseWriter, r *http.Request) {
	_ = s.store.ClearCerts()
	if s.routerFn != nil {
		if rt := s.routerFn(); rt != nil {
			rt.ReloadCert()
		}
	}
	s.xrayMgr.AppendLog("panel", "Removed TLS Origin Certificate")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---------- Backup & Restore -------------------------------------------------

type backupPayload struct {
	Version    int             `json:"version"`
	ExportedAt time.Time       `json:"exportedAt"`
	Settings   config.Settings `json:"settings"`
	Users      []config.User   `json:"users"`
}

func (s *Server) handleBackup(w http.ResponseWriter, r *http.Request) {
	st := s.store.Snapshot()
	payload := backupPayload{
		Version:    1,
		ExportedAt: time.Now().UTC(),
		Settings:   st.Settings,
		Users:      st.Users,
	}
	w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=\"kingstealth-backup-%s.json\"", time.Now().UTC().Format("20060102-150405")))
	writeJSON(w, http.StatusOK, payload)
}

func (s *Server) handleRestore(w http.ResponseWriter, r *http.Request) {
	var payload backupPayload
	if err := readJSON(r, &payload); err != nil {
		writeError(w, http.StatusBadRequest, "Invalid backup JSON file")
		return
	}
	if len(payload.Users) == 0 {
		writeError(w, http.StatusBadRequest, "Backup must contain at least one user")
		return
	}
	for i := range payload.Users {
		if !config.IsValidUUID(payload.Users[i].ID) {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("Invalid UUID in backup user #%d", i+1))
			return
		}
		if payload.Users[i].SubToken == "" {
			payload.Users[i].SubToken = config.RandomHex(16)
		}
	}

	updated, err := s.store.Update(func(draft *config.State) error {
		// Preserve current panel path, auth, and internal loopback ports unless explicitly valid
		payload.Settings.XrayPort = draft.Settings.XrayPort
		payload.Settings.XrayAPIPort = draft.Settings.XrayAPIPort
		if !config.IsValidPath(config.NormalizePath(payload.Settings.PanelPath)) {
			payload.Settings.PanelPath = draft.Settings.PanelPath
		}
		if !config.IsValidPath(config.NormalizePath(payload.Settings.XHTTPPath)) {
			return errors.New("backup contains an invalid XHTTP path")
		}
		payload.Settings.XHTTPPath = config.NormalizePath(payload.Settings.XHTTPPath)
		payload.Settings.PanelPath = config.NormalizePath(payload.Settings.PanelPath)

		draft.Settings = payload.Settings
		draft.Users = payload.Users
		return s.validateStateConfig(*draft)
	})
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	if err := s.xrayMgr.ApplyAndReload(updated); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.xrayMgr.AppendLog("panel", fmt.Sprintf("Restored backup (%d users)", len(updated.Users)))
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"users":    len(updated.Users),
		"settings": updated.Settings,
	})
}

// ---------- Helpers ----------------------------------------------------------

func (s *Server) validateStateConfig(st config.State) error {
	raw, err := xray.BuildXrayConfig(st)
	if err != nil {
		return err
	}
	return s.xrayMgr.ValidateConfig(raw)
}

func readJSON(r *http.Request, dst any) error {
	defer r.Body.Close()
	dec := json.NewDecoder(io.LimitReader(r.Body, maxBodyBytes))
	return dec.Decode(dst)
}

func writeJSON(w http.ResponseWriter, status int, data any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(data)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func clientIP(r *http.Request) string {
	if cf := strings.TrimSpace(r.Header.Get("CF-Connecting-IP")); cf != "" {
		return cf
	}
	if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
		first, _, _ := strings.Cut(xff, ",")
		return strings.TrimSpace(first)
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// Sliding-window rate limiter for login brute-force protection.
type rateLimiter struct {
	mu      sync.Mutex
	maxHits int
	window  time.Duration
	hits    map[string][]time.Time
}

func newRateLimiter(maxHits int, window time.Duration) *rateLimiter {
	return &rateLimiter{
		maxHits: maxHits,
		window:  window,
		hits:    make(map[string][]time.Time),
	}
}

func (rl *rateLimiter) allow(key string) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	now := time.Now()
	cutoff := now.Add(-rl.window)
	var active []time.Time
	for _, t := range rl.hits[key] {
		if t.After(cutoff) {
			active = append(active, t)
		}
	}
	rl.hits[key] = active
	return len(active) < rl.maxHits
}

func (rl *rateLimiter) recordFailure(key string) {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	rl.hits[key] = append(rl.hits[key], time.Now())
}

func (rl *rateLimiter) reset(key string) {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	delete(rl.hits, key)
}
