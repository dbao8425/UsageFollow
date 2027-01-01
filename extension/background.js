importScripts("usage_math.js");

const INGEST_URL = "http://127.0.0.1:47821/api/ingest";
const CONVERSATION_URL = "http://127.0.0.1:47821/api/conversation";
const HEALTH_URL = "http://127.0.0.1:47821/api/health";
const HEARTBEAT_ALARM = "uf_gemini_sync_heartbeat";
const REAL_USAGE_SYNC_INTERVAL_MS = 15 * 60_000;
const AUTO_RELOAD_COOLDOWN_MS = 5 * 60_000;

let opQueue = Promise.resolve();
let offscreenWaiter = null;
let bgUsageLastAttemptAt = 0;
let bgUsageInFlight = false;
let healthCheckInFlight = false;

function normalizeVersionCore(ver) {
  if (!ver || typeof ver !== "string") return "";
  return ver.trim().replace(/^v/i, "").split("-")[0].trim();
}

function compareVersions(a, b) {
  const coreA = normalizeVersionCore(a);
  const coreB = normalizeVersionCore(b);
  if (!coreA || !coreB) return 0;
  const partsA = coreA.split(".").map((n) => parseInt(n, 10));
  const partsB = coreB.split(".").map((n) => parseInt(n, 10));
  if (partsA.some(Number.isNaN) || partsB.some(Number.isNaN)) {
    return coreA === coreB ? 0 : coreA > coreB ? 1 : -1;
  }
  const len = Math.max(partsA.length, partsB.length);
  for (let i = 0; i < len; i++) {
    const x = partsA[i] || 0;
    const y = partsB[i] || 0;
    if (x > y) return 1;
    if (x < y) return -1;
  }
  return 0;
}

async function checkAppHealthAndAutoReload() {
  if (healthCheckInFlight) return { ok: true, skipped: "in_flight" };
  healthCheckInFlight = true;
  try {
    const res = await fetch(HEALTH_URL, { cache: "no-store" });
    if (!res.ok) return { ok: false, status: res.status };
    const data = await res.json().catch(() => null);
    const remoteExtVersion =
      data && typeof data.extension_version === "string"
        ? data.extension_version.trim()
        : "";
    if (!remoteExtVersion) {
      return { ok: true, reloaded: false };
    }

    const manifest = chrome.runtime.getManifest ? chrome.runtime.getManifest() : {};
    const localVersion = (manifest && manifest.version) || "";
    const cmp = compareVersions(remoteExtVersion, localVersion);

    if (cmp <= 0) {
      const st = await chrome.storage.local.get(["pendingManualReloadVersion"]);
      if (st.pendingManualReloadVersion) {
        await chrome.storage.local.set({ pendingManualReloadVersion: null });
      }
      return { ok: true, reloaded: false, localVersion, remoteExtVersion };
    }

    // Remote extension_version is strictly newer than current manifest version.
    const now = Date.now();
    const st = await chrome.storage.local.get([
      "lastAutoReloadForVersion",
      "lastAutoReloadAt"
    ]);
    const alreadyTriedForVersion = st.lastAutoReloadForVersion === remoteExtVersion;
    const withinCooldown =
      typeof st.lastAutoReloadAt === "number" &&
      now - st.lastAutoReloadAt < AUTO_RELOAD_COOLDOWN_MS;

    if (alreadyTriedForVersion || withinCooldown) {
      // Reload already ran for this version (or within 5-min cooldown) and version
      // did not change (e.g. non-fixed folder or permission prompt required).
      await chrome.storage.local.set({
        pendingManualReloadVersion: remoteExtVersion
      });
      return {
        ok: true,
        reloaded: false,
        pendingManualReload: true,
        localVersion,
        remoteExtVersion
      };
    }

    // Persist guard BEFORE calling chrome.runtime.reload() so we reload at most once per version.
    await chrome.storage.local.set({
      lastAutoReloadForVersion: remoteExtVersion,
      lastAutoReloadAt: now,
      pendingManualReloadVersion: null
    });

    try {
      chrome.runtime.reload();
    } catch (_) {
      await chrome.storage.local.set({
        pendingManualReloadVersion: remoteExtVersion
      });
      return { ok: false, pendingManualReload: true };
    }
    return { ok: true, reloaded: true, remoteExtVersion };
  } catch (err) {
    return { ok: false, error: String(err) };
  } finally {
    healthCheckInFlight = false;
  }
}

