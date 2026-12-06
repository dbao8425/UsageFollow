importScripts("usage_math.js");

const INGEST_URL = "http://127.0.0.1:47821/api/ingest";
const HEARTBEAT_ALARM = "uf_gemini_sync_heartbeat";

let opQueue = Promise.resolve();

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
});

chrome.runtime.onStartup.addListener(() => {
  ensureDefaults();
  ensureAlarm();
});

ensureAlarm();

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

  return {
    provider: "Gemini",
    account_email: email,
    account_label: label,
    model: (meta && meta.model) || "Gemini Web",
    effort: (meta && meta.effort) || "Auto",
    scope: overrides.scope || (meta && meta.scope) || "Google One / Web",
    conversation_id: (meta && meta.conversation_id) || null,
    conversation_title: (meta && meta.conversation_title) || null,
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
      lastError: "Không kết nối được UsageFollow.exe (127.0.0.1:47821)"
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
    lastAccountMeta: meta
  });

  const ingestPayload = buildIngestPayload(meta, stats, {
    scope: "UsageSync",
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
    conversation_title: rawPayload.conversation_title || null,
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
    conversation_title: incoming.conversation_title ?? storedMeta.conversation_title ?? null,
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
    const data = await chrome.storage.local.get([
      "lastIngestAt",
      "activeAccountKey",
      "lastAccountMeta"
    ]);
    if (!data.activeAccountKey && !data.lastAccountMeta) return;
    const elapsed = Date.now() - (data.lastIngestAt || 0);
    if (elapsed >= 28_000) {
      await handleSyncHeartbeat(null, true);
    }
  });
});

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (!msg || !msg.type) return false;

  if (msg.type === "GEMINI_REAL_USAGE") {
    enqueue(() => handleRealUsageEvent(msg.payload || {}))
      .then(sendResponse)
      .catch((err) => sendResponse({ ok: false, error: String(err) }));
    return true;
  }

  if (msg.type === "GEMINI_PROMPT_EVENT") {
    enqueue(() => handlePromptEvent(msg.payload || {}))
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

  return false;
});
