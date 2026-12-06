//! In-App Auto-Updater & Extension 0-Click Updater for Usage Follow (Windows).
//! Checks GitHub Releases (dbao8425/UsageFollow) for `update-manifest.json` on Stable or Beta channel,
//! verifies SHA-256 checksums, updates `%LOCALAPPDATA%\UsageFollow\extension\`, and performs either
//! silent Inno Setup Installer upgrade or Portable `.cmd` swap + relaunch.

use std::cmp::Ordering;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use chrono::{DateTime, Local};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::db::UsageDatabase;
use crate::storage;

pub const CURRENT_VERSION: &str = "2.7.5-beta-1";
pub const CURRENT_EXTENSION_VERSION: &str = "2.7.5";
const GITHUB_REPO: &str = "dbao8425/UsageFollow";
const USER_AGENT: &str = "UsageFollow-Windows/2.7.5-beta-1";
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum UpdateChannel {
    Stable,
    Beta,
}

impl UpdateChannel {
    pub fn as_str(self) -> &'static str {
        match self {
            UpdateChannel::Stable => "stable",
            UpdateChannel::Beta => "beta",
        }
    }

    pub fn from_str(s: &str) -> Self {
        if s.eq_ignore_ascii_case("beta") {
            UpdateChannel::Beta
        } else {
            UpdateChannel::Stable
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArtifactEntry {
    pub url: String,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExtensionArtifact {
    pub version: Option<String>,
    pub url: String,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpdateManifest {
    pub version: String,
    pub channel: Option<String>,
    pub published_at: Option<String>,
    pub notes: Option<String>,
    pub windows_setup: Option<ArtifactEntry>,
    pub windows_portable: Option<ArtifactEntry>,
    pub extension: Option<ExtensionArtifact>,
}

#[derive(Debug, Clone)]
pub struct UpdaterState {
    pub current_version: String,
    pub channel: UpdateChannel,
    pub checking: bool,
    pub downloading: bool,
    pub progress: f64, // 0.0 ..= 100.0
    pub status_message: Option<String>,
    pub error: Option<String>,
    pub available: Option<UpdateManifest>,
    pub last_checked: Option<DateTime<Local>>,
}

#[derive(Clone)]
pub struct UpdaterService {
    pub state: Arc<Mutex<UpdaterState>>,
    db: Arc<Mutex<UsageDatabase>>,
    check_lock: Arc<Mutex<()>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SemVer {
    major: u64,
    minor: u64,
    patch: u64,
    pre: Option<String>,
}

impl SemVer {
    fn parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim().trim_start_matches(['v', 'V']);
        let (core, pre) = match trimmed.split_once('-') {
            Some((c, p)) => (c, Some(p.to_string())),
            None => (trimmed, None),
        };
        let mut parts = core.split('.');
        let major = parts.next()?.parse::<u64>().ok()?;
        let minor = parts.next().unwrap_or("0").parse::<u64>().ok()?;
        let patch = parts.next().unwrap_or("0").parse::<u64>().ok()?;
        Some(Self {
            major,
            minor,
            patch,
            pre,
        })
    }
}

impl Ord for SemVer {
    fn cmp(&self, other: &Self) -> Ordering {
        match self.major.cmp(&other.major) {
            Ordering::Equal => {}
            o => return o,
        }
        match self.minor.cmp(&other.minor) {
            Ordering::Equal => {}
            o => return o,
        }
        match self.patch.cmp(&other.patch) {
            Ordering::Equal => {}
            o => return o,
        }
        // Release (None) > Pre-release (Some)
        match (&self.pre, &other.pre) {
            (None, None) => Ordering::Equal,
            (None, Some(_)) => Ordering::Greater,
            (Some(_), None) => Ordering::Less,
            (Some(a), Some(b)) => compare_prerelease(a, b),
        }
    }
}

impl PartialOrd for SemVer {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

fn compare_prerelease(a: &str, b: &str) -> Ordering {
    let a_parts: Vec<&str> = a.split('.').collect();
    let b_parts: Vec<&str> = b.split('.').collect();
    let len = a_parts.len().max(b_parts.len());
    for i in 0..len {
        match (a_parts.get(i), b_parts.get(i)) {
            (Some(x), Some(y)) => {
                let ord = match (x.parse::<u64>(), y.parse::<u64>()) {
                    (Ok(nx), Ok(ny)) => nx.cmp(&ny),
                    _ => x.cmp(y),
                };
                if ord != Ordering::Equal {
                    return ord;
                }
            }
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (None, None) => return Ordering::Equal,
        }
    }
    Ordering::Equal
}

pub fn is_newer_version(candidate: &str, current: &str) -> bool {
    match (SemVer::parse(candidate), SemVer::parse(current)) {
        (Some(c), Some(cur)) => c > cur,
        _ => false,
    }
}

/// Fixed Extension directory: `%LOCALAPPDATA%\UsageFollow\extension\`
pub fn extension_dir() -> PathBuf {
    storage::app_data_dir().join("extension")
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        let target = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_dir_recursive(&entry.path(), &target)?;
        } else {
            fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

/// Ensures `%LOCALAPPDATA%\UsageFollow\extension\` exists and seeds it from bundled `{app}\extension`
/// on first launch if needed.
pub fn ensure_extension_seeded() -> PathBuf {
    let dir = extension_dir();
    let _ = fs::create_dir_all(&dir);
    if !dir.join("manifest.json").exists() {
        if let Some(exe_ext) = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.join("extension")))
            .filter(|p| p.join("manifest.json").exists())
        {
            let _ = copy_dir_recursive(&exe_ext, &dir);
        }
    }
    dir
}

pub fn open_extension_folder() -> Result<PathBuf, String> {
    let dir = ensure_extension_seeded();
    Command::new("explorer")
        .arg(&dir)
        .spawn()
        .map_err(|e| format!("Không thể mở thư mục Extension: {e}"))?;
    Ok(dir)
}

#[derive(Debug, Deserialize)]
struct GhAsset {
    name: String,
    browser_download_url: String,
}

#[derive(Debug, Deserialize)]
struct GhRelease {
    tag_name: String,
    draft: Option<bool>,
    prerelease: Option<bool>,
    assets: Vec<GhAsset>,
}

impl UpdaterService {
    pub fn new(db: Arc<Mutex<UsageDatabase>>) -> Self {
        let channel = db
            .lock()
            .ok()
            .and_then(|d| d.get_sync_state("update_channel"))
            .map(|s| UpdateChannel::from_str(&s))
            .unwrap_or(UpdateChannel::Stable);

        let _ = ensure_extension_seeded();

        Self {
            state: Arc::new(Mutex::new(UpdaterState {
                current_version: CURRENT_VERSION.to_string(),
                channel,
                checking: false,
                downloading: false,
                progress: 0.0,
                status_message: None,
                error: None,
                available: None,
                last_checked: None,
            })),
            db,
            check_lock: Arc::new(Mutex::new(())),
        }
    }

    pub fn snapshot(&self) -> UpdaterState {
        self.state
            .lock()
            .map(|s| s.clone())
            .unwrap_or_else(|_| UpdaterState {
                current_version: CURRENT_VERSION.to_string(),
                channel: UpdateChannel::Stable,
                checking: false,
                downloading: false,
                progress: 0.0,
                status_message: None,
                error: None,
                available: None,
                last_checked: None,
            })
    }

    pub fn set_channel(&self, channel: UpdateChannel) {
        if let Ok(d) = self.db.lock() {
            d.set_sync_state("update_channel", channel.as_str());
        }
        if let Ok(mut st) = self.state.lock() {
            st.channel = channel;
            st.available = None;
            st.error = None;
            st.status_message = None;
        }
    }

    /// Starts background auto-check: 10s after launch, then every 6 hours.
    pub fn start_background_loop(&self) {
        let svc = self.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_secs(10));
            loop {
                svc.check_for_updates_blocking(false);
                thread::sleep(Duration::from_secs(6 * 3600));
            }
        });
    }

    pub fn check_for_updates_blocking(&self, user_initiated: bool) {
        let Ok(_guard) = self.check_lock.try_lock() else {
            return;
        };
        let channel = self.snapshot().channel;
        if let Ok(mut st) = self.state.lock() {
            st.checking = true;
            st.error = None;
            if user_initiated {
                st.status_message = Some("Đang kiểm tra bản cập nhật...".to_string());
            }
        }

        let res = fetch_latest_manifest(channel);
        if let Ok(mut st) = self.state.lock() {
            st.checking = false;
            st.last_checked = Some(Local::now());
            match res {
                Ok(Some(manifest)) => {
                    if is_newer_version(&manifest.version, CURRENT_VERSION) {
                        st.status_message =
                            Some(format!("Có bản mới v{}", manifest.version));
                        st.available = Some(manifest);
                    } else {
                        st.available = None;
                        if user_initiated {
                            st.status_message = Some(format!(
                                "Bạn đang dùng phiên bản mới nhất (v{CURRENT_VERSION})."
                            ));
                        }
                    }
                }
                Ok(None) => {
                    st.available = None;
                    if user_initiated {
                        st.status_message =
                            Some("Chưa có bản phát hành nào trên kênh này.".to_string());
                    }
                }
                Err(e) => {
                    if user_initiated {
                        st.error = Some(e);
                        st.status_message = None;
                    }
                }
            }
        }
    }

    /// Downloads, verifies SHA-256, updates Extension 0-click folder, and applies App update.
    pub fn download_and_install_blocking(&self) -> Result<String, String> {
        let manifest = self
            .snapshot()
            .available
            .ok_or_else(|| "Không có bản cập nhật nào để cài đặt.".to_string())?;

        if let Ok(mut st) = self.state.lock() {
            st.downloading = true;
            st.progress = 0.0;
            st.error = None;
            st.status_message = Some("Đang tải bản cập nhật...".to_string());
        }

        let result = self.perform_install(&manifest);
        if let Err(ref e) = result {
            if let Ok(mut st) = self.state.lock() {
                st.downloading = false;
                st.error = Some(e.clone());
                st.status_message = None;
            }
        }
        result
    }

    fn perform_install(&self, manifest: &UpdateManifest) -> Result<String, String> {
        let temp_dir = std::env::temp_dir().join("UsageFollowUpdate");
        let _ = fs::create_dir_all(&temp_dir);

        // 1. Update Extension 0-click if provided in manifest
        if let Some(ext) = &manifest.extension {
            self.set_progress(5.0, "Đang tải Extension cập nhật...");
            let ext_zip = temp_dir.join("UsageFollow-Extension.zip");
            download_and_verify(&ext.url, &ext_zip, &ext.sha256, |p| {
                self.set_progress(5.0 + p * 20.0, "Đang tải Extension...");
            })?;
            self.set_progress(26.0, "Đang giải nén Extension...");
            extract_extension_zip(&ext_zip, &extension_dir())?;
        }

        // 2. Detect Installer vs Portable mode
        let current_exe = std::env::current_exe()
            .map_err(|e| format!("Không xác định được đường dẫn ứng dụng: {e}"))?;
        let exe_dir = current_exe
            .parent()
            .ok_or_else(|| "Không xác định được thư mục ứng dụng.".to_string())?;
        let is_installed = exe_dir.join("unins000.exe").exists();

        if is_installed {
            if let Some(setup) = &manifest.windows_setup {
                let setup_path = temp_dir.join(format!(
                    "UsageFollow_Setup_v{}.exe",
                    manifest.version.trim_start_matches('v')
                ));
                download_and_verify(&setup.url, &setup_path, &setup.sha256, |p| {
                    self.set_progress(30.0 + p * 65.0, "Đang tải bộ cài đặt Windows...");
                })?;
                self.set_progress(98.0, "Đang khởi chạy trình cập nhật...");
                Command::new(&setup_path)
                    .args([
                        "/VERYSILENT",
                        "/SUPPRESSMSGBOXES",
                        "/NORESTART",
                        "/CLOSEAPPLICATIONS",
                        "/RESTARTAPPLICATIONS",
                    ])
                    .spawn()
                    .map_err(|e| format!("Không thể chạy installer: {e}"))?;
                thread::sleep(Duration::from_millis(400));
                std::process::exit(0);
            }
        }

        // Portable update (or fallback if setup artifact absent)
        if let Some(portable) = &manifest.windows_portable {
            let new_exe = exe_dir.join("UsageFollow.exe.new");
            download_and_verify(&portable.url, &new_exe, &portable.sha256, |p| {
                self.set_progress(30.0 + p * 65.0, "Đang tải UsageFollow.exe mới...");
            })?;
            self.set_progress(98.0, "Đang áp dụng cập nhật & khởi động lại...");
            spawn_portable_swap_and_exit(&current_exe, &new_exe)?;
            return Ok("Đang khởi động lại...".to_string());
        }

        if let Some(setup) = &manifest.windows_setup {
            let setup_path = temp_dir.join(format!(
                "UsageFollow_Setup_v{}.exe",
                manifest.version.trim_start_matches('v')
            ));
            download_and_verify(&setup.url, &setup_path, &setup.sha256, |p| {
                self.set_progress(30.0 + p * 65.0, "Đang tải bộ cài đặt Windows...");
            })?;
            self.set_progress(98.0, "Đang khởi chạy trình cập nhật...");
            Command::new(&setup_path)
                .args([
                    "/VERYSILENT",
                    "/SUPPRESSMSGBOXES",
                    "/NORESTART",
                    "/CLOSEAPPLICATIONS",
                    "/RESTARTAPPLICATIONS",
                ])
                .spawn()
                .map_err(|e| format!("Không thể chạy installer: {e}"))?;
            thread::sleep(Duration::from_millis(400));
            std::process::exit(0);
        }

        Err("Manifest không có gói cập nhật Windows hợp lệ.".to_string())
    }

    fn set_progress(&self, pct: f64, msg: &str) {
        if let Ok(mut st) = self.state.lock() {
            st.progress = pct.clamp(0.0, 100.0);
            st.status_message = Some(msg.to_string());
        }
    }
}

fn fetch_latest_manifest(channel: UpdateChannel) -> Result<Option<UpdateManifest>, String> {
    let url = match channel {
        UpdateChannel::Stable => {
            format!("https://api.github.com/repos/{GITHUB_REPO}/releases/latest")
        }
        UpdateChannel::Beta => {
            format!("https://api.github.com/repos/{GITHUB_REPO}/releases?per_page=15")
        }
    };

    let resp = ureq::get(&url)
        .set("User-Agent", USER_AGENT)
        .set("Accept", "application/vnd.github+json")
        .timeout(Duration::from_secs(15))
        .call()
        .map_err(|e| format!("Không thể kết nối GitHub Releases: {e}"))?;

    let releases: Vec<GhRelease> = match channel {
        UpdateChannel::Stable => {
            let single: GhRelease = resp
                .into_json()
                .map_err(|e| format!("Lỗi đọc dữ liệu Release: {e}"))?;
            vec![single]
        }
        UpdateChannel::Beta => resp
            .into_json()
            .map_err(|e| format!("Lỗi đọc danh sách Releases: {e}"))?,
    };

    // Pick highest SemVer release that is not draft and contains update-manifest.json
    let mut best: Option<(SemVer, String)> = None;
    for rel in releases {
        if rel.draft.unwrap_or(false) {
            continue;
        }
        if channel == UpdateChannel::Stable && rel.prerelease.unwrap_or(false) {
            continue;
        }
        let Some(asset) = rel
            .assets
            .iter()
            .find(|a| a.name == "update-manifest.json")
        else {
            continue;
        };
        let Some(ver) = SemVer::parse(&rel.tag_name) else {
            continue;
        };
        if best.as_ref().map(|(bv, _)| ver > *bv).unwrap_or(true) {
            best = Some((ver, asset.browser_download_url.clone()));
        }
    }

    let Some((_, manifest_url)) = best else {
        return Ok(None);
    };

    let manifest: UpdateManifest = ureq::get(&manifest_url)
        .set("User-Agent", USER_AGENT)
        .timeout(Duration::from_secs(15))
        .call()
        .map_err(|e| format!("Lỗi tải update-manifest.json: {e}"))?
        .into_json()
        .map_err(|e| format!("Lỗi phân tích update-manifest.json: {e}"))?;

    Ok(Some(manifest))
}

fn download_and_verify<F>(
    url: &str,
    dest: &Path,
    expected_sha256: &str,
    mut on_progress: F,
) -> Result<(), String>
where
    F: FnMut(f64),
{
    let resp = ureq::get(url)
        .set("User-Agent", USER_AGENT)
        .timeout(Duration::from_secs(120))
        .call()
        .map_err(|e| format!("Lỗi tải file cập nhật: {e}"))?;

    let total: u64 = resp
        .header("Content-Length")
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);

    if let Some(parent) = dest.parent() {
        let _ = fs::create_dir_all(parent);
    }

    let mut file = File::create(dest).map_err(|e| format!("Không thể tạo file tạm: {e}"))?;
    let mut reader = resp.into_reader();
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    let mut downloaded: u64 = 0;

    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| format!("Lỗi đọc luồng tải về: {e}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])
            .map_err(|e| format!("Lỗi ghi file cập nhật: {e}"))?;
        hasher.update(&buf[..n]);
        downloaded += n as u64;
        if total > 0 {
            on_progress((downloaded as f64 / total as f64).clamp(0.0, 1.0));
        }
    }
    file.flush().map_err(|e| e.to_string())?;
    drop(file);

    let digest = hasher.finalize();
    let mut actual_hex = String::with_capacity(64);
    for b in digest {
        actual_hex.push_str(&format!("{b:02x}"));
    }

    let expected = expected_sha256.trim().to_ascii_lowercase();
    if expected.is_empty() || actual_hex != expected {
        let _ = fs::remove_file(dest);
        return Err(format!(
            "Xác thực SHA-256 thất bại (từ chối cài đặt). Expected: {expected}, Actual: {actual_hex}"
        ));
    }

    on_progress(1.0);
    Ok(())
}