function extractAuthUserIndexFromUrl(url) {
  if (!url || typeof url !== "string") return null;
  const m = url.match(/https:\/\/gemini\.google\.com\/u\/(\d+)(?:\/|\?|$)/i);
  return m ? m[1] : null;
}

function buildGeminiUsageUrl({ authUserIndex = null, email = null, bg = false } = {}) {
  let base = "https://gemini.google.com/usage";
  const params = new URLSearchParams();
  if (authUserIndex !== null && authUserIndex !== undefined && String(authUserIndex).trim() !== "") {
    base = `https://gemini.google.com/u/${encodeURIComponent(String(authUserIndex).trim())}/usage`;
  } else if (email && typeof email === "string" && email.includes("@")) {
    params.set("authuser", email.trim());
  }
  if (bg) {
    params.set("uf_bg", "1");
  }
  const qs = params.toString();
  return qs ? `${base}?${qs}` : base;
}

async function resolveGeminiUsageTarget(hint = {}) {
  let authUserIndex = hint.authUserIndex ?? null;
  let email = hint.email ?? null;

  const data = await chrome.storage.local.get(["accountUsage", "activeAccountKey"]);
  const accountUsage = data.accountUsage || {};
  const targetKey = hint.accountKey || data.activeAccountKey || "default";
  const entry = accountUsage[targetKey] || null;

  if (entry) {
    if (!email && entry.email) email = entry.email;
    if (authUserIndex === null && entry.authUserIndex !== undefined && entry.authUserIndex !== null) {
      authUserIndex = entry.authUserIndex;
    }
  }

  // If no explicit accountKey was requested, check the active Gemini tab's /u/N/ path
  if (authUserIndex === null) {
    try {
      const tabs = await chrome.tabs.query({ url: "https://gemini.google.com/*" });
      const activeTab = tabs.find((t) => t.active && t.url && !/\/usage(?:\/|\?|$)/.test(t.url))
        || tabs.find((t) => t.url && !/\/usage(?:\/|\?|$)/.test(t.url));
      if (activeTab && activeTab.url) {
        const idx = extractAuthUserIndexFromUrl(activeTab.url);
        if (idx !== null) authUserIndex = idx;
      }
    } catch (_) {}
  }

  return { authUserIndex, email };
}

async function tryHiddenIframeInGeminiTab(target = {}) {
  try {
    const tabs = await chrome.tabs.query({ url: "https://gemini.google.com/*" });
    const candidates = tabs.filter(
      (t) => typeof t.id === "number" && t.url && !/\/(?:u\/\d+\/)?usage(?:\/|\?|$)/.test(t.url)
    );
    if (candidates.length === 0) {
      return { ok: false, reason: "no_gemini_tab" };
    }
    const desiredIdx =
      target.authUserIndex !== null && target.authUserIndex !== undefined
        ? String(target.authUserIndex).trim()
        : null;
    candidates.sort((a, b) => {
      const aMatch = desiredIdx && extractAuthUserIndexFromUrl(a.url) === desiredIdx ? 1 : 0;
      const bMatch = desiredIdx && extractAuthUserIndexFromUrl(b.url) === desiredIdx ? 1 : 0;
      if (aMatch !== bMatch) return bMatch - aMatch;
      return (b.active ? 1 : 0) - (a.active ? 1 : 0);
    });
    for (const tab of candidates) {
      try {
        const res = await chrome.tabs.sendMessage(tab.id, {
          type: "UF_SYNC_USAGE_IFRAME",
          authUserIndex: target.authUserIndex ?? null
        });
        if (res && res.ok) {
          return { ok: true, method: "hidden_iframe", tabId: tab.id };
        }
      } catch (_) {}
    }
  } catch (_) {}
  return { ok: false, reason: "iframe_unavailable" };
}

const OFFSCREEN_URL = "offscreen.html";

async function hasOffscreenDocument() {
  try {
    const ctx = await chrome.runtime.getContexts({
      contextTypes: ["OFFSCREEN_DOCUMENT"],
      documentUrls: [chrome.runtime.getURL(OFFSCREEN_URL)]
    });
    return ctx.length > 0;
  } catch (_) {
    return false;
  }
}

async function closeOffscreenDocument() {
  try {
    if (await hasOffscreenDocument()) await chrome.offscreen.closeDocument();
  } catch (_) {}
}

