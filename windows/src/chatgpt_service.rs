//! ChatGPT usage via OpenAI (Codex) OAuth sign-in.
//! The user signs in with their own ChatGPT account in the browser (PKCE, loopback),
//! tokens are kept DPAPI-encrypted via `storage`, and the 5h / weekly windows are read from
//! the ChatGPT backend usage endpoint.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::windows::process::CommandExt;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine;
use chrono::{DateTime, Local};
use sha2::{Digest, Sha256};

use crate::db::{AccountRecord, NewUsageEvent, UsageDatabase};
use crate::storage;
use crate::surface;

const CLIENT_ID: &str = "app_EMoamEEZ73f0CkXaXp7hrann";
const ISSUER: &str = "https://auth.openai.com";
const SCOPE: &str = "openid profile email offline_access";
const USAGE_URL: &str = "https://chatgpt.com/backend-api/wham/usage";
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

const K_ACCESS: &str = "chatgpt:access";
const K_REFRESH: &str = "chatgpt:refresh";
const K_EXPIRY: &str = "chatgpt:expiry";
const K_ACCOUNT: &str = "chatgpt:account_id";
const K_EMAIL: &str = "chatgpt:email";
const IDLE_POLL_INTERVAL_SECS: u64 = 90;
const PENDING_PROMPT_TTL: Duration = Duration::from_secs(2700);
const BURST_OFFSETS_SECS: &[u64] = &[
    6, 14, 28, 50, 90, 150, 240, 360, 480, 600, 900, 1200, 1800, 2400,
];

#[derive(Debug, Clone)]
struct PendingPrompt {
    at: Instant,
    model: Option<String>,
    conversation_id: Option<String>,
    conversation_title: Option<String>,
    prompt: Option<String>,
    surface: Option<String>,
}

#[derive(Debug, Clone)]
pub struct ChatGptWindow {
    pub label: String,
    pub used_percent: f64,
    pub remaining_percent: f64,
    pub reset_text: String,
}

#[derive(Debug, Clone)]
pub struct ChatGptState {
    pub signed_in: bool,
    pub loading: bool,
    pub error: Option<String>,
    pub email: Option<String>,
    pub plan: Option<String>,
    pub windows: Vec<ChatGptWindow>,
    pub last_updated: Option<DateTime<Local>>,
}

#[derive(Clone)]
pub struct ChatGptService {
    pub state: Arc<Mutex<ChatGptState>>,
    db: Arc<Mutex<UsageDatabase>>,
    last_window_percents: Arc<Mutex<HashMap<String, f64>>>,
    refresh_lock: Arc<Mutex<()>>,
    on_update: Arc<Mutex<Option<Box<dyn Fn() + Send + Sync>>>>,
    pending_prompts: Arc<Mutex<Vec<PendingPrompt>>>,
    burst_generation: Arc<AtomicU64>,
    last_poll_at: Arc<Mutex<Option<Instant>>>,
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
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn pct_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out: Vec<u8> = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("");
                if let Ok(v) = u8::from_str_radix(hex, 16) {
                    out.push(v);
                    i += 3;
                } else {
                    out.push(b'%');
                    i += 1;
                }
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn query_param(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|kv| {
        let (k, v) = kv.split_once('=')?;
        (k == key).then(|| pct_decode(v))
    })
}

fn b64url(bytes: &[u8]) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

fn random_bytes(n: usize) -> Vec<u8> {
    // Seed from high-resolution time + address entropy, expanded with SHA-256.
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let stack_addr = &nanos as *const _ as usize;
    let mut out = Vec::new();
    let mut counter: u32 = 0;
    while out.len() < n {
        let mut h = Sha256::new();
        h.update(nanos.to_le_bytes());
        h.update(stack_addr.to_le_bytes());
        h.update(std::process::id().to_le_bytes());
        h.update(counter.to_le_bytes());
        out.extend_from_slice(&h.finalize());
        counter += 1;
    }
    out.truncate(n);
    out
}

