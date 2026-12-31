//! Google Drive Cross-Device Fast Sync Engine for Usage Follow (Windows).
//! Protocol matches macOS 1-to-1:
//! - OAuth loopback with scope `drive.file` + `userinfo.email` (credentials & tokens in DPAPI only)
//! - Visible folder `My Drive/UsageFollow/`:
//!   - `devices.json`: `{"devices":[{"device_id":"...","device_name":"...","os":"windows","last_seen":"ISO8601"}]}`
//!   - `events_<device_id>_<YYYY-MM>.jsonl`: append-only JSONL (1 SyncEventRecord per line)
//!   - `events_<device_id>_<YYYY-MM>.jsonl.gz`: auto-compressed previous months
//! - Event-driven Push (~2s debounce) + Pull via Drive `changes.list` (`pageToken`) + HTTP `Range`
//! - NEVER uploads any sessionKey, API key, CSRF token, or OAuth token.

use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Local, Utc};
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use flate2::Compression;
use serde::{Deserialize, Serialize};

use crate::db::{self, SyncEventRecord, UsageDatabase};
use crate::storage;

const AUTH_URL: &str = "https://accounts.google.com/o/oauth2/v2/auth";
const TOKEN_URL: &str = "https://oauth2.googleapis.com/token";
const USERINFO_URL: &str = "https://www.googleapis.com/oauth2/v2/userinfo";
const DRIVE_API: &str = "https://www.googleapis.com/drive/v3";
const DRIVE_UPLOAD_API: &str = "https://www.googleapis.com/upload/drive/v3";
const SCOPES: &str =
    "https://www.googleapis.com/auth/drive.file https://www.googleapis.com/auth/userinfo.email";
const FOLDER_NAME: &str = "UsageFollow";
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

const K_CLIENT_ID: &str = "sync:client_id";
const K_CLIENT_SECRET: &str = "sync:client_secret";
const K_ACCESS_TOKEN: &str = "sync:access_token";
const K_REFRESH_TOKEN: &str = "sync:refresh_token";
/// Google no longer accepts the saved sign-in (`invalid_grant`); only signing in again helps.
const SESSION_EXPIRED: &str =
    "Google đã kết thúc phiên đăng nhập. Hãy đăng nhập lại để đồng bộ tiếp.";
const K_EXPIRES_AT: &str = "sync:expires_at";
const K_EMAIL: &str = "sync:email";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RetentionPolicy {
    Days90,
    Days365,
    All,
}