// Invisible fallback when no Gemini tab is open: load /usage in an offscreen document
// (never a tab or window). The content script inside that frame scrapes and reports
// via GEMINI_REAL_USAGE, which resolves `offscreenWaiter`.
async function tryOffscreenUsage(target = {}) {
  if (!chrome.offscreen) return { ok: false, reason: "offscreen_unsupported" };
  await closeOffscreenDocument();
  const usageUrl = buildGeminiUsageUrl({
    authUserIndex: target.authUserIndex,
    email: target.email,
    bg: true
  });
  const done = new Promise((resolve) => {
    const timer = setTimeout(() => {
      offscreenWaiter = null;
      resolve({ ok: false, reason: "offscreen_timeout" });
    }, 20_000);
    offscreenWaiter = (res) => {
      clearTimeout(timer);
      offscreenWaiter = null;
      resolve(res);
    };
  });
  try {
    await chrome.offscreen.createDocument({
      url: `${OFFSCREEN_URL}?src=${encodeURIComponent(usageUrl)}`,
      reasons: ["IFRAME_SCRIPTING"],
      justification: "Read Gemini usage page silently (no visible tab)."
    });
    return await done;
  } catch (err) {
    offscreenWaiter = null;
    return { ok: false, reason: String(err) };
  } finally {
    await closeOffscreenDocument();
  }
}

async function recordSyncResult(res) {
  try {
    await chrome.storage.local.set({
      lastUsageSyncResult: {
        at: Date.now(),
        ok: Boolean(res && res.ok && !res.skipped),
        method: (res && res.method) || null,
        reason: (res && (res.reason || res.skipped || res.error)) || null
      }
    });
  } catch (_) {}
}

async function triggerGeminiUsageSync(force = false, hint = {}) {
  const now = Date.now();
  if (bgUsageInFlight) return { ok: true, skipped: "in_flight" };
  if (!force && now - bgUsageLastAttemptAt < 15_000) {
    return { ok: true, skipped: "cooldown" };
  }
  bgUsageInFlight = true;
  bgUsageLastAttemptAt = now;
  try {
    await chrome.storage.local.set({ lastRealUsageAttemptAt: now });
    const target = await resolveGeminiUsageTarget(hint);
    // 1) hidden iframe inside an already-open Gemini tab
    let res = await tryHiddenIframeInGeminiTab(target);
    // 2) invisible offscreen document only on explicit/prompt-triggered sync (avoid spawning Angular renderer when idle)
    if (!res.ok && force) res = await tryOffscreenUsage(target);
    await recordSyncResult(res);
    return res;
  } finally {
    bgUsageInFlight = false;
  }
}

function enqueue(task) {
  const next = opQueue.then(task, task);
  opQueue = next.catch(() => {});
  return next;
}

async function ensureDefaults() {
  const data = await chrome.storage.local.get(["showOverlay", "accountUsage"]);
  const patch = {};
  if (typeof data.showOverlay !== "boolean") patch.showOverlay = true;
  if (!data.accountUsage || typeof data.accountUsage !== "object") {
    patch.accountUsage = {};
  }
  if (Object.keys(patch).length > 0) {
    await chrome.storage.local.set(patch);
  }
}

function ensureAlarm() {
  try {
    chrome.alarms.create(HEARTBEAT_ALARM, { periodInMinutes: 5 });
  } catch (_) {}
}

chrome.runtime.onInstalled.addListener(() => {
  ensureDefaults();
  ensureAlarm();
  checkAppHealthAndAutoReload();
});

chrome.runtime.onStartup.addListener(() => {
  ensureDefaults();
  ensureAlarm();
  checkAppHealthAndAutoReload();
});

ensureAlarm();
checkAppHealthAndAutoReload();

function sanitizeConversationTitle(title) {
  if (!title || typeof title !== "string") return null;
  const cleaned = title.replace(/\s+/g, " ").trim();
  if (!cleaned) return null;
  if (/^(?:google\s+)?gemini$|^cách sử dụng$|^mức sử dụng$|^hạn mức$|^usage(?:\s+limit)?$|^google one$/i.test(cleaned)) {
    return null;
  }
  return cleaned;
}

