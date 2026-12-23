//! Google AI Studio Usage Tracking Service (Windows, v2.8.0).
//! Tracks Google AI Studio independently from Antigravity & Gemini Web:
//! 1) Browser Extension (`content_aistudio.js` on `aistudio.google.com`)
//! 2) Google Cloud Monitoring API via OAuth (`generativelanguage.googleapis.com` RPD/RPM/429)

use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Duration as ChronoDuration, Local, Utc};
use serde_json::Value;

use crate::agy_oauth;
use crate::db::{NewUsageEvent, UsageDatabase};
use crate::storage;

const K_ACCESS: &str = "aistudio_oauth_access";
const K_REFRESH: &str = "aistudio_oauth_refresh";
const K_EXPIRES: &str = "aistudio_oauth_expires";
const K_EMAIL: &str = "aistudio_oauth_email";
const K_PROJECT: &str = "aistudio_gcp_project";
const K_DAILY_LIMIT: &str = "aistudio_daily_rpd_limit";

#[derive(Clone, Debug, Default)]
pub struct AiStudioState {
    pub signed_in: bool,
    pub email: Option<String>,
    pub project_id: String,
    pub daily_limit: i64,
    pub requests_today: i64,
    pub requests_last_minute: i64,
    pub errors_429_today: i64,
    pub web_prompts_24h: usize,
    pub web_rate_limit_percent: Option<f64>,
    pub web_rpd_used: Option<i64>,
    pub web_rpd_limit: Option<i64>,
    pub last_updated: Option<String>,
    pub error: Option<String>,
    pub billing_required: bool,
}

impl AiStudioState {
    pub fn effective_used_percent(&self) -> f64 {
        if !self.signed_in || self.billing_required {
            if let Some(p) = self.web_rate_limit_percent {
                return p.clamp(0.0, 100.0);
            }
            if let (Some(u), Some(l)) = (self.web_rpd_used, self.web_rpd_limit) {
                if l > 0 {
                    return ((u as f64 / l as f64) * 100.0).clamp(0.0, 100.0);
                }
            }
            return 0.0;
        }
        if self.daily_limit <= 0 {
            return 0.0;
        }
        ((self.requests_today as f64 / self.daily_limit as f64) * 100.0).clamp(0.0, 100.0)
    }
}

