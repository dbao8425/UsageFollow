//! Native Windows Toast Notifications v2 for Usage Follow v2.7.5-beta-3.
//!
//! - Ladder thresholds: 80% → 90% → 95% → 100% (exhausted), plus Reset detection.
//! - Uses persisted per-quota epoch (`notif_epoch:<quotaId>`) instead of volatile countdown
//!   strings (`resets_at`) so Gemini/ChatGPT countdown ticks never cause notification spam.
//! - One toast per quota (`Tag` + `Group`), higher threshold replaces lower one.
//! - Persistent `scenario="reminder"` with a "Tôi đã biết" button backed by a per-user
//!   `usagefollow://ack?...` URI protocol that notifies the running instance via
//!   `POST http://127.0.0.1:47821/api/ack`.
//! - One-time migration (`notif_ladder_v2`): first evaluation silently records current levels.

use std::collections::HashMap;
use std::os::windows::process::CommandExt;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use sha2::{Digest, Sha256};

use crate::antigravity_service::AntigravityService;
use crate::chatgpt_service::ChatGptService;
use crate::db::UsageDatabase;
use crate::diag_log;
use crate::gemini_service::GeminiService;
use crate::usage_service::UsageService;

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const APP_ID: &str = "UsageFollow";
const TOAST_GROUP: &str = "UsageFollow";
const LADDER: [f64; 4] = [80.0, 90.0, 95.0, 100.0];