fn extract_extension_zip(zip_path: &Path, dest_dir: &Path) -> Result<(), String> {
    fs::create_dir_all(dest_dir).map_err(|e| e.to_string())?;
    let zip_str = zip_path.to_string_lossy().replace('\'', "''");
    let dst_str = dest_dir.to_string_lossy().replace('\'', "''");
    let ps_cmd = format!(
        "Expand-Archive -LiteralPath '{zip_str}' -DestinationPath '{dst_str}' -Force"
    );
    let status = Command::new("powershell")
        .args(["-NoProfile", "-NonInteractive", "-Command", &ps_cmd])
        .creation_flags(CREATE_NO_WINDOW)
        .status()
        .map_err(|e| format!("Không thể chạy PowerShell giải nén Extension: {e}"))?;
    if !status.success() {
        return Err("Giải nén UsageFollow-Extension.zip thất bại.".to_string());
    }
    Ok(())
}

fn spawn_portable_swap_and_exit(current_exe: &Path, new_exe: &Path) -> Result<(), String> {
    let pid = std::process::id();
    let script_path = std::env::temp_dir().join("uf_portable_update.cmd");
    let cur = current_exe.to_string_lossy();
    let new = new_exe.to_string_lossy();

    let script = format!(
        "@echo off\r\n\
         setlocal\r\n\
         set /a tries=0\r\n\
         :waitloop\r\n\
         tasklist /FI \"PID eq {pid}\" 2>NUL | find /I \"{pid}\" >NUL\r\n\
         if \"%ERRORLEVEL%\"==\"0\" (\r\n\
           set /a tries+=1\r\n\
           if %tries% LSS 40 (\r\n\
             ping 127.0.0.1 -n 2 >NUL\r\n\
             goto waitloop\r\n\
           )\r\n\
         )\r\n\
         move /Y \"{new}\" \"{cur}\" >NUL\r\n\
         start \"\" \"{cur}\"\r\n\
         del \"%~f0\" >NUL 2>&1\r\n"
    );
    fs::write(&script_path, script)
        .map_err(|e| format!("Không thể tạo script cập nhật Portable: {e}"))?;

    Command::new("cmd")
        .args(["/C", &script_path.to_string_lossy()])
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
        .map_err(|e| format!("Không thể khởi chạy script cập nhật Portable: {e}"))?;

    thread::sleep(Duration::from_millis(300));
    std::process::exit(0);
}
