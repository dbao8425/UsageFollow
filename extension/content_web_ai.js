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
    if (provider === "Perplexity") m = p.match(/\/search\/([^/?#]+)/);
    else if (provider === "Grok") m = p.match(/\/(?:c|chat)\/([^/?#]+)/);
    else if (provider === "Poe") m = p.match(/\/chat\/([^/?#]+)/);
    else if (provider === "DeepSeek") m = p.match(/\/a\/chat\/s\/([^/?#]+)/) || p.match(/\/chat\/([^/?#]+)/);
    else if (provider === "Qwen") m = p.match(/\/c\/([^/?#]+)/);
    return m ? `${provider.toLowerCase()}:${m[1]}` : null;
  }

  function conversationTitle() {
    const raw = (document.title || "")
      .replace(/\s*[-|·]\s*(Perplexity|Grok|Poe|DeepSeek|Qwen|X)\s*$/i, "")
      .trim();
    if (!raw || /^(perplexity|grok|poe|deepseek|qwen|new chat|home)$/i.test(raw)) return "";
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

  function sendPayload(payload) {
    try {
      chrome.runtime.sendMessage({ type: "WEB_AI_EVENT", payload });
    } catch (_) {}
  }

  function emitPrompt(text) {
    const now = Date.now();
    if (!text) return;
    if (text === lastSentText && now - lastSentAt < 1500) return;
    lastSentText = text;
    lastSentAt = now;

    const startedAt = Date.now();
    const trySend = () => {
      const cid = conversationId();
      if (!cid && Date.now() - startedAt < 3500) {
        setTimeout(trySend, 600);
        return;
      }
      const title = conversationTitle() || (text.length > 60 ? text.slice(0, 60) + "…" : text);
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
        limit_hit: q.limitHit,
        limit_message: q.limitMsg,
        five_hour_percent: q.pct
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

  // Periodic check for Poe points / Perplexity Pro remaining / rate-limit banners
  setInterval(() => {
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
