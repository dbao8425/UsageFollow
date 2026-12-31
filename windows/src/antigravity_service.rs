//! Antigravity Usage Service for Windows (Rust).
//! Auto-discovers the running local Antigravity language_server process on 127.0.0.1,
//! queries GetUserStatus via Connect-RPC (HTTP or local self-signed HTTPS via WinHTTP),
//! auto-upserts account metadata into UsageDatabase, extracts effort from model labels,
//! and records usage deltas with surface and best-effort Antigravity brain metadata.

use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::ptr::{null, null_mut};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;
use chrono::{DateTime, Local, Utc};
use serde::{Deserialize, Serialize};
use windows_sys::Win32::Networking::WinHttp::{
    WinHttpCloseHandle, WinHttpConnect, WinHttpOpen, WinHttpOpenRequest, WinHttpQueryDataAvailable,
    WinHttpQueryHeaders, WinHttpReadData, WinHttpReceiveResponse, WinHttpSendRequest,
    WinHttpSetOption, WinHttpSetTimeouts, SECURITY_FLAG_IGNORE_CERT_CN_INVALID,
    SECURITY_FLAG_IGNORE_CERT_DATE_INVALID, SECURITY_FLAG_IGNORE_CERT_WRONG_USAGE,
    SECURITY_FLAG_IGNORE_UNKNOWN_CA, WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_FLAG_SECURE,
    WINHTTP_OPTION_SECURITY_FLAGS, WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_QUERY_STATUS_CODE,
};

use crate::db::{round2, AccountRecord, NewUsageEvent, UsageDatabase};
use crate::storage;
use crate::surface;

const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AntigravityModelQuota {
    pub label: String,
    pub effort: String,
    pub used_percent: f64,
    pub remaining_percent: f64,
    pub resets_at: Option<String>,
    pub reset_text: String,
    pub reset_text_short: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AntigravityPlanInfo {
    pub email: Option<String>,
    pub plan_name: Option<String>,
    pub available_credits: Option<i64>,
    pub monthly_credits: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AntigravityConversationSummary {
    pub id: String,
    pub title: String,
    pub model: Option<String>,
}

#[derive(Debug, Clone)]
pub struct AgyQuotaWindow {
    pub label: String,
    pub used_percent: f64,
    pub remaining_percent: f64,
    pub reset_text: String,
    pub resets_at: Option<String>,
}

#[derive(Debug, Clone)]
pub struct AgyQuotaGroup {
    pub name: String,
    pub windows: Vec<AgyQuotaWindow>,
}

#[derive(Debug, Clone)]
pub struct AntigravityState {
    pub quota_groups: Vec<AgyQuotaGroup>,
    pub quota_note: Option<String>,
    pub connected: bool,
    pub loading: bool,
    pub error: Option<String>,
    pub last_updated: Option<DateTime<Local>>,
    pub active_account_id: Option<String>,
    pub active_account_label: Option<String>,
    pub plan: Option<AntigravityPlanInfo>,
    pub models: Vec<AntigravityModelQuota>,
    pub recent_conversations: Vec<AntigravityConversationSummary>,
    pub connection_mode: Option<String>,
    pub manual_configured: bool,
    pub turn_count_5h: usize,
    pub turn_count_7d: usize,
    last_model_percents: HashMap<String, f64>,
    last_group_window_percents: HashMap<String, f64>,
}

impl AntigravityState {
    pub fn max_used_percent(&self) -> Option<f64> {
        self.models
            .iter()
            .map(|m| m.used_percent)
            .fold(None, |acc, v| Some(acc.map_or(v, |a: f64| a.max(v))))
    }
}

#[derive(Default)]
struct HookMetaCache {
    last_model: Option<String>,
    last_effort: Option<String>,
    last_conv_id: Option<String>,
    last_title: Option<String>,
    last_prompt: Option<String>,
    last_at: Option<DateTime<Local>>,
    last_recorded_sig: Option<String>,
    last_recorded_at: Option<DateTime<Local>>,
}

#[derive(Clone)]
pub struct AntigravityService {
    pub state: Arc<Mutex<AntigravityState>>,
    pub db: Arc<Mutex<UsageDatabase>>,
    runtime_endpoint: Arc<Mutex<Option<(String, String)>>>,
    refresh_lock: Arc<Mutex<()>>,
    hook_cache: Arc<Mutex<HookMetaCache>>,
    on_update: Arc<Mutex<Option<Box<dyn Fn() + Send + Sync>>>>,
}

#[derive(Debug, Clone)]
struct DiscoveredServer {
    host: String,
    csrf_token: String,
    extension_port: Option<u16>,
    ports: Vec<u16>,
}

struct BrainMeta {
    conversation_id: Option<String>,
    conversation_title: Option<String>,
    prompt_content: Option<String>,
    model: Option<String>,
    effort: Option<String>,
}

impl AntigravityService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let manual_configured =
            storage::get_secret("agyPort").is_some() && storage::get_secret("agyToken").is_some();
        let initial_runtime = match (
            std::env::var("ANTIGRAVITY_LS_ADDRESS").ok(),
            std::env::var("ANTIGRAVITY_CSRF_TOKEN").ok(),
        ) {
            (Some(addr), Some(tok)) if !addr.trim().is_empty() && !tok.trim().is_empty() => {
                Some((addr.trim().to_string(), tok.trim().to_string()))
            }
            _ => None,
        };
        let (turn_count_5h, turn_count_7d) = db
            .lock()
            .map(|d| {
                (
                    d.count_provider_events("Antigravity", 5),
                    d.count_provider_events("Antigravity", 168),
                )
            })
            .unwrap_or((0, 0));
        if let Ok(d) = db.lock() {
            backfill_conversation_titles_from_disk(&d);
        }
        let hook_ready = is_hook_installed() || turn_count_5h > 0 || turn_count_7d > 0;
        Self {
            state: Arc::new(Mutex::new(AntigravityState {
                quota_groups: Vec::new(),
                quota_note: None,
                connected: hook_ready,
                loading: false,
                error: None,
                last_updated: None,
                active_account_id: None,
                active_account_label: None,
                plan: None,
                models: Vec::new(),
                recent_conversations: Vec::new(),
                connection_mode: if hook_ready {
                    Some("Antigravity 2.0 Hook".to_string())
                } else {
                    None
                },
                manual_configured,
                turn_count_5h,
                turn_count_7d,
                last_model_percents: HashMap::new(),
                last_group_window_percents: HashMap::new(),
            })),
            db,
            runtime_endpoint: Arc::new(Mutex::new(initial_runtime)),
            refresh_lock: Arc::new(Mutex::new(())),
            hook_cache: Arc::new(Mutex::new(HookMetaCache::default())),
            on_update: Arc::new(Mutex::new(None)),
        }
    }

    pub fn set_runtime_endpoint(&self, address: &str, csrf_token: &str) {
        let addr = address.trim().to_string();
        let tok = csrf_token.trim().to_string();
        if addr.is_empty() || tok.is_empty() {
            return;
        }
        if let Ok(mut rt) = self.runtime_endpoint.lock() {
            *rt = Some((addr.clone(), tok.clone()));
        }
        // Also persist last known Antigravity 2.0 endpoint for seamless restarts
        storage::set_secret("agyRuntimeAddr", &addr);
        storage::set_secret("agyRuntimeToken", &tok);
    }

    pub fn install_antigravity_hook(&self) -> Result<PathBuf, String> {
        let home = std::env::var("USERPROFILE")
            .map_err(|_| "Không tìm thấy thư mục USERPROFILE.".to_string())?;
        let config_dir = PathBuf::from(home).join(".gemini").join("config");
        fs::create_dir_all(&config_dir).map_err(|e| e.to_string())?;

        let script_path = config_dir.join("usage_follow_bridge.ps1");
        let ps_body = r#"$ErrorActionPreference = 'SilentlyContinue'
[Console]::InputEncoding = [System.Text.Encoding]::UTF8
$raw = [Console]::In.ReadToEnd()
$hook = $null
if ($raw) {
    try { $hook = $raw | ConvertFrom-Json } catch {}
}

function Get-StrProp($obj, [string[]]$names) {
    if (-not $obj) { return $null }
    foreach ($n in $names) {
        $p = $obj.PSObject.Properties[$n]
        if ($p -and $p.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($p.Value)) {
            return $p.Value.Trim()
        }
    }
    return $null
}

$eventName = Get-StrProp $hook @('hookEventName', 'event')
if (-not $eventName) { $eventName = 'Stop' }

$convId = Get-StrProp $hook @('conversationId', 'conversation_id')
if (-not $convId -and $env:ANTIGRAVITY_CONVERSATION_ID) { $convId = $env:ANTIGRAVITY_CONVERSATION_ID.Trim() }

$convTitle = Get-StrProp $hook @('conversationTitle', 'conversation_title', 'title')
$prompt = Get-StrProp $hook @('prompt', 'user_prompt', 'message', 'lastUserInput')
$rawModel = Get-StrProp $hook @('modelName', 'model', 'model_name')
$effort = Get-StrProp $hook @('effort')

$tpath = Get-StrProp $hook @('transcript_path', 'transcriptPath')
if (-not $tpath -or -not (Test-Path -LiteralPath $tpath)) {
    try {
        $brainRoot = Join-Path $env:USERPROFILE '.gemini\antigravity\brain'
        if (Test-Path -LiteralPath $brainRoot) {
            $cutoff = (Get-Date).AddMinutes(-10)
            $newest = Get-ChildItem -Path (Join-Path $brainRoot '*\.system_generated\logs\transcript.jsonl') -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $cutoff } |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
            if ($newest) {
                $tpath = $newest.FullName
                if (-not $convId) {
                    $convId = Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $tpath)))
                }
            }
        }
    } catch {}
}
if ($tpath -and (Test-Path -LiteralPath $tpath)) {
    try {
        $lines = Get-Content -LiteralPath $tpath -Tail 150 -Encoding UTF8
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $line = [string]$lines[$i]
            if (-not $line -or -not $line.TrimStart().StartsWith('{')) { continue }
            $obj = $null
            try { $obj = $line | ConvertFrom-Json } catch { continue }
            if (-not $convTitle) {
                $convTitle = Get-StrProp $obj @('conversationTitle', 'title', 'customTitle')
            }
            if (-not $rawModel) {
                $rawModel = Get-StrProp $obj @('model', 'modelName', 'model_name')
                if (-not $rawModel -and $obj.settings) { $rawModel = Get-StrProp $obj.settings @('model', 'modelName') }
                if (-not $rawModel -and $obj.message) { $rawModel = Get-StrProp $obj.message @('model') }
            }
            if (-not $effort) {
                $effort = Get-StrProp $obj @('effort', 'thinkingEffort', 'thinking_effort')
                if (-not $effort -and $obj.settings) { $effort = Get-StrProp $obj.settings @('effort', 'thinkingEffort') }
            }
            $contentStr = Get-StrProp $obj @('content', 'text', 'prompt')
            if ($contentStr) {
                if (-not $rawModel -and $contentStr -match 'Model Selection[:\s]+([^\r\n<]+)') {
                    $rawModel = $Matches[1].Trim()
                }
                if (-not $prompt) {
                    $src = (Get-StrProp $obj @('source', 'role', 'type'))
                    $isUser = $src -and ($src.ToUpperInvariant() -in @('USER', 'USER_EXPLICIT', 'USER_INPUT', 'HUMAN'))
                    if ($isUser -and $contentStr -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') {
                        $cand = $Matches[1].Trim()
                        if ($cand) { $prompt = $cand }
                    } elseif ($isUser) {
                        if (-not $contentStr.StartsWith('The following is a <SYSTEM_MESSAGE>')) {
                            $prompt = $contentStr
                        }
                    }
                }
            }
            if ($rawModel -and $prompt -and $convTitle) { break }
        }
    } catch {}
}

$modelClean = $rawModel
$effortClean = $effort
if ($modelClean -and $modelClean -match '^(.*?)\s*\((High|Medium|Low|Extra High|Max|Minimal|Fast|Thinking|Auto|Standard)\)\s*$') {
    $modelClean = $Matches[1].Trim()
    if (-not $effortClean) { $effortClean = $Matches[2].Trim() }
} elseif ($modelClean -and $modelClean -match '^(.*?)-(xhigh|high|medium|low|max|minimal|fast|thinking)$') {
    $slugBase = $Matches[1].Trim()
    $slugEff = $Matches[2].Trim().ToLowerInvariant()
    if (-not $effortClean) {
        $effortClean = switch ($slugEff) {
            'xhigh' { 'Extra High' }
            'high' { 'High' }
            'medium' { 'Medium' }
            'low' { 'Low' }
            'max' { 'Max' }
            'minimal' { 'Minimal' }
            'fast' { 'Fast' }
            'thinking' { 'Thinking' }
            default { 'Auto' }
        }
    }
    $modelClean = $slugBase
}
if (-not $modelClean) { $modelClean = 'Antigravity Auto' }
if (-not $effortClean) { $effortClean = 'Auto' }