impl RetentionPolicy {
    pub fn as_str(self) -> &'static str {
        match self {
            RetentionPolicy::Days90 => "90d",
            RetentionPolicy::Days365 => "365d",
            RetentionPolicy::All => "all",
        }
    }

    pub fn from_str(s: &str) -> Self {
        match s {
            "90d" => RetentionPolicy::Days90,
            "all" => RetentionPolicy::All,
            _ => RetentionPolicy::Days365,
        }
    }

    pub fn days(self) -> Option<i64> {
        match self {
            RetentionPolicy::Days90 => Some(90),
            RetentionPolicy::Days365 => Some(365),
            RetentionPolicy::All => None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceEntry {
    pub device_id: String,
    pub device_name: String,
    pub os: String,
    pub last_seen: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DevicesManifest {
    devices: Vec<DeviceEntry>,
}

#[derive(Debug, Clone)]
pub struct SyncStateSnapshot {
    pub signed_in: bool,
    pub has_oauth_creds: bool,
    pub email: Option<String>,
    pub device_id: String,
    pub device_name: String,
    pub sync_prompts: bool,
    pub retention: RetentionPolicy,
    pub syncing: bool,
    pub last_sync_at: Option<DateTime<Local>>,
    pub last_status: Option<String>,
    pub error: Option<String>,
    pub devices: Vec<DeviceEntry>,
}

impl SyncStateSnapshot {
    /// Signed in before, but Google ended the session.
    pub fn needs_sign_in_again(&self) -> bool {
        !self.signed_in && self.email.as_deref().is_some_and(|e| !e.trim().is_empty())
    }
}

#[derive(Clone)]
pub struct SyncService {
    pub state: Arc<Mutex<SyncStateSnapshot>>,
    db: Arc<Mutex<UsageDatabase>>,
    sync_lock: Arc<Mutex<()>>,
    ui_visible: Arc<AtomicBool>,
    pull_requested: Arc<AtomicBool>,
    push_requested: Arc<AtomicBool>,
}

#[derive(Debug, Clone, Deserialize)]
struct DriveFileMeta {
    id: String,
    name: String,
    #[serde(rename = "mimeType")]
    _mime_type: Option<String>,
    size: Option<String>,
    parents: Option<Vec<String>>,
    trashed: Option<bool>,
}

#[derive(Debug, Deserialize)]
struct DriveFileList {
    files: Vec<DriveFileMeta>,
}

#[derive(Debug, Deserialize)]
struct DriveStartPageToken {
    #[serde(rename = "startPageToken")]
    start_page_token: String,
}

#[derive(Debug, Deserialize)]
struct DriveChange {
    #[serde(rename = "fileId")]
    _file_id: Option<String>,
    removed: Option<bool>,
    file: Option<DriveFileMeta>,
}

#[derive(Debug, Deserialize)]
struct DriveChangesResp {
    #[serde(rename = "newStartPageToken")]
    new_start_page_token: Option<String>,
    #[serde(rename = "nextPageToken")]
    next_page_token: Option<String>,
    changes: Option<Vec<DriveChange>>,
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

fn open_browser(url: &str) {
    let _ = Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", url])
        .creation_flags(CREATE_NO_WINDOW)
        .spawn();
}

fn sync_cache_dir() -> PathBuf {
    let dir = storage::app_data_dir().join("sync_cache");
    let _ = fs::create_dir_all(&dir);
    dir
}

fn current_year_month() -> String {
    Utc::now().format("%Y-%m").to_string()
}

fn extract_year_month(timestamp: &str) -> String {
    if timestamp.len() >= 7 {
        let prefix = &timestamp[..7];
        if prefix.as_bytes()[4] == b'-'
            && prefix[..4].chars().all(|c| c.is_ascii_digit())
            && prefix[5..7].chars().all(|c| c.is_ascii_digit())
        {
            return prefix.to_string();
        }
    }
    current_year_month()
}

impl SyncService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let (device_id, device_name, sync_prompts, retention, cached_devices) =
            if let Ok(d) = db.lock() {
                let dev_id = d.get_device_id();
                let dev_name = d.get_device_name();
                let prompts = d
                    .get_sync_state("sync_prompts")
                    .map(|v| v != "0" && v != "false")
                    .unwrap_or(true);
                let ret = d
                    .get_sync_state("sync_retention")
                    .map(|v| RetentionPolicy::from_str(&v))
                    .unwrap_or(RetentionPolicy::Days365);
                let devs = d
                    .get_sync_state("cached_devices_json")
                    .and_then(|raw| serde_json::from_str::<DevicesManifest>(&raw).ok())
                    .map(|m| m.devices)
                    .unwrap_or_default();
                (dev_id, dev_name, prompts, ret, devs)
            } else {
                (
                    String::new(),
                    "Windows PC (Windows)".to_string(),
                    true,
                    RetentionPolicy::Days365,
                    Vec::new(),
                )
            };

        let has_creds = storage::get_secret(K_CLIENT_ID)
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false)
            && storage::get_secret(K_CLIENT_SECRET)
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
        let signed_in = storage::get_secret(K_REFRESH_TOKEN)
            .or_else(|| storage::get_secret(K_ACCESS_TOKEN))
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        let email = storage::get_secret(K_EMAIL);

        Self {
            state: Arc::new(Mutex::new(SyncStateSnapshot {
                signed_in,
                has_oauth_creds: has_creds,
                email,
                device_id,
                device_name,
                sync_prompts,
                retention,
                syncing: false,
                last_sync_at: None,
                last_status: None,
                error: None,
                devices: cached_devices,
            })),
            db,
            sync_lock: Arc::new(Mutex::new(())),
            ui_visible: Arc::new(AtomicBool::new(false)),
            pull_requested: Arc::new(AtomicBool::new(false)),
            push_requested: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn snapshot(&self) -> SyncStateSnapshot {
        self.state.lock().map(|s| s.clone()).unwrap_or_else(|_| {
            SyncStateSnapshot {
                signed_in: false,
                has_oauth_creds: false,
                email: None,
                device_id: String::new(),
                device_name: "Windows PC (Windows)".to_string(),
                sync_prompts: true,
                retention: RetentionPolicy::Days365,
                syncing: false,
                last_sync_at: None,
                last_status: None,
                error: None,
                devices: Vec::new(),
            }
        })
    }

    pub fn get_saved_client_id(&self) -> String {
        storage::get_secret(K_CLIENT_ID).unwrap_or_default()
    }

    pub fn save_oauth_credentials(&self, client_id: &str, client_secret: &str) -> Result<(), String> {
        let cid = client_id.trim();
        let csec = client_secret.trim();
        if cid.is_empty() || csec.is_empty() {
            return Err("Vui lòng nhập đầy đủ Google OAuth Client ID và Client Secret.".to_string());
        }
        storage::set_secret(K_CLIENT_ID, cid);
        storage::set_secret(K_CLIENT_SECRET, csec);
        if let Ok(mut st) = self.state.lock() {
            st.has_oauth_creds = true;
            st.error = None;
            st.last_status = Some("Đã lưu thông tin OAuth Google Drive (mã hóa DPAPI).".to_string());
        }
        Ok(())
    }

    pub fn set_device_name(&self, name: &str) {
        let trimmed = name.trim();
        if trimmed.is_empty() {
            return;
        }
        if let Ok(d) = self.db.lock() {
            d.set_device_name(trimmed);
        }
        if let Ok(mut st) = self.state.lock() {
            st.device_name = trimmed.to_string();
        }
        self.push_requested.store(true, Ordering::Relaxed);
    }

    pub fn set_sync_prompts(&self, enabled: bool) {
        if let Ok(d) = self.db.lock() {
            d.set_sync_state("sync_prompts", if enabled { "1" } else { "0" });
        }
        if let Ok(mut st) = self.state.lock() {
            st.sync_prompts = enabled;
        }
    }

    pub fn set_retention(&self, policy: RetentionPolicy) {
        if let Ok(d) = self.db.lock() {
            d.set_sync_state("sync_retention", policy.as_str());
            if let Some(days) = policy.days() {
                let _ = d.prune_old_events(days);
            }
        }
        if let Ok(mut st) = self.state.lock() {
            st.retention = policy;
        }
    }

    pub fn set_ui_visible(&self, visible: bool) {
        self.ui_visible.store(visible, Ordering::Relaxed);
        if visible {
            // Pull immediately on popup open
            self.pull_requested.store(true, Ordering::Relaxed);
        }
    }

    pub fn request_sync_now(&self) {
        self.push_requested.store(true, Ordering::Relaxed);
        self.pull_requested.store(true, Ordering::Relaxed);
    }

    /// Starts the background sync engine:
    /// - Event-driven Push (~2s debounce on DB write)
    /// - Pull immediately on popup open, every 8s while visible, every 45s in background
    pub fn start_background_loop(&self) {
        let svc = self.clone();
        thread::spawn(move || {
            let mut last_seen_write_seq = db::write_seq();
            let mut dirty_since: Option<Instant> = None;
            let mut last_pull = Instant::now() - Duration::from_secs(60);
            let mut last_maintenance = Instant::now() - Duration::from_secs(3600);

            loop {
                thread::sleep(Duration::from_millis(500));

                if !svc.snapshot().signed_in {
                    continue;
                }

                // Detect new local DB writes -> 2s debounce
                let cur_seq = db::write_seq();
                if cur_seq != last_seen_write_seq {
                    last_seen_write_seq = cur_seq;
                    if dirty_since.is_none() {
                        dirty_since = Some(Instant::now());
                    }
                }

                let should_push = svc.push_requested.swap(false, Ordering::Relaxed)
                    || dirty_since
                        .map(|t| t.elapsed() >= Duration::from_secs(2))
                        .unwrap_or(false);

                let pull_interval = if svc.ui_visible.load(Ordering::Relaxed) {
                    Duration::from_secs(8)
                } else {
                    Duration::from_secs(45)
                };
                let should_pull = svc.pull_requested.swap(false, Ordering::Relaxed)
                    || last_pull.elapsed() >= pull_interval;

                if should_push {
                    dirty_since = None;
                    let _ = svc.push_blocking();
                }

                if should_pull {
                    last_pull = Instant::now();
                    let _ = svc.pull_blocking();
                }

                // Periodic monthly gzip compression & retention cleanup (every 6 hours)
                if last_maintenance.elapsed() >= Duration::from_secs(6 * 3600) {
                    last_maintenance = Instant::now();
                    let _ = svc.run_maintenance_blocking();
                }
            }
        });
    }

    /// Google OAuth loopback login with `drive.file` + `userinfo.email` scope.
    pub fn login_blocking(&self) -> Result<String, String> {
        let client_id = storage::get_secret(K_CLIENT_ID)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| "Chưa cấu hình Google OAuth Client ID.".to_string())?;
        let client_secret = storage::get_secret(K_CLIENT_SECRET)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| "Chưa cấu hình Google OAuth Client Secret.".to_string())?;

        let listener = TcpListener::bind("127.0.0.1:0")
            .map_err(|e| format!("Không mở được cổng callback OAuth: {e}"))?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        listener.set_nonblocking(true).map_err(|e| e.to_string())?;

        let redirect_uri = format!("http://127.0.0.1:{port}/callback");
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let state = format!("ufsync{nanos:x}{port:x}");

        let auth_url = format!(
            "{AUTH_URL}?client_id={}&redirect_uri={}&response_type=code&scope={}&access_type=offline&prompt=consent&state={}",
            pct_encode(&client_id),
            pct_encode(&redirect_uri),
            pct_encode(SCOPES),
            pct_encode(&state)
        );
        open_browser(&auth_url);

        let deadline = Instant::now() + Duration::from_secs(180);
        let code = loop {
            if Instant::now() > deadline {
                return Err("Hết thời gian chờ đăng nhập Google Drive (3 phút).".to_string());
            }
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
                    let mut buf = [0u8; 4096];
                    let n = stream.read(&mut buf).unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]).to_string();
                    let line = req.lines().next().unwrap_or("");
                    let target = line.split_whitespace().nth(1).unwrap_or("");
                    if !target.starts_with("/callback") {
                        let _ = stream.write_all(
                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        );
                        continue;
                    }
                    let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
                    let send_html = |s: &mut std::net::TcpStream, ok: bool| {
                        let msg = if ok {
                            "<h2>Usage Follow: Dang nhap Google Drive Sync thanh cong!</h2><p>Ban co the dong tab nay.</p>"
                        } else {
                            "<h2>Usage Follow: Dang nhap Google Drive that bai.</h2>"
                        };
                        let body = format!(
                            "<html><body style=\"font-family:system-ui;padding:40px\">{msg}</body></html>"
                        );
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = s.write_all(resp.as_bytes());
                    };

                    if let Some(err) = query_param(query, "error") {
                        send_html(&mut stream, false);
                        return Err(format!("Google OAuth bị từ chối: {err}"));
                    }
                    let returned_state = query_param(query, "state").unwrap_or_default();
                    let Some(c) = query_param(query, "code") else {
                        send_html(&mut stream, false);
                        return Err("Callback OAuth thiếu mã xác thực.".to_string());
                    };
                    if returned_state != state {
                        send_html(&mut stream, false);
                        return Err("State OAuth không khớp.".to_string());
                    }
                    send_html(&mut stream, true);
                    break c;
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(150));
                }
                Err(e) => return Err(format!("Lỗi callback OAuth: {e}")),
            }
        };

        let token_json = post_token_form(&[
            ("code", code.as_str()),
            ("client_id", client_id.as_str()),
            ("client_secret", client_secret.as_str()),
            ("redirect_uri", redirect_uri.as_str()),
            ("grant_type", "authorization_code"),
        ])?;

        let access = token_json
            .get("access_token")
            .and_then(|v| v.as_str())
            .ok_or_else(|| "Google không trả về access_token.".to_string())?
            .to_string();
        let refresh = token_json
            .get("refresh_token")
            .and_then(|v| v.as_str())
            .map(str::to_string);
        let expires_in = token_json
            .get("expires_in")
            .and_then(|v| v.as_u64())
            .unwrap_or(3600);

        storage::set_secret(K_ACCESS_TOKEN, &access);
        if let Some(r) = &refresh {
            storage::set_secret(K_REFRESH_TOKEN, r);
        }
        storage::set_secret(K_EXPIRES_AT, &(now_secs() + expires_in).to_string());

        let email = fetch_user_email(&access).ok();
        if let Some(em) = &email {
            // Another account: its Drive folder is a different one.
            let switched = storage::get_secret(K_EMAIL).is_some_and(|old| old != *em);
            storage::set_secret(K_EMAIL, em);
            if let Ok(d) = self.db.lock() {
                if switched {
                    d.delete_sync_state("drive_folder_id");
                    d.delete_sync_state("drive_page_token");
                }
                d.set_sync_state("sync_email", em);
                d.set_sync_state("sync_enabled", "1");
            }
        }

        if let Ok(mut st) = self.state.lock() {
            st.signed_in = true;
            st.email = email.clone();
            st.error = None;
            st.last_status = Some("Đã đăng nhập Google Drive Sync.".to_string());
        }

        // Trigger initial full sync
        self.request_sync_now();
        Ok(email.unwrap_or_else(|| "Google Account".to_string()))
    }

    pub fn logout(&self) {
        storage::delete_secret(K_ACCESS_TOKEN);
        storage::delete_secret(K_REFRESH_TOKEN);
        storage::delete_secret(K_EXPIRES_AT);
        storage::delete_secret(K_EMAIL);
        if let Ok(d) = self.db.lock() {
            d.set_sync_state("sync_enabled", "0");
            d.delete_sync_state("drive_folder_id");
            d.delete_sync_state("drive_page_token");
        }
        if let Ok(mut st) = self.state.lock() {
            st.signed_in = false;
            st.email = None;
            st.devices.clear();
            st.error = None;
            st.last_status = Some("Đã đăng xuất Google Drive Sync.".to_string());
        }
    }

    /// Drops the dead tokens so the UI offers sign-in again. Account, Drive folder and unsynced
    /// events are kept, so sync resumes where it stopped.
    fn expire_session(&self) {
        storage::delete_secret(K_ACCESS_TOKEN);
        storage::delete_secret(K_REFRESH_TOKEN);
        storage::delete_secret(K_EXPIRES_AT);
        if let Ok(mut st) = self.state.lock() {
            st.signed_in = false;
            st.last_status = None;
        }
    }

    fn valid_access_token(&self) -> Result<String, String> {
        let access = storage::get_secret(K_ACCESS_TOKEN).unwrap_or_default();
        let expires_at: u64 = storage::get_secret(K_EXPIRES_AT)
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);

        if !access.is_empty() && now_secs() + 120 < expires_at {
            return Ok(access);
        }

        let refresh = storage::get_secret(K_REFRESH_TOKEN)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| {
                self.expire_session();
                SESSION_EXPIRED.to_string()
            })?;
        let client_id = storage::get_secret(K_CLIENT_ID)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| "Thiếu Google OAuth Client ID.".to_string())?;
        let client_secret = storage::get_secret(K_CLIENT_SECRET)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| "Thiếu Google OAuth Client Secret.".to_string())?;

        let json = post_token_form(&[
            ("refresh_token", refresh.as_str()),
            ("client_id", client_id.as_str()),
            ("client_secret", client_secret.as_str()),
            ("grant_type", "refresh_token"),
        ])
        .map_err(|e| {
            if e == SESSION_EXPIRED {
                self.expire_session();
            }
            e
        })?;
        let new_access = json
            .get("access_token")
            .and_then(|v| v.as_str())
            .ok_or_else(|| "Không làm mới được access_token Google Drive.".to_string())?
            .to_string();
        let expires_in = json
            .get("expires_in")
            .and_then(|v| v.as_u64())
            .unwrap_or(3600);
        storage::set_secret(K_ACCESS_TOKEN, &new_access);
        storage::set_secret(K_EXPIRES_AT, &(now_secs() + expires_in).to_string());
        Ok(new_access)
    }

    pub fn sync_now_blocking(&self) -> Result<String, String> {
        let pushed = self.push_blocking()?;
        let pulled = self.pull_blocking()?;
        let _ = self.run_maintenance_blocking();
        Ok(format!("Đồng bộ xong (đẩy {pushed}, nhận {pulled} sự kiện)."))
    }

    pub fn push_blocking(&self) -> Result<usize, String> {
        let Ok(_guard) = self.sync_lock.try_lock() else {
            return Ok(0);
        };
        self.set_syncing(true);
        let res = self.push_inner();
        self.set_syncing(false);
        match &res {
            Ok(n) => {
                if let Ok(mut st) = self.state.lock() {
                    st.last_sync_at = Some(Local::now());
                    st.error = None;
                    if *n > 0 {
                        st.last_status = Some(format!("Đã đẩy {n} sự kiện lên Drive."));
                    }
                }
            }
            Err(e) => {
                if let Ok(mut st) = self.state.lock() {
                    st.error = Some(e.clone());
                }
            }
        }
        res
    }

    fn push_inner(&self) -> Result<usize, String> {
        let token = self.valid_access_token()?;
        let folder_id = self.ensure_drive_folder(&token)?;

        let (own_device_id, own_device_name, include_prompts, unsynced) = {
            let db = self.db.lock().map_err(|_| "DB lock error".to_string())?;
            let dev_id = db.get_device_id();
            let dev_name = db.get_device_name();
            let inc_p = db
                .get_sync_state("sync_prompts")
                .map(|v| v != "0" && v != "false")
                .unwrap_or(true);
            let evs = db.unsynced_events(500);
            (dev_id, dev_name, inc_p, evs)
        };

        let mut total_pushed = 0usize;
        if !unsynced.is_empty() {
            // Group by YYYY-MM
            let mut by_month: HashMap<String, Vec<SyncEventRecord>> = HashMap::new();
            for ev in unsynced {
                let ym = extract_year_month(&ev.timestamp);
                let mut rec = ev.to_sync_record(include_prompts);
                if rec.device_id.is_empty() {
                    rec.device_id = own_device_id.clone();
                }
                if rec.device_name.is_empty() {
                    rec.device_name = own_device_name.clone();
                }
                by_month.entry(ym).or_default().push(rec);
            }

            let cache_dir = sync_cache_dir();
            for (ym, records) in by_month {
                let filename = format!("events_{own_device_id}_{ym}.jsonl");
                let shadow_path = cache_dir.join(&filename);
                let remote_file = find_file_in_folder(&token, &folder_id, &filename)?;

                // Seed local shadow from Drive once if missing locally
                if !shadow_path.exists() {
                    if let Some(ref rf) = remote_file {
                        if let Ok(existing_bytes) = download_file_bytes(&token, &rf.id, None) {
                            let _ = fs::write(&shadow_path, existing_bytes);
                        }
                    }
                }

                // Append new JSONL lines
                let mut append_buf = Vec::new();
                let mut uids = Vec::with_capacity(records.len());
                for rec in &records {
                    if let Ok(line) = serde_json::to_string(rec) {
                        append_buf.extend_from_slice(line.as_bytes());
                        append_buf.push(b'\n');
                        uids.push(rec.event_uid.clone());
                    }
                }
                if append_buf.is_empty() {
                    continue;
                }

                {
                    let mut f = OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(&shadow_path)
                        .map_err(|e| format!("Lỗi mở file sync cache: {e}"))?;
                    f.write_all(&append_buf)
                        .map_err(|e| format!("Lỗi ghi file sync cache: {e}"))?;
                }

                let full_bytes =
                    fs::read(&shadow_path).map_err(|e| format!("Lỗi đọc sync cache: {e}"))?;

                if let Some(rf) = remote_file {
                    update_file_media(&token, &rf.id, "application/x-ndjson", &full_bytes)?;
                } else {
                    create_file_multipart(
                        &token,
                        &folder_id,
                        &filename,
                        "application/x-ndjson",
                        &full_bytes,
                    )?;
                }

                if let Ok(db) = self.db.lock() {
                    db.mark_synced(&uids);
                }
                total_pushed += uids.len();
            }
        }

        // Always keep devices.json fresh on push
        self.update_devices_manifest(&token, &folder_id, &own_device_id, &own_device_name)?;

        if let Ok(db) = self.db.lock() {
            db.set_sync_state("last_sync_at", &Utc::now().to_rfc3339());
        }
        Ok(total_pushed)
    }

    pub fn pull_blocking(&self) -> Result<usize, String> {
        let Ok(_guard) = self.sync_lock.try_lock() else {
            return Ok(0);
        };
        self.set_syncing(true);
        let res = self.pull_inner();
        self.set_syncing(false);
        match &res {
            Ok(n) => {
                if let Ok(mut st) = self.state.lock() {
                    st.last_sync_at = Some(Local::now());
                    st.error = None;
                    if *n > 0 {
                        st.last_status = Some(format!("Đã nhận {n} sự kiện mới từ máy khác."));
                    }
                }
            }
            Err(e) => {
                if let Ok(mut st) = self.state.lock() {
                    st.error = Some(e.clone());
                }
            }
        }
        res
    }

    fn pull_inner(&self) -> Result<usize, String> {
        let token = self.valid_access_token()?;
        let folder_id = self.ensure_drive_folder(&token)?;
        let (own_device_id, saved_page_token) = {
            let db = self.db.lock().map_err(|_| "DB lock error".to_string())?;
            (db.get_device_id(), db.get_sync_state("drive_page_token"))
        };

        let mut total_inserted = 0usize;

        if let Some(mut page_token) = saved_page_token {
            // Fast incremental path using Drive Changes API
            loop {
                let url = format!(
                    "{DRIVE_API}/changes?pageToken={}&includeRemoved=true&fields=newStartPageToken,nextPageToken,changes(fileId,removed,file(id,name,mimeType,size,parents,trashed))",
                    pct_encode(&page_token)
                );
                let resp: DriveChangesResp = ureq::get(&url)
                    .set("Authorization", &format!("Bearer {token}"))
                    .timeout(Duration::from_secs(15))
                    .call()
                    .map_err(|e| format!("Lỗi Drive changes.list: {e}"))?
                    .into_json()
                    .map_err(|e| format!("Lỗi đọc changes.list: {e}"))?;

                if let Some(changes) = resp.changes {
                    for ch in changes {
                        if ch.removed.unwrap_or(false) {
                            continue;
                        }
                        let Some(file) = ch.file else {
                            continue;
                        };
                        if file.trashed.unwrap_or(false) {
                            continue;
                        }
                        let in_folder = file
                            .parents
                            .as_ref()
                            .map(|ps| ps.iter().any(|p| p == &folder_id))
                            .unwrap_or(false);
                        if !in_folder {
                            continue;
                        }
                        total_inserted += self.process_remote_file(&token, &file, &own_device_id)?;
                    }
                }

                if let Some(next) = resp.next_page_token {
                    page_token = next;
                } else {
                    if let Some(new_start) = resp.new_start_page_token {
                        if let Ok(db) = self.db.lock() {
                            db.set_sync_state("drive_page_token", &new_start);
                        }
                    }
                    break;
                }
            }
        } else {
            // Initial bootstrap: get startPageToken first, then list all files in folder
            let start_tok: DriveStartPageToken = ureq::get(&format!(
                "{DRIVE_API}/changes/startPageToken"
            ))
            .set("Authorization", &format!("Bearer {token}"))
            .timeout(Duration::from_secs(15))
            .call()
            .map_err(|e| format!("Lỗi lấy startPageToken: {e}"))?
            .into_json()
            .map_err(|e| format!("Lỗi đọc startPageToken: {e}"))?;

            let files = list_files_in_folder(&token, &folder_id)?;
            for file in files {
                total_inserted += self.process_remote_file(&token, &file, &own_device_id)?;
            }

            if let Ok(db) = self.db.lock() {
                db.set_sync_state("drive_page_token", &start_tok.start_page_token);
            }
        }

        if let Ok(db) = self.db.lock() {
            db.set_sync_state("last_sync_at", &Utc::now().to_rfc3339());
        }
        Ok(total_inserted)
    }

    fn process_remote_file(
        &self,
        token: &str,
        file: &DriveFileMeta,
        own_device_id: &str,
    ) -> Result<usize, String> {
        if file.name == "devices.json" {
            if let Ok(bytes) = download_file_bytes(token, &file.id, None) {
                if let Ok(manifest) = serde_json::from_slice::<DevicesManifest>(&bytes) {
                    if let Ok(raw) = serde_json::to_string(&manifest) {
                        if let Ok(db) = self.db.lock() {
                            db.set_sync_state("cached_devices_json", &raw);
                        }
                    }
                    if let Ok(mut st) = self.state.lock() {
                        st.devices = manifest.devices;
                    }
                }
            }
            return Ok(0);
        }

        let own_prefix = format!("events_{own_device_id}_");
        if !file.name.starts_with("events_") || file.name.starts_with(&own_prefix) {
            return Ok(0);
        }

        if file.name.ends_with(".jsonl.gz") {
            let done_key = format!("remote_gz_done:{}", file.id);
            let already_done = self
                .db
                .lock()
                .ok()
                .and_then(|d| d.get_sync_state(&done_key))
                .is_some();
            if already_done {
                return Ok(0);
            }
            let bytes = download_file_bytes(token, &file.id, None)?;
            let mut decoder = GzDecoder::new(&bytes[..]);
            let mut text = String::new();
            decoder
                .read_to_string(&mut text)
                .map_err(|e| format!("Lỗi giải nén {}: {e}", file.name))?;
            let inserted = self.ingest_jsonl_text(&text);
            if let Ok(db) = self.db.lock() {
                db.set_sync_state(&done_key, "1");
            }
            return Ok(inserted);
        }

        if file.name.ends_with(".jsonl") {
            let offset_key = format!("remote_offset:{}", file.id);
            let mut offset: u64 = self
                .db
                .lock()
                .ok()
                .and_then(|d| d.get_sync_state(&offset_key))
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);

            // Skip network call if Drive already reports file size <= offset
            if let Some(sz) = file.size.as_deref().and_then(|s| s.parse::<u64>().ok()) {
                if sz <= offset {
                    return Ok(0);
                }
            }

            let chunk = match download_file_bytes(token, &file.id, Some(offset)) {
                Ok(b) => b,
                Err(e) if e.contains("HTTP 416") => return Ok(0),
                Err(e) => return Err(e),
            };
            if chunk.is_empty() {
                return Ok(0);
            }

            // Only advance offset up to the last complete newline
            if let Some(last_nl) = chunk.iter().rposition(|&b| b == b'\n') {
                let slice = &chunk[..=last_nl];
                let text = String::from_utf8_lossy(slice);
                let inserted = self.ingest_jsonl_text(&text);
                offset += (last_nl + 1) as u64;
                if let Ok(db) = self.db.lock() {
                    db.set_sync_state(&offset_key, &offset.to_string());
                }
                return Ok(inserted);
            }
        }

        Ok(0)
    }

    fn ingest_jsonl_text(&self, text: &str) -> usize {
        let mut inserted = 0usize;
        let Ok(db) = self.db.lock() else {
            return 0;
        };
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Ok(rec) = serde_json::from_str::<SyncEventRecord>(trimmed) {
                if db.insert_remote_event(&rec) {
                    inserted += 1;
                }
            }
        }
        inserted
    }

    /// Compresses previous months' own `.jsonl` files to `.jsonl.gz` and enforces Retention policy.
    fn run_maintenance_blocking(&self) -> Result<(), String> {
        let Ok(_guard) = self.sync_lock.try_lock() else {
            return Ok(());
        };
        let token = self.valid_access_token()?;
        let folder_id = self.ensure_drive_folder(&token)?;
        let (own_device_id, retention) = {
            let db = self.db.lock().map_err(|_| "DB lock error".to_string())?;
            let ret = db
                .get_sync_state("sync_retention")
                .map(|v| RetentionPolicy::from_str(&v))
                .unwrap_or(RetentionPolicy::Days365);
            if let Some(days) = ret.days() {
                let _ = db.prune_old_events(days);
            }
            (db.get_device_id(), ret)
        };

        let cur_ym = current_year_month();
        let cutoff_ym = retention.days().map(|days| {
            (Utc::now() - chrono::Duration::days(days))
                .format("%Y-%m")
                .to_string()
        });
        let own_prefix = format!("events_{own_device_id}_");
        let files = list_files_in_folder(&token, &folder_id)?;

        for file in files {
            let Some(rest) = file.name.strip_prefix(&own_prefix) else {
                continue;
            };
            // Retention deletion of old own monthly archives
            let ym_part = rest
                .trim_end_matches(".jsonl.gz")
                .trim_end_matches(".jsonl");
            if let Some(ref cut) = cutoff_ym {
                if ym_part.len() == 7 && ym_part < cut.as_str() {
                    let _ = delete_drive_file(&token, &file.id);
                    continue;
                }
            }
            // Compress previous months' uncompressed .jsonl -> .jsonl.gz
            if rest.ends_with(".jsonl") && ym_part.len() == 7 && ym_part < cur_ym.as_str() {
                let gz_name = format!("{}.gz", file.name);
                if find_file_in_folder(&token, &folder_id, &gz_name)?.is_none() {
                    if let Ok(raw) = download_file_bytes(&token, &file.id, None) {
                        let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
                        if encoder.write_all(&raw).is_ok() {
                            if let Ok(gz_bytes) = encoder.finish() {
                                if create_file_multipart(
                                    &token,
                                    &folder_id,
                                    &gz_name,
                                    "application/gzip",
                                    &gz_bytes,
                                )
                                .is_ok()
                                {
                                    let _ = delete_drive_file(&token, &file.id);
                                }
                            }
                        }
                    }
                }
            }
        }
        Ok(())
    }

    fn update_devices_manifest(
        &self,
        token: &str,
        folder_id: &str,
        own_device_id: &str,
        own_device_name: &str,
    ) -> Result<(), String> {
        let existing_file = find_file_in_folder(token, folder_id, "devices.json")?;
        let mut manifest = if let Some(ref f) = existing_file {
            download_file_bytes(token, &f.id, None)
                .ok()
                .and_then(|b| serde_json::from_slice::<DevicesManifest>(&b).ok())
                .unwrap_or(DevicesManifest {
                    devices: Vec::new(),
                })
        } else {
            DevicesManifest {
                devices: Vec::new(),
            }
        };

        let now_iso = Utc::now().to_rfc3339();
        if let Some(entry) = manifest
            .devices
            .iter_mut()
            .find(|d| d.device_id == own_device_id)
        {
            entry.device_name = own_device_name.to_string();
            entry.os = "windows".to_string();
            entry.last_seen = now_iso;
        } else {
            manifest.devices.push(DeviceEntry {
                device_id: own_device_id.to_string(),
                device_name: own_device_name.to_string(),
                os: "windows".to_string(),
                last_seen: now_iso,
            });
        }

        let payload = serde_json::to_vec_pretty(&manifest).map_err(|e| e.to_string())?;
        if let Some(f) = existing_file {
            update_file_media(token, &f.id, "application/json", &payload)?;
        } else {
            create_file_multipart(
                token,
                folder_id,
                "devices.json",
                "application/json",
                &payload,
            )?;
        }

        if let Ok(raw) = serde_json::to_string(&manifest) {
            if let Ok(db) = self.db.lock() {
                db.set_sync_state("cached_devices_json", &raw);
            }
        }
        if let Ok(mut st) = self.state.lock() {
            st.devices = manifest.devices;
        }
        Ok(())
    }

    fn ensure_drive_folder(&self, token: &str) -> Result<String, String> {
        if let Ok(db) = self.db.lock() {
            if let Some(cached) = db.get_sync_state("drive_folder_id") {
                if !cached.trim().is_empty() {
                    return Ok(cached);
                }
            }
        }

        let q = format!(
            "mimeType='application/vnd.google-apps.folder' and name='{FOLDER_NAME}' and trashed=false"
        );
        let url = format!(
            "{DRIVE_API}/files?q={}&fields=files(id,name)&spaces=drive",
            pct_encode(&q)
        );
        let list: DriveFileList = ureq::get(&url)
            .set("Authorization", &format!("Bearer {token}"))
            .timeout(Duration::from_secs(15))
            .call()
            .map_err(|e| format!("Lỗi tìm thư mục UsageFollow trên Drive: {e}"))?
            .into_json()
            .map_err(|e| e.to_string())?;

        let folder_id = if let Some(first) = list.files.into_iter().next() {
            first.id
        } else {
            let meta = serde_json::json!({
                "name": FOLDER_NAME,
                "mimeType": "application/vnd.google-apps.folder"
            });
            let created: DriveFileMeta = ureq::post(&format!("{DRIVE_API}/files?fields=id,name"))
                .set("Authorization", &format!("Bearer {token}"))
                .timeout(Duration::from_secs(15))
                .send_json(meta)
                .map_err(|e| format!("Lỗi tạo thư mục UsageFollow trên Drive: {e}"))?
                .into_json()
                .map_err(|e| e.to_string())?;
            created.id
        };

        if let Ok(db) = self.db.lock() {
            db.set_sync_state("drive_folder_id", &folder_id);
        }
        Ok(folder_id)
    }

    fn set_syncing(&self, v: bool) {
        if let Ok(mut st) = self.state.lock() {
            st.syncing = v;
        }
    }
}

