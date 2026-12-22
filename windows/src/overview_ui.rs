//! Redesigned Overview Dashboard UI components for Usage Follow Windows (WinUI 3 / windows-reactor).
//! Mirrors the macOS `OverviewDashboard.swift` layout:
//! - Alert banner for quotas >= 80%
//! - Antigravity 2-group card (Claude & GPT / Gemini)
//! - Provider cards (Claude, ChatGPT, Gemini) with account line, ProgressRing, and weekly bar
//! - 7-day Totals tile
//! - 7-day Activity Chart (Stacked Bar / Quota % Line toggle)
//! - Recent 3 events card

use std::collections::HashMap;

use windows_reactor::*;

use crate::antigravity_service::{AgyQuotaGroup, AgyQuotaWindow, AntigravityState};
use crate::chatgpt_service::ChatGptState;
use crate::gemini_service::GeminiState;
use crate::overview_stats::{
    chatgpt_icon_uri, clean_event_title, provider_icon_bytes, OverviewStats,
};
use crate::usage_service::ClaudeAccountState;

pub fn level_color(percent: f64) -> Color {
    if percent >= 95.0 {
        Color::rgb(220, 38, 38)
    } else if percent >= 80.0 {
        Color::rgb(234, 88, 12)
    } else {
        Color::rgb(22, 163, 74)
    }
}

pub fn provider_color_ov(provider: &str) -> Color {
    match provider {
        "Claude" => Color::rgb(217, 92, 48),
        "Antigravity" => Color::rgb(128, 120, 222),
        "Gemini" => Color::rgb(56, 138, 222),
        "AI Studio" => Color::rgb(42, 122, 240),
        "ChatGPT" => Color::rgb(28, 158, 117),
        "Perplexity" => Color::rgb(31, 168, 173),
        "Grok" => Color::rgb(140, 148, 168),
        "Poe" => Color::rgb(117, 97, 230),
        "DeepSeek" => Color::rgb(61, 115, 242),
        "Qwen" => Color::rgb(112, 89, 235),
        _ => Color::rgb(130, 135, 145),
    }
}

pub fn provider_tab_icon(provider: &str) -> Option<Icon> {
    if provider == "ChatGPT" {
        if let Some(uri) = chatgpt_icon_uri() {
            if let Ok(ic) = Icon::bitmap(uri, true) {
                return Some(ic);
            }
        }
    }
    let bytes = provider_icon_bytes(provider)?;
    Some(Icon::image_data(EncodedImage::from_static(bytes)))
}

pub fn provider_logo_view(provider: &str, size: f64) -> View {
    if provider == "ChatGPT" {
        if let Some(uri) = chatgpt_icon_uri() {
            if let Ok(bi) = BitmapIcon::new().show_as_monochrome(true).uri_source(uri) {
                return bi.width(size).height(size).into();
            }
        }
    }
    if let Some(bytes) = provider_icon_bytes(provider) {
        return Image::new()
            .source_data(EncodedImage::from_static(bytes))
            .stretch(Stretch::Uniform)
            .width(size)
            .height(size)
            .into();
    }
    Border::new()
        .width(size)
        .height(size)
        .corner_radius(size / 2.0)
        .background(provider_color_ov(provider))
        .into()
}

pub fn usage_ring(percent: Option<f64>, size: f64) -> View {
    let p = percent.unwrap_or(0.0).clamp(0.0, 100.0);
    let label = match percent {
        Some(v) => format!("{v:.1}%"),
        None => "--".to_string(),
    };
    let ring_color = match percent {
        Some(v) => level_color(v),
        None => Color::argb(40, 130, 135, 145),
    };
    let font_sz = if size >= 54.0 { 11.0 } else { 9.5 };

    Grid::new()
        .width(size)
        .height(size)
        .children((
            ProgressRing::new()
                .minimum(0.0)
                .maximum(100.0)
                .value(if percent.is_some() { p } else { 0.0 })
                .is_indeterminate(false)
                .is_active(true)
                .width(size)
                .height(size),
            TextBlock::new()
                .text(&label)
                .font_size(font_sz)
                .font_weight(FontWeight::BOLD)
                .foreground(ring_color)
                .horizontal_alignment(HorizontalAlignment::Center)
                .vertical_alignment(VerticalAlignment::Center),
        ))
        .into()
}

