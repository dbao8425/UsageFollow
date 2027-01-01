(() => {
  if (window.__ufGeminiBridgeInstalled) return;
  window.__ufGeminiBridgeInstalled = true;

  const isTopWindow = window === window.top;
  let lastSentKey = "";
  let lastSentAt = 0;

  function detectBrowserName() {
    const ua = navigator.userAgent || "";
    if (ua.includes("Edg/")) return "Web (Edge)";
    if (ua.includes("Brave")) return "Web (Brave)";
    if (ua.includes("OPR/") || ua.includes("Opera")) return "Web (Opera)";
    if (ua.includes("Vivaldi")) return "Web (Vivaldi)";
    if (ua.includes("Chrome/")) return "Web (Chrome)";
    return "Web (Gemini)";
  }

  function extractGoogleEmail() {
    const candidates = document.querySelectorAll(
      'a[aria-label*="@"], button[aria-label*="@"], img[aria-label*="@"], [data-email]'
    );
    const emailRe = /[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/i;
    for (const el of candidates) {
      const raw =
        el.getAttribute("data-email") ||
        el.getAttribute("aria-label") ||
        el.textContent ||
        "";
      const match = raw.match(emailRe);
      if (match) return match[0].trim();
    }
    return null;
  }

  // =========================================================================
  // Real Usage Scraper for https://gemini.google.com/usage (top or iframe)
  // =========================================================================
  function parseUsageSection(text, headingRegex, stopRegex) {
    const m = headingRegex.exec(text);
    if (!m) return null;
    let slice = text.slice(m.index, m.index + 280);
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

    const rawNum = (pctMatch[1] || pctMatch[0]).replace(",", ".");
    const percent = parseFloat(rawNum);
    if (!Number.isFinite(percent)) return null;

    const resetMatch = slice.match(/(Đặt lại[^\r\n]*|Resets[^\r\n]*)/i);
    const resetText = resetMatch ? resetMatch[1].trim() : "";
    return { percent, resetText };
  }

  function scrapeUsagePageDom() {
    const bodyText = document.body ? document.body.innerText || "" : "";
    if (!bodyText) return null;

    const current = parseUsageSection(
      bodyText,
      /(Mức sử dụng hiện tại|Current usage)/i,
      /(Hạn mức hằng tuần|Weekly limit)/i
    );
    const weekly = parseUsageSection(
      bodyText,
      /(Hạn mức hằng tuần|Weekly limit)/i,
      null
    );

    if (!current && !weekly) return null;
    return {
      account_email: extractGoogleEmail(),
      five_hour_percent: current ? current.percent : null,
      five_hour_reset_text: current ? current.resetText : "",
      seven_day_percent: weekly ? weekly.percent : null,
      seven_day_reset_text: weekly ? weekly.resetText : "",
      auth_user_index: extractAuthUserIndex(),
      plan_name: planName(),
      surface: detectBrowserName()
    };
  }

  // Label directly under the account name in the bottom-left sidebar (e.g. "Plus", "Pro", "Ultra").
  // Never read badges inside <main> or next to "Hạn mức sử dụng": Google shows a "PRO" pill there even for Plus plans.
  function planName() {
    const direct = document.querySelector(".mavatar-tier-label");
    if (direct) {
      const t = (direct.textContent || "").replace(/\s+/g, " ").trim();
      if (t && t.length <= 24) return t;
    }
    return null;
  }

  function extractAuthUserIndex() {
    const m = location.pathname.match(/^\/u\/(\d+)(?:\/|$)/);
    return m ? m[1] : null;
  }

  function isUsagePath() {
    return /^\/(?:u\/\d+\/)?usage(?:\/|$)/.test(location.pathname);
  }

  if (isUsagePath()) {
    let lastUsageSig = "";
    let attempts = 0;
    const openedAt = Date.now();

    const stopScraping = () => {
      if (pollTimer) {
        clearInterval(pollTimer);
        pollTimer = null;
      }
      if (obs) {
        obs.disconnect();
        obs = null;
      }
    };

    const tryScrapeAndSend = () => {
      attempts++;
      const scraped = scrapeUsagePageDom();
      if (scraped) {
        // While the page is still filling in, a limit that is not there yet is not a missing one.
        scraped.limits_complete =
          (scraped.five_hour_percent !== null && scraped.seven_day_percent !== null) || Date.now() - openedAt > 6000;
        const sig = JSON.stringify([
          scraped.limits_complete,
          scraped.plan_name,
          scraped.five_hour_percent,
          scraped.five_hour_reset_text,
          scraped.seven_day_percent,
          scraped.seven_day_reset_text,
          scraped.account_email
        ]);
        if (sig !== lastUsageSig) {
          lastUsageSig = sig;
          try {
            chrome.runtime.sendMessage({ type: "GEMINI_REAL_USAGE", payload: scraped });
          } catch (_) {}
          if (!isTopWindow && window.parent && window.parent !== window) {
            try {
              window.parent.postMessage({ type: "UF_REAL_USAGE_SYNCED" }, "https://gemini.google.com");
            } catch (_) {}
          }
        }
        if (scraped.limits_complete && (!isTopWindow || location.search.includes("uf_bg=1"))) {
          stopScraping();
        }
        return true;
      }
      return false;
    };

    let pollTimer = setInterval(() => {
      tryScrapeAndSend();
      if (attempts >= 30) stopScraping();
    }, 500);

    let obs = new MutationObserver(() => {
      tryScrapeAndSend();
    });
    if (document.body) {
      obs.observe(document.body, { childList: true, subtree: true, characterData: true });
    }
    tryScrapeAndSend();

    if (!isTopWindow || location.search.includes("uf_bg=1")) {
      return;
    }
  }

  if (!isTopWindow) {
    return;
  }

  // =========================================================================
  // Silent /usage Sync via same-origin hidden <iframe> (zero visible tab popups)
  // =========================================================================
  const HIDDEN_IFRAME_ID = "uf-hidden-usage-frame";
  let hiddenIframeTimer = null;

  function removeHiddenUsageIframe() {
    if (hiddenIframeTimer) {
      clearTimeout(hiddenIframeTimer);
      hiddenIframeTimer = null;
    }
    const existing = document.getElementById(HIDDEN_IFRAME_ID);
    if (existing) {
      try { existing.src = "about:blank"; } catch (_) {}
      existing.remove();
    }
  }

  function runHiddenUsageIframeSync(authUserIndex = null) {
    if (isUsagePath() || !isTopWindow) return false;
    removeHiddenUsageIframe();
    try {
      const idx =
        authUserIndex !== null && authUserIndex !== undefined && String(authUserIndex).trim() !== ""
          ? String(authUserIndex).trim()
          : extractAuthUserIndex();
      const src =
        idx !== null
          ? `https://gemini.google.com/u/${encodeURIComponent(idx)}/usage?uf_bg=1`
          : "https://gemini.google.com/usage?uf_bg=1";
      const iframe = document.createElement("iframe");
      iframe.id = HIDDEN_IFRAME_ID;
      iframe.src = src;
      iframe.tabIndex = -1;
      iframe.setAttribute("aria-hidden", "true");
      iframe.style.cssText =
        "position:fixed;width:0;height:0;opacity:0;pointer-events:none;border:0;left:-9999px;top:-9999px;";
      (document.body || document.documentElement).appendChild(iframe);
      hiddenIframeTimer = setTimeout(removeHiddenUsageIframe, 12_000);
      return true;
    } catch (_) {
      return false;
    }
  }

  window.addEventListener("message", (event) => {
    if (event.origin !== "https://gemini.google.com") return;
    if (event.data && event.data.type === "UF_REAL_USAGE_SYNCED") {
      removeHiddenUsageIframe();
    }
  });

  try {
    chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
      if (msg && msg.type === "UF_SYNC_USAGE_IFRAME") {
        if (isUsagePath()) {
          sendResponse({ ok: false, reason: "on_usage_page" });
          return false;
        }
        const ok = runHiddenUsageIframeSync(msg.authUserIndex ?? null);
        sendResponse({ ok, method: "hidden_iframe" });
        return false;
      }
      return false;
    });
  } catch (_) {}

  function triggerBackgroundUsageSync(force = false) {
    if (isUsagePath()) return;
    try {
      chrome.runtime.sendMessage({
        type: "GEMINI_TRIGGER_USAGE_SYNC",
        force,
        authUserIndex: extractAuthUserIndex(),
        accountEmail: extractGoogleEmail(),
        planName: planName()
      });
    } catch (_) {}
  }

  // =========================================================================
  // Prompt, Model & Effort Capture on gemini.google.com/app/*
  // =========================================================================
  const MATERIAL_ICON_LIGATURE_RE =
    /\b(?:keyboard_arrow_down|keyboard_arrow_up|arrow_drop_down|arrow_drop_up|expand_more|expand_less|unfold_more|chevron_right|chevron_left|check|auto_awesome|spark|sparkles)\b/gi;

  function cleanDomLabel(el) {
    if (!el) return "";
    let raw = "";
    try {
      const clone = el.cloneNode(true);
      const icons = clone.querySelectorAll(
        'mat-icon, .material-icons, .google-symbols, .material-symbols-outlined, .material-symbols-rounded, svg, [aria-hidden="true"]'
      );
      for (const icon of icons) icon.remove();
      raw = clone.innerText || clone.textContent || "";
    } catch (_) {
      raw = el.innerText || el.textContent || "";
    }
    return raw
      .normalize("NFC")
      .replace(MATERIAL_ICON_LIGATURE_RE, " ")
      .replace(/\s+/g, " ")
      .trim();
  }

  function parseModelAndEffortText(rawText, activeTools = []) {
    const text = (rawText || "")
      .normalize("NFC")
      .replace(MATERIAL_ICON_LIGATURE_RE, " ")
      .replace(/\s+/g, " ")
      .trim();
    const toolsJoined = (activeTools || [])
      .map((t) => String(t || "").normalize("NFC").replace(MATERIAL_ICON_LIGATURE_RE, " "))
      .join(" ")
      .replace(/\s+/g, " ")
      .trim();
    if (!text && !toolsJoined) {
      return { model: "Gemini Web", effort: "Auto" };
    }

    const combined = `${text} ${toolsJoined}`.trim();
    let effort = "Auto";

    if (/deep\s*research|nghiên\s*cứu\s*sâu/i.test(combined)) {
      effort = "Deep Research";
    } else if (/(?:^|[\s(/-])(?:max|tối\s*đa)(?:$|[\s)/-])/i.test(combined)) {
      effort = "Max";
    } else if (/(?:^|[\s(/-])(?:high|cao)(?:$|[\s)/-])/i.test(combined)) {
      effort = "High";
    } else if (/(?:^|[\s(/-])(?:medium|med|trung\s*bình)(?:$|[\s)/-])/i.test(combined)) {
      effort = "Medium";
    } else if (/(?:^|[\s(/-])(?:low|thấp)(?:$|[\s)/-])/i.test(combined)) {
      effort = "Low";
    } else if (/thinking|tư\s*duy|suy\s*luận/i.test(combined)) {
      effort = "Thinking";
    } else if (/(?:^|[\s(/-])pro(?:$|[\s)/-])/i.test(combined)) {
      effort = "Pro";
    } else if (/(?:^|[\s(/-])(?:fast|flash|nhanh)(?:$|[\s)/-])/i.test(combined)) {
      effort = "Fast";
    }

    if (!text) {
      return { model: effort !== "Auto" ? `Gemini ${effort}` : "Gemini Web", effort };
    }

    // Strip trailing explicit effort tier from model display name (e.g. "Neon Cao" -> "Neon")
    let baseModel = text
      .replace(
        /(?:\s*[-–(]\s*|\s+)(?:max|high|medium|med|low|tối\s*đa|cao|trung\s*bình|thấp)\s*\)?$/i,
        ""
      )
      .replace(/\s+/g, " ")
      .trim();

    if (!baseModel) {
      baseModel = text;
    }

    // Normalize pure Vietnamese mode labels into clean English model labels
    if (/^(?:tư\s*duy|suy\s*luận)$/i.test(baseModel)) {
      return { model: "Gemini Thinking", effort: effort === "Auto" ? "Thinking" : effort };
    }
    if (/^nhanh$/i.test(baseModel)) {
      return { model: "Gemini Fast", effort: effort === "Auto" ? "Fast" : effort };
    }
    if (/^nghiên\s*cứu\s*sâu$/i.test(baseModel)) {
      return { model: "Gemini Deep Research", effort: "Deep Research" };
    }

    const model = /gemini/i.test(baseModel) ? baseModel : `Gemini ${baseModel}`;
    if (effort === "Auto" && !/^gemini(?:\s+web)?$/i.test(model)) {
      effort = "Low";
    }
    return { model, effort };
  }

  function extractActiveToolChips() {
    const tools = [];
    const chipSelectors = [
      '.input-area-container [aria-pressed="true"]',
      'mat-button-toggle[aria-pressed="true"]',
      'mat-chip-option[aria-selected="true"]',
      '.toolbox-drawer-item-button[aria-pressed="true"]',
      '.toolbox-drawer-item-button.selected',
      'button.tool-chip[aria-pressed="true"]',
      'button[data-test-id*="tool" i][aria-pressed="true"]'
    ];
    for (const sel of chipSelectors) {
      const els = document.querySelectorAll(sel);
      for (const el of els) {
        const label =
          cleanDomLabel(el) ||
          (el.getAttribute("aria-label") || "")
            .normalize("NFC")
            .replace(MATERIAL_ICON_LIGATURE_RE, " ")
            .replace(/\s+/g, " ")
            .trim();
        if (label) tools.push(label);
      }
    }
    return tools;
  }

  function extractModelAndEffort() {
    const selectors = [
      '[data-test-id="bard-mode-menu-button"]',
      "bard-mode-switcher button",
      "button.input-area-switch",
      '[data-test-id="model-selector"]',
      'button[aria-label*="model" i]',
      'button[aria-label*="mô hình" i]',
      'button[aria-label*="mode" i]',
      'button[aria-label*="chế độ" i]',
      ".logo-pill-btn",
      ".model-selector-button"
    ];
    let rawText = "";
    for (const sel of selectors) {
      const el = document.querySelector(sel);
      if (!el) continue;
      const txt = cleanDomLabel(el);
      if (txt) {
        rawText = txt;
        break;
      }
      const aria = (el.getAttribute("aria-label") || "")
        .normalize("NFC")
        .replace(MATERIAL_ICON_LIGATURE_RE, " ")
        .replace(/^(?:choose|select|switch|chọn|đổi)\s+(?:model|mode|mô\s*hình|chế\s*độ)\s*[:,-]?\s*/i, "")
        .replace(/\s+/g, " ")
        .trim();
      if (aria) {
        rawText = aria;
        break;
      }
    }

    const activeTools = extractActiveToolChips();
    return parseModelAndEffortText(rawText, activeTools);
  }

  function isJunkConversationTitle(title) {
    if (!title || typeof title !== "string") return true;
    const cleaned = title.replace(/\s+/g, " ").trim();
    if (!cleaned) return true;
    return /^(?:google\s+)?gemini$|^cách sử dụng$|^mức sử dụng$|^hạn mức$|^usage(?:\s+limit)?$|^google one$/i.test(
      cleaned
    );
  }

  function extractConversationMeta() {
    if (isUsagePath()) {
      return { conversationId: null, conversationTitle: null };
    }
    const match = location.pathname.match(/\/(?:app|gem\/[^/]+|notebook\/[^/]+)\/([a-zA-Z0-9_-]+)/);
    const conversationId = match ? match[1] : null;

    let title = "";
    const titleSelectors = [
      '[data-test-id="conversation"].selected',
      ".conversation.selected",
      'a[aria-current="page"]',
      '[data-test-id="conversation-title"]',
      ".conversation-title"
    ];
    for (const sel of titleSelectors) {
      const el = document.querySelector(sel);
      if (el && el.innerText) {
        const candidate = el.innerText.replace(/\s+/g, " ").trim();
        if (!isJunkConversationTitle(candidate)) {
          title = candidate;
          break;
        }
      }
    }
    if (!title && document.title) {
      const candidate = document.title.replace(/\s*[-–|]\s*(?:Google\s+)?Gemini\s*$/i, "").trim();
      if (!isJunkConversationTitle(candidate)) {
        title = candidate;
      }
    }
    return { conversationId, conversationTitle: title || null };
  }

  function readPromptText() {
    const editors = document.querySelectorAll(
      'rich-textarea .ql-editor, .ql-editor[contenteditable="true"], textarea, [role="textbox"][contenteditable="true"]'
    );
    for (const ed of editors) {
      const txt =
        typeof ed.value === "string" ? ed.value : ed.innerText || ed.textContent || "";
      const cleaned = txt.replace(/\u200B/g, "").trim();
      if (cleaned) return cleaned;
    }
    return "";
  }

  function detectRateLimitBanner() {
    const alerts = document.querySelectorAll('[role="alert"], .quota-warning, .rate-limit-banner');
    for (const el of alerts) {
      const txt = (el.innerText || "").trim();
      if (!txt) continue;
      if (/limit|quota|giới hạn|hết lượt|try again later|thử lại sau/i.test(txt)) {
        return { limitHit: true, limitMessage: txt.slice(0, 240) };
      }
    }
    return { limitHit: false, limitMessage: null };
  }

  function collectPageMeta() {
    const email = extractGoogleEmail();
    const { model, effort } = extractModelAndEffort();
    const { conversationId, conversationTitle } = extractConversationMeta();
    const { limitHit, limitMessage } = detectRateLimitBanner();

    return {
      provider: "Gemini",
      account_email: email,
      account_label: email ? `Google One (${email})` : "Gemini Web (Google One)",
      model,
      effort,
      conversation_id: conversationId,
      conversation_title: conversationTitle,
      surface: detectBrowserName(),
      limit_hit: limitHit,
      limit_message: limitMessage
    };
  }

  function emitPromptEvent(explicitPrompt) {
    const prompt = (explicitPrompt || readPromptText()).trim();
    if (!prompt) return;

    const now = Date.now();
    const dedupKey = `${location.pathname}::${prompt.slice(0, 120)}`;
    if (dedupKey === lastSentKey && now - lastSentAt < 2500) {
      return;
    }
    lastSentKey = dedupKey;
    lastSentAt = now;

    const meta = collectPageMeta();
    const payload = {
      ...meta,
      scope: "Google One / Web",
      prompt_content: prompt.slice(0, 280),
      is_limit_followup: false
    };

    // A new chat gets its /app/<id> address a moment after sending; without it the title can never be fixed.
    const send = () => {
      const open = extractConversationMeta();
      if (!open.conversationId && Date.now() - now < 8000) {
        setTimeout(send, 700);
        return;
      }
      payload.conversation_id = open.conversationId;
      payload.conversation_title = open.conversationTitle || prompt.slice(0, 60);
      payload.project_name = window.__ufConversation.project("Gemini") || null;
      try {
        chrome.runtime.sendMessage({ type: "GEMINI_PROMPT_EVENT", payload });
      } catch (_) {}
    };
    send();

    // Fetch real % update silently (fetch first, fallback to auto-closing background tab)
    setTimeout(() => triggerBackgroundUsageSync(false), 4500);

    setTimeout(() => {
      const postLimit = detectRateLimitBanner();
      if (postLimit.limitHit && !meta.limit_hit) {
        try {
          chrome.runtime.sendMessage({
            type: "GEMINI_PROMPT_EVENT",
            payload: {
              ...payload,
              scope: "Google One Limit",
              limit_hit: true,
              limit_message: postLimit.limitMessage,
              is_limit_followup: true
            }
          });
        } catch (_) {}
      }
    }, 3500);
  }

  window.__ufConversation.watch("Gemini", () => {
    const { conversationId, conversationTitle } = extractConversationMeta();
    return { id: conversationId, title: conversationTitle };
  });

  function sendHeartbeat() {
    if (isUsagePath()) return;
    const meta = collectPageMeta();
    try {
      chrome.runtime.sendMessage({
        type: "GEMINI_SYNC_HEARTBEAT",
        payload: {
          ...meta,
          scope: "Sync",
          prompt_content: null
        }
      });
    } catch (_) {}
  }

  document.addEventListener(
    "keydown",
    (e) => {
      if (e.key !== "Enter" || e.shiftKey || e.isComposing) return;
      const target = e.target;
      if (!target) return;
      const inEditor =
        target.closest &&
        target.closest('rich-textarea, .ql-editor, [role="textbox"], textarea');
      if (!inEditor) return;
      const text = readPromptText();
      if (text) emitPromptEvent(text);
    },
    true
  );

  document.addEventListener(
    "click",
    (e) => {
      const btn =
        e.target &&
        e.target.closest &&
        e.target.closest(
          'button.send-button, button[aria-label*="Send" i], button[aria-label*="Gửi" i], button[mattooltip*="Send" i], button[data-test-id="send-button"]'
        );
      if (!btn || btn.disabled) return;
      const text = readPromptText();
      if (text) emitPromptEvent(text);
    },
    true
  );

  setTimeout(() => {
    sendHeartbeat();
    triggerBackgroundUsageSync(false);
  }, 2000);
  setInterval(() => {
    if (document.visibilityState === "visible") {
      sendHeartbeat();
    }
  }, 180_000);
  setInterval(() => {
    if (document.visibilityState === "visible") {
      triggerBackgroundUsageSync(false);
    }
  }, 15 * 60_000);

  // =========================================================================
  // Draggable Floating Mini-Overlay Widget (Shadow DOM)
  // =========================================================================
  const HOST_ID = "uf-gemini-overlay-host";
  let overlayState = {
    showOverlay: true,
    overlayCollapsed: false,
    overlayPosition: null,
    accountUsage: {},
    activeAccountKey: "default",
    lastSyncOk: null
  };

  let hostEl = null;
  let shadowRoot = null;
  let isDragging = false;
  let dragOffset = { x: 0, y: 0 };

  function detectDarkTheme() {
    const body = document.body;
    const docEl = document.documentElement;
    if (body) {
      if (body.classList.contains("dark-theme") || body.classList.contains("dark_theme")) {
        return true;
      }
      if (body.classList.contains("light-theme") || body.classList.contains("light_theme")) {
        return false;
      }
    }
    if (docEl) {
      const themeAttr = docEl.getAttribute("data-theme") || docEl.getAttribute("data-color-scheme");
      if (themeAttr === "dark") return true;
      if (themeAttr === "light") return false;
      if (docEl.classList.contains("dark-theme")) return true;
    }
    const targetEl = body || docEl;
    if (targetEl) {
      const bg = getComputedStyle(targetEl).backgroundColor;
      const m = bg && bg.match(/rgba?\((\d+),\s*(\d+),\s*(\d+)(?:,\s*([\d.]+))?\)/);
      if (m) {
        const alpha = m[4] === undefined ? 1 : parseFloat(m[4]);
        if (alpha > 0.1) {
          const lum = (0.299 * Number(m[1]) + 0.587 * Number(m[2]) + 0.114 * Number(m[3])) / 255;
          return lum < 0.5;
        }
      }
    }
    return Boolean(window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
  }

  function clampPosition(left, top) {
    if (!hostEl) return { left, top };
    const rect = hostEl.getBoundingClientRect();
    const width = rect.width || (overlayState.overlayCollapsed ? 190 : 254);
    const height = rect.height || (overlayState.overlayCollapsed ? 36 : 150);
    const maxLeft = Math.max(8, window.innerWidth - width - 8);
    const maxTop = Math.max(8, window.innerHeight - height - 8);
    return {
      left: Math.round(Math.max(8, Math.min(maxLeft, left))),
      top: Math.round(Math.max(8, Math.min(maxTop, top)))
    };
  }

  function applyHostPosition() {
    if (!hostEl) return;
    if (
      overlayState.overlayPosition &&
      typeof overlayState.overlayPosition.left === "number" &&
      typeof overlayState.overlayPosition.top === "number"
    ) {
      const clamped = clampPosition(
        overlayState.overlayPosition.left,
        overlayState.overlayPosition.top
      );
      hostEl.style.left = `${clamped.left}px`;
      hostEl.style.top = `${clamped.top}px`;
      hostEl.style.right = "auto";
    } else {
      hostEl.style.left = "auto";
      hostEl.style.right = "20px";
      hostEl.style.top = "74px";
    }
  }

  function buildOverlayStyles() {
    return `
      :host {
        all: initial;
        position: fixed;
        z-index: 2147483640;
        font-family: "Google Sans", "Segoe UI", system-ui, -apple-system, sans-serif;
        user-select: none;
      }
      .uf-card {
        width: 256px;
        border-radius: 14px;
        padding: 10px 12px;
        box-sizing: border-box;
        backdrop-filter: blur(12px);
        -webkit-backdrop-filter: blur(12px);
        transition: background-color 0.2s ease, border-color 0.2s ease, color 0.2s ease;
        font-size: 12px;
        line-height: 1.35;
      }
      .uf-card.collapsed {
        width: auto;
        min-width: 186px;
        padding: 6px 10px;
        border-radius: 999px;
      }
      .uf-card.light {
        background: rgba(255, 255, 255, 0.92);
        color: #1f2937;
        border: 1px solid rgba(15, 23, 42, 0.12);
        box-shadow: 0 8px 24px rgba(15, 23, 42, 0.12);
      }
      .uf-card.dark {
        background: rgba(30, 31, 34, 0.92);
        color: #e5e7eb;
        border: 1px solid rgba(255, 255, 255, 0.12);
        box-shadow: 0 8px 24px rgba(0, 0, 0, 0.45);
      }
      .uf-header {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 6px;
        cursor: grab;
        margin-bottom: 8px;
      }
      .uf-card.collapsed .uf-header {
        margin-bottom: 0;
      }
      .uf-header:active {
        cursor: grabbing;
      }
      .uf-brand {
        display: flex;
        align-items: center;
        gap: 6px;
        font-weight: 700;
        font-size: 11.5px;
      }
      .uf-dot {
        width: 7px;
        height: 7px;
        border-radius: 50%;
        flex-shrink: 0;
      }
      .uf-dot.ok { background: #22c55e; }
      .uf-dot.err { background: #ef4444; }
      .uf-dot.idle { background: #9ca3af; }
      .uf-tier {
        font-size: 10px;
        font-weight: 600;
        padding: 1px 6px;
        border-radius: 999px;
      }
      .light .uf-tier {
        background: rgba(5, 150, 105, 0.12);
        color: #047857;
      }
      .dark .uf-tier {
        background: rgba(52, 211, 153, 0.16);
        color: #6ee7b7;
      }
      .uf-toggle {
        border: none;
        background: transparent;
        color: inherit;
        opacity: 0.7;
        cursor: pointer;
        font-size: 14px;
        line-height: 1;
        padding: 2px 5px;
        border-radius: 6px;
      }
      .uf-toggle:hover {
        opacity: 1;
        background: rgba(128, 128, 128, 0.16);
      }
      .uf-metric {
        margin-bottom: 7px;
      }
      .uf-row {
        display: flex;
        align-items: baseline;
        justify-content: space-between;
        gap: 6px;
        margin-bottom: 3px;
      }
      .uf-label {
        font-weight: 600;
        font-size: 11px;
      }
      .uf-val {
        font-variant-numeric: tabular-nums;
        font-weight: 700;
        font-size: 11px;
      }
      .uf-reset {
        font-size: 10px;
        opacity: 0.75;
        font-variant-numeric: tabular-nums;
        max-width: 155px;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      .uf-bar-bg {
        height: 6px;
        border-radius: 999px;
        overflow: hidden;
      }
      .light .uf-bar-bg { background: rgba(15, 23, 42, 0.08); }
      .dark .uf-bar-bg { background: rgba(255, 255, 255, 0.1); }
      .uf-bar-fill {
        height: 100%;
        border-radius: 999px;
        transition: width 0.25s ease;
      }
      .lvl-green { background: #16a34a; }
      .lvl-amber { background: #d97706; }
      .lvl-red { background: #dc2626; }
      .text-green { color: #16a34a; }
      .text-amber { color: #d97706; }
      .text-red { color: #dc2626; }
      .dark .text-green { color: #4ade80; }
      .dark .text-amber { color: #fbbf24; }
      .dark .text-red { color: #f87171; }
      .uf-footer {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 6px;
        font-size: 10.5px;
        opacity: 0.78;
        padding-top: 5px;
        border-top: 1px solid rgba(128, 128, 128, 0.16);
      }
      .uf-acct {
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
        max-width: 145px;
      }
      .uf-link {
        color: #059669;
        font-weight: 600;
        text-decoration: none;
        cursor: pointer;
        border: none;
        background: transparent;
        padding: 0;
        font-size: 10.5px;
      }
      .dark .uf-link { color: #34d399; }
      .uf-link:hover { text-decoration: underline; }
      .uf-pill-text {
        font-size: 11px;
        font-weight: 600;
        font-variant-numeric: tabular-nums;
        white-space: nowrap;
      }
    `;
  }

  function getActiveStats() {
    const email = extractGoogleEmail();
    const key = email
      ? UFUsageMath.normalizeAccountKey(email)
      : overlayState.activeAccountKey || "default";
    const entry =
      overlayState.accountUsage && overlayState.accountUsage[key]
        ? overlayState.accountUsage[key]
        : null;
    const stats = UFUsageMath.computeWindowStats(entry, Date.now());
    return {
      key,
      email: email || (entry && entry.email) || null,
      stats
    };
  }

  function ensureOverlayHost() {
    if (hostEl && document.documentElement.contains(hostEl)) return;
    const existing = document.getElementById(HOST_ID);
    if (existing) existing.remove();

    hostEl = document.createElement("div");
    hostEl.id = HOST_ID;
    shadowRoot = hostEl.attachShadow({ mode: "open" });

    const style = document.createElement("style");
    style.textContent = buildOverlayStyles();
    const container = document.createElement("div");
    container.id = "uf-root";
    shadowRoot.appendChild(style);
    shadowRoot.appendChild(container);

    shadowRoot.addEventListener("pointerdown", (e) => {
      const target = e.target;
      if (target && target.closest && (target.closest(".uf-toggle") || target.closest(".uf-link"))) {
        return;
      }
      const header = target && target.closest && target.closest(".uf-header");
      if (!header || !hostEl) return;
      isDragging = true;
      const rect = hostEl.getBoundingClientRect();
      dragOffset = { x: e.clientX - rect.left, y: e.clientY - rect.top };
      try {
        header.setPointerCapture(e.pointerId);
      } catch (_) {}
      e.preventDefault();
    });

    window.addEventListener("pointermove", (e) => {
      if (!isDragging || !hostEl) return;
      const next = clampPosition(e.clientX - dragOffset.x, e.clientY - dragOffset.y);
      hostEl.style.left = `${next.left}px`;
      hostEl.style.top = `${next.top}px`;
      hostEl.style.right = "auto";
    });

    window.addEventListener("pointerup", () => {
      if (!isDragging || !hostEl) return;
      isDragging = false;
      const rect = hostEl.getBoundingClientRect();
      const pos = clampPosition(rect.left, rect.top);
      overlayState.overlayPosition = pos;
      chrome.storage.local.set({ overlayPosition: pos });
    });

    shadowRoot.addEventListener("click", (e) => {
      const syncBtn = e.target && e.target.closest && e.target.closest("#uf-sync-real");
      if (syncBtn) {
        triggerBackgroundUsageSync(true);
        return;
      }
      const btn = e.target && e.target.closest && e.target.closest(".uf-toggle");
      if (!btn) return;
      const nextCollapsed = !overlayState.overlayCollapsed;
      overlayState.overlayCollapsed = nextCollapsed;
      chrome.storage.local.set({ overlayCollapsed: nextCollapsed });
      renderOverlay();
      applyHostPosition();
    });

    (document.body || document.documentElement).appendChild(hostEl);
    applyHostPosition();
  }

  function removeOverlayHost() {
    if (hostEl) {
      hostEl.remove();
      hostEl = null;
      shadowRoot = null;
    }
  }

  function renderOverlay() {
    if (!overlayState.showOverlay) {
      removeOverlayHost();
      return;
    }
    ensureOverlayHost();
    if (!shadowRoot) return;
    const root = shadowRoot.getElementById("uf-root");
    if (!root) return;

    const isDark = detectDarkTheme();
    const themeClass = isDark ? "dark" : "light";
    const { email, stats } = getActiveStats();

    const pct5hText = UFUsageMath.formatPercent(stats.five_hour_percent);
    const pct7dText = UFUsageMath.formatPercent(stats.seven_day_percent);
    const lvl5h = UFUsageMath.getStatusLevel(stats.five_hour_percent);
    const lvl7d = UFUsageMath.getStatusLevel(stats.seven_day_percent);
    const w5h = typeof stats.five_hour_percent === "number" ? Math.min(100, stats.five_hour_percent) : 0;
    const w7d = typeof stats.seven_day_percent === "number" ? Math.min(100, stats.seven_day_percent) : 0;

    const reset5h = UFUsageMath.escapeHtml(stats.five_hour_reset_text || "Chưa đồng bộ /usage");
    const reset7d = UFUsageMath.escapeHtml(stats.seven_day_reset_text || "Chưa đồng bộ /usage");

    const dotClass =
      overlayState.lastSyncOk === true
        ? "ok"
        : overlayState.lastSyncOk === false
          ? "err"
          : "idle";

    if (overlayState.overlayCollapsed) {
      root.innerHTML = `
        <div class="uf-card collapsed ${themeClass}">
          <div class="uf-header" title="Kéo để di chuyển">
            <span class="uf-dot ${dotClass}"></span>
            <span class="uf-pill-text">
              5h <span class="text-${lvl5h}">${pct5hText}</span> · 7d <span class="text-${lvl7d}">${pct7dText}</span>
            </span>
            <button class="uf-toggle" type="button" title="Mở rộng">+</button>
          </div>
        </div>
      `;
      return;
    }

    const acctLabel = UFUsageMath.escapeHtml(email || "Gemini Web");
    const hasReal = typeof stats.five_hour_percent === "number" || typeof stats.seven_day_percent === "number";

    root.innerHTML = `
      <div class="uf-card ${themeClass}">
        <div class="uf-header" title="Kéo để di chuyển">
          <div class="uf-brand">
            <span class="uf-dot ${dotClass}"></span>
            <span>Gemini Usage</span>
          </div>
          <div style="display:flex;align-items:center;gap:4px;">
            <span class="uf-tier">${hasReal ? "Thực tế" : "Chờ /usage"}</span>
            <button class="uf-toggle" type="button" title="Thu gọn">−</button>
          </div>
        </div>

        <div class="uf-metric">
          <div class="uf-row">
            <span class="uf-label">5h <span class="text-${lvl5h} uf-val">${pct5hText}</span> <span class="uf-reset">(${stats.prompt_count_5h} lượt)</span></span>
            <span class="uf-reset" title="${reset5h}">${reset5h}</span>
          </div>
          <div class="uf-bar-bg">
            <div class="uf-bar-fill lvl-${lvl5h}" style="width:${w5h}%"></div>
          </div>
        </div>

        <div class="uf-metric">
          <div class="uf-row">
            <span class="uf-label">7d <span class="text-${lvl7d} uf-val">${pct7dText}</span> <span class="uf-reset">(${stats.prompt_count_7d} lượt)</span></span>
            <span class="uf-reset" title="${reset7d}">${reset7d}</span>
          </div>
          <div class="uf-bar-bg">
            <div class="uf-bar-fill lvl-${lvl7d}" style="width:${w7d}%"></div>
          </div>
        </div>

        <div class="uf-footer">
          <span class="uf-acct" title="${acctLabel}">${acctLabel}</span>
          <button id="uf-sync-real" class="uf-link" type="button" title="Đọc % mới nhất từ gemini.google.com/usage">↻ Đồng bộ</button>
        </div>
      </div>
    `;
  }

  async function initOverlay() {
    const data = await chrome.storage.local.get([
      "showOverlay",
      "overlayCollapsed",
      "overlayPosition",
      "accountUsage",
      "activeAccountKey",
      "lastSyncOk"
    ]);
    overlayState = {
      showOverlay: data.showOverlay !== false,
      overlayCollapsed: Boolean(data.overlayCollapsed),
      overlayPosition: data.overlayPosition || null,
      accountUsage: data.accountUsage || {},
      activeAccountKey: data.activeAccountKey || "default",
      lastSyncOk: typeof data.lastSyncOk === "boolean" ? data.lastSyncOk : null
    };
    renderOverlay();
  }

  chrome.storage.onChanged.addListener((changes, areaName) => {
    if (areaName !== "local") return;
    let shouldRender = false;
    let shouldReposition = false;

    if (changes.showOverlay) {
      overlayState.showOverlay = changes.showOverlay.newValue !== false;
      shouldRender = true;
    }
    if (changes.overlayCollapsed) {
      overlayState.overlayCollapsed = Boolean(changes.overlayCollapsed.newValue);
      shouldRender = true;
    }
    if (changes.overlayPosition) {
      overlayState.overlayPosition = changes.overlayPosition.newValue || null;
      shouldReposition = true;
    }
    if (changes.accountUsage) {
      overlayState.accountUsage = changes.accountUsage.newValue || {};
      shouldRender = true;
    }
    if (changes.activeAccountKey) {
      overlayState.activeAccountKey = changes.activeAccountKey.newValue || "default";
      shouldRender = true;
    }
    if (changes.lastSyncOk) {
      overlayState.lastSyncOk = changes.lastSyncOk.newValue;
      shouldRender = true;
    }

    if (shouldRender) renderOverlay();
    if (shouldReposition) applyHostPosition();
  });

  const themeObserver = new MutationObserver(() => {
    if (overlayState.showOverlay) renderOverlay();
  });
  if (document.body) {
    themeObserver.observe(document.body, { attributes: true, attributeFilter: ["class", "style", "data-theme"] });
  }
  if (document.documentElement) {
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["class", "style", "data-theme", "data-color-scheme"]
    });
  }
  if (window.matchMedia) {
    try {
      window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
        if (overlayState.showOverlay) renderOverlay();
      });
    } catch (_) {}
  }

  window.addEventListener("resize", () => {
    if (overlayState.showOverlay) applyHostPosition();
  });

  setInterval(() => {
    if (document.visibilityState === "visible" && overlayState.showOverlay && !isDragging) {
      renderOverlay();
    }
  }, 30_000);

  initOverlay();
})();
