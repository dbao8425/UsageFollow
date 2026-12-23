const HEALTH_URL = "http://127.0.0.1:47821/api/health";
const DAY_MS = 24 * 60 * 60 * 1000;

// Exact v2.8.0 DualQuotaRing palettes from ControlCenterPanel.swift
const PRIMARY_PROVIDERS = [
  {
    id: "Gemini",
    label: "Gemini",
    icon: "icons/providers/gemini.png",
    url: "https://gemini.google.com/",
    hostMatches: ["gemini.google.com"],
    innerColor: "#80d1ff",
    outerColor: "#2470e0"
  },
  {
    id: "AI Studio",
    label: "AI Studio",
    icon: "icons/providers/aistudio.png",
    url: "https://aistudio.google.com/",
    hostMatches: ["aistudio.google.com"],
    innerColor: "#70e6b3",
    outerColor: "#148ac7"
  },
  {
    id: "Claude",
    label: "Claude",
    icon: "icons/providers/claude.png",
    url: "https://claude.ai/",
    hostMatches: ["claude.ai"],
    innerColor: "#ffad73",
    outerColor: "#d95224"
  },
  {
    id: "ChatGPT",
    label: "ChatGPT",
    icon: "icons/providers/chatgpt.png",
    url: "https://chatgpt.com/",
    hostMatches: ["chatgpt.com", "chat.openai.com"],
    innerColor: "#7ae6c2",
    outerColor: "#0f8f6b",
    templateIcon: true
  }
];

const WEB_AI_PROVIDERS = [
  {
    id: "Perplexity",
    label: "Perplexity",
    icon: "icons/providers/perplexity.png",
    url: "https://www.perplexity.ai/",
    hostMatches: ["perplexity.ai"]
  },
  {
    id: "Grok",
    label: "Grok",
    icon: "icons/providers/grok.png",
    url: "https://grok.com/",
    hostMatches: ["grok.com", "x.com/i/grok"],
    templateIcon: true
  },
  {
    id: "Poe",
    label: "Poe",
    icon: "icons/providers/poe.png",
    url: "https://poe.com/",
    hostMatches: ["poe.com"]
  },
  {
    id: "DeepSeek",
    label: "DeepSeek",
    icon: "icons/providers/deepseek.png",
    url: "https://chat.deepseek.com/",
    hostMatches: ["chat.deepseek.com"]
  },
  {
    id: "Qwen",
    label: "Qwen",
    icon: "icons/providers/qwen.png",
    url: "https://chat.qwen.ai/",
    hostMatches: ["chat.qwen.ai"]
  }
];

let cachedState = {
  showOverlay: true,
  accountUsage: {},
  activeAccountKey: "default",
  providerActivity: {},
  lastGlobalEvent: null,
  lastUsageSyncResult: null,
  lastSyncAt: null,
  lastHeartbeatAt: null,
  lastSyncOk: null,
  lastAccount: null,
  lastModel: null,
  lastEffort: null,
  lastError: null
};
let selectedAccountKey = null;
let autoSyncTriggeredOnOpen = false;
let openTabMap = new Map(); // providerId -> tab
let activeTabName = "overview";

function getManifestVersion() {
  return (chrome.runtime.getManifest && chrome.runtime.getManifest().version) || "2.8.0";
}

function setActiveTab(name) {
  activeTabName = name === "gemini" ? "gemini" : "overview";
  const tabOverview = document.getElementById("tabOverview");
  const tabGemini = document.getElementById("tabGemini");
  const panelOverview = document.getElementById("panelOverview");
  const panelGemini = document.getElementById("panelGemini");

  const isGemini = activeTabName === "gemini";
  tabOverview.setAttribute("aria-selected", String(!isGemini));
  tabGemini.setAttribute("aria-selected", String(isGemini));
  panelOverview.hidden = isGemini;
  panelGemini.hidden = !isGemini;
}

function renderReloadBanner(pendingVersion) {
  const banner = document.getElementById("reloadBanner");
  const textEl = document.getElementById("reloadBannerText");
  if (!banner || !textEl) return;

  const currentVersion = getManifestVersion();
  if (pendingVersion && pendingVersion !== currentVersion) {
    textEl.textContent = `Extension v${pendingVersion} đã sẵn sàng trên máy (hiện tại v${currentVersion}). Bấm để mở trang quản lý và tải lại.`;
    banner.style.display = "block";
  } else {
    banner.style.display = "none";
  }
}

