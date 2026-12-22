// Usage Follow — Google AI Studio Web prompt & rate-limit capture (aistudio.google.com).
// Sends only: prompt text (truncated), conversation id/title, model label, and visible usage/rate-limit
// metrics to the local Usage Follow app (127.0.0.1:47821) via the background service worker.
(function () {
  if (window.top !== window) return;
  if (window.__ufAiStudioLoaded) return;
  window.__ufAiStudioLoaded = true;

  const EDITOR_SEL = [
    'textarea[aria-label*="prompt" i]',
    'textarea[aria-label*="Type something" i]',
    'textarea[placeholder*="Type something" i]',
    'ms-prompt-input-wrapper textarea',
    'ms-autosize-textarea textarea',
    '[contenteditable="true"][role="textbox"]',
    'textarea'
  ].join(", ");

  const RUN_SEL = [
    'button[aria-label*="Run" i]',
    'button.run-button',
    'ms-run-button button',
    'button[type="submit"]'
  ].join(", ");

  let lastSentAt = 0;
  let lastSentText = "";
  let lastUsageSig = "";

  function readPrompt() {
    const editors = Array.from(document.querySelectorAll(EDITOR_SEL));
    // Prefer focused or last non-empty visible editor
    const active = document.activeElement;
    if (active && active.matches && active.matches(EDITOR_SEL)) {
      const val = ("value" in active && typeof active.value === "string" ? active.value : active.innerText || "").trim();
      if (val) return val;
    }
    for (let i = editors.length - 1; i >= 0; i--) {
      const el = editors[i];
      if (!el || el.offsetParent === null) continue;
      const val = ("value" in el && typeof el.value === "string" ? el.value : el.innerText || "").trim();
      if (val) return val;
    }
    return "";
  }

  function conversationId() {
    const m = location.pathname.match(/\/prompts\/([A-Za-z0-9_-]{6,})/);
    return m ? `aistudio:${m[1]}` : null;
  }

  function conversationTitle() {
    const input = document.querySelector(
      'input[aria-label*="Prompt name" i], input[aria-label*="Untitled" i], ms-prompt-title input, h1.prompt-title'
    );
    const fromInput = input ? (("value" in input ? input.value : input.innerText) || "").trim() : "";
    if (fromInput && !/^untitled prompt$/i.test(fromInput)) return fromInput.slice(0, 120);
    const t = (document.title || "")
      .replace(/\s*[\|\-·]\s*Google AI Studio\s*$/i, "")
      .trim();
    if (!t || /^(google ai studio|ai studio|untitled prompt|rate limits?|usage)$/i.test(t)) return "";
    return t.slice(0, 120);
  }

  function modelLabel() {
    const sel = document.querySelector(
      'ms-model-selector button, [data-test-id="model-selector"], button[aria-label*="Model" i], .model-selector-card .title'
    );
    if (sel) {
      const txt = (sel.innerText || sel.getAttribute("aria-label") || "").replace(/\s+/g, " ").trim();
      const cleaned = txt.replace(/^model:?\s*/i, "").split("\n")[0].trim();
      if (cleaned && cleaned.length <= 64) return cleaned;
    }
    // Fallback: look for visible Gemini model chip text
    const bodyText = (document.body && document.body.innerText) || "";
    const m = bodyText.match(/Gemini\s+\d(?:\.\d)?\s+(?:Flash(?:\s+Lite)?|Pro|Ultra|Nano)(?:\s+Preview)?/i);
    return m ? m[0].trim() : "Gemini API";
  }

  function detectAccountEmail() {
    const btn = document.querySelector('a[aria-label*="@"], button[aria-label*="@"]');
    const label = btn ? (btn.getAttribute("aria-label") || "") : "";
    const m = label.match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/);
    return m ? m[0].toLowerCase() : null;
  }

  function sendAiStudioPayload(payload) {
    try {
      chrome.runtime.sendMessage({ type: "AISTUDIO_EVENT", payload });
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
      const id = conversationId();
      if (!id && Date.now() - startedAt < 3500) {
        setTimeout(trySend, 600);
        return;
      }
      const title = conversationTitle() || (text.length > 60 ? text.slice(0, 60) + "…" : text);
      sendAiStudioPayload({
        provider: "AI Studio",
        account_email: detectAccountEmail(),
        model: modelLabel(),
        effort: "Standard",
        scope: "AI Studio Web",
        conversation_id: id,
        conversation_title: title,
        prompt_content: text.slice(0, 280),
        surface: "Web (AI Studio)"
      });
    };
    setTimeout(trySend, 500);
  }

  // Capture Ctrl+Enter / Cmd+Enter inside prompt editor
  document.addEventListener(
    "keydown",
    (e) => {
      if (e.key !== "Enter" || (!e.ctrlKey && !e.metaKey) || e.isComposing) return;
      const t = e.target;
      if (!t || !t.closest || !t.closest(EDITOR_SEL)) return;
      emitPrompt(readPrompt());
    },
    true
  );

  // Capture Run button click
  document.addEventListener(
    "click",
    (e) => {
      const btn = e.target && e.target.closest && e.target.closest(RUN_SEL);
      if (!btn || btn.disabled) return;
      const txt = readPrompt();
      if (txt) emitPrompt(txt);
    },
    true
  );

  // Scrape Rate Limits / Usage page when user visits aistudio.google.com/usage or /rate-limit
  function scrapeRateLimitsIfApplicable() {
    const path = location.pathname.toLowerCase();
    if (!path.includes("usage") && !path.includes("rate-limit") && !path.includes("quota")) return;
    const text = (document.body && document.body.innerText) || "";
    if (!text) return;

    // Look for "X / Y" RPD or percentage indicators on the page
    const ratioMatch = text.match(/(\d[\d,]*)\s*\/\s*(\d[\d,]*)\s*(?:RPD|requests?\s*per\s*day|req\/day)/i);
    const pctMatch = text.match(/(\d+(?:\.\d+)?)\s*%\s*(?:used|of\s+daily|RPD)/i);
    let rpdUsed = null;
    let rpdLimit = null;
    let usedPct = null;

    if (ratioMatch) {
      rpdUsed = parseInt(ratioMatch[1].replace(/,/g, ""), 10);
      rpdLimit = parseInt(ratioMatch[2].replace(/,/g, ""), 10);
      if (rpdLimit > 0) {
        usedPct = Math.min(100, Math.round((rpdUsed / rpdLimit) * 10000) / 100);
      }
    } else if (pctMatch) {
      usedPct = Math.min(100, parseFloat(pctMatch[1]));
    }

    if (usedPct === null && rpdUsed === null) return;
    const sig = `${usedPct}|${rpdUsed}|${rpdLimit}`;
    if (sig === lastUsageSig) return;
    lastUsageSig = sig;

    sendAiStudioPayload({
      provider: "AI Studio",
      account_email: detectAccountEmail(),
      model: modelLabel(),
      scope: "AI Studio Rate Limit",
      surface: "Web (AI Studio)",
      five_hour_percent: usedPct,
      prompt_count_5h: rpdUsed,
      prompt_count_7d: rpdLimit
    });
  }

  setInterval(scrapeRateLimitsIfApplicable, 15000);
  setTimeout(scrapeRateLimitsIfApplicable, 3000);
})();