function buildIngestPayload(meta, stats, overrides = {}) {
  const email =
    meta && typeof meta.account_email === "string" && meta.account_email.trim()
      ? meta.account_email.trim()
      : null;
  const label =
    meta && typeof meta.account_label === "string" && meta.account_label.trim()
      ? meta.account_label.trim()
      : email
        ? `Google One (${email})`
        : "Gemini Web (Google One)";
  const convId =
    overrides.conversation_id !== undefined
      ? overrides.conversation_id
      : (meta && meta.conversation_id) || null;
  const rawTitle =
    overrides.conversation_title !== undefined
      ? overrides.conversation_title
      : (meta && meta.conversation_title) || null;

  return {
    provider: "Gemini",
    account_email: email,
    account_label: label,
    model: (meta && meta.model) || "Gemini Web",
    effort: (meta && meta.effort) || "Auto",
    scope: overrides.scope || (meta && meta.scope) || "Google One / Web",
    conversation_id: convId,
    conversation_title: sanitizeConversationTitle(rawTitle),
    prompt_content:
      overrides.prompt_content !== undefined
        ? overrides.prompt_content
        : (meta && meta.prompt_content) || null,
    surface: (meta && meta.surface) || "Web (Gemini)",
    limit_hit:
      overrides.limit_hit !== undefined
        ? overrides.limit_hit
        : Boolean((meta && meta.limit_hit) || stats.is_limit_active),
    limit_message:
      overrides.limit_message !== undefined
        ? overrides.limit_message
        : (meta && meta.limit_message) || stats.limit_message || null,
    five_hour_percent: stats.five_hour_percent,
    five_hour_reset_text: stats.five_hour_reset_text || null,
    seven_day_percent: stats.seven_day_percent,
    seven_day_reset_text: stats.seven_day_reset_text || null,
    prompt_count_5h: stats.prompt_count_5h,
    prompt_count_7d: stats.prompt_count_7d
  };
}

const DAY_MS = 24 * 60 * 60 * 1000;

async function recordProviderActivity(payload, ok, isPrompt = false, errMsg = null) {
  if (!payload || typeof payload !== "object") return;
  const provider =
    typeof payload.provider === "string" && payload.provider.trim()
      ? payload.provider.trim()
      : null;
  if (!provider) return;

  const now = Date.now();
  const timeStr = new Date(now).toLocaleTimeString();
  const st = await chrome.storage.local.get(["providerActivity"]);
  const activity =
    st.providerActivity && typeof st.providerActivity === "object"
      ? { ...st.providerActivity }
      : {};
  const prev =
    activity[provider] && typeof activity[provider] === "object"
      ? activity[provider]
      : {};

  const prevTs = Array.isArray(prev.prompt_timestamps)
    ? prev.prompt_timestamps.filter(
        (t) => typeof t === "number" && Number.isFinite(t) && t > now - DAY_MS
      )
    : [];
  if (isPrompt && payload.prompt_content) {
    prevTs.push(now);
  }

  const p5 =
    typeof payload.five_hour_percent === "number" && Number.isFinite(payload.five_hour_percent)
      ? Math.min(100, Math.max(0, payload.five_hour_percent))
      : typeof prev.five_hour_percent === "number"
        ? prev.five_hour_percent
        : null;
  const p7 =
    typeof payload.seven_day_percent === "number" && Number.isFinite(payload.seven_day_percent)
      ? Math.min(100, Math.max(0, payload.seven_day_percent))
      : typeof prev.seven_day_percent === "number"
        ? prev.seven_day_percent
        : null;

  const rpdUsed =
    provider === "AI Studio" && typeof payload.prompt_count_5h === "number" && Number.isFinite(payload.prompt_count_5h)
      ? payload.prompt_count_5h
      : typeof prev.rpd_used === "number"
        ? prev.rpd_used
        : null;
  const rpdLimit =
    provider === "AI Studio" && typeof payload.prompt_count_7d === "number" && Number.isFinite(payload.prompt_count_7d) && payload.prompt_count_7d > 0
      ? payload.prompt_count_7d
      : typeof prev.rpd_limit === "number"
        ? prev.rpd_limit
        : null;

  activity[provider] = {
    provider,
    model: payload.model || prev.model || null,
    account_email: payload.account_email || prev.account_email || null,
    five_hour_percent: p5,
    seven_day_percent: p7,
    rpd_used: rpdUsed,
    rpd_limit: rpdLimit,
    limit_hit:
      typeof payload.limit_hit === "boolean"
        ? payload.limit_hit
        : Boolean(prev.limit_hit && (p5 === null || p5 >= 100)),
    limit_message:
      payload.limit_message !== undefined
        ? payload.limit_message
        : prev.limit_message || null,
    prompt_timestamps: prevTs,
    lastSyncAt: now,
    lastOk: Boolean(ok),
    lastTitle: payload.conversation_title || prev.lastTitle || null
  };

  const patch = { providerActivity: activity };
  if (isPrompt || provider !== "Gemini") {
    patch.lastGlobalEvent = {
      provider,
      model: payload.model || provider,
      effort: payload.effort || null,
      account: payload.account_email || payload.account_label || null,
      timeStr,
      at: now,
      ok: Boolean(ok),
      error: ok ? null : errMsg || null,
      hasPrompt: Boolean(isPrompt && payload.prompt_content)
    };
  }
  await chrome.storage.local.set(patch);
}

