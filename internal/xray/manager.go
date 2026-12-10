package xray

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/poVvisal/kingstealth/internal/config"
)

// LogEntry represents a timestamped log line captured from Xray or the panel manager.
type LogEntry struct {
	Timestamp time.Time `json:"timestamp"`
	Source    string    `json:"source"`
	Message   string    `json:"message"`
}

// RuntimeStatus summarizes live Xray process telemetry.
type RuntimeStatus struct {
	Running     bool      `json:"running"`
	BinaryFound bool      `json:"binaryFound"`
	Version     string    `json:"version"`
	PID         int       `json:"pid"`
	StartedAt   time.Time `json:"startedAt,omitempty"`
	Restarts    int       `json:"restarts"`
	LastError   string    `json:"lastError,omitempty"`
}

// EgressResult reports the verified outbound IP (direct or via configured SOCKS5/WARP proxy).
type EgressResult struct {
	Mode      string `json:"mode"`
	IP        string `json:"ip"`
	WarpState string `json:"warpState,omitempty"`
	Location  string `json:"location,omitempty"`
	Error     string `json:"error,omitempty"`
}

// Manager supervises the Xray-core child process, config validation, log buffer, and stats polling.
type Manager struct {
	store      *config.Store
	xrayBin    string
	mu         sync.RWMutex
	cmd        *exec.Cmd
	running    bool
	startedAt  time.Time
	restarts   int
	lastError  string
	version    string
	binFound   bool
	stopCh     chan struct{}
	reloadCh   chan struct{}
	logs       []LogEntry
	maxLogs    int
	logMu      sync.RWMutex
	ctx        context.Context
	cancel     context.CancelFunc
	supervisor sync.WaitGroup
}

// NewManager creates an Xray supervisor bound to the provided config Store.
func NewManager(store *config.Store) *Manager {
	bin := strings.TrimSpace(os.Getenv("XRAY_BIN"))
	if bin == "" {
		if path, err := exec.LookPath("xray"); err == nil {
			bin = path
		} else {
			bin = "xray"
		}
	}

	m := &Manager{
		store:    store,
		xrayBin:  bin,
		stopCh:   make(chan struct{}),
		reloadCh: make(chan struct{}, 1),
		maxLogs:  400,
	}
	m.detectBinary()
	return m
}

func (m *Manager) detectBinary() {
	path, err := exec.LookPath(m.xrayBin)
	if err != nil {
		m.binFound = false
		m.version = "not installed"
		return
	}
	m.xrayBin = path
	m.binFound = true
	out, err := exec.Command(m.xrayBin, "version").CombinedOutput()
	if err == nil {
		lines := strings.Split(strings.TrimSpace(string(out)), "\n")
		if len(lines) > 0 {
			m.version = strings.TrimSpace(lines[0])
		}
	}
}

// AppendLog adds a message to the in-memory ring buffer.
func (m *Manager) AppendLog(source, message string) {
	msg := strings.TrimSpace(message)
	if msg == "" {
		return
	}
	m.logMu.Lock()
	defer m.logMu.Unlock()
	m.logs = append(m.logs, LogEntry{
		Timestamp: time.Now().UTC(),
		Source:    source,
		Message:   msg,
	})
	if len(m.logs) > m.maxLogs {
		m.logs = m.logs[len(m.logs)-m.maxLogs:]
	}
}

// Logs returns the most recent captured log entries.
func (m *Manager) Logs(limit int) []LogEntry {
	m.logMu.RLock()
	defer m.logMu.RUnlock()
	if limit <= 0 || limit > len(m.logs) {
		limit = len(m.logs)
	}
	start := len(m.logs) - limit
	out := make([]LogEntry, limit)
	copy(out, m.logs[start:])
	return out
}

// Status returns live Xray runtime telemetry.
func (m *Manager) Status() RuntimeStatus {
	m.mu.RLock()
	defer m.mu.RUnlock()
	pid := 0
	if m.cmd != nil && m.cmd.Process != nil && m.running {
		pid = m.cmd.Process.Pid
	}
	return RuntimeStatus{
		Running:     m.running,
		BinaryFound: m.binFound,
		Version:     m.version,
		PID:         pid,
		StartedAt:   m.startedAt,
		Restarts:    m.restarts,
		LastError:   m.lastError,
	}
}

