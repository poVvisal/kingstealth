package api_test

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io/fs"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/poVvisal/kingstealth/internal/api"
	"github.com/poVvisal/kingstealth/internal/config"
	"github.com/poVvisal/kingstealth/internal/proxy"
	"github.com/poVvisal/kingstealth/internal/web"
	"github.com/poVvisal/kingstealth/internal/xray"
)

func TestStealthRouterAndPanelLifecycle(t *testing.T) {
	t.Setenv("CF_DOMAIN", "vpn.test.local")
	t.Setenv("PANEL_PATH", "/admin-secret")
	t.Setenv("XHTTP_PATH", "/xhttp-secret")
	t.Setenv("ADMIN_USER", "admin")
	t.Setenv("ADMIN_PASS", "correcthorsebatterystaple")
	t.Setenv("XRAY_BIN", "/nonexistent-xray-for-unit-test")

	store, err := config.LoadOrInit(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	xrayMgr := xray.NewManager(store)
	staticFS, err := fs.Sub(web.StaticFS, "static")
	if err != nil {
		t.Fatal(err)
	}

	var rt *proxy.Router
	srv := api.NewServer(store, xrayMgr, staticFS, func() *proxy.Router { return rt })
	rt = proxy.NewRouter(store, srv, xrayMgr.AppendLog)
	ts := httptest.NewServer(rt)
	defer ts.Close()

	jar, _ := cookiejar.New(nil)
	client := &http.Client{Jar: jar}

	// 1. Root decoy must return 404
	resp, err := client.Get(ts.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 on /, got %d", resp.StatusCode)
	}

	// 2. Unauthenticated API call returns 401
	resp, err = client.Get(ts.URL + "/admin-secret/api/users")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without login, got %d", resp.StatusCode)
	}

	// 3. Login succeeds
	loginBody := `{"username":"admin","password":"correcthorsebatterystaple"}`
	resp, err = client.Post(ts.URL+"/admin-secret/api/auth/login", "application/json", strings.NewReader(loginBody))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on login, got %d", resp.StatusCode)
	}

	// 4. Create a second user
	createBody := `{"label":"alice","quotaGB":10,"note":"laptop"}`
	resp, err = client.Post(ts.URL+"/admin-secret/api/users", "application/json", strings.NewReader(createBody))
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201 creating user, got %d", resp.StatusCode)
	}
	var created struct {
		User struct {
			ID        string `json:"id"`
			Label     string `json:"label"`
			SubPath   string `json:"subPath"`
			VlessLink string `json:"vlessLink"`
		} `json:"user"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&created); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if created.User.Label != "alice" || !strings.HasPrefix(created.User.VlessLink, "vless://") {
		t.Fatalf("unexpected created user payload: %+v", created)
	}

	// 5. Subscription URL returns Base64-encoded VLESS links
	subResp, err := http.Get(ts.URL + created.User.SubPath)
	if err != nil {
		t.Fatal(err)
	}
	var subBuf bytes.Buffer
	_, _ = subBuf.ReadFrom(subResp.Body)
	subResp.Body.Close()
	if subResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on subscription endpoint, got %d", subResp.StatusCode)
	}
	decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(subBuf.String()))
	if err != nil || !strings.Contains(string(decoded), created.User.ID) {
		t.Fatalf("unexpected decoded subscription: %q (err=%v)", string(decoded), err)
	}

	// 6. Pause user disables subscription endpoint
	patchReq, _ := http.NewRequest(http.MethodPatch, ts.URL+"/admin-secret/api/users/"+created.User.ID, strings.NewReader(`{"enabled":false}`))
	patchReq.Header.Set("Content-Type", "application/json")
	patchResp, err := client.Do(patchReq)
	if err != nil {
		t.Fatal(err)
	}
	patchResp.Body.Close()
	if patchResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 pausing user, got %d", patchResp.StatusCode)
	}
	subResp2, _ := http.Get(ts.URL + created.User.SubPath)
	subResp2.Body.Close()
	if subResp2.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 on paused user subscription, got %d", subResp2.StatusCode)
	}

	// 7. Xray config generation includes API + routing + only enabled users
	cfgResp, err := client.Get(ts.URL + "/admin-secret/api/xray/config")
	if err != nil {
		t.Fatal(err)
	}
	var cfgPayload struct {
		Config string `json:"config"`
	}
	_ = json.NewDecoder(cfgResp.Body).Decode(&cfgPayload)
	cfgResp.Body.Close()
	if strings.Contains(cfgPayload.Config, created.User.ID) {
		t.Fatal("paused user should not appear in generated Xray config")
	}
	if !strings.Contains(cfgPayload.Config, "/xhttp-secret") {
		t.Fatal("expected generated Xray config to contain XHTTP path")
	}

	// 8. Backup and restore round-trip
	bkResp, err := client.Get(ts.URL + "/admin-secret/api/backup")
	if err != nil {
		t.Fatal(err)
	}
	var bkBuf bytes.Buffer
	_, _ = bkBuf.ReadFrom(bkResp.Body)
	bkResp.Body.Close()
	if bkResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on backup, got %d", bkResp.StatusCode)
	}
	rsResp, err := client.Post(ts.URL+"/admin-secret/api/restore", "application/json", bytes.NewReader(bkBuf.Bytes()))
	if err != nil {
		t.Fatal(err)
	}
	rsResp.Body.Close()
	if rsResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on restore, got %d", rsResp.StatusCode)
	}
}
