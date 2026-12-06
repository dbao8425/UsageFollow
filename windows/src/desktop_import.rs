//! Imports claude.ai sessionKey directly from Claude Desktop for Windows.
//! Supports MSIX packaged installs and standard %APPDATA% installs, even while running.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use rusqlite::Connection;

use crate::crypto_utils::{decrypt_chromium_cookie_value, dpapi_decrypt, read_file_safely};

pub fn extract_master_key(local_state_path: &Path) -> Option<Vec<u8>> {
    let content = fs::read_to_string(local_state_path).ok()?;
    let json: serde_json::Value = serde_json::from_str(&content).ok()?;
    let enc_b64 = json.get("os_crypt")?.get("encrypted_key")?.as_str()?;
    let raw = base64::engine::general_purpose::STANDARD.decode(enc_b64).ok()?;
    if !raw.starts_with(b"DPAPI") {
        return None;
    }
    dpapi_decrypt(&raw[5..])
}

pub fn extract_session_key_from_db(
    cookie_path: &Path,
    master_key: &[u8],
    process_name: &str,
) -> Result<Option<String>, String> {
    if !cookie_path.exists() {
        return Ok(None);
    }
    let db_bytes = read_file_safely(cookie_path, Some(process_name))?;
    if db_bytes.is_empty() {
        return Ok(None);
    }

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = std::env::temp_dir().join(format!("cu_cookies_{nonce}.db"));
    fs::write(&tmp_path, &db_bytes).map_err(|e| e.to_string())?;

    let result = (|| -> Result<Option<String>, String> {
        let conn = Connection::open(&tmp_path).map_err(|e| e.to_string())?;
        let mut stmt = conn
            .prepare("SELECT encrypted_value FROM cookies WHERE host_key LIKE '%claude.ai' AND name = 'sessionKey' ORDER BY last_access_utc DESC")
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query([]).map_err(|e| e.to_string())?;
        while let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let enc: Vec<u8> = row.get(0).map_err(|e| e.to_string())?;
            if let Some(key) = decrypt_chromium_cookie_value(&enc, master_key) {
                if key.starts_with("sk-ant") {
                    return Ok(Some(key));
                }
            }
        }
        Ok(None)
    })();

    let _ = fs::remove_file(&tmp_path);
    result
}

fn find_claude_desktop_directories() -> Vec<PathBuf> {
    let mut candidates = Vec::new();

    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        let claude_data = PathBuf::from(&local).join("Claude-Data");
        if claude_data.is_dir() {
            let mut subdirs: Vec<(SystemTime, PathBuf)> = Vec::new();
            if let Ok(entries) = fs::read_dir(&claude_data) {
                for entry in entries.flatten() {
                    let p = entry.path();
                    if p.is_dir() {
                        let mtime = entry
                            .metadata()
                            .and_then(|m| m.modified())
                            .unwrap_or(UNIX_EPOCH);
                        subdirs.push((mtime, p));
                    }
                }
            }
            subdirs.sort_by(|a, b| b.0.cmp(&a.0));
            for (_, p) in subdirs {
                if !candidates.contains(&p) {
                    candidates.push(p);
                }
            }
            if !candidates.contains(&claude_data) {
                candidates.push(claude_data);
            }
        }

        let pkg_base = PathBuf::from(&local).join("Packages");
        if pkg_base.is_dir() {
            for pat in ["Claude_*", "*Claude*"] {
                let full_pat = pkg_base.join(pat);
                if let Ok(paths) = glob::glob(&full_pat.to_string_lossy()) {
                    for entry in paths.flatten() {
                        let target = entry.join("LocalCache").join("Roaming").join("Claude");
                        if target.is_dir() && !candidates.contains(&target) {
                            candidates.push(target);
                        }
                    }
                }
            }
        }
    }

    if let Ok(appdata) = std::env::var("APPDATA") {
        let p = PathBuf::from(appdata).join("Claude");
        if p.is_dir() && !candidates.contains(&p) {
            candidates.push(p);
        }
    }

    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        let p = PathBuf::from(local).join("Claude");
        if p.is_dir() && !candidates.contains(&p) {
            candidates.push(p);
        }
    }

    candidates
}

pub fn import_session_key() -> Result<String, String> {
    let dirs = find_claude_desktop_directories();
    if dirs.is_empty() {
        return Err("Không tìm thấy thư mục cài đặt Claude Desktop trên máy.".to_string());
    }

    let mut last_err: Option<String> = None;

    for dir in dirs {
        let local_state = dir.join("Local State");
        if !local_state.exists() {
            continue;
        }
        let Some(master_key) = extract_master_key(&local_state) else {
            continue;
        };

        for rel in [Path::new("Network").join("Cookies"), PathBuf::from("Cookies")] {
            let cookie_path = dir.join(rel);
            match extract_session_key_from_db(&cookie_path, &master_key, "claude.exe") {
                Ok(Some(key)) => return Ok(key),
                Ok(None) => {}
                Err(e) => last_err = Some(e),
            }
        }
    }

    if let Some(e) = last_err {
        Err(format!("Lỗi khi đọc sessionKey từ Claude Desktop: {e}"))
    } else {
        Err("Chưa tìm thấy sessionKey trong Claude Desktop. Vui lòng kiểm tra xem bạn đã đăng nhập Claude Desktop chưa.".to_string())
    }
}
