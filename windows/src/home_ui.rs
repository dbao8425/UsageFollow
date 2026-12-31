//! Home screen building blocks: quota data shared by all providers, the tiles, and the detail cards.
//! Laid out like the Windows 11 quick settings flyout; colors come from the system theme.

use windows_reactor::*;

use crate::antigravity_service::AntigravityState;
use crate::aistudio_service::AiStudioState;
use crate::chatgpt_service::ChatGptState;
use crate::gemini_service::GeminiState;
use crate::overview_stats::{clean_event_title, OverviewStats};
use crate::overview_ui::provider_logo_view;
use crate::quota_ring::{ring_png, tone, Rgb};
use crate::tile_grid::{Tile, TileId, TileStyle, COLUMNS};
use crate::usage_service::ClaudeAccountState;

pub const POPUP_WIDTH: f64 = 420.0;
pub const PAGE_PADDING: f64 = 16.0;
pub const CONTENT_WIDTH: f64 = POPUP_WIDTH - PAGE_PADDING * 2.0;
pub const GAP: f64 = 8.0;
pub const CELL_WIDTH: f64 = (CONTENT_WIDTH - GAP * (COLUMNS as f64 - 1.0)) / COLUMNS as f64;
pub const CELL_HEIGHT: f64 = 84.0;
/// How far the "remove" badge sticks out of a tile while editing.
pub const BADGE_OVERHANG: f64 = 7.0;
/// Left plus right border of a tile or card.
const BORDERS: f64 = 2.0;
/// Width available to a bar inside a card, and inside an expander.
pub const CARD_INNER_WIDTH: f64 = CONTENT_WIDTH - BORDERS - 14.0 * 2.0;
pub const EXPANDER_INNER_WIDTH: f64 = CONTENT_WIDTH - BORDERS - 16.0 * 2.0;

/// Pixel position of a cell.
pub fn cell_origin(col: i32, row: i32) -> (f64, f64) {
    (
        col as f64 * (CELL_WIDTH + GAP),
        row as f64 * (CELL_HEIGHT + GAP),
    )
}

pub fn tile_size(tile: &Tile) -> (f64, f64) {
    let (cols, rows) = tile.span();
    let (x, y) = cell_origin(cols, rows);
    (x - GAP, y - GAP)
}

