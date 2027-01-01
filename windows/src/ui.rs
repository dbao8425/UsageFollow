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
    GWL_EXSTYLE, GWL_STYLE, HWND_TOPMOST, SPI_GETWORKAREA, SWP_FRAMECHANGED, SWP_NOACTIVATE, SWP_SHOWWINDOW,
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

const POPUP_WIDTH_DIP: f64 = POPUP_WIDTH;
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

fn apply_tray_popup_style(anchor: Option<(i32, i32)>, height_dip: f64) -> bool {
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

        let (x, y, w_px, h_px) = popup_rect(hwnd, anchor, height_dip);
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

/// Popup position and size in pixels; the height never exceeds the work area.
unsafe fn popup_rect(
    hwnd: HWND,
    anchor: Option<(i32, i32)>,
    height_dip: f64,
) -> (i32, i32, i32, i32) {
    let scale = GetDpiForWindow(hwnd).max(96) as f64 / 96.0;
    let work_area = get_work_area();
    let width = (POPUP_WIDTH_DIP * scale).round() as i32;
    let height = ((height_dip * scale).round() as i32).min(work_area.bottom - work_area.top - 24);
    let (x, y) = compute_popup_pos(anchor, width, height);
    (x, y, width, height)
}

fn resize_popup(anchor: Option<(i32, i32)>, height_dip: f64) {
    if let Some(hwnd) = find_own_popup_hwnd() {
        unsafe {
            let (x, y, width, height) = popup_rect(hwnd, anchor, height_dip);
            SetWindowPos(hwnd, HWND_TOPMOST, x, y, width, height, SWP_NOACTIVATE);
        }
    }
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
use crate::home_ui::{self, POPUP_WIDTH};
use crate::overview_ui::provider_logo_view;
use crate::tile_grid::{self, Tile, TileId, TileStyle};
use crate::storage;
use crate::sync_service::{RetentionPolicy, SyncService, SyncStateSnapshot};
use crate::updater::{UpdateChannel, UpdaterService, UpdaterState, CURRENT_VERSION};
use crate::usage_service::{ClaudeAccountState, UsageService};

const EMBEDDED_ICON: &[u8] = include_bytes!("../app_icon.ico");

fn ensure_icon_path() -> PathBuf {
    let dir = storage::app_data_dir();
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join("app_icon.ico");
    // Also replaces the copy an older version left behind.
    if !std::fs::read(&path).is_ok_and(|saved| saved == EMBEDDED_ICON) {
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
        #[cfg(feature = "preview")]
        _context.show_window("main");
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
            .tooltip("Usage Follow v2.8.4 (Bấm để mở popup)")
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
    /// Tracked through the browser extension only.
    Web(TileId),
    History,
    Settings,
}

impl ActiveTab {
    fn for_tile(id: TileId) -> Self {
        match id {
            TileId::Claude => ActiveTab::Claude,
            TileId::Antigravity => ActiveTab::Antigravity,
            TileId::Gemini => ActiveTab::Gemini,
            TileId::AiStudio => ActiveTab::AiStudio,
            TileId::ChatGpt => ActiveTab::ChatGpt,
            TileId::Activity => ActiveTab::History,
            web => ActiveTab::Web(web),
        }
    }

    fn tile(self) -> Option<TileId> {
        match self {
            ActiveTab::Claude => Some(TileId::Claude),
            ActiveTab::Antigravity => Some(TileId::Antigravity),
            ActiveTab::Gemini => Some(TileId::Gemini),
            ActiveTab::AiStudio => Some(TileId::AiStudio),
            ActiveTab::ChatGpt => Some(TileId::ChatGpt),
            ActiveTab::Web(id) => Some(id),
            ActiveTab::Overview | ActiveTab::History | ActiveTab::Settings => None,
        }
    }
}

/// A tile being moved or resized. `base` is the layout from before, restored if the drag is lost.
struct BoardDrag {
    id: TileId,
    is_resize: bool,
    start: (f64, f64),
    offset: (f64, f64),
    base: Vec<Tile>,
}

const LAYOUT_KEY: &str = "windows_home_tiles";
const HEADER_HEIGHT: f64 = 60.0;
const FOOTER_HEIGHT: f64 = 48.0;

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
    const ALL: [HistoryFilter; 6] = [
        HistoryFilter::All,
        HistoryFilter::Claude,
        HistoryFilter::Antigravity,
        HistoryFilter::Gemini,
        HistoryFilter::AiStudio,
        HistoryFilter::ChatGpt,
    ];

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

    #[allow(unused_mut)]
    let mut snapshot = Snapshot {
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
    };
    #[cfg(feature = "preview")]
    crate::preview::fill_accounts(
        &mut snapshot.claude_accounts,
        &mut snapshot.agy,
        &mut snapshot.agy_saved_accounts,
        &mut snapshot.gemini,
        &mut snapshot.chatgpt,
        &mut snapshot.aistudio,
    );
    snapshot
}

#[derive(Clone)]
enum WinMsg {
    GoHome,
    GoToHistory,
    OpenTile(TileId),
    ToggleEdit,
    ShowTile(TileId),
    ResetTiles,
    BoardPressed(f64, f64),
    BoardMoved(f64, f64),
    BoardReleased(f64, f64),
    BoardCanceled,
    RefreshAll,
    PollTick,
    SnapshotTick,
    ApplyPopupStyle,
    FocusCheckTick,
    ThemePicked(Option<usize>),
    NotificationsSet(bool),
    SyncPromptsSet(bool),
    ChannelPicked(Option<usize>),
    RetentionPicked(Option<usize>),
    HistoryFilterPicked(Option<usize>),
    DeviceFilterPicked(Option<usize>),
    AskDelete(PendingDelete),
    ConfirmDelete,
    CancelDelete,
    ExpandedChanged(&'static str, bool),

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
    tiles: Vec<Tile>,
    is_editing: bool,
    drag: Option<BoardDrag>,
    /// Latest events of the provider whose detail page is open.
    detail_events: Vec<UsageEvent>,
    popup_height: f64,
    pending_delete: Option<PendingDelete>,
    /// Expanders the user opened or closed, by title.
    expanded: std::collections::HashMap<&'static str, bool>,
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
        self.load_detail_events();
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
        let mut tiles = input
            .services
            .db
            .lock()
            .ok()
            .and_then(|d| d.get_sync_state(LAYOUT_KEY))
            .map(|json| tile_grid::from_json(&json))
            .unwrap_or_else(tile_grid::default_tiles);
        // Closing the popup while editing leaves empty rows behind.
        tile_grid::collapse_empty_rows(&mut tiles);
        let popup_height = home_height(&tiles, false);
        let saved_client_id = input.services.sync.get_saved_client_id();
        let saved_device_name = snapshot.sync.device_name.clone();
        let saved_aistudio_project = snapshot.aistudio.project_id.clone();
        let saved_aistudio_limit = snapshot.aistudio.daily_limit.to_string();

        #[allow(unused_mut)]
        let mut window = Self {
            services: input.services.clone(),
            tab: ActiveTab::Overview,
            tiles,
            is_editing: false,
            drag: None,
            detail_events: Vec::new(),
            popup_height,
            pending_delete: None,
            expanded: Default::default(),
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
        };
        #[cfg(feature = "preview")]
        window.apply_preview();
        window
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
            WinMsg::GoHome => self.open_tab(ActiveTab::Overview),
            WinMsg::GoToHistory => self.open_tab(ActiveTab::History),
            WinMsg::OpenTile(id) => self.open_tab(ActiveTab::for_tile(id)),
            WinMsg::ToggleEdit => {
                if self.is_editing {
                    tile_grid::collapse_empty_rows(&mut self.tiles);
                    self.save_tiles();
                }
                self.drag = None;
                self.is_editing = !self.is_editing;
                self.fit_popup();
            }
            WinMsg::ShowTile(id) => {
                tile_grid::show(&mut self.tiles, id);
                self.save_tiles();
            }
            WinMsg::ResetTiles => {
                self.tiles = tile_grid::default_tiles();
                self.save_tiles();
            }
            WinMsg::BoardPressed(x, y) => self.board_pressed(x, y),
            WinMsg::BoardMoved(x, y) => self.board_moved(x, y),
            WinMsg::BoardReleased(x, y) => {
                self.board_moved(x, y);
                self.board_released();
            }
            WinMsg::BoardCanceled => {
                if let Some(drag) = self.drag.take() {
                    self.tiles = drag.base;
                }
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
                    if apply_tray_popup_style(self.anchor, self.popup_height) {
                        self.popup_styled = true;
                    } else if self.opened_at.elapsed() < Duration::from_secs(2) {
                        self._style_timer = context
                            .set_timeout(Duration::from_millis(30), WinMsg::ApplyPopupStyle);
                    }
                }
            }
            WinMsg::FocusCheckTick => {
                if self.opened_at.elapsed() >= Duration::from_millis(450)
                    && !cfg!(feature = "preview")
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
            // Controls also report changes made by the app itself, so only act on a new value.
            WinMsg::ThemePicked(index) => {
                self.theme = match index {
                    Some(1) => WindowTheme::Light,
                    Some(2) => WindowTheme::Dark,
                    _ => WindowTheme::System,
                };
            }
            WinMsg::NotificationsSet(is_on) => {
                if is_on != self.snapshot.notifications_enabled {
                    self.update(WinMsg::ToggleNotifications, context);
                }
            }
            WinMsg::SyncPromptsSet(is_on) => {
                if is_on != self.snapshot.sync.sync_prompts {
                    self.update(WinMsg::ToggleSyncPrompts, context);
                }
            }
            WinMsg::ChannelPicked(index) => {
                let channel = if index == Some(1) { UpdateChannel::Beta } else { UpdateChannel::Stable };
                if index.is_some() && channel != self.snapshot.updater.channel {
                    self.update(WinMsg::SetUpdateChannel(channel), context);
                }
            }
            WinMsg::HistoryFilterPicked(index) => {
                if let Some(&filter) = index.and_then(|i| HistoryFilter::ALL.get(i)) {
                    if filter != self.history_filter {
                        self.update(WinMsg::SetHistoryFilter(filter), context);
                    }
                }
            }
            WinMsg::DeviceFilterPicked(index) => {
                let filter = if index == Some(1) { DeviceFilter::ThisDevice } else { DeviceFilter::AllDevices };
                if index.is_some() && filter != self.device_filter {
                    self.update(WinMsg::SetDeviceFilter(filter), context);
                }
            }
            // A shorter retention deletes older history right away, so ask first when there is any.
            WinMsg::RetentionPicked(index) => {
                let Some(&(policy, _)) = index.and_then(|i| RETENTION_CHOICES.get(i)) else {
                    return;
                };
                if policy == self.snapshot.sync.retention {
                    self.pending_delete = None;
                    return;
                }
                let count = match (policy.days(), self.services.db.lock()) {
                    (Some(days), Ok(db)) => db.count_old_events(days),
                    _ => 0,
                };
                if count > 0 {
                    self.pending_delete = Some(PendingDelete::Retention(policy, count));
                } else {
                    self.update(WinMsg::SetSyncRetention(policy), context);
                }
            }
            WinMsg::AskDelete(pending) => self.pending_delete = Some(pending),
            WinMsg::CancelDelete => self.pending_delete = None,
            WinMsg::ExpandedChanged(title, is_open) => {
                self.expanded.insert(title, is_open);
            }
            WinMsg::ConfirmDelete => match self.pending_delete.take() {
                Some(PendingDelete::Retention(policy, _)) => {
                    self.update(WinMsg::SetSyncRetention(policy), context);
                }
                Some(PendingDelete::AllHistory) => self.update(WinMsg::ClearHistory, context),
                None => {}
            },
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
                if self.snapshot.claude_accounts.iter().any(|a| a.id == id && a.enabled == enabled) {
                    return;
                }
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
                if self.snapshot.gemini.accounts.iter().any(|a| a.id == id && a.enabled == enabled) {
                    return;
                }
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
            WinMsg::OpenSettings => self.open_tab(ActiveTab::Settings),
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
                        "Đã bật thông báo hạn mức.".to_string()
                    } else {
                        "Đã tắt thông báo hạn mức.".to_string()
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
                    format!(
                        "Giữ lịch sử trên máy: {}.",
                        RETENTION_CHOICES.iter().find(|(p, _)| *p == policy).map_or("", |(_, label)| label)
                    ),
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
        let sections: Vec<View> = match self.tab {
            ActiveTab::Overview => return self.build_home(input, context, is_loading),
            ActiveTab::History => self.build_history_sections(context),
            ActiveTab::Settings => self.build_settings_sections(context),
            ActiveTab::Claude
            | ActiveTab::Antigravity
            | ActiveTab::Gemini
            | ActiveTab::AiStudio
            | ActiveTab::ChatGpt
            | ActiveTab::Web(_) => self.build_detail_sections(context),
        };
        let title = match self.tab {
            ActiveTab::History => "Lịch sử",
            ActiveTab::Settings => "Cài đặt",
            tab => tab.tile().map_or("", TileId::name),
        };
        self.build_page(title, sections, is_loading, context)
    }
}

/// Height of the home page in DIPs.
fn home_height(tiles: &[Tile], is_editing: bool) -> f64 {
    let rows = tile_grid::row_count(tiles).max(1) + if is_editing { 1 } else { 0 };
    let board = home_ui::cell_origin(0, rows).1 - home_ui::GAP;
    // Room for up to two lines of "add tile" buttons.
    let add_buttons = if is_editing { 84.0 } else { 0.0 };
    HEADER_HEIGHT + board + add_buttons + home_ui::PAGE_PADDING + FOOTER_HEIGHT
}

/// Label with an optional second line on the left, a control on the right.
fn setting_row(label: &str, subtitle: &str, control: impl Into<View>) -> View {
    let mut lines: Vec<View> = vec![home_ui::text(label, 14.0).into()];
    lines.extend(subtitle.lines().map(|line| home_ui::dim(line, 12.0).into()));
    Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .column_spacing(12.0)
        .children((
            StackPanel::new()
                .vertical_alignment(VerticalAlignment::Center)
                .children(lines),
            Border::new()
                .grid_column(1)
                .vertical_alignment(VerticalAlignment::Center)
                .content(control),
        ))
        .into()
}

/// Read-only line: label and detail on the left, a value on the right.
fn info_row(label: &str, detail: &str, value: &str) -> View {
    setting_row(label, detail, home_ui::dim(value, 12.0))
}

/// An account with its on/off switch and remove button.
fn account_row(
    label: &str,
    subtitle: &str,
    tracking: Option<(bool, Callback<bool>)>,
    on_remove: Option<Callback<()>>,
) -> View {
    let mut controls: Vec<View> = Vec::new();
    if let Some((is_on, on_toggled)) = tracking {
        controls.push(toggle(&format!("Theo dõi {label}"), is_on, on_toggled));
    }
    if let Some(on_remove) = on_remove {
        controls.push(home_ui::icon_button("\u{E74D}", &format!("Xoá {label}"), on_remove));
    }
    setting_row(
        label,
        subtitle,
        StackPanel::new()
            .orientation(Orientation::Horizontal)
            .spacing(4.0)
            .children(controls),
    )
}

fn rows_card(rows: Vec<View>) -> View {
    home_ui::card(StackPanel::new().spacing(12.0).children(rows)).into()
}

fn wide_button(label: &str, is_primary: bool) -> Button {
    let button = Button::new()
        .content(label)
        .horizontal_alignment(HorizontalAlignment::Stretch);
    if is_primary { button.style(ButtonStyle::Accent) } else { button }
}

fn field_with_button(field: PasswordBox, button: Button) -> View {
    Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .column_spacing(home_ui::GAP)
        .children((field, button.grid_column(1)))
        .into()
}

fn note(text: &str) -> View {
    home_ui::dim(text, 12.0).text_wrapping(TextWrapping::Wrap).into()
}

fn notice_bar(notice: &Option<(bool, String)>) -> Option<View> {
    let (is_error, message) = notice.as_ref()?;
    let severity = if *is_error { InfoBarSeverity::Error } else { InfoBarSeverity::Success };
    Some(
        InfoBar::new()
            .severity(severity)
            .is_open(true)
            .is_closable(false)
            .message(message)
            .into(),
    )
}

fn with_plan(plan: Option<&str>, status: &str) -> String {
    let Some(plan) = plan.map(str::trim).filter(|p| !p.is_empty()) else {
        return status.to_string();
    };
    let (first, rest) = plan.split_at(plan.chars().next().map_or(0, char::len_utf8));
    format!("Gói {}{rest} · {status}", first.to_uppercase())
}

fn updated_text(time: Option<chrono::DateTime<chrono::Local>>, fallback: &str) -> String {
    time.map_or_else(|| fallback.to_string(), |t| format!("Cập nhật {}", t.format("%H:%M")))
}

/// Account name on the first line (when known), status on the second.
fn two_lines(first: Option<&str>, second: &str) -> String {
    match first.filter(|f| !f.trim().is_empty()) {
        Some(first) => format!("{first}\n{second}"),
        None => second.to_string(),
    }
}

fn toggle(name: &str, is_on: bool, on_toggled: Callback<bool>) -> View {
    ToggleSwitch::new()
        .automation_name(name)
        .is_on(is_on)
        .on_content("")
        .off_content("")
        .min_width(0.0)
        .on_toggled(on_toggled)
        .into()
}

fn push_messages(rows: &mut Vec<View>, status: Option<&str>, error: Option<&str>) {
    if let Some(error) = error {
        rows.push(
            home_ui::text(error, 12.0)
                .foreground(ThemeBrush::SystemCritical)
                .text_wrapping(TextWrapping::Wrap)
                .into(),
        );
    } else if let Some(status) = status {
        rows.push(home_ui::dim(status, 12.0).text_wrapping(TextWrapping::Wrap).into());
    }
}

/// One line of the history list.
fn event_row(ev: &UsageEvent, own_device_id: &str) -> View {
    let delta = if ev.delta_percent > 0.0 {
        format!("+{}%", (ev.delta_percent * 100.0).round() / 100.0)
    } else {
        String::new()
    };
    let mut details = vec![ev.project.as_deref().unwrap_or(""), ev.model.as_str(), ev.effort.as_str()];
    details.retain(|d| !d.trim().is_empty() && *d != ev.provider);
    let age = format_relative_iso(&ev.timestamp);
    details.push(&age);
    if ev.device_id != own_device_id && !ev.device_name.trim().is_empty() {
        details.push(&ev.device_name);
    }
    Grid::new()
        .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
        .column_spacing(10.0)
        .children((
            Border::new()
                .vertical_alignment(VerticalAlignment::Top)
                .margin(Thickness::new(0.0, 2.0, 0.0, 0.0))
                .content(provider_logo_view(&ev.provider, 16.0)),
            StackPanel::new().grid_column(1).children((
                home_ui::text(&crate::overview_stats::clean_event_title(ev), 14.0),
                home_ui::dim(&details.join(" · "), 12.0),
            )),
            home_ui::strong(&delta, 14.0).grid_column(2),
        ))
        .into()
}

const RETENTION_CHOICES: [(RetentionPolicy, &str); 3] = [
    (RetentionPolicy::Days90, "90 ngày"),
    (RetentionPolicy::Days365, "1 năm"),
    (RetentionPolicy::All, "Tất cả"),
];

/// A deletion waiting for the user to confirm.
#[derive(Clone, Copy)]
enum PendingDelete {
    /// The shorter retention and how many events it would delete.
    Retention(RetentionPolicy, usize),
    AllHistory,
}

// Home, tile editing and page frame
impl MainWindow {
    fn open_tab(&mut self, tab: ActiveTab) {
        self.tab = tab;
        self.is_editing = false;
        self.drag = None;
        self.pending_delete = None;
        self.load_detail_events();
        self.fit_popup();
    }

    fn load_detail_events(&mut self) {
        self.detail_events = match (self.tab.tile(), self.services.db.lock()) {
            (Some(id), Ok(db)) => db
                .query_events_filtered(Some(id.name()), None, None, 40)
                .into_iter()
                .filter(|e| e.scope != "UsageSync")
                .take(5)
                .collect(),
            _ => Vec::new(),
        };
    }

    #[cfg(feature = "preview")]
    fn apply_preview(&mut self) {
        self.theme = crate::preview::theme();
        let page = crate::preview::page();
        for id in [TileId::Grok, TileId::DeepSeek] {
            tile_grid::show(&mut self.tiles, id);
        }
        self.tab = match page.as_str() {
            "settings" => ActiveTab::Settings,
            "history" => ActiveTab::History,
            name => TileId::ALL
                .into_iter()
                .find(|id| id.name() == name)
                .map_or(ActiveTab::Overview, ActiveTab::for_tile),
        };
        self.is_editing = page == "edit";
        self.load_detail_events();
        self.popup_height = match self.tab {
            ActiveTab::Overview => home_height(&self.tiles, self.is_editing),
            _ => POPUP_HEIGHT_DIP,
        };
    }

    /// Resizes the popup to the current page.
    fn fit_popup(&mut self) {
        let height = match self.tab {
            ActiveTab::Overview => home_height(&self.tiles, self.is_editing),
            _ => POPUP_HEIGHT_DIP,
        };
        if height != self.popup_height {
            self.popup_height = height;
            resize_popup(self.anchor, height);
        }
    }

    fn save_tiles(&mut self) {
        if let Ok(db) = self.services.db.lock() {
            db.set_sync_state(LAYOUT_KEY, &tile_grid::to_json(&self.tiles));
        }
        self.fit_popup();
    }

    fn quota_for(&self, id: TileId) -> home_ui::ToolQuota {
        #[cfg(feature = "preview")]
        if let Some(quota) = crate::preview::quota(id) {
            return quota;
        }
        let snap = &self.snapshot;
        match id {
            TileId::Claude => home_ui::claude_quota(&snap.claude_accounts),
            TileId::Antigravity => home_ui::antigravity_quota(snap.agy.as_ref()),
            TileId::Gemini => home_ui::gemini_quota(&snap.gemini),
            TileId::AiStudio => home_ui::aistudio_quota(&snap.aistudio),
            TileId::ChatGpt => home_ui::chatgpt_quota(&snap.chatgpt),
            TileId::Activity => home_ui::ToolQuota::default(),
            web => {
                let turns = |hours| {
                    self.services
                        .db
                        .lock()
                        .map(|d| d.count_provider_events(web.name(), hours))
                        .unwrap_or(0)
                };
                home_ui::web_quota(&crate::web_ai::status(web.name()), turns(5), turns(168))
            }
        }
    }

    fn board_pressed(&mut self, x: f64, y: f64) {
        let hit = self.tiles.iter().filter(|t| t.visible).find_map(|t| {
            let (left, top) = home_ui::cell_origin(t.col, t.row);
            let (width, height) = home_ui::tile_size(t);
            let (dx, dy) = (x - left, y - top);
            // The remove badge hangs a little over the top left corner.
            let inside = dx >= -home_ui::BADGE_OVERHANG
                && dy >= -home_ui::BADGE_OVERHANG
                && dx < width
                && dy < height;
            inside.then_some((t.id, dx, dy, width - dx, height - dy))
        });
        let Some((id, from_left, from_top, from_right, from_bottom)) = hit else {
            return;
        };
        if from_left < 16.0 && from_top < 16.0 {
            tile_grid::hide(&mut self.tiles, id);
            self.save_tiles();
            return;
        }
        self.drag = Some(BoardDrag {
            id,
            is_resize: from_right < 24.0 && from_bottom < 24.0,
            start: (x, y),
            offset: (0.0, 0.0),
            base: self.tiles.clone(),
        });
    }

    fn board_moved(&mut self, x: f64, y: f64) {
        let Some(drag) = &mut self.drag else {
            return;
        };
        drag.offset = (x - drag.start.0, y - drag.start.1);
        let Some(tile) = drag.base.iter().find(|t| t.id == drag.id) else {
            return;
        };
        let steps = (
            (drag.offset.0 / (home_ui::CELL_WIDTH + home_ui::GAP)).round() as i32,
            (drag.offset.1 / (home_ui::CELL_HEIGHT + home_ui::GAP)).round() as i32,
        );
        self.tiles = if drag.is_resize {
            let (cols, rows) = tile.span();
            let style = style_for(drag.id, cols + steps.0, rows + steps.1);
            tile_grid::placing(&drag.base, drag.id, style, tile.col, tile.row)
        } else {
            let last_row = tile_grid::row_count(&drag.base);
            let row = (tile.row + steps.1).min(last_row);
            tile_grid::placing(&drag.base, drag.id, tile.style, tile.col + steps.0, row)
        };
    }

    fn board_released(&mut self) {
        let Some(drag) = self.drag.take() else {
            return;
        };
        // A click on the corner, without dragging, steps to the next size.
        let is_click = drag.offset.0.abs() < 4.0 && drag.offset.1.abs() < 4.0;
        if drag.is_resize && is_click {
            if let Some(tile) = drag.base.iter().find(|t| t.id == drag.id) {
                let style = next_style(tile.id, tile.style);
                self.tiles =
                    tile_grid::placing(&drag.base, tile.id, style, tile.col, tile.row);
            }
        }
        self.save_tiles();
    }

    fn build_home(
        &self,
        input: &MainWindowInput,
        context: &mut ViewContext<Self>,
        is_loading: bool,
    ) -> View {
        let has_update = self.snapshot.updater.available.is_some();
        let header = if self.is_editing {
            page_header(None, "Chỉnh sửa thẻ", Vec::new())
        } else {
            page_header(
                Some(CURRENT_VERSION),
                "Usage Follow",
                vec![
                    ProgressRing::new()
                        .is_active(is_loading)
                        .width(16.0)
                        .height(16.0)
                        .into(),
                    home_ui::icon_button("\u{E72C}", "Làm mới", context.message(WinMsg::RefreshAll)),
                    if has_update {
                        Button::new()
                            .style(ButtonStyle::Accent)
                            .content("Có bản mới")
                            .on_click(context.message(WinMsg::OpenSettings))
                            .into()
                    } else {
                        home_ui::icon_button(
                            "\u{E896}",
                            "Cập nhật",
                            context.message(WinMsg::OpenSettings),
                        )
                    },
                ],
            )
        };

        let mut body: Vec<View> = vec![self.build_board(context)];
        if self.is_editing {
            body.push(self.build_add_buttons(context));
        }
        let footer_buttons: Vec<View> = if self.is_editing {
            vec![
                Button::new()
                    .content("Đặt lại")
                    .on_click(context.message(WinMsg::ResetTiles))
                    .into(),
                Button::new()
                    .style(ButtonStyle::Accent)
                    .content("Xong")
                    .on_click(context.message(WinMsg::ToggleEdit))
                    .into(),
            ]
        } else {
            vec![
                home_ui::icon_button("\u{E81C}", "Lịch sử", context.message(WinMsg::GoToHistory)),
                home_ui::icon_button("\u{E70F}", "Chỉnh sửa thẻ", context.message(WinMsg::ToggleEdit)),
                home_ui::icon_button("\u{E713}", "Cài đặt", context.message(WinMsg::OpenSettings)),
                home_ui::icon_button("\u{E7E8}", "Thoát", input.on_quit.clone()),
            ]
        };
        let status = if self.is_editing {
            "Kéo để di chuyển, kéo góc để đổi cỡ".to_string()
        } else if !crate::ingest_server::is_listening() {
            "Chưa mở được cổng 47821".to_string()
        } else {
            match self.last_updated() {
                Some(time) => format!("Đã kết nối · cập nhật {time}"),
                None => "Đã kết nối".to_string(),
            }
        };

        page_frame(
            header,
            body,
            Some((status, footer_buttons)),
        )
    }

    fn last_updated(&self) -> Option<String> {
        let snap = &self.snapshot;
        let claude = snap.claude_accounts.iter().filter_map(|a| a.last_updated).max();
        let agy = snap.agy.as_ref().and_then(|a| a.last_updated);
        [claude, agy, snap.gemini.last_updated, snap.chatgpt.last_updated]
            .into_iter()
            .flatten()
            .max()
            .map(|t| t.format("%H:%M").to_string())
    }

    fn build_board(&self, context: &mut ViewContext<Self>) -> View {
        let rows = tile_grid::row_count(&self.tiles)
            .max(self.drag.as_ref().map_or(0, |d| tile_grid::row_count(&d.base)))
            .max(1)
            + if self.is_editing { 1 } else { 0 };
        let height = home_ui::cell_origin(0, rows).1 - home_ui::GAP;
        let latest_age = self
            .snapshot
            .overview_stats
            .recent
            .first()
            .map(|e| format_relative_iso(&e.timestamp))
            .unwrap_or_default();

        // One child per tile in a fixed order, so every tile keeps its identity while others move.
        let mut children: Vec<View> = Vec::new();
        if self.is_editing {
            children.push(empty_slots(&self.tiles, rows));
        }
        for id in TileId::ALL {
            let Some(tile) = self.tiles.iter().find(|t| t.id == id && t.visible) else {
                children.push(Border::new().width(0.0).height(0.0).into());
                continue;
            };
            let quota = self.quota_for(id);
            let face =
                home_ui::tile_face(tile, &quota, &self.snapshot.overview_stats, &latest_age);
            let (x, y) = home_ui::cell_origin(tile.col, tile.row);
            let moving = self.drag.as_ref().filter(|d| d.id == id && !d.is_resize);
            let frame = home_ui::tile_frame(tile, &quota);
            // While editing, an outer box carries the remove badge: the rounded frame would clip it.
            let frame = if self.is_editing {
                home_ui::edit_frame(tile, frame.content(home_ui::resize_mark(face)))
            } else {
                frame.content(
                    Button::new()
                        .style(ButtonStyle::Subtle)
                        .padding(0.0)
                        .automation_name(id.name())
                        .horizontal_alignment(HorizontalAlignment::Stretch)
                        .vertical_alignment(VerticalAlignment::Stretch)
                        .horizontal_content_alignment(HorizontalAlignment::Stretch)
                        .vertical_content_alignment(VerticalAlignment::Stretch)
                        .content(face)
                        .on_click(context.message(WinMsg::OpenTile(id))),
                )
            };
            let frame = match moving {
                // Follows the pointer from where it was picked up; the others glide to their cells.
                Some(drag) => {
                    let (x, y) = drag
                        .base
                        .iter()
                        .find(|t| t.id == id)
                        .map_or((x, y), |t| home_ui::cell_origin(t.col, t.row));
                    frame
                        .translation(x + drag.offset.0, y + drag.offset.1)
                        .translation_transition(Duration::ZERO)
                        .opacity(0.92)
                }
                None => frame
                    .translation(x, y)
                    .translation_transition(Duration::from_millis(180)),
            };
            children.push(frame.into());
        }

        let grid = Grid::new()
            .width(home_ui::CONTENT_WIDTH)
            .height(height)
            .children(children);
        if !self.is_editing {
            return grid.into();
        }
        Border::new()
            .background(Color::transparent())
            .capture_pointer_on_press(true)
            .on_pointer_pressed(context.callback(|e: PointerEventInfo| WinMsg::BoardPressed(e.x, e.y)))
            .on_pointer_moved(context.callback(|e: PointerEventInfo| WinMsg::BoardMoved(e.x, e.y)))
            .on_pointer_released(context.callback(|e: PointerEventInfo| WinMsg::BoardReleased(e.x, e.y)))
            .on_pointer_canceled(context.message(WinMsg::BoardCanceled))
            .content(grid)
            .into()
    }

    fn build_add_buttons(&self, context: &mut ViewContext<Self>) -> View {
        let hidden: Vec<TileId> = TileId::ALL
            .into_iter()
            .filter(|id| !self.tiles.iter().any(|t| t.id == *id && t.visible))
            .collect();
        let lines: Vec<View> = hidden
            .chunks(3)
            .map(|line| {
                let buttons: Vec<View> = line
                    .iter()
                    .map(|&id| {
                        Button::new()
                            .content(format!("+ {}", id.name()).as_str())
                            .on_click(context.message(WinMsg::ShowTile(id)))
                            .into()
                    })
                    .collect();
                StackPanel::new()
                    .orientation(Orientation::Horizontal)
                    .spacing(6.0)
                    .children(buttons)
                    .into()
            })
            .collect();
        StackPanel::new().spacing(6.0).children(lines).into()
    }

    fn build_detail_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let Some(id) = self.tab.tile() else {
            return Vec::new();
        };
        let quota = self.quota_for(id);
        let mut out = home_ui::quota_cards(id, &quota);

        let mut rows: Vec<View> = vec![Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .children((
                home_ui::strong("Prompt gần nhất", 14.0)
                    .vertical_alignment(VerticalAlignment::Center),
                Button::new()
                    .grid_column(1)
                    .style(ButtonStyle::TextLink)
                    .content("Xem tất cả")
                    .on_click(context.message(WinMsg::GoToHistory)),
            ))
            .into()];
        if self.detail_events.is_empty() {
            rows.push(home_ui::dim("Chưa có lịch sử.", 12.0).into());
        }
        for event in &self.detail_events {
            let delta = if event.delta_percent > 0.0 {
                format!("+{}%", (event.delta_percent * 100.0).round() / 100.0)
            } else {
                String::new()
            };
            let age = format_relative_iso(&event.timestamp);
            let sub = [event.project.as_deref().unwrap_or(""), &event.model, &event.effort, &age]
                .into_iter()
                .filter(|part| !part.is_empty())
                .collect::<Vec<_>>()
                .join(" · ");
            rows.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(10.0)
                    .children((
                        StackPanel::new().children((
                            home_ui::text(&crate::overview_stats::clean_event_title(event), 14.0),
                            home_ui::dim(&sub, 12.0),
                        )),
                        home_ui::strong(&delta, 14.0).grid_column(1),
                    ))
                    .into(),
            );
        }
        out.push(home_ui::card(StackPanel::new().spacing(8.0).children(rows)).into());

        let account_sections = match self.tab {
            ActiveTab::Claude => self.build_claude_sections(context),
            ActiveTab::Antigravity => self.build_agy_sections(context),
            ActiveTab::Gemini => self.build_gemini_sections(context),
            ActiveTab::AiStudio => self.build_aistudio_sections(context),
            ActiveTab::ChatGpt => self.build_chatgpt_sections(context),
            _ => Vec::new(),
        };
        if !account_sections.is_empty() {
            out.push(
                home_ui::strong("Tài khoản và kết nối", 14.0)
                    .margin(Thickness::new(2.0, 8.0, 0.0, 0.0))
                    .into(),
            );
            out.extend(account_sections);
        }
        if let Some(url) = id.web_url() {
            if let Ok(link) = HyperlinkButton::new().navigate_uri(url) {
                out.push(link.content(format!("Mở {}", id.name()).as_str()).into());
            }
        }
        out
    }

    /// History, settings and detail pages: back button, title, scrolling content.
    fn build_page(
        &self,
        title: &str,
        sections: Vec<View>,
        is_loading: bool,
        context: &mut ViewContext<Self>,
    ) -> View {
        let mut left: Vec<View> = vec![home_ui::icon_button(
            "\u{E72B}",
            "Quay lại",
            context.message(WinMsg::GoHome),
        )];
        if self.tab.tile().is_some() {
            left.push(provider_logo_view(title, 20.0));
        }
        left.push(
            home_ui::strong(title, 14.0)
                .vertical_alignment(VerticalAlignment::Center)
                .into(),
        );
        let header = Grid::new()
            .columns([GridLength::STAR, GridLength::Auto, GridLength::Auto])
            .children((
                StackPanel::new()
                    .orientation(Orientation::Horizontal)
                    .spacing(8.0)
                    .children(left),
                ProgressRing::new()
                    .grid_column(1)
                    .is_active(is_loading)
                    .width(16.0)
                    .height(16.0),
                Border::new().grid_column(2).content(home_ui::icon_button(
                    "\u{E72C}",
                    "Làm mới",
                    context.message(WinMsg::RefreshAll),
                )),
            ));
        page_frame(header.into(), sections, None)
    }
}