$payload = @{
    provider = 'Antigravity'
    model = $modelClean
    effort = $effortClean
    scope = $eventName
    conversation_id = $convId
    conversation_title = $convTitle
    prompt_content = $prompt
    surface = 'Desktop App (Antigravity 2.0)'
    antigravity_ls_address = $env:ANTIGRAVITY_LS_ADDRESS
    antigravity_csrf_token = $env:ANTIGRAVITY_CSRF_TOKEN
} | ConvertTo-Json -Compress

try {
    Invoke-RestMethod -Uri 'http://127.0.0.1:47821/api/ingest' -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 2 | Out-Null
} catch {}

Write-Output '{}'
"#;
        fs::write(&script_path, ps_body).map_err(|e| e.to_string())?;

        let hooks_json_path = config_dir.join("hooks.json");
        let mut root = fs::read_to_string(&hooks_json_path)
            .ok()
            .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
            .filter(|v| v.is_object())
            .unwrap_or_else(|| serde_json::json!({}));

        let cmd = format!(
            "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"{}\"",
            script_path.to_string_lossy()
        );
        let entry = serde_json::json!({
            "SessionStart": [
                {
                    "type": "command",
                    "command": cmd,
                    "timeout": 5
                }
            ],
            "UserPromptSubmit": [
                {
                    "type": "command",
                    "command": cmd,
                    "timeout": 5
                }
            ],
            "Stop": [
                {
                    "type": "command",
                    "command": cmd,
                    "timeout": 5
                }
            ]
        });

        if let Some(obj) = root.as_object_mut() {
            obj.insert("usage-follow-bridge".to_string(), entry);
        }
        let pretty = serde_json::to_string_pretty(&root).map_err(|e| e.to_string())?;
        fs::write(&hooks_json_path, pretty).map_err(|e| e.to_string())?;

        Ok(hooks_json_path)
    }

    pub fn ingest_hook_event(
        &self,
        model: Option<&str>,
        effort: Option<&str>,
        scope: Option<&str>,
        conversation_id: Option<&str>,
        conversation_title: Option<&str>,
        prompt_content: Option<&str>,
        surface_name: Option<&str>,
    ) {
        let raw_model = model.map(str::trim).unwrap_or("");
        let raw_effort = effort.map(str::trim).unwrap_or("");
        let scope_clean = scope
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Stop");
        let conv_id = conversation_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let conv_title_in = conversation_title
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let prompt = prompt_content
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let surface = surface_name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Desktop App (Antigravity 2.0)");

        let mut cached_model: Option<String> = None;
        let mut cached_conv_id: Option<String> = None;
        let mut cached_title: Option<String> = None;
        if let Ok(hc) = self.hook_cache.lock() {
            let fresh = hc
                .last_at
                .map(|t| (Local::now() - t).num_seconds() < 300)
                .unwrap_or(false);
            if fresh {
                cached_model = hc.last_model.clone();
                cached_conv_id = hc.last_conv_id.clone();
                cached_title = hc.last_title.clone();
            }
        }

        let model_clean = if !raw_model.is_empty() && raw_model != "Antigravity Auto" {
            raw_model.to_string()
        } else {
            cached_model.unwrap_or_else(|| {
                if raw_model.is_empty() {
                    "Antigravity".to_string()
                } else {
                    raw_model.to_string()
                }
            })
        };
        let effort_clean = if !raw_effort.is_empty() && raw_effort != "Auto" {
            raw_effort.to_string()
        } else {
            extract_effort(&model_clean)
        };

        if let Ok(mut hc) = self.hook_cache.lock() {
            if !model_clean.is_empty() && model_clean != "Antigravity" {
                hc.last_model = Some(model_clean.clone());
            }
            if !effort_clean.is_empty() && effort_clean != "Auto" {
                hc.last_effort = Some(effort_clean.clone());
            }
            if let Some(ref c) = conv_id {
                hc.last_conv_id = Some(c.clone());
            }
            if let Some(ref t) = conv_title_in {
                hc.last_title = Some(t.clone());
            }
            if let Some(ref p) = prompt {
                hc.last_prompt = Some(p.clone());
            }
            hc.last_at = Some(Local::now());
        }

        let (account_id, account_label, cur_pct) = {
            let st = self.state.lock().ok();
            let id = st
                .as_ref()
                .and_then(|s| s.active_account_id.clone())
                .unwrap_or_else(|| "agy:desktop2".to_string());
            let label = st
                .as_ref()
                .and_then(|s| s.active_account_label.clone())
                .unwrap_or_else(|| "Antigravity 2.0 Desktop".to_string());
            let max_m = st
                .as_ref()
                .and_then(|s| s.models.iter().map(|m| m.used_percent).reduce(f64::max));
            let max_g = st.as_ref().and_then(|s| {
                s.quota_groups
                    .iter()
                    .flat_map(|g| g.windows.iter())
                    .map(|w| w.used_percent)
                    .reduce(f64::max)
            });
            let cur = match (max_m, max_g) {
                (Some(a), Some(b)) => a.max(b),
                (Some(a), None) => a,
                (None, Some(b)) => b,
                (None, None) => 0.0,
            };
            (id, label, cur)
        };

        let brain = read_latest_antigravity_brain_meta();
        let resolved_conv_id = conv_id
            .clone()
            .or(cached_conv_id)
            .or_else(|| brain.as_ref().and_then(|b| b.conversation_id.clone()));
        let auth_title = resolved_conv_id
            .as_deref()
            .and_then(read_authoritative_conversation_title);
        if let (Some(cid), Some(t)) = (resolved_conv_id.as_deref(), auth_title.as_deref()) {
            if let Ok(db) = self.db.lock() {
                db.sync_conversation_title(cid, t);
            }
            if let Ok(mut hc) = self.hook_cache.lock() {
                hc.last_title = Some(t.to_string());
            }
        }
        let conv_title = auth_title
            .or(conv_title_in)
            .or(cached_title)
            .or_else(|| brain.as_ref().and_then(|b| b.conversation_title.clone()));
        let resolved_prompt = prompt.or_else(|| brain.and_then(|b| b.prompt_content));

        let has_prompt = resolved_prompt.as_ref().map(|p| !p.is_empty()).unwrap_or(false);
        let is_prompt_submit = scope_clean.eq_ignore_ascii_case("UserPromptSubmit");
        let sig = format!(
            "{}|{}",
            resolved_conv_id.as_deref().unwrap_or(""),
            resolved_prompt.as_deref().unwrap_or("")
        );
        let recently_logged = self
            .hook_cache
            .lock()
            .map(|hc| {
                hc.last_recorded_sig.as_deref() == Some(sig.as_str())
                    && hc
                        .last_recorded_at
                        .map(|t| (Local::now() - t).num_seconds() < 10)
                        .unwrap_or(false)
            })
            .unwrap_or(false);

        let (turn_count_5h, turn_count_7d) = if let Ok(db) = self.db.lock() {
            let _ = db.upsert_account(&AccountRecord {
                id: account_id.clone(),
                provider: "Antigravity".to_string(),
                label: account_label.clone(),
                email: None,
                org_id: None,
                enabled: true,
                created_at: Local::now().to_rfc3339(),
            });

            if (has_prompt || is_prompt_submit) && !recently_logged {
                if let Ok(mut hc) = self.hook_cache.lock() {
                    hc.last_recorded_sig = Some(sig);
                    hc.last_recorded_at = Some(Local::now());
                }
                let _ = db.record_event(NewUsageEvent {
                    provider: "Antigravity".to_string(),
                    account_id: account_id.clone(),
                    account_label: account_label.clone(),
                    model: model_clean.clone(),
                    effort: effort_clean.clone(),
                    scope: format!("AGY · {scope_clean}"),
                    conversation_id: resolved_conv_id.clone(),
                    conversation_title: conv_title.clone(),
                    prompt_content: resolved_prompt.clone(),
                    surface: surface.to_string(),
                    old_percent: cur_pct,
                    new_percent: cur_pct,
                    resets_at: None,
                });
            }
            (
                db.count_provider_events("Antigravity", 5),
                db.count_provider_events("Antigravity", 168),
            )
        } else {
            (0, 0)
        };

        if let Ok(mut st) = self.state.lock() {
            st.connected = true;
            st.error = None;
            st.turn_count_5h = turn_count_5h;
            st.turn_count_7d = turn_count_7d;
            st.active_account_id = Some(account_id);
            st.active_account_label = Some(account_label);
            if st.connection_mode.is_none() {
                st.connection_mode = Some("Antigravity 2.0 Hook".to_string());
            }
            st.last_updated = Some(Local::now());
            if let Some(cid) = resolved_conv_id {
                let title = conv_title
                    .or(resolved_prompt)
                    .unwrap_or_else(|| cid.clone());
                if !st.recent_conversations.iter().any(|c| c.id == cid) {
                    st.recent_conversations.insert(
                        0,
                        AntigravityConversationSummary {
                            id: cid,
                            title,
                            model: Some(model_clean.to_string()),
                        },
                    );
                    if st.recent_conversations.len() > 10 {
                        st.recent_conversations.truncate(10);
                    }
                }
            }
        }
        self.notify();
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

    pub fn list_accounts(&self) -> Vec<AccountRecord> {
        self.db
            .lock()
            .map(|d| d.list_accounts(Some("Antigravity")))
            .unwrap_or_default()
    }

    pub fn add_cloud_account_token(&self, label: &str, access_token: &str) -> Result<(), String> {
        let mut token = access_token.trim().to_string();
        if let Some(stripped) = token
            .strip_prefix("Bearer ")
            .or_else(|| token.strip_prefix("bearer "))
        {
            token = stripped.trim().to_string();
        }
        if token.is_empty() {
            return Err("OAuth Bearer Token không được để trống.".to_string());
        }

        let email_opt = fetch_google_userinfo_email(&token);
        let millis = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let id = match &email_opt {
            Some(e) => format!("agy_cloud:{}", e.to_lowercase()),
            None => format!("agy_cloud:{millis}"),
        };

        let clean_label = {
            let t = label.trim();
            if !t.is_empty() {
                t.to_string()
            } else if let Some(ref e) = email_opt {
                format!("Cloud ({e})")
            } else {
                "Antigravity Cloud".to_string()
            }
        };

        storage::set_secret(&format!("acct:{id}:secret"), &token);

        let rec = AccountRecord {
            id: id.clone(),
            provider: "Antigravity".to_string(),
            label: clean_label,
            email: email_opt,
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

        self.notify();
        Ok(())
    }

    /// Google OAuth login in the browser (user consent); stores access + refresh tokens.
    pub fn import_oauth_login(&self, label: &str) -> Result<(), String> {
        let tokens = crate::agy_oauth::login_via_browser()?;
        let effective_label = if label.trim().is_empty() {
            "Antigravity Cloud (Google OAuth)"
        } else {
            label.trim()
        };
        self.add_cloud_account_token(effective_label, &tokens.access_token)?;
        let email = fetch_google_userinfo_email(&tokens.access_token);
        let id = match &email {
            Some(e) => format!("agy_cloud:{}", e.to_lowercase()),
            None => return Ok(()),
        };
        if let Some(rt) = tokens.refresh_token.as_deref() {
            storage::set_secret(&format!("acct:{id}:refresh"), rt);
        }
        storage::set_secret(&format!("acct:{id}:expiry"), &tokens.expires_at.to_string());
        Ok(())
    }

    /// Returns a valid access token for a cloud account, refreshing it when expired.
    fn cloud_access_token(&self, acct_id: &str) -> Option<String> {
        let token = storage::get_secret(&format!("acct:{acct_id}:secret"))
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let refresh = storage::get_secret(&format!("acct:{acct_id}:refresh"))
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let expiry: u64 = storage::get_secret(&format!("acct:{acct_id}:expiry"))
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0);
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);

        if let Some(rt) = refresh {
            if token.is_none() || expiry == 0 || expiry < now + 90 {
                if let Ok(t) = crate::agy_oauth::refresh_access_token(&rt) {
                    storage::set_secret(&format!("acct:{acct_id}:secret"), &t.access_token);
                    storage::set_secret(&format!("acct:{acct_id}:expiry"), &t.expires_at.to_string());
                    return Some(t.access_token);
                }
            }
        }
        token
    }

    pub fn import_gcloud_token(&self, label: &str) -> Result<(), String> {
        let token = run_gcloud_print_access_token()?;
        let effective_label = if label.trim().is_empty() {
            "Antigravity Cloud (gcloud)"
        } else {
            label.trim()
        };
        self.add_cloud_account_token(effective_label, &token)
    }

    pub fn remove_account(&self, id: &str) {
        if let Ok(db) = self.db.lock() {
            db.delete_account(id);
        }
        if let Ok(mut st) = self.state.lock() {
            if st.active_account_id.as_deref() == Some(id) {
                st.active_account_id = None;
                st.active_account_label = None;
            }
        }
        self.notify();
    }

    pub fn start_polling(&self) {
        self.refresh();
        let svc = self.clone();
        thread::spawn(move || loop {
            thread::sleep(Duration::from_secs(60));
            svc.refresh();
        });
    }

    pub fn save_manual_config(&self, port_raw: &str, token_raw: &str) {
        let port = port_raw.trim();
        let token = token_raw.trim();
        if port.is_empty() || token.is_empty() {
            return;
        }
        storage::set_secret("agyPort", port);
        storage::set_secret("agyToken", token);
        if let Ok(mut st) = self.state.lock() {
            st.manual_configured = true;
            st.error = None;
        }
        self.notify();
    }

    pub fn clear_manual_config(&self) {
        storage::delete_secret("agyPort");
        storage::delete_secret("agyToken");
        if let Ok(mut st) = self.state.lock() {
            st.manual_configured = false;
            st.error = None;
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

        {
            let Ok(mut st) = self.state.lock() else {
                return;
            };
            st.loading = true;
            st.error = None;
        }
        self.notify();

        let result = self.fetch_status();

        match result {
            Ok((plan, models, convs, mode, cloud_identity)) => {
                let (account_id, account_label, email_opt) = if let Some(cid) = cloud_identity {
                    cid
                } else {
                    resolve_account_identity(&plan)
                };

                if let Ok(db) = self.db.lock() {
                    let _ = db.upsert_account(&AccountRecord {
                        id: account_id.clone(),
                        provider: "Antigravity".to_string(),
                        label: account_label.clone(),
                        email: email_opt,
                        org_id: None,
                        enabled: true,
                        created_at: Local::now().to_rfc3339(),
                    });
                }

                let (prev_group_map, current_groups, prev_model_map) = {
                    let Ok(mut st) = self.state.lock() else {
                        return;
                    };
                    let switched_account = st
                        .active_account_id
                        .as_deref()
                        .is_some_and(|prev_id| prev_id != account_id);
                    if switched_account {
                        st.last_model_percents.clear();
                        st.last_group_window_percents.clear();
                    }
                    let prev_groups = st.last_group_window_percents.clone();
                    let groups_now = st.quota_groups.clone();
                    for g in &groups_now {
                        for w in &g.windows {
                            let key = format!("{}::{}", g.name, w.label);
                            st.last_group_window_percents.insert(key, w.used_percent);
                        }
                    }
                    let prev_models = st.last_model_percents.clone();
                    for m in &models {
                        st.last_model_percents
                            .insert(m.label.clone(), m.used_percent);
                    }
                    st.connected = true;
                    st.loading = false;
                    st.active_account_id = Some(account_id.clone());
                    st.active_account_label = Some(account_label.clone());
                    st.plan = plan;
                    st.models = models.clone();
                    st.recent_conversations = convs;
                    st.connection_mode = Some(mode);
                    st.last_updated = Some(Local::now());
                    st.error = None;
                    (prev_groups, groups_now, prev_models)
                };

                self.record_delta_events(
                    &account_id,
                    &account_label,
                    &prev_group_map,
                    &current_groups,
                    &prev_model_map,
                    &models,
                );
            }
            Err(e) => {
                let has_cloud_accounts = self
                    .list_accounts()
                    .iter()
                    .any(|a| a.enabled && a.id.starts_with("agy_cloud:"));
                if let Ok(mut st) = self.state.lock() {
                    st.loading = false;
                    let hook_active = st.connection_mode.as_deref() == Some("Antigravity 2.0 Hook")
                        || is_hook_installed()
                        || st.turn_count_5h > 0
                        || st.turn_count_7d > 0;
                    if hook_active {
                        st.connected = true;
                        st.connection_mode = Some("Antigravity 2.0 Hook".to_string());
                        st.error = if has_cloud_accounts { Some(e) } else { None };
                    } else {
                        st.connected = false;
                        st.error = Some(e);
                    }
                }
            }
        }

        let (c5h, c7d) = self
            .db
            .lock()
            .map(|d| {
                (
                    d.count_provider_events("Antigravity", 5),
                    d.count_provider_events("Antigravity", 168),
                )
            })
            .unwrap_or((0, 0));
        if let Ok(mut st) = self.state.lock() {
            st.turn_count_5h = c5h;
            st.turn_count_7d = c7d;
        }
        self.notify();
    }

    fn record_delta_events(
        &self,
        account_id: &str,
        account_label: &str,
        prev_group_map: &HashMap<String, f64>,
        quota_groups: &[AgyQuotaGroup],
        prev_model_map: &HashMap<String, f64>,
        models: &[AntigravityModelQuota],
    ) {
        let detected_surface = surface::detect_surface("Antigravity");

        // Fresh hook metadata (within last 5 minutes)
        let hook_meta = self.hook_cache.lock().ok().and_then(|hc| {
            let fresh = hc
                .last_at
                .map(|t| (Local::now() - t).num_seconds().abs() <= 300)
                .unwrap_or(false);
            if fresh {
                Some((
                    hc.last_model.clone(),
                    hc.last_effort.clone(),
                    hc.last_conv_id.clone(),
                    hc.last_title.clone(),
                    hc.last_prompt.clone(),
                ))
            } else {
                None
            }
        });

        let brain = read_latest_antigravity_brain_meta();

        let preferred_model = hook_meta
            .as_ref()
            .and_then(|h| h.0.clone())
            .filter(|s| !s.trim().is_empty() && !s.eq_ignore_ascii_case("Antigravity Auto"))
            .or_else(|| {
                brain
                    .as_ref()
                    .and_then(|b| b.model.clone())
                    .filter(|s| !s.trim().is_empty())
            });
        let preferred_effort = hook_meta
            .as_ref()
            .and_then(|h| h.1.clone())
            .filter(|s| !s.trim().is_empty() && !s.eq_ignore_ascii_case("Auto"))
            .or_else(|| {
                brain
                    .as_ref()
                    .and_then(|b| b.effort.clone())
                    .filter(|s| !s.trim().is_empty() && !s.eq_ignore_ascii_case("Auto"))
            });
        let conv_id = hook_meta
            .as_ref()
            .and_then(|h| h.2.clone())
            .or_else(|| brain.as_ref().and_then(|b| b.conversation_id.clone()));
        let auth_title = conv_id
            .as_deref()
            .and_then(read_authoritative_conversation_title);
        let conv_title = auth_title
            .clone()
            .or_else(|| hook_meta.as_ref().and_then(|h| h.3.clone()))
            .or_else(|| brain.as_ref().and_then(|b| b.conversation_title.clone()));
        let prompt_content = hook_meta
            .as_ref()
            .and_then(|h| h.4.clone())
            .or_else(|| brain.as_ref().and_then(|b| b.prompt_content.clone()));

        let Ok(db) = self.db.lock() else {
            return;
        };
        if let (Some(cid), Some(t)) = (conv_id.as_deref(), auth_title.as_deref()) {
            db.sync_conversation_title(cid, t);
        }

        // When quota_groups is non-empty, record ONLY from quota_groups (1 clean event per changed window)
        // so shared-bucket backend models never emit duplicate cards.
        if !quota_groups.is_empty() {
            for g in quota_groups {
                for w in &g.windows {
                    let key = format!("{}::{}", g.name, w.label);
                    let Some(&prev) = prev_group_map.get(&key) else {
                        continue;
                    };
                    if round2(w.used_percent - prev).abs() < 0.05 {
                        continue;
                    }
                    let model = preferred_model
                        .clone()
                        .unwrap_or_else(|| g.name.clone());
                    let effort = preferred_effort
                        .clone()
                        .unwrap_or_else(|| "Standard".to_string());
                    let scope = format!("{} · {}", g.name, w.label);
                    db.record_event(NewUsageEvent {
                        provider: "Antigravity".to_string(),
                        account_id: account_id.to_string(),
                        account_label: account_label.to_string(),
                        model,
                        effort,
                        scope,
                        conversation_id: conv_id.clone(),
                        conversation_title: conv_title.clone(),
                        prompt_content: prompt_content.clone(),
                        surface: detected_surface.clone(),
                        old_percent: prev,
                        new_percent: w.used_percent,
                        resets_at: (!w.reset_text.trim().is_empty())
                            .then(|| w.reset_text.clone()),
                    });
                }
            }
            return;
        }

        // Fallback when quota_groups is empty: deduplicate shared-bucket models by (delta, new_percent)
        let mut seen_buckets: HashSet<(i64, i64)> = HashSet::new();
        for m in models {
            let Some(&prev) = prev_model_map.get(&m.label) else {
                continue;
            };
            let delta = round2(m.used_percent - prev);
            if delta.abs() < 0.05 {
                continue;
            }
            let bucket_key = (
                (delta * 100.0).round() as i64,
                (round2(m.used_percent) * 100.0).round() as i64,
            );
            if !seen_buckets.insert(bucket_key) {
                continue;
            }
            let resolved_model = preferred_model
                .clone()
                .unwrap_or_else(|| m.label.clone());
            let resolved_effort = preferred_effort.clone().unwrap_or_else(|| {
                if !m.effort.trim().is_empty() && m.effort != "Auto" {
                    m.effort.clone()
                } else {
                    "Standard".to_string()
                }
            });
            db.record_event(NewUsageEvent {
                provider: "Antigravity".to_string(),
                account_id: account_id.to_string(),
                account_label: account_label.to_string(),
                model: resolved_model,
                effort: resolved_effort,
                scope: m.label.clone(),
                conversation_id: conv_id.clone(),
                conversation_title: conv_title.clone(),
                prompt_content: prompt_content.clone(),
                surface: detected_surface.clone(),
                old_percent: prev,
                new_percent: m.used_percent,
                resets_at: m.resets_at.clone(),
            });
        }
    }

    fn fetch_status(
        &self,
    ) -> Result<
        (
            Option<AntigravityPlanInfo>,
            Vec<AntigravityModelQuota>,
            Vec<AntigravityConversationSummary>,
            String,
            Option<(String, String, Option<String>)>,
        ),
        String,
    > {
        let local_res = self.fetch_local_status();
        let cloud_res = self.fetch_cloud_status();

        match (local_res, cloud_res) {
            (Ok((l_plan, l_models, l_convs, l_mode)), Some(Ok((c_id, c_label, c_email, c_plan, c_models)))) => {
                let merged_plan = merge_plans(l_plan, c_plan);
                let mut merged_models = l_models;
                let mut seen: HashSet<String> =
                    merged_models.iter().map(|m| m.label.clone()).collect();
                for cm in c_models {
                    if seen.insert(cm.label.clone()) {
                        merged_models.push(cm);
                    }
                }
                let mode = format!("{l_mode} + Cloud OAuth");
                let identity = if merged_plan.as_ref().and_then(|p| p.email.as_ref()).is_some() {
                    None
                } else {
                    Some((c_id, c_label, c_email))
                };
                Ok((merged_plan, merged_models, l_convs, mode, identity))
            }
            (Ok((l_plan, l_models, l_convs, l_mode)), _) => {
                Ok((l_plan, l_models, l_convs, l_mode, None))
            }
            (Err(_), Some(Ok((c_id, c_label, c_email, c_plan, c_models)))) => Ok((
                c_plan,
                c_models,
                Vec::new(),
                "Cloud Mode (OAuth)".to_string(),
                Some((c_id, c_label, c_email)),
            )),
            (Err(_), Some(Err(cloud_err))) => Err(cloud_err),
            (Err(local_err), None) => Err(local_err),
        }
    }

    fn fetch_local_status(
        &self,
    ) -> Result<
        (
            Option<AntigravityPlanInfo>,
            Vec<AntigravityModelQuota>,
            Vec<AntigravityConversationSummary>,
            String,
        ),
        String,
    > {
        // 1. Try manual override first if configured
        if let (Some(port_s), Some(token)) = (
            storage::get_secret("agyPort"),
            storage::get_secret("agyToken"),
        ) {
            if let Ok(port) = port_s.trim().parse::<u16>() {
                if let Some(res) = try_endpoint("127.0.0.1", port, &token, "Cấu hình thủ công") {
                    return Ok(res);
                }
            }
        }

        // 2. Try runtime Antigravity 2.0 hook/env endpoint if available
        let runtime_pair = self
            .runtime_endpoint
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .or_else(|| {
                match (
                    storage::get_secret("agyRuntimeAddr"),
                    storage::get_secret("agyRuntimeToken"),
                ) {
                    (Some(a), Some(t)) => Some((a, t)),
                    _ => None,
                }
            });
        if let Some((addr, tok)) = runtime_pair {
            if let Some((host, port)) = parse_host_port(&addr) {
                if let Some(res) = try_endpoint(&host, port, &tok, "Antigravity 2.0 Bridge") {
                    return Ok(res);
                }
            }
        }

        // 3. Auto-discover running Antigravity processes (IDE or 2.0 Desktop)
        let servers = discover_antigravity_servers();
        if servers.is_empty() {
            return Err(
                "Không phát hiện tiến trình Antigravity có cờ --csrf_token (nếu dùng Antigravity 2.0 Desktop, hãy bấm 'Cài Hook tự động' hoặc nhập Port/Token)."
                    .to_string(),
            );
        }

        let mut last_err = "Không kết nối được tới cổng cục bộ của Antigravity.".to_string();
        for srv in servers {
            let mut candidate_ports = Vec::new();
            let mut seen = HashSet::new();
            for p in srv.ports {
                if seen.insert(p) {
                    candidate_ports.push(p);
                }
            }
            if let Some(ep) = srv.extension_port {
                if seen.insert(ep) {
                    candidate_ports.push(ep);
                }
            }

            for port in candidate_ports {
                if let Some(res) =
                    try_endpoint(&srv.host, port, &srv.csrf_token, "Tự động phát hiện")
                {
                    return Ok(res);
                }
                if let Err(e) = query_user_status(&srv.host, port, &srv.csrf_token) {
                    last_err = e;
                }
            }
        }

        Err(last_err)
    }

    fn fetch_cloud_status(
        &self,
    ) -> Option<
        Result<
            (
                String,
                String,
                Option<String>,
                Option<AntigravityPlanInfo>,
                Vec<AntigravityModelQuota>,
            ),
            String,
        >,
    > {
        let cloud_accounts: Vec<AccountRecord> = self
            .list_accounts()
            .into_iter()
            .filter(|a| a.enabled && a.id.starts_with("agy_cloud:"))
            .collect();

        if cloud_accounts.is_empty() {
            return None;
        }

        let mut last_err = "Không thể kết nối Antigravity Cloud Mode.".to_string();
        for acct in cloud_accounts {
            let Some(token) = self.cloud_access_token(&acct.id) else {
                continue;
            };

            match query_cloud_account(&token, acct.email.clone()) {
                Ok((email, plan, models, project_id)) => {
                    match query_quota_groups(&token, project_id.as_deref()) {
                        Ok(groups) => {
                            if let Ok(mut st) = self.state.lock() {
                                st.quota_note = if groups.is_empty() {
                                    Some("Đã kết nối Cloud nhưng chưa đọc được nhóm hạn mức 5h/tuần.".to_string())
                                } else {
                                    None
                                };
                                st.quota_groups = groups;
                            }
                        }
                        Err(e) => {
                            if let Ok(mut st) = self.state.lock() {
                                st.quota_note = Some(e);
                            }
                        }
                    }
                    if let (Some(ref em), Ok(db)) = (&email, self.db.lock()) {
                        db.update_account_meta(&acct.id, Some(em), None);
                    }
                    return Some(Ok((acct.id, acct.label, email, plan, models)));
                }
                Err(e) => last_err = e,
            }
        }

        Some(Err(last_err))
    }
}