async function postIngest(payload, isPromptEvent) {
  const nowStr = new Date().toLocaleTimeString();
  const nowMs = Date.now();
  try {
    const res = await fetch(INGEST_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload)
    });
    const ok = res.ok;
    const errMsg = ok ? null : `HTTP ${res.status}`;
    const statusPatch = {
      lastSyncOk: ok,
      lastIngestAt: nowMs,
      lastHeartbeatAt: nowStr,
      lastError: errMsg
    };
    if (isPromptEvent) {
      statusPatch.lastSyncAt = nowStr;
      statusPatch.lastAccount =
        payload.account_email || payload.account_label || payload.provider || "Gemini Web";
      statusPatch.lastModel = payload.model || payload.provider || "Gemini";
      statusPatch.lastEffort = payload.effort || "Auto";
      statusPatch.lastTitle = payload.conversation_title || "";
    }
    await chrome.storage.local.set(statusPatch);
    await recordProviderActivity(payload, ok, isPromptEvent, errMsg);
    return { ok };
  } catch (err) {
    const errMsg = "Không kết nối được Usage Follow (127.0.0.1:47821)";
    await chrome.storage.local.set({
      lastSyncOk: false,
      lastIngestAt: nowMs,
      lastHeartbeatAt: nowStr,
      lastError: errMsg
    });
    await recordProviderActivity(payload, false, isPromptEvent, errMsg);
    return { ok: false, error: String(err) };
  }
}

// Apps older than 2.8.3 answer 404, which counts as handled.
async function postConversation(payload) {
  try {
    const res = await fetch(CONVERSATION_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload)
    });
    return { ok: res.ok || res.status === 404 };
  } catch (_) {
    return { ok: false };
  }
}

async function handleRealUsageEvent(rawPayload) {
  const now = Date.now();
  const storage = await chrome.storage.local.get([
    "accountUsage",
    "activeAccountKey",
    "lastAccountMeta"
  ]);
  const accountUsage =
    storage.accountUsage && typeof storage.accountUsage === "object"
      ? { ...storage.accountUsage }
      : {};

  const storedMeta = storage.lastAccountMeta || {};
  const email =
    (rawPayload.account_email && String(rawPayload.account_email).trim()) ||
    (storedMeta.account_email && String(storedMeta.account_email).trim()) ||
    null;

  const accountKey = email
    ? UFUsageMath.normalizeAccountKey(email)
    : storage.activeAccountKey || "default";

  const entry = UFUsageMath.pruneAccountEntry(accountUsage[accountKey], now);
  if (email) entry.email = email;

  // The page lists every limit of the plan: one that is missing no longer exists.
  const complete = rawPayload.limits_complete === true;
  const p5 =
    typeof rawPayload.five_hour_percent === "number" && Number.isFinite(rawPayload.five_hour_percent)
      ? Math.min(100, Math.max(0, rawPayload.five_hour_percent))
      : !complete && entry.realUsage && typeof entry.realUsage.five_hour_percent === "number"
        ? entry.realUsage.five_hour_percent
        : null;

  const p7 =
    typeof rawPayload.seven_day_percent === "number" && Number.isFinite(rawPayload.seven_day_percent)
      ? Math.min(100, Math.max(0, rawPayload.seven_day_percent))
      : !complete && entry.realUsage && typeof entry.realUsage.seven_day_percent === "number"
        ? entry.realUsage.seven_day_percent
        : null;

  entry.realUsage = {
    five_hour_percent: p5,
    five_hour_reset_text:
      (rawPayload.five_hour_reset_text && String(rawPayload.five_hour_reset_text).trim()) ||
      (entry.realUsage && entry.realUsage.five_hour_reset_text) ||
      "",
    seven_day_percent: p7,
    seven_day_reset_text:
      (rawPayload.seven_day_reset_text && String(rawPayload.seven_day_reset_text).trim()) ||
      (entry.realUsage && entry.realUsage.seven_day_reset_text) ||
      "",
    updatedAt: now
  };

  if (p5 !== null && p5 < 100) {
    entry.limitHitUntil5h = null;
    entry.limitHitMessage = null;
  }

  const resolvedPlan = rawPayload.plan_name || entry.planName || storedMeta.plan_name || null;
  if (resolvedPlan) entry.planName = resolvedPlan;

  accountUsage[accountKey] = entry;
  const stats = UFUsageMath.computeWindowStats(entry, now);

  const resolvedEmail = entry.email || email || null;
  const meta = {
    ...storedMeta,
    account_email: resolvedEmail,
    account_label: resolvedEmail ? `Google One (${resolvedEmail})` : "Gemini Web (Google One)",
    surface: rawPayload.surface || storedMeta.surface || "Web (Gemini)",
    plan_name: resolvedPlan || storedMeta.plan_name || null
  };

  await chrome.storage.local.set({
    accountUsage,
    activeAccountKey: accountKey,
    lastAccountMeta: meta,
    lastRealUsageSyncAt: now
  });

  const ingestPayload = buildIngestPayload(meta, stats, {
    scope: "Sync",
    conversation_id: null,
    conversation_title: null,
    prompt_content: null
  });
  // Stats fall back to turn counts; here only what the page showed may count as a limit.
  if (!stats.is_limit_active) ingestPayload.five_hour_percent = p5;
  ingestPayload.seven_day_percent = p7;
  ingestPayload.limits_complete = complete;
  ingestPayload.plan_name = resolvedPlan;
  const res = await postIngest(ingestPayload, false);
  return { ...res, stats, accountKey };
}