/// Style whose size is closest to the requested number of cells.
fn style_for(id: TileId, cols: i32, rows: i32) -> TileStyle {
    if id == TileId::Activity {
        return if cols >= 3 { TileStyle::Wide } else { TileStyle::Large };
    }
    match (cols, rows) {
        (c, r) if r >= 2 && c <= 2 => TileStyle::Large,
        (c, _) if c <= 1 => TileStyle::Small,
        (2, _) => TileStyle::Medium,
        (3, _) => TileStyle::Long,
        _ => TileStyle::Wide,
    }
}

fn next_style(id: TileId, style: TileStyle) -> TileStyle {
    match style {
        TileStyle::Large if id == TileId::Activity => TileStyle::Wide,
        TileStyle::Small => TileStyle::Medium,
        TileStyle::Medium => TileStyle::Long,
        TileStyle::Long => TileStyle::Wide,
        TileStyle::Wide => TileStyle::Large,
        TileStyle::Large => TileStyle::Small,
    }
}

/// Faint outlines of the free cells, shown while editing.
fn empty_slots(tiles: &[Tile], rows: i32) -> View {
    let taken = tile_grid::occupied(tiles);
    let slots: Vec<View> = (0..rows)
        .flat_map(|row| (0..tile_grid::COLUMNS).map(move |col| (col, row)))
        .filter(|cell| !taken.contains(cell))
        .map(|(col, row)| {
            let (x, y) = home_ui::cell_origin(col, row);
            Border::new()
                .canvas_left(x)
                .canvas_top(y)
                .width(home_ui::CELL_WIDTH)
                .height(home_ui::CELL_HEIGHT)
                .corner_radius(6.0)
                .border_thickness(1.0)
                .border_brush(Color::argb(70, 128, 128, 128))
                .background(Color::argb(16, 128, 128, 128))
                .into()
        })
        .collect();
    Canvas::new().children(slots).into()
}

