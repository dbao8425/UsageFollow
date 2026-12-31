//! Sample data for screenshots of the UI (`--features preview`). Never part of a release build.

use windows_reactor::WindowTheme;

use crate::home_ui::{QuotaGroup, QuotaWindow, ToolQuota};
use crate::tile_grid::TileId;

/// `UF_PREVIEW`: home, edit, settings, history or a provider name.
pub fn page() -> String {
    std::env::var("UF_PREVIEW").unwrap_or_else(|_| "home".to_string())
}

pub fn theme() -> WindowTheme {
    match std::env::var("UF_THEME").as_deref() {
        Ok("dark") => WindowTheme::Dark,
        _ => WindowTheme::Light,
    }
}

pub fn quota(id: TileId) -> Option<ToolQuota> {
    let group = |title: &str, short: f64, long: f64| QuotaGroup {
        title: title.to_string(),
        windows: vec![
            QuotaWindow {
                short: "5h".to_string(),
                percent: short,
                reset: "Đặt lại sau 3 giờ 12 phút".to_string(),
                is_long: false,
            },
            QuotaWindow {
                short: "1w".to_string(),
                percent: long,
                reset: "Đặt lại thứ Hai, 09:00".to_string(),
                is_long: true,
            },
        ],
    };
    let groups = match id {
        TileId::Claude => vec![group("", 16.0, 7.0)],
        TileId::Antigravity => vec![group("Gemini", 27.0, 16.0), group("Claude & GPT", 40.0, 88.0)],
        TileId::Gemini => vec![group("", 8.0, 31.0)],
        TileId::ChatGpt => vec![group("", 31.0, 47.0)],
        TileId::AiStudio => {
            let mut g = group("", 12.0, 0.0);
            g.windows.truncate(1);
            g.windows[0].short = "RPD".to_string();
            vec![g]
        }
        _ => return None,
    };
    Some(ToolQuota { groups, note: String::new() })
}