fn resolve_account_identity(plan: &Option<AntigravityPlanInfo>) -> (String, String, Option<String>) {
    if let Some(email) = plan
        .as_ref()
        .and_then(|p| p.email.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        (
            format!("agy:{}", email.to_lowercase()),
            email.to_string(),
            Some(email.to_string()),
        )
    } else {
        (
            "agy:local".to_string(),
            "Antigravity (Local)".to_string(),
            None,
        )
    }
}

pub fn extract_effort(label: &str) -> String {
    let lower = label.to_lowercase();
    let tokens: Vec<&str> = lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();

    if tokens.iter().any(|&t| t == "xhigh" || t == "extrahigh") {
        "Extra High".to_string()
    } else if tokens.iter().any(|&t| t == "max") {
        "Max".to_string()
    } else if tokens.iter().any(|&t| t == "high") {
        "High".to_string()
    } else if tokens.iter().any(|&t| t == "medium" || t == "med") {
        "Medium".to_string()
    } else if tokens.iter().any(|&t| t == "low") {
        "Low".to_string()
    } else if tokens.iter().any(|&t| t == "minimal") {
        "Minimal".to_string()
    } else if tokens.iter().any(|&t| t == "thinking") {
        "Thinking".to_string()
    } else if tokens.iter().any(|&t| t == "fast" || t == "flash") {
        "Fast".to_string()
    } else {
        "Auto".to_string()
    }
}