async function checkHealth() {
  const pillEl = document.getElementById("connPill");
  const connEl = document.getElementById("connStatus");
  try {
    const res = await fetch(HEALTH_URL, { cache: "no-store" });
    if (res.ok) {
      const data = await res.json().catch(() => null);
      const appVer = data && typeof data.version === "string" ? data.version.trim() : "";
      pillEl.className = "conn-pill ok";
      connEl.textContent = appVer ? `Đã kết nối v${appVer}` : "Đã kết nối";
      const remoteExtVer =
        data && typeof data.extension_version === "string"
          ? data.extension_version.trim()
          : "";
      const currentVer = getManifestVersion();
      if (remoteExtVer && remoteExtVer !== currentVer) {
        sendBg({ type: "UF_CHECK_HEALTH" });
      }
    } else {
      pillEl.className = "conn-pill err";
      connEl.textContent = `HTTP ${res.status}`;
    }
  } catch {
    pillEl.className = "conn-pill err";
    connEl.textContent = "Chưa mở app";
  }
}

async function refreshOpenTabs() {
  const map = new Map();
  try {
    const tabs = await chrome.tabs.query({});
    const allProviders = [...PRIMARY_PROVIDERS, ...WEB_AI_PROVIDERS];
    for (const tab of tabs) {
      if (!tab.url) continue;
      const lower = tab.url.toLowerCase();
      for (const p of allProviders) {
        if (p.hostMatches.some((h) => lower.includes(h))) {
          const existing = map.get(p.id);
          if (!existing || tab.active) {
            map.set(p.id, tab);
          }
        }
      }
    }
  } catch (_) {}
  openTabMap = map;

  const badge = document.getElementById("activeTabsBadge");
  if (badge) {
    badge.textContent = map.size > 0 ? `${map.size} đang mở` : "9 AI";
  }
}

async function openOrFocusProvider(provider) {
  const existing = openTabMap.get(provider.id);
  if (existing && typeof existing.id === "number") {
    try {
      await chrome.tabs.update(existing.id, { active: true });
      if (typeof existing.windowId === "number") {
        await chrome.windows.update(existing.windowId, { focused: true });
      }
      return;
    } catch (_) {}
  }
  await chrome.tabs.create({ url: provider.url });
}

function ringColor(pct, baseColor, isOuter) {
  if (typeof pct !== "number" || !Number.isFinite(pct)) return null;
  if (pct >= 95) return isOuter ? "#db1f29" : "#ff7373";
  if (pct >= 80) return isOuter ? "#e66b0f" : "#ffbd57";
  return baseColor;
}

function buildDualRingHtml({ icon, label, innerPct, outerPct, innerColor, outerColor, size = 44, templateIcon = false }) {
  const strokeW = size >= 52 ? 3.8 : 3.2;
  const rOuter = (size - strokeW) / 2;
  const rInner = rOuter - strokeW - 1.6;
  const cOuter = 2 * Math.PI * rOuter;
  const cInner = 2 * Math.PI * rInner;

  const hasOuter = typeof outerPct === "number" && Number.isFinite(outerPct);
  const hasInner = typeof innerPct === "number" && Number.isFinite(innerPct);
  const outerProg = hasOuter ? Math.min(1, Math.max(0.02, outerPct / 100)) : 0;
  const innerProg = hasInner ? Math.min(1, Math.max(0.02, innerPct / 100)) : 0;

  const outerStroke = ringColor(outerPct, outerColor, true);
  const innerStroke = ringColor(innerPct, innerColor, false);
  const cx = size / 2;

  return `
    <svg class="ring-svg" viewBox="0 0 ${size} ${size}" aria-hidden="true">
      <circle cx="${cx}" cy="${cx}" r="${rOuter.toFixed(2)}" fill="none" stroke="var(--track-ring-outer)" stroke-width="${strokeW}" />
      ${
        hasOuter
          ? `<circle cx="${cx}" cy="${cx}" r="${rOuter.toFixed(2)}" fill="none" stroke="${outerStroke}" stroke-width="${strokeW}" stroke-linecap="round" stroke-dasharray="${cOuter.toFixed(2)}" stroke-dashoffset="${(cOuter * (1 - outerProg)).toFixed(2)}" />`
          : ""
      }
      <circle cx="${cx}" cy="${cx}" r="${rInner.toFixed(2)}" fill="none" stroke="var(--track-ring-inner)" stroke-width="${strokeW}" />
      ${
        hasInner
          ? `<circle cx="${cx}" cy="${cx}" r="${rInner.toFixed(2)}" fill="none" stroke="${innerStroke}" stroke-width="${strokeW}" stroke-linecap="round" stroke-dasharray="${cInner.toFixed(2)}" stroke-dashoffset="${(cInner * (1 - innerProg)).toFixed(2)}" />`
          : ""
      }
    </svg>
    <img class="ring-logo${templateIcon ? " icon-template" : ""}" src="${UFUsageMath.escapeHtml(icon)}" alt="${UFUsageMath.escapeHtml(label)}" />
  `;
}