async function handlePromptEvent(rawPayload) {
  const now = Date.now();
  const storage = await chrome.storage.local.get(["accountUsage", "lastAccountMeta"]);
  const accountUsage =
    storage.accountUsage && typeof storage.accountUsage === "object"
      ? { ...storage.accountUsage }
      : {};

  const email =
    rawPayload.account_email && String(rawPayload.account_email).trim()
      ? String(rawPayload.account_email).trim()
      : null;
  const accountKey = UFUsageMath.normalizeAccountKey(email);
  const entry = UFUsageMath.pruneAccountEntry(accountUsage[accountKey], now);

  if (email) entry.email = email;
  if (rawPayload.account_label) entry.label = rawPayload.account_label;

  if (!rawPayload.is_limit_followup) {
    entry.timestamps.push(now);
  }

  if (rawPayload.limit_hit) {
    const cutoff5h = now - UFUsageMath.FIVE_HOURS_MS;
    const ts5h = entry.timestamps.filter((ts) => ts > cutoff5h);
    entry.limitHitUntil5h =
      ts5h.length > 0 ? ts5h[0] + UFUsageMath.FIVE_HOURS_MS : now + UFUsageMath.FIVE_HOURS_MS;
    entry.limitHitMessage =
      rawPayload.limit_message || entry.limitHitMessage || "Đã chạm giới hạn Google One.";
  }

  accountUsage[accountKey] = entry;
  const stats = UFUsageMath.computeWindowStats(entry, now);

  const meta = {
    ...(storage.lastAccountMeta || {}),
    account_email: email || entry.email || null,
    account_label: rawPayload.account_label || entry.label || "Gemini Web (Google One)",
    model: rawPayload.model || "Gemini Web",
    effort: rawPayload.effort || "Auto",
    scope: rawPayload.scope || "Google One / Web",
    conversation_id: rawPayload.conversation_id || null,
    conversation_title: sanitizeConversationTitle(rawPayload.conversation_title),
    prompt_content: rawPayload.prompt_content || null,
    surface: rawPayload.surface || "Web (Gemini)",
    limit_hit: Boolean(rawPayload.limit_hit || stats.is_limit_active),
    limit_message: rawPayload.limit_message || stats.limit_message || null
  };

  await chrome.storage.local.set({
    accountUsage,
    activeAccountKey: accountKey,
    lastAccountMeta: meta
  });

  const ingestPayload = buildIngestPayload(meta, stats);
  ingestPayload.project_name = rawPayload.project_name || null;
  ingestPayload.plan_name = rawPayload.plan_name || entry.planName || null;
  const res = await postIngest(ingestPayload, true);
  return { ...res, stats, accountKey };
}