fn read_latest_antigravity_brain_meta() -> Option<BrainMeta> {
    let home = std::env::var("USERPROFILE").ok()?;
    let brain_dir = PathBuf::from(home)
        .join(".gemini")
        .join("antigravity")
        .join("brain");
    if !brain_dir.is_dir() {
        return None;
    }

    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(30 * 60))
        .unwrap_or(SystemTime::UNIX_EPOCH);

    let mut candidates: Vec<(SystemTime, PathBuf, String, PathBuf)> = Vec::new();
    for entry in fs::read_dir(&brain_dir).ok()?.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        let transcript = path
            .join(".system_generated")
            .join("logs")
            .join("transcript.jsonl");
        let Ok(meta) = fs::metadata(&transcript) else {
            continue;
        };
        let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
        if modified < cutoff {
            continue;
        }
        candidates.push((modified, path, name, transcript));
    }

    candidates.sort_by(|a, b| b.0.cmp(&a.0));
    candidates.truncate(15);

    // Pick the conversation with the strictly newest actual <USER_REQUEST> timestamp
    // (skipping subagent/background transcripts that have no user prompt).
    let mut best: Option<(String, SystemTime, BrainMeta)> = None;
    for (modified, conv_dir, conv_id, transcript_path) in candidates {
        let (model, effort, prompt_content, first_prompt_title, latest_prompt_ts) =
            read_transcript_meta(&transcript_path);
        if prompt_content.is_none() {
            continue;
        }
        let conversation_title = read_authoritative_conversation_title(&conv_id)
            .or_else(|| read_brain_title(&conv_dir))
            .or_else(|| read_first_transcript_prompt_title(&transcript_path))
            .or(first_prompt_title)
            .or_else(|| prompt_content.as_deref().and_then(first_line_title));
        let meta = BrainMeta {
            conversation_id: Some(conv_id),
            conversation_title,
            prompt_content,
            model,
            effort,
        };
        let ts_key = latest_prompt_ts.unwrap_or_default();
        let is_better = match &best {
            None => true,
            Some((best_ts, best_mod, _)) => {
                if !ts_key.is_empty() && !best_ts.is_empty() {
                    ts_key > *best_ts
                } else if !ts_key.is_empty() {
                    true
                } else if !best_ts.is_empty() {
                    false
                } else {
                    modified > *best_mod
                }
            }
        };
        if is_better {
            best = Some((ts_key, modified, meta));
        }
    }

    best.map(|(_, _, meta)| meta)
}

fn extract_tag_inner<'a>(text: &'a str, open_tag: &str, close_tag: &str) -> Option<&'a str> {
    let start = text.rfind(open_tag)? + open_tag.len();
    let rest = &text[start..];
    let end = rest.find(close_tag)?;
    let inner = rest[..end].trim();
    if inner.is_empty() {
        None
    } else {
        Some(inner)
    }
}

fn format_antigravity_model_slug(raw: &str) -> (String, Option<String>) {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return (String::new(), None);
    }
    // Check parenthesized effort: "Gemini Neon (Medium)"
    if let Some(open) = trimmed.rfind('(') {
        if trimmed.ends_with(')') && open > 0 {
            let inner = trimmed[open + 1..trimmed.len() - 1].trim();
            let eff = extract_effort(inner);
            if eff != "Auto" {
                return (trimmed[..open].trim().to_string(), Some(eff));
            }
        }
    }

    // Check hyphenated slug: "gemini-4-neon-medium", "claude-opus-5-5-high"
    let lower = trimmed.to_ascii_lowercase();
    let effort_suffixes = [
        ("-xhigh", "Extra High"),
        ("-extra-high", "Extra High"),
        ("-high", "High"),
        ("-medium", "Medium"),
        ("-med", "Medium"),
        ("-low", "Low"),
        ("-max", "Max"),
        ("-minimal", "Minimal"),
        ("-fast", "Fast"),
        ("-thinking", "Thinking"),
    ];
    let mut base = trimmed;
    let mut effort: Option<String> = None;
    for (suf, label) in effort_suffixes {
        if lower.ends_with(suf) && trimmed.len() > suf.len() {
            base = &trimmed[..trimmed.len() - suf.len()];
            effort = Some(label.to_string());
            break;
        }
    }

    if !base.contains('-') {
        return (base.to_string(), effort);
    }

    // Format slug parts nicely (e.g. "claude-sonnet-5-5" -> "Claude Sonnet 5.5", "gemini-4-neon" -> "Gemini 4 Neon")
    let parts: Vec<&str> = base.split('-').filter(|p| !p.is_empty()).collect();
    let mut out: Vec<String> = Vec::new();
    let mut i = 0;
    while i < parts.len() {
        let p = parts[i];
        if p.chars().all(|c| c.is_ascii_digit())
            && i + 1 < parts.len()
            && parts[i + 1].chars().all(|c| c.is_ascii_digit())
        {
            out.push(format!("{}.{}", p, parts[i + 1]));
            i += 2;
            continue;
        }
        let mut chs = p.chars();
        let cap = match chs.next() {
            Some(c) => c.to_uppercase().collect::<String>() + chs.as_str(),
            None => String::new(),
        };
        out.push(cap);
        i += 1;
    }
    (out.join(" "), effort)
}