function countRecentPrompts(entry, now) {
  if (!entry || !Array.isArray(entry.prompt_timestamps)) return 0;
  return entry.prompt_timestamps.filter((t) => typeof t === "number" && t > now - DAY_MS).length;
}

function formatCompactPct(val) {
  if (typeof val !== "number" || !Number.isFinite(val)) return null;
  return val >= 10 || Number.isInteger(val) ? `${Math.round(val)}%` : `${val.toFixed(1)}%`;
}

function renderOverview() {
  const now = Date.now();
  const primaryGrid = document.getElementById("primaryGrid");
  const webGrid = document.getElementById("webGrid");
  if (!primaryGrid || !webGrid) return;

  const geminiEntry =
    (cachedState.accountUsage && cachedState.accountUsage[selectedAccountKey]) || null;
  const geminiStats = UFUsageMath.computeWindowStats(geminiEntry, now);
  const activity = cachedState.providerActivity || {};

  // Update Gemini tab badge
  const geminiTabBadge = document.getElementById("geminiTabBadge");
  if (geminiTabBadge) {
    const g5 = formatCompactPct(geminiStats.five_hour_percent);
    geminiTabBadge.textContent = g5 || `${geminiStats.prompt_count_5h} lượt`;
  }

  // Render Primary 4 AI Tiles
  primaryGrid.innerHTML = "";
  for (const p of PRIMARY_PROVIDERS) {
    const act = activity[p.id] || null;
    const isOpen = openTabMap.has(p.id);

    let innerPct = null;
    let outerPct = null;
    let mainVal = "Sẵn sàng";
    let subText = isOpen ? "Đang mở trên Chrome" : "Bấm để mở";
    let severityClass = "";

    if (p.id === "Gemini") {
      innerPct = geminiStats.five_hour_percent;
      outerPct = geminiStats.seven_day_percent;
      const p5 = formatCompactPct(innerPct);
      const p7 = formatCompactPct(outerPct);
      mainVal = p5 ? `${p5} · 5h` : `${geminiStats.prompt_count_5h} lượt`;
      subText = p7 ? `Tuần: ${p7}` : isOpen ? "Xem chi tiết Gemini" : "Chờ đồng bộ /usage";
      const maxPct = Math.max(innerPct ?? 0, outerPct ?? 0);
      if (maxPct >= 95 || geminiStats.is_limit_active) severityClass = "crit";
      else if (maxPct >= 80) severityClass = "warn";
    } else if (p.id === "Claude") {
      innerPct = act && typeof act.five_hour_percent === "number" ? act.five_hour_percent : null;
      outerPct = act && typeof act.seven_day_percent === "number" ? act.seven_day_percent : null;
      const p5 = formatCompactPct(innerPct);
      const p7 = formatCompactPct(outerPct);
      mainVal = p5 ? `${p5} · 5h` : isOpen ? "Đang theo dõi" : "Chưa đồng bộ";
      subText = p7 ? `Tuần: ${p7}` : act && act.account_email ? act.account_email : isOpen ? "claude.ai đang mở" : "Mở claude.ai";
      const maxPct = Math.max(innerPct ?? 0, outerPct ?? 0);
      if (maxPct >= 95) severityClass = "crit";
      else if (maxPct >= 80) severityClass = "warn";
    } else {
      // AI Studio & ChatGPT
      const count24h = countRecentPrompts(act, now);
      innerPct = act && typeof act.five_hour_percent === "number" ? act.five_hour_percent : null;
      outerPct = act && typeof act.seven_day_percent === "number" ? act.seven_day_percent : null;
      const p5 = formatCompactPct(innerPct);
      if (p.id === "AI Studio" && act && typeof act.rpd_used === "number" && typeof act.rpd_limit === "number" && act.rpd_limit > 0) {
        mainVal = `${act.rpd_used}/${act.rpd_limit} RPD`;
      } else if (p5) {
        mainVal = `${p5} · ${count24h} lượt`;
      } else if (count24h > 0) {
        mainVal = `${count24h} lượt (24h)`;
      } else {
        mainVal = isOpen ? "Đang theo dõi" : "Sẵn sàng";
      }
      subText =
        (act && act.limit_message) ||
        (act && act.model) ||
        (isOpen ? "Đang mở trên Chrome" : `Mở ${p.label}`);
      if ((act && act.limit_hit) || (innerPct ?? 0) >= 95) severityClass = "crit";
      else if ((innerPct ?? 0) >= 80) severityClass = "warn";
    }

    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = `ai-tile ${severityClass}`.trim();
    btn.title = p.id === "Gemini" ? "Xem chi tiết Gemini Web" : `Mở hoặc chuyển tới ${p.label}`;
    btn.innerHTML = `
      <div class="ring-wrap">
        ${buildDualRingHtml({
          icon: p.icon,
          label: p.label,
          innerPct,
          outerPct,
          innerColor: p.innerColor,
          outerColor: p.outerColor,
          size: 44,
          templateIcon: Boolean(p.templateIcon)
        })}
      </div>
      <div class="tile-meta">
        <div class="tile-name-row">
          <span class="tile-name">${UFUsageMath.escapeHtml(p.label)}</span>
          ${isOpen ? '<span class="live-dot" title="Tab đang mở"></span>' : ""}
        </div>
        <div class="tile-val">${UFUsageMath.escapeHtml(mainVal)}</div>
        <div class="tile-sub">${UFUsageMath.escapeHtml(subText)}</div>
      </div>
    `;
    btn.addEventListener("click", () => {
      if (p.id === "Gemini") {
        setActiveTab("gemini");
      } else {
        openOrFocusProvider(p);
      }
    });
    primaryGrid.appendChild(btn);
  }

  // Render Group 2: 5 Web AI Chips
  webGrid.innerHTML = "";
  for (const p of WEB_AI_PROVIDERS) {
    const act = activity[p.id] || null;
    const isOpen = openTabMap.has(p.id);
    const count24h = countRecentPrompts(act, now);
    const limitHit = Boolean(act && act.limit_hit);

    const chip = document.createElement("button");
    chip.type = "button";
    chip.className = `web-chip ${limitHit ? "warn" : ""}`.trim();
    chip.title = act && act.limit_message
      ? `${p.label}: ${act.limit_message}`
      : isOpen
        ? `Chuyển tới tab ${p.label}`
        : `Mở ${p.label}`;

    const dotHtml = limitHit
      ? '<span class="web-chip-dot limit" title="Chạm giới hạn"></span>'
      : isOpen
        ? '<span class="web-chip-dot" title="Tab đang mở"></span>'
        : "";

    chip.innerHTML = `
      ${dotHtml}
      <img class="web-chip-icon ${p.templateIcon ? "icon-template" : ""}" src="${UFUsageMath.escapeHtml(p.icon)}" alt="${UFUsageMath.escapeHtml(p.label)}" />
      <span class="web-chip-name">${UFUsageMath.escapeHtml(p.label)}</span>
      <span class="web-chip-count ${count24h > 0 ? "active" : ""}">${count24h > 0 ? `${count24h} lượt` : isOpen ? "Mở" : "—"}</span>
    `;
    chip.addEventListener("click", () => openOrFocusProvider(p));
    webGrid.appendChild(chip);
  }

  renderGlobalActivity();
}