fn jwt_claims(token: &str) -> Option<serde_json::Value> {
    let payload = token.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn account_id_from(tokens: &[&str]) -> Option<String> {
    for t in tokens {
        if let Some(c) = jwt_claims(t) {
            if let Some(id) = c
                .get("https://api.openai.com/auth")
                .and_then(|a| a.get("chatgpt_account_id"))
                .and_then(|v| v.as_str())
            {
                return Some(id.to_string());
            }
        }
    }
    None
}

fn email_from(tokens: &[&str]) -> Option<String> {
    for t in tokens {
        if let Some(c) = jwt_claims(t) {
            let e = c
                .get("email")
                .and_then(|v| v.as_str())
                .or_else(|| {
                    c.get("https://api.openai.com/profile")
                        .and_then(|p| p.get("email"))
                        .and_then(|v| v.as_str())
                });
            if let Some(e) = e {
                if e.contains('@') {
                    return Some(e.to_string());
                }
            }
        }
    }
    None
}

fn store_tokens(json: &serde_json::Value) -> Result<(), String> {
    let access = json
        .get("access_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "OpenAI không trả về access_token.".to_string())?;
    let id_token = json.get("id_token").and_then(|v| v.as_str()).unwrap_or("");
    let expires_in = json.get("expires_in").and_then(|v| v.as_u64()).unwrap_or(3600);

    storage::set_secret(K_ACCESS, access);
    storage::set_secret(K_EXPIRY, &(now_secs() + expires_in).to_string());
    if let Some(rt) = json.get("refresh_token").and_then(|v| v.as_str()) {
        storage::set_secret(K_REFRESH, rt);
    }
    if let Some(acc) = account_id_from(&[id_token, access]) {
        storage::set_secret(K_ACCOUNT, &acc);
    }
    if let Some(em) = email_from(&[id_token, access]) {
        storage::set_secret(K_EMAIL, &em);
    }
    Ok(())
}

fn http_err(prefix: &str, e: ureq::Error) -> String {
    match e {
        ureq::Error::Status(code, r) => {
            let body = r.into_string().unwrap_or_default();
            let short: String = body
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(200)
                .collect();
            format!("{prefix} (HTTP {code}): {short}")
        }
        other => format!("{prefix}: {other}"),
    }
}

fn refresh_tokens() -> Result<(), String> {
    let rt = storage::get_secret(K_REFRESH)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| "Chưa đăng nhập ChatGPT.".to_string())?;
    let resp = ureq::post(&format!("{ISSUER}/oauth/token"))
        .timeout(Duration::from_secs(15))
        .send_json(serde_json::json!({
            "client_id": CLIENT_ID,
            "grant_type": "refresh_token",
            "refresh_token": rt,
        }))
        .map_err(|e| http_err("Không làm mới được phiên ChatGPT, hãy đăng nhập lại", e))?;
    let json = resp
        .into_json::<serde_json::Value>()
        .map_err(|e| format!("Lỗi đọc phản hồi token: {e}"))?;
    store_tokens(&json)
}

fn valid_access_token() -> Result<String, String> {
    let expiry: u64 = storage::get_secret(K_EXPIRY)
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(0);
    let token = storage::get_secret(K_ACCESS).filter(|s| !s.trim().is_empty());
    if token.is_none() || expiry < now_secs() + 90 {
        refresh_tokens()?;
    }
    storage::get_secret(K_ACCESS)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| "Chưa đăng nhập ChatGPT.".to_string())
}

fn open_browser(url: &str) {
    let _ = Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", url])
        .creation_flags(CREATE_NO_WINDOW)
        .spawn();
}

fn respond(stream: &mut TcpStream, ok: bool) {
    let msg = if ok {
        "<h2>Usage Follow: Dang nhap ChatGPT thanh cong.</h2><p>Ban co the dong tab nay.</p>"
    } else {
        "<h2>Usage Follow: Dang nhap that bai.</h2>"
    };
    let body = format!("<html><body style=\"font-family:system-ui;padding:40px\">{msg}</body></html>");
    let resp = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
    let _ = stream.write_all(resp.as_bytes());
}