fn post_token_form(form: &[(&str, &str)]) -> Result<serde_json::Value, String> {
    match ureq::post(TOKEN_URL)
        .timeout(Duration::from_secs(15))
        .send_form(form)
    {
        Ok(r) => r
            .into_json::<serde_json::Value>()
            .map_err(|e| format!("Lỗi đọc phản hồi OAuth: {e}")),
        Err(ureq::Error::Status(code, r)) => {
            let body = r.into_string().unwrap_or_default();
            let revoked = serde_json::from_str::<serde_json::Value>(&body)
                .ok()
                .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(|e| e == "invalid_grant"))
                .unwrap_or(false);
            if revoked {
                return Err(SESSION_EXPIRED.to_string());
            }
            let short: String = body
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(200)
                .collect();
            Err(format!("Google OAuth từ chối (HTTP {code}): {short}"))
        }
        Err(e) => Err(format!("Lỗi kết nối Google OAuth: {e}")),
    }
}

fn fetch_user_email(access_token: &str) -> Result<String, String> {
    let val: serde_json::Value = ureq::get(USERINFO_URL)
        .set("Authorization", &format!("Bearer {access_token}"))
        .timeout(Duration::from_secs(10))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    val.get("email")
        .and_then(|v| v.as_str())
        .map(str::to_string)
        .ok_or_else(|| "Không tìm thấy email Google.".to_string())
}

