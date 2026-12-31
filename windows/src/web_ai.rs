//! What Perplexity, Grok, Poe, DeepSeek and Qwen themselves report about their limits, sent by the browser
//! extension. Kept in memory: the extension repeats it every few minutes while a page is open.

use std::collections::HashMap;
use std::sync::Mutex;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct WebAiStatus {
    /// Real percentage. None for sites that publish no limit.
    pub percent: Option<f64>,
    /// Length of the limit behind `percent`, when the site says it.
    pub window_seconds: Option<i64>,
    /// "Còn 240/300 điểm"
    pub note: Option<String>,
    pub limit_hit: bool,
}

static STATUSES: Mutex<Option<HashMap<String, WebAiStatus>>> = Mutex::new(None);

pub fn status(provider: &str) -> WebAiStatus {
    STATUSES
        .lock()
        .ok()
        .and_then(|map| map.as_ref()?.get(provider).cloned())
        .unwrap_or_default()
}

/// Takes in one message of the extension.
pub fn update(
    provider: &str,
    percent: Option<f64>,
    window_seconds: Option<i64>,
    note: Option<&str>,
    limit_hit: bool,
    has_prompt: bool,
) {
    if let Ok(mut map) = STATUSES.lock() {
        let status = map.get_or_insert_with(HashMap::new).entry(provider.to_string()).or_default();
        apply(status, percent, window_seconds, note, limit_hit, has_prompt);
    }
}

fn apply(
    status: &mut WebAiStatus,
    percent: Option<f64>,
    window_seconds: Option<i64>,
    note: Option<&str>,
    limit_hit: bool,
    has_prompt: bool,
) {
    let note = note.map(str::trim).filter(|n| !n.is_empty()).map(str::to_string);
    if limit_hit {
        status.limit_hit = true;
        status.percent = Some(100.0);
    } else if let Some(p) = percent {
        status.limit_hit = false;
        status.percent = Some(p.clamp(0.0, 100.0));
        status.window_seconds = window_seconds;
    } else if status.limit_hit && has_prompt {
        // A prompt went through again, so the limit is over.
        *status = WebAiStatus::default();
    }
    if note.is_some() {
        status.note = note;
    }
}

impl WebAiStatus {
    /// "5h", "1d"
    pub fn window_tag(&self) -> String {
        match self.window_seconds {
            Some(s) if s > 0 && s % 86_400 == 0 => format!("{}d", s / 86_400),
            Some(s) if s > 0 => format!("{}h", (s / 3600).max(1)),
            _ => "5h".to_string(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limit_ends_with_the_next_prompt_or_real_number() {
        let mut s = WebAiStatus::default();
        apply(&mut s, None, None, Some("Hết lượt"), true, false);
        assert_eq!(s.percent, Some(100.0));
        apply(&mut s, None, None, None, false, true);
        assert_eq!(s, WebAiStatus::default());
        apply(&mut s, Some(42.9), Some(86_400), Some("Còn 4/7"), false, true);
        assert_eq!((s.percent, s.window_tag().as_str()), (Some(42.9), "1d"));
        apply(&mut s, None, None, None, false, true);
        assert_eq!(s.percent, Some(42.9));
    }
}