/// Browser sign-in (PKCE). Blocks up to 3 minutes waiting for the loopback callback.
fn login_via_browser() -> Result<(), String> {
    let (listener, port) = [1455u16, 1457u16]
        .iter()
        .find_map(|p| TcpListener::bind(("127.0.0.1", *p)).ok().map(|l| (l, *p)))
        .ok_or_else(|| {
            "Cổng 1455/1457 đang bận (có thể Codex CLI đang đăng nhập). Hãy đóng nó rồi thử lại.".to_string()
        })?;
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;

    let redirect_uri = format!("http://127.0.0.1:{port}/auth/callback");
    let verifier = b64url(&random_bytes(64));
    let challenge = b64url(&Sha256::digest(verifier.as_bytes()));
    let state = b64url(&random_bytes(32));

    let url = format!(
        "{ISSUER}/oauth/authorize?response_type=code&client_id={}&redirect_uri={}&scope={}&code_challenge={}&code_challenge_method=S256&id_token_add_organizations=true&codex_cli_simplified_flow=true&state={}&originator=codex_cli_rs",
        pct_encode(CLIENT_ID),
        pct_encode(&redirect_uri),
        pct_encode(SCOPE),
        pct_encode(&challenge),
        pct_encode(&state)
    );
    open_browser(&url);

    let deadline = Instant::now() + Duration::from_secs(180);
    loop {
        if Instant::now() > deadline {
            return Err("Hết thời gian chờ đăng nhập ChatGPT (3 phút).".to_string());
        }
        match listener.accept() {
            Ok((mut stream, _)) => {
                let _ = stream.set_nonblocking(false);
                let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
                let mut buf = [0u8; 8192];
                let n = stream.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                let target = req
                    .lines()
                    .next()
                    .unwrap_or("")
                    .split_whitespace()
                    .nth(1)
                    .unwrap_or("")
                    .to_string();
                if !target.starts_with("/auth/callback") {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                    continue;
                }
                let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
                if let Some(err) = query_param(query, "error") {
                    respond(&mut stream, false);
                    return Err(format!("OpenAI từ chối đăng nhập: {err}"));
                }
                if query_param(query, "state").unwrap_or_default() != state {
                    respond(&mut stream, false);
                    return Err("State OAuth không khớp.".to_string());
                }
                let Some(code) = query_param(query, "code") else {
                    respond(&mut stream, false);
                    return Err("Callback OAuth thiếu mã xác thực.".to_string());
                };

                let res = ureq::post(&format!("{ISSUER}/oauth/token"))
                    .timeout(Duration::from_secs(20))
                    .send_form(&[
                        ("grant_type", "authorization_code"),
                        ("code", code.as_str()),
                        ("redirect_uri", redirect_uri.as_str()),
                        ("client_id", CLIENT_ID),
                        ("code_verifier", verifier.as_str()),
                    ]);
                let result = match res {
                    Ok(r) => r
                        .into_json::<serde_json::Value>()
                        .map_err(|e| format!("Lỗi đọc phản hồi token: {e}"))
                        .and_then(|j| store_tokens(&j)),
                    Err(e) => Err(http_err("OpenAI từ chối đổi mã", e)),
                };
                respond(&mut stream, result.is_ok());
                return result;
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(150));
            }
            Err(e) => return Err(format!("Lỗi callback OAuth: {e}")),
        }
    }
}

fn window_label(secs: i64) -> String {
    match secs {
        s if (17_000..=19_000).contains(&s) => "5h limit".to_string(),
        s if (600_000..=610_000).contains(&s) => "Weekly limit".to_string(),
        s if (2_400_000..=2_700_000).contains(&s) => "30d limit".to_string(),
        s if s >= 86_400 && s % 86_400 == 0 => format!("{}d limit", s / 86_400),
        s if s > 0 && s % 3600 == 0 => format!("{}h limit", s / 3600),
        _ => "Limit".to_string(),
    }
}

