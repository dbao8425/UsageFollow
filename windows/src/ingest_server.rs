//! Local HTTP Ingest Server (127.0.0.1:47821) for Usage Follow v2.8.4.
//! Receives automatic events from the Companion Browser Extension (Gemini Web / Claude Web / ChatGPT Web),
//! runtime endpoint bridges from Antigravity 2.0 hooks, and toast ack callbacks (`/api/ack`).

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use serde::Deserialize;

use crate::aistudio_service::AiStudioService;
use crate::antigravity_service::AntigravityService;
use crate::chatgpt_service::ChatGptService;
use crate::db::UsageDatabase;
use crate::diag_log;
use crate::gemini_service::GeminiService;
use crate::notify::NotificationService;
use crate::usage_service::UsageService;

pub const INGEST_ADDR: &str = "127.0.0.1:47821";
static IS_LISTENING: AtomicBool = AtomicBool::new(false);
static SERVER_STARTED: AtomicBool = AtomicBool::new(false);

pub fn is_listening() -> bool {
    IS_LISTENING.load(Ordering::Relaxed)
}

#[derive(Debug, Deserialize)]
struct IngestPayload {
    provider: Option<String>,
    org_id: Option<String>,
    account_email: Option<String>,
    account_label: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    scope: Option<String>,
    conversation_id: Option<String>,
    conversation_title: Option<String>,
    prompt_content: Option<String>,
    surface: Option<String>,
    limit_hit: Option<bool>,
    limit_message: Option<String>,
    five_hour_percent: Option<f64>,
    five_hour_reset_at: Option<String>,
    five_hour_reset_text: Option<String>,
    seven_day_percent: Option<f64>,
    seven_day_reset_at: Option<String>,
    seven_day_reset_text: Option<String>,
    prompt_count_5h: Option<usize>,
    prompt_count_7d: Option<usize>,
    antigravity_ls_address: Option<String>,
    antigravity_csrf_token: Option<String>,
    project_name: Option<String>,
    plan_name: Option<String>,
    /// True when the page shows every limit the plan has, so a missing one does not exist.
    limits_complete: Option<bool>,
    limit_window_seconds: Option<i64>,
}

/// Later news about a conversation: its real title or its project.
#[derive(Debug, Deserialize)]
struct ConversationPayload {
    conversation_id: String,
    conversation_title: Option<String>,
    project_name: Option<String>,
}

#[derive(Debug, Deserialize)]
struct AckPayload {
    quota_id: String,
    epoch: String,
    threshold: f64,
}

pub fn start(
    db: Arc<Mutex<UsageDatabase>>,
    claude_svc: UsageService,
    gemini_svc: GeminiService,
    agy_svc: AntigravityService,
    chatgpt_svc: ChatGptService,
    aistudio_svc: AiStudioService,
    notify_svc: NotificationService,
) {
    if SERVER_STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    thread::spawn(move || loop {
        match TcpListener::bind(INGEST_ADDR) {
            Ok(listener) => {
                IS_LISTENING.store(true, Ordering::Relaxed);
                diag_log::log(&format!("ingest server listening on {INGEST_ADDR}"));
                let mut consecutive_errs: u32 = 0;
                loop {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            consecutive_errs = 0;
                            let c = claude_svc.clone();
                            let g = gemini_svc.clone();
                            let a = agy_svc.clone();
                            let cg = chatgpt_svc.clone();
                            let ais = aistudio_svc.clone();
                            let n = notify_svc.clone();
                            let d = Arc::clone(&db);
                            thread::spawn(move || handle_client(stream, d, c, g, a, cg, ais, n));
                        }
                        Err(e) => {
                            consecutive_errs += 1;
                            if consecutive_errs >= 10 {
                                diag_log::log(&format!(
                                    "ingest accept error ({e}), rebinding listener"
                                ));
                                break;
                            }
                            thread::sleep(Duration::from_millis(200));
                        }
                    }
                }
                IS_LISTENING.store(false, Ordering::Relaxed);
            }
            Err(e) => {
                IS_LISTENING.store(false, Ordering::Relaxed);
                diag_log::log(&format!("ingest bind failed ({e}), retrying in 3s"));
            }
        }
        thread::sleep(Duration::from_secs(3));
    });
}