// BuildXrayConfig generates the hardened Xray-core JSON configuration from State.
func BuildXrayConfig(st config.State) ([]byte, error) {
	now := time.Now().UTC()
	clients := make([]map[string]any, 0, len(st.Users))
	for _, u := range st.Users {
		if !u.Enabled {
			continue
		}
		if u.ExpiresAt != nil && now.After(*u.ExpiresAt) {
			continue
		}
		if u.QuotaBytes > 0 && (u.UsedUpBytes+u.UsedDownBytes) >= u.QuotaBytes {
			continue
		}
		clients = append(clients, map[string]any{
			"id":    u.ID,
			"flow":  "",
			"level": 0,
			"email": u.ID, // Use immutable UUID as stats key so renaming label preserves traffic
		})
	}

	outbounds := make([]map[string]any, 0, 3)
	if st.Settings.EnableWarp && strings.TrimSpace(st.Settings.WarpProxyAddr) != "" {
		host, portStr, err := net.SplitHostPort(strings.TrimSpace(st.Settings.WarpProxyAddr))
		if err != nil {
			return nil, fmt.Errorf("invalid warpProxyAddr %q (expected host:port): %w", st.Settings.WarpProxyAddr, err)
		}
		portNum, err := strconv.Atoi(portStr)
		if err != nil || portNum < 1 || portNum > 65535 {
			return nil, fmt.Errorf("invalid warpProxyAddr port %q", portStr)
		}
		outbounds = append(outbounds, map[string]any{
			"tag":      "warp",
			"protocol": "socks",
			"settings": map[string]any{
				"servers": []map[string]any{
					{"address": host, "port": portNum},
				},
			},
		})
	}
	outbounds = append(outbounds,
		map[string]any{"protocol": "freedom", "tag": "direct"},
		map[string]any{"protocol": "blackhole", "tag": "block"},
	)

	rules := []map[string]any{
		{
			"type":        "field",
			"inboundTag":  []string{"api"},
			"outboundTag": "api",
		},
	}
	if st.Settings.BlockPrivateIP {
		rules = append(rules, map[string]any{
			"type":        "field",
			"ip":          []string{"geoip:private"},
			"outboundTag": "block",
		})
	}
	if st.Settings.BlockBitTorrent {
		rules = append(rules, map[string]any{
			"type":        "field",
			"protocol":    []string{"bittorrent"},
			"outboundTag": "block",
		})
	}
	if st.Settings.BlockAds {
		rules = append(rules, map[string]any{
			"type":        "field",
			"domain":      []string{"geosite:category-ads-all"},
			"outboundTag": "block",
		})
	}

	logLevel := st.Settings.LogLevel
	if logLevel == "" {
		logLevel = "warning"
	}

	cfg := map[string]any{
		"log": map[string]any{
			"loglevel": logLevel,
		},
		"stats": map[string]any{},
		"api": map[string]any{
			"tag":      "api",
			"services": []string{"StatsService"},
		},
		"policy": map[string]any{
			"levels": map[string]any{
				"0": map[string]any{
					"statsUserUplink":   true,
					"statsUserDownlink": true,
				},
			},
			"system": map[string]any{
				"statsInboundUplink":    true,
				"statsInboundDownlink":  true,
				"statsOutboundUplink":   true,
				"statsOutboundDownlink": true,
			},
		},
		"inbounds": []map[string]any{
			{
				"tag":      "vless-xhttp",
				"listen":   "127.0.0.1",
				"port":     st.Settings.XrayPort,
				"protocol": "vless",
				"settings": map[string]any{
					"clients":    clients,
					"decryption": "none",
				},
				"streamSettings": map[string]any{
					"network":  "xhttp",
					"security": "none",
					"xhttpSettings": map[string]any{
						"path": st.Settings.XHTTPPath,
						"mode": "auto",
					},
				},
			},
			{
				"tag":      "api",
				"listen":   "127.0.0.1",
				"port":     st.Settings.XrayAPIPort,
				"protocol": "dokodemo-door",
				"settings": map[string]any{
					"address": "127.0.0.1",
				},
			},
		},
		"outbounds": outbounds,
		"routing": map[string]any{
			"domainStrategy": "IPIfNonMatch",
			"rules":          rules,
		},
	}

	return json.MarshalIndent(cfg, "", "  ")
}

// ValidateConfig tests the generated Xray config using `xray run -test` (if xray binary exists).
func (m *Manager) ValidateConfig(raw []byte) error {
	if !m.binFound {
		return nil
	}
	tmp, err := os.CreateTemp("", "kingstealth-xray-test-*.json")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if _, err := tmp.Write(raw); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, m.xrayBin, "run", "-test", "-config", tmpName).CombinedOutput()
	if err != nil {
		return fmt.Errorf("xray config validation failed: %s", strings.TrimSpace(string(out)))
	}
	return nil
}

