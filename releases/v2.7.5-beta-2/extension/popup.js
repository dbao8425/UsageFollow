const HEALTH_URL = "http://127.0.0.1:47821/api/health";

let cachedState = {
  showOverlay: true,
  accountUsage: {},
  activeAccountKey: "default"
};
let selectedAccountKey = null;
let autoSyncTriggeredOnOpen = false;

function renderReloadBanner(pendingVersion) {
  const banner = document.getElementById("reloadBanner");
  const textEl = document.getElementById("reloadBannerText");
  if (!banner || !textEl) return;

  const currentVersion =
    (chrome.runtime.getManifest && chrome.runtime.getManifest().version) || "";
  if (pendingVersion && pendingVersion !== currentVersion) {
    textEl.textContent = `Extension v${pendingVersion} đã sẵn sàng trên máy (hiện tại v${currentVersion}). Bấm để mở trang quản lý và tải lại.`;
    banner.style.display = "block";
  } else {
    banner.style.display = "none";
  }
}

async function checkHealth() {
  const dotEl = document.getElementById("connDot");
  const connEl = document.getElementById("connStatus");
  try {
    const res = await fetch(HEALTH_URL, { cache: "no-store" });
    if (res.ok) {
      dotEl.className = "dot ok";
      connEl.textContent = "Đã kết nối Usage Follow";
      connEl.className = "status-ok";
      const data = await res.json().catch(() => null);
      const remoteExtVer =
        data && typeof data.extension_version === "string"
          ? data.extension_version.trim()
          : "";
      const currentVer =
        (chrome.runtime.getManifest && chrome.runtime.getManifest().version) || "";
      if (remoteExtVer && remoteExtVer !== currentVer) {
        sendBg({ type: "UF_CHECK_HEALTH" });
      }
    } else {
      dotEl.className = "dot err";
      connEl.textContent = `Lỗi HTTP ${res.status}`;
      connEl.className = "status-err";
    }
  } catch {
    dotEl.className = "dot err";
    connEl.textContent = "Chưa mở Usage Follow";
    connEl.className = "status-err";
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

function renderStats() {
  const now = Date.now();
  const entry =
    (cachedState.accountUsage && cachedState.accountUsage[selectedAccountKey]) || null;
  const stats = UFUsageMath.computeWindowStats(entry, now);

  const lvl5h = UFUsageMath.getStatusLevel(stats.five_hour_percent);
  const lvl7d = UFUsageMath.getStatusLevel(stats.seven_day_percent);

  const pct5hEl = document.getElementById("pct5h");
  pct5hEl.textContent = UFUsageMath.formatPercent(stats.five_hour_percent);
  pct5hEl.className = `metric-val text-${lvl5h}`;
  document.getElementById("cnt5h").textContent = `(${stats.prompt_count_5h} lượt)`;

  const bar5hEl = document.getElementById("bar5h");
  bar5hEl.style.width = `${typeof stats.five_hour_percent === "number" ? Math.min(100, stats.five_hour_percent) : 0}%`;
  bar5hEl.className = `bar-fill lvl-${lvl5h}`;
  document.getElementById("reset5h").textContent =
    stats.five_hour_reset_text || "Mở gemini.google.com/usage để lấy % thực";

  const pct7dEl = document.getElementById("pct7d");
  pct7dEl.textContent = UFUsageMath.formatPercent(stats.seven_day_percent);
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

  renderReloadBanner(data.pendingManualReloadVersion || null);

  cachedState = {
    showOverlay: data.showOverlay !== false,
    accountUsage: data.accountUsage || {},
    activeAccountKey: data.activeAccountKey || "default"
  };

  document.getElementById("showOverlay").checked = cachedState.showOverlay;

  populateAccountSelect(cachedState.accountUsage, cachedState.activeAccountKey);
  renderStats();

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

  const lastEl = document.getElementById("lastSync");
  const usageRes = data.lastUsageSyncResult;
  const methodNote = usageRes
    ? ` · /usage: ${usageRes.ok ? "OK (" + (usageRes.method || "?") + ")" : "chưa lấy được (" + (usageRes.reason || "?") + ")"} lúc ${new Date(usageRes.at).toLocaleTimeString()}`
    : "";
  if (data.lastSyncAt) {
    if (data.lastSyncOk === false) {
      lastEl.textContent = `Lỗi đồng bộ (${data.lastHeartbeatAt || data.lastSyncAt}): ${data.lastError || "Không xác định"}`;
    } else {
      lastEl.textContent = `Prompt gần nhất (${data.lastSyncAt}): ${data.lastAccount || "Gemini"} · ${data.lastModel || "Gemini"} (${data.lastEffort || "Auto"})`;
    }
  } else if (data.lastHeartbeatAt) {
    lastEl.textContent =
      data.lastSyncOk === false
        ? `Heartbeat lỗi (${data.lastHeartbeatAt}): ${data.lastError || "Không xác định"}`
        : `Đã đồng bộ lúc ${data.lastHeartbeatAt}`;
  }
  if (methodNote) lastEl.textContent += methodNote;
}

function setActionFeedback(msg) {
  document.getElementById("actionMsg").textContent = msg;
}

async function sendBg(message) {
  try {
    return await chrome.runtime.sendMessage(message);
  } catch (err) {
    return { ok: false, error: String(err) };
  }
}

document.getElementById("accountSelect").addEventListener("change", (e) => {
  selectedAccountKey = e.target.value;
  chrome.storage.local.set({ activeAccountKey: selectedAccountKey });
  renderStats();
});

document.getElementById("showOverlay").addEventListener("change", async (e) => {
  const checked = Boolean(e.target.checked);
  cachedState.showOverlay = checked;
  await chrome.storage.local.set({ showOverlay: checked });
  setActionFeedback(checked ? "Đã bật Widget nổi trên Gemini Web." : "Đã tắt Widget nổi.");
});

async function resolveUsageUrlForSelectedAccount() {
  const entry =
    (cachedState.accountUsage && cachedState.accountUsage[selectedAccountKey]) || null;
  if (entry && entry.authUserIndex !== undefined && entry.authUserIndex !== null && String(entry.authUserIndex).trim() !== "") {
    return `https://gemini.google.com/u/${encodeURIComponent(String(entry.authUserIndex).trim())}/usage`;
  }
  try {
    const [activeTab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (activeTab && activeTab.url) {
      const m = activeTab.url.match(/https:\/\/gemini\.google\.com\/u\/(\d+)(?:\/|\?|$)/i);
      if (m) return `https://gemini.google.com/u/${m[1]}/usage`;
    }
  } catch (_) {}
  const email = (entry && entry.email) || (selectedAccountKey && selectedAccountKey.includes("@") ? selectedAccountKey : null);
  if (email) {
    return `https://gemini.google.com/usage?authuser=${encodeURIComponent(email)}`;
  }
  return "https://gemini.google.com/usage";
}

document.getElementById("openUsageBtn").addEventListener("click", async () => {
  const url = await resolveUsageUrlForSelectedAccount();
  chrome.tabs.create({ url });
});

document.getElementById("syncBtn").addEventListener("click", async () => {
  setActionFeedback("Đang đồng bộ...");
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
});

document.getElementById("openExtensionsBtn").addEventListener("click", () => {
  chrome.tabs.create({ url: "chrome://extensions" });
});

document.getElementById("resetBtn").addEventListener("click", async () => {
  await sendBg({
    type: "GEMINI_RESET_USAGE",
    accountKey: selectedAccountKey || "default"
  });
  await loadState();
  await checkHealth();
  setActionFeedback("Đã đặt lại bộ đếm.");
});

chrome.storage.onChanged.addListener((changes, areaName) => {
  if (areaName !== "local") return;
  if (
    changes.accountUsage ||
    changes.showOverlay ||
    changes.activeAccountKey ||
    changes.lastSyncAt ||
    changes.lastHeartbeatAt ||
    changes.lastSyncOk ||
    changes.pendingManualReloadVersion
  ) {
    loadState();
  }
});

checkHealth();
loadState();
