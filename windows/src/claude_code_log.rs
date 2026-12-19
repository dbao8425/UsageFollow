//! Local Claude Code usage reader (~/.claude/projects/**/*.jsonl).
//! 100% offline: reads token usage, model, effort, and session metadata locally without
//! calling any external API or transmitting prompt text. Deduplicates multi-block assistant
//! rows by `message.id` so token counts are never double-counted.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use chrono::{DateTime, Local, Utc};

use crate::antigravity_service::extract_effort;
use crate::usage_service::{format_claude_model, normalize_claude_effort};

#[derive(Debug, Clone, Default)]
pub struct TokenWindowStats {
    pub turns: usize,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub thinking_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_creation_tokens: u64,
}

impl TokenWindowStats {
    pub fn total_tokens(&self) -> u64 {
        self.input_tokens
            + self.output_tokens
            + self.cache_read_tokens
            + self.cache_creation_tokens
    }

    pub fn billable_io_tokens(&self) -> u64 {
        self.input_tokens + self.output_tokens
    }
}

#[derive(Debug, Clone)]
pub struct ModelTokenSummary {
    pub model: String,
    pub effort: String,
    pub turns: usize,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub thinking_tokens: u64,
    pub cache_read_tokens: u64,
    pub total_tokens: u64,
}

#[derive(Debug, Clone)]
pub struct ClaudeCodeSessionInfo {
    pub session_id: String,
    pub title: String,
    pub cwd: Option<String>,
    pub git_branch: Option<String>,
    pub last_model: String,
    pub last_effort: String,
    pub turns: usize,
    pub total_tokens: u64,
    pub last_active_display: String,
}

#[derive(Debug, Clone, Default)]
pub struct ClaudeCodeLogSummary {
    pub has_logs: bool,
    pub file_count: usize,
    pub window_5h: TokenWindowStats,
    pub window_7d: TokenWindowStats,
    pub model_breakdown_7d: Vec<ModelTokenSummary>,
    pub recent_sessions: Vec<ClaudeCodeSessionInfo>,
}

struct DedupedTurn {
    timestamp: DateTime<Utc>,
    session_id: String,
    cwd: Option<String>,
    git_branch: Option<String>,
    model: String,
    effort: String,
    input_tokens: u64,
    output_tokens: u64,
    thinking_tokens: u64,
    cache_read_tokens: u64,
    cache_creation_tokens: u64,
}

pub fn format_tokens(n: u64) -> String {
    if n >= 1_000_000 {
        format!("{:.2}M", n as f64 / 1_000_000.0)
    } else if n >= 1_000 {
        format!("{:.1}K", n as f64 / 1_000.0)
    } else {
        n.to_string()
    }
}

fn capitalize_word(s: &str) -> String {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut chars = trimmed.chars();
    match chars.next() {
        None => String::new(),
        Some(first) => first.to_uppercase().collect::<String>() + &chars.as_str().to_lowercase(),
    }
}

fn claude_settings_effort() -> Option<String> {
    let home = std::env::var("USERPROFILE").ok()?;
    let path = PathBuf::from(home).join(".claude").join("settings.json");
    let raw = fs::read_to_string(path).ok()?;
    let val = serde_json::from_str::<serde_json::Value>(&raw).ok()?;
    let raw_effort = val
        .get("effortLevel")
        .or_else(|| val.get("effort"))
        .and_then(|v| v.as_str())
        .or_else(|| {
            val.get("modelSettings").and_then(|ms| {
                ms.get("effortLevel")
                    .or_else(|| ms.get("effort"))
                    .and_then(|v| v.as_str())
            })
        })?;
    normalize_claude_effort(raw_effort).or_else(|| {
        let c = capitalize_word(raw_effort);
        (!c.is_empty()).then_some(c)
    })
}