pub fn compact_limit_bar(title: &str, percent: Option<f64>, trailing: &str) -> View {
    let pct_str = match percent {
        Some(v) => format!("{v:.1}%"),
        None => "--".to_string(),
    };
    let pct_col = match percent {
        Some(v) => level_color(v),
        None => Color::rgb(130, 135, 145),
    };
    let val = percent.unwrap_or(0.0).clamp(0.0, 100.0);

    let mut items: Vec<View> = Vec::new();
    items.push(
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .column_spacing(4.0)
            .children((
                TextBlock::new()
                    .text(title)
                    .font_size(10.0)
                    .foreground(Color::rgb(130, 135, 145)),
                TextBlock::new()
                    .grid_column(1)
                    .text(&pct_str)
                    .font_size(10.0)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .foreground(pct_col),
            ))
            .into(),
    );
    items.push(
        ProgressBar::new()
            .minimum(0.0)
            .maximum(100.0)
            .value(val)
            .height(4.0)
            .into(),
    );
    if !trailing.trim().is_empty() {
        items.push(
            TextBlock::new()
                .text(trailing)
                .font_size(9.5)
                .foreground(Color::rgb(130, 135, 145))
                .text_trimming(TextTrimming::CharacterEllipsis)
                .into(),
        );
    }

    StackPanel::new().spacing(2.0).children(items).into()
}

fn card_shell(content: impl Into<View>) -> View {
    Border::new()
        .corner_radius(10.0)
        .border_thickness(Thickness::uniform(1.0))
        .border_brush(Color::argb(38, 128, 128, 140))
        .background(Color::argb(18, 128, 128, 140))
        .padding(Thickness::uniform(10.0))
        .content(content)
        .into()
}

fn provider_header(provider: &str, account_line: &str, badge: &str) -> View {
    let sub = if account_line.trim().is_empty() {
        "Chưa kết nối"
    } else {
        account_line
    };
    let title_stack = StackPanel::new()
        .grid_column(1)
        .spacing(1.0)
        .children((
            TextBlock::new()
                .text(provider)
                .font_size(12.0)
                .font_weight(FontWeight::SEMI_BOLD),
            TextBlock::new()
                .text(sub)
                .font_size(10.0)
                .foreground(Color::rgb(130, 135, 145))
                .text_trimming(TextTrimming::CharacterEllipsis),
        ));

    if badge.trim().is_empty() {
        Grid::new()
            .columns([GridLength::Auto, GridLength::STAR])
            .column_spacing(7.0)
            .children((
                provider_logo_view(provider, 18.0),
                title_stack,
            ))
            .into()
    } else {
        let pcol = provider_color_ov(provider);
        let badge_view = Border::new()
            .grid_column(2)
            .corner_radius(8.0)
            .background(Color::argb(36, pcol.r, pcol.g, pcol.b))
            .padding(Thickness::new(6.0, 2.0, 6.0, 2.0))
            .vertical_alignment(VerticalAlignment::Center)
            .content(
                TextBlock::new()
                    .text(badge)
                    .font_size(9.5)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .foreground(pcol),
            );
        Grid::new()
            .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
            .column_spacing(7.0)
            .children((provider_logo_view(provider, 18.0), title_stack, badge_view))
            .into()
    }
}

fn short_group_name(name: &str) -> &'static str {
    if name.to_ascii_lowercase().contains("gemini") {
        "Gemini"
    } else {
        "Claude/GPT"
    }
}

fn short_window_label(label: &str) -> &str {
    if label.starts_with("5h") {
        "5h"
    } else if label.to_ascii_lowercase().contains("week") {
        "Tuần"
    } else {
        label
    }
}

fn find_agy_window<'a>(group: Option<&'a AgyQuotaGroup>, prefix: &str) -> Option<&'a AgyQuotaWindow> {
    group?.windows.iter().find(|w| {
        w.label
            .to_ascii_lowercase()
            .starts_with(&prefix.to_ascii_lowercase())
    })
}