function renderGlobalActivity() {
  const titleEl = document.getElementById("globalActivityTitle");
  const subEl = document.getElementById("globalActivitySub");
  if (!titleEl || !subEl) return;

  const ev = cachedState.lastGlobalEvent;
  const usageRes = cachedState.lastUsageSyncResult;
  const usageNote = usageRes
    ? `/usage: ${usageRes.ok ? `OK (${usageRes.method || "auto"})` : `chưa lấy được (${usageRes.reason || "?"})`} lúc ${new Date(usageRes.at).toLocaleTimeString()}`
    : "";

  if (ev && ev.provider) {
    if (ev.ok === false) {
      titleEl.textContent = `Lỗi đồng bộ ${ev.provider} (${ev.timeStr || ""})`;
      subEl.textContent = ev.error || "Chưa kết nối được Usage Follow.";
    } else {
      const modelPart = ev.model && ev.model !== ev.provider ? ` · ${ev.model}` : "";
      const effortPart = ev.effort && ev.effort !== "Auto" && ev.effort !== "Standard" ? ` (${ev.effort})` : "";
      titleEl.textContent = `${ev.provider}${modelPart}${effortPart}`;
      const timePart = ev.timeStr ? `Đồng bộ lúc ${ev.timeStr}` : "Đã đồng bộ";
      subEl.textContent = usageNote ? `${timePart} · ${usageNote}` : timePart;
    }
    return;
  }

  if (cachedState.lastSyncAt) {
    titleEl.textContent =
      cachedState.lastSyncOk === false
        ? `Lỗi đồng bộ (${cachedState.lastHeartbeatAt || cachedState.lastSyncAt})`
        : `Gemini · ${cachedState.lastModel || "Gemini"} (${cachedState.lastEffort || "Auto"})`;
    subEl.textContent =
      cachedState.lastSyncOk === false
        ? cachedState.lastError || "Không xác định"
        : `Prompt lúc ${cachedState.lastSyncAt}${usageNote ? ` · ${usageNote}` : ""}`;
  } else if (cachedState.lastHeartbeatAt) {
    titleEl.textContent =
      cachedState.lastSyncOk === false
        ? `Chưa gửi được về Usage Follow`
        : `Đã đồng bộ lúc ${cachedState.lastHeartbeatAt}`;
    subEl.textContent =
      cachedState.lastSyncOk === false
        ? cachedState.lastError || "Hãy mở ứng dụng Usage Follow."
        : usageNote || "Đang lắng nghe 9 nền tảng AI Web.";
  } else {
    titleEl.textContent = "Sẵn sàng đồng bộ 9 AI Web";
    subEl.textContent =
      usageNote || "Mở Gemini, AI Studio, Claude, ChatGPT hoặc 5 AI Web mở rộng để theo dõi.";
  }
}

