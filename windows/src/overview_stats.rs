//! 7-day Overview statistics & embedded provider icon helpers for Usage Follow Windows.

use std::collections::HashMap;
use std::fs;
use std::sync::OnceLock;

use chrono::{DateTime, Datelike, Duration as ChronoDuration, Local, NaiveDate, TimeZone, Weekday};

use crate::db::{UsageDatabase, UsageEvent};
use crate::storage;

pub const ICON_CLAUDE: &[u8] = include_bytes!("../../macos/Resources/ProviderIcons/claude.png");
pub const ICON_ANTIGRAVITY: &[u8] =
    include_bytes!("../../macos/Resources/ProviderIcons/antigravity.png");
pub const ICON_GEMINI: &[u8] = include_bytes!("../../macos/Resources/ProviderIcons/gemini.png");
pub const ICON_AISTUDIO: &[u8] =
    include_bytes!("../../macos/Resources/ProviderIcons/aistudio.png");
pub const ICON_CHATGPT: &[u8] = include_bytes!("../../macos/Resources/ProviderIcons/chatgpt.png");
pub const ICON_PERPLEXITY: &[u8] =
    include_bytes!("../../macos/Resources/ProviderIcons/perplexity.png");
pub const ICON_GROK: &[u8] = include_bytes!("../../macos/Resources/ProviderIcons/grok.png");
pub const ICON_POE: &[u8] = include_bytes!("../../macos/Resources/ProviderIcons/poe.png");
pub const ICON_DEEPSEEK: &[u8] =
    include_bytes!("../../macos/Resources/ProviderIcons/deepseek.png");
pub const ICON_QWEN: &[u8] = include_bytes!("../../macos/Resources/ProviderIcons/qwen.png");

static MONO_ICON_URIS: OnceLock<HashMap<&'static str, String>> = OnceLock::new();

/// URI of a single-color logo. It is written once to `%LOCALAPPDATA%\UsageFollow\icons`, because
/// WinUI's `BitmapIcon` can only tint files, and these logos must be light in dark mode.
pub fn mono_icon_uri(provider: &str) -> Option<&'static str> {
    MONO_ICON_URIS
        .get_or_init(|| {
            let dir = storage::app_data_dir().join("icons");
            let _ = fs::create_dir_all(&dir);
            let mut uris = HashMap::new();
            for (name, file, bytes) in
                [("ChatGPT", "chatgpt.png", ICON_CHATGPT), ("Grok", "grok.png", ICON_GROK)]
            {
                let path = dir.join(file);
                let is_current = fs::metadata(&path).is_ok_and(|m| m.len() == bytes.len() as u64);
                if is_current || fs::write(&path, bytes).is_ok() {
                    let path = path.to_string_lossy().replace('\\', "/");
                    uris.insert(name, format!("file:///{path}"));
                }
            }
            uris
        })
        .get(provider)
        .map(String::as_str)
}

pub fn provider_icon_bytes(provider: &str) -> Option<&'static [u8]> {
    match provider {
        "Claude" => Some(ICON_CLAUDE),
        "Antigravity" => Some(ICON_ANTIGRAVITY),
        "Gemini" => Some(ICON_GEMINI),
        "AI Studio" => Some(ICON_AISTUDIO),
        "ChatGPT" => Some(ICON_CHATGPT),
        "Perplexity" => Some(ICON_PERPLEXITY),
        "Grok" => Some(ICON_GROK),
        "Poe" => Some(ICON_POE),
        "DeepSeek" => Some(ICON_DEEPSEEK),
        "Qwen" => Some(ICON_QWEN),
        _ => None,
    }
}

#[derive(Clone, Default)]
pub struct DayBucket {
    pub label: String,
    pub claude: usize,
    pub antigravity: usize,
    pub gemini: usize,
    pub chatgpt: usize,
}

impl DayBucket {
    pub fn total(&self) -> usize {
        self.claude + self.antigravity + self.gemini + self.chatgpt
    }
}

#[derive(Clone)]
pub struct PctPoint {
    pub ts_secs: i64,
    pub provider: String,
    pub percent: f64,
}

#[derive(Clone, Default)]
pub struct OverviewStats {
    pub days: Vec<DayBucket>,
    pub points: Vec<PctPoint>,
    pub totals: HashMap<String, usize>,
    pub recent: Vec<UsageEvent>,
    pub window_start_secs: i64,
    pub window_end_secs: i64,
}

fn weekday_vi(wd: Weekday) -> &'static str {
    match wd {
        Weekday::Mon => "T2",
        Weekday::Tue => "T3",
        Weekday::Wed => "T4",
        Weekday::Thu => "T5",
        Weekday::Fri => "T6",
        Weekday::Sat => "T7",
        Weekday::Sun => "CN",
    }
}