// ---------------------------------------------------------------------------------------------
// Quota data
// ---------------------------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub struct QuotaWindow {
    /// "5h", "1w", "30d", "RPD"
    pub short: String,
    pub percent: f64,
    pub reset: String,
    /// Weekly or longer: outer ring, deeper tone.
    pub is_long: bool,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct QuotaGroup {
    pub title: String,
    pub windows: Vec<QuotaWindow>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ToolQuota {
    pub groups: Vec<QuotaGroup>,
    /// Shown when there is no percentage, e.g. "Chưa đăng nhập".
    pub note: String,
}

fn window(short: &str, percent: f64, reset: String, is_long: bool) -> QuotaWindow {
    QuotaWindow { short: short.to_string(), percent, reset, is_long }
}

impl QuotaWindow {
    fn long_label(&self) -> String {
        match self.short.as_str() {
            "5h" => "Phiên 5 giờ".to_string(),
            "1w" => "Hạn mức 1 tuần".to_string(),
            "RPD" => "Lượt gọi trong ngày".to_string(),
            other => format!("Hạn mức {}", other.replace('d', " ngày")),
        }
    }
}

impl QuotaGroup {
    fn highest(&self, is_long: bool) -> Option<f64> {
        self.windows
            .iter()
            .filter(|w| w.is_long == is_long)
            .map(|w| w.percent)
            .reduce(f64::max)
    }
}

impl ToolQuota {
    fn note(note: &str) -> Self {
        Self { groups: Vec::new(), note: note.to_string() }
    }

    /// One group with the highest value of each window, for tiles that show several accounts at once.
    fn merged(&self) -> QuotaGroup {
        let mut out = QuotaGroup::default();
        for w in self.groups.iter().flat_map(|g| &g.windows) {
            match out.windows.iter_mut().find(|o| o.short == w.short) {
                Some(o) if o.percent >= w.percent => {}
                Some(o) => *o = w.clone(),
                None => out.windows.push(w.clone()),
            }
        }
        out
    }

    pub fn has_data(&self) -> bool {
        self.groups.iter().any(|g| !g.windows.is_empty())
    }

    fn is_alert(&self) -> bool {
        self.groups.iter().flat_map(|g| &g.windows).any(|w| w.percent >= 80.0)
    }
}

pub fn claude_quota(accounts: &[ClaudeAccountState]) -> ToolQuota {
    let enabled: Vec<_> = accounts.iter().filter(|a| a.enabled).collect();
    let groups = enabled
        .iter()
        .filter_map(|a| {
            let usage = a.usage.as_ref()?;
            let mut windows = Vec::new();
            if let Some(w) = &usage.five_hour {
                windows.push(window("5h", w.percent(), w.reset_text(), false));
            }
            if let Some(w) = &usage.seven_day {
                windows.push(window("1w", w.percent(), w.reset_text(), true));
            }
            Some(QuotaGroup { title: a.label.clone(), windows })
        })
        .collect();
    let note = if enabled.is_empty() { "Chưa đăng nhập" } else { "Đang tải" };
    ToolQuota { groups, note: note.to_string() }
}

pub fn antigravity_quota(state: Option<&AntigravityState>) -> ToolQuota {
    let Some(state) = state.filter(|s| s.connected) else {
        return ToolQuota::note("Chưa kết nối");
    };
    let groups = state
        .quota_groups
        .iter()
        .map(|g| QuotaGroup {
            title: if g.name.to_lowercase().contains("gemini") {
                "Gemini".to_string()
            } else {
                "Claude & GPT".to_string()
            },
            windows: g
                .windows
                .iter()
                .map(|w| {
                    let is_long = !w.label.starts_with("5h");
                    window(if is_long { "1w" } else { "5h" }, w.used_percent, w.reset_text.clone(), is_long)
                })
                .collect(),
        })
        .collect();
    ToolQuota { groups, note: "Đang kết nối".to_string() }
}

pub fn gemini_quota(state: &GeminiState) -> ToolQuota {
    let groups = state
        .accounts
        .iter()
        .filter(|a| a.enabled)
        .map(|a| {
            let mut windows = Vec::new();
            if let Some(p) = a.five_hour_percent {
                windows.push(window("5h", p, a.five_hour_reset_text.clone(), false));
            }
            if let Some(p) = a.seven_day_percent {
                windows.push(window("1w", p, a.seven_day_reset_text.clone(), true));
            }
            QuotaGroup { title: a.label.clone(), windows }
        })
        .filter(|g| !g.windows.is_empty())
        .collect();
    ToolQuota { groups, note: "Chờ extension".to_string() }
}

pub fn aistudio_quota(state: &AiStudioState) -> ToolQuota {
    let has_percent = state.signed_in
        || state.web_rate_limit_percent.is_some()
        || state.web_rpd_limit.is_some_and(|l| l > 0);
    if !has_percent {
        return ToolQuota::note("Chờ extension");
    }
    let reset = if state.signed_in && !state.billing_required {
        format!("{}/{} lượt hôm nay", state.requests_today, state.daily_limit)
    } else {
        String::new()
    };
    ToolQuota {
        groups: vec![QuotaGroup {
            title: String::new(),
            windows: vec![window("RPD", state.effective_used_percent(), reset, false)],
        }],
        note: String::new(),
    }
}

pub fn chatgpt_quota(state: &ChatGptState) -> ToolQuota {
    if !state.signed_in {
        return ToolQuota::note("Chưa đăng nhập");
    }
    let windows = state
        .windows
        .iter()
        .map(|w| {
            let label = w.label.to_lowercase();
            let is_long = !label.contains("5h");
            let short = if !is_long {
                "5h".to_string()
            } else if label.contains("week") {
                "1w".to_string()
            } else {
                label.split_whitespace().next().unwrap_or("1w").to_string()
            };
            window(&short, w.used_percent, w.reset_text.clone(), is_long)
        })
        .collect();
    ToolQuota {
        groups: vec![QuotaGroup { title: String::new(), windows }],
        note: "Đang tải".to_string(),
    }
}

/// Providers tracked only through the browser extension: their own numbers when they publish any, otherwise the
/// number of turns with a rough estimate (4% per turn in 5 hours) marked "~". An estimate never warns.
pub fn web_quota(status: &crate::web_ai::WebAiStatus, turns_5h: usize, turns_7d: usize) -> ToolQuota {
    if let Some(percent) = status.percent {
        let reset = status.note.clone().unwrap_or_default();
        return ToolQuota {
            groups: vec![QuotaGroup {
                title: String::new(),
                windows: vec![window(&status.window_tag(), percent, reset, false)],
            }],
            note: String::new(),
        };
    }
    let mut lines = Vec::new();
    if turns_5h > 0 {
        lines.push(format!("~{}% · {turns_5h} lượt/5h", (turns_5h * 4).min(95)));
    }
    if turns_7d > 0 {
        lines.push(format!("{turns_7d} lượt/tuần"));
    }
    lines.extend(status.note.clone());
    ToolQuota::note(&if lines.is_empty() { "Chờ extension".to_string() } else { lines.join("\n") })
}

// ---------------------------------------------------------------------------------------------
// Small pieces
// ---------------------------------------------------------------------------------------------

const ALERT: Color = Color { a: 255, r: 217, g: 98, b: 12 };

fn solid((r, g, b): Rgb) -> Color {
    Color::rgb(r, g, b)
}

fn percent_text(p: f64) -> String {
    format!("{:.0}%", p.clamp(0.0, 100.0))
}

pub fn text(value: &str, size: f64) -> TextBlock {
    TextBlock::new()
        .text(value)
        .font_size(size)
        .text_trimming(TextTrimming::CharacterEllipsis)
}

/// Secondary text. Opacity instead of a fixed gray, so it follows the light and dark themes.
pub fn dim(value: &str, size: f64) -> TextBlock {
    text(value, size).opacity(0.65)
}

pub fn strong(value: &str, size: f64) -> TextBlock {
    text(value, size).font_weight(FontWeight::SEMI_BOLD)
}

/// Transparent 32x32 icon button, like those in the title and command bars of Windows 11.
pub fn icon_button(glyph: &str, name: &str, on_click: impl IntoUnitCallback) -> View {
    Button::new()
        .style(ButtonStyle::Subtle)
        .width(32.0)
        .height(32.0)
        .padding(0.0)
        .automation_name(name)
        .content(FontIcon::new().glyph(glyph).font_size(16.0))
        .on_click(on_click)
        .tooltip(name)
}

pub fn card(content: impl Into<View>) -> Border {
    Border::new()
        .corner_radius(6.0)
        .border_thickness(1.0)
        .border_brush(ThemeBrush::CardStroke)
        .background(ThemeBrush::CardBackground)
        .padding(Thickness::xy(14.0, 12.0))
        .content(content)
}

fn ring(id: TileId, group: &QuotaGroup, size: f64) -> View {
    Grid::new()
        .width(size)
        .height(size)
        .children((
            Image::new()
                .source_data(EncodedImage::new(ring_png(
                    id,
                    group.highest(false),
                    group.highest(true),
                    size,
                )))
                .stretch(Stretch::Uniform)
                .width(size)
                .height(size),
            Border::new()
                .horizontal_alignment(HorizontalAlignment::Center)
                .vertical_alignment(VerticalAlignment::Center)
                .content(provider_logo_view(id.name(), (size * 0.4).round())),
        ))
        .into()
}

fn bar(id: TileId, w: &QuotaWindow, width: f64) -> View {
    let filled = (width * (w.percent / 100.0).clamp(0.0, 1.0)).max(if w.percent > 0.0 { 4.0 } else { 0.0 });
    Border::new()
        .width(width)
        .height(4.0)
        .corner_radius(2.0)
        .background(Color::argb(64, 128, 128, 128))
        .vertical_alignment(VerticalAlignment::Center)
        .content(
            Border::new()
                .width(filled)
                .height(4.0)
                .corner_radius(2.0)
                .horizontal_alignment(HorizontalAlignment::Left)
                .background(solid(tone(id, w.percent, w.is_long))),
        )
        .into()
}

/// "5h 16%" lines, or the note when there is no percentage.
fn value_lines(group: &QuotaGroup, note: &str) -> Vec<View> {
    if group.windows.is_empty() {
        return note.lines().take(2).map(|line| dim(line, 12.0).into()).collect();
    }
    group
        .windows
        .iter()
        .take(2)
        .map(|w| {
            let line = format!("{} {}", w.short, percent_text(w.percent));
            if w.percent >= 80.0 {
                strong(&line, 12.0).foreground(ALERT).into()
            } else {
                dim(&line, 12.0).into()
            }
        })
        .collect()
}

fn ring_with_values(id: TileId, title: &str, group: &QuotaGroup, note: &str) -> View {
    let mut lines: Vec<View> = vec![strong(title, 14.0).into()];
    lines.extend(value_lines(group, note));
    StackPanel::new()
        .orientation(Orientation::Horizontal)
        .spacing(10.0)
        .vertical_alignment(VerticalAlignment::Center)
        .children((
            ring(id, group, 52.0),
            StackPanel::new()
                .vertical_alignment(VerticalAlignment::Center)
                .children(lines),
        ))
        .into()
}

// ---------------------------------------------------------------------------------------------
// Tiles
// ---------------------------------------------------------------------------------------------

fn small_tile(id: TileId, quota: &ToolQuota) -> View {
    StackPanel::new()
        .spacing(4.0)
        .horizontal_alignment(HorizontalAlignment::Center)
        .vertical_alignment(VerticalAlignment::Center)
        .children((
            ring(id, &quota.merged(), 46.0),
            text(id.name(), 12.0).horizontal_alignment(HorizontalAlignment::Center),
        ))
        .into()
}

/// 3x1 and 4x1: straight bars for one quota group, a ring per group for several.
fn long_tile(id: TileId, quota: &ToolQuota, width: f64) -> View {
    if quota.groups.len() > 1 && id == TileId::Antigravity {
        let groups: Vec<View> = quota
            .groups
            .iter()
            .take(2)
            .enumerate()
            .map(|(i, g)| {
                Border::new()
                    .grid_column(i as i32)
                    .content(ring_with_values(id, &g.title, g, &quota.note))
                    .into()
            })
            .collect();
        return Grid::new()
            .margin(Thickness::xy(10.0, 0.0))
            .columns([GridLength::STAR, GridLength::STAR])
            .children(groups)
            .into();
    }

    let group = quota.merged();
    let mut lines: Vec<View> = vec![strong(id.name(), 14.0).into()];
    if group.windows.is_empty() {
        lines.push(dim(&quota.note.replace('\n', " · "), 12.0).into());
    }
    let bar_width = width - BORDERS - 14.0 * 2.0 - 26.0 - 12.0 - 26.0 - 40.0 - 8.0 * 2.0;
    for w in group.windows.iter().take(2) {
        lines.push(
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(8.0)
                .children((
                    dim(&w.short, 12.0).width(26.0),
                    bar(id, w, bar_width),
                    strong(&percent_text(w.percent), 12.0)
                        .width(40.0)
                        .text_alignment(TextAlignment::Right),
                ))
                .into(),
        );
    }
    StackPanel::new()
        .orientation(Orientation::Horizontal)
        .spacing(12.0)
        .margin(Thickness::xy(14.0, 0.0))
        .vertical_alignment(VerticalAlignment::Center)
        .children((
            provider_logo_view(id.name(), 26.0),
            StackPanel::new()
                .spacing(1.0)
                .vertical_alignment(VerticalAlignment::Center)
                .children(lines),
        ))
        .into()
}

fn large_tile(id: TileId, quota: &ToolQuota) -> View {
    let group = quota.merged();
    let mut lines: Vec<View> = vec![strong(id.name(), 14.0).into()];
    lines.extend(value_lines(&group, &quota.note));
    Grid::new()
        .margin(12.0)
        .rows([GridLength::STAR, GridLength::Auto])
        .children((
            Border::new()
                .horizontal_alignment(HorizontalAlignment::Left)
                .vertical_alignment(VerticalAlignment::Top)
                .content(ring(id, &group, 76.0)),
            StackPanel::new().grid_row(1).children(lines),
        ))
        .into()
}

fn activity_tile(stats: &OverviewStats, latest_age: &str, width: f64, is_large: bool) -> View {
    let today = stats.days.last().map(|d| d.total()).unwrap_or(0);
    let header = Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .children((
            strong("Hoạt động", 14.0),
            dim(&format!("{today} lượt hôm nay"), 12.0)
                .grid_column(1)
                .vertical_alignment(VerticalAlignment::Center),
        ));
    let mut rows: Vec<View> = vec![header.into()];

    if let Some(ev) = stats.recent.first() {
        let delta = if ev.delta_percent > 0.0 {
            format!("+{}%", (ev.delta_percent * 100.0).round() / 100.0)
        } else {
            String::new()
        };
        rows.push(
            Grid::new()
                .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                .column_spacing(6.0)
                .children((
                    provider_logo_view(&ev.provider, 14.0),
                    dim(latest_age, 12.0).grid_column(1),
                    strong(&delta, 12.0).grid_column(2),
                ))
                .into(),
        );
        let title = ev
            .conversation_title
            .clone()
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(|| clean_event_title(ev));
        rows.push(strong(&title, 13.0).into());
    } else {
        rows.push(dim("Chưa có hoạt động", 12.0).into());
    }

    let top = StackPanel::new().spacing(3.0).children(rows);
    if !is_large {
        return Border::new()
            .padding(Thickness::xy(14.0, 0.0))
            .content(top.vertical_alignment(VerticalAlignment::Center))
            .into();
    }

    let busiest = stats.days.iter().map(|d| d.total()).max().unwrap_or(0).max(1);
    let day_width = (width - BORDERS - 24.0 - 6.0 * 6.0) / 7.0;
    let days: Vec<View> = stats
        .days
        .iter()
        .enumerate()
        .map(|(i, d)| {
            let is_today = i + 1 == stats.days.len();
            let height = (d.total() as f64 / busiest as f64 * 30.0).max(3.0);
            let fill: Brush = if is_today {
                ThemeBrush::Accent.into()
            } else {
                Color::argb(80, 128, 128, 128).into()
            };
            let label = if is_today { strong(&d.label, 10.0) } else { dim(&d.label, 10.0) };
            StackPanel::new()
                .width(day_width)
                .spacing(2.0)
                .vertical_alignment(VerticalAlignment::Bottom)
                .children((
                    Border::new().height(height).corner_radius(2.0).background(fill),
                    label.horizontal_alignment(HorizontalAlignment::Center),
                ))
                .into()
        })
        .collect();
    Grid::new()
        .margin(12.0)
        .rows([GridLength::STAR, GridLength::Auto])
        .children((
            top,
            StackPanel::new()
                .grid_row(1)
                .orientation(Orientation::Horizontal)
                .spacing(6.0)
                .children(days),
        ))
        .into()
}

/// The face of a tile, without its frame.
pub fn tile_face(tile: &Tile, quota: &ToolQuota, stats: &OverviewStats, latest_age: &str) -> View {
    let (width, _) = tile_size(tile);
    if tile.id == TileId::Activity {
        return activity_tile(stats, latest_age, width, tile.style == TileStyle::Large);
    }
    match tile.style {
        TileStyle::Small => small_tile(tile.id, quota),
        TileStyle::Medium => Border::new()
            .padding(Thickness::xy(10.0, 0.0))
            .content(ring_with_values(tile.id, tile.id.name(), &quota.merged(), &quota.note))
            .into(),
        TileStyle::Long | TileStyle::Wide => long_tile(tile.id, quota, width),
        TileStyle::Large => large_tile(tile.id, quota),
    }
}

/// Frame of a tile. The border turns orange when a quota reaches 80%.
pub fn tile_frame(tile: &Tile, quota: &ToolQuota) -> Border {
    let (width, height) = tile_size(tile);
    let stroke: Brush = if quota.is_alert() { ALERT.into() } else { ThemeBrush::CardStroke.into() };
    Border::new()
        .width(width)
        .height(height)
        .corner_radius(6.0)
        .border_thickness(1.0)
        .border_brush(stroke)
        .background(ThemeBrush::CardBackground)
        .horizontal_alignment(HorizontalAlignment::Left)
        .vertical_alignment(VerticalAlignment::Top)
}

/// The corner a tile is resized by.
pub fn resize_mark(face: View) -> View {
    Grid::new()
        .children((
            face,
            Border::new()
                .width(12.0)
                .height(12.0)
                .margin(4.0)
                .border_thickness(Thickness::new(0.0, 0.0, 2.0, 2.0))
                .corner_radius(CornerRadius::new(0.0, 0.0, 4.0, 0.0))
                .border_brush(ThemeBrush::Accent)
                .horizontal_alignment(HorizontalAlignment::Right)
                .vertical_alignment(VerticalAlignment::Bottom),
        ))
        .into()
}

/// A tile while editing: its frame plus the remove badge hanging over the corner.
pub fn edit_frame(tile: &Tile, frame: Border) -> Border {
    let (width, height) = tile_size(tile);
    Border::new()
        .width(width)
        .height(height)
        .horizontal_alignment(HorizontalAlignment::Left)
        .vertical_alignment(VerticalAlignment::Top)
        .content(Grid::new().children((
            frame,
            Border::new()
                .width(20.0)
                .height(20.0)
                .corner_radius(10.0)
                .margin(Thickness::new(-BADGE_OVERHANG, -BADGE_OVERHANG, 0.0, 0.0))
                .background(ThemeBrush::PrimaryText)
                .horizontal_alignment(HorizontalAlignment::Left)
                .vertical_alignment(VerticalAlignment::Top)
                .content(
                    FontIcon::new()
                        .glyph("\u{E738}")
                        .font_size(10.0)
                        .foreground(ThemeBrush::SolidBackground),
                ),
        )))
}

// ---------------------------------------------------------------------------------------------
// Detail page
// ---------------------------------------------------------------------------------------------

/// One card per quota group: label, percentage, bar and reset time of every window.
pub fn quota_cards(id: TileId, quota: &ToolQuota) -> Vec<View> {
    if !quota.has_data() {
        return vec![card(dim(&quota.note.replace('\n', " · "), 14.0)).into()];
    }
    let show_titles = quota.groups.len() > 1;
    quota
        .groups
        .iter()
        .filter(|g| !g.windows.is_empty())
        .map(|g| {
            let mut rows: Vec<View> = Vec::new();
            if show_titles && !g.title.is_empty() {
                rows.push(strong(&g.title, 14.0).into());
            }
            for w in &g.windows {
                rows.push(window_row(id, &w.long_label(), w, CARD_INNER_WIDTH));
            }
            card(StackPanel::new().spacing(12.0).children(rows)).into()
        })
        .collect()
}

/// Label, percentage, bar and reset time of one window.
fn window_row(id: TileId, label: &str, w: &QuotaWindow, width: f64) -> View {
    let value = strong(&percent_text(w.percent), 14.0).grid_column(1);
    let mut lines: Vec<View> = vec![
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .column_spacing(8.0)
            .children((
                text(label, 14.0),
                if w.percent >= 80.0 { value.foreground(ALERT) } else { value },
            ))
            .into(),
        bar(id, w, width),
    ];
    if !w.reset.trim().is_empty() {
        lines.push(dim(&w.reset, 12.0).into());
    }
    StackPanel::new().spacing(5.0).children(lines).into()
}

/// Same row for a limit that is not one of the main windows, such as a single model.
pub fn quota_row(id: TileId, label: &str, percent: f64, reset: &str, width: f64) -> View {
    window_row(id, label, &window("", percent, reset.to_string(), true), width)
}
