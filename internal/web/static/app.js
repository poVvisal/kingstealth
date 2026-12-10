(function () {
  "use strict";

  const state = {
    authenticated: false,
    username: "",
    activeTab: "users",
    status: null,
    settings: null,
    users: [],
    selectedEdgeIP: "",
    qrUser: null,
    logsPaused: false,
    logsTimer: null,
    lastLogs: [],
  };

  // ---------- Helpers --------------------------------------------------------

  const $ = (id) => document.getElementById(id);

  function esc(str) {
    return String(str ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function formatBytes(bytes) {
    const n = Number(bytes) || 0;
    if (n === 0) return "0 B";
    const units = ["B", "KB", "MB", "GB", "TB"];
    const i = Math.min(units.length - 1, Math.floor(Math.log(n) / Math.log(1024)));
    const val = n / Math.pow(1024, i);
    return `${val >= 100 || i === 0 ? val.toFixed(0) : val.toFixed(val >= 10 ? 1 : 2)} ${units[i]}`;
  }

  function formatUptime(sec) {
    const s = Math.max(0, Number(sec) || 0);
    const d = Math.floor(s / 86400);
    const h = Math.floor((s % 86400) / 3600);
    const m = Math.floor((s % 3600) / 60);
    if (d > 0) return `${d}d ${h}h ${m}m`;
    if (h > 0) return `${h}h ${m}m`;
    return `${m}m ${s % 60}s`;
  }

  function toast(message, kind = "ok") {
    const region = $("toast-region");
    const el = document.createElement("div");
    el.className = `toast ${kind}`;
    el.textContent = message;
    region.appendChild(el);
    setTimeout(() => el.remove(), 3400);
  }

  async function copyText(text, label = "Copied to clipboard") {
    try {
      await navigator.clipboard.writeText(text);
      toast(label, "ok");
    } catch {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      ta.remove();
      toast(label, "ok");
    }
  }

  async function api(path, options = {}) {
    const res = await fetch(`./api${path}`, {
      credentials: "same-origin",
      headers: { "Content-Type": "application/json", ...(options.headers || {}) },
      ...options,
    });
    const text = await res.text();
    let data = {};
    try {
      data = text ? JSON.parse(text) : {};
    } catch {
      data = { error: text || `HTTP ${res.status}` };
    }
    if (!res.ok) {
      if (res.status === 401 && path !== "/auth/login" && path !== "/auth/me") {
        showAuth();
      }
      throw new Error(data.error || `Request failed (${res.status})`);
    }
    return data;
  }

  function buildClientVLESSLink(user, edgeIPOverride) {
    const st = state.settings || {};
    const edgeIP = (edgeIPOverride || st.cfEdgeIP || st.cfDomain || "172.64.151.167").trim();
    const port = st.clientPort || 443;
    const remarkBase = user.label || "KingStealth-VLESS-XHTTP";
    const remark =
      edgeIPOverride && edgeIPOverride !== st.cfEdgeIP ? `${remarkBase}-${edgeIPOverride}` : remarkBase;
    const params = new URLSearchParams();
    params.set("encryption", "none");
    if (st.clientTLS !== false) {
      params.set("security", "tls");
      if (st.cfDomain) params.set("sni", st.cfDomain);
      params.set("fp", st.clientFingerprint || "chrome");
      params.set("alpn", "h2");
    } else {
      params.set("security", "none");
    }
    params.set("type", "xhttp");
    if (st.cfDomain) params.set("host", st.cfDomain);
    params.set("path", st.xhttpPath || "/");
    params.set("mode", st.xhttpMode || "packet-up");
    const hostPort = edgeIP.includes(":") && !edgeIP.startsWith("[") ? `[${edgeIP}]:${port}` : `${edgeIP}:${port}`;
    return `vless://${user.id}@${hostPort}?${params.toString()}#${encodeURIComponent(remark)}`;
  }

  function buildSubURL(user) {
    const st = state.settings || {};
    const host = st.cfDomain || window.location.host;
    const proto = st.clientTLS !== false ? "https" : window.location.protocol.replace(":", "");
    return `${proto}://${host}${user.subPath}`;
  }

  function getActiveEdgeIP() {
    const sel = $("edge-ip-select").value;
    if (sel === "__custom__") {
      return $("edge-ip-custom").value.trim() || (state.settings?.cfEdgeIP || "");
    }
    return sel || (state.settings?.cfEdgeIP || "");
  }

  // ---------- Auth & Shell ---------------------------------------------------

  function showAuth() {
    state.authenticated = false;
    stopLogsPolling();
    $("app-shell").hidden = true;
    $("auth-view").hidden = false;
    $("login-password").value = "";
    $("login-username").focus();
  }

  async function showApp() {
    state.authenticated = true;
    $("auth-view").hidden = true;
    $("app-shell").hidden = false;
    await refreshAll();
  }

  async function checkSession() {
    try {
      const me = await api("/auth/me");
      if (me.authenticated) {
        state.username = me.username;
        await showApp();
      } else {
        showAuth();
      }
    } catch {
      showAuth();
    }
  }

  // ---------- Navigation -----------------------------------------------------

  const TAB_TITLES = {
    users: "Users",
    settings: "Configuration",
    diagnostics: "Diagnostics & Logs",
    backup: "Backup & Restore",
  };

  function switchTab(tab) {
    state.activeTab = tab;
    $("page-title").textContent = TAB_TITLES[tab] || "KingStealth";
    document.querySelectorAll(".nav-item").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.tab === tab);
    });
    document.querySelectorAll(".tab-panel").forEach((panel) => {
      panel.hidden = panel.id !== `tab-${tab}`;
    });

    if (tab === "diagnostics") {
      loadLogs();
      startLogsPolling();
      refreshStatus();
    } else {
      stopLogsPolling();
    }
    if (tab === "backup") {
      loadXrayConfigPreview();
    }
    if (tab === "settings") {
      populateSettingsForm();
      refreshCertInfo();
    }
  }

  // ---------- Data Loading ---------------------------------------------------

  async function refreshAll() {
    await Promise.all([refreshStatus(), refreshUsers()]);
  }

  async function refreshStatus() {
    try {
      const data = await api("/status");
      state.status = data;
      state.settings = data.settings;
      renderStatus(data);
    } catch (err) {
      toast(err.message, "error");
    }
  }

  async function refreshUsers() {
    try {
      const data = await api("/users");
      state.users = data.users || [];
      if (data.settings) state.settings = data.settings;
      populateEdgeSelects();
      renderUsersTable();
    } catch (err) {
      $("users-tbody").innerHTML = `<tr><td colspan="5" class="empty-row">${esc(err.message)}</td></tr>`;
    }
  }

  function renderStatus(data) {
    const xray = data.xray || {};
    const listener = data.listener || {};
    const st = data.settings || {};
    const sum = data.summary || {};

    // Sidebar status
    const pill = $("sidebar-xray-state");
    pill.className = "runtime-pill " + (xray.running ? "ok" : xray.binaryFound ? "err" : "warn");
    pill.querySelector(".runtime-label").textContent = xray.running
      ? "Xray-core running"
      : xray.binaryFound
        ? "Xray-core stopped"
        : "Xray binary missing";

    $("sidebar-listener-meta").textContent = `${listener.tlsEnabled ? "TLS" : "HTTP"} ${listener.listenAddr || ""}`;

    // Topbar domain badge
    const badge = $("domain-badge");
    badge.textContent = st.cfDomain ? `${st.cfDomain} · ${st.xhttpMode}` : "Domain not configured";

    // Users telemetry strip
    $("stat-users").textContent = `${sum.activeUsers ?? 0} / ${sum.totalUsers ?? 0}`;
    $("stat-traffic").textContent = `${formatBytes((sum.totalUp || 0) + (sum.totalDown || 0))}`;
    $("stat-path").textContent = st.xhttpPath || "--";
    $("stat-outbound").textContent = st.enableWarp ? `WARP (${st.warpProxyAddr})` : "Direct";

    // Diagnostics KV
    $("diag-xray-ver").textContent = xray.version || "--";
    $("diag-xray-pid").textContent = xray.running ? `Running (PID ${xray.pid})` : "Stopped";
    $("diag-uptime").textContent = formatUptime(data.uptimeSeconds);
    $("diag-listener").textContent = `${listener.mode || "--"} (${listener.listenAddr || "--"})`;
    $("diag-restarts").textContent = String(xray.restarts ?? 0);

    const errBox = $("diag-last-err");
    if (xray.lastError) {
      errBox.textContent = xray.lastError;
      errBox.hidden = false;
    } else {
      errBox.hidden = true;
    }

    renderCertBox(data.cert);
  }

  function populateEdgeSelects() {
    const st = state.settings || {};
    const ips = [];
    if (st.cfEdgeIP) ips.push({ value: st.cfEdgeIP, label: `${st.cfEdgeIP} (primary)` });
    (st.backupEdgeIPs || []).forEach((ip) => {
      if (ip && ip !== st.cfEdgeIP) ips.push({ value: ip, label: `${ip} (backup)` });
    });
    if (st.cfDomain && st.cfDomain !== st.cfEdgeIP) {
      ips.push({ value: st.cfDomain, label: `${st.cfDomain} (domain)` });
    }

    const sel = $("edge-ip-select");
    const prev = sel.value;
    sel.innerHTML =
      ips.map((o) => `<option value="${esc(o.value)}">${esc(o.label)}</option>`).join("") +
      `<option value="__custom__">Custom IP...</option>`;
    if (prev && [...sel.options].some((o) => o.value === prev)) {
      sel.value = prev;
    }

    const qrSel = $("qr-edge-select");
    qrSel.innerHTML = ips.map((o) => `<option value="${esc(o.value)}">${esc(o.label)}</option>`).join("");
  }

  // ---------- Users Table ----------------------------------------------------

  function renderUsersTable() {
    const tbody = $("users-tbody");
    const query = $("user-search").value.trim().toLowerCase();
    const filtered = state.users.filter((u) => {
      if (!query) return true;
      return (
        (u.label || "").toLowerCase().includes(query) ||
        (u.id || "").toLowerCase().includes(query) ||
        (u.note || "").toLowerCase().includes(query)
      );
    });

    if (filtered.length === 0) {
      tbody.innerHTML = `<tr><td colspan="5" class="empty-row">${
        state.users.length === 0
          ? 'No VLESS users configured yet. Click "Add user" above to create one.'
          : "No users match your search filter."
      }</td></tr>`;
      return;
    }

    const now = Date.now();
    tbody.innerHTML = filtered
      .map((u) => {
        const used = (u.usedUpBytes || 0) + (u.usedDownBytes || 0);
        const quota = u.quotaBytes || 0;
        const expired = u.expiresAt && new Date(u.expiresAt).getTime() < now;
        const quotaExceeded = quota > 0 && used >= quota;

        let badgeClass = "badge-active";
        let badgeText = "Active";
        if (!u.enabled) {
          badgeClass = "badge-paused";
          badgeText = "Paused";
        } else if (expired) {
          badgeClass = "badge-danger";
          badgeText = "Expired";
        } else if (quotaExceeded) {
          badgeClass = "badge-danger";
          badgeText = "Quota reached";
        }

        let quotaHTML = "";
        if (quota > 0) {
          const pct = Math.min(100, Math.round((used / quota) * 100));
          const fillClass = pct >= 100 ? "full" : pct >= 80 ? "warn" : "";
          quotaHTML = `<div class="quota-track"><div class="quota-fill ${fillClass}" style="width:${pct}%"></div></div>
            <span class="traffic-sub tabular">${formatBytes(used)} / ${formatBytes(quota)} (${pct}%)</span>`;
        } else {
          quotaHTML = `<span class="traffic-sub tabular">Up ${formatBytes(u.usedUpBytes)} · Down ${formatBytes(u.usedDownBytes)}</span>`;
        }

        const expiryText = u.expiresAt ? new Date(u.expiresAt).toISOString().slice(0, 10) : "Never";

        return `<tr data-user-id="${esc(u.id)}">
          <td>
            <div class="user-primary">
              <span>${esc(u.label || "(unlabeled)")}</span>
              ${u.note ? `<span class="user-note">· ${esc(u.note)}</span>` : ""}
            </div>
            <div class="user-uuid">${esc(u.id)}</div>
          </td>
          <td><span class="badge ${badgeClass}">${badgeText}</span></td>
          <td>
            <div class="traffic-stack">
              <span class="traffic-nums tabular">${formatBytes(used)}</span>
              ${quotaHTML}
            </div>
          </td>
          <td class="tabular">${esc(expiryText)}</td>
          <td class="col-actions">
            <div class="action-group">
              <button type="button" class="icon-btn" data-action="copy" title="Copy vless:// link" aria-label="Copy link">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>
              </button>
              <button type="button" class="icon-btn" data-action="qr" title="QR code & client config" aria-label="Show QR code">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="3" width="7" height="7"/><rect x="14" y="3" width="7" height="7"/><rect x="3" y="14" width="7" height="7"/><path d="M14 14h3v3h-3zM20 14v3h-3M14 20h6"/></svg>
              </button>
              <button type="button" class="icon-btn" data-action="toggle" title="${u.enabled ? "Pause user" : "Enable user"}" aria-label="${u.enabled ? "Pause user" : "Enable user"}">
                ${
                  u.enabled
                    ? `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="4" width="4" height="16"/><rect x="14" y="4" width="4" height="16"/></svg>`
                    : `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"><polygon points="5 3 19 12 5 21 5 3"/></svg>`
                }
              </button>
              <button type="button" class="icon-btn" data-action="edit" title="Edit user" aria-label="Edit user">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"><path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/></svg>
              </button>
              <button type="button" class="icon-btn danger" data-action="delete" title="Delete user" aria-label="Delete user">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"><polyline points="3 6 5 6 21 6"/><path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6M14 11v6"/><path d="M9 6V4a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2"/></svg>
              </button>
            </div>
          </td>
        </tr>`;
      })
      .join("");
  }

  // ---------- QR Dialog ------------------------------------------------------

  function openQRDialog(user) {
    state.qrUser = user;
    $("qr-dialog-title").textContent = `Client import — ${user.label || user.id.slice(0, 8)}`;
    const qrSel = $("qr-edge-select");
    const activeEdge = getActiveEdgeIP();
    if ([...qrSel.options].some((o) => o.value === activeEdge)) {
      qrSel.value = activeEdge;
    }
    updateQRContent();
    $("qr-copy-sub-btn").hidden = !(state.settings && state.settings.enableSubLink);
    $("qr-dialog").showModal();
  }

  function updateQRContent() {
    if (!state.qrUser) return;
    const edgeIP = $("qr-edge-select").value || getActiveEdgeIP();
    const uri = buildClientVLESSLink(state.qrUser, edgeIP);
    $("qr-vless-uri").value = uri;
    try {
      $("qr-svg-wrap").innerHTML = window.KingStealthQR.renderSVG(uri, 3);
    } catch (err) {
      $("qr-svg-wrap").textContent = err.message;
    }

    const st = state.settings || {};
    $("qr-manual-kv").innerHTML = `
      <div><dt>Address</dt><dd class="mono">${esc(edgeIP)}</dd></div>
      <div><dt>Port</dt><dd class="mono">${esc(st.clientPort || 443)}</dd></div>
      <div><dt>Host / SNI</dt><dd class="mono">${esc(st.cfDomain || "(set in Configuration)")}</dd></div>
      <div><dt>Transport</dt><dd class="mono">xhttp / ${esc(st.xhttpMode || "packet-up")}</dd></div>
      <div><dt>Path</dt><dd class="mono">${esc(st.xhttpPath || "/")}</dd></div>
      <div><dt>uTLS / ALPN</dt><dd class="mono">${esc(st.clientFingerprint || "chrome")} / h2</dd></div>
    `;
  }

  // ---------- Edit User Dialog -----------------------------------------------

  function openEditDialog(user) {
    $("edit-user-id").value = user.id;
    $("edit-user-label").value = user.label || "";
    $("edit-user-quota").value = user.quotaBytes ? (user.quotaBytes / (1024 * 1024 * 1024)).toFixed(2) : "";
    $("edit-user-expiry").value = user.expiresAt ? new Date(user.expiresAt).toISOString().slice(0, 10) : "";
    $("edit-user-note").value = user.note || "";
    $("edit-user-error").hidden = true;
    $("edit-user-dialog").showModal();
  }

  // ---------- Settings Form --------------------------------------------------

  function populateSettingsForm() {
    const st = state.settings;
    if (!st) return;
    $("set-cf-domain").value = st.cfDomain || "";
    $("set-cf-edge-ip").value = st.cfEdgeIP || "";
    $("set-backup-ips").value = (st.backupEdgeIPs || []).join(", ");
    $("set-client-port").value = st.clientPort || 443;
    $("set-client-fp").value = st.clientFingerprint || "chrome";
    $("set-client-tls").checked = st.clientTLS !== false;
    $("set-xhttp-path").value = st.xhttpPath || "";
    $("set-xhttp-mode").value = st.xhttpMode || "packet-up";
    $("set-panel-path").value = st.panelPath || "";
    $("set-decoy-mode").value = st.decoyMode || "404";
    $("set-health-path").value = st.healthPath || "";
    $("set-enable-sub").checked = !!st.enableSubLink;
    $("set-cf-only").checked = !!st.cfOnlyProxy;
    $("set-enable-warp").checked = !!st.enableWarp;
    $("set-warp-addr").value = st.warpProxyAddr || "127.0.0.1:40000";
    $("set-block-private").checked = !!st.blockPrivateIP;
    $("set-block-bt").checked = !!st.blockBitTorrent;
    $("set-block-ads").checked = !!st.blockAds;
    $("set-log-level").value = st.logLevel || "warning";
    $("pw-username").value = state.username || "admin";
  }

  async function refreshCertInfo() {
    try {
      const data = await api("/certs");
      renderCertBox(data.cert);
    } catch {
      /* ignore */
    }
  }

  function renderCertBox(cert) {
    const box = $("cert-status-box");
    if (cert && cert.installed) {
      box.className = "info-box ok";
      const sans = (cert.dnsNames || []).join(", ") || cert.subject;
      const exp = cert.notAfter ? new Date(cert.notAfter).toISOString().slice(0, 10) : "";
      box.textContent = `Installed: ${sans}${exp ? ` · Expires ${exp}` : ""}`;
    } else {
      box.className = "info-box";
      box.textContent = "No Origin certificate installed (running HTTP mode for PaaS / external reverse proxy).";
    }
  }

  // ---------- Logs & Config Preview ------------------------------------------

  async function loadLogs() {
    if (state.logsPaused) return;
    try {
      const data = await api("/logs?limit=200");
      state.lastLogs = data.logs || [];
      renderLogs();
    } catch {
      /* ignore transient poll error */
    }
  }

  function renderLogs() {
    const filter = $("log-filter").value;
    const lines = state.lastLogs
      .filter((entry) => filter === "all" || entry.source === filter)
      .map((entry) => {
        const ts = entry.timestamp ? new Date(entry.timestamp).toISOString().slice(11, 19) : "--:--:--";
        return `${ts} [${entry.source}] ${entry.message}`;
      });
    const pre = $("log-output");
    pre.textContent = lines.length ? lines.join("\n") : "No log entries for this filter yet.";
    pre.scrollTop = pre.scrollHeight;
  }

  function startLogsPolling() {
    stopLogsPolling();
    state.logsTimer = setInterval(loadLogs, 3000);
  }

  function stopLogsPolling() {
    if (state.logsTimer) {
      clearInterval(state.logsTimer);
      state.logsTimer = null;
    }
  }

  async function loadXrayConfigPreview() {
    try {
      const data = await api("/xray/config");
      $("xray-config-preview").textContent = data.config || "";
    } catch (err) {
      $("xray-config-preview").textContent = `Error: ${err.message}`;
    }
  }

  // ---------- Event Wiring ---------------------------------------------------

  function bindEvents() {
    // Login
    $("login-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const errEl = $("login-error");
      const btn = $("login-submit");
      errEl.hidden = true;
      btn.disabled = true;
      try {
        const res = await api("/auth/login", {
          method: "POST",
          body: JSON.stringify({
            username: $("login-username").value.trim(),
            password: $("login-password").value,
          }),
        });
        state.username = res.username;
        await showApp();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      } finally {
        btn.disabled = false;
      }
    });

    // Logout
    $("logout-btn").addEventListener("click", async () => {
      try {
        await api("/auth/logout", { method: "POST" });
      } catch {
        /* ignore */
      }
      showAuth();
    });

    // Navigation tabs
    document.querySelectorAll(".nav-item").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.tab));
    });

    // Reload Xray
    $("restart-xray-btn").addEventListener("click", async () => {
      const btn = $("restart-xray-btn");
      btn.disabled = true;
      try {
        await api("/xray/restart", { method: "POST" });
        toast("Xray configuration validated and reloaded", "ok");
        setTimeout(refreshStatus, 600);
      } catch (err) {
        toast(err.message, "error");
      } finally {
        btn.disabled = false;
      }
    });

    // Search & Edge IP switcher
    $("user-search").addEventListener("input", renderUsersTable);
    $("edge-ip-select").addEventListener("change", () => {
      $("edge-ip-custom").hidden = $("edge-ip-select").value !== "__custom__";
    });
    $("qr-edge-select").addEventListener("change", updateQRContent);

    // Copy all links
    $("copy-all-links-btn").addEventListener("click", () => {
      const edgeIP = getActiveEdgeIP();
      const links = state.users.filter((u) => u.enabled).map((u) => buildClientVLESSLink(u, edgeIP));
      if (!links.length) {
        toast("No enabled users to export", "error");
        return;
      }
      copyText(links.join("\n"), `Copied ${links.length} vless:// link(s)`);
    });

    // Add User drawer
    $("toggle-add-user-btn").addEventListener("click", () => {
      const form = $("add-user-form");
      form.hidden = !form.hidden;
      if (!form.hidden) $("new-user-label").focus();
    });
    $("cancel-add-user-btn").addEventListener("click", () => {
      $("add-user-form").hidden = true;
      $("add-user-error").hidden = true;
    });
    $("add-user-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const errEl = $("add-user-error");
      const btn = $("submit-add-user-btn");
      errEl.hidden = true;
      btn.disabled = true;
      try {
        const expVal = $("new-user-expiry").value;
        const payload = {
          label: $("new-user-label").value.trim(),
          uuid: $("new-user-uuid").value.trim(),
          quotaGB: parseFloat($("new-user-quota").value) || 0,
          expiresAt: expVal ? new Date(`${expVal}T23:59:59Z`).toISOString() : null,
          note: $("new-user-note").value.trim(),
        };
        const res = await api("/users", { method: "POST", body: JSON.stringify(payload) });
        e.target.reset();
        e.target.hidden = true;
        toast(`Added user "${res.user.label}"`, "ok");
        await refreshAll();
        openQRDialog(res.user);
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      } finally {
        btn.disabled = false;
      }
    });

    // Users table row actions
    $("users-tbody").addEventListener("click", async (e) => {
      const btn = e.target.closest("button[data-action]");
      if (!btn) return;
      const tr = btn.closest("tr[data-user-id]");
      if (!tr) return;
      const user = state.users.find((u) => u.id === tr.dataset.userId);
      if (!user) return;

      const action = btn.dataset.action;
      if (action === "copy") {
        copyText(buildClientVLESSLink(user, getActiveEdgeIP()), `Copied link for ${user.label}`);
      } else if (action === "qr") {
        openQRDialog(user);
      } else if (action === "edit") {
        openEditDialog(user);
      } else if (action === "toggle") {
        btn.disabled = true;
        try {
          await api(`/users/${encodeURIComponent(user.id)}`, {
            method: "PATCH",
            body: JSON.stringify({ enabled: !user.enabled }),
          });
          toast(`${user.label} ${user.enabled ? "paused" : "enabled"}`, "ok");
          await refreshAll();
        } catch (err) {
          toast(err.message, "error");
        } finally {
          btn.disabled = false;
        }
      } else if (action === "delete") {
        const isLast = state.users.length <= 1;
        const msg = isLast
          ? `Delete "${user.label}"? This is the LAST remaining user.`
          : `Delete user "${user.label}" (${user.id})?`;
        if (!window.confirm(msg)) return;
        try {
          await api(`/users/${encodeURIComponent(user.id)}${isLast ? "?force=true" : ""}`, { method: "DELETE" });
          toast(`Deleted "${user.label}"`, "ok");
          await refreshAll();
        } catch (err) {
          toast(err.message, "error");
        }
      }
    });

    // QR Dialog buttons
    $("qr-copy-link-btn").addEventListener("click", () => {
      copyText($("qr-vless-uri").value, "Copied vless:// link");
    });
    $("qr-copy-sub-btn").addEventListener("click", () => {
      if (state.qrUser) copyText(buildSubURL(state.qrUser), "Copied subscription URL");
    });

    // Edit User Dialog
    $("edit-user-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const id = $("edit-user-id").value;
      const errEl = $("edit-user-error");
      const btn = $("edit-user-save-btn");
      errEl.hidden = true;
      btn.disabled = true;
      try {
        const expVal = $("edit-user-expiry").value;
        const payload = {
          label: $("edit-user-label").value.trim(),
          quotaGB: parseFloat($("edit-user-quota").value) || 0,
          note: $("edit-user-note").value.trim(),
          clearExpiry: !expVal,
          expiresAt: expVal ? new Date(`${expVal}T23:59:59Z`).toISOString() : null,
        };
        await api(`/users/${encodeURIComponent(id)}`, { method: "PATCH", body: JSON.stringify(payload) });
        $("edit-user-dialog").close();
        toast("User updated", "ok");
        await refreshAll();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      } finally {
        btn.disabled = false;
      }
    });

    $("edit-reset-stats-btn").addEventListener("click", async () => {
      const id = $("edit-user-id").value;
      try {
        await api(`/users/${encodeURIComponent(id)}/reset-stats`, { method: "POST" });
        toast("Traffic counters reset", "ok");
        await refreshAll();
      } catch (err) {
        toast(err.message, "error");
      }
    });

    $("edit-rotate-sub-btn").addEventListener("click", async () => {
      const id = $("edit-user-id").value;
      try {
        await api(`/users/${encodeURIComponent(id)}`, {
          method: "PATCH",
          body: JSON.stringify({ rotateSubToken: true }),
        });
        toast("Subscription token rotated", "ok");
        await refreshAll();
      } catch (err) {
        toast(err.message, "error");
      }
    });

    // Close dialog buttons
    document.querySelectorAll("[data-close-dialog]").forEach((btn) => {
      btn.addEventListener("click", () => $(btn.dataset.closeDialog).close());
    });

    // Settings form
    $("randomize-xhttp-btn").addEventListener("click", () => {
      const bytes = new Uint8Array(4);
      crypto.getRandomValues(bytes);
      const hex = [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
      $("set-xhttp-path").value = `/cdn-assets-${hex}`;
    });

    $("settings-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const errEl = $("settings-error");
      const btn = $("save-settings-btn");
      errEl.hidden = true;
      btn.disabled = true;
      try {
        const backups = $("set-backup-ips")
          .value.split(/[\n,]+/)
          .map((s) => s.trim())
          .filter(Boolean);
        const payload = {
          ...(state.settings || {}),
          cfDomain: $("set-cf-domain").value.trim(),
          cfEdgeIP: $("set-cf-edge-ip").value.trim(),
          backupEdgeIPs: backups,
          clientPort: parseInt($("set-client-port").value, 10) || 443,
          clientFingerprint: $("set-client-fp").value,
          clientTLS: $("set-client-tls").checked,
          xhttpPath: $("set-xhttp-path").value.trim(),
          xhttpMode: $("set-xhttp-mode").value,
          panelPath: $("set-panel-path").value.trim(),
          decoyMode: $("set-decoy-mode").value,
          healthPath: $("set-health-path").value.trim(),
          enableSubLink: $("set-enable-sub").checked,
          cfOnlyProxy: $("set-cf-only").checked,
          enableWarp: $("set-enable-warp").checked,
          warpProxyAddr: $("set-warp-addr").value.trim(),
          blockPrivateIP: $("set-block-private").checked,
          blockBitTorrent: $("set-block-bt").checked,
          blockAds: $("set-block-ads").checked,
          logLevel: $("set-log-level").value,
        };
        const res = await api("/settings", { method: "PUT", body: JSON.stringify(payload) });
        state.settings = res.settings;
        toast("Settings validated and applied", "ok");
        if (res.panelPathChanged) {
          window.location.href = `${res.settings.panelPath}/`;
          return;
        }
        await refreshAll();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      } finally {
        btn.disabled = false;
      }
    });

    // TLS Certs
    $("cert-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const btn = $("save-cert-btn");
      btn.disabled = true;
      try {
        const res = await api("/certs", {
          method: "PUT",
          body: JSON.stringify({
            certPem: $("cert-pem").value,
            keyPem: $("key-pem").value,
          }),
        });
        renderCertBox(res.cert);
        $("cert-pem").value = "";
        $("key-pem").value = "";
        toast(
          res.restartAdvised
            ? "Certificate installed. Restart container to switch listener to TLS."
            : "TLS certificate verified and reloaded live.",
          "ok"
        );
      } catch (err) {
        toast(err.message, "error");
      } finally {
        btn.disabled = false;
      }
    });

    $("clear-cert-btn").addEventListener("click", async () => {
      if (!window.confirm("Remove installed TLS Origin certificate?")) return;
      try {
        await api("/certs", { method: "DELETE" });
        renderCertBox({ installed: false });
        toast("TLS certificate removed", "ok");
      } catch (err) {
        toast(err.message, "error");
      }
    });

    // Password change
    $("password-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const btn = $("save-pw-btn");
      btn.disabled = true;
      try {
        const res = await api("/auth/password", {
          method: "POST",
          body: JSON.stringify({
            currentPassword: $("pw-current").value,
            newUsername: $("pw-username").value.trim(),
            newPassword: $("pw-new").value,
          }),
        });
        state.username = res.username;
        e.target.reset();
        $("pw-username").value = state.username;
        toast("Admin credentials updated", "ok");
      } catch (err) {
        toast(err.message, "error");
      } finally {
        btn.disabled = false;
      }
    });

    // Diagnostics & Logs
    $("refresh-diag-btn").addEventListener("click", refreshStatus);
    $("test-egress-btn").addEventListener("click", async () => {
      const btn = $("test-egress-btn");
      const errEl = $("egress-err");
      btn.disabled = true;
      errEl.hidden = true;
      $("egress-ip").textContent = "Testing...";
      try {
        const res = await api("/egress");
        $("egress-mode").textContent = res.mode || "--";
        $("egress-ip").textContent = res.ip || "--";
        $("egress-warp").textContent = res.warpState || "off";
        $("egress-loc").textContent = res.location || "--";
        if (res.error) {
          errEl.textContent = res.error;
          errEl.hidden = false;
        }
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      } finally {
        btn.disabled = false;
      }
    });

    $("log-filter").addEventListener("change", renderLogs);
    $("log-pause-btn").addEventListener("click", () => {
      state.logsPaused = !state.logsPaused;
      $("log-pause-btn").textContent = state.logsPaused ? "Resume" : "Pause";
      if (!state.logsPaused) loadLogs();
    });
    $("log-copy-btn").addEventListener("click", () => {
      copyText($("log-output").textContent, "Logs copied");
    });

    // Backup & Restore
    $("download-backup-btn").addEventListener("click", () => {
      window.location.href = "./api/backup";
    });
    $("export-links-txt-btn").addEventListener("click", () => {
      const edgeIP = getActiveEdgeIP();
      const lines = state.users.map((u) => buildClientVLESSLink(u, edgeIP));
      const blob = new Blob([lines.join("\n") + "\n"], { type: "text/plain;charset=utf-8" });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = "kingstealth-vless-links.txt";
      a.click();
      URL.revokeObjectURL(url);
    });
    $("restore-file-input").addEventListener("change", async (e) => {
      const file = e.target.files?.[0];
      if (!file) return;
      const statusEl = $("restore-status");
      statusEl.hidden = true;
      try {
        const text = await file.text();
        JSON.parse(text); // verify syntax before sending
        const res = await api("/restore", { method: "POST", body: text });
        statusEl.className = "inline-alert ok";
        statusEl.textContent = `Restored ${res.users} user(s) and validated Xray config.`;
        statusEl.hidden = false;
        toast("Backup restored", "ok");
        await refreshAll();
        loadXrayConfigPreview();
      } catch (err) {
        statusEl.className = "inline-alert error";
        statusEl.textContent = err.message;
        statusEl.hidden = false;
      } finally {
        e.target.value = "";
      }
    });
    $("refresh-xray-cfg-btn").addEventListener("click", loadXrayConfigPreview);
    $("copy-xray-cfg-btn").addEventListener("click", () => {
      copyText($("xray-config-preview").textContent, "Xray config copied");
    });
  }

  bindEvents();
  checkSession();
})();
