//! Gemini Service for Windows (Rust).
//! Completely separate quota pool from Antigravity.
//! Manages provider = "Gemini" accounts in UsageDatabase + optional DPAPI API key ("acct:<id>:secret"),
//! verifies & lists versioned Gemini models via Google Generative Language API,
//! and logs manual Gemini Web/API sessions into UsageDatabase.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Local, Utc};

use crate::db::{AccountRecord, NewUsageEvent, UsageDatabase};
use crate::storage;
use crate::surface;

#[derive(Debug, Clone)]
pub struct GeminiModelInfo {
    pub id: String,
    pub display_name: String,
    pub version: Option<String>,
    pub input_token_limit: Option<i64>,
    pub output_token_limit: Option<i64>,
}

#[derive(Debug, Clone)]
pub struct GeminiAccountState {
    pub id: String,
    pub label: String,
    pub email: Option<String>,
    pub enabled: bool,
    pub has_api_key: bool,
    pub verified: bool,
    pub loading: bool,
    pub error: Option<String>,
    pub last_updated: Option<DateTime<Local>>,
    pub models: Vec<GeminiModelInfo>,
    pub prompt_count_5h: usize,
    pub prompt_count_24h: usize,
    pub prompt_count_7d: usize,
    pub five_hour_percent: Option<f64>,
    pub five_hour_reset_text: String,
    pub seven_day_percent: Option<f64>,
    pub seven_day_reset_text: String,
    pub last_model: Option<String>,
    pub last_effort: Option<String>,
    /// "Plus", "Pro"...
    pub plan: Option<String>,
    pub limit_warning: Option<String>,
}

impl GeminiAccountState {
    fn from_record(rec: AccountRecord, db: Option<&UsageDatabase>) -> Self {
        let has_api_key = storage::get_secret(&format!("acct:{}:secret", rec.id))
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        let mut item = Self {
            id: rec.id,
            label: rec.label,
            email: rec.email,
            enabled: rec.enabled,
            has_api_key,
            verified: false,
            loading: false,
            error: None,
            last_updated: None,
            models: Vec::new(),
            prompt_count_5h: 0,
            prompt_count_24h: 0,
            prompt_count_7d: 0,
            five_hour_percent: None,
            five_hour_reset_text: String::new(),
            seven_day_percent: None,
            seven_day_reset_text: String::new(),
            last_model: None,
            last_effort: None,
            plan: None,
            limit_warning: None,
        };
        if let Some(d) = db {
            item.populate_usage_stats(d);
        }
        item
    }