pub fn build_alert_banner(
    claude_accounts: &[ClaudeAccountState],
    agy: Option<&AntigravityState>,
    gemini: &GeminiState,
    chatgpt: &ChatGptState,
) -> Option<View> {
    struct AlertItem {
        name: String,
        percent: f64,
        reset: String,
    }
    let mut alerts: Vec<AlertItem> = Vec::new();

    for a in claude_accounts.iter().filter(|a| a.enabled) {
        if let Some(u) = &a.usage {
            if let Some(fh) = &u.five_hour {
                alerts.push(AlertItem {
                    name: "Claude · Phiên 5h".to_string(),
                    percent: fh.percent(),
                    reset: fh.reset_text(),
                });
            }
            if let Some(sd) = &u.seven_day {
                alerts.push(AlertItem {
                    name: "Claude · Tuần".to_string(),
                    percent: sd.percent(),
                    reset: sd.reset_text(),
                });
            }
        }
    }
    if let Some(a) = agy {
        if a.connected {
            for g in &a.quota_groups {
                for w in &g.windows {
                    alerts.push(AlertItem {
                        name: format!(
                            "Antigravity · {} · {}",
                            short_group_name(&g.name),
                            short_window_label(&w.label)
                        ),
                        percent: w.used_percent,
                        reset: w.reset_text.clone(),
                    });
                }
            }
        }
    }
    for a in gemini.accounts.iter().filter(|a| a.enabled) {
        if let Some(p) = a.five_hour_percent {
            alerts.push(AlertItem {
                name: "Gemini · Phiên 5h".to_string(),
                percent: p,
                reset: a.five_hour_reset_text.clone(),
            });
        }
        if let Some(p) = a.seven_day_percent {
            alerts.push(AlertItem {
                name: "Gemini · Tuần".to_string(),
                percent: p,
                reset: a.seven_day_reset_text.clone(),
            });
        }
    }
    if chatgpt.signed_in {
        for w in &chatgpt.windows {
            alerts.push(AlertItem {
                name: format!("ChatGPT · {}", w.label),
                percent: w.used_percent,
                reset: w.reset_text.clone(),
            });
        }
    }

    alerts.retain(|x| x.percent >= 80.0);
    alerts.sort_by(|a, b| b.percent.total_cmp(&a.percent));
    let top = alerts.first()?;
    let col = level_color(top.percent);
    let icon_txt = if top.percent >= 100.0 { "⛔" } else { "⚠" };

    let mut text_col: Vec<View> = vec![TextBlock::new()
        .text(&format!("{} · {:.2}%", top.name, top.percent))
        .font_size(11.5)
        .font_weight(FontWeight::SEMI_BOLD)
        .into()];
    if !top.reset.trim().is_empty() {
        text_col.push(
            TextBlock::new()
                .text(&top.reset)
                .font_size(10.0)
                .foreground(Color::rgb(130, 135, 145))
                .into(),
        );
    }

    let extra = if alerts.len() > 1 {
        format!("+{} cảnh báo", alerts.len() - 1)
    } else {
        String::new()
    };

    Some(
        Border::new()
            .corner_radius(10.0)
            .border_thickness(Thickness::uniform(1.0))
            .border_brush(Color::argb(120, col.r, col.g, col.b))
            .background(Color::argb(32, col.r, col.g, col.b))
            .padding(Thickness::new(10.0, 8.0, 10.0, 8.0))
            .content(
                Grid::new()
                    .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                    .column_spacing(8.0)
                    .children((
                        TextBlock::new()
                            .text(icon_txt)
                            .font_size(14.0)
                            .foreground(col)
                            .vertical_alignment(VerticalAlignment::Center),
                        StackPanel::new()
                            .grid_column(1)
                            .spacing(1.0)
                            .children(text_col),
                        TextBlock::new()
                            .grid_column(2)
                            .text(&extra)
                            .font_size(10.0)
                            .font_weight(FontWeight::SEMI_BOLD)
                            .foreground(Color::rgb(130, 135, 145))
                            .vertical_alignment(VerticalAlignment::Center),
                    )),
            )
            .into(),
    )
}

fn agy_group_panel(title: &str, group: Option<&AgyQuotaGroup>) -> View {
    let w5 = find_agy_window(group, "5h");
    let wk = find_agy_window(group, "weekly");
    let worst = [w5.map(|w| w.used_percent), wk.map(|w| w.used_percent)]
        .into_iter()
        .flatten()
        .reduce(f64::max);
    let warn_border = match worst {
        Some(v) if v >= 80.0 => {
            let c = level_color(v);
            Color::argb(145, c.r, c.g, c.b)
        }
        _ => Color::argb(24, 128, 128, 140),
    };

    Border::new()
        .corner_radius(8.0)
        .border_thickness(Thickness::uniform(1.0))
        .border_brush(warn_border)
        .background(Color::argb(14, 128, 128, 140))
        .padding(Thickness::uniform(8.0))
        .content(
            StackPanel::new().spacing(6.0).children((
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .children((
                        TextBlock::new()
                            .text(title)
                            .font_size(10.5)
                            .font_weight(FontWeight::SEMI_BOLD)
                            .foreground(Color::rgb(145, 150, 160)),
                        TextBlock::new()
                            .grid_column(1)
                            .text("cao nhất")
                            .font_size(9.0)
                            .foreground(Color::rgb(120, 125, 135)),
                    )),
                Grid::new()
                    .columns([GridLength::Auto, GridLength::STAR])
                    .column_spacing(8.0)
                    .children((
                        usage_ring(worst, 50.0),
                        StackPanel::new()
                            .grid_column(1)
                            .spacing(4.0)
                            .vertical_alignment(VerticalAlignment::Center)
                            .children((
                                compact_limit_bar(
                                    "5h",
                                    w5.map(|w| w.used_percent),
                                    w5.map(|w| w.reset_text.as_str()).unwrap_or(""),
                                ),
                                compact_limit_bar(
                                    "Tuần",
                                    wk.map(|w| w.used_percent),
                                    wk.map(|w| w.reset_text.as_str()).unwrap_or(""),
                                ),
                            )),
                    )),
            )),
        )
        .into()
}

