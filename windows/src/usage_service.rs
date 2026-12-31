//! Claude Usage Service for Windows (Rust).
//! Supports multiple Claude accounts stored in UsageDatabase + DPAPI secrets,
//! polls claude.ai usage limits every 60s, caches orgId/email, and logs usage deltas
//! with versioned model name, effort, conversation metadata, and active surface.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Local, Utc};
use serde::{Deserialize, Serialize};

use crate::claude_code_log::{self, ClaudeCodeLogSummary};
use crate::db::{round2, AccountRecord, NewUsageEvent, UsageDatabase};
use crate::storage;
use crate::surface;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsageLimit {
    pub utilization: Option<f64>,
    pub resets_at: Option<String>,
}

impl UsageLimit {
    pub fn percent(&self) -> f64 {
        self.utilization.unwrap_or(0.0).clamp(0.0, 100.0)
    }

    pub fn reset_date(&self) -> Option<DateTime<Utc>> {
        let s = self.resets_at.as_deref()?;
        DateTime::parse_from_rfc3339(s)
            .map(|dt| dt.with_timezone(&Utc))
            .ok()
    }

    pub fn reset_text(&self) -> String {
        let Some(d) = self.reset_date() else {
            return String::new();
        };
        let secs = (d - Utc::now()).num_seconds();
        if secs <= 0 {
            return "Đã reset".to_string();
        }
        let h = secs / 3600;
        let m = (secs % 3600) / 60;
        if h >= 24 {
            format!("Reset sau {} ngày {} giờ", h / 24, h % 24)
        } else if h > 0 {
            format!("Reset sau {h} giờ {m} phút")
        } else {
            format!("Reset sau {m} phút")
        }
    }