    fn populate_usage_stats(&mut self, db: &UsageDatabase) {
        self.prompt_count_5h = db.count_recent_events("Gemini", &self.id, 5);
        self.prompt_count_24h = db.count_recent_events("Gemini", &self.id, 24);
        self.prompt_count_7d = db.count_recent_events("Gemini", &self.id, 168);
        let recent = db.query_events(Some("Gemini"), Some(&self.id), 1);
        if let Some(ev) = recent.first() {
            self.last_model = Some(ev.model.clone());
            self.last_effort = Some(ev.effort.clone());
            if self.five_hour_percent.is_none() && ev.resets_at.is_some() {
                self.five_hour_percent = Some(ev.new_percent);
                self.five_hour_reset_text = format_reset_text_from_iso(ev.resets_at.as_deref());
            }
            if ev.new_percent >= 99.9 {
                self.limit_warning = ev.prompt_content.clone().or_else(|| {
                    Some("Đã ghi nhận cảnh báo chạm giới hạn Google One.".to_string())
                });
            }
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct GeminiState {
    pub accounts: Vec<GeminiAccountState>,
    pub loading: bool,
    pub error: Option<String>,
    pub last_updated: Option<DateTime<Local>>,
}

#[derive(Clone)]
pub struct GeminiService {
    pub state: Arc<Mutex<GeminiState>>,
    pub db: Arc<Mutex<UsageDatabase>>,
    refresh_lock: Arc<Mutex<()>>,
    on_update: Arc<Mutex<Option<Box<dyn Fn() + Send + Sync>>>>,
}

impl GeminiService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let accounts = db
            .lock()
            .map(|d| {
                d.list_accounts(Some("Gemini"))
                    .into_iter()
                    .map(|rec| GeminiAccountState::from_record(rec, Some(&d)))
                    .collect()
            })
            .unwrap_or_default();

        Self {
            state: Arc::new(Mutex::new(GeminiState {
                accounts,
                loading: false,
                error: None,
                last_updated: None,
            })),
            db,
            refresh_lock: Arc::new(Mutex::new(())),
            on_update: Arc::new(Mutex::new(None)),
        }
    }

    pub fn list_state(&self) -> GeminiState {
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

    pub fn add_account(
        &self,
        label: &str,
        email: Option<&str>,
        api_key: Option<&str>,
    ) -> Result<(), String> {
        let clean_label = {
            let t = label.trim();
            if t.is_empty() {
                "Gemini".to_string()
            } else {
                t.to_string()
            }
        };
        let clean_email = email
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let clean_key = api_key
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let millis = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let id = format!("gemini_{millis}");

        if let Some(ref key) = clean_key {
            storage::set_secret(&format!("acct:{id}:secret"), key);
        }

        let rec = AccountRecord {
            id: id.clone(),
            provider: "Gemini".to_string(),
            label: clean_label,
            email: clean_email,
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

        let new_state = self
            .db
            .lock()
            .map(|d| GeminiAccountState::from_record(rec, Some(&d)))
            .unwrap_or_else(|_| GeminiAccountState {
                id: id.clone(),
                label: String::new(),
                email: None,
                enabled: true,
                has_api_key: false,
                verified: false,
                loading: false,
                error: None,
                last_updated: None,
                models: Vec::new(),
                prompt_count_5h: 0,
                prompt_count_24h: 0,
                prompt_count_7d: 0,
                five_hour_percent: None,
                five_hour_reset_text: String::new(),
                seven_day_percent: None,
                seven_day_reset_text: String::new(),
                last_model: None,
                last_effort: None,
                plan: None,
                limit_warning: None,
            });

        if let Ok(mut st) = self.state.lock() {
            st.accounts.push(new_state);
            st.error = None;
        }
        self.notify();
        Ok(())
    }

    pub fn remove_account(&self, id: &str) {
        if let Ok(db) = self.db.lock() {
            db.delete_account(id);
        }
        if let Ok(mut st) = self.state.lock() {
            st.accounts.retain(|a| a.id != id);
        }
        self.notify();
    }

    pub fn toggle_account(&self, id: &str, enabled: bool) {
        if let Ok(db) = self.db.lock() {
            db.set_account_enabled(id, enabled);
        }
        if let Ok(mut st) = self.state.lock() {
            if let Some(acct) = st.accounts.iter_mut().find(|a| a.id == id) {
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

        let records = self
            .db
            .lock()
            .map(|d| d.list_accounts(Some("Gemini")))
            .unwrap_or_default();

        {
            let Ok(mut st) = self.state.lock() else {
                return;
            };
            let prev_map: HashMap<String, GeminiAccountState> =
                st.accounts.drain(..).map(|a| (a.id.clone(), a)).collect();

            if let Ok(db_guard) = self.db.lock() {
                for rec in &records {
                    let has_key = storage::get_secret(&format!("acct:{}:secret", rec.id))
                        .map(|s| !s.trim().is_empty())
                        .unwrap_or(false);
                    let mut item = if let Some(mut old) = prev_map.get(&rec.id).cloned() {
                        old.label = rec.label.clone();
                        old.email = rec.email.clone();
                        old.enabled = rec.enabled;
                        old.has_api_key = has_key;
                        old.populate_usage_stats(&db_guard);
                        old
                    } else {
                        GeminiAccountState::from_record(rec.clone(), Some(&db_guard))
                    };
                    if item.enabled && item.has_api_key {
                        item.loading = true;
                        item.error = None;
                    } else {
                        item.loading = false;
                    }
                    st.accounts.push(item);
                }
            }
            st.loading = st.accounts.iter().any(|a| a.loading);
            st.error = None;
        }
        self.notify();

        for rec in &records {
            if !rec.enabled {
                continue;
            }
            let Some(api_key) = storage::get_secret(&format!("acct:{}:secret", rec.id))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
            else {
                continue;
            };

            let res = fetch_gemini_models(&api_key);
            if let Ok(mut st) = self.state.lock() {
                if let Some(acct) = st.accounts.iter_mut().find(|a| a.id == rec.id) {
                    acct.loading = false;
                    match res {
                        Ok(models) => {
                            acct.verified = true;
                            acct.models = models;
                            acct.last_updated = Some(Local::now());
                            acct.error = None;
                        }
                        Err(e) => {
                            acct.verified = false;
                            acct.error = Some(e);
                        }
                    }
                }
            }
            self.notify();
        }

        if let Ok(mut st) = self.state.lock() {
            st.loading = false;
            st.last_updated = Some(Local::now());
        }
        self.notify();
    }

    /// Plan name and, when the page listed every limit of the plan, removal of those it no longer has.
    pub fn apply_web_plan(&self, email: Option<&str>, plan: Option<&str>, missing_5h: bool, missing_7d: bool) {
        let id = match email.map(str::trim).filter(|e| !e.is_empty()) {
            Some(e) => format!("gemini:{}", e.to_lowercase()),
            None => "gemini:web".to_string(),
        };
        let Ok(mut st) = self.state.lock() else {
            return;
        };
        if let Some(acct) = st.accounts.iter_mut().find(|a| a.id == id) {
            if let Some(plan) = plan.filter(|p| !p.trim().is_empty()) {
                acct.plan = Some(plan.to_string());
            }
            if missing_5h {
                acct.five_hour_percent = None;
            }
            if missing_7d {
                acct.seven_day_percent = None;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_web_event(
        &self,
        account_email: Option<&str>,
        account_label: Option<&str>,
        model: &str,
        effort: &str,
        scope: &str,
        conversation_id: Option<&str>,
        conversation_title: Option<&str>,
        prompt_content: Option<&str>,
        surface_name: &str,
        limit_hit: bool,
        limit_message: Option<&str>,
        five_hour_percent: Option<f64>,
        five_hour_reset_at: Option<&str>,
        five_hour_reset_text: Option<&str>,
        seven_day_percent: Option<f64>,
        seven_day_reset_at: Option<&str>,
        seven_day_reset_text: Option<&str>,
        prompt_count_5h: Option<usize>,
        prompt_count_7d: Option<usize>,
    ) {
        let email_clean = account_email
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let account_id = match &email_clean {
            Some(e) => format!("gemini:{}", e.to_lowercase()),
            None => "gemini:web".to_string(),
        };

        let resolved_label = account_label
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| match &email_clean {
                Some(e) => format!("Google One ({e})"),
                None => "Gemini Web (Google One)".to_string(),
            });

        let model_clean = {
            let t = model.trim();
            if t.is_empty() {
                "Gemini Web".to_string()
            } else {
                t.to_string()
            }
        };
        let effort_clean = {
            let t = effort.trim();
            if t.is_empty() || t.eq_ignore_ascii_case("Auto") {
                crate::antigravity_service::extract_effort(&model_clean)
            } else {
                t.to_string()
            }
        };
        let resolved_surface = {
            let t = surface_name.trim();
            if t.is_empty() {
                surface::detect_surface("Gemini")
            } else {
                t.to_string()
            }
        };

        let scope_trimmed = scope.trim();
        let is_usage_sync = scope_trimmed.eq_ignore_ascii_case("UsageSync");
        let is_sync_heartbeat =
            (scope_trimmed.eq_ignore_ascii_case("Sync") || is_usage_sync) && !limit_hit;

        let prev_5h_state = self
            .state
            .lock()
            .ok()
            .and_then(|st| {
                st.accounts
                    .iter()
                    .find(|a| a.id == account_id)
                    .and_then(|a| a.five_hour_percent)
            });

        let should_record_event = !is_sync_heartbeat;

        if let Ok(db) = self.db.lock() {
            let _ = db.upsert_account(&AccountRecord {
                id: account_id.clone(),
                provider: "Gemini".to_string(),
                label: resolved_label.clone(),
                email: email_clean.clone(),
                org_id: None,
                enabled: true,
                created_at: Local::now().to_rfc3339(),
            });

            if let (Some(cid), Some(title)) = (conversation_id, conversation_title) {
                if Some(title) != prompt_content {
                    db.sync_conversation_title(cid, title);
                }
            }

            if should_record_event {
                // Only the last percentage Google reported; a prompt alone says nothing about the limit.
                let known = five_hour_percent.or(prev_5h_state).unwrap_or(0.0).clamp(0.0, 100.0);
                let new_p = if limit_hit { 100.0 } else { known };
                let old_p = new_p;

                let effective_prompt = if limit_hit {
                    limit_message.or(prompt_content)
                } else {
                    prompt_content
                };

                let _ = db.record_event_allow_zero(NewUsageEvent {
                    provider: "Gemini".to_string(),
                    account_id: account_id.clone(),
                    account_label: resolved_label.clone(),
                    model: model_clean.clone(),
                    effort: effort_clean.clone(),
                    scope: scope.to_string(),
                    conversation_id: conversation_id
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string),
                    conversation_title: conversation_title
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string),
                    prompt_content: effective_prompt
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string),
                    surface: resolved_surface,
                    old_percent: old_p,
                    new_percent: new_p,
                    resets_at: five_hour_reset_text
                        .or(five_hour_reset_at)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string),
                });
            }

            let count_5h_after = prompt_count_5h
                .unwrap_or_else(|| db.count_recent_events("Gemini", &account_id, 5));
            let count_24h_after = db.count_recent_events("Gemini", &account_id, 24);
            let count_7d_after = prompt_count_7d
                .unwrap_or_else(|| db.count_recent_events("Gemini", &account_id, 168));

            let pct_5h = if limit_hit {
                Some(100.0)
            } else {
                five_hour_percent.map(|p| p.clamp(0.0, 100.0))
            };
            let pct_7d = seven_day_percent.map(|p| p.clamp(0.0, 100.0));
            let reset_5h_txt = five_hour_reset_text
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| format_reset_text_from_iso(five_hour_reset_at));
            let reset_7d_txt = seven_day_reset_text
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| format_reset_text_from_iso(seven_day_reset_at));

            if let Ok(mut st) = self.state.lock() {
                if let Some(acct) = st.accounts.iter_mut().find(|a| a.id == account_id) {
                    acct.label = resolved_label;
                    if email_clean.is_some() {
                        acct.email = email_clean;
                    }
                    acct.prompt_count_5h = count_5h_after;
                    acct.prompt_count_24h = count_24h_after;
                    acct.prompt_count_7d = count_7d_after;
                    if pct_5h.is_some() {
                        acct.five_hour_percent = pct_5h;
                    }
                    if !reset_5h_txt.is_empty() {
                        acct.five_hour_reset_text = reset_5h_txt;
                    }
                    if pct_7d.is_some() {
                        acct.seven_day_percent = pct_7d;
                    }
                    if !reset_7d_txt.is_empty() {
                        acct.seven_day_reset_text = reset_7d_txt;
                    }
                    if !is_sync_heartbeat && !is_usage_sync {
                        acct.last_model = Some(model_clean);
                        acct.last_effort = Some(effort_clean);
                        if limit_hit {
                            acct.limit_warning = limit_message.map(str::to_string);
                        }
                    }
                    acct.last_updated = Some(Local::now());
                } else {
                    let mut acct = GeminiAccountState {
                        id: account_id,
                        label: resolved_label,
                        email: email_clean,
                        enabled: true,
                        has_api_key: false,
                        verified: false,
                        loading: false,
                        error: None,
                        last_updated: Some(Local::now()),
                        models: Vec::new(),
                        prompt_count_5h: count_5h_after,
                        prompt_count_24h: count_24h_after,
                        prompt_count_7d: count_7d_after,
                        five_hour_percent: pct_5h,
                        five_hour_reset_text: reset_5h_txt,
                        seven_day_percent: pct_7d,
                        seven_day_reset_text: reset_7d_txt,
                        last_model: if is_sync_heartbeat || is_usage_sync {
                            None
                        } else {
                            Some(model_clean)
                        },
                        last_effort: if is_sync_heartbeat || is_usage_sync {
                            None
                        } else {
                            Some(effort_clean)
                        },
                        plan: None,
                        limit_warning: if limit_hit {
                            limit_message.map(str::to_string)
                        } else {
                            None
                        },
                    };
                    acct.populate_usage_stats(&db);
                    acct.prompt_count_5h = count_5h_after;
                    acct.prompt_count_7d = count_7d_after;
                    st.accounts.push(acct);
                }
                st.last_updated = Some(Local::now());
            }
        }
        self.notify();
    }
}

fn format_reset_text_from_iso(iso: Option<&str>) -> String {
    let Some(s) = iso.map(str::trim).filter(|s| !s.is_empty()) else {
        return String::new();
    };
    let Ok(dt) = DateTime::parse_from_rfc3339(s).map(|d| d.with_timezone(&Utc)) else {
        return String::new();
    };
    let secs = (dt - Utc::now()).num_seconds();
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

fn fetch_gemini_models(api_key: &str) -> Result<Vec<GeminiModelInfo>, String> {
    let url = format!(
        "https://generativelanguage.googleapis.com/v1beta/models?key={api_key}"
    );
    let resp = ureq::get(&url)
        .set("Accept", "application/json")
        .timeout(Duration::from_secs(20))
        .call();

    let json: serde_json::Value = match resp {
        Ok(r) => r
            .into_json::<serde_json::Value>()
            .map_err(|e| format!("Lỗi đọc JSON Gemini: {e}"))?,
        Err(ureq::Error::Status(code, _)) => {
            return if code == 400 || code == 401 || code == 403 {
                Err(format!("Gemini API key không hợp lệ hoặc bị từ chối (HTTP {code})"))
            } else {
                Err(format!("Gemini API HTTP lỗi {code}"))
            };
        }
        Err(e) => return Err(format!("Lỗi kết nối Gemini API: {e}")),
    };

    let arr = json
        .get("models")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "Phản hồi Gemini API không chứa danh sách models.".to_string())?;

    let mut out = Vec::new();
    for item in arr {
        let Some(name) = item.get("name").and_then(|v| v.as_str()) else {
            continue;
        };
        let lower_name = name.to_lowercase();
        if !lower_name.contains("gemini") {
            continue;
        }
        let supports_generate = item
            .get("supportedGenerationMethods")
            .and_then(|v| v.as_array())
            .map(|methods| {
                methods
                    .iter()
                    .any(|m| m.as_str() == Some("generateContent"))
            })
            .unwrap_or(false);
        if !supports_generate {
            continue;
        }

        let display_name = item
            .get("displayName")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format_gemini_model_name(name));

        let version = item
            .get("version")
            .and_then(|v| v.as_str())
            .map(str::to_string);
        let input_token_limit = item.get("inputTokenLimit").and_then(|v| v.as_i64());
        let output_token_limit = item.get("outputTokenLimit").and_then(|v| v.as_i64());

        out.push(GeminiModelInfo {
            id: name.to_string(),
            display_name,
            version,
            input_token_limit,
            output_token_limit,
        });
    }

    out.sort_by(|a, b| b.display_name.cmp(&a.display_name));
    Ok(out)
}

fn format_gemini_model_name(raw: &str) -> String {
    let trimmed = raw.strip_prefix("models/").unwrap_or(raw);
    trimmed
        .split('-')
        .map(|part| {
            let mut chars = part.chars();
            match chars.next() {
                None => String::new(),
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}
