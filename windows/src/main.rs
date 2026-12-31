#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod agy_oauth;
mod aistudio_service;
mod antigravity_service;
mod browser_import;
mod chatgpt_service;
mod claude_code_log;
mod crypto_utils;
mod db;
mod desktop_import;
mod diag_log;
mod gemini_service;
mod home_ui;
mod ingest_server;
mod notify;
mod overview_stats;
mod overview_ui;
#[cfg(feature = "preview")]
mod preview;
mod quota_ring;
mod storage;
mod surface;
mod sync_service;
mod tile_grid;
mod ui;
mod updater;
mod usage_service;
mod web_ai;

use std::ptr::null_mut;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DispatchMessageW, GetMessageW, RegisterClassW,
    TranslateMessage, MSG, WM_POWERBROADCAST, WNDCLASSW,
};

use crate::aistudio_service::AiStudioService;
use crate::antigravity_service::AntigravityService;
use crate::chatgpt_service::ChatGptService;
use crate::db::UsageDatabase;
use crate::gemini_service::GeminiService;
use crate::notify::NotificationService;
use crate::sync_service::SyncService;
use crate::updater::UpdaterService;
use crate::usage_service::UsageService;

const PBT_APMSUSPEND: usize = 0x0004;
const PBT_APMRESUMESUSPEND: usize = 0x0007;
const PBT_APMRESUMEAUTOMATIC: usize = 0x0012;

struct PowerRefreshCtx {
    claude: UsageService,
    agy: AntigravityService,
    gemini: GeminiService,
    chatgpt: ChatGptService,
    notify: NotificationService,
}

static POWER_CTX: OnceLock<PowerRefreshCtx> = OnceLock::new();
static LAST_RESUME_EPOCH_SECS: AtomicU64 = AtomicU64::new(0);

fn unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

unsafe extern "system" fn power_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if msg == WM_POWERBROADCAST {
        match wparam {
            PBT_APMSUSPEND => {
                diag_log::log("power: system suspending (PBT_APMSUSPEND)");
            }
            PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND => {
                let kind = if wparam == PBT_APMRESUMESUSPEND {
                    "PBT_APMRESUMESUSPEND"
                } else {
                    "PBT_APMRESUMEAUTOMATIC"
                };
                let now = unix_secs();
                let prev = LAST_RESUME_EPOCH_SECS.swap(now, Ordering::SeqCst);
                if now.saturating_sub(prev) >= 10 {
                    diag_log::log(&format!(
                        "power: system resumed ({kind}), ingest_listening={}, scheduling refresh in 4s",
                        ingest_server::is_listening()
                    ));
                    thread::spawn(|| {
                        thread::sleep(Duration::from_secs(4));
                        if let Some(ctx) = POWER_CTX.get() {
                            diag_log::log("power: running post-resume provider refresh");
                            ctx.claude.refresh_blocking();
                            ctx.agy.refresh_blocking();
                            ctx.gemini.refresh_blocking();
                            ctx.chatgpt.refresh_blocking();
                            ctx.notify
                                .evaluate_all(&ctx.claude, &ctx.agy, &ctx.gemini, &ctx.chatgpt);
                        }
                    });
                }
            }
            _ => {}
        }
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

/// Starts a hidden top-level Win32 window (not HWND_MESSAGE, which does not receive broadcasts)
/// on a dedicated thread to listen for `WM_POWERBROADCAST` sleep/resume events.
fn start_power_monitor(
    claude: UsageService,
    agy: AntigravityService,
    gemini: GeminiService,
    chatgpt: ChatGptService,
    notify: NotificationService,
) {
    let _ = POWER_CTX.set(PowerRefreshCtx {
        claude,
        agy,
        gemini,
        chatgpt,
        notify,
    });
    thread::spawn(|| unsafe {
        let hinstance = GetModuleHandleW(null_mut());
        let class_name: Vec<u16> = "UsageFollowPowerMonitor\0".encode_utf16().collect();
        let wc = WNDCLASSW {
            style: 0,
            lpfnWndProc: Some(power_wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: hinstance,
            hIcon: null_mut(),
            hCursor: null_mut(),
            hbrBackground: null_mut(),
            lpszMenuName: null_mut(),
            lpszClassName: class_name.as_ptr(),
        };
        RegisterClassW(&wc);
        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            class_name.as_ptr(),
            0,
            0,
            0,
            0,
            0,
            null_mut(),
            null_mut(),
            hinstance,
            null_mut(),
        );
        if hwnd.is_null() {
            diag_log::log("power: failed to create hidden power monitor window");
            return;
        }
        diag_log::log("power: WM_POWERBROADCAST listener active");
        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    });
}

fn main() {
    // Handle toast "Tôi đã biết" URI activation (`usagefollow://ack?...`) and exit immediately.
    if notify::handle_cli_protocol_if_present() {
        return;
    }

    diag_log::log(&format!(
        "app startup v{} (pid={})",
        updater::CURRENT_VERSION,
        std::process::id()
    ));
    notify::register_uri_protocol();

    let db = Arc::new(Mutex::new(UsageDatabase::open()));
    let claude_svc = UsageService::new(Arc::clone(&db));
    let agy_svc = AntigravityService::new(Arc::clone(&db));
    let gemini_svc = GeminiService::new(Arc::clone(&db));
    let aistudio_svc = AiStudioService::new(Arc::clone(&db));
    let chatgpt_svc = ChatGptService::new(Arc::clone(&db));
    let updater_svc = UpdaterService::new(Arc::clone(&db));
    let sync_svc = SyncService::new(Arc::clone(&db));
    let notify_svc = NotificationService::new(Arc::clone(&db));

    ingest_server::start(
        Arc::clone(&db),
        claude_svc.clone(),
        gemini_svc.clone(),
        agy_svc.clone(),
        chatgpt_svc.clone(),
        aistudio_svc.clone(),
        notify_svc.clone(),
    );

    start_power_monitor(
        claude_svc.clone(),
        agy_svc.clone(),
        gemini_svc.clone(),
        chatgpt_svc.clone(),
        notify_svc.clone(),
    );

    updater_svc.start_background_loop();
    sync_svc.start_background_loop();

    // Keep all providers fresh in the background even while the tray popup is closed
    {
        let c = claude_svc.clone();
        let a = agy_svc.clone();
        let g = gemini_svc.clone();
        let ais = aistudio_svc.clone();
        let cg = chatgpt_svc.clone();
        let n = notify_svc.clone();
        thread::spawn(move || loop {
            c.refresh_blocking();
            a.refresh_blocking();
            g.refresh_blocking();
            ais.refresh_blocking();
            cg.refresh_background_if_due();
            n.evaluate_all(&c, &a, &g, &cg);
            thread::sleep(Duration::from_secs(60));
        });
    }

    ui::run_app(
        claude_svc,
        agy_svc,
        gemini_svc,
        aistudio_svc,
        chatgpt_svc,
        updater_svc,
        sync_svc,
        notify_svc,
        db,
    );

    diag_log::log("app exit");
}
