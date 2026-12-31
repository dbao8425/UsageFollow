//! SQLite Database for Usage Follow v2.8.3.
//! Stores multi-account metadata, cross-device sync state, and detailed usage events
//! (provider, account, model+version, effort, conversation_id/title, prompt_content,
//! surface, 2-decimal percentages, event_uid, device_id, device_name, synced_at).
//! Sensitive credentials (sessionKey, API keys, CSRF tokens, OAuth tokens) remain
//! encrypted in DPAPI storage and are NEVER synced.

use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::{Local, Utc};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::storage;

static DB_WRITE_SEQ: AtomicU64 = AtomicU64::new(0);
static UUID_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Monotonically incremented whenever a new local usage event is recorded.
/// Used by SyncService for event-driven (~2s debounced) push.
pub fn write_seq() -> u64 {
    DB_WRITE_SEQ.load(Ordering::Relaxed)
}

pub fn generate_uuid_v4() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seq = UUID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let tid = format!("{:?}", std::thread::current().id());
    let mut hasher = Sha256::new();
    hasher.update(nanos.to_le_bytes());
    hasher.update(seq.to_le_bytes());
    hasher.update(pid.to_le_bytes());
    hasher.update(tid.as_bytes());
    let stack_addr = &seq as *const u64 as usize;
    hasher.update(stack_addr.to_le_bytes());
    let digest = hasher.finalize();

    let mut b = [0u8; 16];
    b.copy_from_slice(&digest[..16]);
    b[6] = (b[6] & 0x0f) | 0x40; // version 4
    b[8] = (b[8] & 0x3f) | 0x80; // RFC 4122 variant

    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3],
        b[4], b[5],
        b[6], b[7],
        b[8], b[9],
        b[10], b[11], b[12], b[13], b[14], b[15]
    )
}

fn sha256_hex(input: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input.as_bytes());
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

