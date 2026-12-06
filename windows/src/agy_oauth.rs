//! Google OAuth (loopback) login for Antigravity Cloud Mode.
//! The user signs in with their own Google account in the browser and grants consent;
//! tokens are stored encrypted (DPAPI) via `storage`.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::os::windows::process::CommandExt;
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const CLIENT_ID: &str = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com";
const CLIENT_SECRET: &str = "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";
const AUTH_URL: &str = "https://accounts.google.com/o/oauth2/v2/auth";
const TOKEN_URL: &str = "https://oauth2.googleapis.com/token";
const SCOPES: &str =
    "https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email";
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

pub struct OAuthTokens {
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub expires_at: u64,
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
        if k == key {
            Some(pct_decode(v))
        } else {
            None
        }
    })
}

fn open_browser(url: &str) {
    let _ = Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", url])
        .creation_flags(CREATE_NO_WINDOW)
        .spawn();
}

fn parse_token_response(json: serde_json::Value) -> Result<OAuthTokens, String> {
    let access = json
        .get("access_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Google không trả về access_token.".to_string())?
        .to_string();
    let refresh = json
        .get("refresh_token")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let expires_in = json.get("expires_in").and_then(|v| v.as_u64()).unwrap_or(3600);
    Ok(OAuthTokens {
        access_token: access,
        refresh_token: refresh,
        expires_at: now_secs() + expires_in,
    })
}

fn post_token_form(form: &[(&str, &str)]) -> Result<OAuthTokens, String> {
    match ureq::post(TOKEN_URL)
        .timeout(Duration::from_secs(15))
        .send_form(form)
    {
        Ok(r) => {
            let json = r
                .into_json::<serde_json::Value>()
                .map_err(|e| format!("Lỗi đọc phản hồi token: {e}"))?;
            parse_token_response(json)
        }
        Err(ureq::Error::Status(code, r)) => {
            let body = r.into_string().unwrap_or_default();
            let short: String = body.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(200).collect();
            Err(format!("Google từ chối token (HTTP {code}): {short}"))
        }
        Err(e) => Err(format!("Lỗi kết nối Google OAuth: {e}")),
    }
}

pub fn refresh_access_token(refresh_token: &str) -> Result<OAuthTokens, String> {
    post_token_form(&[
        ("refresh_token", refresh_token),
        ("client_id", CLIENT_ID),
        ("client_secret", CLIENT_SECRET),
        ("grant_type", "refresh_token"),
    ])
}

/// Opens the browser for Google sign-in/consent and waits (up to 3 minutes) for the loopback callback.
pub fn login_via_browser() -> Result<OAuthTokens, String> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .map_err(|e| format!("Không mở được cổng callback cục bộ: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| e.to_string())?
        .port();
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;

    let redirect_uri = format!("http://127.0.0.1:{port}/callback");
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let state = format!("uf{nanos:x}{port:x}");

    let url = format!(
        "{AUTH_URL}?client_id={}&redirect_uri={}&response_type=code&scope={}&access_type=offline&prompt=consent&state={}",
        pct_encode(CLIENT_ID),
        pct_encode(&redirect_uri),
        pct_encode(SCOPES),
        pct_encode(&state)
    );
    open_browser(&url);

    let deadline = Instant::now() + Duration::from_secs(180);
    loop {
        if Instant::now() > deadline {
            return Err("Hết thời gian chờ đăng nhập Google (3 phút).".to_string());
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
                    let _ = stream.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    continue;
                }
                let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
                let respond = |stream: &mut std::net::TcpStream, ok: bool| {
                    let msg = if ok {
                        "<h2>Usage Follow: Dang nhap thanh cong.</h2><p>Ban co the dong tab nay.</p>"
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
                };

                if let Some(err) = query_param(query, "error") {
                    respond(&mut stream, false);
                    return Err(format!("Google OAuth bị từ chối: {err}"));
                }
                let returned_state = query_param(query, "state").unwrap_or_default();
                let Some(code) = query_param(query, "code") else {
                    respond(&mut stream, false);
                    return Err("Callback OAuth thiếu mã xác thực.".to_string());
                };
                if returned_state != state {
                    respond(&mut stream, false);
                    return Err("State OAuth không khớp (có thể bị chặn bởi trình duyệt).".to_string());
                }

                let result = post_token_form(&[
                    ("code", code.as_str()),
                    ("client_id", CLIENT_ID),
                    ("client_secret", CLIENT_SECRET),
                    ("redirect_uri", redirect_uri.as_str()),
                    ("grant_type", "authorization_code"),
                ]);
                respond(&mut stream, result.is_ok());
                return result;
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(150));
            }
            Err(e) => return Err(format!("Lỗi callback OAuth: {e}")),
        }
    }
}