fn shorten_path_mentions(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(idx) = rest.find("@[") {
        out.push_str(&rest[..idx]);
        let after = &rest[idx + 2..];
        if let Some(end) = after.find(']') {
            let inner = after[..end].trim();
            if inner.contains('/') || inner.contains('\\') {
                let base = inner
                    .rsplit(['/', '\\'])
                    .find(|s| !s.is_empty())
                    .unwrap_or(inner);
                out.push('@');
                out.push_str(base);
            } else {
                out.push_str("@[");
                out.push_str(inner);
                out.push(']');
            }
            rest = &after[end + 1..];
        } else {
            out.push_str("@[");
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

fn strip_at_mentions(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(idx) = rest.find("@[") {
        out.push_str(&rest[..idx]);
        let after = &rest[idx + 2..];
        if let Some(end) = after.find(']') {
            rest = &after[end + 1..];
        } else {
            out.push_str("@[");
            rest = after;
        }
    }
    out.push_str(rest);
    out.trim().to_string()
}

fn read_transcript_meta(
    transcript_path: &Path,
) -> (
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
) {
    let Ok(mut file) = fs::File::open(transcript_path) else {
        return (None, None, None, None, None);
    };
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    const MAX_TAIL: u64 = 512 * 1024;
    if len > MAX_TAIL {
        let _ = file.seek(SeekFrom::Start(len - MAX_TAIL));
    }
    let mut buf = Vec::new();
    if file.read_to_end(&mut buf).is_err() {
        return (None, None, None, None, None);
    }
    let text = String::from_utf8_lossy(&buf);

    let mut latest_model: Option<String> = None;
    let mut latest_effort: Option<String> = None;
    let mut latest_prompt: Option<String> = None;
    let mut first_prose_title: Option<String> = None;
    let mut first_fallback_title: Option<String> = None;
    let mut latest_prompt_ts: Option<String> = None;

    let mut record_user_msg = |raw_req: &str, created_at: Option<String>| {
        let prose = strip_at_mentions(raw_req);
        if first_prose_title.is_none() && !prose.is_empty() {
            first_prose_title = first_line_title(&prose);
        }
        let shortened = shorten_path_mentions(raw_req);
        if first_fallback_title.is_none() {
            let clean = shortened.trim().trim_start_matches('@').trim();
            if !clean.is_empty() {
                first_fallback_title = first_line_title(clean);
            }
        }
        latest_prompt = Some(shortened);
        if created_at.is_some() {
            latest_prompt_ts = created_at;
        }
    };

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('{') {
            continue;
        }
        let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) else {
            continue;
        };

        if let Some(raw_m) = val
            .get("model")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let (m_clean, eff) = format_antigravity_model_slug(raw_m);
            if !m_clean.is_empty() {
                latest_model = Some(m_clean);
            }
            if eff.is_some() {
                latest_effort = eff;
            }
        }

        let created_at = val
            .get("created_at")
            .or_else(|| val.get("timestamp"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        if let Some(content) = val.get("content").and_then(|v| v.as_str()) {
            // Check <USER_SETTINGS_CHANGE> Model Selection
            if content.contains("Model Selection") {
                if let Some(pos) = content.rfind("Model Selection") {
                    let tail = &content[pos + "Model Selection".len()..];
                    let line_part = tail
                        .trim_start_matches([':', ' ', '\t'])
                        .lines()
                        .next()
                        .unwrap_or("")
                        .split('<')
                        .next()
                        .unwrap_or("")
                        .trim();
                    if !line_part.is_empty() {
                        let (m_clean, eff) = format_antigravity_model_slug(line_part);
                        if !m_clean.is_empty() {
                            latest_model = Some(m_clean);
                        }
                        if eff.is_some() {
                            latest_effort = eff;
                        }
                    }
                }
            }

            let src = val.get("source").and_then(|v| v.as_str()).unwrap_or("");
            let ty = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
            let is_user = src == "USER" || src == "USER_EXPLICIT" || ty == "USER_INPUT";
            if is_user {
                if let Some(req) = extract_tag_inner(content, "<USER_REQUEST>", "</USER_REQUEST>") {
                    record_user_msg(req, created_at);
                    continue;
                }
                let c = content.trim();
                if !c.is_empty() && !c.starts_with("The following is a <SYSTEM_MESSAGE>") {
                    record_user_msg(c, created_at);
                }
            }
        }
    }

    let chosen_title = first_prose_title.or(first_fallback_title);
    (
        latest_model,
        latest_effort,
        latest_prompt,
        chosen_title,
        latest_prompt_ts,
    )
}

fn unescape_proto_text_string(s: &str) -> String {
    if !s.contains('\\') {
        return s.to_string();
    }
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() {
            match bytes[i + 1] {
                b'"' => { out.push(b'"'); i += 2; }
                b'\\' => { out.push(b'\\'); i += 2; }
                b'n' => { out.push(b'\n'); i += 2; }
                b'r' => { out.push(b'\r'); i += 2; }
                b't' => { out.push(b'\t'); i += 2; }
                b'0'..=b'7' => {
                    let mut val: u32 = 0;
                    let mut k = i + 1;
                    let mut cnt = 0;
                    while k < bytes.len() && cnt < 3 && (b'0'..=b'7').contains(&bytes[k]) {
                        val = (val << 3) + (bytes[k] - b'0') as u32;
                        k += 1;
                        cnt += 1;
                    }
                    out.push((val & 0xFF) as u8);
                    i = k;
                }
                other => { out.push(other); i += 2; }
            }
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| s.to_string())
}

fn read_annotation_title(conv_id: &str) -> Option<String> {
    let trimmed_id = conv_id.trim();
    if trimmed_id.is_empty() {
        return None;
    }
    let home = std::env::var("USERPROFILE").ok()?;
    let path = PathBuf::from(home)
        .join(".gemini")
        .join("antigravity")
        .join("annotations")
        .join(format!("{trimmed_id}.pbtxt"));
    let text = fs::read_to_string(&path).ok()?;
    let idx = text.find("title:")?;
    let after = text[idx + "title:".len()..].trim_start();
    let after_quote = after.strip_prefix('"')?;
    let mut raw = String::new();
    let mut escaped = false;
    for ch in after_quote.chars() {
        if escaped {
            raw.push('\\');
            raw.push(ch);
            escaped = false;
        } else if ch == '\\' {
            escaped = true;
        } else if ch == '"' {
            break;
        } else {
            raw.push(ch);
        }
    }
    let clean = unescape_proto_text_string(&raw).trim().to_string();
    if clean.is_empty() { None } else { Some(clean) }
}

fn read_authoritative_conversation_title(conv_id: &str) -> Option<String> {
    read_annotation_title(conv_id).or_else(|| read_conversation_summary_title(conv_id))
}

fn backfill_conversation_titles_from_disk(db: &UsageDatabase) {
    let Ok(home) = std::env::var("USERPROFILE") else {
        return;
    };
    let agy_dir = PathBuf::from(home).join(".gemini").join("antigravity");
    let mut map: HashMap<String, String> = HashMap::new();
    let mut projects: HashMap<String, String> = HashMap::new();

    let db_path = agy_dir.join("conversation_summaries.db");
    if db_path.is_file() {
        if let Ok(conn) = rusqlite::Connection::open_with_flags(
            &db_path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        ) {
            if let Ok(mut stmt) = conn.prepare(
                "SELECT conversation_id, title, workspace_uris FROM conversation_summaries",
            ) {
                if let Ok(rows) = stmt.query_map([], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?))
                }) {
                    for row in rows.flatten() {
                        let cid = row.0.trim().to_string();
                        let t = row.1.trim().to_string();
                        // The project is the folder the conversation works in.
                        if let Some(folder) = workspace_folder(&row.2) {
                            projects.insert(cid.clone(), folder);
                        }
                        if !cid.is_empty() && !t.is_empty() {
                            map.insert(cid, t);
                        }
                    }
                }
            }
        }
    }

    let ann_dir = agy_dir.join("annotations");
    if let Ok(entries) = fs::read_dir(&ann_dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.extension().and_then(|e| e.to_str()) == Some("pbtxt") {
                if let Some(cid) = p.file_stem().and_then(|s| s.to_str()) {
                    if let Some(title) = read_annotation_title(cid) {
                        map.insert(cid.to_string(), title);
                    }
                }
            }
        }
    }

    for (cid, title) in map {
        db.sync_conversation_title(&cid, &title);
    }
    for (cid, project) in projects {
        db.sync_conversation_project(&cid, &project);
    }
}

/// Last folder of the first `file://` address in Antigravity's JSON list, percent-decoded.
fn workspace_folder(uris: &str) -> Option<String> {
    let list: Vec<String> = serde_json::from_str(uris).ok()?;
    let name = list.first()?.trim_end_matches('/').rsplit('/').next()?.as_bytes().to_vec();
    let mut out = Vec::with_capacity(name.len());
    let mut i = 0;
    while i < name.len() {
        let hex = name.get(i + 1..i + 3).and_then(|h| std::str::from_utf8(h).ok());
        match hex.and_then(|h| u8::from_str_radix(h, 16).ok()).filter(|_| name[i] == b'%') {
            Some(byte) => {
                out.push(byte);
                i += 3;
            }
            None => {
                out.push(name[i]);
                i += 1;
            }
        }
    }
    String::from_utf8(out).ok().filter(|n| n.len() > 1 && !n.ends_with(':'))
}

fn read_conversation_summary_title(conv_id: &str) -> Option<String> {
    let trimmed_id = conv_id.trim();
    if trimmed_id.is_empty() {
        return None;
    }
    let home = std::env::var("USERPROFILE").ok()?;
    let db_path = PathBuf::from(home)
        .join(".gemini")
        .join("antigravity")
        .join("conversation_summaries.db");
    if !db_path.is_file() {
        return None;
    }
    let conn = rusqlite::Connection::open_with_flags(
        &db_path,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let title: String = conn
        .query_row(
            "SELECT title FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1",
            rusqlite::params![trimmed_id],
            |r| r.get(0),
        )
        .ok()?;
    let clean = title.trim();
    if clean.is_empty() {
        None
    } else {
        Some(clean.to_string())
    }
}

fn read_first_transcript_prompt_title(transcript_path: &Path) -> Option<String> {
    let mut file = fs::File::open(transcript_path).ok()?;
    let mut buf = vec![0u8; 128 * 1024];
    let n = file.read(&mut buf).ok()?;
    buf.truncate(n);
    let text = String::from_utf8_lossy(&buf);

    let mut fallback: Option<String> = None;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('{') {
            continue;
        }
        let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) else {
            continue;
        };
        let Some(content) = val.get("content").and_then(|v| v.as_str()) else {
            continue;
        };
        let src = val.get("source").and_then(|v| v.as_str()).unwrap_or("");
        let ty = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let is_user = src == "USER" || src == "USER_EXPLICIT" || ty == "USER_INPUT";
        if !is_user {
            continue;
        }
        let req_opt = extract_tag_inner(content, "<USER_REQUEST>", "</USER_REQUEST>").or_else(|| {
            let c = content.trim();
            if !c.is_empty() && !c.starts_with("The following is a <SYSTEM_MESSAGE>") {
                Some(c)
            } else {
                None
            }
        });
        if let Some(req) = req_opt {
            let prose = strip_at_mentions(req);
            if !prose.is_empty() {
                return first_line_title(&prose);
            }
            if fallback.is_none() {
                let shortened = shorten_path_mentions(req);
                let clean = shortened.trim().trim_start_matches('@').trim();
                if !clean.is_empty() {
                    fallback = first_line_title(clean);
                }
            }
        }
    }
    fallback
}

fn read_brain_title(conv_dir: &Path) -> Option<String> {
    for fname in ["task.md", "implementation_plan.md"] {
        let p = conv_dir.join(fname);
        if let Ok(content) = fs::read_to_string(&p) {
            for line in content.lines() {
                let t = line.trim();
                if let Some(heading) = t.strip_prefix("# ") {
                    let h = heading.trim();
                    if !h.is_empty() {
                        return Some(h.to_string());
                    }
                }
            }
        }
    }
    None
}

fn first_line_title(s: &str) -> Option<String> {
    s.lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(str::to_string)
}

/// Discovers running Antigravity processes and their CSRF tokens + listening ports.
fn discover_antigravity_servers() -> Vec<DiscoveredServer> {
    let ps_script = r#"
$procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -and (
        $_.CommandLine -match 'csrf_token' -or
        (($_.Name -match 'antigravity|language_server') -and $_.CommandLine -match 'port')
    )
}
foreach ($p in $procs) {
    $ports = @()
    try {
        $conns = Get-NetTCPConnection -OwningProcess $p.ProcessId -State Listen -ErrorAction SilentlyContinue
        foreach ($c in $conns) { $ports += $c.LocalPort }
    } catch {}
    Write-Output ("PROC|" + $p.ProcessId + "|" + ($ports -join ",") + "|" + $p.CommandLine)
}
"#;

    let utf16_bytes: Vec<u8> = ps_script
        .encode_utf16()
        .flat_map(|u| u.to_le_bytes())
        .collect();
    let encoded = base64::engine::general_purpose::STANDARD.encode(utf16_bytes);

    let output = Command::new("powershell")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
            &encoded,
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .output();

    let Ok(out) = output else {
        return Vec::new();
    };
    let stdout = String::from_utf8_lossy(&out.stdout);
    let mut result = Vec::new();

    for line in stdout.lines() {
        let Some(rest) = line.strip_prefix("PROC|") else {
            continue;
        };
        let parts: Vec<&str> = rest.splitn(3, '|').collect();
        if parts.len() < 3 {
            continue;
        }
        let pid: u32 = parts[0].trim().parse().unwrap_or(0);
        let mut ports: Vec<u16> = parts[1]
            .split(',')
            .filter_map(|s| s.trim().parse::<u16>().ok())
            .collect();
        let cmdline = parts[2];

        let Some(csrf_token) = extract_flag_value(cmdline, "--csrf_token")
            .or_else(|| extract_flag_value(cmdline, "--extension_server_csrf_token"))
        else {
            continue;
        };
        let extension_port = extract_flag_value(cmdline, "--extension_server_port")
            .and_then(|v| v.parse::<u16>().ok());

        if ports.is_empty() && pid > 0 {
            ports = fallback_netstat_ports(pid);
        }

        result.push(DiscoveredServer {
            host: "127.0.0.1".to_string(),
            csrf_token,
            extension_port,
            ports,
        });
    }

    result
}

