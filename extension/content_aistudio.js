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

  window.__ufConversation.watch("AI Studio", () => ({ id: conversationId(), title: conversationTitle() }));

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

  function parseCompactNumber(raw) {
    if (!raw) return NaN;
    const s = String(raw).trim().replace(/,/g, "");
    const m = s.match(/^(\d+(?:\.\d+)?)\s*([KkMm])?$/);
    if (!m) return NaN;
    let n = parseFloat(m[1]);
    if (m[2] === "k" || m[2] === "K") n *= 1000;
    else if (m[2] === "m" || m[2] === "M") n *= 1000000;
    return Math.round(n);
  }

  // Scrape Rate Limits / Usage page when user visits aistudio.google.com/usage or /rate-limit
  function scrapeRateLimitsIfApplicable() {
    const path = location.pathname.toLowerCase();
    if (!path.includes("usage") && !path.includes("rate-limit") && !path.includes("quota")) return;
    const text = (document.body && document.body.innerText) || "";
    if (!text) return;

    let bestModel = null;
    let rpdUsed = null;
    let rpdLimit = null;
    let usedPct = null;

    // Strategy 1: Parse structured tables (mat-table / HTML table / ARIA grid) on /usage or /rate-limit
    const tables = Array.from(document.querySelectorAll('table, [role="table"], mat-table'));
    for (const tbl of tables) {
      const headers = Array.from(tbl.querySelectorAll('th, [role="columnheader"], mat-header-cell'))
        .map((h) => (h.innerText || "").trim().toLowerCase());
      const rpdCol = headers.findIndex((h) => /\brpd\b|requests?\s*per\s*day|req\/day/.test(h));
      const rows = Array.from(tbl.querySelectorAll('tbody tr, [role="row"], mat-row'));

      for (const row of rows) {
        const cells = Array.from(row.querySelectorAll('td, [role="cell"], mat-cell'));
        if (cells.length < 2) continue;
        const rowText = (row.innerText || "").replace(/\s+/g, " ").trim();
        const modelMatch = rowText.match(/Gemini\s+\d(?:\.\d)?[^\t\n|]{0,36}/i);
        const rowModel = modelMatch ? modelMatch[0].trim() : null;

        let candidateRatio = null;
        if (rpdCol >= 0 && cells[rpdCol]) {
          candidateRatio = (cells[rpdCol].innerText || "").match(/(\d[\d,.]*[KkMm]?)\s*\/\s*(\d[\d,.]*[KkMm]?)/);
        }
        if (!candidateRatio) {
          // Last ratio cell in the row is typically RPD (RPM | TPM | RPD)
          for (let ci = cells.length - 1; ci >= 1; ci--) {
            const m = (cells[ci].innerText || "").match(/(\d[\d,.]*[KkMm]?)\s*\/\s*(\d[\d,.]*[KkMm]?)/);
            if (m) {
              candidateRatio = m;
              break;
            }
          }
        }
        if (candidateRatio) {
          const u = parseCompactNumber(candidateRatio[1]);
          const l = parseCompactNumber(candidateRatio[2]);
          if (!isNaN(u) && !isNaN(l) && l > 0) {
            const pct = Math.min(100, Math.round((u / l) * 10000) / 100);
            if (usedPct === null || pct > usedPct || (pct === usedPct && u > (rpdUsed || 0))) {
              usedPct = pct;
              rpdUsed = u;
              rpdLimit = l;
              if (rowModel) bestModel = rowModel;
            }
          }
        }
      }
    }

    // Strategy 2: Regex fallback across page text / summary cards
    if (rpdUsed === null) {
      const ratioMatch =
        text.match(/(\d[\d,.]*[KkMm]?)\s*\/\s*(\d[\d,.]*[KkMm]?)\s*(?:RPD|requests?\s*per\s*day|req\/day)/i) ||
        text.match(/(?:RPD|Requests?\s*per\s*day)[^0-9]{0,24}(\d[\d,.]*[KkMm]?)\s*\/\s*(\d[\d,.]*[KkMm]?)/i);
      const pctMatch = text.match(/(\d+(?:\.\d+)?)\s*%\s*(?:used|of\s+daily|RPD)/i);

      if (ratioMatch) {
        const u = parseCompactNumber(ratioMatch[1]);
        const l = parseCompactNumber(ratioMatch[2]);
        if (!isNaN(u) && !isNaN(l) && l > 0) {
          rpdUsed = u;
          rpdLimit = l;
          usedPct = Math.min(100, Math.round((u / l) * 10000) / 100);
        }
      } else if (pctMatch) {
        usedPct = Math.min(100, parseFloat(pctMatch[1]));
      }
    }

    if (usedPct === null && rpdUsed === null) return;
    const sig = `${usedPct}|${rpdUsed}|${rpdLimit}|${bestModel || ""}`;
    if (sig === lastUsageSig) return;
    lastUsageSig = sig;

    sendAiStudioPayload({
      provider: "AI Studio",
      account_email: detectAccountEmail(),
      model: bestModel || modelLabel(),
      scope: "AI Studio Rate Limit",
      surface: "Web (AI Studio)",
      five_hour_percent: usedPct,
      prompt_count_5h: rpdUsed,
      prompt_count_7d: rpdLimit
    });
  }

  setInterval(() => {
    if (document.visibilityState === "visible") scrapeRateLimitsIfApplicable();
  }, 30_000);
  setTimeout(scrapeRateLimitsIfApplicable, 2000);
})();