function populateAccountSelect(accountUsage, activeKey) {
  const sel = document.getElementById("accountSelect");
  const keys = Object.keys(accountUsage || {});
  if (keys.length === 0) {
    keys.push(activeKey || "default");
  }

  if (!selectedAccountKey || !keys.includes(selectedAccountKey)) {
    selectedAccountKey = keys.includes(activeKey) ? activeKey : keys[0];
  }

  sel.innerHTML = "";
  for (const key of keys) {
    const entry = (accountUsage && accountUsage[key]) || {};
    const opt = document.createElement("option");
    opt.value = key;
    opt.textContent = entry.email || (key === "default" ? "Gemini Web (Mặc định)" : key);
    if (key === selectedAccountKey) opt.selected = true;
    sel.appendChild(opt);
  }
}

function renderGeminiStats() {
  const now = Date.now();
  const entry =
    (cachedState.accountUsage && cachedState.accountUsage[selectedAccountKey]) || null;
  const stats = UFUsageMath.computeWindowStats(entry, now);

  const lvl5h = UFUsageMath.getStatusLevel(stats.five_hour_percent);
  const lvl7d = UFUsageMath.getStatusLevel(stats.seven_day_percent);

  const heroRing = document.getElementById("geminiHeroRing");
  if (heroRing) {
    heroRing.innerHTML = buildDualRingHtml({
      icon: "icons/providers/gemini.png",
      label: "Gemini",
      innerPct: stats.five_hour_percent,
      outerPct: stats.seven_day_percent,
      innerColor: "#80d1ff",
      outerColor: "#2470e0",
      size: 54
    });
  }

  const fmt5h = UFUsageMath.formatPercent(stats.five_hour_percent);
  const fmt7d = UFUsageMath.formatPercent(stats.seven_day_percent);

  const heroPct5h = document.getElementById("heroPct5h");
  if (heroPct5h) {
    heroPct5h.textContent = fmt5h;
    heroPct5h.className = `hero-stat-val text-${lvl5h}`;
  }
  const heroPct7d = document.getElementById("heroPct7d");
  if (heroPct7d) {
    heroPct7d.textContent = fmt7d;
    heroPct7d.className = `hero-stat-val text-${lvl7d}`;
  }

  const pct5hEl = document.getElementById("pct5h");
  pct5hEl.textContent = fmt5h;
  pct5hEl.className = `metric-val text-${lvl5h}`;
  document.getElementById("cnt5h").textContent = `(${stats.prompt_count_5h} lượt)`;

  const bar5hEl = document.getElementById("bar5h");
  bar5hEl.style.width = `${typeof stats.five_hour_percent === "number" ? Math.min(100, stats.five_hour_percent) : 0}%`;
  bar5hEl.className = `bar-fill lvl-${lvl5h}`;
  document.getElementById("reset5h").textContent =
    stats.five_hour_reset_text || "Mở gemini.google.com/usage để lấy % thực";

  const pct7dEl = document.getElementById("pct7d");
  pct7dEl.textContent = fmt7d;
  pct7dEl.className = `metric-val text-${lvl7d}`;
  document.getElementById("cnt7d").textContent = `(${stats.prompt_count_7d} lượt)`;

  const bar7dEl = document.getElementById("bar7d");
  bar7dEl.style.width = `${typeof stats.seven_day_percent === "number" ? Math.min(100, stats.seven_day_percent) : 0}%`;
  bar7dEl.className = `bar-fill lvl-${lvl7d}`;
  document.getElementById("reset7d").textContent =
    stats.seven_day_reset_text || "Mở gemini.google.com/usage để lấy % thực";

  const warnEl = document.getElementById("limitWarn");
  if (stats.is_limit_active) {
    warnEl.style.display = "block";
    warnEl.textContent =
      stats.limit_message || "Đã phát hiện cảnh báo giới hạn Google One (100%).";
  } else {
    warnEl.style.display = "none";
  }
}