pub fn build_antigravity_card(agy: Option<&AntigravityState>) -> View {
    let connected = agy.is_some_and(|a| a.connected);
    let groups = agy.map(|a| a.quota_groups.as_slice()).unwrap_or(&[]);
    let claude_grp = groups
        .iter()
        .find(|g| !g.name.to_ascii_lowercase().contains("gemini"));
    let gemini_grp = groups
        .iter()
        .find(|g| g.name.to_ascii_lowercase().contains("gemini"));

    let info = if connected {
        let mut parts: Vec<&str> = Vec::new();
        if let Some(plan) = agy.and_then(|a| a.plan.as_ref()) {
            if let Some(em) = plan.email.as_deref().filter(|s| !s.trim().is_empty()) {
                parts.push(em);
            }
            if let Some(pn) = plan.plan_name.as_deref().filter(|s| !s.trim().is_empty()) {
                parts.push(pn);
            }
        }
        if parts.is_empty() {
            if let Some(lbl) = agy
                .and_then(|a| a.active_account_label.as_deref())
                .filter(|s| !s.trim().is_empty())
            {
                parts.push(lbl);
            }
        }
        parts.join(" · ")
    } else {
        String::new()
    };

    let badge = if connected {
        agy.and_then(|a| a.connection_mode.as_deref())
            .unwrap_or("Đã kết nối")
    } else {
        "Ngoại tuyến"
    };

    let mut left = agy_group_panel("Claude và GPT", claude_grp);
    let mut right = agy_group_panel("Gemini", gemini_grp);
    let _ = (&mut left, &mut right);

    card_shell(
        StackPanel::new().spacing(8.0).children((
            provider_header("Antigravity", &info, badge),
            Grid::new()
                .columns([GridLength::STAR, GridLength::STAR])
                .column_spacing(8.0)
                .children((
                    Border::new().grid_column(0).content(left),
                    Border::new().grid_column(1).content(right),
                )),
        )),
    )
}

fn ring_with_weekly(ring: Option<f64>, caption: &str, bar_title: &str, bar: Option<f64>) -> View {
    Grid::new()
        .columns([GridLength::Auto, GridLength::STAR])
        .column_spacing(8.0)
        .children((
            usage_ring(ring, 54.0),
            StackPanel::new()
                .grid_column(1)
                .spacing(5.0)
                .vertical_alignment(VerticalAlignment::Center)
                .children((
                    TextBlock::new()
                        .text(caption)
                        .font_size(9.5)
                        .foreground(Color::rgb(130, 135, 145))
                        .text_wrapping(TextWrapping::Wrap),
                    compact_limit_bar(bar_title, bar, ""),
                )),
        ))
        .into()
}