fn page_header(version: Option<&str>, title: &str, buttons: Vec<View>) -> View {
    let mut left: Vec<View> = vec![home_ui::strong(title, 14.0)
        .vertical_alignment(VerticalAlignment::Center)
        .into()];
    if let Some(version) = version {
        left.push(
            home_ui::dim(version, 12.0)
                .vertical_alignment(VerticalAlignment::Center)
                .into(),
        );
    }
    Grid::new()
        .height(32.0)
        .columns([GridLength::STAR, GridLength::Auto])
        .children((
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(8.0)
                .children(left),
            StackPanel::new()
                .grid_column(1)
                .orientation(Orientation::Horizontal)
                .spacing(4.0)
                .children(buttons),
        ))
        .into()
}

/// Header, scrolling body and an optional command bar along the bottom edge.
fn page_frame(header: View, body: Vec<View>, footer: Option<(String, Vec<View>)>) -> View {
    let padding = home_ui::PAGE_PADDING;
    let mut rows: Vec<View> = vec![
        Border::new()
            .padding(Thickness::new(padding, 14.0, padding, 14.0 - home_ui::BADGE_OVERHANG))
            .content(header)
            .into(),
        ScrollViewer::new()
            .grid_row(1)
            .vertical_scroll_bar_visibility(ScrollBarVisibility::Auto)
            .content(
                StackPanel::new()
                    .spacing(home_ui::GAP)
                    .width(home_ui::CONTENT_WIDTH)
                    .horizontal_alignment(HorizontalAlignment::Center)
                    .margin(Thickness::new(0.0, home_ui::BADGE_OVERHANG, 0.0, padding))
                    .children(body),
            )
            .into(),
    ];
    if let Some((status, buttons)) = footer {
        rows.push(
            Border::new()
                .grid_row(2)
                .height(FOOTER_HEIGHT)
                .border_thickness(Thickness::new(0.0, 1.0, 0.0, 0.0))
                .border_brush(ThemeBrush::CardStroke)
                .background(Color::argb(18, 128, 128, 128))
                .padding(Thickness::new(padding, 0.0, 12.0, 0.0))
                .content(
                    Grid::new()
                        .columns([GridLength::STAR, GridLength::Auto])
                        .children((
                            home_ui::dim(&status, 12.0)
                                .vertical_alignment(VerticalAlignment::Center),
                            StackPanel::new()
                                .grid_column(1)
                                .orientation(Orientation::Horizontal)
                                .spacing(6.0)
                                .vertical_alignment(VerticalAlignment::Center)
                                .children(buttons),
                        )),
                )
                .into(),
        );
    }
    Grid::new()
        .rows([GridLength::Auto, GridLength::STAR, GridLength::Auto])
        .children(rows)
        .into()
}