async function loadState() {
  const data = await chrome.storage.local.get([
    "showOverlay",
    "accountUsage",
    "activeAccountKey",
    "providerActivity",
    "lastGlobalEvent",
    "lastSyncAt",
    "lastHeartbeatAt",
    "lastSyncOk",
    "lastAccount",
    "lastModel",
    "lastEffort",
    "lastError",
    "lastUsageSyncResult",
    "pendingManualReloadVersion"
  ]);

  const verEl = document.getElementById("versionBadge");
  if (verEl) verEl.textContent = `v${getManifestVersion()}`;

  renderReloadBanner(data.pendingManualReloadVersion || null);

  cachedState = {
    showOverlay: data.showOverlay !== false,
    accountUsage: data.accountUsage || {},
    activeAccountKey: data.activeAccountKey || "default",
    providerActivity: data.providerActivity || {},
    lastGlobalEvent: data.lastGlobalEvent || null,
    lastUsageSyncResult: data.lastUsageSyncResult || null,
    lastSyncAt: data.lastSyncAt || null,
    lastHeartbeatAt: data.lastHeartbeatAt || null,
    lastSyncOk: data.lastSyncOk,
    lastAccount: data.lastAccount || null,
    lastModel: data.lastModel || null,
    lastEffort: data.lastEffort || null,
    lastError: data.lastError || null
  };

  document.getElementById("showOverlay").checked = cachedState.showOverlay;

  populateAccountSelect(cachedState.accountUsage, cachedState.activeAccountKey);
  await refreshOpenTabs();
  renderGeminiStats();
  renderOverview();

  if (!autoSyncTriggeredOnOpen) {
    autoSyncTriggeredOnOpen = true;
    const entry =
      (cachedState.accountUsage && cachedState.accountUsage[selectedAccountKey]) || null;
    const realUsage = entry && entry.realUsage ? entry.realUsage : null;
    const hasRealPct =
      realUsage &&
      (typeof realUsage.five_hour_percent === "number" ||
        typeof realUsage.seven_day_percent === "number");
    const isStale = !realUsage || Date.now() - (realUsage.updatedAt || 0) >= 5 * 60_000;
    if (!hasRealPct || isStale) {
      sendBg({
        type: "GEMINI_TRIGGER_USAGE_SYNC",
        force: false,
        accountKey: selectedAccountKey || "default"
      });
    }
  }
}

