//! Sample data for screenshots of the UI (`--features preview`). Never part of a release build.

use windows_reactor::WindowTheme;

use crate::aistudio_service::AiStudioState;
use crate::antigravity_service::{AntigravityModelQuota, AntigravityPlanInfo, AntigravityState};
use crate::chatgpt_service::ChatGptState;
use crate::db::AccountRecord;
use crate::gemini_service::{GeminiAccountState, GeminiState};
use crate::home_ui::{QuotaGroup, QuotaWindow, ToolQuota};
use crate::tile_grid::TileId;
use crate::usage_service::ClaudeAccountState;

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

/// `UF_ACCOUNTS=1`: sample accounts for the detail pages, with long names to check trimming.
pub fn fill_accounts(
    claude: &mut Vec<ClaudeAccountState>,
    agy: &mut Option<AntigravityState>,
    agy_saved: &mut Vec<AccountRecord>,
    gemini: &mut GeminiState,
    chatgpt: &mut ChatGptState,
    aistudio: &mut AiStudioState,
) {
    if std::env::var("UF_ACCOUNTS").is_err() {
        return;
    }
    let email = "mot.dia.chi.email.rat.dai.de.thu@example.com".to_string();
    let now = Some(chrono::Local::now());
    *claude = vec![
        ClaudeAccountState::sample("Cá nhân", &email, true),
        ClaudeAccountState::sample("Công việc", "cong.viec@example.com", false),
    ];
    if let Some(a) = agy {
        a.connected = true;
        a.loading = false;
        a.error = None;
        a.last_updated = now;
        a.connection_mode = Some("Language Server".to_string());
        a.turn_count_5h = 12;
        a.turn_count_7d = 148;
        a.active_account_id = Some("agy_cloud:1".to_string());
        a.plan = Some(AntigravityPlanInfo {
            email: Some(email.clone()),
            plan_name: Some("Google AI Pro".to_string()),
            available_credits: Some(320),
            monthly_credits: Some(1000),
        });
        a.models = [("Gemini 3 Pro", "High", 27.0), ("Claude Sonnet", "Medium", 88.0)]
            .into_iter()
            .map(|(label, effort, used)| AntigravityModelQuota {
                label: label.to_string(),
                effort: effort.to_string(),
                used_percent: used,
                remaining_percent: 100.0 - used,
                resets_at: None,
                reset_text: "Reset sau 3 giờ 12 phút".to_string(),
                reset_text_short: String::new(),
            })
            .collect();
    }
    *agy_saved = vec![AccountRecord {
        id: "agy_cloud:1".to_string(),
        provider: "Antigravity".to_string(),
        label: "Google công việc".to_string(),
        email: Some(email.clone()),
        org_id: None,
        enabled: true,
        created_at: String::new(),
    }];
    gemini.accounts = vec![GeminiAccountState {
        id: "g1".to_string(),
        label: "Gemini cá nhân".to_string(),
        email: Some(email.clone()),
        enabled: true,
        has_api_key: false,
        verified: false,
        loading: false,
        error: None,
        last_updated: now,
        models: Vec::new(),
        prompt_count_5h: 4,
        prompt_count_24h: 9,
        prompt_count_7d: 61,
        five_hour_percent: Some(8.0),
        five_hour_reset_text: String::new(),
        seven_day_percent: Some(31.0),
        seven_day_reset_text: String::new(),
        last_model: Some("3 Pro".to_string()),
        last_effort: Some("High".to_string()),
        plan: Some("Plus".to_string()),
        limit_warning: None,
    }];
    chatgpt.signed_in = true;
    chatgpt.loading = false;
    chatgpt.error = None;
    chatgpt.email = Some(email.clone());
    chatgpt.plan = Some("Plus".to_string());
    chatgpt.last_updated = now;
    aistudio.signed_in = true;
    aistudio.email = Some(email);
    aistudio.daily_limit = 1500;
    aistudio.requests_today = 180;
    aistudio.requests_last_minute = 3;
    aistudio.web_prompts_24h = 7;
}