#[derive(Clone)]
pub struct AiStudioService {
    pub state: Arc<Mutex<AiStudioState>>,
    db: Arc<Mutex<UsageDatabase>>,
    last_recorded_api_reqs: Arc<Mutex<Option<i64>>>,
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn pct_encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

impl AiStudioService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let signed_in = storage::get_secret(K_REFRESH)
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false)
            || storage::get_secret(K_ACCESS)
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
        let email = storage::get_secret(K_EMAIL).filter(|s| !s.trim().is_empty());
        let project_id = storage::get_secret(K_PROJECT).unwrap_or_default();
        let daily_limit = storage::get_secret(K_DAILY_LIMIT)
            .and_then(|s| s.trim().parse::<i64>().ok())
            .filter(|&v| v > 0)
            .unwrap_or(1500);
        let web_prompts_24h = db
            .lock()
            .map(|d| d.count_provider_events("AI Studio", 24))
            .unwrap_or(0);

        Self {
            state: Arc::new(Mutex::new(AiStudioState {
                signed_in,
                email,
                project_id,
                daily_limit,
                web_prompts_24h,
                ..Default::default()
            })),
            db,
            last_recorded_api_reqs: Arc::new(Mutex::new(None)),
        }
    }

    pub fn snapshot(&self) -> AiStudioState {
        self.state.lock().map(|s| s.clone()).unwrap_or_default()
    }

    pub fn set_config(&self, project_id: &str, daily_limit: Option<i64>) {
        let pid = project_id.trim().to_string();
        if pid.is_empty() {
            storage::delete_secret(K_PROJECT);
        } else {
            storage::set_secret(K_PROJECT, &pid);
        }
        if let Some(lim) = daily_limit.filter(|&v| v >= 10) {
            storage::set_secret(K_DAILY_LIMIT, &lim.to_string());
            if let Ok(mut st) = self.state.lock() {
                st.daily_limit = lim;
            }
        }
        if let Ok(mut st) = self.state.lock() {
            st.project_id = pid;
            st.error = None;
        }
        if let Ok(mut last) = self.last_recorded_api_reqs.lock() {
            *last = None;
        }
    }

    pub fn login_google_cloud_blocking(&self) -> Result<(), String> {
        let tokens = agy_oauth::login_via_browser()?;
        storage::set_secret(K_ACCESS, &tokens.access_token);
        if let Some(rt) = tokens.refresh_token.as_deref().filter(|s| !s.is_empty()) {
            storage::set_secret(K_REFRESH, rt);
        }
        storage::set_secret(K_EXPIRES, &tokens.expires_at.to_string());

        let email = fetch_user_email(&tokens.access_token);
        if let Some(ref em) = email {
            storage::set_secret(K_EMAIL, em);
        }

        let current_pid = self
            .state
            .lock()
            .map(|s| s.project_id.clone())
            .unwrap_or_default();
        let discovered = if current_pid.is_empty() {
            discover_default_project(&tokens.access_token)
        } else {
            None
        };
        if let Some(ref pid) = discovered {
            storage::set_secret(K_PROJECT, pid);
        }

        if let Ok(mut st) = self.state.lock() {
            st.signed_in = true;
            if email.is_some() {
                st.email = email;
            }
            if let Some(pid) = discovered {
                st.project_id = pid;
            }
            st.error = None;
        }
        self.refresh_blocking();
        Ok(())
    }

    pub fn logout(&self) {
        storage::delete_secret(K_ACCESS);
        storage::delete_secret(K_REFRESH);
        storage::delete_secret(K_EXPIRES);
        storage::delete_secret(K_EMAIL);
        if let Ok(mut st) = self.state.lock() {
            st.signed_in = false;
            st.email = None;
            st.requests_today = 0;
            st.requests_last_minute = 0;
            st.errors_429_today = 0;
            st.error = None;
        }
        if let Ok(mut last) = self.last_recorded_api_reqs.lock() {
            *last = None;
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_web_event(
        &self,
        account_email: Option<&str>,
        model: Option<&str>,
        effort: Option<&str>,
        scope: Option<&str>,
        conversation_id: Option<&str>,
        conversation_title: Option<&str>,
        prompt_content: Option<&str>,
        surface: Option<&str>,
        used_percent: Option<f64>,
        rpd_used: Option<i64>,
        rpd_limit: Option<i64>,
    ) {
        let acct_email = account_email.map(str::trim).filter(|s| !s.is_empty());
        let acct_id = format!(
            "aistudio:{}",
            acct_email.unwrap_or("web").to_ascii_lowercase()
        );
        let acct_label = acct_email.unwrap_or("Google AI Studio").to_string();
        let model_clean = model
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Gemini API")
            .to_string();
        let scope_clean = scope
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("AI Studio Web")
            .to_string();
        let surface_clean = surface
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Web (AI Studio)")
            .to_string();

        if let (Some(cid), Some(t)) = (conversation_id, conversation_title) {
            if !cid.trim().is_empty() && !t.trim().is_empty() && Some(t) != prompt_content {
                if let Ok(db) = self.db.lock() {
                    db.sync_conversation_title(cid, t);
                }
            }
        }

        let effective_pct = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(p) = used_percent {
                st.web_rate_limit_percent = Some(p);
            }
            if let Some(u) = rpd_used {
                st.web_rpd_used = Some(u);
            }
            if let Some(l) = rpd_limit.filter(|&v| v > 0) {
                st.web_rpd_limit = Some(l);
                if st.daily_limit == 1500 {
                    st.daily_limit = l;
                }
            }
            st.last_updated = Some(Local::now().format("%H:%M:%S").to_string());
            used_percent.unwrap_or_else(|| st.effective_used_percent())
        };

        let is_rate_limit_sync = scope_clean.to_ascii_lowercase().contains("rate limit");
        if !is_rate_limit_sync {
            if let Ok(db) = self.db.lock() {
                db.record_event_allow_zero(NewUsageEvent {
                    provider: "AI Studio".to_string(),
                    account_id: acct_id,
                    account_label: acct_label,
                    model: model_clean,
                    effort: effort.unwrap_or("Standard").to_string(),
                    scope: scope_clean,
                    conversation_id: conversation_id.map(str::to_string),
                    conversation_title: conversation_title.map(str::to_string),
                    prompt_content: prompt_content.map(str::to_string),
                    surface: surface_clean,
                    old_percent: effective_pct,
                    new_percent: effective_pct,
                    resets_at: None,
                });
                let cnt = db.count_provider_events("AI Studio", 24);
                if let Ok(mut st) = self.state.lock() {
                    st.web_prompts_24h = cnt;
                }
            }
        }
    }

    pub fn refresh_blocking(&self) {
        if let Ok(db) = self.db.lock() {
            let cnt = db.count_provider_events("AI Studio", 24);
            if let Ok(mut st) = self.state.lock() {
                st.web_prompts_24h = cnt;
            }
        }

        let (signed_in, mut project_id, daily_limit, email) = {
            let Ok(st) = self.state.lock() else { return };
            (
                st.signed_in,
                st.project_id.trim().to_string(),
                st.daily_limit,
                st.email.clone(),
            )
        };
        if !signed_in {
            return;
        }

        let Some(token) = valid_access_token() else {
            if let Ok(mut st) = self.state.lock() {
                st.error = Some("Phiên OAuth Google Cloud đã hết hạn. Vui lòng đăng nhập lại.".to_string());
            }
            return;
        };

        if project_id.is_empty() {
            if let Some(pid) = discover_default_project(&token) {
                storage::set_secret(K_PROJECT, &pid);
                project_id = pid.clone();
                if let Ok(mut st) = self.state.lock() {
                    st.project_id = pid;
                }
            } else {
                if let Ok(mut st) = self.state.lock() {
                    st.error = Some("Chưa chọn GCP Project ID (vd: gen-lang-client-...).".to_string());
                }
                return;
            }
        }

        match fetch_monitoring_stats(&project_id, &token) {
            Ok((reqs_day, reqs_min, errs_429)) => {
                if let Ok(mut st) = self.state.lock() {
                    st.requests_today = reqs_day;
                    st.requests_last_minute = reqs_min;
                    st.errors_429_today = errs_429;
                    st.last_updated = Some(Local::now().format("%H:%M:%S").to_string());
                    st.billing_required = false;
                    st.error = None;
                }

                let prev_opt = self.last_recorded_api_reqs.lock().ok().and_then(|g| *g);
                if let Some(prev) = prev_opt {
                    if reqs_day > prev && daily_limit > 0 {
                        let old_p = ((prev as f64 / daily_limit as f64) * 100.0).clamp(0.0, 100.0);
                        let new_p = ((reqs_day as f64 / daily_limit as f64) * 100.0).clamp(0.0, 100.0);
                        let delta_req = reqs_day - prev;
                        if let Ok(db) = self.db.lock() {
                            db.record_event_allow_zero(NewUsageEvent {
                                provider: "AI Studio".to_string(),
                                account_id: format!("aistudio:gcp:{project_id}"),
                                account_label: email.unwrap_or_else(|| project_id.clone()),
                                model: format!("Gemini API ({project_id})"),
                                effort: "API".to_string(),
                                scope: "AI Studio · RPD".to_string(),
                                conversation_id: None,
                                conversation_title: Some(format!(
                                    "Google AI Studio API (+{delta_req} req)"
                                )),
                                prompt_content: Some(format!(
                                    "Project {project_id}: {reqs_day}/{daily_limit} RPD · {reqs_min} RPM · {errs_429} lỗi 429"
                                )),
                                surface: "API (AI Studio)".to_string(),
                                old_percent: old_p,
                                new_percent: new_p,
                                resets_at: None,
                            });
                        }
                    }
                }
                if let Ok(mut last) = self.last_recorded_api_reqs.lock() {
                    *last = Some(reqs_day);
                }
            }
            Err(e) => {
                if let Ok(mut st) = self.state.lock() {
                    if e == "BILLING_REQUIRED" {
                        st.billing_required = true;
                        st.error = None;
                    } else {
                        st.billing_required = false;
                        st.error = Some(e);
                    }
                }
            }
        }
    }
}