    pub fn reset_text_short(&self) -> String {
        let Some(d) = self.reset_date() else {
            return String::new();
        };
        let secs = (d - Utc::now()).num_seconds();
        if secs <= 0 {
            return String::new();
        }
        let h = secs / 3600;
        let m = (secs % 3600) / 60;
        if h > 0 {
            format!(" · {h}h{m:02}")
        } else {
            format!(" · {m}m")
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsageResponse {
    pub five_hour: Option<UsageLimit>,
    pub seven_day: Option<UsageLimit>,
    pub seven_day_opus: Option<UsageLimit>,
    pub seven_day_sonnet: Option<UsageLimit>,
}

#[derive(Debug, Clone)]
pub struct ClaudeAccountState {
    pub id: String,
    pub label: String,
    pub email: Option<String>,
    pub org_id: Option<String>,
    pub enabled: bool,
    pub loading: bool,
    pub error: Option<String>,
    pub last_updated: Option<DateTime<Local>>,
    pub last_web_sync: Option<DateTime<Local>>,
    /// "Pro", "Max 5x", "Team"...
    pub plan: Option<String>,
    pub usage: Option<UsageResponse>,
    last_five_hour_percent: Option<f64>,
    last_seven_day_percent: Option<f64>,
}

#[cfg(feature = "preview")]
impl ClaudeAccountState {
    pub fn sample(label: &str, email: &str, enabled: bool) -> Self {
        let limit = |percent| Some(UsageLimit { utilization: Some(percent), resets_at: None });
        Self {
            id: label.to_string(),
            label: label.to_string(),
            email: Some(email.to_string()),
            org_id: None,
            enabled,
            loading: false,
            error: None,
            last_updated: Some(Local::now()),
            last_web_sync: None,
            plan: Some("Pro".to_string()),
            usage: Some(UsageResponse {
                five_hour: limit(16.0),
                seven_day: limit(7.0),
                seven_day_opus: limit(82.0),
                seven_day_sonnet: None,
            }),
            last_five_hour_percent: None,
            last_seven_day_percent: None,
        }
    }
}

impl ClaudeAccountState {
    fn from_record(rec: AccountRecord) -> Self {
        Self {
            id: rec.id,
            label: rec.label,
            email: rec.email,
            org_id: rec.org_id,
            enabled: rec.enabled,
            loading: false,
            error: None,
            last_updated: None,
            last_web_sync: None,
            usage: None,
            plan: None,
            last_five_hour_percent: None,
            last_seven_day_percent: None,
        }
    }

    pub fn max_used_percent(&self) -> Option<f64> {
        let u = self.usage.as_ref()?;
        let mut max_val: Option<f64> = None;
        for lim in [&u.five_hour, &u.seven_day].into_iter().flatten() {
            let p = lim.percent();
            max_val = Some(max_val.map_or(p, |m| m.max(p)));
        }
        max_val
    }
}

#[derive(Clone)]
pub struct UsageService {
    pub state: Arc<Mutex<Vec<ClaudeAccountState>>>,
    pub local_code: Arc<Mutex<ClaudeCodeLogSummary>>,
    pub db: Arc<Mutex<UsageDatabase>>,
    refresh_lock: Arc<Mutex<()>>,
    on_update: Arc<Mutex<Option<Box<dyn Fn() + Send + Sync>>>>,
}

struct ConversationMeta {
    model: String,
    effort: String,
    conversation_id: Option<String>,
    conversation_title: Option<String>,
    prompt_content: Option<String>,
    project: Option<String>,
}

impl UsageService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let accounts = db
            .lock()
            .map(|d| d.list_accounts(Some("Claude")))
            .unwrap_or_default()
            .into_iter()
            .map(ClaudeAccountState::from_record)
            .collect();

        Self {
            state: Arc::new(Mutex::new(accounts)),
            local_code: Arc::new(Mutex::new(claude_code_log::read_local_summary())),
            db,
            refresh_lock: Arc::new(Mutex::new(())),
            on_update: Arc::new(Mutex::new(None)),
        }
    }

    pub fn local_code_summary(&self) -> ClaudeCodeLogSummary {
        self.local_code.lock().map(|s| s.clone()).unwrap_or_default()
    }

    pub fn list_state(&self) -> Vec<ClaudeAccountState> {
        self.state.lock().map(|s| s.clone()).unwrap_or_default()
    }

    pub fn set_on_update<F>(&self, cb: F)
    where
        F: Fn() + Send + Sync + 'static,
    {
        if let Ok(mut guard) = self.on_update.lock() {
            *guard = Some(Box::new(cb));
        }
    }

    fn notify(&self) {
        if let Ok(guard) = self.on_update.lock() {
            if let Some(cb) = guard.as_ref() {
                cb();
            }
        }
    }

    pub fn start_polling(&self) {
        self.refresh();
        let svc = self.clone();
        thread::spawn(move || loop {
            thread::sleep(Duration::from_secs(60));
            svc.refresh();
        });
    }

    pub fn add_account(&self, label: &str, raw_key: &str) -> Result<(), String> {
        let key = normalize_session_key(raw_key);
        if key.is_empty() {
            return Err("Session key không được để trống.".to_string());
        }

        let clean_label = {
            let trimmed = label.trim();
            if trimmed.is_empty() {
                "Claude".to_string()
            } else {
                trimmed.to_string()
            }
        };

        let millis = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let id = format!("claude_{millis}");

        storage::set_secret(&format!("acct:{id}:secret"), &key);

        let rec = AccountRecord {
            id: id.clone(),
            provider: "Claude".to_string(),
            label: clean_label,
            email: None,
            org_id: None,
            enabled: true,
            created_at: Local::now().to_rfc3339(),
        };

        {
            let db = self
                .db
                .lock()
                .map_err(|_| "Không thể truy cập cơ sở dữ liệu.".to_string())?;
            if let Err(e) = db.upsert_account(&rec) {
                storage::delete_secret(&format!("acct:{id}:secret"));
                return Err(e);
            }
        }

        if let Ok(mut st) = self.state.lock() {
            st.push(ClaudeAccountState::from_record(rec));
        }
        self.notify();
        Ok(())
    }

    pub fn remove_account(&self, id: &str) {
        if let Ok(db) = self.db.lock() {
            db.delete_account(id);
        }
        if let Ok(mut st) = self.state.lock() {
            st.retain(|a| a.id != id);
        }
        self.notify();
    }

    pub fn toggle_account(&self, id: &str, enabled: bool) {
        if let Ok(db) = self.db.lock() {
            db.set_account_enabled(id, enabled);
        }
        if let Ok(mut st) = self.state.lock() {
            if let Some(acct) = st.iter_mut().find(|a| a.id == id) {
                acct.enabled = enabled;
                if !enabled {
                    acct.loading = false;
                }
            }
        }
        self.notify();
    }

    pub fn refresh(&self) {
        let svc = self.clone();
        thread::spawn(move || {
            svc.refresh_blocking();
        });
    }

    pub fn refresh_blocking(&self) {
        let Ok(_guard) = self.refresh_lock.lock() else {
            return;
        };

        // Always refresh local Claude Code JSONL summary (~/.claude/projects) offline
        let local_summary = claude_code_log::read_local_summary();
        if let Ok(mut lc) = self.local_code.lock() {
            *lc = local_summary;
        }

        let records = self
            .db
            .lock()
            .map(|d| d.list_accounts(Some("Claude")))
            .unwrap_or_default();

        // Sync state list with DB records while preserving previous poll metrics
        let accounts_to_poll: Vec<AccountRecord> = {
            let Ok(mut st) = self.state.lock() else {
                return;
            };
            let prev_map: HashMap<String, ClaudeAccountState> =
                st.drain(..).map(|a| (a.id.clone(), a)).collect();

            for rec in &records {
                let mut item = if let Some(mut old) = prev_map.get(&rec.id).cloned() {
                    old.label = rec.label.clone();
                    old.enabled = rec.enabled;
                    if rec.email.is_some() {
                        old.email = rec.email.clone();
                    }
                    if rec.org_id.is_some() {
                        old.org_id = rec.org_id.clone();
                    }
                    old
                } else {
                    ClaudeAccountState::from_record(rec.clone())
                };
                if item.enabled {
                    item.loading = true;
                    item.error = None;
                } else {
                    item.loading = false;
                }
                st.push(item);
            }
            records
        };
        self.notify();

        for rec in accounts_to_poll {
            if !rec.enabled {
                continue;
            }
            self.poll_single_account(&rec);
            self.notify();
        }
    }

    fn poll_single_account(&self, rec: &AccountRecord) {
        let id = &rec.id;
        let Some(key) = storage::get_secret(&format!("acct:{id}:secret")) else {
            self.update_account_error(id, "Chưa có sessionKey cho tài khoản này.".to_string());
            return;
        };

        let (prev_org_id, prev_email, prev_5h, prev_7d) = {
            let Ok(st) = self.state.lock() else {
                return;
            };
            st.iter()
                .find(|a| a.id == *id)
                .map(|a| {
                    (
                        a.org_id.clone(),
                        a.email.clone(),
                        a.last_five_hour_percent,
                        a.last_seven_day_percent,
                    )
                })
                .unwrap_or((rec.org_id.clone(), rec.email.clone(), None, None))
        };

        let fetch_res = (|| -> Result<(String, Option<String>, UsageResponse), String> {
            let (org_id, org_email) = if let Some(cached) = prev_org_id.filter(|s| !s.is_empty()) {
                let email = if prev_email.is_some() {
                    prev_email
                } else {
                    Self::fetch_account_email(&key)
                };
                (cached, email)
            } else {
                let (org, org_name_email) = Self::fetch_org_info(&key)?;
                let email = org_name_email.or_else(|| Self::fetch_account_email(&key));
                (org, email)
            };

            let url = format!("https://claude.ai/api/organizations/{org_id}/usage");
            let json = Self::http_get_json(&url, &key)?;
            let usage = serde_json::from_value::<UsageResponse>(json).map_err(|e| e.to_string())?;
            Ok((org_id, email_opt(org_email), usage))
        })();

        match fetch_res {
            Ok((org_id, email, usage)) => {
                if let Ok(db) = self.db.lock() {
                    db.update_account_meta(id, email.as_deref(), Some(&org_id));
                }

                let cur_5h = usage.five_hour.as_ref().map(UsageLimit::percent);
                let cur_7d = usage.seven_day.as_ref().map(UsageLimit::percent);

                let delta_5h = matches!((prev_5h, cur_5h), (Some(p), Some(c)) if round2(c - p).abs() >= 0.05);
                let delta_7d = matches!((prev_7d, cur_7d), (Some(p), Some(c)) if round2(c - p).abs() >= 0.05);

                if delta_5h || delta_7d {
                    self.record_delta_events(
                        rec,
                        &org_id,
                        &key,
                        &usage,
                        prev_5h,
                        prev_7d,
                        delta_5h,
                        delta_7d,
                    );
                }

                self.refresh_plan(id, &org_id, &key);
                if let Ok(mut st) = self.state.lock() {
                    if let Some(acct) = st.iter_mut().find(|a| a.id == *id) {
                        acct.org_id = Some(org_id);
                        if email.is_some() {
                            acct.email = email;
                        }
                        if let Some(c) = cur_5h {
                            acct.last_five_hour_percent = Some(c);
                        }
                        if let Some(c) = cur_7d {
                            acct.last_seven_day_percent = Some(c);
                        }
                        acct.usage = Some(usage);
                        acct.last_updated = Some(Local::now());
                        acct.loading = false;
                        acct.error = None;
                    }
                }
            }
            Err(e) => {
                self.update_account_error(id, e);
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_web_usage(
        &self,
        org_id: Option<&str>,
        email: Option<&str>,
        label: Option<&str>,
        five_hour_percent: Option<f64>,
        five_hour_reset_at: Option<&str>,
        seven_day_percent: Option<f64>,
        seven_day_reset_at: Option<&str>,
        model: Option<&str>,
        effort: Option<&str>,
        conversation_id: Option<&str>,
        conversation_title: Option<&str>,
        prompt_content: Option<&str>,
        surface_name: Option<&str>,
    ) {
        let org_clean = org_id.map(str::trim).filter(|s| !s.is_empty());
        let email_clean = email.map(str::trim).filter(|s| !s.is_empty());
        let label_clean = label.map(str::trim).filter(|s| !s.is_empty());
        let fh_reset_clean = five_hour_reset_at.map(str::trim).filter(|s| !s.is_empty());
        let sd_reset_clean = seven_day_reset_at.map(str::trim).filter(|s| !s.is_empty());

        let (account_id, account_label, resolved_org, resolved_email, prev_5h, prev_7d, merged_usage) = {
            let Ok(mut st) = self.state.lock() else {
                return;
            };

            let idx = org_clean
                .and_then(|oid| st.iter().position(|a| a.org_id.as_deref() == Some(oid)))
                .or_else(|| {
                    email_clean.and_then(|em| {
                        st.iter()
                            .position(|a| a.email.as_deref().is_some_and(|x| x.eq_ignore_ascii_case(em)))
                    })
                })
                .or_else(|| st.iter().position(|a| a.enabled));

            let target_idx = if let Some(i) = idx {
                i
            } else {
                let id_suffix = email_clean
                    .map(|s| s.to_lowercase())
                    .or_else(|| org_clean.map(str::to_string))
                    .unwrap_or_else(|| "default".to_string());
                let new_id = format!("claude_web:{id_suffix}");
                let new_label = label_clean
                    .map(str::to_string)
                    .or_else(|| email_clean.map(|e| format!("Claude Web ({e})")))
                    .unwrap_or_else(|| "Claude Web".to_string());
                let rec = AccountRecord {
                    id: new_id.clone(),
                    provider: "Claude".to_string(),
                    label: new_label,
                    email: email_clean.map(str::to_string),
                    org_id: org_clean.map(str::to_string),
                    enabled: true,
                    created_at: Local::now().to_rfc3339(),
                };
                if let Ok(db) = self.db.lock() {
                    let _ = db.upsert_account(&rec);
                }
                st.push(ClaudeAccountState::from_record(rec));
                st.len() - 1
            };

            let acct = &mut st[target_idx];
            if let Some(oid) = org_clean {
                if acct.org_id.as_deref().is_none_or(|s| s.is_empty()) {
                    acct.org_id = Some(oid.to_string());
                }
            }
            if let Some(em) = email_clean {
                if acct.email.as_deref().is_none_or(|s| s.is_empty()) {
                    acct.email = Some(em.to_string());
                }
            }

            let mut usage = acct.usage.clone().unwrap_or(UsageResponse {
                five_hour: None,
                seven_day: None,
                seven_day_opus: None,
                seven_day_sonnet: None,
            });
            if five_hour_percent.is_some() || fh_reset_clean.is_some() {
                let prev_fh = usage.five_hour.take();
                usage.five_hour = Some(UsageLimit {
                    utilization: five_hour_percent
                        .map(|v| v.clamp(0.0, 100.0))
                        .or_else(|| prev_fh.as_ref().and_then(|l| l.utilization)),
                    resets_at: fh_reset_clean
                        .map(str::to_string)
                        .or_else(|| prev_fh.and_then(|l| l.resets_at)),
                });
            }
            if seven_day_percent.is_some() || sd_reset_clean.is_some() {
                let prev_sd = usage.seven_day.take();
                usage.seven_day = Some(UsageLimit {
                    utilization: seven_day_percent
                        .map(|v| v.clamp(0.0, 100.0))
                        .or_else(|| prev_sd.as_ref().and_then(|l| l.utilization)),
                    resets_at: sd_reset_clean
                        .map(str::to_string)
                        .or_else(|| prev_sd.and_then(|l| l.resets_at)),
                });
            }

            let p5 = acct.last_five_hour_percent;
            let p7 = acct.last_seven_day_percent;
            if let Some(cur) = usage.five_hour.as_ref().map(UsageLimit::percent) {
                acct.last_five_hour_percent = Some(cur);
            }
            if let Some(cur) = usage.seven_day.as_ref().map(UsageLimit::percent) {
                acct.last_seven_day_percent = Some(cur);
            }

            let now = Local::now();
            acct.usage = Some(usage.clone());
            acct.last_updated = Some(now);
            acct.last_web_sync = Some(now);
            acct.loading = false;
            acct.error = None;

            (
                acct.id.clone(),
                acct.label.clone(),
                acct.org_id.clone(),
                acct.email.clone(),
                p5,
                p7,
                usage,
            )
        };

        if let Ok(db) = self.db.lock() {
            db.update_account_meta(&account_id, resolved_email.as_deref(), resolved_org.as_deref());

            let cur_5h = merged_usage.five_hour.as_ref().map(UsageLimit::percent);
            let cur_7d = merged_usage.seven_day.as_ref().map(UsageLimit::percent);
            let delta_5h = matches!((prev_5h, cur_5h), (Some(p), Some(c)) if round2(c - p).abs() >= 0.05);
            let delta_7d = matches!((prev_7d, cur_7d), (Some(p), Some(c)) if round2(c - p).abs() >= 0.05);

            let model_str = model
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Claude Web")
                .to_string();
            let effort_str = effort
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Standard")
                .to_string();
            let surface_str = surface_name
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Web (Claude)")
                .to_string();
            let conv_id = conversation_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let conv_title = conversation_title
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let prompt_str = prompt_content
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            if delta_5h {
                if let (Some(prev), Some(fh)) = (prev_5h, &merged_usage.five_hour) {
                    db.record_event(NewUsageEvent {
                        provider: "Claude".to_string(),
                        account_id: account_id.clone(),
                        account_label: account_label.clone(),
                        model: model_str.clone(),
                        effort: effort_str.clone(),
                        scope: "Phiên 5h".to_string(),
                        conversation_id: conv_id.clone(),
                        conversation_title: conv_title.clone(),
                        prompt_content: prompt_str.clone(),
                        surface: surface_str.clone(),
                        old_percent: prev,
                        new_percent: fh.percent(),
                        resets_at: fh.resets_at.clone(),
                    });
                }
            }

            if delta_7d {
                if let (Some(prev), Some(sd)) = (prev_7d, &merged_usage.seven_day) {
                    db.record_event(NewUsageEvent {
                        provider: "Claude".to_string(),
                        account_id,
                        account_label,
                        model: model_str,
                        effort: effort_str,
                        scope: "Hàng tuần".to_string(),
                        conversation_id: conv_id,
                        conversation_title: conv_title,
                        prompt_content: prompt_str,
                        surface: surface_str,
                        old_percent: prev,
                        new_percent: sd.percent(),
                        resets_at: sd.resets_at.clone(),
                    });
                }
            }
        }

        self.notify();
    }

    #[allow(clippy::too_many_arguments)]
    fn record_delta_events(
        &self,
        rec: &AccountRecord,
        org_id: &str,
        key: &str,
        usage: &UsageResponse,
        prev_5h: Option<f64>,
        prev_7d: Option<f64>,
        delta_5h: bool,
        delta_7d: bool,
    ) {
        let detected_surface = surface::detect_surface("Claude");
        let conv_meta = Self::fetch_latest_conversation_meta(org_id, key);

        let Ok(db) = self.db.lock() else {
            return;
        };
        if let Some((meta, cid)) = conv_meta.as_ref().and_then(|m| m.conversation_id.as_ref().map(|c| (m, c))) {
            if let Some(title) = &meta.conversation_title {
                db.sync_conversation_title(cid, title);
            }
            if let Some(project) = &meta.project {
                db.sync_conversation_project(cid, project);
            }
        }

        if delta_5h {
            if let (Some(prev), Some(fh)) = (prev_5h, &usage.five_hour) {
                let model = conv_meta
                    .as_ref()
                    .map(|m| m.model.clone())
                    .unwrap_or_else(|| "Claude (Phiên 5h)".to_string());
                let effort = conv_meta
                    .as_ref()
                    .map(|m| m.effort.clone())
                    .unwrap_or_else(|| "Standard".to_string());
                db.record_event(NewUsageEvent {
                    provider: "Claude".to_string(),
                    account_id: rec.id.clone(),
                    account_label: rec.label.clone(),
                    model,
                    effort,
                    scope: "Phiên 5h".to_string(),
                    conversation_id: conv_meta.as_ref().and_then(|m| m.conversation_id.clone()),
                    conversation_title: conv_meta.as_ref().and_then(|m| m.conversation_title.clone()),
                    prompt_content: conv_meta.as_ref().and_then(|m| m.prompt_content.clone()),
                    surface: detected_surface.clone(),
                    old_percent: prev,
                    new_percent: fh.percent(),
                    resets_at: fh.resets_at.clone(),
                });
            }
        }

        if delta_7d {
            if let (Some(prev), Some(sd)) = (prev_7d, &usage.seven_day) {
                let model = conv_meta
                    .as_ref()
                    .map(|m| m.model.clone())
                    .unwrap_or_else(|| "Claude (Hàng tuần)".to_string());
                let effort = conv_meta
                    .as_ref()
                    .map(|m| m.effort.clone())
                    .unwrap_or_else(|| "Standard".to_string());
                db.record_event(NewUsageEvent {
                    provider: "Claude".to_string(),
                    account_id: rec.id.clone(),
                    account_label: rec.label.clone(),
                    model,
                    effort,
                    scope: "Hàng tuần".to_string(),
                    conversation_id: conv_meta.as_ref().and_then(|m| m.conversation_id.clone()),
                    conversation_title: conv_meta.as_ref().and_then(|m| m.conversation_title.clone()),
                    prompt_content: conv_meta.as_ref().and_then(|m| m.prompt_content.clone()),
                    surface: detected_surface,
                    old_percent: prev,
                    new_percent: sd.percent(),
                    resets_at: sd.resets_at.clone(),
                });
            }
        }
    }

    /// Plan name and, when the page listed every limit of the plan, removal of those it no longer has.
    pub fn apply_web_plan(&self, org_id: Option<&str>, plan: Option<&str>, missing_5h: bool, missing_7d: bool) {
        let Ok(mut st) = self.state.lock() else {
            return;
        };
        let Some(acct) = st.iter_mut().find(|a| a.org_id.is_some() && a.org_id.as_deref() == org_id) else {
            return;
        };
        if let Some(plan) = plan.filter(|p| !p.trim().is_empty()) {
            acct.plan = Some(plan.to_string());
        }
        if let Some(usage) = acct.usage.as_mut() {
            if missing_5h {
                usage.five_hour = None;
            }
            if missing_7d {
                usage.seven_day = None;
            }
        }
    }

    /// Reads the plan once per run; it hardly ever changes.
    fn refresh_plan(&self, id: &str, org_id: &str, key: &str) {
        let known = self
            .state
            .lock()
            .is_ok_and(|st| st.iter().any(|a| a.id == id && a.plan.is_some()));
        if known {
            return;
        }
        let plan = Self::http_get_json("https://claude.ai/api/organizations", key)
            .ok()
            .and_then(|orgs| {
                orgs.as_array()?
                    .iter()
                    .find(|o| o.get("uuid").and_then(|v| v.as_str()) == Some(org_id))
                    .and_then(plan_name)
            });
        if let (Some(plan), Ok(mut st)) = (plan, self.state.lock()) {
            if let Some(acct) = st.iter_mut().find(|a| a.id == id) {
                acct.plan = Some(plan);
            }
        }
    }

    fn update_account_error(&self, id: &str, err: String) {
        if let Ok(mut st) = self.state.lock() {
            if let Some(acct) = st.iter_mut().find(|a| a.id == id) {
                acct.loading = false;
                let fresh_web_sync = acct
                    .last_web_sync
                    .is_some_and(|ts| (Local::now() - ts).num_seconds() < 300)
                    && acct.usage.is_some();
                if fresh_web_sync {
                    acct.error = None;
                } else {
                    acct.error = Some(err);
                }
            }
        }
    }

    fn fetch_org_info(key: &str) -> Result<(String, Option<String>), String> {
        let json = Self::http_get_json("https://claude.ai/api/organizations", key)?;
        let arr = json
            .as_array()
            .ok_or_else(|| "Không tìm thấy Organization trong tài khoản Claude.".to_string())?;

        let target = arr
            .iter()
            .find(|item| {
                item.get("capabilities")
                    .and_then(|c| c.as_array())
                    .map(|caps| caps.iter().any(|v| v.as_str() == Some("chat")))
                    .unwrap_or(false)
            })
            .or_else(|| arr.first());

        let item = target
            .ok_or_else(|| "Không tìm thấy Organization trong tài khoản Claude.".to_string())?;
        let uuid = item
            .get("uuid")
            .and_then(|v| v.as_str())
            .ok_or_else(|| "Không tìm thấy Organization trong tài khoản Claude.".to_string())?;

        let email = item
            .get("email")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| s.contains('@'))
            .map(str::to_string);

        Ok((uuid.to_string(), email))
    }

    fn fetch_account_email(key: &str) -> Option<String> {
        let json = Self::http_get_json("https://claude.ai/api/auth/current_account", key).ok()?;
        json.get("email_address")
            .or_else(|| json.get("email"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| s.contains('@'))
            .map(str::to_string)
    }

    fn fetch_latest_conversation_meta(org_id: &str, key: &str) -> Option<ConversationMeta> {
        let list_url = format!(
            "https://claude.ai/api/organizations/{org_id}/chat_conversations?limit=3"
        );
        let list_json = Self::http_get_json(&list_url, key).ok()?;
        let first = list_json.as_array()?.first()?;
        let uuid = first.get("uuid").and_then(|v| v.as_str())?.to_string();
        let list_title = first
            .get("name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        // Only the list names the project; the conversation itself has just its id.
        let project = first
            .get("project")
            .and_then(|p| p.get("name"))
            .and_then(|v| v.as_str())
            .map(str::to_string);
        let list_model = first.get("model").and_then(|v| v.as_str());

        let detail_url =
            format!("https://claude.ai/api/organizations/{org_id}/chat_conversations/{uuid}");
        let detail = Self::http_get_json(&detail_url, key).ok();

        let title = detail
            .as_ref()
            .and_then(|d| d.get("name"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or(list_title);

        let messages = detail
            .as_ref()
            .and_then(|d| d.get("chat_messages"))
            .and_then(|v| v.as_array());

        let raw_model = detail
            .as_ref()
            .and_then(|d| d.get("model"))
            .and_then(|v| v.as_str())
            .or_else(|| {
                messages.and_then(|msgs| {
                    msgs.iter()
                        .rev()
                        .find_map(|m| m.get("model").and_then(|v| v.as_str()))
                })
            })
            .or(list_model);

        let model = raw_model
            .map(format_claude_model)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Claude".to_string());

        let explicit_effort = detail
            .as_ref()
            .and_then(|d| {
                d.get("settings")
                    .and_then(|s| {
                        s.get("effort_level")
                            .or_else(|| s.get("effort"))
                            .or_else(|| s.get("reasoning_effort"))
                            .or_else(|| s.get("thinking_effort"))
                            .and_then(|v| v.as_str())
                    })
                    .or_else(|| {
                        d.get("effort_level")
                            .or_else(|| d.get("effort"))
                            .or_else(|| d.get("reasoning_effort"))
                            .and_then(|v| v.as_str())
                    })
            })
            .or_else(|| {
                messages.and_then(|msgs| {
                    msgs.iter().rev().find_map(|m| {
                        m.get("effort")
                            .or_else(|| m.get("effort_level"))
                            .or_else(|| m.get("reasoning_effort"))
                            .and_then(|v| v.as_str())
                            .or_else(|| {
                                m.get("output_config")
                                    .and_then(|c| c.get("effort"))
                                    .and_then(|v| v.as_str())
                            })
                            .or_else(|| {
                                m.get("thinkingMetadata")
                                    .and_then(|t| t.get("level"))
                                    .and_then(|v| v.as_str())
                            })
                    })
                })
            })
            .and_then(normalize_claude_effort);

        let thinking_in_settings = detail
            .as_ref()
            .and_then(|d| d.get("settings"))
            .map(|s| {
                s.get("paprika_mode").and_then(|v| v.as_str()) == Some("extended")
                    || s.get("enabled_extended_thinking").and_then(|v| v.as_bool()) == Some(true)
            })
            .unwrap_or(false);

        let thinking_in_messages = messages
            .and_then(|msgs| {
                msgs.iter()
                    .rev()
                    .find(|m| m.get("sender").and_then(|v| v.as_str()) == Some("assistant"))
            })
            .and_then(|m| m.get("content"))
            .and_then(|c| c.as_array())
            .map(|blocks| {
                blocks
                    .iter()
                    .any(|b| b.get("type").and_then(|v| v.as_str()) == Some("thinking"))
            })
            .unwrap_or(false);

        let effort = if let Some(e) = explicit_effort {
            e
        } else if thinking_in_settings || thinking_in_messages {
            "Extended Thinking".to_string()
        } else {
            "Standard".to_string()
        };

        let prompt_content = messages.and_then(|msgs| {
            msgs.iter()
                .rev()
                .find(|m| m.get("sender").and_then(|v| v.as_str()) == Some("human"))
                .and_then(extract_message_text)
        });

        Some(ConversationMeta {
            model,
            effort,
            conversation_id: Some(uuid),
            conversation_title: title,
            prompt_content,
            project,
        })
    }

    fn http_get_json(url: &str, key: &str) -> Result<serde_json::Value, String> {
        let resp = ureq::get(url)
            .set("Cookie", &format!("sessionKey={key}"))
            .set("Accept", "application/json")
            .set("Referer", "https://claude.ai/")
            .set("Origin", "https://claude.ai")
            .set("Accept-Language", "en-US,en;q=0.9")
            .set("anthropic-client-platform", "web_claude_ai")
            .set(
                "User-Agent",
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
            )
            .timeout(Duration::from_secs(20))
            .call();

        match resp {
            Ok(r) => r
                .into_json::<serde_json::Value>()
                .map_err(|e| format!("Lỗi đọc JSON: {e}")),
            Err(ureq::Error::Status(code, resp)) => {
                if code == 401 || code == 403 {
                    let cf_mitigated = resp
                        .header("cf-mitigated")
                        .is_some_and(|v| !v.is_empty());
                    let cf_server = resp
                        .header("server")
                        .is_some_and(|v| v.to_ascii_lowercase().contains("cloudflare"));
                    let body = resp.into_string().unwrap_or_default();
                    let is_cf_body = body.contains("Just a moment")
                        || body.contains("cf-chl")
                        || body.to_ascii_lowercase().contains("cloudflare")
                        || body.contains("<!DOCTYPE html")
                        || body.contains("<html");
                    if cf_mitigated || (cf_server && is_cf_body) || is_cf_body {
                        Err("Bị Cloudflare chặn kết nối trực tiếp (HTTP 403). Hãy cài/mở tiện ích Usage Follow Bridge trên trình duyệt đang đăng nhập claude.ai để đồng bộ tự động, hoặc import lại từ Claude Desktop.".to_string())
                    } else {
                        Err(format!("Session key hết hạn hoặc bị từ chối (HTTP {code}). Hãy bấm 'Lấy từ Claude Desktop' hoặc mở claude.ai kèm tiện ích Usage Follow Bridge."))
                    }
                } else {
                    Err(format!("HTTP lỗi {code}"))
                }
            }
            Err(e) => Err(format!("Lỗi kết nối: {e}")),
        }
    }
}

fn email_opt(e: Option<String>) -> Option<String> {
    e.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

pub fn normalize_claude_effort(raw: &str) -> Option<String> {
    let t = raw.trim().to_ascii_lowercase();
    if t.is_empty() {
        return None;
    }
    let out = match t.as_str() {
        "xhigh" | "extra_high" | "extra-high" | "extra high" => "Extra High",
        "max" | "maximum" => "Max",
        "high" => "High",
        "medium" | "med" => "Medium",
        "low" => "Low",
        "minimal" | "min" => "Minimal",
        "extended" | "thinking" | "extended_thinking" | "extended thinking" => "Extended Thinking",
        "standard" | "default" | "normal" | "none" | "off" => "Standard",
        _ => return None,
    };
    Some(out.to_string())
}

fn normalize_session_key(raw: &str) -> String {
    let mut k = raw.trim().to_string();
    if let Some(idx) = k.find("sessionKey=") {
        let after = &k[idx + "sessionKey=".len()..];
        k = after.split(';').next().unwrap_or(after).trim().to_string();
    }
    k
}

fn extract_message_text(msg: &serde_json::Value) -> Option<String> {
    if let Some(blocks) = msg.get("content").and_then(|c| c.as_array()) {
        let joined: String = blocks
            .iter()
            .filter(|b| b.get("type").and_then(|v| v.as_str()) == Some("text"))
            .filter_map(|b| b.get("text").and_then(|v| v.as_str()))
            .collect::<Vec<_>>()
            .join(" ");
        let trimmed = joined.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    msg.get("text")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| attached_file_names(msg))
}

/// Only files were sent: name them instead of leaving the prompt empty.
fn attached_file_names(msg: &serde_json::Value) -> Option<String> {
    let mut names: Vec<&str> = Vec::new();
    for key in ["attachments", "files", "files_v2"] {
        for file in msg.get(key).and_then(|v| v.as_array()).into_iter().flatten() {
            if let Some(name) = file.get("file_name").and_then(|v| v.as_str()) {
                if !name.is_empty() && !names.contains(&name) {
                    names.push(name);
                }
            }
        }
    }
    (!names.is_empty()).then(|| format!("[Gửi file: {}]", names.join(", ")))
}

fn plan_name(org: &serde_json::Value) -> Option<String> {
    let has = |cap: &str| {
        org.get("capabilities")
            .and_then(|c| c.as_array())
            .is_some_and(|caps| caps.iter().any(|v| v.as_str() == Some(cap)))
    };
    let tier = org.get("rate_limit_tier").and_then(|v| v.as_str()).unwrap_or("");
    let plan = if has("claude_max") || tier.contains("max") {
        if tier.contains("20x") {
            "Max 20x"
        } else if tier.contains("5x") {
            "Max 5x"
        } else {
            "Max"
        }
    } else if has("claude_pro") {
        "Pro"
    } else if has("raven") {
        "Team"
    } else if has("chat") {
        "Free"
    } else {
        return None;
    };
    Some(plan.to_string())
}

/// Formats raw Claude model IDs (e.g. "claude-opus-4-5-20251101") into "Claude Opus 4.5".
pub fn format_claude_model(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let lower = trimmed.to_lowercase();
    if !lower.starts_with("claude-") {
        return trimmed.to_string();
    }

    let mut parts: Vec<&str> = lower.split('-').skip(1).collect();
    // Drop trailing release date (8 digits) or "latest"
    if let Some(&last) = parts.last() {
        if last == "latest" || (last.len() == 8 && last.chars().all(|c| c.is_ascii_digit())) {
            parts.pop();
        }
    }
    if parts.is_empty() {
        return "Claude".to_string();
    }

    let capitalize = |s: &str| -> String {
        let mut ch = s.chars();
        match ch.next() {
            None => String::new(),
            Some(first) => first.to_uppercase().collect::<String>() + ch.as_str(),
        }
    };

    // Format Claude 4+ style: claude-<family>-<major>[-<minor>] -> "Claude <Family> <major>[.<minor>]"
    let is_num = |s: &str| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit());
    if !is_num(parts[0]) {
        let family = capitalize(parts[0]);
        let nums: Vec<&str> = parts[1..].iter().copied().take_while(|p| is_num(p)).collect();
        let rest: Vec<String> = parts[1 + nums.len()..].iter().map(|p| capitalize(p)).collect();
        let mut out = format!("Claude {family}");
        if !nums.is_empty() {
            out.push(' ');
            out.push_str(&nums.join("."));
        }
        if !rest.is_empty() {
            out.push(' ');
            out.push_str(&rest.join(" "));
        }
        return out;
    }

    // Format Claude 3.x style: claude-<major>[-<minor>]-<family> -> "Claude <major>[.<minor>] <Family>"
    let nums: Vec<&str> = parts.iter().copied().take_while(|p| is_num(p)).collect();
    let rest: Vec<String> = parts[nums.len()..].iter().map(|p| capitalize(p)).collect();
    let mut out = format!("Claude {}", nums.join("."));
    if !rest.is_empty() {
        out.push(' ');
        out.push_str(&rest.join(" "));
    }
    out
}