fn claude_projects_dir() -> Option<PathBuf> {
    let home = std::env::var("USERPROFILE").ok()?;
    let dir = PathBuf::from(home).join(".claude").join("projects");
    if dir.is_dir() {
        Some(dir)
    } else {
        None
    }
}

fn collect_recent_jsonl_files(dir: &Path, cutoff: SystemTime, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_recent_jsonl_files(&path, cutoff, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            let recent = entry
                .metadata()
                .and_then(|m| m.modified())
                .map(|mt| mt >= cutoff)
                .unwrap_or(true);
            if recent {
                out.push(path);
            }
        }
    }
}

fn short_folder_name(cwd: &str) -> String {
    Path::new(cwd)
        .file_name()
        .and_then(|n| n.to_str())
        .map(str::to_string)
        .unwrap_or_else(|| cwd.to_string())
}

pub fn read_local_summary() -> ClaudeCodeLogSummary {
    let Some(root) = claude_projects_dir() else {
        return ClaudeCodeLogSummary::default();
    };

    let cutoff_sys = SystemTime::now()
        .checked_sub(Duration::from_secs(8 * 24 * 3600))
        .unwrap_or(SystemTime::UNIX_EPOCH);

    let mut files = Vec::new();
    collect_recent_jsonl_files(&root, cutoff_sys, &mut files);
    if files.is_empty() {
        return ClaudeCodeLogSummary::default();
    }

    let now = Utc::now();
    let cutoff_7d = now - chrono::Duration::days(7);
    let cutoff_5h = now - chrono::Duration::hours(5);

    let settings_default_effort = claude_settings_effort();
    let mut titles_by_session: HashMap<String, String> = HashMap::new();
    let mut session_effort: HashMap<String, String> = HashMap::new();
    let mut turns_by_msg_id: HashMap<String, DedupedTurn> = HashMap::new();

    for path in &files {
        let Ok(file) = File::open(path) else {
            continue;
        };
        let reader = BufReader::new(file);
        let fallback_session = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("session")
            .to_string();

        for line in reader.lines().map_while(Result::ok) {
            let trimmed = line.trim();
            if trimmed.is_empty() || !trimmed.starts_with('{') {
                continue;
            }
            let Ok(obj) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };

            let rec_type = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
            let session_id = obj
                .get("sessionId")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| fallback_session.clone());

            if let Some(ev_effort) = obj
                .get("effort")
                .or_else(|| obj.get("perTurnEffort"))
                .and_then(|v| v.as_str())
                .or_else(|| {
                    obj.get("thinkingMetadata")
                        .and_then(|t| t.get("level"))
                        .and_then(|v| v.as_str())
                })
                .and_then(|s| {
                    normalize_claude_effort(s).or_else(|| {
                        let c = capitalize_word(s);
                        (!c.is_empty()).then_some(c)
                    })
                })
            {
                session_effort.insert(session_id.clone(), ev_effort);
            }

            if rec_type == "custom-title" {
                if let Some(title) = obj
                    .get("customTitle")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    titles_by_session.insert(session_id, title.to_string());
                }
                continue;
            }

            if rec_type != "assistant" {
                continue;
            }

            let Some(msg) = obj.get("message") else {
                continue;
            };
            let Some(usage) = msg.get("usage") else {
                continue;
            };
            let Some(ts_str) = obj.get("timestamp").and_then(|v| v.as_str()) else {
                continue;
            };
            let Ok(ts) = DateTime::parse_from_rfc3339(ts_str).map(|d| d.with_timezone(&Utc)) else {
                continue;
            };
            if ts < cutoff_7d {
                continue;
            }

            let input_tokens = usage.get("input_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
            let output_tokens = usage.get("output_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
            let cache_read_tokens = usage
                .get("cache_read_input_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let cache_creation_tokens = usage
                .get("cache_creation_input_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let thinking_tokens = usage
                .get("output_tokens_details")
                .and_then(|d| d.get("thinking_tokens"))
                .and_then(|v| v.as_u64())
                .or_else(|| usage.get("thinking_tokens").and_then(|v| v.as_u64()))
                .unwrap_or(0);

            if input_tokens == 0
                && output_tokens == 0
                && cache_read_tokens == 0
                && cache_creation_tokens == 0
            {
                continue;
            }

            let raw_model = msg
                .get("model")
                .and_then(|v| v.as_str())
                .unwrap_or("Claude Code");
            let model = format_claude_model(raw_model);

            let raw_effort = obj
                .get("effort")
                .and_then(|v| v.as_str())
                .or_else(|| obj.get("perTurnEffort").and_then(|v| v.as_str()))
                .or_else(|| {
                    obj.get("thinkingMetadata")
                        .and_then(|t| t.get("level"))
                        .and_then(|v| v.as_str())
                })
                .or_else(|| {
                    msg.get("output_config")
                        .and_then(|c| c.get("effort"))
                        .and_then(|v| v.as_str())
                })
                .or_else(|| msg.get("effort").and_then(|v| v.as_str()));

            let has_thinking_block = msg
                .get("content")
                .and_then(|c| c.as_array())
                .map(|blocks| {
                    blocks
                        .iter()
                        .any(|b| b.get("type").and_then(|v| v.as_str()) == Some("thinking"))
                })
                .unwrap_or(false)
                || thinking_tokens > 0
                || obj
                    .get("thinkingDurationMs")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0)
                    > 0;

            let effort = raw_effort
                .and_then(|s| {
                    normalize_claude_effort(s).or_else(|| {
                        let c = capitalize_word(s);
                        (!c.is_empty()).then_some(c)
                    })
                })
                .or_else(|| session_effort.get(&session_id).cloned())
                .or_else(|| {
                    let from_model = extract_effort(raw_model);
                    if from_model != "Auto" {
                        Some(from_model)
                    } else {
                        None
                    }
                })
                .or_else(|| settings_default_effort.clone())
                .unwrap_or_else(|| {
                    if has_thinking_block {
                        "Extended Thinking".to_string()
                    } else {
                        "Standard".to_string()
                    }
                });

            let cwd = obj
                .get("cwd")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let git_branch = obj
                .get("gitBranch")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            let dedup_key = msg
                .get("id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .or_else(|| {
                    obj.get("uuid")
                        .and_then(|v| v.as_str())
                        .map(str::to_string)
                })
                .unwrap_or_else(|| format!("{session_id}:{ts_str}:{output_tokens}"));

            let new_turn = DedupedTurn {
                timestamp: ts,
                session_id,
                cwd,
                git_branch,
                model,
                effort,
                input_tokens,
                output_tokens,
                thinking_tokens,
                cache_read_tokens,
                cache_creation_tokens,
            };

            match turns_by_msg_id.get_mut(&dedup_key) {
                Some(existing) => {
                    // Keep the final/highest output_tokens snapshot for the same message.id
                    if new_turn.output_tokens > existing.output_tokens
                        || (new_turn.output_tokens == existing.output_tokens
                            && new_turn.timestamp >= existing.timestamp)
                    {
                        *existing = new_turn;
                    }
                }
                None => {
                    turns_by_msg_id.insert(dedup_key, new_turn);
                }
            }
        }
    }

    let mut window_5h = TokenWindowStats::default();
    let mut window_7d = TokenWindowStats::default();
    let mut by_model: HashMap<(String, String), ModelTokenSummary> = HashMap::new();

    struct SessionAgg {
        cwd: Option<String>,
        git_branch: Option<String>,
        last_model: String,
        last_effort: String,
        last_ts: DateTime<Utc>,
        turns: usize,
        total_tokens: u64,
    }
    let mut by_session: HashMap<String, SessionAgg> = HashMap::new();

    for t in turns_by_msg_id.values() {
        window_7d.turns += 1;
        window_7d.input_tokens += t.input_tokens;
        window_7d.output_tokens += t.output_tokens;
        window_7d.thinking_tokens += t.thinking_tokens;
        window_7d.cache_read_tokens += t.cache_read_tokens;
        window_7d.cache_creation_tokens += t.cache_creation_tokens;

        if t.timestamp >= cutoff_5h {
            window_5h.turns += 1;
            window_5h.input_tokens += t.input_tokens;
            window_5h.output_tokens += t.output_tokens;
            window_5h.thinking_tokens += t.thinking_tokens;
            window_5h.cache_read_tokens += t.cache_read_tokens;
            window_5h.cache_creation_tokens += t.cache_creation_tokens;
        }

        let turn_total =
            t.input_tokens + t.output_tokens + t.cache_read_tokens + t.cache_creation_tokens;

        let m_entry = by_model
            .entry((t.model.clone(), t.effort.clone()))
            .or_insert_with(|| ModelTokenSummary {
                model: t.model.clone(),
                effort: t.effort.clone(),
                turns: 0,
                input_tokens: 0,
                output_tokens: 0,
                thinking_tokens: 0,
                cache_read_tokens: 0,
                total_tokens: 0,
            });
        m_entry.turns += 1;
        m_entry.input_tokens += t.input_tokens;
        m_entry.output_tokens += t.output_tokens;
        m_entry.thinking_tokens += t.thinking_tokens;
        m_entry.cache_read_tokens += t.cache_read_tokens;
        m_entry.total_tokens += turn_total;

        let s_entry = by_session
            .entry(t.session_id.clone())
            .or_insert_with(|| SessionAgg {
                cwd: t.cwd.clone(),
                git_branch: t.git_branch.clone(),
                last_model: t.model.clone(),
                last_effort: t.effort.clone(),
                last_ts: t.timestamp,
                turns: 0,
                total_tokens: 0,
            });
        s_entry.turns += 1;
        s_entry.total_tokens += turn_total;
        if t.timestamp >= s_entry.last_ts {
            s_entry.last_ts = t.timestamp;
            s_entry.last_model = t.model.clone();
            s_entry.last_effort = t.effort.clone();
            if t.cwd.is_some() {
                s_entry.cwd = t.cwd.clone();
            }
            if t.git_branch.is_some() {
                s_entry.git_branch = t.git_branch.clone();
            }
        }
    }

    let mut model_breakdown_7d: Vec<ModelTokenSummary> = by_model.into_values().collect();
    model_breakdown_7d.sort_by(|a, b| b.total_tokens.cmp(&a.total_tokens));
    model_breakdown_7d.truncate(6);

    let mut sessions_vec: Vec<(DateTime<Utc>, ClaudeCodeSessionInfo)> = by_session
        .into_iter()
        .map(|(sid, agg)| {
            let title = titles_by_session
                .get(&sid)
                .cloned()
                .or_else(|| agg.cwd.as_deref().map(short_folder_name))
                .unwrap_or_else(|| format!("Phiên {}", &sid[..sid.len().min(8)]));
            let local_ts = agg.last_ts.with_timezone(&Local);
            (
                agg.last_ts,
                ClaudeCodeSessionInfo {
                    session_id: sid,
                    title,
                    cwd: agg.cwd,
                    git_branch: agg.git_branch,
                    last_model: agg.last_model,
                    last_effort: agg.last_effort,
                    turns: agg.turns,
                    total_tokens: agg.total_tokens,
                    last_active_display: local_ts.format("%d/%m %H:%M").to_string(),
                },
            )
        })
        .collect();
    sessions_vec.sort_by(|a, b| b.0.cmp(&a.0));
    let recent_sessions = sessions_vec.into_iter().take(5).map(|(_, s)| s).collect();

    ClaudeCodeLogSummary {
        has_logs: window_7d.turns > 0,
        file_count: files.len(),
        window_5h,
        window_7d,
        model_breakdown_7d,
        recent_sessions,
    }
}
