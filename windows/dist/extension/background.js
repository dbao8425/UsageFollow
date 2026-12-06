importScripts("usage_math.js");

const INGEST_URL = "http://127.0.0.1:47821/api/ingest";
const HEALTH_URL = "http://127.0.0.1:47821/api/health";
const HEARTBEAT_ALARM = "uf_gemini_sync_heartbeat";
const REAL_USAGE_SYNC_INTERVAL_MS = 5 * 60_000;
const AUTO_RELOAD_COOLDOWN_MS = 5 * 60_000;

let opQueue = Promise.resolve();
let bgUsageTabId = null;
let bgUsageCloseTimer = null;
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

function closeBgUsageTab() {
  if (bgUsageCloseTimer) {
    clearTimeout(bgUsageCloseTimer);
    bgUsageCloseTimer = null;
  }
  if (bgUsageTabId !== null) {
    const id = bgUsageTabId;
    bgUsageTabId = null;
    try {
      chrome.tabs.remove(id, () => {
        void chrome.runtime.lastError;
      });
    } catch (_) {}
  }
}

function parseUsageSectionFromText(text, headingRegex, stopRegex) {
  const m = headingRegex.exec(text);
  if (!m) return null;
  let slice = text.slice(m.index, m.index + 320);
  if (stopRegex) {
    const rest = slice.slice(m[0].length);
    const stop = stopRegex.exec(rest);
    if (stop) {
      slice = slice.slice(0, m[0].length + stop.index);
    }
  }
  const pctMatch =
    slice.match(/(?:Đã sử dụng|Used)\s*(\d+(?:[.,]\d+)?)\s*%/i) ||
    slice.match(/(\d+(?:[.,]\d+)?)\s*%/i);
  if (!pctMatch) return null;
  const percent = parseFloat((pctMatch[1] || pctMatch[0]).replace(",", "."));
  if (!Number.isFinite(percent)) return null;
  const resetMatch = slice.match(/(Đặt lại[^<"\r\n\\]*|Resets[^<"\r\n\\]*)/i);
  const resetText = resetMatch ? resetMatch[1].trim() : "";
  return { percent, resetText };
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

async function tryFetchGeminiUsageSilent(target = {}) {
  try {
    const usageUrl = buildGeminiUsageUrl({
      authUserIndex: target.authUserIndex,
      email: target.email,
      bg: false
    });
    const res = await fetch(usageUrl, {
      credentials: "include",
      cache: "no-store"
    });
    if (!res.ok) return { ok: false, reason: `HTTP ${res.status}` };
    const html = await res.text();
    if (!html) return { ok: false, reason: "empty" };

    // 1. Try rendered/SSR HTML text (strip scripts/styles/tags)
    const visibleText = html
      .replace(/<script[\s\S]*?<\/script>/gi, " ")
      .replace(/<style[\s\S]*?<\/style>/gi, " ")
      .replace(/<[^>]+>/g, "\n")
      .replace(/&nbsp;/gi, " ")
      .replace(/[ \t]+/g, " ");

    let current = parseUsageSectionFromText(
      visibleText,
      /(Mức sử dụng hiện tại|Current usage)/i,
      /(Hạn mức hằng tuần|Weekly limit)/i
    );
    let weekly = parseUsageSectionFromText(
      visibleText,
      /(Hạn mức hằng tuần|Weekly limit)/i,
      null
    );

    // 2. Fallback scan on raw HTML (in case strings are embedded in AF_initDataCallback)
    if (!current && !weekly) {
      const unescaped = html.replace(/\\u0026/g, "&").replace(/\\n/g, "\n");
      current = parseUsageSectionFromText(
        unescaped,
        /(Mức sử dụng hiện tại|Current usage)/i,
        /(Hạn mức hằng tuần|Weekly limit)/i
      );
      weekly = parseUsageSectionFromText(
        unescaped,
        /(Hạn mức hằng tuần|Weekly limit)/i,
        null
      );
    }

    if (!current && !weekly) {
      return { ok: false, reason: "spa_client_rendered" };
    }

    const emailMatch = html.match(/["']([A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,})["']/i);
    const payload = {
      account_email: emailMatch ? emailMatch[1].trim() : null,
      five_hour_percent: current ? current.percent : null,
      five_hour_reset_text: current ? current.resetText : "",
      seven_day_percent: weekly ? weekly.percent : null,
      seven_day_reset_text: weekly ? weekly.resetText : "",
      surface: "Web (Gemini)"
    };
    await handleRealUsageEvent(payload);
    return { ok: true, method: "fetch" };
  } catch (err) {
    return { ok: false, reason: String(err) };
  }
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

async function openBackgroundUsageTab(target = {}) {
  closeBgUsageTab();
  try {
    const usageUrl = buildGeminiUsageUrl({
      authUserIndex: target.authUserIndex,
      email: target.email,
      bg: true
    });
    const tab = await chrome.tabs.create({
      url: usageUrl,
      active: false
    });
    if (tab && typeof tab.id === "number") {
      bgUsageTabId = tab.id;
      bgUsageCloseTimer = setTimeout(closeBgUsageTab, 15_000);
      return { ok: true, method: "bg_tab", tabId: tab.id, url: usageUrl };
    }
  } catch (err) {
    return { ok: false, error: String(err) };
  }
  return { ok: false };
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
    const fetchRes = await tryFetchGeminiUsageSilent(target);
    if (fetchRes.ok) {
      return fetchRes;
    }
    const iframeRes = await tryHiddenIframeInGeminiTab(target);
    if (iframeRes.ok) {
      return iframeRes;
    }
    // Never pop a visible tab automatically; only fall back to a background tab
    // when the user explicitly clicked "Đồng bộ" and no Gemini tab is open.
    if (hint && hint.allowTabFallback) {
      return await openBackgroundUsageTab(target);
    }
    return { ok: true, skipped: "no_gemini_tab_for_iframe" };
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
    chrome.alarms.create(HEARTBEAT_ALARM, { periodInMinutes: 0.5 });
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
    const statusPatch = {
      lastSyncOk: ok,
      lastIngestAt: nowMs,
      lastHeartbeatAt: nowStr,
      lastError: ok ? null : `HTTP ${res.status}`
    };
    if (isPromptEvent) {
      statusPatch.lastSyncAt = nowStr;
      statusPatch.lastAccount = payload.account_email || payload.account_label || "Gemini Web";
      statusPatch.lastModel = payload.model || "Gemini";
      statusPatch.lastEffort = payload.effort || "Auto";
      statusPatch.lastTitle = payload.conversation_title || "";
    }
    await chrome.storage.local.set(statusPatch);
    return { ok };
  } catch (err) {
    await chrome.storage.local.set({
      lastSyncOk: false,
      lastIngestAt: nowMs,
      lastHeartbeatAt: nowStr,
      lastError: "Không kết nối được Usage Follow (127.0.0.1:47821)"
    });
    return { ok: false, error: String(err) };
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

  const p5 =
    typeof rawPayload.five_hour_percent === "number" && Number.isFinite(rawPayload.five_hour_percent)
      ? Math.min(100, Math.max(0, rawPayload.five_hour_percent))
      : entry.realUsage && typeof entry.realUsage.five_hour_percent === "number"
        ? entry.realUsage.five_hour_percent
        : null;

  const p7 =
    typeof rawPayload.seven_day_percent === "number" && Number.isFinite(rawPayload.seven_day_percent)
      ? Math.min(100, Math.max(0, rawPayload.seven_day_percent))
      : entry.realUsage && typeof entry.realUsage.seven_day_percent === "number"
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

  accountUsage[accountKey] = entry;
  const stats = UFUsageMath.computeWindowStats(entry, now);

  const resolvedEmail = entry.email || email || null;
  const meta = {
    ...storedMeta,
    account_email: resolvedEmail,
    account_label: resolvedEmail ? `Google One (${resolvedEmail})` : "Gemini Web (Google One)",
    surface: rawPayload.surface || storedMeta.surface || "Web (Gemini)"
  };

  await chrome.storage.local.set({
    accountUsage,
    activeAccountKey: accountKey,
    lastAccountMeta: meta,
    lastRealUsageSyncAt: now
  });

  // Close background /usage tab immediately once real % has been scraped
  closeBgUsageTab();

  const ingestPayload = buildIngestPayload(meta, stats, {
    scope: "Sync",
    conversation_id: null,
    conversation_title: null,
    prompt_content: null
  });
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

chrome.tabs.onRemoved.addListener((tabId) => {
  if (tabId === bgUsageTabId) {
    bgUsageTabId = null;
    if (bgUsageCloseTimer) {
      clearTimeout(bgUsageCloseTimer);
      bgUsageCloseTimer = null;
    }
  }
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return false;
  const senderIdx = extractAuthUserIndexFromUrl(sender && sender.tab ? sender.tab.url : null);

  if (msg.type === "GEMINI_TRIGGER_USAGE_SYNC") {
    const hint = {
      authUserIndex: msg.authUserIndex ?? senderIdx,
      email: msg.accountEmail ?? null,
      accountKey: msg.accountKey ?? null,
      allowTabFallback: Boolean(msg.allowTabFallback)
    };
    enqueue(() => triggerGeminiUsageSync(Boolean(msg.force), hint))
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