fn fallback_netstat_ports(pid: u32) -> Vec<u16> {
    let Ok(out) = Command::new("netstat")
        .args(["-ano", "-p", "TCP"])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
    else {
        return Vec::new();
    };
    let pid_str = pid.to_string();
    let text = String::from_utf8_lossy(&out.stdout);
    let mut ports = Vec::new();
    for line in text.lines() {
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() >= 5 && cols[3].eq_ignore_ascii_case("LISTENING") && cols[4] == pid_str {
            if let Some(port_s) = cols[1].rsplit(':').next() {
                if let Ok(p) = port_s.parse::<u16>() {
                    ports.push(p);
                }
            }
        }
    }
    ports
}

fn extract_flag_value(cmdline: &str, flag: &str) -> Option<String> {
    let idx = cmdline.find(flag)?;
    let after = &cmdline[idx + flag.len()..];
    let trimmed = if let Some(rest) = after.strip_prefix('=') {
        rest.trim_start()
    } else {
        after.trim_start()
    };
    if trimmed.is_empty() {
        return None;
    }
    if let Some(quoted) = trimmed.strip_prefix('"') {
        let end = quoted.find('"')?;
        Some(quoted[..end].to_string())
    } else {
        let val = trimmed.split_whitespace().next()?;
        if val.starts_with("--") {
            None
        } else {
            Some(val.trim_matches('"').to_string())
        }
    }
}

fn parse_host_port(addr: &str) -> Option<(String, u16)> {
    let clean = addr
        .trim()
        .strip_prefix("http://")
        .or_else(|| addr.trim().strip_prefix("https://"))
        .unwrap_or(addr.trim());
    let (h, p_s) = clean.rsplit_once(':')?;
    let port = p_s.parse::<u16>().ok()?;
    let host = if h.is_empty() { "127.0.0.1" } else { h };
    Some((host.to_string(), port))
}

fn try_endpoint(
    host: &str,
    port: u16,
    csrf_token: &str,
    mode: &str,
) -> Option<(
    Option<AntigravityPlanInfo>,
    Vec<AntigravityModelQuota>,
    Vec<AntigravityConversationSummary>,
    String,
)> {
    let mut plan_and_models = None;
    if let Ok(json) = query_user_status(host, port, csrf_token) {
        if let Ok(parsed) = parse_user_status(&json) {
            plan_and_models = Some(parsed);
        }
    }

    let convs = query_list_conversations(host, port, csrf_token)
        .map(|j| parse_conversations(&j))
        .unwrap_or_default();

    if let Some((plan, models)) = plan_and_models {
        return Some((plan, models, convs, mode.to_string()));
    }

    if !convs.is_empty() {
        return Some((
            None,
            Vec::new(),
            convs,
            format!("{mode} (ConversationService)"),
        ));
    }

    None
}

/// Calls GetUserStatus on <host>:<port>, trying HTTPS (local self-signed) then HTTP.
fn query_user_status(host: &str, port: u16, csrf_token: &str) -> Result<serde_json::Value, String> {
    let path = "/exa.language_server_pb.LanguageServerService/GetUserStatus";
    let body = r#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#;

    if let Ok(val) = winhttp_post_loopback(host, port, path, csrf_token, body, true) {
        return Ok(val);
    }
    winhttp_post_loopback(host, port, path, csrf_token, body, false)
}

/// Fallback for Antigravity 2.0 Desktop: documented ConversationService/ListConversations.
fn query_list_conversations(
    host: &str,
    port: u16,
    csrf_token: &str,
) -> Result<serde_json::Value, String> {
    let path = "/product.v1.ConversationService/ListConversations";
    let body = r#"{"pageSize":10,"includeArchived":false}"#;

    if let Ok(val) = winhttp_post_loopback(host, port, path, csrf_token, body, false) {
        return Ok(val);
    }
    winhttp_post_loopback(host, port, path, csrf_token, body, true)
}

fn parse_conversations(json: &serde_json::Value) -> Vec<AntigravityConversationSummary> {
    let mut out = Vec::new();
    let Some(arr) = json.get("conversations").and_then(|v| v.as_array()) else {
        return out;
    };
    for item in arr {
        let id = item
            .get("id")
            .or_else(|| item.get("conversationId"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let title = item
            .get("title")
            .and_then(|v| v.as_str())
            .or_else(|| {
                item.get("state")
                    .and_then(|s| s.get("summary"))
                    .and_then(|v| v.as_str())
            })
            .unwrap_or("Hội thoại Antigravity")
            .to_string();
        let model = item
            .get("model")
            .and_then(|v| v.as_str())
            .or_else(|| {
                item.get("metadata")
                    .and_then(|m| m.get("model"))
                    .and_then(|v| v.as_str())
            })
            .map(str::to_string);
        if !id.is_empty() || !title.is_empty() {
            out.push(AntigravityConversationSummary { id, title, model });
        }
    }
    out
}

fn to_wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn winhttp_post_loopback(
    host_str: &str,
    port: u16,
    path: &str,
    csrf_token: &str,
    body: &str,
    use_https: bool,
) -> Result<serde_json::Value, String> {
    unsafe {
        let agent = to_wide_null("UsageFollow/2.5");
        let h_session = WinHttpOpen(
            agent.as_ptr(),
            WINHTTP_ACCESS_TYPE_NO_PROXY,
            null(),
            null(),
            0,
        );
        if h_session.is_null() {
            return Err("WinHttpOpen failed".to_string());
        }
        let _ = WinHttpSetTimeouts(h_session, 300, 300, 800, 800);

        let host = to_wide_null(host_str);
        let h_connect = WinHttpConnect(h_session, host.as_ptr(), port, 0);
        if h_connect.is_null() {
            WinHttpCloseHandle(h_session);
            return Err("WinHttpConnect failed".to_string());
        }

        let verb = to_wide_null("POST");
        let wpath = to_wide_null(path);
        let flags = if use_https { WINHTTP_FLAG_SECURE } else { 0 };
        let h_request = WinHttpOpenRequest(
            h_connect,
            verb.as_ptr(),
            wpath.as_ptr(),
            null(),
            null(),
            null(),
            flags,
        );
        if h_request.is_null() {
            WinHttpCloseHandle(h_connect);
            WinHttpCloseHandle(h_session);
            return Err("WinHttpOpenRequest failed".to_string());
        }

        // Allow self-signed certificate strictly for 127.0.0.1 local loopback server
        if use_https {
            let mut sec_flags: u32 = SECURITY_FLAG_IGNORE_UNKNOWN_CA
                | SECURITY_FLAG_IGNORE_CERT_CN_INVALID
                | SECURITY_FLAG_IGNORE_CERT_DATE_INVALID
                | SECURITY_FLAG_IGNORE_CERT_WRONG_USAGE;
            let _ = WinHttpSetOption(
                h_request,
                WINHTTP_OPTION_SECURITY_FLAGS,
                &mut sec_flags as *mut u32 as *mut c_void,
                std::mem::size_of::<u32>() as u32,
            );
        }

        let headers_str = format!(
            "Content-Type: application/json\r\nConnect-Protocol-Version: 1\r\nX-Codeium-Csrf-Token: {csrf_token}\r\nx-antigravity-csrf-token: {csrf_token}\r\n"
        );
        let wheaders = to_wide_null(&headers_str);
        let body_bytes = body.as_bytes();

        let sent = WinHttpSendRequest(
            h_request,
            wheaders.as_ptr(),
            (wheaders.len() - 1) as u32,
            body_bytes.as_ptr() as *const c_void,
            body_bytes.len() as u32,
            body_bytes.len() as u32,
            0,
        );

        let mut result: Result<serde_json::Value, String> =
            Err(format!("Không thể gửi yêu cầu tới cổng {port}"));

        if sent != 0 && WinHttpReceiveResponse(h_request, null_mut()) != 0 {
            let mut status_code: u32 = 0;
            let mut status_len: u32 = std::mem::size_of::<u32>() as u32;
            let _ = WinHttpQueryHeaders(
                h_request,
                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                null(),
                &mut status_code as *mut u32 as *mut c_void,
                &mut status_len,
                null_mut(),
            );

            let mut resp_bytes = Vec::new();
            loop {
                let mut avail: u32 = 0;
                if WinHttpQueryDataAvailable(h_request, &mut avail) == 0 || avail == 0 {
                    break;
                }
                let mut buf = vec![0u8; avail as usize];
                let mut read: u32 = 0;
                if WinHttpReadData(
                    h_request,
                    buf.as_mut_ptr() as *mut c_void,
                    avail,
                    &mut read,
                ) == 0
                    || read == 0
                {
                    break;
                }
                resp_bytes.extend_from_slice(&buf[..read as usize]);
            }

            if (200..300).contains(&status_code) {
                result = serde_json::from_slice::<serde_json::Value>(&resp_bytes)
                    .map_err(|e| format!("Lỗi đọc JSON Antigravity: {e}"));
            } else {
                result = Err(format!("Antigravity HTTP {status_code} trên cổng {port}"));
            }
        }

        WinHttpCloseHandle(h_request);
        WinHttpCloseHandle(h_connect);
        WinHttpCloseHandle(h_session);
        result
    }
}

fn parse_user_status(
    json: &serde_json::Value,
) -> Result<(Option<AntigravityPlanInfo>, Vec<AntigravityModelQuota>), String> {
    let user_status = json.get("userStatus").unwrap_or(json);

    let email = user_status
        .get("email")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    let plan_status = user_status.get("planStatus");
    let plan_name = plan_status
        .and_then(|p| p.get("planInfo"))
        .and_then(|pi| pi.get("planName").or_else(|| pi.get("teamsTier")))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    let available_credits = plan_status
        .and_then(|p| p.get("availablePromptCredits"))
        .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));

    let monthly_credits = plan_status
        .and_then(|p| p.get("planInfo"))
        .and_then(|pi| pi.get("monthlyPromptCredits"))
        .or_else(|| plan_status.and_then(|p| p.get("monthlyPromptCredits")))
        .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));

    let plan = if email.is_some()
        || plan_name.is_some()
        || available_credits.is_some()
        || monthly_credits.is_some()
    {
        Some(AntigravityPlanInfo {
            email,
            plan_name,
            available_credits,
            monthly_credits,
        })
    } else {
        None
    };

    let configs = user_status
        .get("cascadeModelConfigData")
        .and_then(|c| c.get("clientModelConfigs"))
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let mut models = Vec::new();
    let mut seen_labels = HashSet::new();

    for item in configs {
        let Some(label) = item.get("label").and_then(|v| v.as_str()) else {
            continue;
        };
        let Some(qi) = item.get("quotaInfo") else {
            continue;
        };
        let remaining_frac = qi
            .get("remainingFraction")
            .and_then(|v| v.as_f64())
            .unwrap_or(1.0)
            .clamp(0.0, 1.0);
        let remaining_percent = (remaining_frac * 100.0).clamp(0.0, 100.0);
        let used_percent = (100.0 - remaining_percent).clamp(0.0, 100.0);
        let resets_at = qi
            .get("resetTime")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());

        if !seen_labels.insert(label.to_string()) {
            continue;
        }

        let effort = extract_effort(label);
        let (reset_text, reset_text_short) = format_reset_time(resets_at.as_deref());
        models.push(AntigravityModelQuota {
            label: label.to_string(),
            effort,
            used_percent,
            remaining_percent,
            resets_at,
            reset_text,
            reset_text_short,
        });
    }

    if models.is_empty() && plan.is_none() {
        return Err("Phản hồi từ Antigravity không có dữ liệu hạn mức.".to_string());
    }

    Ok((plan, models))
}

fn format_reset_time(iso: Option<&str>) -> (String, String) {
    let Some(s) = iso else {
        return (String::new(), String::new());
    };
    let Ok(dt) = DateTime::parse_from_rfc3339(s).map(|d| d.with_timezone(&Utc)) else {
        return (String::new(), String::new());
    };
    let secs = (dt - Utc::now()).num_seconds();
    if secs <= 0 {
        return ("Đã reset".to_string(), String::new());
    }
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    let full = if h >= 24 {
        format!("Reset sau {} ngày {} giờ", h / 24, h % 24)
    } else if h > 0 {
        format!("Reset sau {h} giờ {m} phút")
    } else {
        format!("Reset sau {m} phút")
    };
    let short = if h > 0 {
        format!(" · {h}h{m:02}")
    } else {
        format!(" · {m}m")
    };
    (full, short)
}