async function handleSyncHeartbeat(rawPayload, forceMetaFromStorageOnly = false) {
  const now = Date.now();
  const storage = await chrome.storage.local.get([
    "accountUsage",
    "activeAccountKey",
    "lastAccountMeta"
  ]);
  const accountUsage =
    storage.accountUsage && typeof storage.accountUsage === "object"
      ? { ...storage.accountUsage }
      : {};

  const incoming = !forceMetaFromStorageOnly && rawPayload ? rawPayload : {};
  const storedMeta = storage.lastAccountMeta || {};

  let email = null;
  let accountKey = "default";

  if (forceMetaFromStorageOnly) {
    accountKey = storage.activeAccountKey || "default";
    const existing = accountUsage[accountKey];
    email =
      (existing && existing.email) ||
      (accountKey !== "default" ? accountKey : null) ||
      (storedMeta.account_email && String(storedMeta.account_email).trim()) ||
      null;
  } else {
    email =
      (incoming.account_email && String(incoming.account_email).trim()) ||
      (storedMeta.account_email && String(storedMeta.account_email).trim()) ||
      null;
    accountKey = email
      ? UFUsageMath.normalizeAccountKey(email)
      : storage.activeAccountKey || "default";
  }

  const entry = UFUsageMath.pruneAccountEntry(accountUsage[accountKey], now);
  if (email) entry.email = email;
  if (incoming.account_label) entry.label = incoming.account_label;

  if (incoming.limit_hit) {
    const cutoff5h = now - UFUsageMath.FIVE_HOURS_MS;
    const ts5h = entry.timestamps.filter((ts) => ts > cutoff5h);
    entry.limitHitUntil5h =
      ts5h.length > 0 ? ts5h[0] + UFUsageMath.FIVE_HOURS_MS : now + UFUsageMath.FIVE_HOURS_MS;
    entry.limitHitMessage =
      incoming.limit_message || entry.limitHitMessage || "Đã chạm giới hạn Google One.";
  }

  accountUsage[accountKey] = entry;
  const stats = UFUsageMath.computeWindowStats(entry, now);

  const resolvedEmail = entry.email || email || null;
  const meta = {
    account_email: resolvedEmail,
    account_label:
      incoming.account_label ||
      entry.label ||
      (resolvedEmail ? `Google One (${resolvedEmail})` : "Gemini Web (Google One)"),
    model: incoming.model || storedMeta.model || "Gemini Web",
    effort: incoming.effort || storedMeta.effort || "Auto",
    conversation_id: incoming.conversation_id ?? storedMeta.conversation_id ?? null,
    conversation_title: sanitizeConversationTitle(
      incoming.conversation_title ?? storedMeta.conversation_title ?? null
    ),
    surface: incoming.surface || storedMeta.surface || "Web (Gemini)",
    limit_hit: Boolean(incoming.limit_hit || stats.is_limit_active),
    limit_message: incoming.limit_message || stats.limit_message || null
  };

  await chrome.storage.local.set({
    accountUsage,
    activeAccountKey: accountKey,
    lastAccountMeta: meta
  });

  const ingestPayload = buildIngestPayload(meta, stats, {
    scope: "Sync",
    prompt_content: null
  });
  const res = await postIngest(ingestPayload, false);
  return { ...res, stats, accountKey };
}

async function handleResetUsage(targetKey) {
  const storage = await chrome.storage.local.get(["accountUsage", "activeAccountKey"]);
  const accountUsage =
    storage.accountUsage && typeof storage.accountUsage === "object"
      ? { ...storage.accountUsage }
      : {};
  const accountKey = targetKey || storage.activeAccountKey || "default";
  const prev = accountUsage[accountKey] || {};

  accountUsage[accountKey] = {
    ...UFUsageMath.createEmptyAccountEntry(),
    email: prev.email || null,
    label: prev.label || null
  };

  await chrome.storage.local.set({
    accountUsage,
    activeAccountKey: accountKey
  });

  return handleSyncHeartbeat(null, true);
}