pub fn build_provider_grid(
    claude_accounts: &[ClaudeAccountState],
    chatgpt: &ChatGptState,
    gemini: &GeminiState,
    stats: &OverviewStats,
) -> View {
    // Claude card
    let enabled_claude: Vec<&ClaudeAccountState> =
        claude_accounts.iter().filter(|a| a.enabled).collect();
    let claude_primary = enabled_claude.iter().copied().max_by(|a, b| {
        let pa = a
            .usage
            .as_ref()
            .and_then(|u| u.five_hour.as_ref())
            .map(|l| l.percent())
            .unwrap_or(-1.0);
        let pb = b
            .usage
            .as_ref()
            .and_then(|u| u.five_hour.as_ref())
            .map(|l| l.percent())
            .unwrap_or(-1.0);
        pa.total_cmp(&pb)
    });
    let claude_who = claude_primary
        .map(|a| {
            let base = a.email.as_deref().unwrap_or(a.label.as_str());
            if enabled_claude.len() > 1 {
                format!("{base} +{}", enabled_claude.len() - 1)
            } else {
                base.to_string()
            }
        })
        .unwrap_or_default();
    let c5 = claude_primary.and_then(|a| a.usage.as_ref()?.five_hour.as_ref());
    let c7 = claude_primary.and_then(|a| a.usage.as_ref()?.seven_day.as_ref());
    let c_cap = match c5 {
        Some(l) if !l.reset_text().is_empty() => format!("Phiên 5h · {}", l.reset_text()),
        Some(_) => "Phiên 5h".to_string(),
        None => "Chưa có dữ liệu".to_string(),
    };
    let claude_card = card_shell(StackPanel::new().spacing(8.0).children((
        provider_header("Claude", &claude_who, ""),
        ring_with_weekly(c5.map(|l| l.percent()), &c_cap, "Tuần", c7.map(|l| l.percent())),
    )));

    // ChatGPT card
    let cg_primary = chatgpt
        .windows
        .iter()
        .find(|w| w.label.starts_with("5h"))
        .or_else(|| chatgpt.windows.first());
    let cg_long = chatgpt
        .windows
        .iter()
        .find(|w| cg_primary.map(|p| p.label != w.label).unwrap_or(true));
    let cg_info = if chatgpt.signed_in {
        let mut parts: Vec<&str> = Vec::new();
        if let Some(e) = chatgpt.email.as_deref().filter(|s| !s.trim().is_empty()) {
            parts.push(e);
        }
        if let Some(p) = chatgpt.plan.as_deref().filter(|s| !s.trim().is_empty()) {
            parts.push(p);
        }
        parts.join(" · ")
    } else {
        String::new()
    };
    let cg_cap = match cg_primary {
        Some(w) if !w.reset_text.trim().is_empty() => format!("{} · {}", w.label, w.reset_text),
        Some(w) => w.label.clone(),
        None if chatgpt.signed_in => "Đang tải...".to_string(),
        None => "Chưa đăng nhập".to_string(),
    };
    let cg_bar_title = cg_long
        .map(|w| {
            if w.label.to_ascii_lowercase().contains("week") {
                "Tuần"
            } else {
                w.label.as_str()
            }
        })
        .unwrap_or("Tuần");
    let chatgpt_card = card_shell(StackPanel::new().spacing(8.0).children((
        provider_header("ChatGPT", &cg_info, ""),
        ring_with_weekly(
            cg_primary.map(|w| w.used_percent),
            &cg_cap,
            cg_bar_title,
            cg_long.map(|w| w.used_percent),
        ),
    )));

    // Gemini card
    let enabled_gem: Vec<&crate::gemini_service::GeminiAccountState> =
        gemini.accounts.iter().filter(|a| a.enabled).collect();
    let gem_primary = enabled_gem.iter().copied().max_by(|a, b| {
        a.five_hour_percent
            .unwrap_or(-1.0)
            .total_cmp(&b.five_hour_percent.unwrap_or(-1.0))
    });
    let gem_who = gem_primary
        .map(|a| {
            let base = a.email.as_deref().unwrap_or(a.label.as_str());
            if enabled_gem.len() > 1 {
                format!("{base} +{}", enabled_gem.len() - 1)
            } else {
                base.to_string()
            }
        })
        .unwrap_or_default();
    let gem_cap = match gem_primary {
        Some(a) if !a.five_hour_reset_text.trim().is_empty() => {
            format!("Phiên 5h · {}", a.five_hour_reset_text)
        }
        Some(_) => "Phiên 5h".to_string(),
        None => "Extension chờ đồng bộ".to_string(),
    };
    let gemini_card = card_shell(StackPanel::new().spacing(8.0).children((
        provider_header("Gemini", &gem_who, ""),
        ring_with_weekly(
            gem_primary.and_then(|a| a.five_hour_percent),
            &gem_cap,
            "Tuần",
            gem_primary.and_then(|a| a.seven_day_percent),
        ),
    )));

    // 7-day totals tile
    let mut total_rows: Vec<View> = vec![TextBlock::new()
        .text("Lượt 7 ngày")
        .font_size(12.0)
        .font_weight(FontWeight::SEMI_BOLD)
        .into()];
    for prov in ["Claude", "Antigravity", "Gemini", "ChatGPT"] {
        let count = stats.totals.get(prov).copied().unwrap_or(0);
        total_rows.push(
            Grid::new()
                .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                .column_spacing(6.0)
                .children((
                    provider_logo_view(prov, 13.0),
                    TextBlock::new()
                        .grid_column(1)
                        .text(prov)
                        .font_size(10.5)
                        .foreground(Color::rgb(130, 135, 145))
                        .vertical_alignment(VerticalAlignment::Center),
                    TextBlock::new()
                        .grid_column(2)
                        .text(&count.to_string())
                        .font_size(11.0)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .vertical_alignment(VerticalAlignment::Center),
                ))
                .into(),
        );
    }
    let totals_tile = card_shell(StackPanel::new().spacing(6.0).children(total_rows));

    StackPanel::new()
        .spacing(8.0)
        .children((
            Grid::new()
                .columns([GridLength::STAR, GridLength::STAR])
                .column_spacing(8.0)
                .children((
                    Border::new().grid_column(0).content(claude_card),
                    Border::new().grid_column(1).content(chatgpt_card),
                )),
            Grid::new()
                .columns([GridLength::STAR, GridLength::STAR])
                .column_spacing(8.0)
                .children((
                    Border::new().grid_column(0).content(gemini_card),
                    Border::new().grid_column(1).content(totals_tile),
                )),
        ))
        .into()
}

