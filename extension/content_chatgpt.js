// Usage Follow — ChatGPT Web prompt capture (chatgpt.com).
// Sends only: prompt text (truncated), conversation id/title, model label. Data goes to the
// local Usage Follow app (127.0.0.1) via the background service worker, nowhere else.
(function () {
  if (window.top !== window) return;
  if (window.__ufChatgptLoaded) return;
  window.__ufChatgptLoaded = true;

  // Verified on chatgpt.com (vi UI, 2026-12): editor is a ProseMirror div[role=textbox] without an id;
  // the send button is <button type="submit" aria-label="Gửi"> inside the composer <form>.
  const EDITOR_SEL = '#prompt-textarea, .ProseMirror[contenteditable="true"], [role="textbox"][contenteditable="true"], textarea[name="prompt-textarea"]';
  const SEND_SEL = 'button[data-testid="send-button"], form button[type="submit"], button[aria-label*="Send" i], button[aria-label*="Gửi" i]';
  let lastSentAt = 0;
  let lastSentText = "";

  function readPrompt() {
    const el = document.querySelector(EDITOR_SEL);
    if (!el) return "";
    const raw = "value" in el && typeof el.value === "string" && el.value ? el.value : el.innerText || el.textContent || "";
    return raw.replace(/ /g, " ").trim();
  }

  function conversationId() {
    const m = location.pathname.match(/\/c\/([0-9a-f-]{8,})/i);
    return m ? m[1] : null;
  }

  function conversationTitle() {
    const t = (document.title || "").replace(/\s*[-|·]\s*ChatGPT\s*$/i, "").trim();
    if (!t || /^chatgpt$/i.test(t)) return "";
    return t.slice(0, 120);
  }

  function modelLabel() {
    const btn = document.querySelector('[data-testid="model-switcher-dropdown-button"], button[aria-label*="Model selector" i]');
    const txt = btn ? (btn.innerText || btn.getAttribute("aria-label") || "").replace(/\s+/g, " ").trim() : "";
    return txt ? txt.replace(/^model selector,?\s*(current model is)?\s*/i, "").slice(0, 60) : "ChatGPT";
  }

  function emit(text) {
    const now = Date.now();
    if (!text) return;
    if (text === lastSentText && now - lastSentAt < 8000) return; // Enter + click double-fire
    lastSentText = text;
    lastSentAt = now;
    // New chats only get their /c/<id> URL a moment after sending, and the real title (if any)
    // later still. Wait up to ~6 s for the id, then send; fall back to the prompt as a provisional title.
    const startedAt = Date.now();
    const isNewChat = !conversationId(); // the tab title still belongs to the previous page
    const trySend = () => {
      const id = conversationId();
      if (!id && Date.now() - startedAt < 6000) {
        setTimeout(trySend, 700);
        return;
      }
      const title = (!isNewChat && conversationTitle()) || (text.length > 60 ? text.slice(0, 60) + "…" : text);
      try {
        chrome.runtime.sendMessage({
          type: "CHATGPT_PROMPT_EVENT",
          payload: {
            provider: "ChatGPT",
            model: modelLabel(),
            conversation_id: id,
            conversation_title: title,
            project_name: window.__ufConversation.project("ChatGPT") || null,
            prompt_content: text.slice(0, 280),
            surface: "Web (ChatGPT)",
            scope: "ChatGPT Web"
          }
        });
      } catch (_) {}
    };
    setTimeout(trySend, 700);
  }

  window.__ufConversation.watch("ChatGPT", () => ({ id: conversationId(), title: conversationTitle() }));

  document.addEventListener(
    "keydown",
    (e) => {
      if (e.key !== "Enter" || e.shiftKey || e.isComposing) return;
      const t = e.target;
      if (!t || !t.closest || !t.closest(EDITOR_SEL)) return;
      emit(readPrompt());
    },
    true
  );

  // Composer form submit (covers Enter and the send button in layouts where neither above matches).
  document.addEventListener(
    "submit",
    (e) => {
      const f = e.target;
      if (f && f.querySelector && f.querySelector(EDITOR_SEL)) emit(readPrompt());
    },
    true
  );

  document.addEventListener(
    "click",
    (e) => {
      const btn = e.target && e.target.closest && e.target.closest(SEND_SEL);
      if (!btn || btn.disabled) return;
      emit(readPrompt());
    },
    true
  );
})();
