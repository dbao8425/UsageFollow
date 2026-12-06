//! Local HTTP Ingest Server (127.0.0.1:47821) for Usage Follow v2.7.5-beta-1.
//! Receives automatic events from the Companion Browser Extension (Gemini Web / Google One)
//! and runtime endpoint bridges from Antigravity 2.0 hooks.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use serde::Deserialize;

use crate::antigravity_service::AntigravityService;
use crate::db::UsageDatabase;
use crate::gemini_service::GeminiService;
use crate::usage_service::UsageService;

pub const INGEST_ADDR: &str = "127.0.0.1:47821";
static IS_LISTENING: AtomicBool = AtomicBool::new(false);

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
}

pub fn start(
    _db: Arc<Mutex<UsageDatabase>>,
    claude_svc: UsageService,
    gemini_svc: GeminiService,
    agy_svc: AntigravityService,
) {
    thread::spawn(move || {
        let Ok(listener) = TcpListener::bind(INGEST_ADDR) else {
            IS_LISTENING.store(false, Ordering::Relaxed);
            return;
        };
        IS_LISTENING.store(true, Ordering::Relaxed);

        for stream in listener.incoming().flatten() {
            let c = claude_svc.clone();
            let g = gemini_svc.clone();
            let a = agy_svc.clone();
            thread::spawn(move || handle_client(stream, c, g, a));
        }
    });
}

fn handle_client(
    mut stream: TcpStream,
    claude_svc: UsageService,
    gemini_svc: GeminiService,
    agy_svc: AntigravityService,
) {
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
            r#"{"status":"ok","app":"UsageFollow","version":"2.7.5-beta-1","extension_version":"2.7.5"}"#,
        );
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