// ApplyAndReload validates the state, writes xray-config.json atomically, and triggers an Xray restart.
func (m *Manager) ApplyAndReload(st config.State) error {
	raw, err := BuildXrayConfig(st)
	if err != nil {
		return err
	}
	if err := m.ValidateConfig(raw); err != nil {
		return err
	}
	tmp := m.store.XrayConfigPath() + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return fmt.Errorf("write temp xray config: %w", err)
	}
	if err := os.Rename(tmp, m.store.XrayConfigPath()); err != nil {
		return fmt.Errorf("install xray config: %w", err)
	}
	m.AppendLog("manager", "Validated and applied updated Xray configuration")

	select {
	case m.reloadCh <- struct{}{}:
	default:
	}
	return nil
}

// Start launches the Xray supervisor and periodic stats/quota collector.
func (m *Manager) Start(parent context.Context) error {
	m.ctx, m.cancel = context.WithCancel(parent)
	if err := m.ApplyAndReload(m.store.Snapshot()); err != nil {
		m.mu.Lock()
		m.lastError = err.Error()
		m.mu.Unlock()
		m.AppendLog("manager", "Initial config warning: "+err.Error())
	}

	if !m.binFound {
		m.AppendLog("manager", "Xray binary not found in PATH; running in UI/dry-run mode")
		return nil
	}

	m.supervisor.Add(2)
	go m.superviseLoop()
	go m.statsLoop()
	return nil
}

// Stop terminates the Xray process and waits for background loops to exit.
func (m *Manager) Stop() {
	if m.cancel != nil {
		m.cancel()
	}
	m.killCurrentProcess()
	m.supervisor.Wait()
}

func (m *Manager) killCurrentProcess() {
	m.mu.Lock()
	cmd := m.cmd
	m.mu.Unlock()
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

func (m *Manager) superviseLoop() {
	defer m.supervisor.Done()
	for {
		if m.ctx.Err() != nil {
			return
		}

		// Drain any pending reload signal before launching
		select {
		case <-m.reloadCh:
		default:
		}

		cmd := exec.Command(m.xrayBin, "run", "-config", m.store.XrayConfigPath())
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			m.recordStartError(err)
			time.Sleep(2 * time.Second)
			continue
		}
		stderr, err := cmd.StderrPipe()
		if err != nil {
			m.recordStartError(err)
			time.Sleep(2 * time.Second)
			continue
		}

		if err := cmd.Start(); err != nil {
			m.recordStartError(err)
			time.Sleep(3 * time.Second)
			continue
		}

		m.mu.Lock()
		m.cmd = cmd
		m.running = true
		m.startedAt = time.Now().UTC()
		m.lastError = ""
		m.mu.Unlock()
		m.AppendLog("manager", fmt.Sprintf("Started Xray-core (pid %d)", cmd.Process.Pid))

		var pipeWG sync.WaitGroup
		pipeWG.Add(2)
		go m.streamLogs("xray", stdout, &pipeWG)
		go m.streamLogs("xray", stderr, &pipeWG)

		waitDone := make(chan error, 1)
		go func() {
			pipeWG.Wait()
			waitDone <- cmd.Wait()
		}()

		reloading := false
		select {
		case <-m.ctx.Done():
			_ = cmd.Process.Kill()
			<-waitDone
			m.setStopped("")
			return
		case <-m.reloadCh:
			reloading = true
			m.AppendLog("manager", "Reloading Xray-core with updated config...")
			_ = cmd.Process.Kill()
			<-waitDone
		case err := <-waitDone:
			if m.ctx.Err() != nil {
				m.setStopped("")
				return
			}
			errMsg := ""
			if err != nil {
				errMsg = err.Error()
				m.AppendLog("manager", "Xray-core exited unexpectedly: "+errMsg)
			}
			m.setStopped(errMsg)
		}

		m.mu.Lock()
		m.running = false
		m.restarts++
		m.mu.Unlock()

		if !reloading {
			select {
			case <-m.ctx.Done():
				return
			case <-time.After(2 * time.Second):
			}
		}
	}
}

func (m *Manager) recordStartError(err error) {
	m.mu.Lock()
	m.running = false
	m.lastError = err.Error()
	m.mu.Unlock()
	m.AppendLog("manager", "Failed to start Xray-core: "+err.Error())
}

func (m *Manager) setStopped(errMsg string) {
	m.mu.Lock()
	m.running = false
	if errMsg != "" {
		m.lastError = errMsg
	}
	m.mu.Unlock()
}

func (m *Manager) streamLogs(source string, r io.Reader, wg *sync.WaitGroup) {
	defer wg.Done()
	scanner := bufio.NewScanner(r)
	buf := make([]byte, 0, 16*1024)
	scanner.Buffer(buf, 128*1024)
	for scanner.Scan() {
		m.AppendLog(source, scanner.Text())
	}
}

type xrayStatsResponse struct {
	Stat []struct {
		Name  string `json:"name"`
		Value int64  `json:"value"`
	} `json:"stat"`
}