fn default_device_name() -> String {
    let host = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "Windows PC".to_string());
    let trimmed = host.trim();
    if trimmed.is_empty() {
        "Windows PC (Windows)".to_string()
    } else if trimmed.to_ascii_lowercase().contains("windows") {
        trimmed.to_string()
    } else {
        format!("{trimmed} (Windows)")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AccountRecord {
    pub id: String,
    pub provider: String, // "Claude" | "Antigravity" | "Gemini"
    pub label: String,
    pub email: Option<String>,
    pub org_id: Option<String>,
    pub enabled: bool,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsageEvent {
    pub id: i64,
    pub event_uid: String,
    pub timestamp: String,
    pub time_display: String,
    pub provider: String,
    pub account_id: String,
    pub account_label: String,
    pub model: String,
    pub effort: String,
    pub scope: String,
    pub conversation_id: Option<String>,
    pub conversation_title: Option<String>,
    pub prompt_content: Option<String>,
    pub surface: String,
    pub old_percent: f64,
    pub new_percent: f64,
    pub delta_percent: f64,
    pub remaining_percent: f64,
    pub resets_at: Option<String>,
    pub device_id: String,
    pub device_name: String,
    pub synced_at: Option<String>,
    pub project: Option<String>,
}

/// Wire format for JSONL cross-device sync (shared 1-to-1 with macOS).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncEventRecord {
    pub event_uid: String,
    pub timestamp: String,
    pub time_display: String,
    pub provider: String,
    pub account_id: String,
    pub account_label: String,
    pub model: String,
    pub effort: String,
    pub scope: String,
    pub conversation_id: Option<String>,
    pub conversation_title: Option<String>,
    pub prompt_content: Option<String>,
    pub surface: String,
    pub old_percent: f64,
    pub new_percent: f64,
    pub delta_percent: f64,
    pub remaining_percent: f64,
    pub resets_at: Option<String>,
    pub device_id: String,
    pub device_name: String,
    /// Added in v2.8.3. Older versions ignore it.
    #[serde(default)]
    pub project: Option<String>,
}

impl UsageEvent {
    pub fn to_sync_record(&self, include_prompts: bool) -> SyncEventRecord {
        SyncEventRecord {
            event_uid: self.event_uid.clone(),
            timestamp: self.timestamp.clone(),
            time_display: self.time_display.clone(),
            provider: self.provider.clone(),
            account_id: self.account_id.clone(),
            account_label: self.account_label.clone(),
            model: self.model.clone(),
            effort: self.effort.clone(),
            scope: self.scope.clone(),
            conversation_id: self.conversation_id.clone(),
            conversation_title: self.conversation_title.clone(),
            prompt_content: if include_prompts {
                self.prompt_content.clone()
            } else {
                None
            },
            surface: self.surface.clone(),
            old_percent: self.old_percent,
            new_percent: self.new_percent,
            delta_percent: self.delta_percent,
            remaining_percent: self.remaining_percent,
            resets_at: self.resets_at.clone(),
            device_id: self.device_id.clone(),
            device_name: self.device_name.clone(),
            project: self.project.clone(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct NewUsageEvent {
    pub provider: String,
    pub account_id: String,
    pub account_label: String,
    pub model: String,
    pub effort: String,
    pub scope: String,
    pub conversation_id: Option<String>,
    pub conversation_title: Option<String>,
    pub prompt_content: Option<String>,
    pub surface: String,
    pub old_percent: f64,
    pub new_percent: f64,
    pub resets_at: Option<String>,
}

pub struct UsageDatabase {
    data_dir: PathBuf,
    conn: Connection,
}

pub fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

fn truncate_str(s: &str, max_chars: usize) -> String {
    let cleaned = s.replace('\r', " ").replace('\n', " ");
    let trimmed = cleaned.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars).collect();
        out.push('…');
        out
    }
}

/// Event times are stored in UTC, exactly like the macOS app writes them, because they are sorted and
/// compared as text.
fn utc_text(time: chrono::DateTime<Utc>) -> String {
    time.format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

/// Up to v2.8.2 Windows stored local times with an offset, which sorted hours away from macOS events.
fn normalize_event_times(conn: &Connection) {
    let _ = conn.execute(
        "UPDATE usage_events SET timestamp = strftime('%Y-%m-%dT%H:%M:%SZ', timestamp)
         WHERE (timestamp LIKE '%+__:__' OR timestamp LIKE '%-__:__')
           AND strftime('%Y-%m-%dT%H:%M:%SZ', timestamp) IS NOT NULL",
        [],
    );
}

impl UsageDatabase {
    pub fn open() -> Self {
        let data_dir = storage::app_data_dir();
        let _ = fs::create_dir_all(&data_dir);
        let db_path = data_dir.join("usage_follow.db");
        let conn = Connection::open(&db_path).expect("Failed to open usage_follow.db");

        let _ = conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;

            CREATE TABLE IF NOT EXISTS accounts (
                id TEXT PRIMARY KEY,
                provider TEXT NOT NULL,
                label TEXT NOT NULL,
                email TEXT,
                org_id TEXT,
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL,
                updated_at TEXT
            );

            CREATE TABLE IF NOT EXISTS usage_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                event_uid TEXT UNIQUE,
                timestamp TEXT NOT NULL,
                time_display TEXT NOT NULL,
                provider TEXT NOT NULL,
                account_id TEXT NOT NULL,
                account_label TEXT NOT NULL,
                model TEXT NOT NULL,
                effort TEXT NOT NULL DEFAULT 'Standard',
                scope TEXT NOT NULL,
                conversation_id TEXT,
                conversation_title TEXT,
                prompt_content TEXT,
                surface TEXT NOT NULL DEFAULT 'Unknown',
                old_percent REAL NOT NULL,
                new_percent REAL NOT NULL,
                delta_percent REAL NOT NULL,
                remaining_percent REAL NOT NULL,
                resets_at TEXT,
                device_id TEXT NOT NULL DEFAULT '',
                device_name TEXT NOT NULL DEFAULT '',
                synced_at TEXT
            );

            CREATE TABLE IF NOT EXISTS sync_state (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_events_provider_id ON usage_events(provider, id DESC);
            CREATE INDEX IF NOT EXISTS idx_events_account_id ON usage_events(account_id, id DESC);
            CREATE INDEX IF NOT EXISTS idx_events_model ON usage_events(model);
            CREATE INDEX IF NOT EXISTS idx_events_timestamp_id ON usage_events(timestamp DESC, id DESC);
            ",
        );

        let db = Self { data_dir, conn };
        db.run_migrations();
        db.ensure_device_identity();
        db.backfill_sync_columns();
        normalize_event_times(&db.conn);
        db.migrate_legacy_claude_key();
        db
    }

    fn table_columns(&self, table: &str) -> HashSet<String> {
        let mut cols = HashSet::new();
        let sql = format!("PRAGMA table_info({table})");
        if let Ok(mut stmt) = self.conn.prepare(&sql) {
            if let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(1)) {
                for name in rows.flatten() {
                    cols.insert(name);
                }
            }
        }
        cols
    }

    /// Safe schema migration for existing v2.5/v2.6 databases.
    fn run_migrations(&self) {
        let event_cols = self.table_columns("usage_events");
        if !event_cols.contains("event_uid") {
            let _ = self
                .conn
                .execute("ALTER TABLE usage_events ADD COLUMN event_uid TEXT", []);
        }
        if !event_cols.contains("device_id") {
            let _ = self.conn.execute(
                "ALTER TABLE usage_events ADD COLUMN device_id TEXT NOT NULL DEFAULT ''",
                [],
            );
        }
        if !event_cols.contains("device_name") {
            let _ = self.conn.execute(
                "ALTER TABLE usage_events ADD COLUMN device_name TEXT NOT NULL DEFAULT ''",
                [],
            );
        }
        if !event_cols.contains("synced_at") {
            let _ = self
                .conn
                .execute("ALTER TABLE usage_events ADD COLUMN synced_at TEXT", []);
        }
        if !event_cols.contains("project") {
            let _ = self
                .conn
                .execute("ALTER TABLE usage_events ADD COLUMN project TEXT", []);
        }
        let _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS conversation_projects (conversation_id TEXT PRIMARY KEY, project TEXT NOT NULL)",
            [],
        );

        let _ = self.conn.execute_batch(
            "
            CREATE UNIQUE INDEX IF NOT EXISTS idx_events_uid ON usage_events(event_uid);
            CREATE INDEX IF NOT EXISTS idx_events_timestamp_id ON usage_events(timestamp DESC, id DESC);
            CREATE INDEX IF NOT EXISTS idx_events_device_id ON usage_events(device_id);
            CREATE INDEX IF NOT EXISTS idx_events_synced_at ON usage_events(synced_at);
            ",
        );

        let acct_cols = self.table_columns("accounts");
        if !acct_cols.contains("updated_at") {
            let _ = self
                .conn
                .execute("ALTER TABLE accounts ADD COLUMN updated_at TEXT", []);
        }

        let _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            [],
        );
    }

    fn ensure_device_identity(&self) {
        if self
            .get_sync_state("device_id")
            .map(|s| s.trim().is_empty())
            .unwrap_or(true)
        {
            self.set_sync_state("device_id", &generate_uuid_v4());
        }
        if self
            .get_sync_state("device_name")
            .map(|s| s.trim().is_empty())
            .unwrap_or(true)
        {
            self.set_sync_state("device_name", &default_device_name());
        }
    }

    pub fn get_device_id(&self) -> String {
        if let Some(id) = self.get_sync_state("device_id") {
            if !id.trim().is_empty() {
                return id;
            }
        }
        let id = generate_uuid_v4();
        self.set_sync_state("device_id", &id);
        id
    }

    pub fn get_device_name(&self) -> String {
        if let Some(name) = self.get_sync_state("device_name") {
            if !name.trim().is_empty() {
                return name;
            }
        }
        let name = default_device_name();
        self.set_sync_state("device_name", &name);
        name
    }

    pub fn set_device_name(&self, name: &str) {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            self.set_sync_state("device_name", trimmed);
        }
    }

    /// Backfills legacy usage_events with deterministic SHA-256 event_uid and local device_id/device_name.
    fn backfill_sync_columns(&self) {
        let device_id = self.get_device_id();
        let device_name = self.get_device_name();

        let mut pending: Vec<(i64, String, String, String, String, String, f64, f64)> = Vec::new();
        if let Ok(mut stmt) = self.conn.prepare(
            "SELECT id, timestamp, provider, account_id, model, scope, old_percent, new_percent
             FROM usage_events
             WHERE event_uid IS NULL OR event_uid = ''",
        ) {
            if let Ok(rows) = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, f64>(6)?,
                    r.get::<_, f64>(7)?,
                ))
            }) {
                for row in rows.flatten() {
                    pending.push(row);
                }
            }
        }

        for (id, ts, prov, acct, model, scope, old_p, new_p) in pending {
            let base = format!("{ts}|{prov}|{acct}|{model}|{scope}|{old_p}|{new_p}");
            let uid = sha256_hex(&base);
            let res = self.conn.execute(
                "UPDATE usage_events
                 SET event_uid = ?2,
                     device_id = CASE WHEN device_id = '' THEN ?3 ELSE device_id END,
                     device_name = CASE WHEN device_name = '' THEN ?4 ELSE device_name END
                 WHERE id = ?1",
                params![id, uid, device_id, device_name],
            );
            if res.is_err() {
                // Disambiguate rare exact duplicate legacy rows using row id
                let fallback_uid = sha256_hex(&format!("{base}|{id}"));
                let _ = self.conn.execute(
                    "UPDATE usage_events
                     SET event_uid = ?2,
                         device_id = CASE WHEN device_id = '' THEN ?3 ELSE device_id END,
                         device_name = CASE WHEN device_name = '' THEN ?4 ELSE device_name END
                     WHERE id = ?1",
                    params![id, fallback_uid, device_id, device_name],
                );
            }
        }

        let _ = self.conn.execute(
            "UPDATE usage_events
             SET device_id = CASE WHEN device_id = '' THEN ?1 ELSE device_id END,
                 device_name = CASE WHEN device_name = '' THEN ?2 ELSE device_name END
             WHERE device_id = '' OR device_name = ''",
            params![device_id, device_name],
        );
    }

    pub fn get_sync_state(&self, key: &str) -> Option<String> {
        self.conn
            .query_row(
                "SELECT value FROM sync_state WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .ok()
    }

    pub fn set_sync_state(&self, key: &str, value: &str) {
        let _ = self.conn.execute(
            "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        );
    }

    pub fn delete_sync_state(&self, key: &str) {
        let _ = self
            .conn
            .execute("DELETE FROM sync_state WHERE key = ?1", params![key]);
    }

    /// Migrates v1/v2.0 single DPAPI sessionKey into accounts table if no Claude account exists yet.
    fn migrate_legacy_claude_key(&self) {
        let count: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM accounts WHERE provider = 'Claude'",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        if count > 0 {
            return;
        }
        if let Some(legacy_key) = storage::get_secret("sessionKey") {
            if !legacy_key.trim().is_empty() {
                let id = "claude_default".to_string();
                storage::set_secret(&format!("acct:{id}:secret"), &legacy_key);
                let org_id = storage::get_secret("orgId");
                let _ = self.upsert_account(&AccountRecord {
                    id,
                    provider: "Claude".to_string(),
                    label: "Claude (Mặc định)".to_string(),
                    email: None,
                    org_id,
                    enabled: true,
                    created_at: Local::now().to_rfc3339(),
                });
            }
        }
    }

    pub fn list_accounts(&self, provider: Option<&str>) -> Vec<AccountRecord> {
        let mut out = Vec::new();
        let sql = match provider {
            Some(_) => "SELECT id, provider, label, email, org_id, enabled, created_at FROM accounts WHERE provider = ?1 ORDER BY created_at ASC",
            None => "SELECT id, provider, label, email, org_id, enabled, created_at FROM accounts ORDER BY provider ASC, created_at ASC",
        };
        let Ok(mut stmt) = self.conn.prepare(sql) else {
            return out;
        };
        let map_row = |row: &rusqlite::Row<'_>| -> rusqlite::Result<AccountRecord> {
            Ok(AccountRecord {
                id: row.get(0)?,
                provider: row.get(1)?,
                label: row.get(2)?,
                email: row.get(3)?,
                org_id: row.get(4)?,
                enabled: row.get::<_, i64>(5)? != 0,
                created_at: row.get(6)?,
            })
        };

        if let Some(p) = provider {
            if let Ok(rows) = stmt.query_map(params![p], map_row) {
                for r in rows.flatten() {
                    out.push(r);
                }
            }
        } else if let Ok(rows) = stmt.query_map([], map_row) {
            for r in rows.flatten() {
                out.push(r);
            }
        }
        out
    }

    pub fn upsert_account(&self, acct: &AccountRecord) -> Result<(), String> {
        let now = Utc::now().to_rfc3339();
        self.conn
            .execute(
                "INSERT INTO accounts (id, provider, label, email, org_id, enabled, created_at, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(id) DO UPDATE SET
                    label = excluded.label,
                    email = COALESCE(excluded.email, accounts.email),
                    org_id = COALESCE(excluded.org_id, accounts.org_id),
                    enabled = excluded.enabled,
                    updated_at = excluded.updated_at",
                params![
                    acct.id,
                    acct.provider,
                    acct.label,
                    acct.email,
                    acct.org_id,
                    if acct.enabled { 1 } else { 0 },
                    acct.created_at,
                    now
                ],
            )
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn update_account_meta(&self, id: &str, email: Option<&str>, org_id: Option<&str>) {
        let now = Utc::now().to_rfc3339();
        let _ = self.conn.execute(
            "UPDATE accounts SET email = COALESCE(?2, email), org_id = COALESCE(?3, org_id), updated_at = ?4 WHERE id = ?1",
            params![id, email, org_id, now],
        );
    }

    pub fn delete_account(&self, id: &str) {
        storage::delete_secret(&format!("acct:{id}:secret"));
        storage::delete_secret(&format!("acct:{id}:port"));
        let _ = self
            .conn
            .execute("DELETE FROM accounts WHERE id = ?1", params![id]);
    }

    pub fn set_account_enabled(&self, id: &str, enabled: bool) {
        let now = Utc::now().to_rfc3339();
        let _ = self.conn.execute(
            "UPDATE accounts SET enabled = ?2, updated_at = ?3 WHERE id = ?1",
            params![id, if enabled { 1 } else { 0 }, now],
        );
    }

    pub fn record_event(&self, ev: NewUsageEvent) -> bool {
        self.record_event_inner(ev, false)
    }

    pub fn record_event_allow_zero(&self, ev: NewUsageEvent) -> bool {
        self.record_event_inner(ev, true)
    }

    fn record_event_inner(&self, ev: NewUsageEvent, allow_zero_delta: bool) -> bool {
        let delta = round2(ev.new_percent - ev.old_percent);
        if !allow_zero_delta && delta.abs() < 0.05 {
            return false;
        }
        let now = Local::now();
        let timestamp = utc_text(now.with_timezone(&Utc));
        let time_display = now.format("%Y-%m-%d %H:%M:%S").to_string();
        let old_p = round2(ev.old_percent.clamp(0.0, 100.0));
        let new_p = round2(ev.new_percent.clamp(0.0, 100.0));
        let rem_p = round2((100.0 - new_p).max(0.0));
        let prompt_clean = ev
            .prompt_content
            .as_deref()
            .map(|s| truncate_str(s, 280))
            .filter(|s| !s.is_empty());
        let title_clean = ev
            .conversation_title
            .as_deref()
            .map(|s| truncate_str(s, 140))
            .filter(|s| !s.is_empty());

        let event_uid = generate_uuid_v4();
        let device_id = self.get_device_id();
        let device_name = self.get_device_name();

        let ok = self
            .conn
            .execute(
                "INSERT INTO usage_events (
                    event_uid, timestamp, time_display, provider, account_id, account_label,
                    model, effort, scope, conversation_id, conversation_title,
                    prompt_content, surface, old_percent, new_percent, delta_percent,
                    remaining_percent, resets_at, device_id, device_name, synced_at, project
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, NULL,
                    (SELECT project FROM conversation_projects WHERE conversation_id = ?10))",
                params![
                    event_uid,
                    timestamp,
                    time_display,
                    ev.provider,
                    ev.account_id,
                    ev.account_label,
                    ev.model,
                    ev.effort,
                    ev.scope,
                    ev.conversation_id,
                    title_clean,
                    prompt_clean,
                    ev.surface,
                    old_p,
                    new_p,
                    delta,
                    rem_p,
                    ev.resets_at,
                    device_id,
                    device_name
                ],
            )
            .is_ok();

        if ok {
            DB_WRITE_SEQ.fetch_add(1, Ordering::Relaxed);
        }
        ok
    }

    /// Sets the title of every event of a conversation, when it is renamed or its real title becomes known.
    pub fn sync_conversation_title(&self, conversation_id: &str, title: &str) -> usize {
        self.update_conversation(conversation_id, "conversation_title", title)
    }

    /// Remembers which project a conversation belongs to, for its past and future events.
    pub fn sync_conversation_project(&self, conversation_id: &str, project: &str) -> usize {
        let (cid, name) = (conversation_id.trim(), truncate_str(project, 140));
        if cid.is_empty() || name.is_empty() {
            return 0;
        }
        let _ = self.conn.execute(
            "INSERT INTO conversation_projects (conversation_id, project) VALUES (?1, ?2)
             ON CONFLICT(conversation_id) DO UPDATE SET project = excluded.project WHERE project != excluded.project",
            params![cid, name],
        );
        self.update_conversation(cid, "project", &name)
    }

    /// Changed events of this device go back to the sync queue, so the other devices get the correction.
    /// Only this month: files of earlier months are already compressed on Drive.
    fn update_conversation(&self, conversation_id: &str, column: &str, value: &str) -> usize {
        let (cid, clean) = (conversation_id.trim(), truncate_str(value, 140));
        if cid.is_empty() || clean.is_empty() {
            return 0;
        }
        let changed = self
            .conn
            .execute(
                &format!(
                    "UPDATE usage_events
                     SET {column} = ?1,
                         synced_at = CASE WHEN device_id = ?3 AND timestamp >= strftime('%Y-%m-01T00:00:00Z', 'now')
                                          THEN NULL ELSE synced_at END
                     WHERE conversation_id = ?2 AND COALESCE({column}, '') != ?1"
                ),
                params![clean, cid, self.get_device_id()],
            )
            .unwrap_or(0);
        if changed > 0 {
            DB_WRITE_SEQ.fetch_add(1, Ordering::Relaxed);
        }
        changed
    }

    fn map_event_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<UsageEvent> {
        let model: String = r.get(7)?;
        let raw_effort: String = r.get(8)?;
        let effort = if raw_effort.trim().is_empty() || raw_effort.eq_ignore_ascii_case("Auto") {
            crate::antigravity_service::extract_effort(&model)
        } else {
            raw_effort
        };
        Ok(UsageEvent {
            id: r.get(0)?,
            event_uid: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
            timestamp: r.get(2)?,
            time_display: r.get(3)?,
            provider: r.get(4)?,
            account_id: r.get(5)?,
            account_label: r.get(6)?,
            model,
            effort,
            scope: r.get(9)?,
            conversation_id: r.get(10)?,
            conversation_title: r.get(11)?,
            prompt_content: r.get(12)?,
            surface: r.get(13)?,
            old_percent: r.get(14)?,
            new_percent: r.get(15)?,
            delta_percent: r.get(16)?,
            remaining_percent: r.get(17)?,
            resets_at: r.get(18)?,
            device_id: r.get::<_, Option<String>>(19)?.unwrap_or_default(),
            device_name: r.get::<_, Option<String>>(20)?.unwrap_or_default(),
            synced_at: r.get(21)?,
            project: r.get(22)?,
        })
    }

    pub fn query_events(
        &self,
        provider: Option<&str>,
        account_id: Option<&str>,
        limit: usize,
    ) -> Vec<UsageEvent> {
        self.query_events_filtered(provider, account_id, None, limit)
    }

    pub fn query_events_filtered(
        &self,
        provider: Option<&str>,
        account_id: Option<&str>,
        device_id: Option<&str>,
        limit: usize,
    ) -> Vec<UsageEvent> {
        let mut out = Vec::new();
        let mut clauses: Vec<String> = Vec::new();
        let mut values: Vec<String> = Vec::new();

        if let Some(p) = provider {
            values.push(p.to_string());
            clauses.push(format!("provider = ?{}", values.len()));
        }
        if let Some(a) = account_id {
            values.push(a.to_string());
            clauses.push(format!("account_id = ?{}", values.len()));
        }
        if let Some(d) = device_id {
            values.push(d.to_string());
            clauses.push(format!("device_id = ?{}", values.len()));
        }

        let where_sql = if clauses.is_empty() {
            String::new()
        } else {
            format!("WHERE {}", clauses.join(" AND "))
        };
        let sql = format!(
            "SELECT id, event_uid, timestamp, time_display, provider, account_id, account_label,
                    model, effort, scope, conversation_id, conversation_title,
                    prompt_content, surface, old_percent, new_percent, delta_percent,
                    remaining_percent, resets_at, device_id, device_name, synced_at, project
             FROM usage_events
             {where_sql}
             ORDER BY timestamp DESC, id DESC
             LIMIT {limit}"
        );

        let Ok(mut stmt) = self.conn.prepare(&sql) else {
            return out;
        };
        let params_refs: Vec<&dyn rusqlite::ToSql> =
            values.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
        if let Ok(rows) = stmt.query_map(params_refs.as_slice(), Self::map_event_row) {
            for item in rows.flatten() {
                out.push(item);
            }
        }
        out
    }

    /// Returns local unsynced events ordered chronologically so append-only JSONL stays ordered.
    pub fn unsynced_events(&self, limit: usize) -> Vec<UsageEvent> {
        let mut out = Vec::new();
        let own_device = self.get_device_id();
        let sql = format!(
            "SELECT id, event_uid, timestamp, time_display, provider, account_id, account_label,
                    model, effort, scope, conversation_id, conversation_title,
                    prompt_content, surface, old_percent, new_percent, delta_percent,
                    remaining_percent, resets_at, device_id, device_name, synced_at, project
             FROM usage_events
             WHERE synced_at IS NULL
               AND event_uid IS NOT NULL AND event_uid != ''
               AND (device_id = ?1 OR device_id = '')
             ORDER BY timestamp ASC, id ASC
             LIMIT {limit}"
        );
        let Ok(mut stmt) = self.conn.prepare(&sql) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![own_device], Self::map_event_row) {
            for item in rows.flatten() {
                out.push(item);
            }
        }
        out
    }

    pub fn mark_synced(&self, event_uids: &[String]) {
        if event_uids.is_empty() {
            return;
        }
        let now = Utc::now().to_rfc3339();
        for uid in event_uids {
            let _ = self.conn.execute(
                "UPDATE usage_events SET synced_at = ?2 WHERE event_uid = ?1",
                params![uid, now],
            );
        }
    }

    /// Inserts a remote event. A line for an event that already exists carries a later correction: the real title,
    /// project or prompt. Returns true if anything changed.
    pub fn insert_remote_event(&self, ev: &SyncEventRecord) -> bool {
        if ev.event_uid.trim().is_empty() {
            return false;
        }
        let now = Utc::now().to_rfc3339();
        let changed = self
            .conn
            .execute(
                "INSERT INTO usage_events (
                    event_uid, timestamp, time_display, provider, account_id, account_label,
                    model, effort, scope, conversation_id, conversation_title,
                    prompt_content, surface, old_percent, new_percent, delta_percent,
                    remaining_percent, resets_at, device_id, device_name, synced_at, project
                 ) VALUES (?1, COALESCE(strftime('%Y-%m-%dT%H:%M:%SZ', ?2), ?2), ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22)
                 ON CONFLICT(event_uid) DO UPDATE SET
                    conversation_title = COALESCE(excluded.conversation_title, conversation_title),
                    prompt_content = COALESCE(excluded.prompt_content, prompt_content),
                    project = COALESCE(excluded.project, project)
                 WHERE COALESCE(excluded.conversation_title, conversation_title, '') != COALESCE(conversation_title, '')
                    OR COALESCE(excluded.prompt_content, prompt_content, '') != COALESCE(prompt_content, '')
                    OR COALESCE(excluded.project, project, '') != COALESCE(project, '')",
                params![
                    ev.event_uid,
                    ev.timestamp,
                    ev.time_display,
                    ev.provider,
                    ev.account_id,
                    ev.account_label,
                    ev.model,
                    ev.effort,
                    ev.scope,
                    ev.conversation_id,
                    ev.conversation_title,
                    ev.prompt_content,
                    ev.surface,
                    ev.old_percent,
                    ev.new_percent,
                    ev.delta_percent,
                    ev.remaining_percent,
                    ev.resets_at,
                    ev.device_id,
                    ev.device_name,
                    now,
                    ev.project
                ],
            )
            .unwrap_or(0);
        changed > 0
    }

    /// How many events `prune_old_events` would delete.
    pub fn count_old_events(&self, older_than_days: i64) -> usize {
        let cutoff = utc_text(Utc::now() - chrono::Duration::days(older_than_days));
        self.conn
            .query_row(
                "SELECT COUNT(*) FROM usage_events WHERE timestamp < ?1",
                params![cutoff],
                |r| r.get::<_, i64>(0),
            )
            .unwrap_or(0) as usize
    }

    pub fn prune_old_events(&self, older_than_days: i64) -> usize {
        if older_than_days <= 0 {
            return 0;
        }
        let cutoff = utc_text(Utc::now() - chrono::Duration::days(older_than_days));
        self.conn
            .execute(
                "DELETE FROM usage_events WHERE timestamp < ?1",
                params![cutoff],
            )
            .unwrap_or(0)
    }

    pub fn clear_events(&self) {
        let _ = self.conn.execute("DELETE FROM usage_events", []);
    }

    pub fn count_recent_events(&self, provider: &str, account_id: &str, hours: i64) -> usize {
        let cutoff = utc_text(Utc::now() - chrono::Duration::hours(hours));
        let count: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM usage_events WHERE provider = ?1 AND account_id = ?2 AND timestamp >= ?3",
                params![provider, account_id, cutoff],
                |r| r.get(0),
            )
            .unwrap_or(0);
        count.max(0) as usize
    }

    pub fn count_provider_events(&self, provider: &str, hours: i64) -> usize {
        let cutoff = utc_text(Utc::now() - chrono::Duration::hours(hours));
        let count: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM usage_events WHERE provider = ?1 AND timestamp >= ?2",
                params![provider, cutoff],
                |r| r.get(0),
            )
            .unwrap_or(0);
        count.max(0) as usize
    }

    pub fn top_models_recent(&self, hours: i64, limit: usize) -> Vec<(String, String, usize)> {
        let cutoff = utc_text(Utc::now() - chrono::Duration::hours(hours));
        let mut out = Vec::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT provider, model, COUNT(*) AS cnt
             FROM usage_events
             WHERE timestamp >= ?1
             GROUP BY provider, model
             ORDER BY cnt DESC, model ASC
             LIMIT ?2",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![cutoff, limit as i64], |r| {
            let prov: String = r.get(0)?;
            let model: String = r.get(1)?;
            let cnt: i64 = r.get(2)?;
            Ok((prov, model, cnt.max(0) as usize))
        }) {
            for row in rows.flatten() {
                out.push(row);
            }
        }
        out
    }

    pub fn surface_breakdown_recent(&self, hours: i64) -> Vec<(String, usize)> {
        let cutoff = utc_text(Utc::now() - chrono::Duration::hours(hours));
        let mut out = Vec::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT surface, COUNT(*) AS cnt
             FROM usage_events
             WHERE timestamp >= ?1
             GROUP BY surface
             ORDER BY cnt DESC, surface ASC",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![cutoff], |r| {
            let surf: String = r.get(0)?;
            let cnt: i64 = r.get(1)?;
            Ok((surf, cnt.max(0) as usize))
        }) {
            for row in rows.flatten() {
                out.push(row);
            }
        }
        out
    }

    pub fn export_csv(&self) -> Result<PathBuf, String> {
        let events = self.query_events(None, None, 5000);
        let export_path = self.data_dir.join(format!(
            "usage_export_{}.csv",
            Local::now().format("%Y%m%d_%H%M%S")
        ));
        let mut csv = String::from(
            "\u{FEFF}Time,Provider,Account,Device,Model,Effort,Scope,Surface,Old%,New%,Delta%,Remaining%,ConversationID,ConversationTitle,PromptContent,ResetsAt\n",
        );
        for e in events {
            let row = [
                csv_esc(&e.time_display),
                csv_esc(&e.provider),
                csv_esc(&e.account_label),
                csv_esc(&e.device_name),
                csv_esc(&e.model),
                csv_esc(&e.effort),
                csv_esc(&e.scope),
                csv_esc(&e.surface),
                format!("{:.2}", e.old_percent),
                format!("{:.2}", e.new_percent),
                format!("{:+.2}", e.delta_percent),
                format!("{:.2}", e.remaining_percent),
                csv_esc(e.conversation_id.as_deref().unwrap_or("")),
                csv_esc(e.conversation_title.as_deref().unwrap_or("")),
                csv_esc(e.prompt_content.as_deref().unwrap_or("")),
                csv_esc(e.resets_at.as_deref().unwrap_or("")),
            ]
            .join(",");
            csv.push_str(&row);
            csv.push('\n');
        }
        fs::write(&export_path, csv).map_err(|e| e.to_string())?;
        Ok(export_path)
    }

    pub fn open_db_folder(&self) {
        let _ = Command::new("explorer").arg(&self.data_dir).spawn();
    }
}

fn csv_esc(s: &str) -> String {
    let escaped = s.replace('"', "\"\"");
    format!("\"{escaped}\"")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn event_times_become_utc() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE usage_events (id INTEGER PRIMARY KEY, timestamp TEXT NOT NULL);
             INSERT INTO usage_events (timestamp) VALUES
                ('2026-12-31T21:34:32.194415600+07:00'),
                ('2026-12-31T14:35:26Z'),
                ('2026-12-31T20:00:00-05:00'),
                ('not a time');",
        )
        .unwrap();
        normalize_event_times(&conn);
        normalize_event_times(&conn);
        let mut stmt = conn.prepare("SELECT timestamp FROM usage_events ORDER BY id").unwrap();
        let times: Vec<String> = stmt.query_map([], |r| r.get(0)).unwrap().flatten().collect();
        assert_eq!(
            times,
            ["2026-12-31T14:34:32Z", "2026-12-31T14:35:26Z", "2027-01-01T01:00:00Z", "not a time"]
        );
    }
}