pub fn build_chart_card(
    stats: &OverviewStats,
    is_line_mode: bool,
    on_bars: impl IntoUnitCallback,
    on_line: impl IntoUnitCallback,
) -> View {
    let header = Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .column_spacing(8.0)
        .children((
            TextBlock::new()
                .text("Hoạt động 7 ngày")
                .font_size(12.0)
                .font_weight(FontWeight::SEMI_BOLD)
                .vertical_alignment(VerticalAlignment::Center),
            StackPanel::new()
                .grid_column(1)
                .orientation(Orientation::Horizontal)
                .spacing(4.0)
                .children((
                    Button::new()
                        .content(
                            TextBlock::new()
                                .text("Lượt/ngày")
                                .font_size(10.5)
                                .font_weight(if !is_line_mode {
                                    FontWeight::BOLD
                                } else {
                                    FontWeight::NORMAL
                                })
                                .foreground(if !is_line_mode {
                                    Color::rgb(59, 130, 246)
                                } else {
                                    Color::rgb(130, 135, 145)
                                }),
                        )
                        .padding(Thickness::new(8.0, 3.0, 8.0, 3.0))
                        .on_click(on_bars),
                    Button::new()
                        .content(
                            TextBlock::new()
                                .text("Mức dùng %")
                                .font_size(10.5)
                                .font_weight(if is_line_mode {
                                    FontWeight::BOLD
                                } else {
                                    FontWeight::NORMAL
                                })
                                .foreground(if is_line_mode {
                                    Color::rgb(59, 130, 246)
                                } else {
                                    Color::rgb(130, 135, 145)
                                }),
                        )
                        .padding(Thickness::new(8.0, 3.0, 8.0, 3.0))
                        .on_click(on_line),
                )),
        ));

    let chart_body: View = if is_line_mode {
        build_line_chart(stats)
    } else {
        build_stacked_bar_chart(stats)
    };

    // Legend
    let mut legend_items: Vec<View> = Vec::new();
    for prov in ["Claude", "Antigravity", "Gemini", "ChatGPT"] {
        legend_items.push(
            StackPanel::new()
                .orientation(Orientation::Horizontal)
                .spacing(4.0)
                .children((
                    Border::new()
                        .width(8.0)
                        .height(8.0)
                        .corner_radius(4.0)
                        .background(provider_color_ov(prov))
                        .vertical_alignment(VerticalAlignment::Center),
                    TextBlock::new()
                        .text(prov)
                        .font_size(9.5)
                        .foreground(Color::rgb(130, 135, 145))
                        .vertical_alignment(VerticalAlignment::Center),
                ))
                .into(),
        );
    }
    let legend = StackPanel::new()
        .orientation(Orientation::Horizontal)
        .spacing(10.0)
        .horizontal_alignment(HorizontalAlignment::Center)
        .children(legend_items);

    card_shell(StackPanel::new().spacing(8.0).children((header, chart_body, legend)))
}

fn build_stacked_bar_chart(stats: &OverviewStats) -> View {
    let max_total = stats.days.iter().map(|d| d.total()).max().unwrap_or(0);
    if max_total == 0 {
        return TextBlock::new()
            .text("Chưa có dữ liệu trong 7 ngày gần đây.")
            .font_size(11.0)
            .foreground(Color::rgb(130, 135, 145))
            .horizontal_alignment(HorizontalAlignment::Center)
            .margin(Thickness::new(0.0, 24.0, 0.0, 24.0))
            .into();
    }

    let max_bar_h = 84.0_f64;
    let mut cols: Vec<View> = Vec::new();

    for (idx, day) in stats.days.iter().enumerate() {
        let total = day.total();
        let mut segs: Vec<View> = Vec::new();

        // Top-to-bottom stack: ChatGPT, Gemini, Antigravity, Claude
        let layers = [
            ("ChatGPT", day.chatgpt),
            ("Gemini", day.gemini),
            ("Antigravity", day.antigravity),
            ("Claude", day.claude),
        ];
        for (prov, cnt) in layers {
            if cnt == 0 {
                continue;
            }
            let h = ((cnt as f64 / max_total as f64) * max_bar_h).max(3.0);
            segs.push(
                Border::new()
                    .width(22.0)
                    .height(h)
                    .corner_radius(2.0)
                    .background(provider_color_ov(prov))
                    .into(),
            );
        }

        let total_str = if total > 0 {
            total.to_string()
        } else {
            String::new()
        };
        let bar_area = Border::new()
            .height(max_bar_h + 16.0)
            .vertical_alignment(VerticalAlignment::Bottom)
            .content(
                StackPanel::new()
                    .vertical_alignment(VerticalAlignment::Bottom)
                    .horizontal_alignment(HorizontalAlignment::Center)
                    .spacing(1.0)
                    .children((
                        TextBlock::new()
                            .text(&total_str)
                            .font_size(9.0)
                            .foreground(Color::rgb(130, 135, 145))
                            .horizontal_alignment(HorizontalAlignment::Center),
                        StackPanel::new().spacing(1.0).children(segs),
                    )),
            );

        let col_view = StackPanel::new()
            .grid_column(idx as i32)
            .spacing(4.0)
            .horizontal_alignment(HorizontalAlignment::Center)
            .children((
                bar_area,
                TextBlock::new()
                    .text(&day.label)
                    .font_size(10.0)
                    .foreground(Color::rgb(130, 135, 145))
                    .horizontal_alignment(HorizontalAlignment::Center),
            ));
        cols.push(col_view.into());
    }

    Grid::new()
        .columns([
            GridLength::STAR,
            GridLength::STAR,
            GridLength::STAR,
            GridLength::STAR,
            GridLength::STAR,
            GridLength::STAR,
            GridLength::STAR,
        ])
        .children(cols)
        .into()
}

