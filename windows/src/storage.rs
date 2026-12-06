//! Secure Storage for Windows using DPAPI.
//! Data is encrypted per-user and stored in %LOCALAPPDATA%\UsageFollow\storage.enc.
//! Automatically migrates legacy %LOCALAPPDATA%\ClaudeUsage\storage.enc if present.

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;

use crate::crypto_utils::{dpapi_decrypt, dpapi_encrypt};

pub fn app_data_dir() -> PathBuf {
    let base = std::env::var("LOCALAPPDATA").unwrap_or_else(|_| ".".to_string());
    let new_dir = PathBuf::from(&base).join("UsageFollow");
    let legacy_dir = PathBuf::from(&base).join("ClaudeUsage");

    // Migrate legacy storage and logs once if new directory does not have them yet
    for file in ["storage.enc", "usage_history.json", "usage.log"] {
        let new_f = new_dir.join(file);
        let old_f = legacy_dir.join(file);
        if !new_f.exists() && old_f.exists() {
            let _ = fs::create_dir_all(&new_dir);
            let _ = fs::copy(&old_f, &new_f);
        }
    }
    new_dir
}

fn storage_file() -> PathBuf {
    app_data_dir().join("storage.enc")
}

fn load_data() -> HashMap<String, String> {
    let path = storage_file();
    if !path.exists() {
        return HashMap::new();
    }
    let Ok(enc) = fs::read(&path) else {
        return HashMap::new();
    };
    if enc.is_empty() {
        return HashMap::new();
    }
    let Some(dec) = dpapi_decrypt(&enc) else {
        return HashMap::new();
    };
    serde_json::from_slice(&dec).unwrap_or_default()
}

fn save_data(data: &HashMap<String, String>) {
    let dir = app_data_dir();
    let _ = fs::create_dir_all(&dir);
    if let Ok(payload) = serde_json::to_vec(data) {
        if let Some(enc) = dpapi_encrypt(&payload) {
            let _ = fs::write(storage_file(), enc);
        }
    }
}

pub fn get_secret(key: &str) -> Option<String> {
    load_data().get(key).cloned()
}

pub fn set_secret(key: &str, value: &str) {
    let mut data = load_data();
    data.insert(key.to_string(), value.to_string());
    save_data(&data);
}

pub fn delete_secret(key: &str) {
    let mut data = load_data();
    if data.remove(key).is_some() {
        save_data(&data);
    }
}