function setActionFeedback(msg) {
  const el = document.getElementById("actionMsg");
  if (el) el.textContent = msg;
}

async function sendBg(message) {
  try {
    return await chrome.runtime.sendMessage(message);
  } catch (err) {
    return { ok: false, error: String(err) };
  }
}

async function runManualSync() {
  setActionFeedback("Đang đồng bộ về Usage Follow...");
  await sendBg({
    type: "GEMINI_TRIGGER_USAGE_SYNC",
    force: true,
    accountKey: selectedAccountKey || "default"
  });
  const res = await sendBg({ type: "GEMINI_SYNC_HEARTBEAT" });
  await checkHealth();
  await loadState();
  setActionFeedback(
    res && res.ok
      ? "Đã đồng bộ thành công về Usage Follow."
      : "Chưa kết nối được Usage Follow."
  );
}

async function resolveUsageUrlForSelectedAccount() {
  const entry =
    (cachedState.accountUsage && cachedState.accountUsage[selectedAccountKey]) || null;
  if (
    entry &&
    entry.authUserIndex !== undefined &&
    entry.authUserIndex !== null &&
    String(entry.authUserIndex).trim() !== ""
  ) {
    return `https://gemini.google.com/u/${encodeURIComponent(String(entry.authUserIndex).trim())}/usage`;
  }
  try {
    const [activeTab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (activeTab && activeTab.url) {
      const m = activeTab.url.match(/https:\/\/gemini\.google\.com\/u\/(\d+)(?:\/|\?|$)/i);
      if (m) return `https://gemini.google.com/u/${m[1]}/usage`;
    }
  } catch (_) {}
  const email =
    (entry && entry.email) ||
    (selectedAccountKey && selectedAccountKey.includes("@") ? selectedAccountKey : null);
  if (email) {
    return `https://gemini.google.com/usage?authuser=${encodeURIComponent(email)}`;
  }
  return "https://gemini.google.com/usage";
}

document.getElementById("tabOverview").addEventListener("click", () => setActiveTab("overview"));
document.getElementById("tabGemini").addEventListener("click", () => setActiveTab("gemini"));

document.getElementById("accountSelect").addEventListener("change", (e) => {
  selectedAccountKey = e.target.value;
  chrome.storage.local.set({ activeAccountKey: selectedAccountKey });
  renderGeminiStats();
  renderOverview();
});

document.getElementById("showOverlay").addEventListener("change", async (e) => {
  const checked = Boolean(e.target.checked);
  cachedState.showOverlay = checked;
  await chrome.storage.local.set({ showOverlay: checked });
  setActionFeedback(checked ? "Đã bật Widget nổi trên Gemini Web." : "Đã tắt Widget nổi.");
});

document.getElementById("openUsageBtn").addEventListener("click", async () => {
  const url = await resolveUsageUrlForSelectedAccount();
  await chrome.tabs.create({ url });
});

document.getElementById("syncBtn").addEventListener("click", runManualSync);
document.getElementById("quickSyncBtn").addEventListener("click", runManualSync);

document.getElementById("openExtensionsBtn").addEventListener("click", async () => {
  await chrome.tabs.create({ url: "chrome://extensions" });
});

document.getElementById("resetBtn").addEventListener("click", async () => {
  await sendBg({
    type: "GEMINI_RESET_USAGE",
    accountKey: selectedAccountKey || "default"
  });
  await loadState();
  await checkHealth();
  setActionFeedback("Đã đặt lại bộ đếm Gemini.");
});

chrome.storage.onChanged.addListener((changes, areaName) => {
  if (areaName !== "local") return;
  if (
    changes.accountUsage ||
    changes.showOverlay ||
    changes.activeAccountKey ||
    changes.providerActivity ||
    changes.lastGlobalEvent ||
    changes.lastSyncAt ||
    changes.lastHeartbeatAt ||
    changes.lastSyncOk ||
    changes.lastUsageSyncResult ||
    changes.pendingManualReloadVersion
  ) {
    loadState();
  }
});

checkHealth();
loadState();