fn build_line_chart(stats: &OverviewStats) -> View {
    if stats.points.is_empty() {
        return TextBlock::new()
            .text("Chưa có dữ liệu % hạn mức trong 7 ngày gần đây.")
            .font_size(11.0)
            .foreground(Color::rgb(130, 135, 145))
            .horizontal_alignment(HorizontalAlignment::Center)
            .margin(Thickness::new(0.0, 24.0, 0.0, 24.0))
            .into();
    }

    let canvas_w = 400.0_f64;
    let canvas_h = 110.0_f64;
    let pad_l = 28.0_f64;
    let pad_r = 8.0_f64;
    let pad_t = 8.0_f64;
    let pad_b = 14.0_f64;
    let plot_w = (canvas_w - pad_l - pad_r).max(10.0);
    let plot_h = (canvas_h - pad_t - pad_b).max(10.0);

    let span = (stats.window_end_secs - stats.window_start_secs).max(60) as f64;
    let mut shapes: Vec<View> = Vec::new();

    // Horizontal reference lines at 0, 50, 80, 100%
    for &lvl in &[0.0_f64, 50.0, 80.0, 100.0] {
        let y = pad_t + plot_h * (1.0 - lvl / 100.0);
        let stroke = if (lvl - 80.0).abs() < 0.1 {
            Color::argb(90, 234, 88, 12)
        } else {
            Color::argb(45, 130, 135, 145)
        };
        shapes.push(
            Line::new()
                .x1(pad_l)
                .y1(y)
                .x2(canvas_w - pad_r)
                .y2(y)
                .stroke(stroke)
                .stroke_thickness(1.0)
                .into(),
        );
        shapes.push(
            TextBlock::new()
                .text(&format!("{}", lvl as i32))
                .font_size(8.5)
                .foreground(Color::rgb(130, 135, 145))
                .canvas_left(2.0)
                .canvas_top((y - 6.0).max(0.0))
                .into(),
        );
    }

    // Group points by provider and draw polylines + dots
    let mut by_provider: HashMap<&str, Vec<(f64, f64)>> = HashMap::new();
    for pt in &stats.points {
        let frac_x = ((pt.ts_secs - stats.window_start_secs) as f64 / span).clamp(0.0, 1.0);
        let x = pad_l + frac_x * plot_w;
        let y = pad_t + plot_h * (1.0 - pt.percent.clamp(0.0, 100.0) / 100.0);
        by_provider
            .entry(pt.provider.as_str())
            .or_default()
            .push((x, y));
    }

    for (prov, pts) in by_provider {
        let col = provider_color_ov(prov);
        for win in pts.windows(2) {
            shapes.push(
                Line::new()
                    .x1(win[0].0)
                    .y1(win[0].1)
                    .x2(win[1].0)
                    .y2(win[1].1)
                    .stroke(col)
                    .stroke_thickness(1.8)
                    .into(),
            );
        }
        // Cap dots to avoid clutter when there are hundreds of points
        let step = (pts.len() / 40).max(1);
        for (i, &(x, y)) in pts.iter().enumerate() {
            if i % step != 0 && i + 1 != pts.len() {
                continue;
            }
            shapes.push(
                Border::new()
                    .width(5.0)
                    .height(5.0)
                    .corner_radius(2.5)
                    .background(col)
                    .canvas_left(x - 2.5)
                    .canvas_top(y - 2.5)
                    .into(),
            );
        }
    }

    Canvas::new()
        .width(canvas_w)
        .height(canvas_h)
        .horizontal_alignment(HorizontalAlignment::Center)
        .children(shapes)
        .into()
}