fn find_file_in_folder(
    token: &str,
    folder_id: &str,
    name: &str,
) -> Result<Option<DriveFileMeta>, String> {
    let safe_name = name.replace('\'', "\\'");
    let q = format!("'{folder_id}' in parents and name='{safe_name}' and trashed=false");
    let url = format!(
        "{DRIVE_API}/files?q={}&fields=files(id,name,mimeType,size,parents,trashed)&spaces=drive",
        pct_encode(&q)
    );
    let list: DriveFileList = ureq::get(&url)
        .set("Authorization", &format!("Bearer {token}"))
        .timeout(Duration::from_secs(15))
        .call()
        .map_err(|e| format!("Lỗi tìm file {name} trên Drive: {e}"))?
        .into_json()
        .map_err(|e| e.to_string())?;
    Ok(list.files.into_iter().next())
}

fn list_files_in_folder(token: &str, folder_id: &str) -> Result<Vec<DriveFileMeta>, String> {
    let q = format!("'{folder_id}' in parents and trashed=false");
    let url = format!(
        "{DRIVE_API}/files?q={}&pageSize=100&fields=files(id,name,mimeType,size,parents,trashed)&spaces=drive",
        pct_encode(&q)
    );
    let list: DriveFileList = ureq::get(&url)
        .set("Authorization", &format!("Bearer {token}"))
        .timeout(Duration::from_secs(15))
        .call()
        .map_err(|e| format!("Lỗi liệt kê file trên Drive: {e}"))?
        .into_json()
        .map_err(|e| e.to_string())?;
    Ok(list.files)
}

