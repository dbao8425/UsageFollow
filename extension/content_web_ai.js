// Usage Follow — Multi-AI Web Capture (Perplexity, Grok, Poe, DeepSeek, Qwen).
// Captures prompt submissions, conversation titles, active models, and visible rate-limit / points
// indicators locally and forwards them to Usage Follow (127.0.0.1:47821) via background.js.
(function () {
  if (window.top !== window) return;
  if (window.__ufWebAiLoaded) return;
  window.__ufWebAiLoaded = true;

  const host = location.hostname.toLowerCase();
  const path = location.pathname.toLowerCase();

  let provider = null;
  if (host.includes("perplexity.ai")) provider = "Perplexity";
  else if (host.includes("grok.com") || (host.includes("x.com") && path.startsWith("/i/grok"))) provider = "Grok";
  else if (host.includes("poe.com")) provider = "Poe";
  else if (host.includes("deepseek.com")) provider = "DeepSeek";
  else if (host.includes("qwen.ai")) provider = "Qwen";

  if (!provider) return;

  const EDITOR_SEL = [
    'textarea',
    '[contenteditable="true"][role="textbox"]',
    'div[contenteditable="true"]'
  ].join(", ");

  const SEND_SEL = [
    'button[type="submit"]',
    'button[aria-label*="Send" i]',
    'button[aria-label*="Submit" i]',
    'button[aria-label*="Gửi" i]',
    'button[aria-label*="Ask" i]',
    'button[data-testid*="send" i]',
    'button[data-testid*="submit" i]'
  ].join(", ");

  let lastSentAt = 0;
  let lastSentText = "";
  let lastQuotaSig = "";

  function readPrompt() {
    const active = document.activeElement;
    if (active && active.matches && active.matches(EDITOR_SEL)) {
      const v = ("value" in active && typeof active.value === "string" ? active.value : active.innerText || "").trim();
      if (v) return v;
    }
    const list = Array.from(document.querySelectorAll(EDITOR_SEL));
    for (let i = list.length - 1; i >= 0; i--) {
      const el = list[i];
      if (!el || el.offsetParent === null) continue;
      const v = ("value" in el && typeof el.value === "string" ? el.value : el.innerText || "").trim();
      if (v) return v;
    }
    return "";
  }

  function conversationId() {
    const p = location.pathname;
    let m = null;
    if (provider === "Perplexity") m = p.match(/\/(?:search|session)\/([^/?#]+)/);
    else if (provider === "Grok") m = p.match(/\/(?:c|chat)\/([^/?#]+)/) || location.search.match(/[?&]chat=([0-9a-f-]{8,})/i);
    else if (provider === "Poe") m = p.match(/\/chat\/([^/?#]+)/);
    else if (provider === "DeepSeek") m = p.match(/\/a\/chat\/s\/([^/?#]+)/) || p.match(/\/chat\/([^/?#]+)/);
    else if (provider === "Qwen") m = p.match(/\/c\/([^/?#]+)/);
    // Perplexity shows /search/new until the session exists.
    return m && m[1] !== "new" ? `${provider.toLowerCase()}:${m[1]}` : null;
  }

  function conversationTitle() {
    // Qwen never changes the tab title; the open chat is marked in the sidebar.
    if (provider === "Qwen") {
      const open = document.querySelector(".chat-item-drag-active .chat-item-title-text");
      const name = open ? open.textContent.trim() : "";
      return /^new chat$/i.test(name) ? "" : name.slice(0, 120);
    }
    const raw = (document.title || "")
      .replace(/\s*[-|·]\s*(Perplexity|Grok|Poe|DeepSeek|Qwen|X)\s*$/i, "")
      .trim();
    if (!raw || /^(perplexity|grok|poe|deepseek|qwen|new chat|home)$|into the unknown/i.test(raw)) return "";
    return raw.slice(0, 120);
  }

  function detectModel() {
    const sel = document.querySelector(
      '[data-testid*="model" i], button[aria-label*="model" i], [class*="model-selector" i], [class*="ModelSelect" i]'
    );
    if (sel) {
      const t = (sel.innerText || sel.getAttribute("aria-label") || "").replace(/\s+/g, " ").trim();
      if (t && t.length <= 48 && !/^model$/i.test(t)) return t;
    }
    if (provider === "DeepSeek") {
      const r1 = Array.from(document.querySelectorAll("button")).find(
        (b) => /DeepThink|R1/i.test(b.innerText || "") && (b.getAttribute("aria-pressed") === "true" || /active|selected/i.test(b.className || ""))
      );
      if (r1) return "DeepSeek R1";
      return "DeepSeek";
    }
    return provider;
  }

  function detectLimitOrQuota() {
    const txt = ((document.body && document.body.innerText) || "").slice(0, 12000);
    let limitHit = false;
    let limitMsg = null;
    let pct = null;

    if (/(reached your.*limit|rate limit|out of compute points|pro searches remaining:\s*0|too many requests|hết lượt)/i.test(txt)) {
      limitHit = true;
      limitMsg = `${provider} đã chạm giới hạn phiên`;
    }

    if (provider === "Poe") {
      const pts = txt.match(/([\d,]+)\s*(?:compute\s+)?points?\s*(?:left|remaining)/i);
      if (pts) limitMsg = `Còn ${pts[1]} compute points`;
    } else if (provider === "Perplexity") {
      const pro = txt.match(/(\d+)\s*(?:Pro\s+Searches?|Deep\s+Research)\s*(?:left|remaining)/i);
      if (pro) limitMsg = `Còn ${pro[1]} Pro Search`;
    }

    if (limitHit) pct = 100;
    return { limitHit, limitMsg, pct };
  }

  // Grok's own counters: queries left per mode and the window they belong to. Free accounts get one 24 h pool.
  async function grokQuota() {
    const pools = [];
    for (const [name, label] of [["auto", "Auto"], ["fast", "Fast"]]) {
      const res = await fetch("/rest/rate-limits", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ requestKind: "DEFAULT", modelName: name })
      });
      if (!res.ok) continue;
      const q = await res.json();
      if (q.totalQueries > 0 && q.remainingQueries >= 0) {
        pools.push({ label, left: q.remainingQueries, total: q.totalQueries, seconds: q.windowSizeSeconds });
      }
    }
    if (!pools.length) return null;
    const used = (pool) => 100 * (1 - pool.left / pool.total);
    const fullest = pools.reduce((a, b) => (used(b) > used(a) ? b : a));
    return {
      five_hour_percent: Math.round(used(fullest) * 100) / 100,
      limit_window_seconds: fullest.seconds,
      limit_message: pools.map((pool) => `${pool.label} còn ${pool.left}/${pool.total}`).join(" · ")
    };
  }

  // Perplexity says how many searches are left, not out of how many, so there is no percentage.
  async function perplexityQuota() {
    const res = await fetch("/rest/rate-limit/all");
    if (!res.ok) return null;
    const q = await res.json();
    const parts = [];
    if (Number.isFinite(q.remaining_pro)) parts.push(`Còn ${q.remaining_pro} Pro Search`);
    const free = q.free_queries && q.free_queries.remaining_detail;
    if (free && Number.isFinite(free.remaining)) parts.push(`${free.remaining} lượt thường`);
    return parts.length ? { limit_message: parts.join(" · ") } : null;
  }

  // Poe's settings page carries the balance; reading it does not open or change anything.
  async function poeQuota() {
    const res = await fetch("/settings?tab=subscription");
    if (!res.ok) return null;
    const html = await res.text();
    const number = (key) => {
      const m = html.match(new RegExp(`"${key}":(\\d+)`));
      return m ? Number(m[1]) : null;
    };
    const left = number("subscriptionPointBalance");
    const total = number("totalMessagePointAllotment");
    if (left === null || !total) return null;
    const resetsAt = number("messagePointResetTime"); // microseconds
    const daily = resetsAt !== null && resetsAt / 1e6 - Date.now() / 1000 <= 86400;
    return {
      five_hour_percent: Math.round(Math.min(100, Math.max(0, 100 * (1 - left / total))) * 100) / 100,
      limit_window_seconds: daily ? 86400 : 30 * 86400,
      limit_message: `Còn ${left}/${total} điểm`
    };
  }

  const quotaReaders = { Grok: grokQuota, Perplexity: perplexityQuota, Poe: poeQuota };

  async function siteQuota() {
    try {
      return (quotaReaders[provider] && (await quotaReaders[provider]())) || {};
    } catch (_) {
      return {};
    }
  }

  // Grok lists the open chat with its real title and project.
  async function openConversation() {
    const id = conversationId();
    if (provider !== "Grok" || !id) return { id, title: conversationTitle() };
    const res = await fetch(`/rest/app-chat/conversations_v2/${id.slice(5)}?includeWorkspaces=true`);
    if (!res.ok) return { id, title: conversationTitle() };
    const chat = (await res.json()).conversation || {};
    const workspace = (chat.workspaces || [])[0];
    return { id, title: chat.title || conversationTitle(), projectName: (workspace && workspace.name) || "" };
  }

  function sendPayload(payload) {
    try {
      chrome.runtime.sendMessage({ type: "WEB_AI_EVENT", payload });
    } catch (_) {}
  }

  function emitPrompt(text) {
    const now = Date.now();
    if (!text) return;
    // Enter, a click and a page change while the chat is created can all report the same prompt.
    if (text === lastSentText && now - lastSentAt < 8000) return;
    lastSentText = text;
    lastSentAt = now;

    const startedAt = Date.now();
    const isNewChat = !conversationId(); // the tab title still belongs to the previous page
    const trySend = async () => {
      const cid = conversationId();
      if (!cid && Date.now() - startedAt < 8000) {
        setTimeout(trySend, 600);
        return;
      }
      const title = (!isNewChat && conversationTitle()) || (text.length > 60 ? text.slice(0, 60) + "…" : text);
      const q = detectLimitOrQuota();
      sendPayload({
        provider,
        model: detectModel(),
        effort: "Standard",
        scope: `${provider} Web`,
        conversation_id: cid,
        conversation_title: title,
        prompt_content: text.slice(0, 280),
        surface: `Web (${provider})`,
        project_name: window.__ufConversation.project(provider) || null,
        limit_hit: q.limitHit,
        limit_message: q.limitMsg,
        five_hour_percent: q.pct,
        // What the site counts itself beats a guess from the words on the page.
        ...(await siteQuota())
      });
    };
    setTimeout(trySend, 500);
  }

  document.addEventListener(
    "keydown",
    (e) => {
      if (e.key !== "Enter" || e.shiftKey || e.isComposing) return;
      const t = e.target;
      if (!t || !t.closest || !t.closest(EDITOR_SEL)) return;
      emitPrompt(readPrompt());
    },
    true
  );

  document.addEventListener(
    "click",
    (e) => {
      const btn = e.target && e.target.closest && e.target.closest(SEND_SEL);
      if (!btn || btn.disabled) return;
      const txt = readPrompt();
      if (txt) emitPrompt(txt);
    },
    true
  );

  // Asking Grok for the open chat on every check would be wasteful, so remember it for a while.
  let cached = { path: "", at: 0, value: null };
  window.__ufConversation.watch(provider, async () => {
    const path = location.pathname + location.search;
    if (provider === "Grok" && cached.path === path && Date.now() - cached.at < 20000) return cached.value;
    cached = { path, at: Date.now(), value: await openConversation() };
    return cached.value;
  });

  async function reportSiteQuota() {
    if (document.visibilityState !== "visible") return;
    const quota = await siteQuota();
    if (!quota.limit_message) return;
    sendPayload({ provider, scope: `${provider} · Status`, surface: `Web (${provider})`, limit_hit: false, ...quota });
  }
  if (quotaReaders[provider]) {
    setTimeout(reportSiteQuota, 3000);
    setInterval(reportSiteQuota, 5 * 60 * 1000);
  }

  // Periodic check for rate-limit banners on the other sites
  if (!quotaReaders[provider]) setInterval(() => {
    const q = detectLimitOrQuota();
    if (!q.limitHit && !q.limitMsg) return;
    const sig = `${q.limitHit}|${q.limitMsg || ""}`;
    if (sig === lastQuotaSig) return;
    lastQuotaSig = sig;
    sendPayload({
      provider,
      model: detectModel(),
      scope: `${provider} · Status`,
      surface: `Web (${provider})`,
      limit_hit: q.limitHit,
      limit_message: q.limitMsg,
      five_hour_percent: q.pct
    });
  }, 20000);
})();