/// Parses mixed RFC3339 / ISO-8601 timestamps (`...Z`, `...+07:00`, up to 9 fractional digits).
pub fn parse_event_timestamp(s: &str) -> Option<DateTime<Local>> {
    if let Ok(dt) = DateTime::parse_from_rfc3339(s) {
        return Some(dt.with_timezone(&Local));
    }
    // Fallback: strip fractional seconds if an unusual precision/format appears
    if let Some(dot) = s.find('.') {
        let rest = &s[dot + 1..];
        let tz_offset = rest.find(|c: char| c == 'Z' || c == '+' || c == '-');
        if let Some(idx) = tz_offset {
            let stripped = format!("{}{}", &s[..dot], &rest[idx..]);
            if let Ok(dt) = DateTime::parse_from_rfc3339(&stripped) {
                return Some(dt.with_timezone(&Local));
            }
        }
    }
    None
}

pub fn compute_overview_stats(db: &UsageDatabase) -> OverviewStats {
    let events = db.query_events_filtered(None, None, None, 4000);
    let now = Local::now();
    let today: NaiveDate = now.date_naive();
    let start_date = today - ChronoDuration::days(6);
    let cutoff = Local
        .from_local_datetime(&start_date.and_hms_opt(0, 0, 0).unwrap())
        .earliest()
        .unwrap_or(now - ChronoDuration::days(7));

    let mut day_index: HashMap<NaiveDate, usize> = HashMap::new();
    let mut days: Vec<DayBucket> = Vec::with_capacity(7);
    for i in 0..7 {
        let d = start_date + ChronoDuration::days(i);
        day_index.insert(d, i as usize);
        days.push(DayBucket {
            label: weekday_vi(d.weekday()).to_string(),
            ..Default::default()
        });
    }

    let mut totals: HashMap<String, usize> = HashMap::new();
    let mut points: Vec<PctPoint> = Vec::new();

    for ev in &events {
        let Some(dt) = parse_event_timestamp(&ev.timestamp) else {
            continue;
        };
        if dt < cutoff {
            continue;
        }

        // Count turns: skip UsageSync; for ChatGPT count only Prompt rows.
        let is_sync = ev.scope == "UsageSync";
        let is_chatgpt_delta = ev.provider == "ChatGPT" && ev.scope != "Prompt";
        if !is_sync && !is_chatgpt_delta {
            if let Some(&idx) = day_index.get(&dt.date_naive()) {
                match ev.provider.as_str() {
                    "Claude" => days[idx].claude += 1,
                    "Antigravity" => days[idx].antigravity += 1,
                    "Gemini" => days[idx].gemini += 1,
                    "ChatGPT" => days[idx].chatgpt += 1,
                    _ => {}
                }
            }
            *totals.entry(ev.provider.clone()).or_insert(0) += 1;
        }

        // Quota % over time: real quota rows only.
        let is_turn_row = ev.scope == "Prompt"
            || ev.scope == "UsageSync"
            || ev.scope == "Stop"
            || ev.scope.starts_with("Turn");
        if !is_turn_row && ev.new_percent > 0.0 {
            let short = ev.provider != "Claude" || ev.scope.contains("5h");
            if short {
                points.push(PctPoint {
                    ts_secs: dt.timestamp(),
                    provider: ev.provider.clone(),
                    percent: ev.new_percent.clamp(0.0, 100.0),
                });
            }
        }
    }

    points.sort_by_key(|p| p.ts_secs);
    let recent: Vec<UsageEvent> = events
        .into_iter()
        .filter(|e| e.scope != "UsageSync")
        .take(3)
        .collect();

    OverviewStats {
        days,
        points,
        totals,
        recent,
        window_start_secs: cutoff.timestamp(),
        window_end_secs: now.timestamp().max(cutoff.timestamp() + 3600),
    }
}

pub fn clean_event_title(ev: &UsageEvent) -> String {
    if let Some(raw) = ev.prompt_content.as_deref() {
        let mut cleaned = raw.to_string();
        while let Some(start) = cleaned.find("[Image: source:") {
            if let Some(end_rel) = cleaned[start..].find(']') {
                cleaned.replace_range(start..=start + end_rel, "[ảnh]");
            } else {
                cleaned.replace_range(start.., "[ảnh]");
                break;
            }
        }
        let trimmed = cleaned.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    if let Some(t) = ev.conversation_title.as_deref() {
        let trimmed = t.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    ev.model.clone()
}
