//! Imports claude.ai sessionKey cookie from Chromium-based browsers on Windows:
//! Brave, Chrome, Edge, Arc, Opera, Vivaldi.

use std::path::{Path, PathBuf};

use crate::desktop_import::{extract_master_key, extract_session_key_from_db};

struct BrowserSpec {
    env_var: &'static str,
    rel_user_data: &'static str,
    process: &'static str,
}

const BROWSERS: &[BrowserSpec] = &[
    BrowserSpec {
        env_var: "LOCALAPPDATA",
        rel_user_data: r"BraveSoftware\Brave-Browser\User Data",
        process: "brave.exe",
    },
    BrowserSpec {
        env_var: "LOCALAPPDATA",
        rel_user_data: r"Google\Chrome\User Data",
        process: "chrome.exe",
    },
    BrowserSpec {
        env_var: "LOCALAPPDATA",
        rel_user_data: r"Microsoft\Edge\User Data",
        process: "msedge.exe",
    },
    BrowserSpec {
        env_var: "LOCALAPPDATA",
        rel_user_data: r"Arc\User Data",
        process: "arc.exe",
    },
    BrowserSpec {
        env_var: "APPDATA",
        rel_user_data: r"Opera Software\Opera Stable",
        process: "opera.exe",
    },
    BrowserSpec {
        env_var: "LOCALAPPDATA",
        rel_user_data: r"Vivaldi\User Data",
        process: "vivaldi.exe",
    },
];

pub fn import_session_key_from_browser() -> Result<String, String> {
    let mut found_browser = false;

    for b in BROWSERS {
        let Ok(base) = std::env::var(b.env_var) else {
            continue;
        };
        let root = PathBuf::from(base).join(b.rel_user_data);
        let local_state = root.join("Local State");
        if !local_state.exists() {
            continue;
        }
        found_browser = true;

        let Some(master_key) = extract_master_key(&local_state) else {
            continue;
        };

        let mut profiles = vec![root.join("Default")];
        let pat = root.join("Profile *");
        if let Ok(entries) = glob::glob(&pat.to_string_lossy()) {
            for entry in entries.flatten() {
                if entry.is_dir() {
                    profiles.push(entry);
                }
            }
        }

        for prof in profiles {
            for rel in [Path::new("Network").join("Cookies"), PathBuf::from("Cookies")] {
                let cookie_path = prof.join(rel);
                if let Ok(Some(key)) = extract_session_key_from_db(&cookie_path, &master_key, b.process) {
                    return Ok(key);
                }
            }
        }
    }

    if found_browser {
        Err("Không tìm thấy sessionKey trong trình duyệt. Vui lòng đăng nhập claude.ai trong Chrome, Brave hoặc Edge trước.".to_string())
    } else {
        Err("Không tìm thấy trình duyệt Chromium nào (Chrome, Brave, Edge, Arc).".to_string())
    }
}
