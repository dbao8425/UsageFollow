// Popup chỉ báo extension có đang bắt và gửi được dữ liệu về app hay không.
// Xem quota là việc của ứng dụng Usage Follow.
const HEALTH_URL = "http://127.0.0.1:47821/api/health";
const USAGE_STALE_MS = 5 * 60_000;

const PROVIDERS = [
  { id: "Gemini", icon: "gemini" },
  { id: "Claude", icon: "claude" },
  { id: "ChatGPT", icon: "chatgpt", mono: true },
  { id: "AI Studio", icon: "aistudio" },
  { id: "Perplexity", icon: "perplexity" },
  { id: "Grok", icon: "grok", mono: true },
  { id: "Poe", icon: "poe" },
  { id: "DeepSeek", icon: "deepseek" },
  { id: "Qwen", icon: "qwen" }
];

const LOCAL_VERSION = chrome.runtime.getManifest().version;
const $ = (id) => document.getElementById(id);

let health = "checking"; // "checking" | "ok" | "offline" | "error"
let healthError = "";
let pendingVersion = null;
let activeAccountKey = "default";
let syncing = false;
let autoSyncTriggeredOnOpen = false;

async function sendBg(message) {
  try {
    return await chrome.runtime.sendMessage(message);
  } catch (err) {
    return { ok: false, error: String(err) };
  }
}

function needsReload() {
  return health === "ok" && Boolean(pendingVersion) && pendingVersion !== LOCAL_VERSION;
}

function describeStatus() {
  if (health === "checking") {
    return ["checking", "Đang kiểm tra", "Đang tìm ứng dụng Usage Follow", "Đồng bộ ngay"];
  }
  if (health === "offline") {
    return ["err", "Không gửi được dữ liệu", "Hãy mở ứng dụng Usage Follow rồi thử lại", "Thử lại"];
  }
  if (health === "error") {
    return ["err", "Không gửi được dữ liệu", `Ứng dụng Usage Follow báo lỗi ${healthError}`, "Thử lại"];
  }
  if (needsReload()) {
    return [
      "warn",
      "Cần tải lại extension",
      `Đã có bản ${pendingVersion}, đang chạy bản ${LOCAL_VERSION}`,
      "Mở trang tiện ích"
    ];
  }
  return ["ok", "Đang đồng bộ", "Đã kết nối với ứng dụng Usage Follow", "Đồng bộ ngay"];
}

function renderStatus() {
  const [state, title, text, action] = describeStatus();
  $("status").dataset.state = state;
  $("statusTitle").textContent = title;
  $("statusText").textContent = text;
  $("actionBtn").textContent = syncing ? "Đang gửi…" : action;
  $("actionBtn").disabled = syncing;
}

function formatWhen(ts) {
  const date = new Date(ts);
  const now = new Date();
  if (date.toDateString() === now.toDateString()) {
    return date.toLocaleTimeString("vi-VN", { hour: "2-digit", minute: "2-digit", hour12: false });
  }
  const yesterday = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1);
  if (date.toDateString() === yesterday.toDateString()) return "Hôm qua";
  return `${date.getDate()}/${date.getMonth() + 1}`;
}

function renderSources(activity) {
  const seen = [];
  const unseen = [];
  for (const provider of PROVIDERS) {
    const entry = activity[provider.id];
    if (entry && typeof entry.lastSyncAt === "number") seen.push({ provider, entry });
    else unseen.push(provider.id);
  }
  seen.sort((a, b) => b.entry.lastSyncAt - a.entry.lastSyncAt);

  $("sourceList").replaceChildren(
    ...seen.map(({ provider, entry }) => {
      const icon = document.createElement("img");
      icon.src = `icons/providers/${provider.icon}.png`;
      icon.alt = "";
      if (provider.mono) icon.className = "icon-mono";

      const name = document.createElement("span");
      name.textContent = provider.id;

      const time = document.createElement("time");
      const when = formatWhen(entry.lastSyncAt);
      time.dateTime = new Date(entry.lastSyncAt).toISOString();
      time.title = new Date(entry.lastSyncAt).toLocaleString("vi-VN");
      if (entry.lastOk === false) {
        time.className = "failed";
        time.textContent = when.includes(":") ? `Lỗi lúc ${when}` : `Lỗi ${when.toLowerCase()}`;
      } else {
        time.textContent = when;
      }

      const row = document.createElement("li");
      row.append(icon, name, time);
      return row;
    })
  );

  $("unseen").hidden = unseen.length === 0;
  $("unseen").textContent =
    seen.length === 0
      ? "Chưa có dữ liệu. Hãy mở và dùng một trang AI, extension sẽ tự gửi."
      : `Chưa có dữ liệu: ${unseen.join(", ")}`;
}

async function checkHealth() {
  try {
    const res = await fetch(HEALTH_URL, { cache: "no-store" });
    if (res.ok) {
      health = "ok";
      const data = await res.json().catch(() => null);
      const remote =
        data && typeof data.extension_version === "string" ? data.extension_version.trim() : "";
      // Background so phiên bản và tự tải lại extension khi cần.
      if (remote && remote !== LOCAL_VERSION) sendBg({ type: "UF_CHECK_HEALTH" });
    } else {
      health = "error";
      healthError = `HTTP ${res.status}`;
    }
  } catch {
    health = "offline";
  }
  renderStatus();
}

async function loadState() {
  const data = await chrome.storage.local.get([
    "showOverlay",
    "accountUsage",
    "activeAccountKey",
    "providerActivity",
    "pendingManualReloadVersion"
  ]);
  pendingVersion = data.pendingManualReloadVersion || null;
  activeAccountKey = data.activeAccountKey || "default";
  $("showOverlay").checked = data.showOverlay !== false;
  renderStatus();
  renderSources(data.providerActivity || {});

  if (!autoSyncTriggeredOnOpen) {
    autoSyncTriggeredOnOpen = true;
    const real = ((data.accountUsage || {})[activeAccountKey] || {}).realUsage;
    const hasPercent =
      real &&
      (typeof real.five_hour_percent === "number" || typeof real.seven_day_percent === "number");
    if (!hasPercent || Date.now() - (real.updatedAt || 0) >= USAGE_STALE_MS) {
      sendBg({ type: "GEMINI_TRIGGER_USAGE_SYNC", force: false, accountKey: activeAccountKey });
    }
  }
}

async function runManualSync() {
  syncing = true;
  renderStatus();
  try {
    await sendBg({ type: "GEMINI_TRIGGER_USAGE_SYNC", force: true, accountKey: activeAccountKey });
    await sendBg({ type: "GEMINI_SYNC_HEARTBEAT" });
    await checkHealth();
    await loadState();
  } finally {
    syncing = false;
    renderStatus();
  }
}

$("actionBtn").addEventListener("click", () => {
  if (needsReload()) chrome.tabs.create({ url: "chrome://extensions" });
  else runManualSync();
});

$("showOverlay").addEventListener("change", (e) => {
  chrome.storage.local.set({ showOverlay: e.target.checked });
});

chrome.storage.onChanged.addListener((changes, areaName) => {
  if (areaName !== "local") return;
  if (
    changes.providerActivity ||
    changes.showOverlay ||
    changes.activeAccountKey ||
    changes.pendingManualReloadVersion
  ) {
    loadState();
  }
});

$("versionText").textContent = `Phiên bản ${LOCAL_VERSION}`;
checkHealth();
loadState();