chrome.alarms.onAlarm.addListener((alarm) => {
  if (!alarm || alarm.name !== HEARTBEAT_ALARM) return;
  enqueue(async () => {
    await checkAppHealthAndAutoReload();
    const data = await chrome.storage.local.get([
      "lastIngestAt",
      "lastRealUsageSyncAt",
      "lastRealUsageAttemptAt",
      "activeAccountKey",
      "lastAccountMeta"
    ]);
    const now = Date.now();
    const lastUsageCheck = Math.max(
      data.lastRealUsageSyncAt || 0,
      data.lastRealUsageAttemptAt || 0
    );
    if (now - lastUsageCheck >= REAL_USAGE_SYNC_INTERVAL_MS) {
      await triggerGeminiUsageSync(false);
    } else if (
      (data.activeAccountKey || data.lastAccountMeta) &&
      now - (data.lastIngestAt || 0) >= 28_000
    ) {
      await handleSyncHeartbeat(null, true);
    }
  });
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return false;
  const senderIdx = extractAuthUserIndexFromUrl(sender && sender.tab ? sender.tab.url : null);

  if (msg.type === "GEMINI_TRIGGER_USAGE_SYNC") {
    const hint = {
      authUserIndex: msg.authUserIndex ?? senderIdx,
      email: msg.accountEmail ?? null,
      accountKey: msg.accountKey ?? null
    };
    enqueue(async () => {
      if (msg.planName) {
        const st = await chrome.storage.local.get(["accountUsage", "lastAccountMeta"]);
        const au = st.accountUsage && typeof st.accountUsage === "object" ? { ...st.accountUsage } : {};
        const key = UFUsageMath.normalizeAccountKey(hint.email || hint.accountKey);
        const cur = au[key] && typeof au[key] === "object" ? { ...au[key] } : {};
        cur.planName = String(msg.planName);
        if (hint.email) cur.email = hint.email;
        au[key] = cur;
        const meta = st.lastAccountMeta && typeof st.lastAccountMeta === "object" ? { ...st.lastAccountMeta } : {};
        meta.plan_name = String(msg.planName);
        await chrome.storage.local.set({ accountUsage: au, lastAccountMeta: meta });
      }
      return triggerGeminiUsageSync(Boolean(msg.force), hint);
    })
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "GEMINI_REAL_USAGE") {
    const payload = { ...(msg.payload || {}) };
    if (payload.auth_user_index === undefined && senderIdx !== null) {
      payload.auth_user_index = senderIdx;
    }
    enqueue(async () => {
      const res = await handleRealUsageEvent(payload);
      if (offscreenWaiter && sender && !sender.tab) {
        offscreenWaiter({ ok: true, method: "offscreen" });
      }
      if (payload.auth_user_index !== null && payload.auth_user_index !== undefined && res && res.accountKey) {
        const st = await chrome.storage.local.get(["accountUsage"]);
        const au = st.accountUsage || {};
        if (au[res.accountKey]) {
          au[res.accountKey].authUserIndex = String(payload.auth_user_index);
          await chrome.storage.local.set({ accountUsage: au });
        }
      }
      return res;
    })
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "GEMINI_PROMPT_EVENT") {
    const payload = { ...(msg.payload || {}) };
    if (payload.auth_user_index === undefined && senderIdx !== null) {
      payload.auth_user_index = senderIdx;
    }
    enqueue(async () => {
      const res = await handlePromptEvent(payload);
      if (payload.auth_user_index !== null && payload.auth_user_index !== undefined && res && res.accountKey) {
        const st = await chrome.storage.local.get(["accountUsage"]);
        const au = st.accountUsage || {};
        if (au[res.accountKey]) {
          au[res.accountKey].authUserIndex = String(payload.auth_user_index);
          await chrome.storage.local.set({ accountUsage: au });
        }
      }
      return res;
    })
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "GEMINI_SYNC_HEARTBEAT") {
    enqueue(() => handleSyncHeartbeat(msg.payload || null, false))
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "CHATGPT_PROMPT_EVENT") {
    enqueue(() => postIngest(msg.payload || {}, true))
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "AISTUDIO_EVENT" || msg.type === "WEB_AI_EVENT") {
    const payload = msg.payload || {};
    const hasPrompt = Boolean(payload.prompt_content);
    enqueue(() => postIngest(payload, hasPrompt))
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "UF_CONVERSATION") {
    postConversation(msg.payload || {}).then(sendResponse);
    return true;
  }

  if (msg.type === "UF_CLAUDE_USAGE_SYNC") {
    enqueue(() => postIngest(msg.payload || {}, false))
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "GEMINI_RESET_USAGE") {
    enqueue(() => handleResetUsage(msg.accountKey || null))
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "UF_CHECK_HEALTH") {
    checkAppHealthAndAutoReload()
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  return false;
});


// After the machine wakes / user returns, refresh immediately instead of waiting for the next alarm.
try {
  chrome.idle.setDetectionInterval(60);
  chrome.idle.onStateChanged.addListener((state) => {
    if (state === "active") {
      ensureAlarm();
      enqueue(() => triggerGeminiUsageSync(true));
    }
  });
} catch (_) {}