fn download_file_bytes(
    token: &str,
    file_id: &str,
    range_from: Option<u64>,
) -> Result<Vec<u8>, String> {
    let url = format!("{DRIVE_API}/files/{file_id}?alt=media");
    let mut req = ureq::get(&url)
        .set("Authorization", &format!("Bearer {token}"))
        .timeout(Duration::from_secs(30));
    if let Some(offset) = range_from {
        if offset > 0 {
            req = req.set("Range", &format!("bytes={offset}-"));
        }
    }
    match req.call() {
        Ok(resp) => {
            let mut buf = Vec::new();
            resp.into_reader()
                .read_to_end(&mut buf)
                .map_err(|e| format!("Lỗi đọc file Drive: {e}"))?;
            Ok(buf)
        }
        Err(ureq::Error::Status(code, _)) => Err(format!("Drive tải file lỗi HTTP {code}")),
        Err(e) => Err(format!("Lỗi kết nối tải file Drive: {e}")),
    }
}

fn create_file_multipart(
    token: &str,
    folder_id: &str,
    name: &str,
    content_type: &str,
    data: &[u8],
) -> Result<String, String> {
    let boundary = "usagefollow_drive_boundary_7f3a9c";
    let meta = serde_json::json!({
        "name": name,
        "parents": [folder_id]
    });
    let meta_str = serde_json::to_string(&meta).map_err(|e| e.to_string())?;

    let mut body = Vec::new();
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{meta_str}\r\n\
             --{boundary}\r\nContent-Type: {content_type}\r\n\r\n"
        )
        .as_bytes(),
    );
    body.extend_from_slice(data);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());

    let url = format!("{DRIVE_UPLOAD_API}/files?uploadType=multipart&fields=id,name");
    let created: DriveFileMeta = ureq::post(&url)
        .set("Authorization", &format!("Bearer {token}"))
        .set(
            "Content-Type",
            &format!("multipart/related; boundary={boundary}"),
        )
        .timeout(Duration::from_secs(30))
        .send_bytes(&body)
        .map_err(|e| format!("Lỗi tạo file {name} trên Drive: {e}"))?
        .into_json()
        .map_err(|e| e.to_string())?;
    Ok(created.id)
}

fn update_file_media(
    token: &str,
    file_id: &str,
    content_type: &str,
    data: &[u8],
) -> Result<(), String> {
    let url = format!("{DRIVE_UPLOAD_API}/files/{file_id}?uploadType=media");
    ureq::request("PATCH", &url)
        .set("Authorization", &format!("Bearer {token}"))
        .set("Content-Type", content_type)
        .timeout(Duration::from_secs(30))
        .send_bytes(data)
        .map_err(|e| format!("Lỗi cập nhật file trên Drive: {e}"))?;
    Ok(())
}

fn delete_drive_file(token: &str, file_id: &str) -> Result<(), String> {
    let url = format!("{DRIVE_API}/files/{file_id}");
    ureq::delete(&url)
        .set("Authorization", &format!("Bearer {token}"))
        .timeout(Duration::from_secs(15))
        .call()
        .map_err(|e| format!("Lỗi xóa file cũ trên Drive: {e}"))?;
    Ok(())
}