fn valid_access_token() -> Option<String> {
    let now = now_secs();
    if let (Some(tok), Some(exp_str)) = (storage::get_secret(K_ACCESS), storage::get_secret(K_EXPIRES)) {
        if !tok.trim().is_empty() {
            if let Ok(exp) = exp_str.trim().parse::<u64>() {
                if exp > now + 120 {
                    return Some(tok);
                }
            }
        }
    }
    let rt = storage::get_secret(K_REFRESH)?;
    if rt.trim().is_empty() {
        return storage::get_secret(K_ACCESS);
    }
    match agy_oauth::refresh_access_token(&rt) {
        Ok(tokens) => {
            storage::set_secret(K_ACCESS, &tokens.access_token);
            storage::set_secret(K_EXPIRES, &tokens.expires_at.to_string());
            if let Some(new_rt) = tokens.refresh_token.as_deref().filter(|s| !s.is_empty()) {
                storage::set_secret(K_REFRESH, new_rt);
            }
            Some(tokens.access_token)
        }
        Err(_) => None,
    }
}

fn fetch_user_email(access_token: &str) -> Option<String> {
    let resp = ureq::get("https://www.googleapis.com/oauth2/v2/userinfo")
        .set("Authorization", &format!("Bearer {access_token}"))
        .timeout(Duration::from_secs(10))
        .call()
        .ok()?;
    let val: Value = resp.into_json().ok()?;
    val.get("email")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn discover_default_project(access_token: &str) -> Option<String> {
    let resp = ureq::get("https://cloudresourcemanager.googleapis.com/v1/projects?filter=lifecycleState:ACTIVE")
        .set("Authorization", &format!("Bearer {access_token}"))
        .timeout(Duration::from_secs(12))
        .call()
        .ok()?;
    let val: Value = resp.into_json().ok()?;
    let arr = val.get("projects")?.as_array()?;
    let mut ids: Vec<String> = arr
        .iter()
        .filter_map(|p| p.get("projectId").and_then(|v| v.as_str()).map(str::to_string))
        .collect();
    ids.sort_by(|a, b| {
        let ag = a.starts_with("gen-lang-client-");
        let bg = b.starts_with("gen-lang-client-");
        bg.cmp(&ag).then_with(|| a.cmp(b))
    });
    ids.into_iter().next()
}

fn fetch_monitoring_stats(project_id: &str, access_token: &str) -> Result<(i64, i64, i64), String> {
    let now = Utc::now();
    // Rolling 24h window (UTC) for daily request monitoring
    let start = now - ChronoDuration::hours(24);
    let start_str = start.to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
    let end_str = now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true);

    let filter = r#"metric.type="serviceruntime.googleapis.com/api/request_count" AND resource.labels.service="generativelanguage.googleapis.com""#;
    let url = format!(
        "https://monitoring.googleapis.com/v3/projects/{}/timeSeries?filter={}&interval.startTime={}&interval.endTime={}&aggregation.alignmentPeriod=60s&aggregation.perSeriesAligner=ALIGN_SUM",
        pct_encode(project_id),
        pct_encode(filter),
        pct_encode(&start_str),
        pct_encode(&end_str),
    );

    let resp = match ureq::get(&url)
        .set("Authorization", &format!("Bearer {access_token}"))
        .set("X-Goog-User-Project", project_id)
        .timeout(Duration::from_secs(15))
        .call()
    {
        Ok(r) => r,
        Err(ureq::Error::Status(code, r)) => {
            let body = r.into_string().unwrap_or_default();
            let lower = body.to_lowercase();
            if code == 403
                && (lower.contains("requires billing")
                    || lower.contains("billing to be enabled")
                    || lower.contains("billing_disabled"))
            {
                return Err("BILLING_REQUIRED".to_string());
            }
            if code == 403
                && (lower.contains("has not been used in project")
                    || lower.contains("is disabled")
                    || lower.contains("service_disabled"))
            {
                return Err(format!(
                    "Chưa bật Cloud Monitoring API cho project {project_id}. Hãy bật tại https://console.cloud.google.com/apis/library/monitoring.googleapis.com?project={project_id}"
                ));
            }
            return Err(format!("Cloud Monitoring HTTP {code}"));
        }
        Err(e) => return Err(format!("Lỗi Cloud Monitoring: {e}")),
    };
    let root: Value = resp
        .into_json()
        .map_err(|e| format!("Lỗi parse Cloud Monitoring JSON: {e}"))?;

    let mut total_day: i64 = 0;
    let mut total_last_min: i64 = 0;
    let mut total_429: i64 = 0;
    let two_min_ago = now - ChronoDuration::seconds(120);

    if let Some(series) = root.get("timeSeries").and_then(|v| v.as_array()) {
        for ts in series {
            let is_429 = ts
                .get("metric")
                .and_then(|m| m.get("labels"))
                .and_then(|l| l.get("response_code"))
                .and_then(|v| v.as_str())
                == Some("429");
            if let Some(points) = ts.get("points").and_then(|v| v.as_array()) {
                for pt in points {
                    let val_obj = pt.get("value");
                    let count = val_obj
                        .and_then(|v| v.get("int64Value"))
                        .and_then(|v| {
                            v.as_i64()
                                .or_else(|| v.as_str().and_then(|s| s.parse::<i64>().ok()))
                        })
                        .or_else(|| {
                            val_obj
                                .and_then(|v| v.get("doubleValue"))
                                .and_then(|v| v.as_f64())
                                .map(|d| d.round() as i64)
                        })
                        .unwrap_or(0);
                    total_day += count;
                    if is_429 {
                        total_429 += count;
                    }
                    if let Some(end_t) = pt
                        .get("interval")
                        .and_then(|i| i.get("endTime"))
                        .and_then(|v| v.as_str())
                    {
                        if let Ok(dt) = DateTime::parse_from_rfc3339(end_t) {
                            if dt.with_timezone(&Utc) >= two_min_ago {
                                total_last_min += count;
                            }
                        }
                    }
                }
            }
        }
    }

    Ok((total_day, total_last_min, total_429))
}
