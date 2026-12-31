//! Native WinUI 3 UI for Usage Follow v2.5.0 (Rust + Microsoft windows-reactor 0.101).
//! Pure native Microsoft.UI.Xaml controls, Mica backdrop, multi-account Claude/Antigravity/Gemini,
//! SQLite usage history, 2-decimal precision, and native System Tray NotifyIcon.

use std::ffi::c_void;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use windows_reactor::*;
use windows_sys::Win32::Foundation::{BOOL, HWND, LPARAM, RECT};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GetForegroundWindow, GetWindowLongPtrW, GetWindowTextW, GetWindowThreadProcessId,
    IsWindowVisible, SetForegroundWindow, SetWindowLongPtrW, SetWindowPos, SystemParametersInfoW,
    GWL_EXSTYLE, GWL_STYLE, HWND_TOPMOST, SPI_GETWORKAREA, SWP_FRAMECHANGED, SWP_SHOWWINDOW,
    WS_CAPTION, WS_EX_APPWINDOW, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_MAXIMIZEBOX, WS_MINIMIZEBOX,
    WS_POPUP, WS_SYSMENU, WS_THICKFRAME,
};

#[link(name = "dwmapi")]
extern "system" {
    fn DwmSetWindowAttribute(
        hwnd: HWND,
        dwattribute: u32,
        pvattribute: *const c_void,
        cbattribute: u32,
    ) -> i32;
}

#[link(name = "user32")]
extern "system" {
    fn GetDpiForWindow(hwnd: HWND) -> u32;
}

const POPUP_WIDTH_DIP: f64 = 480.0;
const POPUP_HEIGHT_DIP: f64 = 640.0;
const POPUP_TITLE: &str = "Usage Follow";

static POPUP_VISIBLE: AtomicBool = AtomicBool::new(false);
static LAST_CLOSED_MS: AtomicU64 = AtomicU64::new(0);

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn get_work_area() -> RECT {
    let mut rc = RECT {
        left: 0,
        top: 0,
        right: 1920,
        bottom: 1040,
    };
    unsafe {
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &mut rc as *mut RECT as *mut c_void, 0);
    }
    rc
}

fn compute_popup_pos(anchor: Option<(i32, i32)>, width_px: i32, height_px: i32) -> (i32, i32) {
    let wa = get_work_area();
    let min_x = wa.left + 8;
    let max_x = (wa.right - width_px - 12).max(min_x);
    let min_y = wa.top + 8;
    let max_y = (wa.bottom - height_px - 12).max(min_y);

    let x = match anchor {
        Some((ax, _)) => (ax - width_px / 2).clamp(min_x, max_x),
        None => max_x,
    };
    let y = max_y;
    (x, y)
}

unsafe extern "system" fn enum_find_popup_cb(hwnd: HWND, lparam: LPARAM) -> BOOL {
    if IsWindowVisible(hwnd) == 0 {
        return 1;
    }
    let mut pid: u32 = 0;
    GetWindowThreadProcessId(hwnd, &mut pid);
    if pid != std::process::id() {
        return 1;
    }
    let mut title_buf = [0u16; 128];
    let len = GetWindowTextW(hwnd, title_buf.as_mut_ptr(), title_buf.len() as i32);
    if len > 0 {
        let title = String::from_utf16_lossy(&title_buf[..len as usize]);
        if title == POPUP_TITLE {
            let out_ptr = lparam as *mut HWND;
            *out_ptr = hwnd;
            return 0;
        }
    }
    1
}

fn find_own_popup_hwnd() -> Option<HWND> {
    let mut found: HWND = std::ptr::null_mut();
    unsafe {
        EnumWindows(
            Some(enum_find_popup_cb),
            &mut found as *mut HWND as LPARAM,
        );
    }
    if found.is_null() {
        None
    } else {
        Some(found)
    }
}

fn apply_tray_popup_style(anchor: Option<(i32, i32)>) -> bool {
    let Some(hwnd) = find_own_popup_hwnd() else {
        return false;
    };
    unsafe {
        let style = GetWindowLongPtrW(hwnd, GWL_STYLE) as u32;
        let new_style = (style
            & !(WS_CAPTION | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_SYSMENU))
            | WS_POPUP;
        SetWindowLongPtrW(hwnd, GWL_STYLE, new_style as isize);

        let ex_style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32;
        let new_ex = (ex_style & !WS_EX_APPWINDOW) | WS_EX_TOOLWINDOW | WS_EX_TOPMOST;
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, new_ex as isize);

        // Windows 11 native rounded corners (DWMWA_WINDOW_CORNER_PREFERENCE = 33, DWMWCP_ROUND = 2)
        let corner_pref: u32 = 2;
        let _ = DwmSetWindowAttribute(
            hwnd,
            33,
            &corner_pref as *const u32 as *const c_void,
            std::mem::size_of::<u32>() as u32,
        );

        let dpi = GetDpiForWindow(hwnd).max(96) as f64;
        let scale = dpi / 96.0;
        let w_px = (POPUP_WIDTH_DIP * scale).round() as i32;
        let h_px = (POPUP_HEIGHT_DIP * scale).round() as i32;
        let (x, y) = compute_popup_pos(anchor, w_px, h_px);

        SetWindowPos(
            hwnd,
            HWND_TOPMOST,
            x,
            y,
            w_px,
            h_px,
            SWP_FRAMECHANGED | SWP_SHOWWINDOW,
        );
        SetForegroundWindow(hwnd);
    }
    true
}

fn foreground_is_other_process() -> bool {
    unsafe {
        let fg = GetForegroundWindow();
        if fg.is_null() {
            return false;
        }
        let mut pid: u32 = 0;
        GetWindowThreadProcessId(fg, &mut pid);
        pid != 0 && pid != std::process::id()
    }
}

use crate::antigravity_service::{AntigravityService, AntigravityState};
use crate::browser_import::import_session_key_from_browser;
use crate::claude_code_log::{format_tokens, ClaudeCodeLogSummary};
use crate::db::{AccountRecord, UsageDatabase, UsageEvent};
use crate::desktop_import::import_session_key;
use crate::gemini_service::{GeminiService, GeminiState};
use crate::notify::NotificationService;
use crate::overview_stats::{compute_overview_stats, OverviewStats};
use crate::overview_ui::{
    build_alert_banner, build_antigravity_card, build_chart_card, build_provider_grid,
    build_recent_card, provider_logo_view, tab_item_button,
};
use crate::storage;
use crate::sync_service::{RetentionPolicy, SyncService, SyncStateSnapshot};
use crate::updater::{UpdateChannel, UpdaterService, UpdaterState, CURRENT_VERSION};
use crate::usage_service::{ClaudeAccountState, UsageService};

const EMBEDDED_ICON: &[u8] = include_bytes!("../app_icon.ico");

fn ensure_icon_path() -> PathBuf {
    let dir = storage::app_data_dir();
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join("app_icon.ico");
    if !path.exists() {
        let _ = std::fs::write(&path, EMBEDDED_ICON);
    }
    path
}

#[derive(Clone)]
struct SharedServices {
    claude: UsageService,
    agy: AntigravityService,
    gemini: GeminiService,
    aistudio: crate::aistudio_service::AiStudioService,
    chatgpt: crate::chatgpt_service::ChatGptService,
    updater: UpdaterService,
    sync: SyncService,
    notify: NotificationService,
    db: Arc<Mutex<UsageDatabase>>,
    icon_path: PathBuf,
}

impl PartialEq for SharedServices {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.claude.state, &other.claude.state)
            && Arc::ptr_eq(&self.agy.state, &other.agy.state)
            && Arc::ptr_eq(&self.gemini.state, &other.gemini.state)
            && Arc::ptr_eq(&self.aistudio.state, &other.aistudio.state)
            && Arc::ptr_eq(&self.chatgpt.state, &other.chatgpt.state)
            && Arc::ptr_eq(&self.updater.state, &other.updater.state)
            && Arc::ptr_eq(&self.sync.state, &other.sync.state)
            && Arc::ptr_eq(&self.db, &other.db)
    }
}

#[derive(Clone, PartialEq)]
struct MainWindowInput {
    services: SharedServices,
    refresh_seq: u64,
    import_seq: u64,
    close_seq: u64,
    anchor: Option<(i32, i32)>,
    on_quit: Callback<()>,
}

#[derive(Clone)]
enum AppMsg {
    ToggleMain(ScreenPoint),
    TrayMenu(Key),
    Quit,
}

struct UsageFollowApp {
    refresh_seq: u64,
    import_seq: u64,
    close_seq: u64,
    anchor: Option<(i32, i32)>,
}

impl Application for UsageFollowApp {
    type Input = SharedServices;
    type Message = AppMsg;

    fn create(_input: &Self::Input, _context: &ApplicationContext<Self>) -> Self {
        // Start silently in the system tray; opens as a popup when the tray icon is clicked.
        Self {
            refresh_seq: 0,
            import_seq: 0,
            close_seq: 0,
            anchor: None,
        }
    }

    fn update(&mut self, message: Self::Message, context: &ApplicationContext<Self>) {
        match message {
            AppMsg::ToggleMain(pt) => {
                if POPUP_VISIBLE.load(Ordering::Relaxed) {
                    self.close_seq = self.close_seq.wrapping_add(1);
                } else if now_ms().saturating_sub(LAST_CLOSED_MS.load(Ordering::Relaxed)) < 350 {
                    // Popup was just dismissed by clicking the tray icon; do not bounce open.
                } else {
                    self.anchor = Some((pt.x, pt.y));
                    context.show_window("main");
                }
            }
            AppMsg::TrayMenu(key) => {
                if key == Key::from("open") {
                    self.anchor = None;
                    context.show_window("main");
                } else if key == Key::from("refresh") {
                    self.refresh_seq = self.refresh_seq.wrapping_add(1);
                    context.show_window("main");
                } else if key == Key::from("import_desktop") {
                    self.import_seq = self.import_seq.wrapping_add(1);
                    context.show_window("main");
                } else if key == Key::from("open_db") {
                    let dir = storage::app_data_dir();
                    let _ = std::process::Command::new("explorer").arg(&dir).spawn();
                } else if key == Key::from("quit") {
                    context.exit();
                }
            }
            AppMsg::Quit => context.exit(),
        }
    }