fn reset_text(secs: i64) -> String {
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

fn parse_window(v: &serde_json::Value) -> Option<ChatGptWindow> {
    let used = v.get("used_percent").and_then(|x| x.as_f64())?;
    let window_secs = v.get("limit_window_seconds").and_then(|x| x.as_i64()).unwrap_or(0);
    let reset_after = v.get("reset_after_seconds").and_then(|x| x.as_i64()).or_else(|| {
        v.get("reset_at")
            .and_then(|x| x.as_i64())
            .map(|at| at - now_secs() as i64)
    });
    let used = used.clamp(0.0, 100.0);
    Some(ChatGptWindow {
        label: window_label(window_secs),
        used_percent: used,
        remaining_percent: 100.0 - used,
        reset_text: reset_after.map(reset_text).unwrap_or_default(),
    })
}

fn fetch_usage() -> Result<(Option<String>, Vec<ChatGptWindow>), String> {
    let token = valid_access_token()?;
    let mut req = ureq::get(USAGE_URL)
        .set("Authorization", &format!("Bearer {token}"))
        .set("Accept", "application/json")
        .set("User-Agent", "codex_cli_rs")
        .timeout(Duration::from_secs(15));
    if let Some(acc) = storage::get_secret(K_ACCOUNT).filter(|s| !s.is_empty()) {
        req = req.set("ChatGPT-Account-Id", &acc);
    }
    let json = match req.call() {
        Ok(r) => r
            .into_json::<serde_json::Value>()
            .map_err(|e| format!("Lỗi đọc JSON usage ChatGPT: {e}"))?,
        Err(ureq::Error::Status(401, _)) | Err(ureq::Error::Status(403, _)) => {
            return Err("ChatGPT từ chối token (401/403). Hãy bấm đăng nhập lại.".to_string())
        }
        Err(e) => return Err(http_err("Lỗi gọi usage ChatGPT", e)),
    };

    let plan = json
        .get("plan_type")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let mut windows = Vec::new();
    if let Some(rl) = json.get("rate_limit") {
        for key in ["primary_window", "secondary_window"] {
            if let Some(w) = rl.get(key).and_then(parse_window) {
                windows.push(w);
            }
        }
    }
    if windows.is_empty() {
        let raw: String = json.to_string().chars().take(250).collect();
        return Err(format!("Usage ChatGPT không có cửa sổ giới hạn nhận diện được: {raw}"));
    }
    windows.sort_by_key(|w| if !w.label.starts_with("5h") { 0 } else { 1 });
    Ok((plan, windows))
}

impl ChatGptService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let signed_in = storage::get_secret(K_REFRESH).is_some();
        Self {
            state: Arc::new(Mutex::new(ChatGptState {
                signed_in,
                loading: false,
                error: None,
                email: storage::get_secret(K_EMAIL),
                plan: None,
                windows: Vec::new(),
                last_updated: None,
            })),
            db,
            last_window_percents: Arc::new(Mutex::new(HashMap::new())),
            refresh_lock: Arc::new(Mutex::new(())),
            on_update: Arc::new(Mutex::new(None)),
            pending_prompts: Arc::new(Mutex::new(Vec::new())),
            burst_generation: Arc::new(AtomicU64::new(0)),
            last_poll_at: Arc::new(Mutex::new(None)),
        }
    }

    pub fn ingest_web_prompt(
        &self,
        model: Option<&str>,
        conversation_id: Option<&str>,
        conversation_title: Option<&str>,
        prompt_content: Option<&str>,
        surface_in: Option<&str>,
    ) {
        let (signed_in, email, current_pct) = match self.state.lock() {
            Ok(st) => (
                st.signed_in,
                st.email.clone(),
                st.windows.first().map(|w| w.used_percent).unwrap_or(0.0),
            ),
            Err(_) => return,
        };

        let acct_id = format!(
            "chatgpt:{}",
            email.as_deref().unwrap_or("default").to_ascii_lowercase()
        );
        let acct_label = email.unwrap_or_else(|| "ChatGPT".to_string());
        let model_clean = model
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("ChatGPT")
            .to_string();
        let surf_clean = surface_in
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Web (ChatGPT)")
            .to_string();

        if let Ok(db) = self.db.lock() {
            let _ = db.record_event_allow_zero(NewUsageEvent {
                provider: "ChatGPT".to_string(),
                account_id: acct_id,
                account_label: acct_label,
                model: model_clean.clone(),
                effort: "Standard".to_string(),
                scope: "Prompt".to_string(),
                conversation_id: conversation_id
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string),
                conversation_title: conversation_title
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string),
                prompt_content: prompt_content
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string),
                surface: surf_clean.clone(),
                old_percent: current_pct,
                new_percent: current_pct,
                resets_at: None,
            });
        }

        if let Ok(mut q) = self.pending_prompts.lock() {
            let now = Instant::now();
            q.retain(|p| now.duration_since(p.at) <= PENDING_PROMPT_TTL);
            q.push(PendingPrompt {
                at: now,
                model: Some(model_clean),
                conversation_id: conversation_id
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string),
                conversation_title: conversation_title
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string),
                prompt: prompt_content
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string),
                surface: Some(surf_clean),
            });
            if q.len() > 10 {
                let excess = q.len() - 10;
                q.drain(0..excess);
            }
        }

        if !signed_in {
            return;
        }

        let gen = self.burst_generation.fetch_add(1, Ordering::SeqCst) + 1;
        let svc = self.clone();
        thread::spawn(move || {
            let mut prev_offset = 0u64;
            for &offset in BURST_OFFSETS_SECS {
                let wait = offset.saturating_sub(prev_offset);
                prev_offset = offset;
                if wait > 0 {
                    thread::sleep(Duration::from_secs(wait));
                }
                if svc.burst_generation.load(Ordering::SeqCst) != gen {
                    return;
                }
                let has_pending = svc
                    .pending_prompts
                    .lock()
                    .map(|q| !q.is_empty())
                    .unwrap_or(false);
                if !has_pending {
                    return;
                }
                svc.refresh_blocking();
            }
        });
    }

    pub fn refresh_background_if_due(&self) {
        let due = self
            .last_poll_at
            .lock()
            .ok()
            .map(|g| {
                g.map(|t| t.elapsed() >= Duration::from_secs(IDLE_POLL_INTERVAL_SECS))
                    .unwrap_or(true)
            })
            .unwrap_or(true);
        if due {
            self.refresh_blocking();
        }
    }

    pub fn list_state(&self) -> ChatGptState {
        self.state.lock().map(|s| s.clone()).unwrap()
    }

    #[allow(dead_code)]
    pub fn set_on_update<F>(&self, cb: F)
    where
        F: Fn() + Send + Sync + 'static,
    {
        if let Ok(mut g) = self.on_update.lock() {
            *g = Some(Box::new(cb));
        }
    }

    pub fn login(&self) -> Result<(), String> {
        login_via_browser()?;
        let email = storage::get_secret(K_EMAIL);
        if let Ok(mut st) = self.state.lock() {
            st.signed_in = true;
            st.error = None;
            st.email = email.clone();
        }
        if let Ok(db) = self.db.lock() {
            let acct_id = format!("chatgpt:{}", email.as_deref().unwrap_or("default"));
            let acct_label = email.clone().unwrap_or_else(|| "ChatGPT".to_string());
            let _ = db.upsert_account(&AccountRecord {
                id: acct_id,
                provider: "ChatGPT".to_string(),
                label: acct_label,
                email,
                org_id: None,
                enabled: true,
                created_at: Local::now().to_rfc3339(),
            });
        }
        Ok(())
    }

    pub fn logout(&self) {
        for k in [K_ACCESS, K_REFRESH, K_EXPIRY, K_ACCOUNT, K_EMAIL] {
            storage::delete_secret(k);
        }
        if let Ok(mut prev) = self.last_window_percents.lock() {
            prev.clear();
        }
        if let Ok(mut st) = self.state.lock() {
            st.signed_in = false;
            st.windows.clear();
            st.plan = None;
            st.email = None;
            st.error = None;
        }
    }

    pub fn refresh_blocking(&self) {
        let Ok(_guard) = self.refresh_lock.lock() else {
            return;
        };
        if storage::get_secret(K_REFRESH).is_none() && storage::get_secret(K_ACCESS).is_none() {
            if let Ok(mut st) = self.state.lock() {
                st.signed_in = false;
                st.loading = false;
            }
            return;
        }
        if let Ok(mut lp) = self.last_poll_at.lock() {
            *lp = Some(Instant::now());
        }
        if let Ok(mut st) = self.state.lock() {
            st.loading = true;
        }
        let res = fetch_usage();
        let mut recorded_inputs: Option<(Option<String>, Option<String>, Vec<ChatGptWindow>)> = None;
        if let Ok(mut st) = self.state.lock() {
            st.loading = false;
            st.signed_in = true;
            st.email = storage::get_secret(K_EMAIL).or(st.email.clone());
            match res {
                Ok((plan, windows)) => {
                    st.plan = plan.clone();
                    st.windows = windows.clone();
                    st.error = None;
                    st.last_updated = Some(Local::now());
                    recorded_inputs = Some((st.email.clone(), plan, windows));
                }
                Err(e) => st.error = Some(e),
            }
        }

        if let Some((email, plan, windows)) = recorded_inputs {
            let acct_id = format!("chatgpt:{}", email.as_deref().unwrap_or("default"));
            let acct_label = email.clone().unwrap_or_else(|| "ChatGPT".to_string());
            let model_name = plan
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|p| format!("ChatGPT ({p})"))
                .unwrap_or_else(|| "ChatGPT".to_string());

            if let Ok(db) = self.db.lock() {
                let _ = db.upsert_account(&AccountRecord {
                    id: acct_id.clone(),
                    provider: "ChatGPT".to_string(),
                    label: acct_label.clone(),
                    email: email.clone(),
                    org_id: None,
                    enabled: true,
                    created_at: Local::now().to_rfc3339(),
                });

                let pending_bundle: Option<(
                    Option<String>,
                    Option<String>,
                    Option<String>,
                    Option<String>,
                    Option<String>,
                )> = self.pending_prompts.lock().ok().and_then(|mut q| {
                    let now = Instant::now();
                    q.retain(|p| now.duration_since(p.at) <= PENDING_PROMPT_TTL);
                    let last = q.last()?.clone();
                    let texts: Vec<String> = q
                        .iter()
                        .rev()
                        .filter_map(|p| p.prompt.clone())
                        .take(3)
                        .collect();
                    let joined = if texts.is_empty() {
                        None
                    } else {
                        let extra = if q.len() > texts.len() {
                            format!(" (+{})", q.len() - texts.len())
                        } else {
                            String::new()
                        };
                        Some(format!("{}{extra}", texts.join(" ▸ ")))
                    };
                    Some((
                        last.model,
                        last.conversation_id,
                        last.conversation_title,
                        joined,
                        last.surface,
                    ))
                });

                let mut attached_pending = false;
                if let Ok(mut prev_map) = self.last_window_percents.lock() {
                    let surf = pending_bundle
                        .as_ref()
                        .and_then(|b| b.4.clone())
                        .unwrap_or_else(|| surface::detect_surface("ChatGPT"));
                    for w in &windows {
                        if let Some(&prev) = prev_map.get(&w.label) {
                            if ((w.used_percent - prev) * 100.0).round().abs() >= 5.0 {
                                let ev_model = pending_bundle
                                    .as_ref()
                                    .and_then(|b| b.0.clone())
                                    .unwrap_or_else(|| model_name.clone());
                                let _ = db.record_event(NewUsageEvent {
                                    provider: "ChatGPT".to_string(),
                                    account_id: acct_id.clone(),
                                    account_label: acct_label.clone(),
                                    model: ev_model,
                                    effort: "Standard".to_string(),
                                    scope: w.label.clone(),
                                    conversation_id: pending_bundle
                                        .as_ref()
                                        .and_then(|b| b.1.clone()),
                                    conversation_title: pending_bundle
                                        .as_ref()
                                        .and_then(|b| b.2.clone()),
                                    prompt_content: pending_bundle
                                        .as_ref()
                                        .and_then(|b| b.3.clone()),
                                    surface: surf.clone(),
                                    old_percent: prev,
                                    new_percent: w.used_percent,
                                    resets_at: (!w.reset_text.trim().is_empty())
                                        .then(|| w.reset_text.clone()),
                                });
                                if pending_bundle.is_some() {
                                    attached_pending = true;
                                }
                            }
                        }
                        prev_map.insert(w.label.clone(), w.used_percent);
                    }
                }
                if attached_pending {
                    if let Ok(mut q) = self.pending_prompts.lock() {
                        q.clear();
                    }
                }
            }
        }
    }
}
