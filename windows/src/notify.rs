//! Native Windows Toast Notifications for Usage Follow v2.7.5-beta-1.
//! Alerts when any AI provider (Claude, Antigravity, Gemini, ChatGPT) reaches >= 80%, >= 95%,
//! or resets to 0% / new `resets_at` cycle.
//! Deduplicates per `(provider, account_id, scope, resets_at, threshold)` in `sync_state`.

use std::collections::HashMap;
use std::os::windows::process::CommandExt;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use crate::antigravity_service::AntigravityService;
use crate::chatgpt_service::ChatGptService;
use crate::db::UsageDatabase;
use crate::gemini_service::GeminiService;
use crate::usage_service::UsageService;

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const APP_ID: &str = "UsageFollow";

#[derive(Clone)]
pub struct NotificationService {
    db: Arc<Mutex<UsageDatabase>>,
    enabled: Arc<AtomicBool>,
    last_seen: Arc<Mutex<HashMap<String, (f64, String)>>>,
}

impl NotificationService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let enabled = db
            .lock()
            .ok()
            .and_then(|d| d.get_sync_state("notifications_enabled"))
            .map(|v| v != "0" && v != "false")
            .unwrap_or(true);
        Self {
            db,
            enabled: Arc::new(AtomicBool::new(enabled)),
            last_seen: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    pub fn set_enabled(&self, enabled: bool) {
        self.enabled.store(enabled, Ordering::Relaxed);
        if let Ok(d) = self.db.lock() {
            d.set_sync_state("notifications_enabled", if enabled { "1" } else { "0" });
        }
    }

    pub fn evaluate_all(
        &self,
        claude: &UsageService,
        agy: &AntigravityService,
        gemini: &GeminiService,
        chatgpt: &ChatGptService,
    ) {
        // 1. Claude
        for acct in claude.list_state() {
            if !acct.enabled {
                continue;
            }
            let Some(u) = acct.usage else {
                continue;
            };
            if let Some(lim) = u.five_hour {
                self.check_quota(
                    "Claude",
                    &acct.id,
                    &acct.label,
                    "5h",
                    lim.percent(),
                    lim.resets_at.as_deref(),
                );
            }
            if let Some(lim) = u.seven_day {
                self.check_quota(
                    "Claude",
                    &acct.id,
                    &acct.label,
                    "7d",
                    lim.percent(),
                    lim.resets_at.as_deref(),
                );
            }
        }

        // 2. Antigravity
        if let Ok(st) = agy.state.lock().map(|s| s.clone()) {
            if st.connected {
                let acct_id = st
                    .active_account_id
                    .as_deref()
                    .unwrap_or("agy_default");
                let acct_label = st
                    .active_account_label
                    .as_deref()
                    .unwrap_or("Antigravity");
                for m in &st.models {
                    self.check_quota(
                        "Antigravity",
                        acct_id,
                        acct_label,
                        &m.label,
                        m.used_percent,
                        m.resets_at.as_deref(),
                    );
                }
                for grp in &st.quota_groups {
                    for w in &grp.windows {
                        let scope = format!("{} · {}", grp.name, w.label);
                        self.check_quota(
                            "Antigravity",
                            acct_id,
                            acct_label,
                            &scope,
                            w.used_percent,
                            w.resets_at.as_deref(),
                        );
                    }
                }
            }
        }

        // 3. Gemini
        let gem_state = gemini.list_state();
        for acct in &gem_state.accounts {
            if !acct.enabled {
                continue;
            }
            if let Some(p5) = acct.five_hour_percent {
                let reset_key = if acct.five_hour_reset_text.is_empty() {
                    None
                } else {
                    Some(acct.five_hour_reset_text.as_str())
                };
                self.check_quota("Gemini", &acct.id, &acct.label, "5h", p5, reset_key);
            }
            if let Some(p7) = acct.seven_day_percent {
                let reset_key = if acct.seven_day_reset_text.is_empty() {
                    None
                } else {
                    Some(acct.seven_day_reset_text.as_str())
                };
                self.check_quota("Gemini", &acct.id, &acct.label, "7d", p7, reset_key);
            }
        }

        // 4. ChatGPT
        let cg_state = chatgpt.list_state();
        if cg_state.signed_in {
            let acct_id = cg_state.email.as_deref().unwrap_or("chatgpt_default");
            let acct_label = cg_state.email.as_deref().unwrap_or("ChatGPT");
            for win in &cg_state.windows {
                let reset_key = if win.reset_text.is_empty() {
                    None
                } else {
                    Some(win.reset_text.as_str())
                };
                self.check_quota(
                    "ChatGPT",
                    acct_id,
                    acct_label,
                    &win.label,
                    win.used_percent,
                    reset_key,
                );
            }
        }
    }

    pub fn check_quota(
        &self,
        provider: &str,
        account_id: &str,
        account_label: &str,
        scope: &str,
        used_percent: f64,
        resets_at: Option<&str>,
    ) {
        let cycle = resets_at.unwrap_or("none").trim().to_string();
        let track_key = format!("{provider}:{account_id}:{scope}");

        let prev = self
            .last_seen
            .lock()
            .ok()
            .and_then(|mut map| map.insert(track_key, (used_percent, cycle.clone())));

        if !self.is_enabled() {
            return;
        }

        // 1. Reset detection
        if let Some((prev_pct, prev_cycle)) = prev {
            let dropped_to_zero = prev_pct >= 20.0 && used_percent <= 5.0;
            let new_cycle_drop = !prev_cycle.is_empty()
                && prev_cycle != "none"
                && !cycle.is_empty()
                && cycle != "none"
                && prev_cycle != cycle
                && used_percent + 10.0 < prev_pct;
            if dropped_to_zero || new_cycle_drop {
                let dedup = format!("notif_sent:{provider}:{account_id}:{scope}:{cycle}:reset");
                if self.claim_dedup(&dedup) {
                    send_toast(
                        &format!("{provider} đã reset hạn mức"),
                        &format!(
                            "{account_label} ({scope}) đã làm mới về {used_percent:.1}%. Bạn có thể tiếp tục làm việc."
                        ),
                    );
                }
            }
        }

        // 2. Threshold >= 95% (urgent)
        if used_percent >= 95.0 {
            let dedup = format!("notif_sent:{provider}:{account_id}:{scope}:{cycle}:95");
            if self.claim_dedup(&dedup) {
                send_toast(
                    &format!("Khẩn cấp: {provider} đạt {used_percent:.1}%"),
                    &format!("{account_label} ({scope}) gần chạm giới hạn tối đa."),
                );
            }
            return;
        }

        // 3. Threshold >= 80% (warning)
        if used_percent >= 80.0 {
            let dedup = format!("notif_sent:{provider}:{account_id}:{scope}:{cycle}:80");
            if self.claim_dedup(&dedup) {
                send_toast(
                    &format!("Cảnh báo: {provider} đạt {used_percent:.1}%"),
                    &format!("{account_label} ({scope}) sắp chạm giới hạn chu kỳ."),
                );
            }
        }
    }

    fn claim_dedup(&self, key: &str) -> bool {
        let Ok(db) = self.db.lock() else {
            return false;
        };
        if db.get_sync_state(key).is_some() {
            return false;
        }
        db.set_sync_state(key, "1");
        true
    }
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

/// Sends a native Windows 10/11 Toast Notification asynchronously without flashing a console window.
pub fn send_toast(title: &str, body: &str) {
    let t = xml_escape(title).replace('\'', "''");
    let b = xml_escape(body).replace('\'', "''");
    let script = format!(
        "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null; \
         [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null; \
         $xml = '<toast><visual><binding template=\"ToastText02\"><text id=\"1\">{t}</text><text id=\"2\">{b}</text></binding></visual></toast>'; \
         $doc = New-Object Windows.Data.Xml.Dom.XmlDocument; \
         $doc.LoadXml($xml); \
         $toast = New-Object Windows.UI.Notifications.ToastNotification $doc; \
         [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{APP_ID}').Show($toast)"
    );
    thread::spawn(move || {
        let _ = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &script])
            .creation_flags(CREATE_NO_WINDOW)
            .output();
    });
}