fn handle_client(
    mut stream: TcpStream,
    db: Arc<Mutex<UsageDatabase>>,
    claude_svc: UsageService,
    gemini_svc: GeminiService,
    agy_svc: AntigravityService,
    chatgpt_svc: ChatGptService,
    aistudio_svc: AiStudioService,
    notify_svc: NotificationService,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let Ok(cloned) = stream.try_clone() else {
        return;
    };
    let mut reader = BufReader::new(cloned);

    let mut request_line = String::new();
    if reader.read_line(&mut request_line).is_err() || request_line.is_empty() {
        return;
    }
    let parts: Vec<&str> = request_line.split_whitespace().collect();
    if parts.len() < 2 {
        return;
    }
    let method = parts[0];
    let path = parts[1].split('?').next().unwrap_or(parts[1]);

    let mut content_length: usize = 0;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).is_err() || line.trim().is_empty() {
            break;
        }
        let lower = line.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("content-length:") {
            content_length = rest.trim().parse::<usize>().unwrap_or(0).min(1024 * 1024);
        }
    }

    if method == "OPTIONS" {
        write_response(&mut stream, "204 No Content", "application/json", "");
        return;
    }

    if method == "GET" && path == "/api/health" {
        write_response(
            &mut stream,
            "200 OK",
            "application/json",
            r#"{"status":"ok","app":"UsageFollow","version":"2.8.4","extension_version":"2.8.4"}"#,
        );
        return;
    }

    if method == "POST" && path == "/api/ack" {
        let mut body_buf = vec![0u8; content_length];
        if content_length > 0 && reader.read_exact(&mut body_buf).is_err() {
            write_response(
                &mut stream,
                "400 Bad Request",
                "application/json",
                r#"{"error":"Incomplete body"}"#,
            );
            return;
        }
        let Ok(payload) = serde_json::from_slice::<AckPayload>(&body_buf) else {
            write_response(
                &mut stream,
                "400 Bad Request",
                "application/json",
                r#"{"error":"Invalid JSON"}"#,
            );
            return;
        };
        notify_svc.acknowledge(&payload.quota_id, &payload.epoch, payload.threshold);
        write_response(&mut stream, "200 OK", "application/json", r#"{"ok":true}"#);
        return;
    }

    if method == "POST" && path == "/api/conversation" {
        let mut body_buf = vec![0u8; content_length];
        let read = content_length == 0 || reader.read_exact(&mut body_buf).is_ok();
        match serde_json::from_slice::<ConversationPayload>(&body_buf) {
            Ok(p) if read => {
                if let Ok(d) = db.lock() {
                    if let Some(title) = &p.conversation_title {
                        d.sync_conversation_title(&p.conversation_id, title);
                    }
                    if let Some(project) = &p.project_name {
                        d.sync_conversation_project(&p.conversation_id, project);
                    }
                }
                write_response(&mut stream, "200 OK", "application/json", r#"{"ok":true}"#);
            }
            _ => write_response(
                &mut stream,
                "400 Bad Request",
                "application/json",
                r#"{"error":"Invalid JSON"}"#,
            ),
        }
        return;
    }

    if method == "POST" && path == "/api/ingest" {
        let mut body_buf = vec![0u8; content_length];
        if content_length > 0 && reader.read_exact(&mut body_buf).is_err() {
            write_response(
                &mut stream,
                "400 Bad Request",
                "application/json",
                r#"{"error":"Incomplete body"}"#,
            );
            return;
        }

        let Ok(payload) = serde_json::from_slice::<IngestPayload>(&body_buf) else {
            write_response(
                &mut stream,
                "400 Bad Request",
                "application/json",
                r#"{"error":"Invalid JSON"}"#,
            );
            return;
        };

        if let (Some(addr), Some(tok)) = (
            payload.antigravity_ls_address.as_deref(),
            payload.antigravity_csrf_token.as_deref(),
        ) {
            if !addr.trim().is_empty() && !tok.trim().is_empty() {
                agy_svc.set_runtime_endpoint(addr, tok);
                agy_svc.refresh();
            }
        }

        let provider = payload.provider.as_deref().unwrap_or("Gemini");
        if let (Some(cid), Some(project)) = (&payload.conversation_id, &payload.project_name) {
            if let Ok(d) = db.lock() {
                d.sync_conversation_project(cid, project);
            }
        }
        let complete = payload.limits_complete.unwrap_or(false);
        let missing_5h = complete && payload.five_hour_percent.is_none();
        let missing_7d = complete && payload.seven_day_percent.is_none();
        if provider.eq_ignore_ascii_case("Claude") {
            claude_svc.ingest_web_usage(
                payload.org_id.as_deref(),
                payload.account_email.as_deref(),
                payload.account_label.as_deref(),
                payload.five_hour_percent,
                payload.five_hour_reset_at.as_deref(),
                payload.seven_day_percent,
                payload.seven_day_reset_at.as_deref(),
                payload.model.as_deref(),
                payload.effort.as_deref(),
                payload.conversation_id.as_deref(),
                payload.conversation_title.as_deref(),
                payload.prompt_content.as_deref(),
                payload.surface.as_deref(),
            );
            claude_svc.apply_web_plan(
                payload.org_id.as_deref(),
                payload.plan_name.as_deref(),
                missing_5h,
                missing_7d,
            );
        } else if provider.eq_ignore_ascii_case("Antigravity") {
            agy_svc.ingest_hook_event(
                payload.model.as_deref(),
                payload.effort.as_deref(),
                payload.scope.as_deref(),
                payload.conversation_id.as_deref(),
                payload.conversation_title.as_deref(),
                payload.prompt_content.as_deref(),
                payload.surface.as_deref(),
            );
        } else if provider.eq_ignore_ascii_case("AI Studio") {
            aistudio_svc.ingest_web_event(
                payload.account_email.as_deref(),
                payload.model.as_deref(),
                payload.effort.as_deref(),
                payload.scope.as_deref(),
                payload.conversation_id.as_deref(),
                payload.conversation_title.as_deref(),
                payload.prompt_content.as_deref(),
                payload.surface.as_deref(),
                payload.five_hour_percent,
                payload.prompt_count_5h.map(|v| v as i64),
                payload.prompt_count_7d.map(|v| v as i64),
            );
        } else if matches!(
            provider.to_ascii_lowercase().as_str(),
            "perplexity" | "grok" | "poe" | "deepseek" | "qwen"
        ) {
            let canon = match provider.to_ascii_lowercase().as_str() {
                "perplexity" => "Perplexity",
                "grok" => "Grok",
                "poe" => "Poe",
                "deepseek" => "DeepSeek",
                _ => "Qwen",
            };
            let limit_hit = payload.limit_hit.unwrap_or(false);
            let has_prompt = payload.prompt_content.as_deref().is_some_and(|p| !p.trim().is_empty());
            crate::web_ai::update(
                canon,
                payload.five_hour_percent,
                payload.limit_window_seconds,
                payload.limit_message.as_deref(),
                limit_hit,
                has_prompt,
            );
            // A status message alone is not a turn.
            let is_turn = has_prompt || limit_hit;
            if let Ok(d) = db.lock() {
                if let (Some(cid), Some(t)) = (
                    payload.conversation_id.as_deref(),
                    payload.conversation_title.as_deref(),
                ) {
                    if !cid.trim().is_empty()
                        && !t.trim().is_empty()
                        && Some(t) != payload.prompt_content.as_deref()
                    {
                        d.sync_conversation_title(cid, t);
                    }
                }
                // The history keeps real percentages only; without one the event is just a turn.
                let known = if limit_hit { 100.0 } else { payload.five_hour_percent.unwrap_or(0.0) };
                if is_turn {
                d.record_event_allow_zero(crate::db::NewUsageEvent {
                    provider: canon.to_string(),
                    account_id: format!("{}:web", canon.to_ascii_lowercase()),
                    account_label: format!("{canon} Web"),
                    model: payload
                        .model
                        .as_deref()
                        .unwrap_or(canon)
                        .to_string(),
                    effort: payload.effort.as_deref().unwrap_or("Standard").to_string(),
                    scope: payload
                        .scope
                        .as_deref()
                        .unwrap_or(&format!("{canon} Web"))
                        .to_string(),
                    conversation_id: payload.conversation_id.clone(),
                    conversation_title: payload.conversation_title.clone(),
                    prompt_content: payload.prompt_content.clone().or(payload.limit_message.clone()),
                    surface: payload
                        .surface
                        .as_deref()
                        .unwrap_or(&format!("Web ({canon})"))
                        .to_string(),
                    old_percent: known,
                    new_percent: known,
                    resets_at: None,
                });
                }
            }
        } else if provider.eq_ignore_ascii_case("ChatGPT") {
            chatgpt_svc.ingest_web_prompt(
                payload.model.as_deref(),
                payload.conversation_id.as_deref(),
                payload.conversation_title.as_deref(),
                payload.prompt_content.as_deref(),
                payload.surface.as_deref(),
            );
        } else if provider.eq_ignore_ascii_case("Gemini") {
            gemini_svc.ingest_web_event(
                payload.account_email.as_deref(),
                payload.account_label.as_deref(),
                payload.model.as_deref().unwrap_or("Gemini Web"),
                payload.effort.as_deref().unwrap_or("Auto"),
                payload.scope.as_deref().unwrap_or("Google One / Web"),
                payload.conversation_id.as_deref(),
                payload.conversation_title.as_deref(),
                payload.prompt_content.as_deref(),
                payload.surface.as_deref().unwrap_or("Web (Gemini)"),
                payload.limit_hit.unwrap_or(false),
                payload.limit_message.as_deref(),
                payload.five_hour_percent,
                payload.five_hour_reset_at.as_deref(),
                payload.five_hour_reset_text.as_deref(),
                payload.seven_day_percent,
                payload.seven_day_reset_at.as_deref(),
                payload.seven_day_reset_text.as_deref(),
                payload.prompt_count_5h,
                payload.prompt_count_7d,
            );
            gemini_svc.apply_web_plan(
                payload.account_email.as_deref(),
                payload.plan_name.as_deref(),
                missing_5h,
                missing_7d,
            );
        }

        write_response(&mut stream, "200 OK", "application/json", r#"{"ok":true}"#);
        return;
    }

    write_response(
        &mut stream,
        "404 Not Found",
        "application/json",
        r#"{"error":"Not found"}"#,
    );
}

fn write_response(stream: &mut TcpStream, status: &str, content_type: &str, body: &str) {
    let resp = format!(
        "HTTP/1.1 {status}\r\n\
         Content-Type: {content_type}; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Access-Control-Allow-Origin: *\r\n\
         Access-Control-Allow-Methods: POST, GET, OPTIONS\r\n\
         Access-Control-Allow-Headers: Content-Type\r\n\
         Connection: close\r\n\r\n\
         {body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}