impl MainWindow {
    /// Accounts and connections of a provider: one card per account, then collapsed extras.
    fn build_claude_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out: Vec<View> = notice_bar(&self.claude_notice).into_iter().collect();
        for acct in &self.snapshot.claude_accounts {
            let (id, id_remove) = (acct.id.clone(), acct.id.clone());
            let status = if !acct.enabled {
                "Đang tắt theo dõi".to_string()
            } else if acct.loading {
                "Đang tải".to_string()
            } else {
                updated_text(acct.last_updated, "Đã kết nối")
            };
            let status = with_plan(acct.plan.as_deref(), &status);
            let mut rows = vec![account_row(
                &acct.label,
                &two_lines(acct.email.as_deref(), &status),
                Some((
                    acct.enabled,
                    context.callback(move |on| WinMsg::ToggleClaudeAccount(id.clone(), on)),
                )),
                Some(context.callback(move |_: ()| WinMsg::RemoveClaudeAccount(id_remove.clone()))),
            )];
            push_messages(&mut rows, None, acct.error.as_deref());
            if let Some(usage) = acct.usage.as_ref().filter(|_| acct.enabled) {
                for (label, limit) in
                    [("Tuần, riêng Opus", &usage.seven_day_opus), ("Tuần, riêng Sonnet", &usage.seven_day_sonnet)]
                {
                    if let Some(limit) = limit {
                        rows.push(home_ui::quota_row(
                            TileId::Claude,
                            label,
                            limit.percent(),
                            &limit.reset_text(),
                            home_ui::CARD_INNER_WIDTH,
                        ));
                    }
                }
            }
            out.push(rows_card(rows));
        }