fn merge_plans(
    local: Option<AntigravityPlanInfo>,
    cloud: Option<AntigravityPlanInfo>,
) -> Option<AntigravityPlanInfo> {
    match (local, cloud) {
        (Some(l), Some(c)) => Some(AntigravityPlanInfo {
            email: l.email.or(c.email),
            plan_name: l.plan_name.or(c.plan_name),
            available_credits: l.available_credits.or(c.available_credits),
            monthly_credits: l.monthly_credits.or(c.monthly_credits),
        }),
        (Some(l), None) => Some(l),
        (None, Some(c)) => Some(c),
        (None, None) => None,
    }
}

fn fetch_google_userinfo_email(token: &str) -> Option<String> {
    let resp = ureq::get("https://www.googleapis.com/oauth2/v2/userinfo")
        .set("Authorization", &format!("Bearer {token}"))
        .set("Accept", "application/json")
        .timeout(Duration::from_secs(6))
        .call()
        .ok()?;
    let json = resp.into_json::<serde_json::Value>().ok()?;
    json.get("email")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| s.contains('@'))
        .map(str::to_string)
}

fn is_hook_installed() -> bool {
    let Ok(home) = std::env::var("USERPROFILE") else {
        return false;
    };
    let config_dir = PathBuf::from(home).join(".gemini").join("config");
    let script_path = config_dir.join("usage_follow_bridge.ps1");
    let hooks_path = config_dir.join("hooks.json");
    if !script_path.is_file() || !hooks_path.is_file() {
        return false;
    }
    fs::read_to_string(hooks_path)
        .map(|s| s.contains("usage_follow_bridge.ps1"))
        .unwrap_or(false)
}

fn gcloud_candidates() -> Vec<PathBuf> {
    let mut candidates: Vec<PathBuf> = vec![PathBuf::from("gcloud.cmd"), PathBuf::from("gcloud")];
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        candidates.push(
            PathBuf::from(local)
                .join("Google")
                .join("Cloud SDK")
                .join("google-cloud-sdk")
                .join("bin")
                .join("gcloud.cmd"),
        );
    }
    candidates
}

