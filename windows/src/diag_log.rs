//! Lifecycle diagnostic logger for Usage Follow (Windows).
//! Appends timestamped events (startup, sleep, resume, ingest restart, notifications, exit)
//! to `%LOCALAPPDATA%\UsageFollow\UsageFollow.log`, rotating automatically above 2 MB.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;

use chrono::Local;

use crate::storage;

const MAX_LOG_BYTES: u64 = 2 * 1024 * 1024;
static LOG_LOCK: Mutex<()> = Mutex::new(());

pub fn log_path() -> PathBuf {
    storage::app_data_dir().join("UsageFollow.log")
}

pub fn log(msg: &str) {
    let Ok(_guard) = LOG_LOCK.lock() else {
        return;
    };
    let path = log_path();
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(meta) = fs::metadata(&path) {
        if meta.len() > MAX_LOG_BYTES {
            let backup = path.with_extension("log.old");
            let _ = fs::rename(&path, &backup);
        }
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&path) {
        let ts = Local::now().format("%Y-%m-%d %H:%M:%S");
        let _ = writeln!(file, "[{ts}] {msg}");
    }
}