pub fn tab_item_button(
    icon: View,
    label: &str,
    selected: bool,
    on_click: impl IntoUnitCallback,
) -> View {
    let accent = Color::rgb(59, 130, 246);
    let fg = if selected {
        accent
    } else {
        Color::rgb(130, 135, 145)
    };
    let indicator_col = if selected {
        accent
    } else {
        Color::argb(0, 0, 0, 0)
    };
    let bg = if selected {
        Color::argb(26, 59, 130, 246)
    } else {
        Color::argb(0, 0, 0, 0)
    };

    Button::new()
        .horizontal_alignment(HorizontalAlignment::Stretch)
        .padding(Thickness::new(2.0, 5.0, 2.0, 4.0))
        .background(bg)
        .on_click(on_click)
        .content(
            StackPanel::new()
                .spacing(3.0)
                .horizontal_alignment(HorizontalAlignment::Center)
                .children((
                    Border::new()
                        .height(18.0)
                        .horizontal_alignment(HorizontalAlignment::Center)
                        .vertical_alignment(VerticalAlignment::Center)
                        .content(icon),
                    TextBlock::new()
                        .text(label)
                        .font_size(10.0)
                        .font_weight(if selected {
                            FontWeight::SEMI_BOLD
                        } else {
                            FontWeight::NORMAL
                        })
                        .foreground(fg)
                        .horizontal_alignment(HorizontalAlignment::Center),
                    Border::new()
                        .width(20.0)
                        .height(2.5)
                        .corner_radius(1.5)
                        .background(indicator_col)
                        .horizontal_alignment(HorizontalAlignment::Center),
                )),
        )
        .into()
}

pub fn build_recent_card(stats: &OverviewStats, on_see_all: impl IntoUnitCallback) -> View {
    let mut rows: Vec<View> = Vec::new();
    rows.push(
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .children((
                TextBlock::new()
                    .text("Gần đây")
                    .font_size(12.0)
                    .font_weight(FontWeight::SEMI_BOLD)
                    .vertical_alignment(VerticalAlignment::Center),
                Button::new()
                    .grid_column(1)
                    .content(TextBlock::new().text("Xem tất cả").font_size(10.5))
                    .padding(Thickness::new(8.0, 3.0, 8.0, 3.0))
                    .on_click(on_see_all),
            ))
            .into(),
    );

    if stats.recent.is_empty() {
        rows.push(
            TextBlock::new()
                .text("Chưa có sự kiện.")
                .font_size(11.0)
                .foreground(Color::rgb(130, 135, 145))
                .into(),
        );
    } else {
        for ev in &stats.recent {
            let title = clean_event_title(ev);
            let is_prompt = ev.scope == "Prompt" || ev.delta_percent == 0.0;
            let delta_str = if is_prompt {
                "Prompt".to_string()
            } else {
                format!("{:+.2}%", ev.delta_percent)
            };
            let delta_col = if ev.delta_percent > 0.0 {
                level_color(ev.new_percent)
            } else {
                Color::rgb(130, 135, 145)
            };

            rows.push(
                Border::new()
                    .border_thickness(Thickness::new(0.0, 1.0, 0.0, 0.0))
                    .border_brush(Color::argb(26, 128, 128, 140))
                    .padding(Thickness::new(0.0, 6.0, 0.0, 0.0))
                    .content(
                        Grid::new()
                            .columns([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                            .column_spacing(8.0)
                            .children((
                                provider_logo_view(&ev.provider, 16.0),
                                StackPanel::new()
                                    .grid_column(1)
                                    .spacing(1.0)
                                    .children((
                                        TextBlock::new()
                                            .text(&title)
                                            .font_size(11.0)
                                            .text_trimming(TextTrimming::CharacterEllipsis),
                                        TextBlock::new()
                                            .text(&format!("{} · {}", ev.provider, ev.time_display))
                                            .font_size(9.5)
                                            .foreground(Color::rgb(130, 135, 145))
                                            .text_trimming(TextTrimming::CharacterEllipsis),
                                    )),
                                TextBlock::new()
                                    .grid_column(2)
                                    .text(&delta_str)
                                    .font_size(10.5)
                                    .font_weight(FontWeight::SEMI_BOLD)
                                    .foreground(delta_col)
                                    .vertical_alignment(VerticalAlignment::Center),
                            )),
                    )
                    .into(),
            );
        }
    }

    card_shell(StackPanel::new().spacing(6.0).children(rows))
}
