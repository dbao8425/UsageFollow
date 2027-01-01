// Usage Follow — title and project of the open conversation, shared by the content scripts.
// A new chat has no real title when its first prompt is sent, and any chat can be renamed or moved later,
// so the page is checked while it is visible and changes go to the app (127.0.0.1) as they appear.
(function () {
  if (window.__ufConversation) return;

  const text = (el) => ((el && (el.innerText || el.textContent)) || "").replace(/\s+/g, " ").trim();

  const slug = (s) =>
    s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/đ/gi, "d").toLowerCase()
      .replace(/[^\p{L}\p{N}]+/gu, "-").replace(/^-|-$/g, "");

  // Each reader returns only what the page really shows; an unknown value stays "".
  const readers = {
    // Checked on chatgpt.com, 2026-12: /g/g-p-<32 hex>-<slug>/c/<id>; the sidebar button carries the full name.
    ChatGPT() {
      const m = location.pathname.match(/\/g\/g-p-[0-9a-f]+-?([^/]*)/i);
      if (!m) return "";
      const wanted = slug(decodeURIComponent(m[1]));
      if (!wanted) return "";
      const button = Array.from(document.querySelectorAll("nav button[aria-label], header button[aria-label]")).find(
        (b) => {
          const own = slug(b.getAttribute("aria-label"));
          return own === wanted || (wanted.length > 20 && own.startsWith(wanted));
        }
      );
      return button ? button.getAttribute("aria-label").trim() : wanted.replace(/-/g, " ");
    },
    // Checked on chat.qwen.ai, 2026-12.
    Qwen: () => text(document.querySelector(".herder-project .project-name, .header-left .project-name")),
    // Checked on www.perplexity.ai, 2026-12: the open session links to its project.
    Perplexity: () => text(document.querySelector('main a[href*="/spaces/"], main a[href*="/projects/"]')),
    Gemini() {
      const m = location.pathname.match(/\/notebook\/([^/?#]+)/);
      return m ? text(document.querySelector(`a[href*="/notebook/${CSS.escape(m[1])}"]`)) : "";
    }
  };

  function project(provider) {
    try {
      return (readers[provider] ? readers[provider]() : "").slice(0, 120);
    } catch (_) {
      return "";
    }
  }

  // `read` returns {id, title}. A value is reported once it was the same on two checks in a row.
  function watch(provider, read) {
    const reported = new Map();
    let pending = "";
    setInterval(async () => {
      if (document.visibilityState !== "visible") return;
      try {
        const { id, title, projectName } = await read();
        if (!id) return;
        const name = projectName || project(provider);
        const signature = JSON.stringify([title || "", name]);
        if (!(title || name) || reported.get(id) === signature) return;
        if (pending !== id + signature) {
          pending = id + signature;
          return;
        }
        chrome.runtime.sendMessage(
          { type: "UF_CONVERSATION", payload: { conversation_id: id, conversation_title: title || null, project_name: name || null } },
          (res) => {
            if (!chrome.runtime.lastError && res && res.ok) reported.set(id, signature);
          }
        );
      } catch (_) {}
    }, 10_000);
  }

  window.__ufConversation = { project, watch };
})();
