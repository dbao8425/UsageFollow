(() => {
  if (window !== window.top) return;

  let lastSyncTs = 0;
  let inFlight = false;

  async function fetchJson(url) {
    const res = await fetch(url, {
      credentials: "include",
      headers: { Accept: "application/json" }
    });
    if (!res.ok) {
      throw new Error(`HTTP ${res.status}`);
    }
    return res.json();
  }

  function planName(org) {
    const caps = org.capabilities || [];
    const tier = String(org.rate_limit_tier || "");
    if (caps.includes("claude_max") || tier.includes("max")) {
      return tier.includes("20x") ? "Max 20x" : tier.includes("5x") ? "Max 5x" : "Max";
    }
    if (caps.includes("claude_pro")) return "Pro";
    if (caps.includes("raven")) return "Team";
    return caps.includes("chat") ? "Free" : null;
  }

  async function syncClaudeUsage(force = false) {
    const now = Date.now();
    if (inFlight) return;
    if (!force && now - lastSyncTs < 20_000) return;

    inFlight = true;
    try {
      const orgs = await fetchJson("/api/organizations");
      if (!Array.isArray(orgs) || orgs.length === 0) return;

      const targetOrg =
        orgs.find(
          (item) =>
            Array.isArray(item.capabilities) && item.capabilities.includes("chat")
        ) || orgs[0];

      const orgId = targetOrg && targetOrg.uuid;
      if (!orgId) return;

      const usage = await fetchJson(`/api/organizations/${encodeURIComponent(orgId)}/usage`);
      if (!usage || typeof usage !== "object") return;

      let email =
        targetOrg && typeof targetOrg.email === "string" && targetOrg.email.includes("@")
          ? targetOrg.email.trim()
          : null;

      if (!email) {
        try {
          const acct = await fetchJson("/api/auth/current_account");
          const rawEmail = acct && (acct.email_address || acct.email);
          if (typeof rawEmail === "string" && rawEmail.includes("@")) {
            email = rawEmail.trim();
          }
        } catch (_) {}
      }

      const fh = usage.five_hour || null;
      const sd = usage.seven_day || null;

      const payload = {
        provider: "Claude",
        org_id: orgId,
        account_email: email,
        five_hour_percent:
          fh && typeof fh.utilization === "number" ? fh.utilization : null,
        five_hour_reset_at:
          fh && typeof fh.resets_at === "string" ? fh.resets_at : null,
        seven_day_percent:
          sd && typeof sd.utilization === "number" ? sd.utilization : null,
        seven_day_reset_at:
          sd && typeof sd.resets_at === "string" ? sd.resets_at : null,
        plan_name: planName(targetOrg),
        // The response names every limit; null means the plan does not have it.
        limits_complete: "five_hour" in usage && "seven_day" in usage,
        surface: "Web (Claude)"
      };

      chrome.runtime.sendMessage(
        { type: "UF_CLAUDE_USAGE_SYNC", payload },
        () => {
          void chrome.runtime.lastError;
        }
      );
      lastSyncTs = Date.now();
    } catch (_) {
      // Bỏ qua nếu chưa đăng nhập hoặc bị gián đoạn mạng tạm thời
    } finally {
      inFlight = false;
    }
  }

  setTimeout(() => syncClaudeUsage(true), 2000);
  setInterval(() => {
    if (document.visibilityState === "visible") {
      syncClaudeUsage(false);
    }
  }, 60_000);

  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") {
      syncClaudeUsage(false);
    }
  });
})();