fn run_gcloud_default_project() -> Option<String> {
    for bin in gcloud_candidates() {
        let Ok(out) = Command::new(&bin)
            .args(["config", "get-value", "project"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        else {
            continue;
        };
        if out.status.success() {
            let proj = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !proj.is_empty() && proj != "(unset)" {
                return Some(proj);
            }
        }
    }
    None
}

fn run_gcloud_print_access_token() -> Result<String, String> {
    let mut found_binary = false;
    let mut last_err = String::new();
    for bin in gcloud_candidates() {
        match Command::new(&bin)
            .args(["auth", "print-access-token"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        {
            Ok(out) => {
                found_binary = true;
                let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
                if out.status.success() && !stdout.is_empty() {
                    return Ok(stdout);
                }
                let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
                if !stderr.is_empty() {
                    last_err = stderr;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => {
                found_binary = true;
                last_err = e.to_string();
            }
        }
    }

    if !found_binary {
        Err("Không tìm thấy Google Cloud CLI (gcloud). Hãy cài Google Cloud SDK hoặc dán OAuth Bearer Token thủ công.".to_string())
    } else if last_err.is_empty() {
        Err("Chưa đăng nhập gcloud CLI hoặc không lấy được token. Hãy chạy 'gcloud auth login' trước.".to_string())
    } else {
        Err(format!(
            "Không lấy được token từ gcloud CLI: {last_err}. Hãy chạy 'gcloud auth login' trước."
        ))
    }
}

fn collect_quota_entries(
    v: &serde_json::Value,
    ctx: &str,
    out: &mut Vec<(String, String, f64, Option<String>)>,
) {
    match v {
        serde_json::Value::Object(map) => {
            let mut here = ctx.to_string();
            for (key, val) in map {
                if let Some(s) = val.as_str() {
                    let t = s.trim();
                    if !t.is_empty()
                        && t.len() <= 80
                        && !key.eq_ignore_ascii_case("resetTime")
                        && !key.eq_ignore_ascii_case("reset_time")
                        && !key.eq_ignore_ascii_case("resetsAt")
                        && !key.eq_ignore_ascii_case("resets_at")
                        && !key.eq_ignore_ascii_case("resetAt")
                        && !key.eq_ignore_ascii_case("reset_at")
                        && !t.starts_with("http")
                    {
                        let low = t.to_lowercase();
                        here.push(' ');
                        here.push_str(&low);
                        if low == "18000s" {
                            here.push_str(" 5h");
                        } else if low == "604800s" {
                            here.push_str(" weekly");
                        }
                    }
                } else if let Some(n) = val.as_i64() {
                    let kl = key.to_lowercase();
                    if kl.contains("second") || kl.contains("duration") || kl.contains("window") || kl.contains("period") || kl.contains("interval") {
                        if (17_000..=19_000).contains(&n) {
                            here.push_str(" 5h");
                        } else if (600_000..=610_000).contains(&n) {
                            here.push_str(" weekly");
                        }
                    }
                }
            }
            let remaining = map
                .get("remainingFraction")
                .or_else(|| map.get("remaining_fraction"))
                .and_then(|x| x.as_f64())
                .or_else(|| {
                    map.get("usedFraction")
                        .or_else(|| map.get("used_fraction"))
                        .and_then(|x| x.as_f64())
                        .map(|u| 1.0 - u)
                })
                .or_else(|| {
                    map.get("remainingPercent")
                        .or_else(|| map.get("remaining_percent"))
                        .or_else(|| map.get("remainingPercentage"))
                        .or_else(|| map.get("remaining_percentage"))
                        .and_then(|x| x.as_f64())
                        .map(|p| if p > 1.0 { p / 100.0 } else { p })
                })
                .or_else(|| {
                    map.get("usedPercent")
                        .or_else(|| map.get("used_percent"))
                        .or_else(|| map.get("usedPercentage"))
                        .or_else(|| map.get("used_percentage"))
                        .and_then(|x| x.as_f64())
                        .map(|p| 1.0 - (if p > 1.0 { p / 100.0 } else { p }))
                });
            if let Some(rem) = remaining {
                let reset = map
                    .get("resetTime")
                    .or_else(|| map.get("reset_time"))
                    .or_else(|| map.get("resetsAt"))
                    .or_else(|| map.get("resets_at"))
                    .or_else(|| map.get("resetAt"))
                    .or_else(|| map.get("reset_at"))
                    .and_then(|x| x.as_str())
                    .map(str::to_string);
                out.push((here.clone(), String::new(), rem.clamp(0.0, 1.0), reset));
            }
            for (k, child) in map {
                let mut next = here.clone();
                next.push(' ');
                next.push_str(&k.to_lowercase());
                collect_quota_entries(child, &next, out);
            }
        }
        serde_json::Value::Array(arr) => {
            for child in arr {
                collect_quota_entries(child, ctx, out);
            }
        }
        _ => {}
    }
}

pub fn parse_quota_groups(json: &serde_json::Value) -> Vec<AgyQuotaGroup> {
    let mut raw = Vec::new();
    collect_quota_entries(json, "", &mut raw);

    let mut groups: Vec<AgyQuotaGroup> = Vec::new();
    for (ctx, _, remaining, reset) in raw {
        let is_third = ctx.contains("claude") || ctx.contains("gpt") || ctx.contains("3p") || ctx.contains("third");
        let group_name = if is_third {
            "Claude and GPT models"
        } else if ctx.contains("gemini") {
            "Gemini Models"
        } else {
            continue;
        };
        let window_label = if ctx.contains("weekly")
            || ctx.contains("week")
            || ctx.contains("7d")
            || ctx.contains("7_day")
            || ctx.contains("7 day")
            || ctx.contains("7-day")
        {
            "Weekly limit"
        } else if ctx.contains("5h")
            || ctx.contains("5hr")
            || ctx.contains("5-hr")
            || ctx.contains("5_hour")
            || ctx.contains("five")
            || ctx.contains("5 hour")
            || ctx.contains("hour")
            || ctx.contains("short")
            || ctx.contains("session")
            || ctx.contains("rolling")
        {
            "5h limit"
        } else if let Some(secs) = reset.as_deref().and_then(seconds_until_reset) {
            if secs > 0 && secs <= 8 * 3600 {
                "5h limit"
            } else if secs >= 24 * 3600 {
                "Weekly limit"
            } else {
                continue;
            }
        } else {
            continue;
        };

        let idx = match groups.iter().position(|g| g.name == group_name) {
            Some(i) => i,
            None => {
                groups.push(AgyQuotaGroup { name: group_name.to_string(), windows: Vec::new() });
                groups.len() - 1
            }
        };
        if groups[idx].windows.iter().any(|w| w.label == window_label) {
            continue;
        }
        let remaining_percent = (remaining * 100.0).clamp(0.0, 100.0);
        let (reset_text, _) = format_reset_time(reset.as_deref());
        groups[idx].windows.push(AgyQuotaWindow {
            label: window_label.to_string(),
            used_percent: 100.0 - remaining_percent,
            remaining_percent,
            reset_text,
            resets_at: reset,
        });
    }

    groups.sort_by_key(|g| if g.name.starts_with("Gemini") { 0 } else { 1 });
    for g in &mut groups {
        g.windows.sort_by_key(|w| if w.label.starts_with("5h") { 0 } else { 1 });
    }
    groups
}

fn seconds_until_reset(iso: &str) -> Option<i64> {
    let dt = chrono::DateTime::parse_from_rfc3339(iso).ok()?;
    Some((dt.with_timezone(&chrono::Utc) - chrono::Utc::now()).num_seconds())
}

fn merge_quota_groups_with_models(
    groups: &mut Vec<AgyQuotaGroup>,
    models: &[AntigravityModelQuota],
) {
    for (group_name, is_gemini) in [
        ("Gemini Models", true),
        ("Claude and GPT models", false),
    ] {
        let mut best_model: Option<&AntigravityModelQuota> = None;
        for m in models {
            let low = m.label.to_lowercase();
            let belongs = if is_gemini {
                low.contains("gemini") || low.contains("gemma")
            } else {
                low.contains("claude")
                    || low.contains("gpt")
                    || low.contains("opus")
                    || low.contains("sonnet")
                    || low.contains("haiku")
                    || low.contains("o1")
                    || low.contains("o3")
                    || low.contains("o4")
            };
            if belongs && best_model.map_or(true, |cur| m.used_percent > cur.used_percent) {
                best_model = Some(m);
            }
        }
        let Some(bm) = best_model else { continue };

        let idx = match groups.iter().position(|g| g.name == group_name) {
            Some(i) => i,
            None => {
                groups.push(AgyQuotaGroup {
                    name: group_name.to_string(),
                    windows: Vec::new(),
                });
                groups.len() - 1
            }
        };
        if !groups[idx].windows.iter().any(|w| w.label == "5h limit") {
            groups[idx].windows.push(AgyQuotaWindow {
                label: "5h limit".to_string(),
                used_percent: bm.used_percent,
                remaining_percent: bm.remaining_percent,
                reset_text: bm.reset_text.clone(),
                resets_at: bm.resets_at.clone(),
            });
        }
    }

    groups.sort_by_key(|g| if g.name.starts_with("Gemini") { 0 } else { 1 });
    for g in groups {
        g.windows.sort_by_key(|w| if w.label.starts_with("5h") { 0 } else { 1 });
    }
}

fn query_quota_groups(token: &str, project_id: Option<&str>) -> Result<Vec<AgyQuotaGroup>, String> {
    const BASES: [&str; 3] = [
        "https://cloudcode-pa.googleapis.com",
        "https://daily-cloudcode-pa.googleapis.com",
        "https://daily-cloudcode-pa.sandbox.googleapis.com",
    ];
    const AGENTS: [&str; 2] = ["antigravity/hub/2.38.0", "antigravity"];

    let mut bodies = vec![serde_json::json!({})];
    if let Some(pid) = project_id.filter(|s| !s.trim().is_empty()) {
        bodies.push(serde_json::json!({ "project": pid.trim() }));
    }

    let mut quota_project: Option<String> = None;
    let mut last_err = String::new();
    let mut last_raw = String::new();
    for base in BASES {
        for agent in AGENTS {
            for body in &bodies {
                let url = format!("{base}/v1internal:retrieveUserQuotaSummary");
                let req = ureq::post(&url)
                    .set("Authorization", &format!("Bearer {token}"))
                    .set("Content-Type", "application/json")
                    .set("User-Agent", agent)
                    .timeout(Duration::from_secs(15));
                let req = if let Some(p) = quota_project.as_deref() {
                    req.set("X-Goog-User-Project", p)
                } else {
                    req
                };
                match req.send_json(body.clone()) {
                    Ok(r) => {
                        let json = r
                            .into_json::<serde_json::Value>()
                            .map_err(|e| format!("Lỗi đọc JSON hạn mức: {e}"))?;
                        let _ = std::fs::write(
                            storage::app_data_dir().join("agy_quota_debug.json"),
                            serde_json::to_string_pretty(&json).unwrap_or_default(),
                        );
                        let groups = parse_quota_groups(&json);
                        if !groups.is_empty() {
                            return Ok(groups);
                        }
                        last_raw = json.to_string().chars().take(300).collect();
                    }
                    Err(ureq::Error::Status(code, resp)) => {
                        let resp_body = resp.into_string().unwrap_or_default();
                        if quota_project.is_none() && is_quota_project_error(code, &resp_body) {
                            quota_project = run_gcloud_default_project();
                        }
                        last_err = format_cloud_http_error(code, &resp_body);
                    }
                    Err(e) => last_err = format!("Lỗi kết nối API hạn mức: {e}"),
                }
            }
        }
    }
    if !last_raw.is_empty() {
        Err(format!("API hạn mức trả dữ liệu lạ, chưa nhận diện được: {last_raw}"))
    } else if last_err.is_empty() {
        Ok(Vec::new())
    } else {
        Err(last_err)
    }
}

fn extract_google_error_detail(raw: &str) -> String {
    if let Ok(json) = serde_json::from_str::<serde_json::Value>(raw) {
        if let Some(msg) = json
            .get("error")
            .and_then(|e| e.get("message"))
            .and_then(|v| v.as_str())
        {
            let compact: String = msg.split_whitespace().collect::<Vec<_>>().join(" ");
            if !compact.is_empty() {
                return compact.chars().take(220).collect();
            }
        }
    }
    raw.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(220)
        .collect()
}

fn is_quota_project_error(code: u16, raw_body: &str) -> bool {
    code == 403
        && (raw_body.contains("quota project")
            || raw_body.contains("SERVICE_DISABLED")
            || raw_body.contains("32555940559"))
}

fn format_cloud_http_error(code: u16, raw_body: &str) -> String {
    if is_quota_project_error(code, raw_body) {
        return "Token từ 'gcloud' không gọi được cloudcode-pa.googleapis.com (Google chặn ADC mặc định; cần OAuth token Antigravity/Cloud Code hoặc GCP project đã bật Cloud Code API). Hook Antigravity 2.0 vẫn ghi nhận lượt dùng bình thường.".to_string();
    }
    let detail = extract_google_error_detail(raw_body);
    if code == 401 || code == 403 {
        if detail.is_empty() {
            format!(
                "OAuth token Antigravity Cloud hết hạn hoặc bị từ chối (HTTP {code}). Hãy import lại từ gcloud hoặc nhập token mới."
            )
        } else {
            format!("Antigravity Cloud API bị từ chối (HTTP {code}): {detail}")
        }
    } else if detail.is_empty() {
        format!("Antigravity Cloud API HTTP lỗi {code}")
    } else {
        format!("Antigravity Cloud API HTTP lỗi {code}: {detail}")
    }
}

fn cloud_post_json_raw(
    url: &str,
    token: &str,
    body: &serde_json::Value,
    quota_project: Option<&str>,
) -> Result<serde_json::Value, Result<(u16, String), String>> {
    let mut req = ureq::post(url)
        .set("Authorization", &format!("Bearer {token}"))
        .set("Content-Type", "application/json")
        .set("User-Agent", "antigravity");
    if let Some(proj) = quota_project {
        req = req.set("X-Goog-User-Project", proj);
    }
    let resp = req.timeout(Duration::from_secs(15)).send_json(body.clone());

    match resp {
        Ok(r) => r
            .into_json::<serde_json::Value>()
            .map_err(|e| Err(format!("Lỗi đọc JSON Cloud Mode: {e}"))),
        Err(ureq::Error::Status(code, resp)) => {
            let body_str = resp.into_string().unwrap_or_default();
            Err(Ok((code, body_str)))
        }
        Err(e) => Err(Err(format!("Lỗi kết nối Antigravity Cloud API: {e}"))),
    }
}

fn cloud_post_json(
    url: &str,
    token: &str,
    body: serde_json::Value,
    quota_project: &mut Option<String>,
) -> Result<serde_json::Value, String> {
    match cloud_post_json_raw(url, token, &body, quota_project.as_deref()) {
        Ok(v) => Ok(v),
        Err(Err(conn_err)) => Err(conn_err),
        Err(Ok((code, raw_body))) => {
            if quota_project.is_none() && is_quota_project_error(code, &raw_body) {
                if let Some(proj) = run_gcloud_default_project() {
                    match cloud_post_json_raw(url, token, &body, Some(&proj)) {
                        Ok(v) => {
                            *quota_project = Some(proj);
                            return Ok(v);
                        }
                        Err(Err(conn_err)) => return Err(conn_err),
                        Err(Ok((retry_code, retry_body))) => {
                            return Err(format_cloud_http_error(retry_code, &retry_body));
                        }
                    }
                }
            }
            Err(format_cloud_http_error(code, &raw_body))
        }
    }
}

fn query_cloud_account(
    token: &str,
    cached_email: Option<String>,
) -> Result<(Option<String>, Option<AntigravityPlanInfo>, Vec<AntigravityModelQuota>, Option<String>), String> {
    const CLOUD_BASE_URLS: [&str; 2] = [
        "https://cloudcode-pa.googleapis.com",
        "https://daily-cloudcode-pa.sandbox.googleapis.com",
    ];

    let load_body = serde_json::json!({
        "metadata": {
            "ideType": "ANTIGRAVITY",
            "platform": "PLATFORM_UNSPECIFIED",
            "pluginType": "GEMINI"
        }
    });

    let mut quota_project: Option<String> = None;
    let mut active_base: Option<&str> = None;
    let mut load_json_opt: Option<serde_json::Value> = None;
    let mut last_err = String::new();

    for base in CLOUD_BASE_URLS {
        let url = format!("{base}/v1internal:loadCodeAssist");
        match cloud_post_json(&url, token, load_body.clone(), &mut quota_project) {
            Ok(json) => {
                active_base = Some(base);
                load_json_opt = Some(json);
                break;
            }
            Err(e) => {
                last_err = e;
            }
        }
    }

    let load_json = load_json_opt.ok_or(last_err)?;
    let base_url = active_base.unwrap_or(CLOUD_BASE_URLS[0]);

    let project_id = load_json
        .get("cloudaicompanionProject")
        .and_then(|v| {
            v.as_str()
                .map(str::to_string)
                .or_else(|| v.get("id").and_then(|x| x.as_str()).map(str::to_string))
        });

    let plan_name = load_json
        .get("paidTier")
        .or_else(|| load_json.get("currentTier"))
        .and_then(|t| t.get("name").or_else(|| t.get("id")))
        .and_then(|v| v.as_str())
        .map(str::to_string);

    let email = load_json
        .get("email")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| s.contains('@'))
        .map(str::to_string)
        .or(cached_email)
        .or_else(|| fetch_google_userinfo_email(token));

    let fetch_body = if let Some(ref proj) = project_id {
        serde_json::json!({ "project": proj })
    } else {
        serde_json::json!({})
    };
    let fetch_url = format!("{base_url}/v1internal:fetchAvailableModels");
    let models_json = cloud_post_json(&fetch_url, token, fetch_body, &mut quota_project)?;

    let models = parse_cloud_models(&models_json);
    let plan = if email.is_some() || plan_name.is_some() {
        Some(AntigravityPlanInfo {
            email: email.clone(),
            plan_name,
            available_credits: None,
            monthly_credits: None,
        })
    } else {
        None
    };

    Ok((email, plan, models, project_id))
}

fn is_hidden_or_internal_model(model_id: &str, item: &serde_json::Value, has_recommended: bool) -> bool {
    if item.get("isInternal").and_then(|v| v.as_bool()) == Some(true)
        || item.get("isHidden").and_then(|v| v.as_bool()) == Some(true)
        || item.get("deprecated").and_then(|v| v.as_bool()) == Some(true)
    {
        return true;
    }
    if has_recommended && item.get("recommended").and_then(|v| v.as_bool()) == Some(false) {
        return true;
    }
    let lower = model_id.trim().to_ascii_lowercase();
    if lower.starts_with("tab_")
        || lower.starts_with("autocomplete")
        || lower.starts_with("inline_")
        || lower.starts_with("embed")
        || lower.starts_with("imagen")
        || lower.starts_with("veo")
        || lower.starts_with("whisper")
        || lower.starts_with("tts")
    {
        return true;
    }
    let has_display = item
        .get("displayName")
        .or_else(|| item.get("label"))
        .and_then(|v| v.as_str())
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);
    if !has_display && (lower.starts_with("chat_") || lower.contains("internal")) {
        return true;
    }
    false
}

fn parse_cloud_models(json: &serde_json::Value) -> Vec<AntigravityModelQuota> {
    let mut models = Vec::new();
    let mut seen = HashSet::new();

    if let Some(obj) = json.get("models").and_then(|v| v.as_object()) {
        let has_recommended = obj
            .values()
            .any(|v| v.get("recommended").and_then(|r| r.as_bool()) == Some(true));
        for (model_id, item) in obj {
            if is_hidden_or_internal_model(model_id, item, has_recommended) {
                continue;
            }
            let label = item
                .get("displayName")
                .or_else(|| item.get("label"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| model_id.clone());

            let Some(qi) = item.get("quotaInfo") else {
                continue;
            };
            if let Some(m) = build_cloud_model_quota(&label, qi, &mut seen) {
                models.push(m);
            }
        }
    } else if let Some(arr) = json.get("models").and_then(|v| v.as_array()) {
        let has_recommended = arr
            .iter()
            .any(|v| v.get("recommended").and_then(|r| r.as_bool()) == Some(true));
        for item in arr {
            let model_id = item
                .get("model")
                .or_else(|| item.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if is_hidden_or_internal_model(model_id, item, has_recommended) {
                continue;
            }
            let label = item
                .get("displayName")
                .or_else(|| item.get("label"))
                .or_else(|| item.get("model"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let Some(label) = label else {
                continue;
            };
            let qi = item.get("quotaInfo").unwrap_or(item);
            if let Some(m) = build_cloud_model_quota(&label, qi, &mut seen) {
                models.push(m);
            }
        }
    }

    models.sort_by(|a, b| a.label.cmp(&b.label));
    models
}

fn build_cloud_model_quota(
    label: &str,
    qi: &serde_json::Value,
    seen: &mut HashSet<String>,
) -> Option<AntigravityModelQuota> {
    let remaining_frac = qi
        .get("remainingFraction")
        .and_then(|v| v.as_f64())?
        .clamp(0.0, 1.0);
    let norm_key = label.trim().to_ascii_lowercase();
    if !seen.insert(norm_key) {
        return None;
    }
    let remaining_percent = (remaining_frac * 100.0).clamp(0.0, 100.0);
    let used_percent = (100.0 - remaining_percent).clamp(0.0, 100.0);
    let resets_at = qi
        .get("resetTime")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let effort = extract_effort(label);
    let (reset_text, reset_text_short) = format_reset_time(resets_at.as_deref());

    Some(AntigravityModelQuota {
        label: label.to_string(),
        effort,
        used_percent,
        remaining_percent,
        resets_at,
        reset_text,
        reset_text_short,
    })
}

#[cfg(test)]
mod workspace_tests {
    use super::workspace_folder;

    #[test]
    fn folder_name_from_uri() {
        assert_eq!(workspace_folder(r#"["file:///c%3A/Work/My%20App"]"#).as_deref(), Some("My App"));
        assert_eq!(workspace_folder(r#"["file:///d:/D%E1%BB%B1%20%C3%A1n/"]"#).as_deref(), Some("Dự án"));
        assert_eq!(workspace_folder("[]"), None);
    }
}