fn sha256_hex(input: &str) -> String {
    let mut h = Sha256::new();
    h.update(input.as_bytes());
    let digest = h.finalize();
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn toast_tag_for_quota(quota_id: &str) -> String {
    quota_id.chars().take(16).collect()
}

fn toast_tag_for_reset(quota_id: &str) -> String {
    let short: String = quota_id.chars().take(14).collect();
    format!("r_{short}")
}

/// Registers `usagefollow://` URI protocol and AppUserModelId under HKCU (no admin required).
pub fn register_uri_protocol() {
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let exe_str = exe.to_string_lossy().to_string();
    let cmd_val = format!("\"{exe_str}\" \"%1\"");

    let reg_cmds: &[&[&str]] = &[
        &[
            "add",
            r"HKCU\Software\Classes\usagefollow",
            "/ve",
            "/d",
            "URL:Usage Follow Protocol",
            "/f",
        ],
        &[
            "add",
            r"HKCU\Software\Classes\usagefollow",
            "/v",
            "URL Protocol",
            "/d",
            "",
            "/f",
        ],
        &[
            "add",
            r"HKCU\Software\Classes\usagefollow\shell\open\command",
            "/ve",
            "/d",
            &cmd_val,
            "/f",
        ],
        &[
            "add",
            r"HKCU\Software\Classes\AppUserModelId\UsageFollow",
            "/v",
            "DisplayName",
            "/d",
            "Usage Follow",
            "/f",
        ],
    ];

    for args in reg_cmds {
        let _ = Command::new("reg")
            .args(*args)
            .creation_flags(CREATE_NO_WINDOW)
            .output();
    }
}

/// If launched by Windows toast protocol activation (`usagefollow://ack?quota=...&epoch=...&t=...`),
/// forwards the ack to the running instance's local HTTP server and returns `true` so this helper
/// process can exit immediately.
pub fn handle_cli_protocol_if_present() -> bool {
    let Some(uri) = std::env::args().skip(1).find(|a| {
        a.to_ascii_lowercase()
            .starts_with("usagefollow://ack")
    }) else {
        return false;
    };

    let query = uri.split_once('?').map(|(_, q)| q).unwrap_or("");
    let mut quota_id = String::new();
    let mut epoch = String::new();
    let mut threshold: f64 = 0.0;

    for kv in query.split('&') {
        if let Some((k, v)) = kv.split_once('=') {
            match k {
                "quota" => quota_id = v.to_string(),
                "epoch" => epoch = v.to_string(),
                "t" => threshold = v.parse::<f64>().unwrap_or(0.0),
                _ => {}
            }
        }
    }

    if !quota_id.is_empty() && !epoch.is_empty() && threshold > 0.0 {
        let _ = ureq::post("http://127.0.0.1:47821/api/ack")
            .timeout(Duration::from_secs(2))
            .send_json(serde_json::json!({
                "quota_id": quota_id,
                "epoch": epoch,
                "threshold": threshold,
            }));
    }
    true
}

#[derive(Clone)]
pub struct NotificationService {
    db: Arc<Mutex<UsageDatabase>>,
    enabled: Arc<AtomicBool>,
    last_seen: Arc<Mutex<HashMap<String, f64>>>,
    suppress_send: Arc<AtomicBool>,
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
            suppress_send: Arc::new(AtomicBool::new(false)),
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

    /// Records user acknowledgement for `(quota_id, epoch, threshold)` and dismisses the toast.
    pub fn acknowledge(&self, quota_id: &str, epoch: &str, threshold: f64) {
        if quota_id.is_empty() || epoch.is_empty() || threshold <= 0.0 {
            return;
        }
        if let Ok(db) = self.db.lock() {
            let key = format!("notif_ack:{quota_id}:{epoch}");
            let prev = db
                .get_sync_state(&key)
                .and_then(|s| s.parse::<f64>().ok())
                .unwrap_or(0.0);
            if threshold > prev {
                db.set_sync_state(&key, &format!("{threshold}"));
            }
        }
        let short: String = quota_id.chars().take(8).collect();
        diag_log::log(&format!(
            "notification acknowledged quota={short} epoch={epoch} threshold={}",
            threshold as i32
        ));
        remove_toast(&toast_tag_for_quota(quota_id));
    }

    pub fn evaluate_all(
        &self,
        claude: &UsageService,
        agy: &AntigravityService,
        gemini: &GeminiService,
        chatgpt: &ChatGptService,
    ) {
        if !self.is_enabled() {
            return;
        }

        // One-time migration: old dedup keys churned with countdown text.
        // On first run of v2, silently record current levels instead of firing a burst of toasts.
        let needs_migration = self
            .db
            .lock()
            .ok()
            .map(|d| d.get_sync_state("notif_ladder_v2").is_none())
            .unwrap_or(false);
        self.suppress_send.store(needs_migration, Ordering::SeqCst);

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
                    "Phiên 5h",
                    lim.percent(),
                    lim.resets_at.as_deref(),
                );
            }
            if let Some(lim) = u.seven_day {
                self.check_quota(
                    "Claude",
                    &acct.id,
                    &acct.label,
                    "Tuần 7d",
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
                let reset_key = (!acct.five_hour_reset_text.is_empty())
                    .then_some(acct.five_hour_reset_text.as_str());
                self.check_quota("Gemini", &acct.id, &acct.label, "Phiên 5h", p5, reset_key);
            }
            if let Some(p7) = acct.seven_day_percent {
                let reset_key = (!acct.seven_day_reset_text.is_empty())
                    .then_some(acct.seven_day_reset_text.as_str());
                self.check_quota("Gemini", &acct.id, &acct.label, "Tuần 7d", p7, reset_key);
            }
        }

        // 4. ChatGPT
        let cg_state = chatgpt.list_state();
        if cg_state.signed_in {
            let acct_id = cg_state.email.as_deref().unwrap_or("chatgpt_default");
            let acct_label = cg_state.email.as_deref().unwrap_or("ChatGPT");
            for win in &cg_state.windows {
                let reset_key = (!win.reset_text.is_empty()).then_some(win.reset_text.as_str());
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

        if needs_migration {
            if let Ok(d) = self.db.lock() {
                d.set_sync_state("notif_ladder_v2", "1");
            }
        }
        self.suppress_send.store(false, Ordering::SeqCst);
    }

    pub fn check_quota(
        &self,
        provider: &str,
        account_id: &str,
        account_label: &str,
        scope: &str,
        used_percent: f64,
        _resets_at: Option<&str>,
    ) {
        if !self.is_enabled() {
            return;
        }

        let quota_id = sha256_hex(&format!("{provider}|{account_id}|{scope}"));
        let prev_key = format!("notif_last:{quota_id}");
        let epoch_key = format!("notif_epoch:{quota_id}");

        let mem_prev = self
            .last_seen
            .lock()
            .ok()
            .and_then(|m| m.get(&quota_id).copied());

        let (prev, mut epoch_num) = {
            let Ok(db) = self.db.lock() else {
                return;
            };
            let db_prev = db
                .get_sync_state(&prev_key)
                .and_then(|s| s.parse::<f64>().ok());
            let prev = mem_prev.or(db_prev);
            let epoch_num = db
                .get_sync_state(&epoch_key)
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(0);
            if prev.map(|p| (p - used_percent).abs() >= 0.5).unwrap_or(true) {
                db.set_sync_state(&prev_key, &format!("{used_percent:.2}"));
            }
            (prev, epoch_num)
        };

        if let Ok(mut map) = self.last_seen.lock() {
            map.insert(quota_id.clone(), used_percent);
        }

        // 1. Reset detection: real drop in usage (never driven by countdown text churn)
        if let Some(prev_pct) = prev {
            if prev_pct >= 20.0 && (used_percent <= 1.0 || used_percent < prev_pct - 15.0) {
                epoch_num += 1;
                if let Ok(db) = self.db.lock() {
                    db.set_sync_state(&epoch_key, &epoch_num.to_string());
                }
                let epoch = format!("e{epoch_num}");
                self.send_if_not_deduplicated(
                    provider,
                    account_id,
                    scope,
                    &quota_id,
                    &epoch,
                    0.0,
                    "reset",
                    &format!("{provider} đã làm mới hạn mức"),
                    &format!(
                        "{account_label} ({scope}) vừa reset về {used_percent:.2}%. Bạn có thể quay lại làm việc."
                    ),
                );
            }
        }

        let epoch = format!("e{epoch_num}");
        let reached: Vec<f64> = LADDER
            .iter()
            .copied()
            .filter(|&t| used_percent >= t)
            .collect();
        let Some(&top) = reached.last() else {
            return;
        };

        // Mark lower thresholds as already handled so they never fire late
        for &lower in &reached[..reached.len() - 1] {
            self.mark_deduplicated(
                provider,
                account_id,
                scope,
                &epoch,
                &format!("{}", lower as i32),
            );
        }

        let exhausted = top >= 100.0;
        let urgent = top >= 95.0;
        let title = if exhausted {
            format!("⛔ {provider} đã hết hạn mức chu kỳ")
        } else if urgent {
            format!("⚠ {provider} sắp cạn hạn mức ({used_percent:.2}%)")
        } else {
            format!("{provider} đạt {used_percent:.2}% hạn mức")
        };
        let body = if exhausted {
            format!("{account_label} · {scope} đã dùng hết hạn mức của chu kỳ này. Chờ reset để dùng tiếp.")
        } else if urgent {
            format!("{account_label} · {scope} đã dùng {used_percent:.2}%.")
        } else {
            format!("{account_label} · {scope} đã vượt ngưỡng {}%.", top as i32)
        };

        self.send_if_not_deduplicated(
            provider,
            account_id,
            scope,
            &quota_id,
            &epoch,
            top,
            &format!("{}", top as i32),
            &title,
            &body,
        );
    }

    fn dedup_key(
        provider: &str,
        account_id: &str,
        scope: &str,
        epoch: &str,
        threshold: &str,
    ) -> String {
        let raw = format!("{provider}|{account_id}|{scope}|{epoch}|{threshold}");
        format!("notif:{}", sha256_hex(&raw))
    }

    fn mark_deduplicated(
        &self,
        provider: &str,
        account_id: &str,
        scope: &str,
        epoch: &str,
        threshold: &str,
    ) {
        let key = Self::dedup_key(provider, account_id, scope, epoch, threshold);
        if let Ok(db) = self.db.lock() {
            db.set_sync_state(&key, "1");
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn send_if_not_deduplicated(
        &self,
        provider: &str,
        account_id: &str,
        scope: &str,
        quota_id: &str,
        epoch: &str,
        threshold: f64,
        threshold_key: &str,
        title: &str,
        body: &str,
    ) {
        let key = Self::dedup_key(provider, account_id, scope, epoch, threshold_key);
        let should_send = {
            let Ok(db) = self.db.lock() else {
                return;
            };
            if db.get_sync_state(&key).is_some() {
                return;
            }
            db.set_sync_state(&key, "1");

            if threshold > 0.0 {
                let ack_key = format!("notif_ack:{quota_id}:{epoch}");
                if let Some(acked) = db
                    .get_sync_state(&ack_key)
                    .and_then(|s| s.parse::<f64>().ok())
                {
                    if threshold <= acked {
                        return;
                    }
                }
            }
            !self.suppress_send.load(Ordering::SeqCst)
        };

        if !should_send {
            return;
        }

        let (tag, ack_uri) = if threshold > 0.0 {
            (
                toast_tag_for_quota(quota_id),
                Some(format!(
                    "usagefollow://ack?quota={quota_id}&epoch={epoch}&t={}",
                    threshold as i32
                )),
            )
        } else {
            (toast_tag_for_reset(quota_id), None)
        };

        send_toast_v2(&tag, title, body, ack_uri.as_deref());
    }
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

/// Sends a native Windows 10/11 Toast Notification with stable Tag/Group replacement
/// and optional "Tôi đã biết" protocol action button.
pub fn send_toast_v2(tag: &str, title: &str, body: &str, ack_uri: Option<&str>) {
    let t = xml_escape(title).replace('\'', "''");
    let b = xml_escape(body).replace('\'', "''");
    let tag_esc = tag.replace('\'', "''");

    let (scenario_attr, actions_xml) = match ack_uri {
        Some(uri) => {
            let u = xml_escape(uri).replace('\'', "''");
            (
                " scenario=\"reminder\"",
                format!(
                    "<actions><action content=\"Tôi đã biết\" activationType=\"protocol\" arguments=\"{u}\" /></actions>"
                ),
            )
        }
        None => ("", String::new()),
    };

    let script = format!(
        "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null; \
         [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null; \
         $xml = '<toast{scenario_attr}><visual><binding template=\"ToastGeneric\"><text>{t}</text><text>{b}</text></binding></visual>{actions_xml}</toast>'; \
         $doc = New-Object Windows.Data.Xml.Dom.XmlDocument; \
         $doc.LoadXml($xml); \
         $toast = New-Object Windows.UI.Notifications.ToastNotification $doc; \
         $toast.Tag = '{tag_esc}'; \
         $toast.Group = '{TOAST_GROUP}'; \
         [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{APP_ID}').Show($toast)"
    );
    thread::spawn(move || {
        let _ = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &script])
            .creation_flags(CREATE_NO_WINDOW)
            .output();
    });
}

fn remove_toast(tag: &str) {
    let tag_esc = tag.replace('\'', "''");
    let script = format!(
        "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null; \
         [Windows.UI.Notifications.ToastNotificationManager]::History.Remove('{tag_esc}', '{TOAST_GROUP}', '{APP_ID}')"
    );
    thread::spawn(move || {
        let _ = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &script])
            .creation_flags(CREATE_NO_WINDOW)
            .output();
    });
}