    fn view(&self, input: &Self::Input, context: &ApplicationViewContext<Self>) -> ApplicationView {
        let menu = Menu::new(
            [
                MenuItem::item("open", "Mở Usage Follow"),
                MenuItem::item("refresh", "Làm mới tất cả"),
                MenuItem::item("import_desktop", "Đồng bộ từ Claude Desktop"),
                MenuItem::item("open_db", "Mở thư mục DB & Log"),
                MenuItem::separator("sep"),
                MenuItem::item("quit", "Thoát"),
            ],
            context.callback(AppMsg::TrayMenu),
        );

        let tray_icon = NotifyIcon::new(input.icon_path.clone())
            .tooltip("Usage Follow v2.8.2 (Bấm để mở popup)")
            .on_activate(context.callback(AppMsg::ToggleMain))
            .menu(menu);

        let win_input = MainWindowInput {
            services: input.clone(),
            refresh_seq: self.refresh_seq,
            import_seq: self.import_seq,
            close_seq: self.close_seq,
            anchor: self.anchor,
            on_quit: context.message(AppMsg::Quit),
        };

        ApplicationView::new()
            .notify_icon("tray", tray_icon)
            .window::<MainWindow>("main", win_input)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ActiveTab {
    Overview,
    Claude,
    Antigravity,
    Gemini,
    AiStudio,
    ChatGpt,
    History,
    Settings,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum OverviewChartMode {
    Bars,
    Line,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DeviceFilter {
    AllDevices,
    ThisDevice,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HistoryFilter {
    All,
    Claude,
    Antigravity,
    Gemini,
    AiStudio,
    ChatGpt,
}

impl HistoryFilter {
    fn as_provider(self) -> Option<&'static str> {
        match self {
            HistoryFilter::All => None,
            HistoryFilter::Claude => Some("Claude"),
            HistoryFilter::Antigravity => Some("Antigravity"),
            HistoryFilter::Gemini => Some("Gemini"),
            HistoryFilter::AiStudio => Some("AI Studio"),
            HistoryFilter::ChatGpt => Some("ChatGPT"),
        }
    }
}

#[derive(Clone)]
struct Snapshot {
    claude_accounts: Vec<ClaudeAccountState>,
    claude_code: ClaudeCodeLogSummary,
    claude_turns_5h: usize,
    claude_turns_7d: usize,
    agy: Option<AntigravityState>,
    agy_saved_accounts: Vec<AccountRecord>,
    gemini: GeminiState,
    aistudio: crate::aistudio_service::AiStudioState,
    chatgpt: crate::chatgpt_service::ChatGptState,
    updater: UpdaterState,
    sync: SyncStateSnapshot,
    notifications_enabled: bool,
    own_device_id: String,
    top_models_7d: Vec<(String, String, usize)>,
    surface_7d: Vec<(String, usize)>,
    history: Vec<UsageEvent>,
    overview_stats: OverviewStats,
}

fn read_snapshot(
    services: &SharedServices,
    history_filter: HistoryFilter,
    device_filter: DeviceFilter,
) -> Snapshot {
    let claude_accounts = services.claude.list_state();
    let claude_code = services.claude.local_code_summary();
    let agy = services.agy.state.lock().map(|s| s.clone()).ok();
    let agy_saved_accounts = services.agy.list_accounts();
    let gemini = services.gemini.list_state();
    let aistudio = services.aistudio.snapshot();
    let chatgpt = services.chatgpt.list_state();
    let updater = services.updater.snapshot();
    let sync = services.sync.snapshot();
    let notifications_enabled = services.notify.is_enabled();

    let (
        own_device_id,
        claude_turns_5h,
        claude_turns_7d,
        top_models_7d,
        surface_7d,
        history,
        overview_stats,
    ) = match services.db.lock() {
        Ok(d) => {
            let own_id = d.get_device_id();
            let dev_opt = match device_filter {
                DeviceFilter::AllDevices => None,
                DeviceFilter::ThisDevice => Some(own_id.as_str()),
            };
            let hist =
                d.query_events_filtered(history_filter.as_provider(), None, dev_opt, 150);
            let ov = compute_overview_stats(&d);
            (
                own_id,
                d.count_provider_events("Claude", 5),
                d.count_provider_events("Claude", 168),
                d.top_models_recent(168, 5),
                d.surface_breakdown_recent(168),
                hist,
                ov,
            )
        }
        Err(_) => (
            String::new(),
            0,
            0,
            Vec::new(),
            Vec::new(),
            Vec::new(),
            OverviewStats::default(),
        ),
    };

    Snapshot {
        claude_accounts,
        claude_code,
        claude_turns_5h,
        claude_turns_7d,
        agy,
        agy_saved_accounts,
        gemini,
        aistudio,
        chatgpt,
        updater,
        sync,
        notifications_enabled,
        own_device_id,
        top_models_7d,
        surface_7d,
        history,
        overview_stats,
    }
}

#[derive(Clone)]
enum WinMsg {
    TabChanged(String),
    ToggleTabDropdown,
    GoToHistory,
    SetOverviewChartMode(OverviewChartMode),
    RefreshAll,
    PollTick,
    SnapshotTick,
    ApplyPopupStyle,
    FocusCheckTick,
    CycleTheme,

    // Claude multi-account & imports
    ClaudeLabelChanged(String),
    ClaudeManualKeyChanged(String),
    ImportClaudeDesktop,
    ImportClaudeBrowser,
    SaveClaudeManual,
    ToggleClaudeAccount(String, bool),
    RemoveClaudeAccount(String),

    // Antigravity manual config, hook & Cloud Mode OAuth
    AgyPortChanged(String),
    AgyTokenChanged(String),
    SaveAgyManual,
    ClearAgyManual,
    InstallAgyHook,
    AgyCloudLabelChanged(String),
    AgyCloudTokenChanged(String),
    ImportAgyGcloud,
    LoginAgyOAuth,
    SaveAgyCloudToken,
    RemoveAgyAccount(String),

    // Gemini multi-account & companion extension
    GeminiLabelChanged(String),
    GeminiEmailChanged(String),
    GeminiApiKeyChanged(String),
    AddGeminiAccount,
    ToggleGeminiAccount(String, bool),
    RemoveGeminiAccount(String),
    OpenExtensionFolder,

    // ChatGPT OAuth
    LoginChatGpt,
    LogoutChatGpt,

    // History actions
    SetHistoryFilter(HistoryFilter),
    SetDeviceFilter(DeviceFilter),
    ExportCsv,
    OpenDbFolder,
    ClearHistory,

    // Settings, Auto-Updater, Google Drive Sync, Notifications
    OpenSettings,
    SetUpdateChannel(UpdateChannel),
    CheckForUpdates,
    InstallUpdate,
    UpdateTaskFinished(Option<(bool, String)>),
    ToggleNotifications,
    SyncClientIdChanged(String),
    SyncClientSecretChanged(String),
    SaveSyncOAuthCreds,
    LoginGoogleSync,
    LogoutGoogleSync,
    SyncNow,
    SyncDeviceNameChanged(String),
    SaveSyncDeviceName,
    ToggleSyncPrompts,
    SetSyncRetention(RetentionPolicy),
    SyncTaskFinished(Option<(bool, String)>),

    // Background completion
    ClaudeSyncFinished(Option<(bool, String)>),
    AgySyncFinished(Option<(bool, String)>),
    GeminiSyncFinished(Option<(bool, String)>),
    ChatGptSyncFinished(Option<(bool, String)>),
    AiStudioLogin,
    AiStudioLogout,
    AiStudioRefresh,
    AiStudioProjectChanged(String),
    AiStudioLimitChanged(String),
    AiStudioSaveConfig,
    AiStudioSyncFinished(Option<(bool, String)>),
}

struct MainWindow {
    services: SharedServices,
    tab: ActiveTab,
    tab_dropdown_open: bool,
    chart_mode: OverviewChartMode,
    theme: WindowTheme,
    snapshot: Snapshot,

    // Claude form state
    claude_label: String,
    claude_manual_key: String,
    claude_notice: Option<(bool, String)>,

    // Antigravity manual form, Cloud Mode OAuth & hook notice
    agy_port: String,
    agy_token: String,
    agy_cloud_label: String,
    agy_cloud_token: String,
    agy_notice: Option<(bool, String)>,

    // Gemini form state
    gemini_label: String,
    gemini_email: String,
    gemini_api_key: String,
    gemini_notice: Option<(bool, String)>,

    // Google AI Studio state
    aistudio_project: String,
    aistudio_limit: String,
    aistudio_notice: Option<(bool, String)>,
    busy_aistudio: bool,
    _bg_aistudio: Option<ComponentTask>,

    // ChatGPT state
    chatgpt_notice: Option<(bool, String)>,
    busy_chatgpt: bool,
    _bg_chatgpt: Option<ComponentTask>,

    // History state
    history_filter: HistoryFilter,
    device_filter: DeviceFilter,
    history_notice: Option<(bool, String)>,

    // Settings / Sync / Updater state
    sync_client_id: String,
    sync_client_secret: String,
    sync_device_name: String,
    settings_notice: Option<(bool, String)>,
    busy_sync: bool,
    busy_update: bool,
    _bg_sync: Option<ComponentTask>,
    _bg_update: Option<ComponentTask>,

    // Background task flags
    busy_claude: bool,
    busy_agy: bool,
    busy_gemini: bool,
    last_refresh_seq: u64,
    last_import_seq: u64,
    last_close_seq: u64,
    anchor: Option<(i32, i32)>,
    opened_at: Instant,
    popup_styled: bool,
    _poll_timer: ComponentTimer,
    _snapshot_timer: ComponentTimer,
    _style_timer: ComponentTimer,
    _focus_timer: ComponentTimer,
    _bg_claude: Option<ComponentTask>,
    _bg_agy: Option<ComponentTask>,
    _bg_gemini: Option<ComponentTask>,
}

impl Drop for MainWindow {
    fn drop(&mut self) {
        POPUP_VISIBLE.store(false, Ordering::Relaxed);
        LAST_CLOSED_MS.store(now_ms(), Ordering::Relaxed);
        self.services.sync.set_ui_visible(false);
    }
}

impl MainWindow {
    fn trigger_refresh(&mut self, context: &ComponentContext<Self>) {
        if !self.busy_claude {
            self.busy_claude = true;
            let svc = self.services.claude.clone();
            self._bg_claude = Some(context.spawn_background(move |_| {
                svc.refresh_blocking();
                WinMsg::ClaudeSyncFinished(None)
            }));
        }
        if !self.busy_agy {
            self.busy_agy = true;
            let svc = self.services.agy.clone();
            self._bg_agy = Some(context.spawn_background(move |_| {
                svc.refresh_blocking();
                WinMsg::AgySyncFinished(None)
            }));
        }
        if !self.busy_chatgpt {
            self.busy_chatgpt = true;
            let svc = self.services.chatgpt.clone();
            self._bg_chatgpt = Some(context.spawn_background(move |_| {
                svc.refresh_blocking();
                WinMsg::ChatGptSyncFinished(None)
            }));
        }
        if !self.busy_gemini {
            self.busy_gemini = true;
            let svc = self.services.gemini.clone();
            self._bg_gemini = Some(context.spawn_background(move |_| {
                svc.refresh_blocking();
                WinMsg::GeminiSyncFinished(None)
            }));
        }
    }

    fn trigger_import_desktop(&mut self, context: &ComponentContext<Self>) {
        self.busy_claude = true;
        self.claude_notice = None;
        let svc = self.services.claude.clone();
        let label = self.claude_label.trim().to_string();
        self._bg_claude = Some(context.spawn_background(move |_| match import_session_key() {
            Ok(key) => {
                let effective_label = if label.is_empty() {
                    "Claude Desktop".to_string()
                } else {
                    label
                };
                match svc.add_account(&effective_label, &key) {
                    Ok(()) => {
                        svc.refresh_blocking();
                        WinMsg::ClaudeSyncFinished(Some((
                            false,
                            format!("Đã thêm và đồng bộ tài khoản '{effective_label}'."),
                        )))
                    }
                    Err(e) => WinMsg::ClaudeSyncFinished(Some((true, e))),
                }
            }
            Err(e) => WinMsg::ClaudeSyncFinished(Some((true, e))),
        }));
    }

    fn trigger_import_browser(&mut self, context: &ComponentContext<Self>) {
        self.busy_claude = true;
        self.claude_notice = None;
        let svc = self.services.claude.clone();
        let label = self.claude_label.trim().to_string();
        self._bg_claude =
            Some(
                context.spawn_background(move |_| match import_session_key_from_browser() {
                    Ok(key) => {
                        let effective_label = if label.is_empty() {
                            "Claude Browser".to_string()
                        } else {
                            label
                        };
                        match svc.add_account(&effective_label, &key) {
                            Ok(()) => {
                                svc.refresh_blocking();
                                WinMsg::ClaudeSyncFinished(Some((
                                    false,
                                    format!("Đã thêm và đồng bộ tài khoản '{effective_label}'."),
                                )))
                            }
                            Err(e) => WinMsg::ClaudeSyncFinished(Some((true, e))),
                        }
                    }
                    Err(e) => WinMsg::ClaudeSyncFinished(Some((true, e))),
                }),
            );
    }

    fn reload_snapshot(&mut self) {
        self.snapshot = read_snapshot(&self.services, self.history_filter, self.device_filter);
    }
}

impl Component for MainWindow {
    type Input = MainWindowInput;
    type Message = WinMsg;

    fn create(input: &Self::Input, context: &ComponentContext<Self>) -> Self {
        POPUP_VISIBLE.store(true, Ordering::Relaxed);
        input.services.sync.set_ui_visible(true);
        let timer = context.set_timeout(Duration::from_secs(60), WinMsg::PollTick);
        let snap_timer = context.set_timeout(Duration::from_secs(2), WinMsg::SnapshotTick);
        let style_timer = context.set_timeout(Duration::from_millis(25), WinMsg::ApplyPopupStyle);
        let focus_timer = context.set_timeout(Duration::from_millis(180), WinMsg::FocusCheckTick);
        let snapshot = read_snapshot(&input.services, HistoryFilter::All, DeviceFilter::AllDevices);
        let saved_client_id = input.services.sync.get_saved_client_id();
        let saved_device_name = snapshot.sync.device_name.clone();
        let saved_aistudio_project = snapshot.aistudio.project_id.clone();
        let saved_aistudio_limit = snapshot.aistudio.daily_limit.to_string();

        Self {
            services: input.services.clone(),
            tab: ActiveTab::Overview,
            tab_dropdown_open: false,
            chart_mode: OverviewChartMode::Bars,
            theme: WindowTheme::System,
            snapshot,
            claude_label: String::new(),
            claude_manual_key: String::new(),
            claude_notice: None,
            agy_port: String::new(),
            agy_token: String::new(),
            agy_cloud_label: String::new(),
            agy_cloud_token: String::new(),
            agy_notice: None,
            gemini_label: String::new(),
            gemini_email: String::new(),
            gemini_api_key: String::new(),
            gemini_notice: None,
            aistudio_project: saved_aistudio_project,
            aistudio_limit: saved_aistudio_limit,
            aistudio_notice: None,
            busy_aistudio: false,
            _bg_aistudio: None,
            chatgpt_notice: None,
            busy_chatgpt: false,
            _bg_chatgpt: None,
            history_filter: HistoryFilter::All,
            device_filter: DeviceFilter::AllDevices,
            history_notice: None,
            sync_client_id: saved_client_id,
            sync_client_secret: String::new(),
            sync_device_name: saved_device_name,
            settings_notice: None,
            busy_sync: false,
            busy_update: false,
            _bg_sync: None,
            _bg_update: None,
            busy_claude: false,
            busy_agy: false,
            busy_gemini: false,
            last_refresh_seq: input.refresh_seq,
            last_import_seq: input.import_seq,
            last_close_seq: input.close_seq,
            anchor: input.anchor,
            opened_at: Instant::now(),
            popup_styled: false,
            _poll_timer: timer,
            _snapshot_timer: snap_timer,
            _style_timer: style_timer,
            _focus_timer: focus_timer,
            _bg_claude: None,
            _bg_agy: None,
            _bg_gemini: None,
        }
    }

    fn input_changed(&mut self, input: &Self::Input, context: &ComponentContext<Self>) {
        if input.close_seq != self.last_close_seq {
            self.last_close_seq = input.close_seq;
            POPUP_VISIBLE.store(false, Ordering::Relaxed);
            LAST_CLOSED_MS.store(now_ms(), Ordering::Relaxed);
            let _ = context.close_window();
            return;
        }
        if input.refresh_seq != self.last_refresh_seq {
            self.last_refresh_seq = input.refresh_seq;
            self.trigger_refresh(context);
        }
        if input.import_seq != self.last_import_seq {
            self.last_import_seq = input.import_seq;
            self.trigger_import_desktop(context);
        }
    }

    fn update(&mut self, message: Self::Message, context: &ComponentContext<Self>) {
        match message {
            WinMsg::TabChanged(label) => {
                self.tab_dropdown_open = false;
                if label.starts_with("Claude") {
                    self.tab = ActiveTab::Claude;
                } else if label.starts_with("Antigravity") {
                    self.tab = ActiveTab::Antigravity;
                } else if label.starts_with("Gemini") {
                    self.tab = ActiveTab::Gemini;
                } else if label.starts_with("AI Studio") {
                    self.tab = ActiveTab::AiStudio;
                } else if label.starts_with("ChatGPT") {
                    self.tab = ActiveTab::ChatGpt;
                } else if label.starts_with("Lịch sử") {
                    self.tab = ActiveTab::History;
                } else if label.starts_with("Tổng quan") {
                    self.tab = ActiveTab::Overview;
                }
            }
            WinMsg::ToggleTabDropdown => {
                self.tab_dropdown_open = !self.tab_dropdown_open;
            }
            WinMsg::GoToHistory => {
                self.tab = ActiveTab::History;
            }
            WinMsg::SetOverviewChartMode(mode) => {
                self.chart_mode = mode;
            }
            WinMsg::RefreshAll => {
                self.trigger_refresh(context);
            }
            WinMsg::PollTick => {
                self._poll_timer = context.set_timeout(Duration::from_secs(60), WinMsg::PollTick);
                self.trigger_refresh(context);
            }
            WinMsg::SnapshotTick => {
                self._snapshot_timer =
                    context.set_timeout(Duration::from_secs(2), WinMsg::SnapshotTick);
                self.reload_snapshot();
            }
            WinMsg::ApplyPopupStyle => {
                if !self.popup_styled {
                    if apply_tray_popup_style(self.anchor) {
                        self.popup_styled = true;
                    } else if self.opened_at.elapsed() < Duration::from_secs(2) {
                        self._style_timer = context
                            .set_timeout(Duration::from_millis(30), WinMsg::ApplyPopupStyle);
                    }
                }
            }
            WinMsg::FocusCheckTick => {
                if self.opened_at.elapsed() >= Duration::from_millis(450)
                    && foreground_is_other_process()
                {
                    POPUP_VISIBLE.store(false, Ordering::Relaxed);
                    LAST_CLOSED_MS.store(now_ms(), Ordering::Relaxed);
                    let _ = context.close_window();
                    return;
                }
                self._focus_timer =
                    context.set_timeout(Duration::from_millis(150), WinMsg::FocusCheckTick);
            }
            WinMsg::CycleTheme => {
                self.theme = match self.theme {
                    WindowTheme::System => WindowTheme::Light,
                    WindowTheme::Light => WindowTheme::Dark,
                    WindowTheme::Dark => WindowTheme::System,
                };
            }
            WinMsg::ClaudeLabelChanged(v) => self.claude_label = v,
            WinMsg::ClaudeManualKeyChanged(v) => self.claude_manual_key = v,
            WinMsg::ImportClaudeDesktop => {
                self.trigger_import_desktop(context);
            }
            WinMsg::ImportClaudeBrowser => {
                self.trigger_import_browser(context);
            }
            WinMsg::SaveClaudeManual => {
                let key = self.claude_manual_key.trim().to_string();
                let label = self.claude_label.trim().to_string();
                if key.is_empty() {
                    self.claude_notice = Some((true, "Vui lòng nhập sessionKey Claude.".to_string()));
                } else {
                    self.claude_manual_key.clear();
                    self.claude_label.clear();
                    self.busy_claude = true;
                    self.claude_notice = None;
                    let svc = self.services.claude.clone();
                    let effective_label = if label.is_empty() {
                        "Claude".to_string()
                    } else {
                        label
                    };
                    self._bg_claude = Some(context.spawn_background(move |_| {
                        match svc.add_account(&effective_label, &key) {
                            Ok(()) => {
                                svc.refresh_blocking();
                                WinMsg::ClaudeSyncFinished(Some((
                                    false,
                                    format!("Đã lưu tài khoản '{effective_label}'."),
                                )))
                            }
                            Err(e) => WinMsg::ClaudeSyncFinished(Some((true, e))),
                        }
                    }));
                }
            }
            WinMsg::ToggleClaudeAccount(id, enabled) => {
                self.services.claude.toggle_account(&id, enabled);
                if enabled {
                    self.trigger_refresh(context);
                }
                self.reload_snapshot();
            }
            WinMsg::RemoveClaudeAccount(id) => {
                self.services.claude.remove_account(&id);
                self.reload_snapshot();
            }
            WinMsg::AgyPortChanged(v) => self.agy_port = v,
            WinMsg::AgyTokenChanged(v) => self.agy_token = v,
            WinMsg::SaveAgyManual => {
                let p = self.agy_port.trim().to_string();
                let t = self.agy_token.trim().to_string();
                if !p.is_empty() && !t.is_empty() {
                    self.busy_agy = true;
                    let svc = self.services.agy.clone();
                    self._bg_agy = Some(context.spawn_background(move |_| {
                        svc.save_manual_config(&p, &t);
                        svc.refresh_blocking();
                        WinMsg::AgySyncFinished(None)
                    }));
                }
            }
            WinMsg::ClearAgyManual => {
                self.busy_agy = true;
                let svc = self.services.agy.clone();
                self._bg_agy = Some(context.spawn_background(move |_| {
                    svc.clear_manual_config();
                    svc.refresh_blocking();
                    WinMsg::AgySyncFinished(None)
                }));
            }
            WinMsg::InstallAgyHook => {
                match self.services.agy.install_antigravity_hook() {
                    Ok(path) => {
                        self.agy_notice = Some((
                            false,
                            format!(
                                "Đã cài Hook Antigravity 2.0 tại: {}",
                                path.to_string_lossy()
                            ),
                        ));
                    }
                    Err(e) => {
                        self.agy_notice = Some((true, format!("Lỗi cài Hook Antigravity: {e}")));
                    }
                }
            }
            WinMsg::AgyCloudLabelChanged(v) => self.agy_cloud_label = v,
            WinMsg::AgyCloudTokenChanged(v) => self.agy_cloud_token = v,
            WinMsg::ImportAgyGcloud => {
                let label = self.agy_cloud_label.trim().to_string();
                let effective_label = if label.is_empty() {
                    "Antigravity Cloud (gcloud)".to_string()
                } else {
                    label
                };
                self.busy_agy = true;
                self.agy_notice = None;
                let svc = self.services.agy.clone();
                self._bg_agy = Some(context.spawn_background(move |_| {
                    match svc.import_gcloud_token(&effective_label) {
                        Ok(()) => {
                            svc.refresh_blocking();
                            WinMsg::AgySyncFinished(Some((
                                false,
                                format!("Đã import OAuth token từ gcloud cho '{effective_label}'."),
                            )))
                        }
                        Err(e) => WinMsg::AgySyncFinished(Some((true, e))),
                    }
                }));
            }
            WinMsg::LoginAgyOAuth => {
                let label = self.agy_cloud_label.trim().to_string();
                self.agy_notice = Some((
                    false,
                    "Đang mở trình duyệt đăng nhập Google... hãy bấm Đồng ý (tối đa 3 phút).".to_string(),
                ));
                let svc = self.services.agy.clone();
                std::thread::spawn(move || {
                    if svc.import_oauth_login(&label).is_ok() {
                        svc.refresh_blocking();
                    }
                });
            }
            WinMsg::SaveAgyCloudToken => {
                let token = self.agy_cloud_token.trim().to_string();
                let label = self.agy_cloud_label.trim().to_string();
                if token.is_empty() {
                    self.agy_notice =
                        Some((true, "Vui lòng nhập OAuth Bearer token cho Antigravity.".to_string()));
                } else {
                    let effective_label = if label.is_empty() {
                        "Antigravity Cloud".to_string()
                    } else {
                        label
                    };
                    self.agy_cloud_token.clear();
                    self.agy_cloud_label.clear();
                    self.busy_agy = true;
                    self.agy_notice = None;
                    let svc = self.services.agy.clone();
                    self._bg_agy = Some(context.spawn_background(move |_| {
                        match svc.add_cloud_account_token(&effective_label, &token) {
                            Ok(()) => {
                                svc.refresh_blocking();
                                WinMsg::AgySyncFinished(Some((
                                    false,
                                    format!("Đã lưu Cloud account '{effective_label}'."),
                                )))
                            }
                            Err(e) => WinMsg::AgySyncFinished(Some((true, e))),
                        }
                    }));
                }
            }
            WinMsg::RemoveAgyAccount(id) => {
                self.services.agy.remove_account(&id);
                self.agy_notice = Some((false, "Đã xoá tài khoản Antigravity đã lưu.".to_string()));
                self.reload_snapshot();
            }
            WinMsg::LoginChatGpt => {
                self.chatgpt_notice = Some((
                    false,
                    "Đang mở trình duyệt đăng nhập ChatGPT... hãy đăng nhập và bấm Continue (tối đa 3 phút).".to_string(),
                ));
                let svc = self.services.chatgpt.clone();
                std::thread::spawn(move || {
                    if svc.login().is_ok() {
                        svc.refresh_blocking();
                    }
                });
            }
            WinMsg::LogoutChatGpt => {
                self.services.chatgpt.logout();
                self.chatgpt_notice = Some((false, "Đã đăng xuất ChatGPT.".to_string()));
                self.reload_snapshot();
            }
            WinMsg::ChatGptSyncFinished(notice) => {
                self.busy_chatgpt = false;
                if let Some(n) = notice {
                    self.chatgpt_notice = Some(n);
                }
                self.reload_snapshot();
            }
            WinMsg::GeminiLabelChanged(v) => self.gemini_label = v,
            WinMsg::GeminiEmailChanged(v) => self.gemini_email = v,
            WinMsg::GeminiApiKeyChanged(v) => self.gemini_api_key = v,
            WinMsg::AiStudioProjectChanged(v) => self.aistudio_project = v,
            WinMsg::AiStudioLimitChanged(v) => self.aistudio_limit = v,
            WinMsg::AiStudioSaveConfig => {
                let pid = self.aistudio_project.trim().to_string();
                let lim = self.aistudio_limit.trim().parse::<i64>().ok();
                self.services.aistudio.set_config(&pid, lim);
                let svc = self.services.aistudio.clone();
                self.busy_aistudio = true;
                self._bg_aistudio = Some(context.spawn_background(move |_| {
                    svc.refresh_blocking();
                    WinMsg::AiStudioSyncFinished(Some((
                        false,
                        "Đã lưu cấu hình Google AI Studio.".to_string(),
                    )))
                }));
            }
            WinMsg::AiStudioLogin => {
                if !self.busy_aistudio {
                    self.busy_aistudio = true;
                    self.aistudio_notice = None;
                    let svc = self.services.aistudio.clone();
                    self._bg_aistudio = Some(context.spawn_background(move |_| {
                        match svc.login_google_cloud_blocking() {
                            Ok(()) => WinMsg::AiStudioSyncFinished(Some((
                                false,
                                "Đã kết nối Google Cloud cho AI Studio.".to_string(),
                            ))),
                            Err(e) => WinMsg::AiStudioSyncFinished(Some((true, e))),
                        }
                    }));
                }
            }
            WinMsg::AiStudioLogout => {
                self.services.aistudio.logout();
                self.aistudio_notice = Some((false, "Đã ngắt kết nối Google Cloud.".to_string()));
                self.reload_snapshot();
            }
            WinMsg::AiStudioRefresh => {
                if !self.busy_aistudio {
                    self.busy_aistudio = true;
                    let svc = self.services.aistudio.clone();
                    self._bg_aistudio = Some(context.spawn_background(move |_| {
                        svc.refresh_blocking();
                        WinMsg::AiStudioSyncFinished(None)
                    }));
                }
            }
            WinMsg::AiStudioSyncFinished(notice) => {
                self.busy_aistudio = false;
                self._bg_aistudio = None;
                if let Some(n) = notice {
                    self.aistudio_notice = Some(n);
                }
                self.reload_snapshot();
                if self.aistudio_project.is_empty() && !self.snapshot.aistudio.project_id.is_empty() {
                    self.aistudio_project = self.snapshot.aistudio.project_id.clone();
                }
            }
            WinMsg::AddGeminiAccount => {
                let label = self.gemini_label.trim().to_string();
                let email = self.gemini_email.trim().to_string();
                let api_key = self.gemini_api_key.trim().to_string();
                let effective_label = if label.is_empty() {
                    "Gemini".to_string()
                } else {
                    label
                };
                self.gemini_label.clear();
                self.gemini_email.clear();
                self.gemini_api_key.clear();
                self.busy_gemini = true;
                self.gemini_notice = None;
                let svc = self.services.gemini.clone();
                self._bg_gemini = Some(context.spawn_background(move |_| {
                    let email_opt = if email.is_empty() {
                        None
                    } else {
                        Some(email.as_str())
                    };
                    let key_opt = if api_key.is_empty() {
                        None
                    } else {
                        Some(api_key.as_str())
                    };
                    match svc.add_account(&effective_label, email_opt, key_opt) {
                        Ok(()) => {
                            svc.refresh_blocking();
                            WinMsg::GeminiSyncFinished(Some((
                                false,
                                format!("Đã thêm tài khoản Gemini '{effective_label}'."),
                            )))
                        }
                        Err(e) => WinMsg::GeminiSyncFinished(Some((true, e))),
                    }
                }));
            }
            WinMsg::ToggleGeminiAccount(id, enabled) => {
                self.services.gemini.toggle_account(&id, enabled);
                if enabled {
                    self.trigger_refresh(context);
                }
                self.reload_snapshot();
            }
            WinMsg::RemoveGeminiAccount(id) => {
                self.services.gemini.remove_account(&id);
                self.reload_snapshot();
            }
            WinMsg::OpenExtensionFolder => {
                match crate::updater::open_extension_folder() {
                    Ok(target) => {
                        self.gemini_notice = Some((
                            false,
                            format!("Đã mở thư mục Extension: {}", target.to_string_lossy()),
                        ));
                    }
                    Err(e) => {
                        self.gemini_notice = Some((true, e));
                    }
                }
            }
            WinMsg::SetHistoryFilter(f) => {
                self.history_filter = f;
                self.reload_snapshot();
            }
            WinMsg::SetDeviceFilter(df) => {
                self.device_filter = df;
                self.reload_snapshot();
            }
            WinMsg::OpenSettings => {
                if self.tab == ActiveTab::Settings {
                    self.tab = ActiveTab::Overview;
                } else {
                    self.tab = ActiveTab::Settings;
                }
            }
            WinMsg::SetUpdateChannel(ch) => {
                self.services.updater.set_channel(ch);
                self.settings_notice = Some((
                    false,
                    format!(
                        "Đã chuyển kênh cập nhật sang {}.",
                        if ch == UpdateChannel::Beta {
                            "Beta"
                        } else {
                            "Stable"
                        }
                    ),
                ));
                self.reload_snapshot();
            }
            WinMsg::CheckForUpdates => {
                if !self.busy_update {
                    self.busy_update = true;
                    self.settings_notice = None;
                    let svc = self.services.updater.clone();
                    self._bg_update = Some(context.spawn_background(move |_| {
                        svc.check_for_updates_blocking(true);
                        WinMsg::UpdateTaskFinished(None)
                    }));
                }
            }
            WinMsg::InstallUpdate => {
                if !self.busy_update {
                    self.busy_update = true;
                    self.settings_notice = Some((
                        false,
                        "Đang tải và xác thực SHA-256 bản cập nhật...".to_string(),
                    ));
                    let svc = self.services.updater.clone();
                    self._bg_update = Some(context.spawn_background(move |_| {
                        match svc.download_and_install_blocking() {
                            Ok(msg) => WinMsg::UpdateTaskFinished(Some((false, msg))),
                            Err(e) => WinMsg::UpdateTaskFinished(Some((true, e))),
                        }
                    }));
                }
            }
            WinMsg::UpdateTaskFinished(notice) => {
                self.busy_update = false;
                if let Some(n) = notice {
                    self.settings_notice = Some(n);
                }
                self.reload_snapshot();
            }
            WinMsg::ToggleNotifications => {
                let next = !self.services.notify.is_enabled();
                self.services.notify.set_enabled(next);
                self.settings_notice = Some((
                    false,
                    if next {
                        "Đã bật thông báo hệ thống (80% / 95% / Reset).".to_string()
                    } else {
                        "Đã tắt thông báo hệ thống.".to_string()
                    },
                ));
                self.reload_snapshot();
            }
            WinMsg::SyncClientIdChanged(v) => self.sync_client_id = v,
            WinMsg::SyncClientSecretChanged(v) => self.sync_client_secret = v,
            WinMsg::SaveSyncOAuthCreds => {
                match self
                    .services
                    .sync
                    .save_oauth_credentials(&self.sync_client_id, &self.sync_client_secret)
                {
                    Ok(()) => {
                        self.sync_client_secret.clear();
                        self.settings_notice = Some((
                            false,
                            "Đã lưu Google OAuth Client ID/Secret (mã hóa DPAPI).".to_string(),
                        ));
                    }
                    Err(e) => {
                        self.settings_notice = Some((true, e));
                    }
                }
                self.reload_snapshot();
            }
            WinMsg::LoginGoogleSync => {
                self.settings_notice = Some((
                    false,
                    "Đang mở trình duyệt đăng nhập Google Drive Sync (tối đa 3 phút)...".to_string(),
                ));
                let svc = self.services.sync.clone();
                std::thread::spawn(move || {
                    let _ = svc.login_blocking();
                });
            }
            WinMsg::LogoutGoogleSync => {
                self.services.sync.logout();
                self.settings_notice =
                    Some((false, "Đã đăng xuất khỏi Google Drive Sync.".to_string()));
                self.reload_snapshot();
            }
            WinMsg::SyncNow => {
                if !self.busy_sync {
                    self.busy_sync = true;
                    let svc = self.services.sync.clone();
                    self._bg_sync = Some(context.spawn_background(move |_| {
                        match svc.sync_now_blocking() {
                            Ok(msg) => WinMsg::SyncTaskFinished(Some((false, msg))),
                            Err(e) => WinMsg::SyncTaskFinished(Some((true, e))),
                        }
                    }));
                }
            }
            WinMsg::SyncDeviceNameChanged(v) => self.sync_device_name = v,
            WinMsg::SaveSyncDeviceName => {
                let name = self.sync_device_name.trim().to_string();
                if !name.is_empty() {
                    self.services.sync.set_device_name(&name);
                    self.settings_notice =
                        Some((false, format!("Đã đổi tên thiết bị thành '{name}'.")));
                    self.reload_snapshot();
                }
            }
            WinMsg::ToggleSyncPrompts => {
                let next = !self.snapshot.sync.sync_prompts;
                self.services.sync.set_sync_prompts(next);
                self.reload_snapshot();
            }
            WinMsg::SetSyncRetention(policy) => {
                self.services.sync.set_retention(policy);
                self.settings_notice = Some((
                    false,
                    format!("Đã đặt thời gian lưu trữ: {}.", policy.as_str()),
                ));
                self.reload_snapshot();
            }
            WinMsg::SyncTaskFinished(notice) => {
                self.busy_sync = false;
                if let Some(n) = notice {
                    self.settings_notice = Some(n);
                }
                self.reload_snapshot();
            }
            WinMsg::ExportCsv => {
                let res = self
                    .services
                    .db
                    .lock()
                    .map_err(|_| "Không thể truy cập cơ sở dữ liệu.".to_string())
                    .and_then(|d| d.export_csv());
                match res {
                    Ok(path) => {
                        self.history_notice = Some((
                            false,
                            format!("Đã xuất CSV: {}", path.to_string_lossy()),
                        ));
                    }
                    Err(e) => {
                        self.history_notice = Some((true, format!("Lỗi xuất CSV: {e}")));
                    }
                }
            }
            WinMsg::OpenDbFolder => {
                if let Ok(db) = self.services.db.lock() {
                    db.open_db_folder();
                }
            }
            WinMsg::ClearHistory => {
                if let Ok(db) = self.services.db.lock() {
                    db.clear_events();
                }
                self.history_notice = Some((false, "Đã xoá toàn bộ lịch sử tiêu thụ.".to_string()));
                self.reload_snapshot();
            }
            WinMsg::ClaudeSyncFinished(notice) => {
                self.busy_claude = false;
                if let Some(n) = notice {
                    if !n.0 {
                        self.claude_label.clear();
                    }
                    self.claude_notice = Some(n);
                }
                self.reload_snapshot();
            }
            WinMsg::AgySyncFinished(notice) => {
                self.busy_agy = false;
                if let Some(n) = notice {
                    if !n.0 {
                        self.agy_cloud_label.clear();
                    }
                    self.agy_notice = Some(n);
                }
                self.reload_snapshot();
            }
            WinMsg::GeminiSyncFinished(notice) => {
                self.busy_gemini = false;
                if let Some(n) = notice {
                    self.gemini_notice = Some(n);
                }
                self.reload_snapshot();
            }
        }
    }

    fn view(&self, input: &Self::Input, context: &mut ViewContext<Self>) -> View {
        let (init_x, init_y) = compute_popup_pos(
            self.anchor,
            POPUP_WIDTH_DIP as i32,
            POPUP_HEIGHT_DIP as i32,
        );
        context.window_title(POPUP_TITLE);
        context.window_visuals(
            WindowVisuals::new()
                .backdrop(SystemBackdrop::Acrylic)
                .client_size(POPUP_WIDTH_DIP, POPUP_HEIGHT_DIP)
                .initial_position(ScreenPoint {
                    x: init_x,
                    y: init_y,
                })
                .always_on_top(true)
                .minimizable(false)
                .maximizable(false)
                .theme(self.theme)
                .icon(self.services.icon_path.to_string_lossy().as_ref()),
        );

        let is_loading = self.busy_claude
            || self.busy_agy
            || self.busy_gemini
            || self.busy_chatgpt
            || self.busy_sync
            || self.busy_update
            || self.snapshot.sync.syncing
            || self.snapshot.updater.checking
            || self.snapshot.updater.downloading;
        let theme_label = match self.theme {
            WindowTheme::System => "Hệ thống",
            WindowTheme::Light => "Sáng",
            WindowTheme::Dark => "Tối",
        };

        // Header
        let header = Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .column_spacing(8.0)
            .children((
                StackPanel::new()
                    .orientation(Orientation::Horizontal)
                    .spacing(8.0)
                    .vertical_alignment(VerticalAlignment::Center)
                    .children((
                        TextBlock::new()
                            .text("Usage Follow")
                            .font_size(18.0)
                            .font_weight(FontWeight::SEMI_BOLD),
                        TextBlock::new()
                            .text(&format!("v{CURRENT_VERSION}"))
                            .font_size(11.0)
                            .foreground(Color::rgb(120, 125, 135))
                            .vertical_alignment(VerticalAlignment::Center),
                    )),
                StackPanel::new()
                    .grid_column(1)
                    .orientation(Orientation::Horizontal)
                    .spacing(6.0)
                    .vertical_alignment(VerticalAlignment::Center)
                    .children((
                        ProgressRing::new()
                            .is_active(is_loading)
                            .width(18.0)
                            .height(18.0),
                        Button::new()
                            .content("Làm mới")
                            .on_click(context.message(WinMsg::RefreshAll)),
                        filter_pill(
                            Button::new()
                                .content("Cài đặt")
                                .on_click(context.message(WinMsg::OpenSettings)),
                            self.tab == ActiveTab::Settings,
                        ),
                        Button::new()
                            .content(theme_label)
                            .on_click(context.message(WinMsg::CycleTheme)),
                    )),
            ));

        // Tab labels with 2-decimal live percentages
        let claude_max = self
            .snapshot
            .claude_accounts
            .iter()
            .filter(|a| a.enabled)
            .filter_map(|a| a.max_used_percent())
            .fold(None, |acc: Option<f64>, v| Some(acc.map_or(v, |m| m.max(v))));
        let claude_tab_label = match claude_max {
            Some(p) => format!("Claude ({p:.2}%)"),
            None => "Claude".to_string(),
        };

        let agy_tab_label = match self.snapshot.agy.as_ref() {
            Some(agy) if agy.connected => match agy.max_used_percent() {
                Some(p) => format!("Antigravity ({p:.2}%)"),
                None => "Antigravity".to_string(),
            },
            _ => "Antigravity".to_string(),
        };

        let nav_bar: View = if self.tab == ActiveTab::Settings {
            Grid::new()
                .grid_row(1)
                .columns([GridLength::Auto, GridLength::STAR])
                .column_spacing(10.0)
                .children((
                    Button::new()
                        .content("← Quay lại")
                        .on_click(context.message(WinMsg::TabChanged("Tổng quan".to_string()))),
                    TextBlock::new()
                        .grid_column(1)
                        .text("Cài đặt ứng dụng")
                        .font_size(14.0)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .vertical_alignment(VerticalAlignment::Center),
                ))
                .into()
        } else {
            let _ = (&claude_tab_label, &agy_tab_label);
            let is_ai_tab = matches!(
                self.tab,
                ActiveTab::Claude
                    | ActiveTab::Antigravity
                    | ActiveTab::Gemini
                    | ActiveTab::AiStudio
                    | ActiveTab::ChatGpt
            );
            let (ai_icon, ai_label): (View, &str) = match self.tab {
                ActiveTab::Claude => (provider_logo_view("Claude", 15.0), "Claude"),
                ActiveTab::Antigravity => (provider_logo_view("Antigravity", 15.0), "Antigravity"),
                ActiveTab::Gemini => (provider_logo_view("Gemini", 15.0), "Gemini"),
                ActiveTab::AiStudio => (provider_logo_view("AI Studio", 15.0), "AI Studio"),
                ActiveTab::ChatGpt => (provider_logo_view("ChatGPT", 15.0), "ChatGPT"),
                _ => (SymbolIcon::new().symbol(Symbol::AllApps).into(), "Công cụ AI"),
            };

            let overview_btn = Border::new().grid_column(0).content(tab_item_button(
                SymbolIcon::new().symbol(Symbol::AllApps).into(),
                "Tổng quan",
                self.tab == ActiveTab::Overview,
                context.message(WinMsg::TabChanged("Tổng quan".to_string())),
            ));

            let ai_trigger = Border::new().grid_column(1).content(
                filter_pill(
                    Button::new()
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .horizontal_content_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::ToggleTabDropdown))
                        .content(
                            Grid::new()
                                .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                                .column_spacing(6.0)
                                .children((
                                    Border::new().grid_column(0).content(ai_icon),
                                    TextBlock::new()
                                        .grid_column(1)
                                        .text(ai_label)
                                        .font_size(12.5)
                                        .font_weight(if is_ai_tab {
                                            FontWeight::SEMI_BOLD
                                        } else {
                                            FontWeight::NORMAL
                                        })
                                        .vertical_alignment(VerticalAlignment::Center),
                                    TextBlock::new()
                                        .grid_column(2)
                                        .text(if self.tab_dropdown_open { "▴" } else { "▾" })
                                        .font_size(11.0)
                                        .foreground(Color::rgb(130, 135, 145))
                                        .vertical_alignment(VerticalAlignment::Center),
                                )),
                        ),
                    is_ai_tab || self.tab_dropdown_open,
                ),
            );

            let history_btn = Border::new().grid_column(2).content(tab_item_button(
                SymbolIcon::new().symbol(Symbol::Clock).into(),
                "Lịch sử",
                self.tab == ActiveTab::History,
                context.message(WinMsg::TabChanged("Lịch sử".to_string())),
            ));

            let top_row = Grid::new()
                .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                .column_spacing(6.0)
                .children((overview_btn, ai_trigger, history_btn));

            let mut nav_stack: Vec<View> = vec![top_row.into()];
            if self.tab_dropdown_open {
                let items: Vec<(View, &str, ActiveTab)> = vec![
                    (provider_logo_view("Claude", 16.0), "Claude", ActiveTab::Claude),
                    (provider_logo_view("Antigravity", 16.0), "Antigravity", ActiveTab::Antigravity),
                    (provider_logo_view("Gemini", 16.0), "Gemini", ActiveTab::Gemini),
                    (provider_logo_view("AI Studio", 16.0), "AI Studio", ActiveTab::AiStudio),
                    (provider_logo_view("ChatGPT", 16.0), "ChatGPT", ActiveTab::ChatGpt),
                ];
                let rows: Vec<View> = items
                    .into_iter()
                    .map(|(icon, label, kind)| {
                        let active = self.tab == kind;
                        let lbl = label.to_string();
                        Button::new()
                            .horizontal_alignment(HorizontalAlignment::Stretch)
                            .horizontal_content_alignment(HorizontalAlignment::Stretch)
                            .on_click(context.message(WinMsg::TabChanged(lbl)))
                            .content(
                                Grid::new()
                                    .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                                    .column_spacing(10.0)
                                    .children((
                                        Border::new().grid_column(0).content(icon),
                                        TextBlock::new()
                                            .grid_column(1)
                                            .text(label)
                                            .font_size(12.5)
                                            .font_weight(if active {
                                                FontWeight::SEMI_BOLD
                                            } else {
                                                FontWeight::NORMAL
                                            })
                                            .vertical_alignment(VerticalAlignment::Center),
                                        TextBlock::new()
                                            .grid_column(2)
                                            .text(if active { "✓" } else { "" })
                                            .font_size(12.0)
                                            .foreground(Color::rgb(59, 130, 246))
                                            .vertical_alignment(VerticalAlignment::Center),
                                    )),
                            )
                            .into()
                    })
                    .collect();
                nav_stack.push(card_border(StackPanel::new().spacing(4.0).children(rows)));
            }

            StackPanel::new()
                .grid_row(1)
                .spacing(6.0)
                .children(nav_stack)
                .into()
        };

        let mut sections: Vec<View> = Vec::new();

        // Compact update banner when a newer version is available (hidden on Settings tab since full panel is shown there)
        if self.tab != ActiveTab::Settings {
            if let Some(ref manifest) = self.snapshot.updater.available {
                sections.push(
                    Border::new()
                        .corner_radius(8.0)
                        .border_thickness(Thickness::uniform(1.0))
                        .border_brush(Color::rgb(59, 130, 246))
                        .background(Color::argb(28, 59, 130, 246))
                        .padding(Thickness::new(10.0, 8.0, 10.0, 8.0))
                        .content(
                            Grid::new()
                                .columns([GridLength::STAR, GridLength::Auto])
                                .column_spacing(8.0)
                                .children((
                                    TextBlock::new()
                                        .text(&format!(
                                            "Có bản mới v{} sẵn sàng cập nhật",
                                            manifest.version
                                        ))
                                        .font_size(12.0)
                                        .font_weight(FontWeight::SEMI_BOLD)
                                        .vertical_alignment(VerticalAlignment::Center),
                                    Button::new()
                                        .grid_column(1)
                                        .content("Xem & Cập nhật")
                                        .on_click(context.message(WinMsg::OpenSettings)),
                                )),
                        )
                        .into(),
                );
            }
        }

        let tab_sections: Vec<View> = match self.tab {
            ActiveTab::Overview => self.build_overview_sections(context),
            ActiveTab::Claude => self.build_claude_sections(context),
            ActiveTab::Antigravity => self.build_agy_sections(context),
            ActiveTab::Gemini => self.build_gemini_sections(context),
            ActiveTab::AiStudio => self.build_aistudio_sections(context),
            ActiveTab::ChatGpt => self.build_chatgpt_sections(context),
            ActiveTab::History => self.build_history_sections(context),
            ActiveTab::Settings => self.build_settings_sections(context),
        };
        sections.extend(tab_sections);

        let body = ScrollViewer::new()
            .grid_row(2)
            .vertical_scroll_bar_visibility(ScrollBarVisibility::Auto)
            .content(
                StackPanel::new()
                    .spacing(10.0)
                    .margin(Thickness::new(0.0, 2.0, 4.0, 4.0))
                    .children(sections),
            );

        // Footer
        let latest_claude_time = self
            .snapshot
            .claude_accounts
            .iter()
            .filter_map(|a| a.last_updated)
            .max()
            .map(|t| t.format("%H:%M:%S").to_string());
        let latest_agy_time = self
            .snapshot
            .agy
            .as_ref()
            .and_then(|a| a.last_updated)
            .map(|t| t.format("%H:%M:%S").to_string());
        let latest_gemini_time = self
            .snapshot
            .gemini
            .last_updated
            .map(|t| t.format("%H:%M:%S").to_string());

        let updated_str = latest_claude_time
            .or(latest_agy_time)
            .or(latest_gemini_time)
            .map(|t| format!("Cập nhật lúc {t}"))
            .unwrap_or_else(|| "Tự động làm mới mỗi 60s".to_string());

        let footer = Grid::new()
            .grid_row(3)
            .columns([GridLength::STAR, GridLength::Auto])
            .children((
                TextBlock::new()
                    .text(&updated_str)
                    .font_size(11.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .vertical_alignment(VerticalAlignment::Center),
                StackPanel::new()
                    .grid_column(1)
                    .orientation(Orientation::Horizontal)
                    .spacing(6.0)
                    .children((
                        Button::new()
                            .content("Mở DB")
                            .on_click(context.message(WinMsg::OpenDbFolder)),
                        Button::new()
                            .content("Thoát")
                            .on_click(input.on_quit.clone()),
                    )),
            ));

        let root = Grid::new()
            .margin(Thickness::uniform(14.0))
            .row_spacing(10.0)
            .rows([
                GridLength::Auto,
                GridLength::Auto,
                GridLength::STAR,
                GridLength::Auto,
            ])
            .children((header, nav_bar, body, footer));

        root.into()
    }
}

impl MainWindow {
    fn build_overview_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();
        let agy_opt = self.snapshot.agy.as_ref();

        if let Some(banner) = build_alert_banner(
            &self.snapshot.claude_accounts,
            agy_opt,
            &self.snapshot.gemini,
            &self.snapshot.chatgpt,
        ) {
            out.push(banner);
        }

        out.push(build_antigravity_card(agy_opt));

        out.push(build_provider_grid(
            &self.snapshot.claude_accounts,
            &self.snapshot.chatgpt,
            &self.snapshot.gemini,
            &self.snapshot.overview_stats,
        ));

        out.push(build_chart_card(
            &self.snapshot.overview_stats,
            self.chart_mode == OverviewChartMode::Line,
            context.message(WinMsg::SetOverviewChartMode(OverviewChartMode::Bars)),
            context.message(WinMsg::SetOverviewChartMode(OverviewChartMode::Line)),
        ));

        out.push(build_recent_card(
            &self.snapshot.overview_stats,
            context.message(WinMsg::GoToHistory),
        ));

        out
    }
    fn build_claude_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();

        if let Some((is_err, msg)) = &self.claude_notice {
            out.push(
                InfoBar::new()
                    .severity(if *is_err {
                        InfoBarSeverity::Error
                    } else {
                        InfoBarSeverity::Success
                    })
                    .is_open(true)
                    .is_closable(false)
                    .message(msg)
                    .into(),
            );
        }

        if self.snapshot.claude_accounts.is_empty() && !self.snapshot.claude_code.has_logs {
            out.push(card_border(
                StackPanel::new().spacing(6.0).children((
                    section_header("CLAUDE", Color::rgb(217, 119, 87), "Chưa có tài khoản"),
                    TextBlock::new()
                        .text("Mở mục 'Thêm tài khoản Claude' bên dưới để đồng bộ 1-Click hoặc dán sessionKey.")
                        .font_size(12.0)
                        .text_wrapping(TextWrapping::Wrap)
                        .foreground(Color::rgb(130, 135, 145)),
                )),
            ));
        }

        // Local Claude Code JSONL summary card (~/.claude/projects, 100% offline)
        let cc = &self.snapshot.claude_code;
        if cc.has_logs {
            let mut cc_items: Vec<View> = Vec::new();
            cc_items.push(section_header(
                "CLAUDE CODE · LOG CỤC BỘ (MÁY NÀY)",
                Color::rgb(217, 119, 87),
                &format!("{} file · Offline", cc.file_count),
            ));
            cc_items.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .children((
                        TextBlock::new()
                            .text(&format!("5 giờ qua ({} lượt)", cc.window_5h.turns))
                            .font_size(12.0)
                            .font_weight(FontWeight::SEMI_BOLD),
                        TextBlock::new()
                            .grid_column(1)
                            .text(&format!(
                                "{} tok (I/O {} · Think {} · Cache {})",
                                format_tokens(cc.window_5h.total_tokens()),
                                format_tokens(cc.window_5h.billable_io_tokens()),
                                format_tokens(cc.window_5h.thinking_tokens),
                                format_tokens(cc.window_5h.cache_read_tokens),
                            ))
                            .font_size(11.0)
                            .foreground(Color::rgb(130, 135, 145)),
                    ))
                    .into(),
            );
            cc_items.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .children((
                        TextBlock::new()
                            .text(&format!("7 ngày qua ({} lượt)", cc.window_7d.turns))
                            .font_size(12.0)
                            .font_weight(FontWeight::SEMI_BOLD),
                        TextBlock::new()
                            .grid_column(1)
                            .text(&format!(
                                "{} tok (I/O {} · Think {} · Cache {})",
                                format_tokens(cc.window_7d.total_tokens()),
                                format_tokens(cc.window_7d.billable_io_tokens()),
                                format_tokens(cc.window_7d.thinking_tokens),
                                format_tokens(cc.window_7d.cache_read_tokens),
                            ))
                            .font_size(11.0)
                            .foreground(Color::rgb(130, 135, 145)),
                    ))
                    .into(),
            );

            if !cc.model_breakdown_7d.is_empty() {
                cc_items.push(
                    TextBlock::new()
                        .text("Theo Model & Effort (7 ngày):")
                        .font_size(11.5)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .foreground(Color::rgb(130, 135, 145))
                        .into(),
                );
                for m in &cc.model_breakdown_7d {
                    cc_items.push(
                        Grid::new()
                            .columns([GridLength::STAR, GridLength::Auto])
                            .column_spacing(8.0)
                            .children((
                                TextBlock::new()
                                    .text(&format!("{} · Effort: {}", m.model, m.effort))
                                    .font_size(11.5),
                                TextBlock::new()
                                    .grid_column(1)
                                    .text(&format!(
                                        "{} lượt · {} (Think {})",
                                        m.turns,
                                        format_tokens(m.total_tokens),
                                        format_tokens(m.thinking_tokens),
                                    ))
                                    .font_size(11.0)
                                    .foreground(Color::rgb(130, 135, 145)),
                            ))
                            .into(),
                    );
                }
            }

            if !cc.recent_sessions.is_empty() {
                cc_items.push(
                    TextBlock::new()
                        .text("Phiên Claude Code gần đây:")
                        .font_size(11.5)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .foreground(Color::rgb(130, 135, 145))
                        .into(),
                );
                for s in cc.recent_sessions.iter().take(4) {
                    let branch_txt = s
                        .git_branch
                        .as_deref()
                        .map(|b| format!(" ({b})"))
                        .unwrap_or_default();
                    cc_items.push(
                        Grid::new()
                            .columns([GridLength::STAR, GridLength::Auto])
                            .column_spacing(8.0)
                            .children((
                                TextBlock::new()
                                    .text(&format!("{}{branch_txt}", s.title))
                                    .font_size(11.5)
                                    .text_wrapping(TextWrapping::Wrap),
                                TextBlock::new()
                                    .grid_column(1)
                                    .text(&format!(
                                        "{} · {} · {}",
                                        s.last_active_display,
                                        format_tokens(s.total_tokens),
                                        s.last_effort,
                                    ))
                                    .font_size(11.0)
                                    .foreground(Color::rgb(130, 135, 145)),
                            ))
                            .into(),
                    );
                }
            }

            cc_items.push(
                TextBlock::new()
                    .text("Đọc trực tiếp từ ~/.claude/projects (khử trùng theo message.id, không gửi dữ liệu ra ngoài). % hạn mức chung cả Mac & Windows lấy từ claude.ai/Extension.")
                    .font_size(10.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
            out.push(card_border(StackPanel::new().spacing(6.0).children(cc_items)));
        }

        for acct in &self.snapshot.claude_accounts {
            let mut items: Vec<View> = Vec::new();
            let id_toggle = acct.id.clone();
            let id_remove = acct.id.clone();
            let next_enabled = !acct.enabled;

            let updated_txt = if !acct.enabled {
                "Đã tắt".to_string()
            } else if acct.loading {
                "Đang tải...".to_string()
            } else {
                acct.last_updated
                    .map(|t| format!("Cập nhật {}", t.format("%H:%M:%S")))
                    .unwrap_or_else(|| "Đã kết nối".to_string())
            };

            let subtitle = match (&acct.email, &acct.org_id) {
                (Some(e), _) => format!("{e} · {updated_txt}"),
                (None, Some(o)) => format!("Org: {o} · {updated_txt}"),
                (None, None) => updated_txt,
            };

            items.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(8.0)
                    .children((
                        StackPanel::new().spacing(2.0).children((
                            TextBlock::new()
                                .text(&acct.label)
                                .font_size(13.5)
                                .font_weight(FontWeight::BOLD)
                                .foreground(Color::rgb(217, 119, 87)),
                            TextBlock::new()
                                .text(&subtitle)
                                .font_size(11.5)
                                .foreground(Color::rgb(130, 135, 145)),
                        )),
                        StackPanel::new()
                            .grid_column(1)
                            .orientation(Orientation::Horizontal)
                            .spacing(6.0)
                            .vertical_alignment(VerticalAlignment::Center)
                            .children((
                                Button::new()
                                    .content(if acct.enabled { "Tắt" } else { "Bật" })
                                    .on_click(context.callback(move |_| {
                                        WinMsg::ToggleClaudeAccount(id_toggle.clone(), next_enabled)
                                    })),
                                Button::new()
                                    .content("Xoá")
                                    .on_click(context.callback(move |_| {
                                        WinMsg::RemoveClaudeAccount(id_remove.clone())
                                    })),
                            )),
                    ))
                    .into(),
            );

            if let Some(err) = &acct.error {
                items.push(
                    InfoBar::new()
                        .severity(InfoBarSeverity::Error)
                        .is_open(true)
                        .is_closable(false)
                        .message(err)
                        .into(),
                );
            }

            if !acct.enabled {
                items.push(
                    TextBlock::new()
                        .text("Tài khoản đang tạm tắt theo dõi.")
                        .font_size(12.0)
                        .foreground(Color::rgb(130, 135, 145))
                        .into(),
                );
            } else if let Some(u) = &acct.usage {
                if let Some(fh) = &u.five_hour {
                    items.push(metric_row("Phiên 5 giờ", fh.percent(), &fh.reset_text()));
                }
                if let Some(sd) = &u.seven_day {
                    items.push(metric_row(
                        "Hàng tuần (tất cả model)",
                        sd.percent(),
                        &sd.reset_text(),
                    ));
                }
                if let Some(op) = &u.seven_day_opus {
                    items.push(metric_row(
                        "Hàng tuần - Opus",
                        op.percent(),
                        &op.reset_text(),
                    ));
                }
                if let Some(sn) = &u.seven_day_sonnet {
                    items.push(metric_row(
                        "Hàng tuần - Sonnet",
                        sn.percent(),
                        &sn.reset_text(),
                    ));
                }
            } else {
                items.push(
                    TextBlock::new()
                        .text(if acct.loading {
                            "Đang tải dữ liệu từ Claude..."
                        } else {
                            "Chưa có dữ liệu hạn mức từ Claude."
                        })
                        .font_size(12.0)
                        .foreground(Color::rgb(130, 135, 145))
                        .into(),
                );
            }

            out.push(card_border(StackPanel::new().spacing(8.0).children(items)));
        }

        // Expander: Add Claude Account
        let expander = Expander::new()
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .is_expanded(self.snapshot.claude_accounts.is_empty())
            .header("Thêm tài khoản Claude")
            .content(
                StackPanel::new().spacing(8.0).children((
                    TextBox::new()
                        .placeholder_text("Nhãn tài khoản (vd: Cá nhân, Công việc)")
                        .text(&self.claude_label)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::ClaudeLabelChanged(v.to_string())
                        })),
                    Button::new()
                        .content("Đồng bộ từ Claude Desktop (1-Click)")
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::ImportClaudeDesktop)),
                    Button::new()
                        .content("Đồng bộ từ Trình duyệt (Chrome / Edge / Brave)")
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::ImportClaudeBrowser)),
                    Grid::new()
                        .columns([GridLength::STAR, GridLength::Auto])
                        .column_spacing(6.0)
                        .children((
                            PasswordBox::new()
                                .placeholder_text("sessionKey thủ công (sk-ant-sid...)")
                                .password(&self.claude_manual_key)
                                .on_password_changed(context.callback(|v: Rc<str>| {
                                    WinMsg::ClaudeManualKeyChanged(v.to_string())
                                })),
                            Button::new()
                                .grid_column(1)
                                .content("Lưu")
                                .on_click(context.message(WinMsg::SaveClaudeManual)),
                        )),
                )),
            );
        out.push(expander.into());

        out
    }

    fn build_agy_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();
        let agy_opt = self.snapshot.agy.as_ref();
        let agy_loading = agy_opt.is_some_and(|a| a.loading);
        let agy_connected = agy_opt.is_some_and(|a| a.connected);
        let agy_manual = agy_opt.is_some_and(|a| a.manual_configured);
        let agy_mode = agy_opt.and_then(|a| a.connection_mode.as_deref());

        let status = if self.busy_agy || agy_loading {
            "Đang dò...".to_string()
        } else if agy_connected {
            let time_part = agy_opt
                .and_then(|a| a.last_updated)
                .map(|t| format!("Cập nhật {}", t.format("%H:%M:%S")))
                .unwrap_or_else(|| "Đang chạy".to_string());
            match agy_mode {
                Some(m) if !m.trim().is_empty() => format!("{time_part} · {m}"),
                _ => time_part,
            }
        } else {
            "Ngoại tuyến".to_string()
        };

        if let Some((is_err, msg)) = &self.agy_notice {
            out.push(
                InfoBar::new()
                    .severity(if *is_err {
                        InfoBarSeverity::Error
                    } else {
                        InfoBarSeverity::Success
                    })
                    .is_open(true)
                    .is_closable(false)
                    .message(msg)
                    .into(),
            );
        }

        let mut items: Vec<View> = Vec::new();
        items.push(section_header("ANTIGRAVITY", Color::rgb(59, 130, 246), &status));

        if let Some(mode) = agy_mode.filter(|m| agy_connected && !m.trim().is_empty()) {
            items.push(
                TextBlock::new()
                    .text(&format!("Chế độ kết nối: {mode}"))
                    .font_size(11.5)
                    .foreground(Color::rgb(59, 130, 246))
                    .into(),
            );
        }

        let turns_5h = agy_opt.map(|a| a.turn_count_5h).unwrap_or(0);
        let turns_7d = agy_opt.map(|a| a.turn_count_7d).unwrap_or(0);
        items.push(
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .children((
                    TextBlock::new()
                        .text("Thống kê lượt sử dụng Antigravity")
                        .font_size(11.5)
                        .foreground(Color::rgb(130, 135, 145)),
                    TextBlock::new()
                        .grid_column(1)
                        .text(&format!("5h: {turns_5h} lượt · 7 ngày: {turns_7d} lượt"))
                        .font_size(11.5)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .foreground(Color::rgb(59, 130, 246)),
                ))
                .into(),
        );

        if let Some(err) = agy_opt.and_then(|a| a.error.as_ref()) {
            items.push(
                InfoBar::new()
                    .severity(InfoBarSeverity::Warning)
                    .is_open(true)
                    .is_closable(false)
                    .message(err)
                    .into(),
            );
        }

        if let Some(plan) = agy_opt.and_then(|a| a.plan.as_ref()) {
            let mut parts = Vec::new();
            if let Some(name) = &plan.plan_name {
                parts.push(name.as_str());
            }
            if let Some(email) = &plan.email {
                parts.push(email.as_str());
            }
            if !parts.is_empty() {
                items.push(
                    TextBlock::new()
                        .text(&parts.join(" · "))
                        .font_size(12.0)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .foreground(Color::rgb(130, 135, 145))
                        .into(),
                );
            }
            if let (Some(avail), Some(monthly)) = (plan.available_credits, plan.monthly_credits) {
                if monthly > 0 {
                    let used = (monthly - avail).max(0) as f64;
                    let pct = (used / monthly as f64) * 100.0;
                    items.push(metric_row(
                        &format!("Prompt Credits ({avail}/{monthly})"),
                        pct,
                        "Chu kỳ tháng",
                    ));
                }
            }
        }

        let agy_groups = agy_opt.map(|a| a.quota_groups.as_slice()).unwrap_or(&[]);
        for g in agy_groups {
            items.push(
                TextBlock::new()
                    .text(&g.name)
                    .font_size(13.0)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .into(),
            );
            for w in &g.windows {
                items.push(metric_row(&w.label, w.used_percent, &w.reset_text));
            }
        }
        if agy_groups.is_empty() {
            if let Some(note) = agy_opt.and_then(|a| a.quota_note.as_ref()) {
                items.push(
                    TextBlock::new()
                        .text(note)
                        .font_size(11.5)
                        .foreground(Color::rgb(180, 120, 20))
                        .text_wrapping(TextWrapping::Wrap)
                        .into(),
                );
            }
        }

        let agy_models = agy_opt.map(|a| a.models.as_slice()).unwrap_or(&[]);
        if !agy_models.is_empty() {
            if agy_groups.is_empty() {
                for m in agy_models {
                    let title = if m.effort.is_empty() {
                        m.label.clone()
                    } else {
                        format!("{} · Effort: {}", m.label, m.effort)
                    };
                    items.push(metric_row(&title, m.used_percent, &m.reset_text));
                }
            } else {
                let mut model_rows: Vec<View> = Vec::new();
                for m in agy_models {
                    let title = if m.effort.is_empty() {
                        m.label.clone()
                    } else {
                        format!("{} · Effort: {}", m.label, m.effort)
                    };
                    model_rows.push(metric_row(&title, m.used_percent, &m.reset_text));
                }
                let header_label = format!("Chi tiết theo model ({})", agy_models.len());
                items.push(
                    Expander::new()
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .is_expanded(false)
                        .header(header_label.as_str())
                        .content(StackPanel::new().spacing(8.0).children(model_rows))
                        .into(),
                );
            }
        } else if agy_groups.is_empty() && agy_opt.and_then(|a| a.error.as_ref()).is_none() {
            items.push(
                TextBlock::new()
                    .text(if self.busy_agy || agy_loading {
                        "Đang dò tiến trình Antigravity cục bộ..."
                    } else {
                        "Tự động đọc hạn mức khi Antigravity IDE/App đang mở."
                    })
                    .font_size(12.0)
                    .foreground(Color::rgb(130, 135, 145))
                    .into(),
            );
        }

        items.push(
            Button::new()
                .content("Cài Hook tự động cho Antigravity 2.0")
                .horizontal_alignment(HorizontalAlignment::Stretch)
                .on_click(context.message(WinMsg::InstallAgyHook))
                .into(),
        );

        out.push(card_border(StackPanel::new().spacing(8.0).children(items)));

        // Recent conversations (Antigravity 2.0 ConversationService / ListConversations)
        let recent_convs = agy_opt
            .map(|a| a.recent_conversations.as_slice())
            .unwrap_or(&[]);
        if !recent_convs.is_empty() {
            let mut conv_items: Vec<View> = Vec::new();
            conv_items.push(section_header(
                "HỘI THOẠI ANTIGRAVITY GẦN ĐÂY",
                Color::rgb(59, 130, 246),
                &format!("{} hội thoại", recent_convs.len()),
            ));
            for conv in recent_convs.iter().take(10) {
                let model_txt = conv.model.as_deref().unwrap_or("");
                conv_items.push(
                    Grid::new()
                        .columns([GridLength::STAR, GridLength::Auto])
                        .column_spacing(8.0)
                        .children((
                            TextBlock::new()
                                .text(&conv.title)
                                .font_size(12.0)
                                .text_wrapping(TextWrapping::Wrap),
                            TextBlock::new()
                                .grid_column(1)
                                .text(model_txt)
                                .font_size(11.0)
                                .foreground(Color::rgb(130, 135, 145)),
                        ))
                        .into(),
                );
            }
            out.push(card_border(StackPanel::new().spacing(6.0).children(conv_items)));
        }

        // Saved Antigravity accounts list (with Remove button)
        if !self.snapshot.agy_saved_accounts.is_empty() {
            let mut saved_items: Vec<View> = Vec::new();
            saved_items.push(section_header(
                "TÀI KHOẢN ANTIGRAVITY ĐÃ LƯU",
                Color::rgb(130, 135, 145),
                &format!("{} tài khoản", self.snapshot.agy_saved_accounts.len()),
            ));
            for acct in &self.snapshot.agy_saved_accounts {
                let is_active = agy_opt
                    .and_then(|a| a.active_account_id.as_deref())
                    .is_some_and(|id| id == acct.id);
                let is_cloud = acct.id.starts_with("agy_cloud:");
                let right = if is_active {
                    if is_cloud {
                        "Cloud · Hoạt động"
                    } else {
                        "Đang hoạt động"
                    }
                } else if is_cloud {
                    "Cloud (OAuth)"
                } else {
                    "Đã lưu"
                };
                let left = match &acct.email {
                    Some(e) if e != &acct.label => format!("{} ({e})", acct.label),
                    _ => acct.label.clone(),
                };
                let id_rm = acct.id.clone();
                saved_items.push(
                    Grid::new()
                        .columns([GridLength::STAR, GridLength::Auto, GridLength::Auto])
                        .column_spacing(8.0)
                        .children((
                            TextBlock::new()
                                .text(&left)
                                .font_size(12.0)
                                .vertical_alignment(VerticalAlignment::Center)
                                .font_weight(if is_active {
                                    FontWeight::SEMI_BOLD
                                } else {
                                    FontWeight::NORMAL
                                }),
                            TextBlock::new()
                                .grid_column(1)
                                .text(right)
                                .font_size(11.5)
                                .vertical_alignment(VerticalAlignment::Center)
                                .foreground(if is_active {
                                    Color::rgb(22, 163, 74)
                                } else {
                                    Color::rgb(130, 135, 145)
                                }),
                            Button::new()
                                .grid_column(2)
                                .content("Xoá")
                                .on_click(context.callback(move |_| {
                                    WinMsg::RemoveAgyAccount(id_rm.clone())
                                })),
                        ))
                        .into(),
                );
            }
            out.push(card_border(StackPanel::new().spacing(6.0).children(saved_items)));
        }

        // Antigravity Cloud Mode (OAuth) Expander
        let cloud_expander = Expander::new()
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .header("Kết nối Antigravity Cloud Mode (OAuth)")
            .content(
                StackPanel::new().spacing(8.0).children((
                    TextBlock::new()
                        .text("Kết nối trực tiếp cloudcode-pa.googleapis.com (Dual-Fetch) bằng gcloud CLI hoặc OAuth Bearer token.")
                        .font_size(11.5)
                        .foreground(Color::rgb(130, 135, 145))
                        .text_wrapping(TextWrapping::Wrap),
                    TextBox::new()
                        .placeholder_text("Nhãn tài khoản Cloud (vd: Work Google)")
                        .text(&self.agy_cloud_label)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::AgyCloudLabelChanged(v.to_string())
                        })),
                    Button::new()
                        .content("Đăng nhập Google (OAuth) - khuyên dùng")
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::LoginAgyOAuth)),
                    Button::new()
                        .content("Import từ gcloud CLI (1-Click)")
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::ImportAgyGcloud)),
                    Grid::new()
                        .columns([GridLength::STAR, GridLength::Auto])
                        .column_spacing(6.0)
                        .children((
                            PasswordBox::new()
                                .placeholder_text("OAuth Bearer Token (ya29....)")
                                .password(&self.agy_cloud_token)
                                .on_password_changed(context.callback(|v: Rc<str>| {
                                    WinMsg::AgyCloudTokenChanged(v.to_string())
                                })),
                            Button::new()
                                .grid_column(1)
                                .content("Lưu Cloud Token")
                                .on_click(context.message(WinMsg::SaveAgyCloudToken)),
                        )),
                )),
            );
        out.push(cloud_expander.into());

        // Manual Port/Token Expander
        let mut manual_btns: Vec<View> = vec![Button::new()
            .content("Lưu cấu hình")
            .on_click(context.message(WinMsg::SaveAgyManual))
            .into()];
        if agy_manual {
            manual_btns.push(
                Button::new()
                    .content("Dùng tự động")
                    .on_click(context.message(WinMsg::ClearAgyManual))
                    .into(),
            );
        }

        let expander = Expander::new()
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .header(if agy_manual {
                "Cấu hình cổng & CSRF Token thủ công (Đang dùng)"
            } else {
                "Cấu hình cổng & CSRF Token thủ công"
            })
            .content(
                StackPanel::new().spacing(8.0).children((
                    TextBox::new()
                        .placeholder_text("Port (vd: 42100)")
                        .text(&self.agy_port)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::AgyPortChanged(v.to_string())
                        })),
                    PasswordBox::new()
                        .placeholder_text("CSRF Token")
                        .password(&self.agy_token)
                        .on_password_changed(context.callback(|v: Rc<str>| {
                            WinMsg::AgyTokenChanged(v.to_string())
                        })),
                    StackPanel::new()
                        .orientation(Orientation::Horizontal)
                        .spacing(6.0)
                        .children(manual_btns),
                )),
            );
        out.push(expander.into());

        out
    }

    fn build_chatgpt_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();
        let st = &self.snapshot.chatgpt;

        if let Some((is_err, msg)) = &self.chatgpt_notice {
            out.push(
                InfoBar::new()
                    .severity(if *is_err {
                        InfoBarSeverity::Error
                    } else {
                        InfoBarSeverity::Success
                    })
                    .is_open(true)
                    .is_closable(false)
                    .message(msg)
                    .into(),
            );
        }

        let status = if self.busy_chatgpt || st.loading {
            "Đang đọc...".to_string()
        } else if st.signed_in {
            match st.last_updated {
                Some(t) => format!("Cập nhật {}", t.format("%H:%M:%S")),
                None => "Đã đăng nhập".to_string(),
            }
        } else {
            "Chưa đăng nhập".to_string()
        };

        let mut items: Vec<View> = Vec::new();
        items.push(section_header("CHATGPT", Color::rgb(16, 163, 127), &status));

        let mut ident: Vec<String> = Vec::new();
        if let Some(p) = &st.plan {
            ident.push(p.clone());
        }
        if let Some(e) = &st.email {
            ident.push(e.clone());
        }
        if !ident.is_empty() {
            items.push(
                TextBlock::new()
                    .text(&ident.join(" · "))
                    .font_size(12.0)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .foreground(Color::rgb(130, 135, 145))
                    .into(),
            );
        }

        if let Some(err) = &st.error {
            items.push(
                InfoBar::new()
                    .severity(InfoBarSeverity::Warning)
                    .is_open(true)
                    .is_closable(false)
                    .message(err)
                    .into(),
            );
        }

        for w in &st.windows {
            items.push(metric_row(&w.label, w.used_percent, &w.reset_text));
        }

        if !st.signed_in {
            items.push(
                TextBlock::new()
                    .text("Đăng nhập bằng tài khoản ChatGPT để đọc hạn mức 5h và hàng tuần. Token được mã hoá DPAPI trên máy này. Lưu ý: dùng OAuth client của Codex CLI (không chính thức).")
                    .font_size(11.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }

        items.push(
            Button::new()
                .content(if st.signed_in {
                    "Đăng nhập lại ChatGPT (OAuth)"
                } else {
                    "Đăng nhập ChatGPT (OAuth)"
                })
                .horizontal_alignment(HorizontalAlignment::Stretch)
                .on_click(context.message(WinMsg::LoginChatGpt))
                .into(),
        );
        if st.signed_in {
            items.push(
                Button::new()
                    .content("Đăng xuất ChatGPT")
                    .horizontal_alignment(HorizontalAlignment::Stretch)
                    .on_click(context.message(WinMsg::LogoutChatGpt))
                    .into(),
            );
        }

        out.push(card_border(StackPanel::new().spacing(8.0).children(items)));
        out
    }

    fn build_gemini_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();

        out.push(
            InfoBar::new()
                .severity(InfoBarSeverity::Informational)
                .is_open(true)
                .is_closable(false)
                .title("Quota Pool riêng biệt")
                .message("Gemini sử dụng quota pool hoàn toàn độc lập với Antigravity (Google One / Gemini Web & Gemini API).")
                .into(),
        );

        let receiver_listening = crate::ingest_server::is_listening();
        let receiver_status = if receiver_listening {
            "127.0.0.1:47821 — Đang lắng nghe"
        } else {
            "Cổng 47821 chưa mở"
        };
        out.push(card_border(
            StackPanel::new().spacing(8.0).children((
                section_header(
                    "LOCAL RECEIVER & EXTENSION (CHROME / EDGE)",
                    if receiver_listening {
                        Color::rgb(22, 163, 74)
                    } else {
                        Color::rgb(217, 119, 6)
                    },
                    receiver_status,
                ),
                TextBlock::new()
                    .text("Cài Extension để tự động ghi nhận prompt, model & cảnh báo giới hạn từ gemini.google.com:")
                    .font_size(12.0)
                    .text_wrapping(TextWrapping::Wrap),
                TextBlock::new()
                    .text("1. Mở chrome://extensions (hoặc edge://extensions) và bật Developer mode.\n2. Chọn Load unpacked → chọn thư mục extension vừa mở.")
                    .font_size(11.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap),
                Button::new()
                    .content("Mở thư mục Extension (Chrome/Edge)")
                    .horizontal_alignment(HorizontalAlignment::Stretch)
                    .on_click(context.message(WinMsg::OpenExtensionFolder)),
            )),
        ));

        if let Some((is_err, msg)) = &self.gemini_notice {
            out.push(
                InfoBar::new()
                    .severity(if *is_err {
                        InfoBarSeverity::Error
                    } else {
                        InfoBarSeverity::Success
                    })
                    .is_open(true)
                    .is_closable(false)
                    .message(msg)
                    .into(),
            );
        }

        if self.snapshot.gemini.accounts.is_empty() {
            out.push(card_border(
                StackPanel::new().spacing(6.0).children((
                    section_header("GEMINI", Color::rgb(16, 185, 129), "Chưa có tài khoản"),
                    TextBlock::new()
                        .text("Gửi 1 prompt trên gemini.google.com sau khi cài Extension để tự động tạo tài khoản, hoặc thêm API Key bên dưới.")
                        .font_size(12.0)
                        .text_wrapping(TextWrapping::Wrap)
                        .foreground(Color::rgb(130, 135, 145)),
                )),
            ));
        }

        for acct in &self.snapshot.gemini.accounts {
            let mut items: Vec<View> = Vec::new();
            let id_toggle = acct.id.clone();
            let id_remove = acct.id.clone();
            let next_enabled = !acct.enabled;

            let status_txt = if !acct.enabled {
                "Đã tắt".to_string()
            } else if acct.loading {
                "Đang xác thực...".to_string()
            } else if acct.verified {
                format!("API đã xác thực · {} models", acct.models.len())
            } else if acct.has_api_key {
                "Chưa xác thực API".to_string()
            } else {
                "Gemini Web / Google One".to_string()
            };

            let sub = match &acct.email {
                Some(e) => format!("{e} · {status_txt}"),
                None => status_txt,
            };

            items.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(8.0)
                    .children((
                        StackPanel::new().spacing(2.0).children((
                            TextBlock::new()
                                .text(&acct.label)
                                .font_size(13.5)
                                .font_weight(FontWeight::BOLD)
                                .foreground(Color::rgb(16, 185, 129)),
                            TextBlock::new()
                                .text(&sub)
                                .font_size(11.5)
                                .foreground(Color::rgb(130, 135, 145)),
                        )),
                        StackPanel::new()
                            .grid_column(1)
                            .orientation(Orientation::Horizontal)
                            .spacing(6.0)
                            .vertical_alignment(VerticalAlignment::Center)
                            .children((
                                Button::new()
                                    .content(if acct.enabled { "Tắt" } else { "Bật" })
                                    .on_click(context.callback(move |_| {
                                        WinMsg::ToggleGeminiAccount(id_toggle.clone(), next_enabled)
                                    })),
                                Button::new()
                                    .content("Xoá")
                                    .on_click(context.callback(move |_| {
                                        WinMsg::RemoveGeminiAccount(id_remove.clone())
                                    })),
                            )),
                    ))
                    .into(),
            );

            if let Some(warn) = &acct.limit_warning {
                items.push(
                    InfoBar::new()
                        .severity(InfoBarSeverity::Warning)
                        .is_open(true)
                        .is_closable(false)
                        .title("Cảnh báo giới hạn Google One")
                        .message(warn)
                        .into(),
                );
            }

            if let Some(err) = &acct.error {
                items.push(
                    InfoBar::new()
                        .severity(InfoBarSeverity::Error)
                        .is_open(true)
                        .is_closable(false)
                        .message(err)
                        .into(),
                );
            }

            if let Some(p5) = acct.five_hour_percent {
                let reset_5h = if acct.five_hour_reset_text.is_empty() {
                    format!("{} prompt trong 5h", acct.prompt_count_5h)
                } else {
                    format!("{} · {} prompt", acct.five_hour_reset_text, acct.prompt_count_5h)
                };
                items.push(metric_row("Phiên 5 giờ", p5, &reset_5h));
            }
            if let Some(p7) = acct.seven_day_percent {
                let reset_7d = if acct.seven_day_reset_text.is_empty() {
                    format!("{} prompt trong 7 ngày", acct.prompt_count_7d)
                } else {
                    format!("{} · {} prompt", acct.seven_day_reset_text, acct.prompt_count_7d)
                };
                items.push(metric_row("Hàng tuần (7 ngày)", p7, &reset_7d));
            }

            let last_info = match (&acct.last_model, &acct.last_effort) {
                (Some(m), Some(ef)) => format!("Model gần nhất: {m} · Effort: {ef}"),
                (Some(m), None) => format!("Model gần nhất: {m}"),
                _ => "Chưa có prompt web nào được ghi nhận".to_string(),
            };
            items.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(8.0)
                    .children((
                        TextBlock::new()
                            .text(&last_info)
                            .font_size(11.5)
                            .text_wrapping(TextWrapping::Wrap),
                        TextBlock::new()
                            .grid_column(1)
                            .text(&format!(
                                "5h: {} prompt · 7 ngày: {} prompt",
                                acct.prompt_count_5h, acct.prompt_count_7d
                            ))
                            .font_size(11.5)
                            .font_weight(FontWeight::SEMI_BOLD)
                            .foreground(Color::rgb(16, 185, 129)),
                    ))
                    .into(),
            );

            if acct.enabled && !acct.models.is_empty() {
                items.push(
                    TextBlock::new()
                        .text("Models Gemini API khả dụng:")
                        .font_size(11.5)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .foreground(Color::rgb(130, 135, 145))
                        .into(),
                );
                for m in acct.models.iter().take(12) {
                    let meta = match (
                        m.version.as_deref(),
                        m.input_token_limit,
                        m.output_token_limit,
                    ) {
                        (Some(v), Some(inp), Some(outp)) => {
                            format!("v{v} · In {inp} / Out {outp}")
                        }
                        (Some(v), _, _) => format!("v{v}"),
                        (None, Some(inp), Some(outp)) => format!("In {inp} / Out {outp}"),
                        _ => m.id.clone(),
                    };
                    items.push(
                        Grid::new()
                            .columns([GridLength::STAR, GridLength::Auto])
                            .column_spacing(8.0)
                            .children((
                                TextBlock::new()
                                    .text(&m.display_name)
                                    .font_size(12.0),
                                TextBlock::new()
                                    .grid_column(1)
                                    .text(&meta)
                                    .font_size(11.0)
                                    .foreground(Color::rgb(130, 135, 145)),
                            ))
                            .into(),
                    );
                }
            }

            out.push(card_border(StackPanel::new().spacing(8.0).children(items)));
        }

        // Expander: Add Gemini Account (optional Gemini API Key, collapsed at bottom)
        let add_expander = Expander::new()
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .is_expanded(false)
            .header("Thêm tài khoản Gemini / Gemini API Key (tùy chọn)")
            .content(
                StackPanel::new().spacing(8.0).children((
                    TextBox::new()
                        .placeholder_text("Nhãn tài khoản (vd: Gemini Cá nhân)")
                        .text(&self.gemini_label)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::GeminiLabelChanged(v.to_string())
                        })),
                    TextBox::new()
                        .placeholder_text("Email (tùy chọn)")
                        .text(&self.gemini_email)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::GeminiEmailChanged(v.to_string())
                        })),
                    PasswordBox::new()
                        .placeholder_text("Gemini API Key (AIza..., tùy chọn)")
                        .password(&self.gemini_api_key)
                        .on_password_changed(context.callback(|v: Rc<str>| {
                            WinMsg::GeminiApiKeyChanged(v.to_string())
                        })),
                    Button::new()
                        .content("Thêm tài khoản Gemini")
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::AddGeminiAccount)),
                )),
            );
        out.push(add_expander.into());

        out
    }

    fn build_aistudio_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out: Vec<View> = Vec::new();
        let ais = &self.snapshot.aistudio;
        let mut ais_items: Vec<View> = Vec::new();
        ais_items.push(
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .column_spacing(8.0)
                .children((
                    TextBlock::new()
                        .text("GOOGLE AI STUDIO (Web & API Key)")
                        .font_size(12.5)
                        .font_weight(FontWeight::BOLD)
                        .foreground(Color::rgb(59, 130, 246)),
                    StackPanel::new()
                        .grid_column(1)
                        .orientation(Orientation::Horizontal)
                        .spacing(6.0)
                        .children(if ais.signed_in {
                            vec![
                                Button::new()
                                    .content("Làm mới")
                                    .on_click(context.message(WinMsg::AiStudioRefresh))
                                    .into(),
                                Button::new()
                                    .content("Đăng xuất")
                                    .on_click(context.message(WinMsg::AiStudioLogout))
                                    .into(),
                            ]
                        } else {
                            Vec::new()
                        }),
                ))
                .into(),
        );
        ais_items.push(
            TextBlock::new()
                .text("Theo dõi riêng Google AI Studio (độc lập với Antigravity): bắt prompt/Rate Limits từ aistudio.google.com và đếm RPD/RPM/429 cho API Key qua Cloud Monitoring.")
                .font_size(11.0)
                .foreground(Color::rgb(130, 135, 145))
                .text_wrapping(TextWrapping::Wrap)
                .into(),
        );
        if let Some(ref err) = ais.error {
            if !err.trim().is_empty() {
                ais_items.push(
                    TextBlock::new()
                        .text(err)
                        .font_size(11.0)
                        .foreground(Color::rgb(220, 38, 38))
                        .text_wrapping(TextWrapping::Wrap)
                        .into(),
                );
            }
        }
        if let Some((is_err, ref msg)) = self.aistudio_notice {
            ais_items.push(
                TextBlock::new()
                    .text(msg)
                    .font_size(11.0)
                    .foreground(if is_err {
                        Color::rgb(220, 38, 38)
                    } else {
                        Color::rgb(16, 185, 129)
                    })
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
        if !ais.signed_in {
            ais_items.push(
                Button::new()
                    .content(if self.busy_aistudio {
                        "Đang chờ đăng nhập Google..."
                    } else {
                        "Kết nối Google Cloud (OAuth cho API Key)"
                    })
                    .horizontal_alignment(HorizontalAlignment::Stretch)
                    .on_click(context.message(WinMsg::AiStudioLogin))
                    .into(),
            );
        } else {
            let pct = ais.effective_used_percent();
            let summary = format!(
                "API 24h: {}/{} RPD ({:.1}%) · RPM: {} · Lỗi 429: {}",
                ais.requests_today,
                ais.daily_limit,
                pct,
                ais.requests_last_minute,
                ais.errors_429_today
            );
            ais_items.push(
                TextBlock::new()
                    .text(&summary)
                    .font_size(12.0)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .into(),
            );
            ais_items.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Pixel(90.0), GridLength::Auto])
                    .column_spacing(6.0)
                    .children((
                        TextBox::new()
                            .placeholder_text("GCP Project ID (gen-lang-client-...)")
                            .text(&self.aistudio_project)
                            .on_text_changed(context.callback(|v: Rc<str>| {
                                WinMsg::AiStudioProjectChanged(v.to_string())
                            })),
                        TextBox::new()
                            .grid_column(1)
                            .placeholder_text("RPD")
                            .text(&self.aistudio_limit)
                            .on_text_changed(context.callback(|v: Rc<str>| {
                                WinMsg::AiStudioLimitChanged(v.to_string())
                            })),
                        Button::new()
                            .grid_column(2)
                            .content("Lưu")
                            .on_click(context.message(WinMsg::AiStudioSaveConfig)),
                    ))
                    .into(),
            );
        }
        let web_line = match (ais.web_rpd_used, ais.web_rpd_limit) {
            (Some(u), Some(l)) => format!(
                "Web AI Studio (24h): {} lượt · Rate Limit Web: {}/{}",
                ais.web_prompts_24h, u, l
            ),
            _ => format!("Web AI Studio (24h): {} lượt", ais.web_prompts_24h),
        };
        ais_items.push(
            TextBlock::new()
                .text(&web_line)
                .font_size(11.0)
                .foreground(Color::rgb(130, 135, 145))
                .into(),
        );
        out.push(card_border(StackPanel::new().spacing(8.0).children(ais_items)));
        out
    }

    fn build_history_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();

        // Controls card
        let filter_row = StackPanel::new()
            .orientation(Orientation::Horizontal)
            .spacing(6.0)
            .children((
                filter_pill(
                    Button::new()
                        .content("Tất cả")
                        .on_click(context.message(WinMsg::SetHistoryFilter(HistoryFilter::All))),
                    self.history_filter == HistoryFilter::All,
                ),
                filter_pill(
                    Button::new()
                        .content("Claude")
                        .on_click(context.message(WinMsg::SetHistoryFilter(HistoryFilter::Claude))),
                    self.history_filter == HistoryFilter::Claude,
                ),
                filter_pill(
                    Button::new()
                        .content("Antigravity")
                        .on_click(
                            context.message(WinMsg::SetHistoryFilter(HistoryFilter::Antigravity)),
                        ),
                    self.history_filter == HistoryFilter::Antigravity,
                ),
                filter_pill(
                    Button::new()
                        .content("Gemini")
                        .on_click(context.message(WinMsg::SetHistoryFilter(HistoryFilter::Gemini))),
                    self.history_filter == HistoryFilter::Gemini,
                ),
                filter_pill(
                    Button::new()
                        .content("AI Studio")
                        .on_click(context.message(WinMsg::SetHistoryFilter(HistoryFilter::AiStudio))),
                    self.history_filter == HistoryFilter::AiStudio,
                ),
                filter_pill(
                    Button::new()
                        .content("ChatGPT")
                        .on_click(context.message(WinMsg::SetHistoryFilter(HistoryFilter::ChatGpt))),
                    self.history_filter == HistoryFilter::ChatGpt,
                ),
            ));

        let device_filter_row = StackPanel::new()
            .orientation(Orientation::Horizontal)
            .spacing(6.0)
            .children((
                filter_pill(
                    Button::new()
                        .content("Tất cả máy")
                        .on_click(
                            context.message(WinMsg::SetDeviceFilter(DeviceFilter::AllDevices)),
                        ),
                    self.device_filter == DeviceFilter::AllDevices,
                ),
                filter_pill(
                    Button::new()
                        .content("Chỉ máy này")
                        .on_click(
                            context.message(WinMsg::SetDeviceFilter(DeviceFilter::ThisDevice)),
                        ),
                    self.device_filter == DeviceFilter::ThisDevice,
                ),
            ));

        let actions_row = StackPanel::new()
            .orientation(Orientation::Horizontal)
            .spacing(6.0)
            .children((
                Button::new()
                    .content("Xuất CSV")
                    .on_click(context.message(WinMsg::ExportCsv)),
                Button::new()
                    .content("Mở DB")
                    .on_click(context.message(WinMsg::OpenDbFolder)),
                Button::new()
                    .content("Xoá")
                    .on_click(context.message(WinMsg::ClearHistory)),
            ));

        let mut ctrl_items: Vec<View> = vec![
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .children((
                    TextBlock::new()
                        .text("LỊCH SỬ TIÊU THỤ")
                        .font_size(12.0)
                        .font_weight(FontWeight::BOLD)
                        .foreground(Color::rgb(130, 135, 145))
                        .vertical_alignment(VerticalAlignment::Center),
                    TextBlock::new()
                        .grid_column(1)
                        .text(&format!("{} sự kiện", self.snapshot.history.len()))
                        .font_size(11.5)
                        .foreground(Color::rgb(130, 135, 145)),
                ))
                .into(),
            filter_row.into(),
            device_filter_row.into(),
            actions_row.into(),
        ];

        if let Some((is_err, msg)) = &self.history_notice {
            ctrl_items.push(
                InfoBar::new()
                    .severity(if *is_err {
                        InfoBarSeverity::Error
                    } else {
                        InfoBarSeverity::Success
                    })
                    .is_open(true)
                    .is_closable(false)
                    .message(msg)
                    .into(),
            );
        }

        out.push(card_border(StackPanel::new().spacing(8.0).children(ctrl_items)));

        if self.snapshot.history.is_empty() {
            out.push(card_border(
                TextBlock::new()
                    .text("Chưa có sự kiện nào trong bộ lọc hiện tại.")
                    .font_size(12.0)
                    .foreground(Color::rgb(130, 135, 145)),
            ));
            return out;
        }

        for ev in &self.snapshot.history {
            out.push(event_card(ev, &self.snapshot.own_device_id));
        }

        out
    }

    fn build_settings_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();

        if let Some((is_err, msg)) = &self.settings_notice {
            out.push(
                InfoBar::new()
                    .severity(if *is_err {
                        InfoBarSeverity::Error
                    } else {
                        InfoBarSeverity::Success
                    })
                    .is_open(true)
                    .is_closable(false)
                    .message(msg)
                    .into(),
            );
        }

        // 1. Auto-Updater Card
        let upd = &self.snapshot.updater;
        let upd_status = if upd.downloading {
            format!("Đang tải ({:.0}%)", upd.progress)
        } else if upd.checking {
            "Đang kiểm tra...".to_string()
        } else if let Some(ref m) = upd.available {
            format!("Có bản mới v{}", m.version)
        } else {
            format!("Hiện tại: v{}", upd.current_version)
        };

        let mut upd_items: Vec<View> = vec![
            section_header("TỰ ĐỘNG CẬP NHẬT (GITHUB RELEASES)", Color::rgb(59, 130, 246), &upd_status),
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(6.0)
                .children((
                    filter_pill(
                        Button::new()
                            .content("Stable")
                            .on_click(
                                context.message(WinMsg::SetUpdateChannel(UpdateChannel::Stable)),
                            ),
                        upd.channel == UpdateChannel::Stable,
                    ),
                    filter_pill(
                        Button::new()
                            .content("Beta")
                            .on_click(
                                context.message(WinMsg::SetUpdateChannel(UpdateChannel::Beta)),
                            ),
                        upd.channel == UpdateChannel::Beta,
                    ),
                    Button::new()
                        .content("Kiểm tra cập nhật")
                        .on_click(context.message(WinMsg::CheckForUpdates)),
                ))
                .into(),
        ];

        if let Some(ref manifest) = upd.available {
            let notes = manifest
                .notes
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("Bản cập nhật mới gồm cải tiến hiệu năng và tự động cập nhật Extension.");
            upd_items.push(
                TextBlock::new()
                    .text(&format!("Phiên bản mới: v{}\n{notes}", manifest.version))
                    .font_size(11.5)
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
            if upd.downloading {
                upd_items.push(
                    ProgressBar::new()
                        .minimum(0.0)
                        .maximum(100.0)
                        .value(upd.progress)
                        .into(),
                );
            }
            upd_items.push(
                Button::new()
                    .content("Cập nhật & Khởi động lại")
                    .horizontal_alignment(HorizontalAlignment::Stretch)
                    .on_click(context.message(WinMsg::InstallUpdate))
                    .into(),
            );
        }

        if let Some(ref msg) = upd.status_message {
            upd_items.push(
                TextBlock::new()
                    .text(msg)
                    .font_size(11.0)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
        if let Some(ref err) = upd.error {
            upd_items.push(
                TextBlock::new()
                    .text(err)
                    .font_size(11.0)
                    .foreground(Color::rgb(220, 38, 38))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
        out.push(card_border(StackPanel::new().spacing(8.0).children(upd_items)));

        // 2. Native Notifications Card
        let notif_on = self.snapshot.notifications_enabled;
        out.push(card_border(
            StackPanel::new().spacing(8.0).children((
                section_header(
                    "THÔNG BÁO HỆ THỐNG (WINDOWS TOAST)",
                    Color::rgb(217, 119, 6),
                    if notif_on { "Đang bật" } else { "Đang tắt" },
                ),
                TextBlock::new()
                    .text("Cảnh báo tự động khi Claude, Antigravity, Gemini hoặc ChatGPT đạt ≥80%, ≥95% hoặc vừa Reset chu kỳ (chống spam theo từng chu kỳ).")
                    .font_size(11.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap),
                filter_pill(
                    Button::new()
                        .content(if notif_on {
                            "Thông báo: Đang bật (Bấm để tắt)"
                        } else {
                            "Thông báo: Đang tắt (Bấm để bật)"
                        })
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::ToggleNotifications)),
                    notif_on,
                ),
            )),
        ));

        // 3. Google Drive Cloud Sync Card
        let sync = &self.snapshot.sync;
        let sync_right = if sync.syncing {
            "Đang đồng bộ...".to_string()
        } else if sync.needs_sign_in_again() {
            "Cần đăng nhập lại".to_string()
        } else if let Some(t) = sync.last_sync_at {
            format!("Lần cuối {}", t.format("%H:%M:%S"))
        } else if sync.signed_in {
            "Đã kết nối".to_string()
        } else {
            "Chưa đăng nhập".to_string()
        };

        let mut sync_items: Vec<View> = vec![section_header(
            "ĐỒNG BỘ ĐA THIẾT BỊ (GOOGLE DRIVE)",
            Color::rgb(16, 185, 129),
            &sync_right,
        )];

        if sync.signed_in {
            let email_label = sync
                .email
                .as_deref()
                .unwrap_or("Tài khoản Google đã kết nối");
            sync_items.push(
                TextBlock::new()
                    .text(&format!(
                        "Tài khoản: {email_label} · Thư mục My Drive/UsageFollow/"
                    ))
                    .font_size(11.5)
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
            sync_items.push(
                StackPanel::new()
                    .orientation(Orientation::Horizontal)
                    .spacing(6.0)
                    .children((
                        Button::new()
                            .content("Đồng bộ ngay")
                            .on_click(context.message(WinMsg::SyncNow)),
                        Button::new()
                            .content("Đăng xuất Google")
                            .on_click(context.message(WinMsg::LogoutGoogleSync)),
                    ))
                    .into(),
            );
        } else {
            sync_items.push(
                TextBlock::new()
                    .text("Đồng bộ lịch sử tiêu thụ qua My Drive/UsageFollow/ (scope drive.file). Tuyệt đối không tải lên sessionKey hay OAuth token.")
                    .font_size(11.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
            sync_items.push(
                Button::new()
                    .content(if sync.has_oauth_creds && sync.needs_sign_in_again() {
                        "Đăng nhập lại Google"
                    } else if sync.has_oauth_creds {
                        "Đăng nhập Google Drive Sync"
                    } else {
                        "Đăng nhập Google Drive (cần lưu OAuth bên dưới)"
                    })
                    .horizontal_alignment(HorizontalAlignment::Stretch)
                    .on_click(context.message(WinMsg::LoginGoogleSync))
                    .into(),
            );
        }

        // Editable device name
        sync_items.push(
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .column_spacing(6.0)
                .children((
                    TextBox::new()
                        .placeholder_text("Tên thiết bị (vd: PC-Work (Windows))")
                        .text(&self.sync_device_name)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::SyncDeviceNameChanged(v.to_string())
                        })),
                    Button::new()
                        .grid_column(1)
                        .content("Lưu tên máy")
                        .on_click(context.message(WinMsg::SaveSyncDeviceName)),
                ))
                .into(),
        );

        // Toggle sync_prompts
        sync_items.push(filter_pill(
            Button::new()
                .content(if sync.sync_prompts {
                    "Đồng bộ nội dung prompt: Bật"
                } else {
                    "Đồng bộ nội dung prompt: Tắt (chỉ đồng bộ % & model)"
                })
                .horizontal_alignment(HorizontalAlignment::Stretch)
                .on_click(context.message(WinMsg::ToggleSyncPrompts)),
            sync.sync_prompts,
        ));

        // Retention policy
        sync_items.push(
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(6.0)
                .children((
                    TextBlock::new()
                        .text("Lưu trữ:")
                        .font_size(11.5)
                        .foreground(Color::rgb(130, 135, 145))
                        .vertical_alignment(VerticalAlignment::Center),
                    filter_pill(
                        Button::new()
                            .content("90 ngày")
                            .on_click(
                                context.message(WinMsg::SetSyncRetention(RetentionPolicy::Days90)),
                            ),
                        sync.retention == RetentionPolicy::Days90,
                    ),
                    filter_pill(
                        Button::new()
                            .content("1 năm")
                            .on_click(
                                context.message(WinMsg::SetSyncRetention(RetentionPolicy::Days365)),
                            ),
                        sync.retention == RetentionPolicy::Days365,
                    ),
                    filter_pill(
                        Button::new()
                            .content("Tất cả")
                            .on_click(
                                context.message(WinMsg::SetSyncRetention(RetentionPolicy::All)),
                            ),
                        sync.retention == RetentionPolicy::All,
                    ),
                ))
                .into(),
        );

        if let Some(ref st_msg) = sync.last_status {
            sync_items.push(
                TextBlock::new()
                    .text(st_msg)
                    .font_size(11.0)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
        if let Some(ref err) = sync.error {
            sync_items.push(
                TextBlock::new()
                    .text(err)
                    .font_size(11.0)
                    .foreground(Color::rgb(220, 38, 38))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }

        // Connected devices list from devices.json
        if !sync.devices.is_empty() {
            sync_items.push(
                TextBlock::new()
                    .text("THIẾT BỊ ĐANG LIÊN THÔNG")
                    .font_size(11.0)
                    .font_weight(FontWeight::BOLD)
                    .foreground(Color::rgb(130, 135, 145))
                    .into(),
            );
            for dev in &sync.devices {
                let is_self = dev.device_id == sync.device_id;
                let tag = if is_self { " (Máy này)" } else { "" };
                let os_label = if dev.os.eq_ignore_ascii_case("macos") {
                    "macOS"
                } else if dev.os.eq_ignore_ascii_case("windows") {
                    "Windows"
                } else {
                    dev.os.as_str()
                };
                let seen = format_relative_iso(&dev.last_seen);
                sync_items.push(
                    Grid::new()
                        .columns([GridLength::STAR, GridLength::Auto])
                        .children((
                            TextBlock::new()
                                .text(&format!("{} [{}]{tag}", dev.device_name, os_label))
                                .font_size(11.5)
                                .font_weight(if is_self {
                                    FontWeight::SEMI_BOLD
                                } else {
                                    FontWeight::NORMAL
                                }),
                            TextBlock::new()
                                .grid_column(1)
                                .text(&seen)
                                .font_size(11.0)
                                .foreground(Color::rgb(130, 135, 145)),
                        ))
                        .into(),
                );
            }
        }

        // OAuth Client ID / Secret Expander
        let oauth_expander = Expander::new()
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .is_expanded(!sync.has_oauth_creds && !sync.signed_in)
            .header("Cấu hình Google OAuth (Client ID & Secret)")
            .content(
                StackPanel::new().spacing(8.0).children((
                    TextBlock::new()
                        .text("Tạo OAuth Client ID (Desktop app) trên Google Cloud Console với Google Drive API và dán vào đây (lưu mã hóa DPAPI).")
                        .font_size(11.5)
                        .foreground(Color::rgb(130, 135, 145))
                        .text_wrapping(TextWrapping::Wrap),
                    TextBox::new()
                        .placeholder_text("Google OAuth Client ID (...apps.googleusercontent.com)")
                        .text(&self.sync_client_id)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::SyncClientIdChanged(v.to_string())
                        })),
                    PasswordBox::new()
                        .placeholder_text("Google OAuth Client Secret (GOCSPX-...)")
                        .password(&self.sync_client_secret)
                        .on_password_changed(context.callback(|v: Rc<str>| {
                            WinMsg::SyncClientSecretChanged(v.to_string())
                        })),
                    Button::new()
                        .content("Lưu thông tin OAuth")
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .on_click(context.message(WinMsg::SaveSyncOAuthCreds)),
                )),
            );
        sync_items.push(oauth_expander.into());

        out.push(card_border(StackPanel::new().spacing(8.0).children(sync_items)));
        out
    }
}

fn format_relative_iso(iso: &str) -> String {
    let Ok(dt) = chrono::DateTime::parse_from_rfc3339(iso) else {
        return iso.to_string();
    };
    let secs = (chrono::Utc::now() - dt.with_timezone(&chrono::Utc)).num_seconds();
    if secs < 60 {
        "Vừa xong".to_string()
    } else if secs < 3600 {
        format!("{} phút trước", secs / 60)
    } else if secs < 86400 {
        format!("{} giờ trước", secs / 3600)
    } else {
        format!("{} ngày trước", secs / 86400)
    }
}

fn color_for_percent(p: f64) -> Color {
    if p >= 90.0 {
        Color::rgb(220, 38, 38)
    } else if p >= 70.0 {
        Color::rgb(217, 119, 6)
    } else {
        Color::rgb(22, 163, 74)
    }
}

fn provider_color(provider: &str) -> Color {
    match provider {
        "Claude" => Color::rgb(217, 119, 87),
        "Antigravity" => Color::rgb(59, 130, 246),
        "Gemini" => Color::rgb(16, 185, 129),
        "ChatGPT" => Color::rgb(16, 163, 127),
        _ => Color::rgb(130, 135, 145),
    }
}

fn section_header(title: &str, color: Color, right_status: &str) -> View {
    Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .children((
            TextBlock::new()
                .text(title)
                .font_size(12.0)
                .font_weight(FontWeight::BOLD)
                .foreground(color),
            TextBlock::new()
                .grid_column(1)
                .text(right_status)
                .font_size(11.5)
                .foreground(Color::rgb(130, 135, 145)),
        ))
        .into()
}

fn filter_pill(btn: Button, selected: bool) -> View {
    if selected {
        Border::new()
            .corner_radius(6.0)
            .border_thickness(Thickness::uniform(1.5))
            .border_brush(Color::rgb(59, 130, 246))
            .content(btn)
            .into()
    } else {
        btn.into()
    }
}

fn metric_row(title: &str, used_percent: f64, reset_text: &str) -> View {
    let pct = used_percent.clamp(0.0, 100.0);
    let rem = (100.0 - pct).max(0.0);
    let color = color_for_percent(pct);

    StackPanel::new()
        .spacing(4.0)
        .children((
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .children((
                    TextBlock::new()
                        .text(title)
                        .font_size(12.5)
                        .font_weight(FontWeight::SEMI_BOLD),
                    TextBlock::new()
                        .grid_column(1)
                        .text(&format!("{pct:.2}%"))
                        .font_size(12.5)
                        .font_weight(FontWeight::BOLD)
                        .foreground(color),
                )),
            ProgressBar::new()
                .minimum(0.0)
                .maximum(100.0)
                .value(pct)
                .show_error(pct >= 90.0)
                .show_paused(pct >= 70.0 && pct < 90.0),
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .children((
                    TextBlock::new()
                        .text(reset_text)
                        .font_size(11.0)
                        .foreground(Color::rgb(130, 135, 145)),
                    TextBlock::new()
                        .grid_column(1)
                        .text(&format!("Còn {rem:.2}%"))
                        .font_size(11.0)
                        .foreground(Color::rgb(130, 135, 145)),
                )),
        ))
        .into()
}

fn compact_event_row(ev: &UsageEvent) -> View {
    let is_prompt = ev.scope == "Prompt";
    let (delta_text, delta_col) = if is_prompt {
        (
            format!("Prompt · hạn mức {:.2}%", ev.new_percent),
            Color::rgb(59, 130, 246),
        )
    } else if ev.delta_percent > 0.0 {
        (
            format!("{:+.2}% → {:.2}%", ev.delta_percent, ev.new_percent),
            Color::rgb(220, 38, 38),
        )
    } else {
        (
            format!("{:+.2}% → {:.2}%", ev.delta_percent, ev.new_percent),
            Color::rgb(22, 163, 74),
        )
    };
    Grid::new()
        .columns([GridLength::STAR, GridLength::Auto, GridLength::Auto])
        .column_spacing(8.0)
        .children((
            TextBlock::new()
                .text(&format!("{} · {} ({})", ev.provider, ev.model, ev.surface))
                .font_size(11.5)
                .font_weight(FontWeight::SEMI_BOLD),
            TextBlock::new()
                .grid_column(1)
                .text(&delta_text)
                .font_size(11.5)
                .font_weight(FontWeight::SEMI_BOLD)
                .foreground(delta_col),
            TextBlock::new()
                .grid_column(2)
                .text(&ev.time_display)
                .font_size(11.0)
                .foreground(Color::rgb(130, 135, 145)),
        ))
        .into()
}

fn event_card(ev: &UsageEvent, own_device_id: &str) -> View {
    let is_prompt = ev.scope == "Prompt";
    let (delta_text, delta_col) = if is_prompt {
        (
            format!("Prompt · hạn mức {:.2}%", ev.new_percent),
            Color::rgb(59, 130, 246),
        )
    } else if ev.delta_percent > 0.0 {
        (
            format!(
                "{:+.2}% → {:.2}% (còn {:.2}%)",
                ev.delta_percent, ev.new_percent, ev.remaining_percent
            ),
            Color::rgb(220, 38, 38),
        )
    } else {
        (
            format!(
                "{:+.2}% → {:.2}% (còn {:.2}%)",
                ev.delta_percent, ev.new_percent, ev.remaining_percent
            ),
            Color::rgb(22, 163, 74),
        )
    };

    let mut items: Vec<View> = Vec::new();

    // Row 1: time_display | provider · account_label | surface
    items.push(
        Grid::new()
            .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
            .column_spacing(8.0)
            .children((
                TextBlock::new()
                    .text(&ev.time_display)
                    .font_size(11.0)
                    .foreground(Color::rgb(130, 135, 145)),
                TextBlock::new()
                    .grid_column(1)
                    .text(&format!("{} · {}", ev.provider, ev.account_label))
                    .font_size(11.5)
                    .font_weight(FontWeight::BOLD)
                    .foreground(provider_color(&ev.provider)),
                TextBlock::new()
                    .grid_column(2)
                    .text(&ev.surface)
                    .font_size(11.0)
                    .foreground(Color::rgb(130, 135, 145)),
            ))
            .into(),
    );

    if !ev.device_name.trim().is_empty() {
        let badge_color = if ev.device_id == own_device_id {
            Color::rgb(59, 130, 246)
        } else {
            Color::rgb(16, 185, 129)
        };
        let suffix = if ev.device_id == own_device_id {
            " · Máy này"
        } else {
            " · Đồng bộ"
        };
        items.push(
            TextBlock::new()
                .text(&format!("Thiết bị: {}{suffix}", ev.device_name))
                .font_size(10.5)
                .foreground(badge_color)
                .into(),
        );
    }

    // Row 2: model · Effort: effort | delta -> new% (còn rem%)
    items.push(
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .column_spacing(8.0)
            .children((
                TextBlock::new()
                    .text(&format!("{} · Effort: {}", ev.model, ev.effort))
                    .font_size(12.0)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .text_wrapping(TextWrapping::Wrap),
                TextBlock::new()
                    .grid_column(1)
                    .text(&delta_text)
                    .font_size(11.5)
                    .font_weight(FontWeight::BOLD)
                    .foreground(delta_col),
            ))
            .into(),
    );

    if let Some(title) = &ev.conversation_title {
        let t = title.trim();
        let is_usage_page = t.eq_ignore_ascii_case("Cách sử dụng")
            || t.eq_ignore_ascii_case("Usage")
            || t.eq_ignore_ascii_case("Gemini");
        if !t.is_empty() && !is_usage_page {
            items.push(
                TextBlock::new()
                    .text(&format!("💬 Hội thoại: {t}"))
                    .font_size(11.5)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
    }

    if let Some(prompt) = &ev.prompt_content {
        let p = prompt.trim();
        if !p.is_empty() {
            items.push(
                TextBlock::new()
                    .text(&format!("▸ Prompt: {p}"))
                    .font_size(11.5)
                    .foreground(Color::rgb(130, 135, 145))
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
    }

    card_border(StackPanel::new().spacing(5.0).children(items))
}

fn kpi_tile(title: &str, color: Color, big_value: &str, sub1: &str, sub2: &str) -> Border {
    Border::new()
        .corner_radius(8.0)
        .border_thickness(Thickness::uniform(1.0))
        .border_brush(Color::argb(40, 128, 128, 128))
        .background(Color::argb(20, 128, 128, 128))
        .padding(Thickness::uniform(12.0))
        .content(
            StackPanel::new().spacing(3.0).children((
                TextBlock::new()
                    .text(title)
                    .font_size(11.0)
                    .font_weight(FontWeight::BOLD)
                    .foreground(color),
                TextBlock::new()
                    .text(big_value)
                    .font_size(18.0)
                    .font_weight(FontWeight::BOLD),
                TextBlock::new()
                    .text(sub1)
                    .font_size(11.0)
                    .foreground(Color::rgb(130, 135, 145)),
                TextBlock::new()
                    .text(sub2)
                    .font_size(11.0)
                    .foreground(Color::rgb(130, 135, 145)),
            )),
        )
}

fn card_border(content: impl Into<View>) -> View {
    Border::new()
        .corner_radius(8.0)
        .border_thickness(Thickness::uniform(1.0))
        .border_brush(Color::argb(40, 128, 128, 128))
        .background(Color::argb(20, 128, 128, 128))
        .padding(Thickness::uniform(12.0))
        .content(content)
        .into()
}

pub fn run_app(
    claude_svc: UsageService,
    agy_svc: AntigravityService,
    gemini_svc: GeminiService,
    aistudio_svc: crate::aistudio_service::AiStudioService,
    chatgpt_svc: crate::chatgpt_service::ChatGptService,
    updater_svc: UpdaterService,
    sync_svc: SyncService,
    notify_svc: NotificationService,
    db: Arc<Mutex<UsageDatabase>>,
) {
    let services = SharedServices {
        claude: claude_svc,
        agy: agy_svc,
        gemini: gemini_svc,
        aistudio: aistudio_svc,
        chatgpt: chatgpt_svc,
        updater: updater_svc,
        sync: sync_svc,
        notify: notify_svc,
        db,
        icon_path: ensure_icon_path(),
    };
    let _ = App::run_application::<UsageFollowApp>(services);
}