        out.push(self.expander(
            "Thêm tài khoản Claude",
            self.snapshot.claude_accounts.is_empty(),
            vec![
                TextBox::new()
                    .placeholder_text("Tên gợi nhớ, ví dụ: Cá nhân")
                    .text(&self.claude_label)
                    .on_text_changed(context.callback(|v: Rc<str>| {
                        WinMsg::ClaudeLabelChanged(v.to_string())
                    }))
                    .into(),
                wide_button("Lấy từ Claude Desktop", true)
                    .on_click(context.message(WinMsg::ImportClaudeDesktop))
                    .into(),
                wide_button("Lấy từ trình duyệt", false)
                    .on_click(context.message(WinMsg::ImportClaudeBrowser))
                    .into(),
                field_with_button(
                    PasswordBox::new()
                        .placeholder_text("Hoặc dán sessionKey")
                        .password(&self.claude_manual_key)
                        .on_password_changed(context.callback(|v: Rc<str>| {
                            WinMsg::ClaudeManualKeyChanged(v.to_string())
                        })),
                    Button::new()
                        .content("Lưu")
                        .on_click(context.message(WinMsg::SaveClaudeManual)),
                ),
            ],
            context,
        ));

        // Local Claude Code logs (~/.claude/projects), read offline.
        let cc = &self.snapshot.claude_code;
        if cc.has_logs {
            let mut rows: Vec<View> = Vec::new();
            for (label, window) in [("5 giờ qua", &cc.window_5h), ("7 ngày qua", &cc.window_7d)] {
                rows.push(info_row(
                    label,
                    &format!(
                        "Vào/ra {} · Suy nghĩ {} · Cache {}",
                        format_tokens(window.billable_io_tokens()),
                        format_tokens(window.thinking_tokens),
                        format_tokens(window.cache_read_tokens),
                    ),
                    &format!("{} lượt", window.turns),
                ));
            }
            if !cc.model_breakdown_7d.is_empty() {
                rows.push(home_ui::strong("Theo model, 7 ngày", 12.0).into());
            }
            for m in &cc.model_breakdown_7d {
                rows.push(info_row(
                    &m.model,
                    &format!("{} · {} token", m.effort, format_tokens(m.total_tokens)),
                    &format!("{} lượt", m.turns),
                ));
            }
            if !cc.recent_sessions.is_empty() {
                rows.push(home_ui::strong("Phiên gần đây", 12.0).into());
            }
            for session in cc.recent_sessions.iter().take(4) {
                rows.push(info_row(
                    &session.title,
                    &format!(
                        "{} · {} · {} token",
                        session.last_active_display,
                        session.last_effort,
                        format_tokens(session.total_tokens),
                    ),
                    "",
                ));
            }
            out.push(self.expander("Claude Code trên máy này", false, rows, context));
        }
        out
    }

    fn build_agy_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out: Vec<View> = notice_bar(&self.agy_notice).into_iter().collect();
        let agy = self.snapshot.agy.as_ref();
        let is_loading = self.busy_agy || agy.is_some_and(|a| a.loading);
        let is_connected = agy.is_some_and(|a| a.connected);
        let is_manual = agy.is_some_and(|a| a.manual_configured);
        let plan = agy.and_then(|a| a.plan.as_ref());

        let status = if is_loading {
            "Đang dò".to_string()
        } else if is_connected {
            let time = updated_text(agy.and_then(|a| a.last_updated), "Đang chạy");
            match agy.and_then(|a| a.connection_mode.as_deref()).filter(|m| !m.trim().is_empty()) {
                Some(mode) => format!("{time} · {mode}"),
                None => time,
            }
        } else {
            "Mở Antigravity để app tự đọc hạn mức".to_string()
        };
        let who = plan.map(|p| {
            [p.email.as_deref(), p.plan_name.as_deref()]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>()
                .join(" · ")
        });
        let mut rows = vec![info_row(
            "Antigravity trên máy này",
            &two_lines(who.as_deref(), &status),
            "",
        )];
        push_messages(
            &mut rows,
            agy.and_then(|a| a.quota_note.as_deref()).filter(|_| agy.is_some_and(|a| a.quota_groups.is_empty())),
            agy.and_then(|a| a.error.as_deref()),
        );
        if let Some((available, monthly)) =
            plan.and_then(|p| p.available_credits.zip(p.monthly_credits)).filter(|(_, m)| *m > 0)
        {
            rows.push(home_ui::quota_row(
                TileId::Antigravity,
                "Prompt Credits",
                (monthly - available).max(0) as f64 / monthly as f64 * 100.0,
                &format!("Còn {available}/{monthly} trong tháng"),
                home_ui::CARD_INNER_WIDTH,
            ));
        }
        if let Some(a) = agy {
            rows.push(info_row(
                "Số lượt",
                "",
                &format!("5 giờ: {} · 7 ngày: {}", a.turn_count_5h, a.turn_count_7d),
            ));
        }
        rows.push(setting_row(
            "Bắt prompt tự động",
            "Cài hook cho Antigravity 2.0",
            Button::new()
                .content("Cài hook")
                .on_click(context.message(WinMsg::InstallAgyHook)),
        ));
        out.push(rows_card(rows));

        if !self.snapshot.agy_saved_accounts.is_empty() {
            let rows = self
                .snapshot
                .agy_saved_accounts
                .iter()
                .map(|acct| {
                    let is_active = agy.and_then(|a| a.active_account_id.as_deref()) == Some(acct.id.as_str());
                    let kind = if acct.id.starts_with("agy_cloud:") { "Đăng nhập Google" } else { "Trên máy này" };
                    let status = if is_active { format!("{kind} · Đang dùng") } else { kind.to_string() };
                    let id = acct.id.clone();
                    account_row(
                        &acct.label,
                        &two_lines(acct.email.as_deref().filter(|e| *e != acct.label), &status),
                        None,
                        Some(context.callback(move |_: ()| WinMsg::RemoveAgyAccount(id.clone()))),
                    )
                })
                .collect();
            out.push(rows_card(rows));
        }

        if let Some(a) = agy.filter(|a| !a.models.is_empty()) {
            let rows = a
                .models
                .iter()
                .map(|m| {
                    let title = if m.effort.is_empty() {
                        m.label.clone()
                    } else {
                        format!("{} · {}", m.label, m.effort)
                    };
                    home_ui::quota_row(
                        TileId::Antigravity,
                        &title,
                        m.used_percent,
                        &m.reset_text,
                        home_ui::EXPANDER_INNER_WIDTH,
                    )
                })
                .collect();
            out.push(self.expander("Hạn mức theo model", a.quota_groups.is_empty(), rows, context));
        }
        if let Some(a) = agy.filter(|a| !a.recent_conversations.is_empty()) {
            let rows = a
                .recent_conversations
                .iter()
                .take(10)
                .map(|c| info_row(&c.title, c.model.as_deref().unwrap_or(""), ""))
                .collect();
            out.push(self.expander("Hội thoại gần đây", false, rows, context));
        }

        out.push(self.expander(
            "Đăng nhập Google khi không mở Antigravity",
            false,
            vec![
                TextBox::new()
                    .placeholder_text("Tên gợi nhớ, ví dụ: Công việc")
                    .text(&self.agy_cloud_label)
                    .on_text_changed(context.callback(|v: Rc<str>| {
                        WinMsg::AgyCloudLabelChanged(v.to_string())
                    }))
                    .into(),
                wide_button("Đăng nhập Google", true)
                    .on_click(context.message(WinMsg::LoginAgyOAuth))
                    .into(),
                wide_button("Lấy từ gcloud CLI", false)
                    .on_click(context.message(WinMsg::ImportAgyGcloud))
                    .into(),
                field_with_button(
                    PasswordBox::new()
                        .placeholder_text("Hoặc dán Bearer token")
                        .password(&self.agy_cloud_token)
                        .on_password_changed(context.callback(|v: Rc<str>| {
                            WinMsg::AgyCloudTokenChanged(v.to_string())
                        })),
                    Button::new()
                        .content("Lưu")
                        .on_click(context.message(WinMsg::SaveAgyCloudToken)),
                ),
            ],
            context,
        ));

        let mut buttons: Vec<View> = vec![Button::new()
            .content("Lưu")
            .on_click(context.message(WinMsg::SaveAgyManual))
            .into()];
        if is_manual {
            buttons.push(
                Button::new()
                    .content("Dùng tự động")
                    .on_click(context.message(WinMsg::ClearAgyManual))
                    .into(),
            );
        }
        out.push(self.expander(
            if is_manual { "Kết nối thủ công (đang dùng)" } else { "Kết nối thủ công" },
            false,
            vec![
                TextBox::new()
                    .placeholder_text("Cổng, ví dụ: 42100")
                    .text(&self.agy_port)
                    .on_text_changed(context.callback(|v: Rc<str>| WinMsg::AgyPortChanged(v.to_string())))
                    .into(),
                PasswordBox::new()
                    .placeholder_text("CSRF Token")
                    .password(&self.agy_token)
                    .on_password_changed(context.callback(|v: Rc<str>| WinMsg::AgyTokenChanged(v.to_string())))
                    .into(),
                StackPanel::new()
                    .orientation(Orientation::Horizontal)
                    .spacing(home_ui::GAP)
                    .children(buttons)
                    .into(),
            ],
            context,
        ));
        out
    }

    fn build_chatgpt_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out: Vec<View> = notice_bar(&self.chatgpt_notice).into_iter().collect();
        let st = &self.snapshot.chatgpt;
        let status = if self.busy_chatgpt || st.loading {
            "Đang đọc".to_string()
        } else if st.signed_in {
            updated_text(st.last_updated, "Đã đăng nhập")
        } else {
            "Chưa đăng nhập".to_string()
        };
        let status = with_plan(st.plan.as_deref().filter(|_| st.signed_in), &status);
        let button = if st.signed_in {
            Button::new()
                .content("Đăng xuất")
                .on_click(context.message(WinMsg::LogoutChatGpt))
        } else {
            Button::new()
                .style(ButtonStyle::Accent)
                .content("Đăng nhập")
                .on_click(context.message(WinMsg::LoginChatGpt))
        };
        let mut rows = vec![setting_row(
            "Tài khoản ChatGPT",
            &two_lines(st.email.as_deref(), &status),
            button,
        )];
        push_messages(&mut rows, None, st.error.as_deref());
        if st.signed_in && st.error.is_some() {
            rows.push(
                Button::new()
                    .content("Đăng nhập lại")
                    .on_click(context.message(WinMsg::LoginChatGpt))
                    .into(),
            );
        }
        if !st.signed_in {
            rows.push(note(
                "Dùng cách đăng nhập của Codex CLI, không phải kênh chính thức cho app khác. Phiên đăng nhập được mã hoá trên máy này.",
            ));
        }
        out.push(rows_card(rows));
        out
    }

    fn build_gemini_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out: Vec<View> = notice_bar(&self.gemini_notice).into_iter().collect();
        for acct in &self.snapshot.gemini.accounts {
            let (id, id_remove) = (acct.id.clone(), acct.id.clone());
            let status = if !acct.enabled {
                "Đang tắt theo dõi"
            } else if acct.loading {
                "Đang kiểm tra API Key"
            } else if acct.has_api_key && !acct.verified {
                "API Key chưa dùng được"
            } else if acct.has_api_key {
                "Gemini Web và API Key"
            } else {
                "Gemini Web"
            };
            let status = &with_plan(acct.plan.as_deref(), status);
            let mut rows = vec![account_row(
                &acct.label,
                &two_lines(acct.email.as_deref(), status),
                Some((
                    acct.enabled,
                    context.callback(move |on| WinMsg::ToggleGeminiAccount(id.clone(), on)),
                )),
                Some(context.callback(move |_: ()| WinMsg::RemoveGeminiAccount(id_remove.clone()))),
            )];
            if let Some(warning) = &acct.limit_warning {
                rows.push(
                    InfoBar::new()
                        .severity(InfoBarSeverity::Warning)
                        .is_open(true)
                        .is_closable(false)
                        .message(warning)
                        .into(),
                );
            }
            push_messages(&mut rows, None, acct.error.as_deref());
            let last = match (&acct.last_model, &acct.last_effort) {
                (Some(model), Some(effort)) => format!("Gần nhất: {model} · {effort}"),
                (Some(model), None) => format!("Gần nhất: {model}"),
                _ => "Chưa ghi nhận prompt nào".to_string(),
            };
            rows.push(info_row(
                "Số lượt",
                &last,
                &format!("5 giờ: {} · 7 ngày: {}", acct.prompt_count_5h, acct.prompt_count_7d),
            ));
            out.push(rows_card(rows));
            if acct.enabled && !acct.models.is_empty() {
                let rows = acct
                    .models
                    .iter()
                    .take(12)
                    .map(|m| {
                        let limits = match (m.input_token_limit, m.output_token_limit) {
                            (Some(input), Some(output)) => format!("Vào {input} · Ra {output} token"),
                            _ => m.id.clone(),
                        };
                        info_row(&m.display_name, &limits, "")
                    })
                    .collect();
                out.push(self.expander("Model dùng được qua API", false, rows, context));
            }
        }

        let is_listening = crate::ingest_server::is_listening();
        out.push(rows_card(vec![
            setting_row(
                "Extension trình duyệt",
                if is_listening { "Sẵn sàng nhận dữ liệu" } else { "Không mở được cổng 47821" },
                Button::new()
                    .content("Mở thư mục")
                    .on_click(context.message(WinMsg::OpenExtensionFolder)),
            ),
            note("Trong chrome://extensions, bật Developer mode, bấm Load unpacked rồi chọn thư mục này. Sau đó gửi một prompt trên gemini.google.com."),
        ]));

        out.push(self.expander(
            "Thêm tài khoản hoặc API Key",
            false,
            vec![
                TextBox::new()
                    .placeholder_text("Tên gợi nhớ, ví dụ: Cá nhân")
                    .text(&self.gemini_label)
                    .on_text_changed(context.callback(|v: Rc<str>| {
                        WinMsg::GeminiLabelChanged(v.to_string())
                    }))
                    .into(),
                TextBox::new()
                    .placeholder_text("Email (không bắt buộc)")
                    .text(&self.gemini_email)
                    .on_text_changed(context.callback(|v: Rc<str>| {
                        WinMsg::GeminiEmailChanged(v.to_string())
                    }))
                    .into(),
                PasswordBox::new()
                    .placeholder_text("Gemini API Key (không bắt buộc)")
                    .password(&self.gemini_api_key)
                    .on_password_changed(context.callback(|v: Rc<str>| {
                        WinMsg::GeminiApiKeyChanged(v.to_string())
                    }))
                    .into(),
                wide_button("Thêm tài khoản", true)
                    .on_click(context.message(WinMsg::AddGeminiAccount))
                    .into(),
            ],
            context,
        ));
        out
    }

    fn build_aistudio_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out: Vec<View> = notice_bar(&self.aistudio_notice).into_iter().collect();
        let st = &self.snapshot.aistudio;

        let web = match (st.web_rpd_used, st.web_rpd_limit) {
            (Some(used), Some(limit)) => format!("Hạn mức trong ngày: {used}/{limit}"),
            _ => "Extension tự ghi số lượt".to_string(),
        };
        let mut rows = vec![info_row(
            "AI Studio Web",
            &web,
            &format!("{} lượt / 24 giờ", st.web_prompts_24h),
        )];

        let status = if self.busy_aistudio {
            "Đang chờ đăng nhập"
        } else if !st.signed_in {
            "Chỉ cần khi bạn gọi Gemini API bằng khoá riêng"
        } else if st.billing_required {
            "Free Tier, đếm qua extension"
        } else {
            "Đã kết nối"
        };
        let button = if st.signed_in {
            Button::new()
                .content("Đăng xuất")
                .on_click(context.message(WinMsg::AiStudioLogout))
        } else {
            Button::new()
                .is_enabled(!self.busy_aistudio)
                .content("Kết nối")
                .on_click(context.message(WinMsg::AiStudioLogin))
        };
        rows.push(setting_row(
            "Google Cloud",
            &two_lines(st.email.as_deref().filter(|_| st.signed_in), status),
            button,
        ));
        push_messages(&mut rows, None, st.error.as_deref().filter(|e| !e.trim().is_empty()));
        if st.signed_in {
            if !st.billing_required {
                rows.push(info_row(
                    "Gọi API hôm nay",
                    &format!(
                        "{} lượt trong phút qua · {} lỗi 429",
                        st.requests_last_minute, st.errors_429_today
                    ),
                    &format!("{}/{}", st.requests_today, st.daily_limit),
                ));
            }
            rows.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Pixel(80.0), GridLength::Auto])
                    .column_spacing(home_ui::GAP)
                    .children((
                        TextBox::new()
                            .automation_name("Project ID")
                            .placeholder_text("Project ID")
                            .text(&self.aistudio_project)
                            .on_text_changed(context.callback(|v: Rc<str>| {
                                WinMsg::AiStudioProjectChanged(v.to_string())
                            })),
                        TextBox::new()
                            .grid_column(1)
                            .automation_name("Lượt mỗi ngày")
                            .placeholder_text("Lượt/ngày")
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
        out.push(rows_card(rows));
        out
    }

    fn build_history_sections(&self, context: &mut ViewContext<Self>) -> Vec<View> {
        let mut out = Vec::new();
        if let Some((is_err, msg)) = &self.history_notice {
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

        let providers: Vec<&str> = HistoryFilter::ALL
            .iter()
            .map(|f| f.as_provider().unwrap_or("Tất cả AI"))
            .collect();
        let selected = HistoryFilter::ALL.iter().position(|f| *f == self.history_filter);
        let device = if self.device_filter == DeviceFilter::ThisDevice { 1 } else { 0 };
        out.push(
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(home_ui::GAP)
                .children((
                    ComboBox::new()
                        .automation_name("Lọc theo AI")
                        .items_source(providers)
                        .selected_index(selected)
                        .on_selection_changed(context.callback(WinMsg::HistoryFilterPicked)),
                    ComboBox::new()
                        .automation_name("Lọc theo máy")
                        .items_source(["Tất cả máy", "Chỉ máy này"])
                        .selected_index(Some(device))
                        .on_selection_changed(context.callback(WinMsg::DeviceFilterPicked)),
                ))
                .into(),
        );

        if self.snapshot.history.is_empty() {
            out.push(home_ui::card(home_ui::dim("Chưa có lịch sử.", 14.0)).into());
        } else {
            let rows: Vec<View> = self
                .snapshot
                .history
                .iter()
                .take(100)
                .map(|ev| event_row(ev, &self.snapshot.own_device_id))
                .collect();
            out.push(home_ui::card(StackPanel::new().spacing(12.0).children(rows)).into());
        }

        if matches!(self.pending_delete, Some(PendingDelete::AllHistory)) {
            out.push(self.confirm_delete("Xoá toàn bộ lịch sử trên máy này? Không thể hoàn tác.", context));
        }
        out.push(
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(home_ui::GAP)
                .children((
                    Button::new()
                        .content("Xuất CSV")
                        .on_click(context.message(WinMsg::ExportCsv)),
                    Button::new()
                        .content("Xoá lịch sử")
                        .on_click(context.message(WinMsg::AskDelete(PendingDelete::AllHistory))),
                ))
                .into(),
        );
        out
    }

    /// Collapsible card. The control follows `is_expanded` on every render, so what the user opened or
    /// closed has to be remembered.
    fn expander(
        &self,
        title: &'static str,
        is_expanded_at_first: bool,
        rows: Vec<View>,
        context: &mut ViewContext<Self>,
    ) -> View {
        Expander::new()
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .horizontal_content_alignment(HorizontalAlignment::Stretch)
            .is_expanded(self.expanded.get(title).copied().unwrap_or(is_expanded_at_first))
            .on_is_expanded_changed(
                context.callback(move |is_open| WinMsg::ExpandedChanged(title, is_open)),
            )
            .header(title)
            .content(StackPanel::new().spacing(10.0).children(rows))
            .into()
    }

    fn confirm_delete(&self, question: &str, context: &mut ViewContext<Self>) -> View {
        home_ui::card(
            StackPanel::new().spacing(10.0).children((
                home_ui::text(question, 14.0).text_wrapping(TextWrapping::Wrap),
                StackPanel::new()
                    .orientation(Orientation::Horizontal)
                    .spacing(home_ui::GAP)
                    .children((
                        Button::new()
                            .style(ButtonStyle::Accent)
                            .content("Xoá")
                            .on_click(context.message(WinMsg::ConfirmDelete)),
                        Button::new()
                            .content("Huỷ")
                            .on_click(context.message(WinMsg::CancelDelete)),
                    )),
            )),
        )
        .border_brush(ThemeBrush::SystemCritical)
        .into()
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

        out.push(home_ui::card(setting_row(
            "Thông báo hạn mức",
            "Báo ở 80, 90, 95 và 100%",
            toggle(
                "Thông báo hạn mức",
                self.snapshot.notifications_enabled,
                context.callback(WinMsg::NotificationsSet),
            ),
        )).into());
        out.push(self.build_update_card(context));
        out.push(self.build_sync_card(context));

        let theme = match self.theme {
            WindowTheme::System => 0,
            WindowTheme::Light => 1,
            WindowTheme::Dark => 2,
        };
        out.push(home_ui::card(StackPanel::new().spacing(12.0).children((
            setting_row(
                "Giao diện",
                "",
                ComboBox::new()
                    .automation_name("Giao diện")
                    .items_source(["Theo Windows", "Sáng", "Tối"])
                    .selected_index(Some(theme))
                    .on_selection_changed(context.callback(WinMsg::ThemePicked)),
            ),
            setting_row(
                "Dữ liệu trên máy",
                "",
                Button::new()
                    .content("Mở thư mục")
                    .on_click(context.message(WinMsg::OpenDbFolder)),
            ),
        ))).into());
        out
    }

    fn build_update_card(&self, context: &mut ViewContext<Self>) -> View {
        let upd = &self.snapshot.updater;
        let status = if upd.downloading {
            format!("Đang tải {:.0}%", upd.progress)
        } else if upd.checking {
            "Đang kiểm tra".to_string()
        } else if let Some(manifest) = &upd.available {
            format!("Có bản mới {}", manifest.version)
        } else {
            format!("Đang dùng bản {}", upd.current_version)
        };
        let channel = if upd.channel == UpdateChannel::Beta { 1 } else { 0 };
        let mut rows: Vec<View> = vec![setting_row(
            "Cập nhật",
            &status,
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(home_ui::GAP)
                .children((
                    ComboBox::new()
                        .automation_name("Kênh cập nhật")
                        .items_source(["Stable", "Beta"])
                        .selected_index(Some(channel))
                        .on_selection_changed(context.callback(WinMsg::ChannelPicked)),
                    Button::new()
                        .content("Kiểm tra")
                        .on_click(context.message(WinMsg::CheckForUpdates)),
                )),
        )];
        if let Some(manifest) = &upd.available {
            if let Some(notes) = manifest.notes.as_deref().filter(|n| !n.trim().is_empty()) {
                rows.push(home_ui::dim(notes, 12.0).text_wrapping(TextWrapping::Wrap).into());
            }
            if upd.downloading {
                rows.push(ProgressBar::new().minimum(0.0).maximum(100.0).value(upd.progress).into());
            }
            rows.push(
                Button::new()
                    .style(ButtonStyle::Accent)
                    .content("Cập nhật và khởi động lại")
                    .on_click(context.message(WinMsg::InstallUpdate))
                    .into(),
            );
        }
        push_messages(&mut rows, upd.status_message.as_deref(), upd.error.as_deref());
        home_ui::card(StackPanel::new().spacing(10.0).children(rows)).into()
    }

    fn build_sync_card(&self, context: &mut ViewContext<Self>) -> View {
        let sync = &self.snapshot.sync;
        let status = if sync.syncing {
            "Đang đồng bộ".to_string()
        } else if sync.needs_sign_in_again() {
            "Cần đăng nhập lại".to_string()
        } else if let Some(time) = sync.last_sync_at.filter(|_| sync.signed_in) {
            format!("Đồng bộ lúc {}", time.format("%H:%M"))
        } else if sync.signed_in {
            "Đã kết nối".to_string()
        } else {
            "Chưa đăng nhập".to_string()
        };
        let subtitle = match &sync.email {
            Some(email) => format!("{email}\n{status}"),
            None => status,
        };
        let account_button = if sync.signed_in {
            Button::new()
                .content("Đăng xuất")
                .on_click(context.message(WinMsg::LogoutGoogleSync))
        } else {
            Button::new()
                .style(ButtonStyle::Accent)
                .is_enabled(sync.has_oauth_creds)
                .content(if sync.needs_sign_in_again() {
                    "Đăng nhập lại Google"
                } else {
                    "Đăng nhập Google"
                })
                .on_click(context.message(WinMsg::LoginGoogleSync))
        };
        let mut rows: Vec<View> =
            vec![setting_row("Đồng bộ Google Drive", &subtitle, account_button)];
        if sync.signed_in {
            rows.push(
                Button::new()
                    .content("Đồng bộ ngay")
                    .on_click(context.message(WinMsg::SyncNow))
                    .into(),
            );
        } else if !sync.has_oauth_creds {
            rows.push(
                home_ui::dim("Nhập Google OAuth Client bên dưới trước khi đăng nhập.", 12.0)
                    .text_wrapping(TextWrapping::Wrap)
                    .into(),
            );
        }
        push_messages(&mut rows, sync.last_status.as_deref(), sync.error.as_deref());

        rows.push(setting_row(
            "Đồng bộ nội dung prompt",
            "Tắt thì chỉ áp dụng cho các lượt sau đó",
            toggle(
                "Đồng bộ nội dung prompt",
                sync.sync_prompts,
                context.callback(WinMsg::SyncPromptsSet),
            ),
        ));
        let pending = match self.pending_delete {
            Some(PendingDelete::Retention(policy, count)) => Some((policy, count)),
            _ => None,
        };
        let retention = pending.map_or(sync.retention, |(policy, _)| policy);
        rows.push(setting_row(
            "Giữ lịch sử trên máy",
            "",
            ComboBox::new()
                .automation_name("Giữ lịch sử trên máy")
                .items_source(RETENTION_CHOICES.map(|(_, label)| label))
                .selected_index(RETENTION_CHOICES.iter().position(|(p, _)| *p == retention))
                .on_selection_changed(context.callback(WinMsg::RetentionPicked)),
        ));
        if let Some((policy, count)) = pending {
            let label = RETENTION_CHOICES
                .iter()
                .find(|(p, _)| *p == policy)
                .map_or("", |(_, label)| label);
            rows.push(self.confirm_delete(
                &format!("Xoá {count} lượt cũ hơn {label} khỏi máy này? Không thể hoàn tác."),
                context,
            ));
        }
        rows.push(
            Grid::new()
                .columns([GridLength::STAR, GridLength::Auto])
                .column_spacing(home_ui::GAP)
                .children((
                    TextBox::new()
                        .automation_name("Tên máy")
                        .placeholder_text("Tên máy")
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
        for device in &sync.devices {
            let mark = if device.device_id == sync.device_id { " (máy này)" } else { "" };
            rows.push(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .children((
                        home_ui::text(&format!("{}{mark}", device.device_name), 12.0),
                        home_ui::dim(&format_relative_iso(&device.last_seen), 12.0).grid_column(1),
                    ))
                    .into(),
            );
        }
        rows.push(
            self.expander(
                "Google OAuth Client",
                !sync.has_oauth_creds && !sync.signed_in,
                vec![
                    note("Tạo OAuth Client loại Desktop app trên Google Cloud Console rồi dán vào đây."),
                    TextBox::new()
                        .placeholder_text("Client ID")
                        .text(&self.sync_client_id)
                        .on_text_changed(context.callback(|v: Rc<str>| {
                            WinMsg::SyncClientIdChanged(v.to_string())
                        }))
                        .into(),
                    PasswordBox::new()
                        .placeholder_text("Client Secret")
                        .password(&self.sync_client_secret)
                        .on_password_changed(context.callback(|v: Rc<str>| {
                            WinMsg::SyncClientSecretChanged(v.to_string())
                        }))
                        .into(),
                    Button::new()
                        .content("Lưu")
                        .on_click(context.message(WinMsg::SaveSyncOAuthCreds))
                        .into(),
                ],
                context,
            ),
        );
        home_ui::card(StackPanel::new().spacing(12.0).children(rows)).into()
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