func (m *Manager) statsLoop() {
	defer m.supervisor.Done()
	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-m.ctx.Done():
			return
		case <-ticker.C:
			m.CollectStatsAndEnforce()
		}
	}
}

// CollectStatsAndEnforce queries Xray's StatsService and persists per-user byte deltas + checks quotas/expiries.
func (m *Manager) CollectStatsAndEnforce() {
	if !m.binFound {
		return
	}
	st := m.store.Snapshot()
	if !m.Status().Running {
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	serverAddr := fmt.Sprintf("127.0.0.1:%d", st.Settings.XrayAPIPort)
	out, err := exec.CommandContext(ctx, m.xrayBin, "api", "statsquery", "--server="+serverAddr, "-pattern", "user>>>", "-reset=true").Output()

	upDelta := map[string]int64{}
	downDelta := map[string]int64{}
	if err == nil && len(bytes.TrimSpace(out)) > 0 {
		var parsed xrayStatsResponse
		if json.Unmarshal(out, &parsed) == nil {
			for _, item := range parsed.Stat {
				// Format: user>>><uuid>>>>traffic>>>uplink|downlink
				parts := strings.Split(item.Name, ">>>")
				if len(parts) == 4 && parts[0] == "user" && parts[2] == "traffic" {
					uid := parts[1]
					switch parts[3] {
					case "uplink":
						upDelta[uid] += item.Value
					case "downlink":
						downDelta[uid] += item.Value
					}
				}
			}
		}
	}

	now := time.Now().UTC()
	needReload := false
	hasChanges := len(upDelta) > 0 || len(downDelta) > 0

	// Check if any enabled user expired or hit quota
	for _, u := range st.Users {
		if !u.Enabled {
			continue
		}
		if u.ExpiresAt != nil && now.After(*u.ExpiresAt) {
			hasChanges = true
		}
		total := u.UsedUpBytes + upDelta[u.ID] + u.UsedDownBytes + downDelta[u.ID]
		if u.QuotaBytes > 0 && total >= u.QuotaBytes {
			hasChanges = true
		}
	}

	if !hasChanges {
		return
	}

	updated, err := m.store.Update(func(draft *config.State) error {
		for i := range draft.Users {
			u := &draft.Users[i]
			u.UsedUpBytes += upDelta[u.ID]
			u.UsedDownBytes += downDelta[u.ID]
			if u.Enabled {
				if u.ExpiresAt != nil && now.After(*u.ExpiresAt) {
					u.Enabled = false
					needReload = true
					m.AppendLog("manager", fmt.Sprintf("Auto-disabled expired user %q (%s)", u.Label, u.ID))
				} else if u.QuotaBytes > 0 && (u.UsedUpBytes+u.UsedDownBytes) >= u.QuotaBytes {
					u.Enabled = false
					needReload = true
					m.AppendLog("manager", fmt.Sprintf("Auto-disabled user %q (%s): quota reached", u.Label, u.ID))
				}
			}
		}
		return nil
	})
	if err == nil && needReload {
		_ = m.ApplyAndReload(updated)
	}
}

// CheckEgress verifies the outbound IP by querying Cloudflare's trace endpoint (direct or via WARP SOCKS5).
func (m *Manager) CheckEgress(ctx context.Context) EgressResult {
	st := m.store.Snapshot().Settings
	mode := "direct"
	transport := &http.Transport{
		DialContext: (&net.Dialer{Timeout: 5 * time.Second}).DialContext,
	}

	if st.EnableWarp && strings.TrimSpace(st.WarpProxyAddr) != "" {
		mode = "socks5://" + st.WarpProxyAddr
		proxyURL, err := url.Parse("socks5h://" + st.WarpProxyAddr)
		if err != nil {
			return EgressResult{Mode: mode, Error: "invalid proxy address: " + err.Error()}
		}
		transport.Proxy = http.ProxyURL(proxyURL)
	}

	client := &http.Client{
		Transport: transport,
		Timeout:   6 * time.Second,
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://www.cloudflare.com/cdn-cgi/trace", nil)
	if err != nil {
		return EgressResult{Mode: mode, Error: err.Error()}
	}
	resp, err := client.Do(req)
	if err != nil {
		return EgressResult{Mode: mode, Error: err.Error()}
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 8192))
	if err != nil {
		return EgressResult{Mode: mode, Error: err.Error()}
	}

	res := EgressResult{Mode: mode}
	for _, line := range strings.Split(string(body), "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), "=")
		if !ok {
			continue
		}
		switch k {
		case "ip":
			res.IP = v
		case "warp":
			res.WarpState = v
		case "loc":
			res.Location = v
		}
	}
	if res.IP == "" {
		res.Error = errors.New("could not parse egress IP from trace response").Error()
	}
	return res
}
