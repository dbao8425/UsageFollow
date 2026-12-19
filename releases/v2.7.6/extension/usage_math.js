(function (root) {
  const FIVE_HOURS_MS = 5 * 60 * 60 * 1000;
  const SEVEN_DAYS_MS = 7 * 24 * 60 * 60 * 1000;

  function normalizeAccountKey(email) {
    if (typeof email === "string" && email.trim()) {
      return email.trim().toLowerCase();
    }
    return "default";
  }

  function createEmptyAccountEntry() {
    return {
      email: null,
      label: null,
      timestamps: [],
      realUsage: null,
      limitHitUntil5h: null,
      limitHitMessage: null
    };
  }

  function pruneAccountEntry(rawEntry, now = Date.now()) {
    const cutoff7d = now - SEVEN_DAYS_MS;
    const base = rawEntry && typeof rawEntry === "object" ? rawEntry : {};
    const timestamps = Array.isArray(base.timestamps)
      ? base.timestamps
          .filter((ts) => typeof ts === "number" && Number.isFinite(ts) && ts > cutoff7d && ts <= now + 60_000)
          .sort((a, b) => a - b)
      : [];

    const limitHitUntil5h =
      typeof base.limitHitUntil5h === "number" && base.limitHitUntil5h > now
        ? base.limitHitUntil5h
        : null;

    const realUsage =
      base.realUsage && typeof base.realUsage === "object"
        ? {
            five_hour_percent:
              typeof base.realUsage.five_hour_percent === "number"
                ? Math.min(100, Math.max(0, base.realUsage.five_hour_percent))
                : null,
            five_hour_reset_text: base.realUsage.five_hour_reset_text || "",
            seven_day_percent:
              typeof base.realUsage.seven_day_percent === "number"
                ? Math.min(100, Math.max(0, base.realUsage.seven_day_percent))
                : null,
            seven_day_reset_text: base.realUsage.seven_day_reset_text || "",
            updatedAt:
              typeof base.realUsage.updatedAt === "number" ? base.realUsage.updatedAt : null
          }
        : null;

    return {
      email: typeof base.email === "string" && base.email.trim() ? base.email.trim() : null,
      label: typeof base.label === "string" && base.label.trim() ? base.label.trim() : null,
      timestamps,
      realUsage,
      limitHitUntil5h,
      limitHitMessage: limitHitUntil5h ? base.limitHitMessage || null : null
    };
  }

  function computeWindowStats(rawEntry, now = Date.now()) {
    const entry = pruneAccountEntry(rawEntry, now);
    const cutoff5h = now - FIVE_HOURS_MS;
    const ts5h = entry.timestamps.filter((ts) => ts > cutoff5h);
    const ts7d = entry.timestamps;

    const isLimitActive = Boolean(entry.limitHitUntil5h && entry.limitHitUntil5h > now);
    const real = entry.realUsage;

    const fiveHourPct = isLimitActive
      ? 100
      : real && typeof real.five_hour_percent === "number"
        ? real.five_hour_percent
        : null;

    const sevenDayPct =
      real && typeof real.seven_day_percent === "number" ? real.seven_day_percent : null;

    return {
      prompt_count_5h: ts5h.length,
      prompt_count_7d: ts7d.length,
      five_hour_percent: fiveHourPct,
      five_hour_reset_text: (real && real.five_hour_reset_text) || "",
      seven_day_percent: sevenDayPct,
      seven_day_reset_text: (real && real.seven_day_reset_text) || "",
      real_updated_at: (real && real.updatedAt) || null,
      is_limit_active: isLimitActive,
      limit_message: entry.limitHitMessage
    };
  }

  function getStatusLevel(percent) {
    if (typeof percent !== "number" || !Number.isFinite(percent)) return "green";
    if (percent >= 90) return "red";
    if (percent >= 70) return "amber";
    return "green";
  }

  function formatPercent(percent) {
    if (typeof percent !== "number" || !Number.isFinite(percent)) return "--";
    return `${percent.toFixed(2)}%`;
  }

  function escapeHtml(str) {
    return String(str ?? "").replace(/[&<>"']/g, (ch) => ({
      "&": "&amp;",
      "<": "&lt;",
      ">": "&gt;",
      '"': "&quot;",
      "'": "&#39;"
    })[ch]);
  }

  root.UFUsageMath = {
    FIVE_HOURS_MS,
    SEVEN_DAYS_MS,
    normalizeAccountKey,
    createEmptyAccountEntry,
    pruneAccountEntry,
    computeWindowStats,
    getStatusLevel,
    formatPercent,
    escapeHtml
  };
})(typeof globalThis !== "undefined" ? globalThis : self);
