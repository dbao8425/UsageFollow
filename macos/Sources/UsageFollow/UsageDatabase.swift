import AppKit
import Combine
import CryptoKit
import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

func round2(_ v: Double) -> Double {
    (v * 100.0).rounded() / 100.0
}

func fmt2(_ v: Double) -> String {
    String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), round2(v))
}

func fmtDelta2(_ v: Double) -> String {
    String(format: "%+.2f", locale: Locale(identifier: "en_US_POSIX"), round2(v))
}

struct AccountRecord: Identifiable, Equatable, Sendable {
    let id: String
    let provider: String // "Claude" | "Antigravity" | "Gemini"
    var label: String
    var email: String?
    var orgId: String?
    var enabled: Bool
    let createdAt: String
    var updatedAt: String? = nil
}

struct UsageEvent: Identifiable, Equatable, Sendable {
    let id: Int64
    let eventUid: String
    let timestamp: String
    let timeDisplay: String
    let provider: String
    let accountId: String
    let accountLabel: String
    let model: String
    let effort: String
    let scope: String
    let conversationId: String?
    let conversationTitle: String?
    let promptContent: String?
    let surface: String
    let oldPercent: Double
    let newPercent: Double
    let deltaPercent: Double
    let remainingPercent: Double
    let resetsAt: String?
    let deviceId: String
    let deviceName: String
    let syncedAt: String?
    var project: String? = nil
}

/// Shared JSONL line schema for cross-device Google Drive sync (macOS <-> Windows).
struct SyncEventPayload: Codable, Sendable {
    let event_uid: String
    let timestamp: String
    let time_display: String
    let provider: String
    let account_id: String
    let account_label: String
    let model: String
    let effort: String
    let scope: String
    let conversation_id: String?
    let conversation_title: String?
    let prompt_content: String?
    let surface: String
    let old_percent: Double
    let new_percent: Double
    let delta_percent: Double
    let remaining_percent: Double
    let resets_at: String?
    let device_id: String
    let device_name: String
    /// Added in v2.8.3. Older versions ignore it.
    var project: String? = nil
}

struct NewUsageEvent: Sendable {
    let provider: String
    let accountId: String
    let accountLabel: String
    let model: String
    let effort: String
    let scope: String
    let conversationId: String?
    let conversationTitle: String?
    let promptContent: String?
    let surface: String
    let oldPercent: Double
    let newPercent: Double
    let resetsAt: String?
}

private final class SQLiteHandle {
    var ptr: OpaquePointer?
    deinit {
        if let ptr {
            sqlite3_close(ptr)
        }
    }
}

@MainActor
final class UsageDatabase: ObservableObject {
    static let shared = UsageDatabase()

    @Published private(set) var accounts: [AccountRecord] = []
    @Published private(set) var events: [UsageEvent] = []
    @Published private(set) var localDeviceId: String = ""
    @Published private(set) var localDeviceName: String = ""

    /// Fires whenever a new local event is recorded (used by SyncService for ~2s debounced push).
    let localEventRecorded = PassthroughSubject<Void, Never>()

    let dataDir: URL
    let dbURL: URL
    private let handle = SQLiteHandle()
    private var db: OpaquePointer? { handle.ptr }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("UsageFollow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dataDir = dir
        self.dbURL = dir.appendingPathComponent("usage_follow.db")

        openDatabase()
        createSchema()
        runMigrations()
        ensureLocalDeviceIdentity()
        backfillLegacyEvents()
        normalizeEventTimes()
        migrateLegacyClaudeKey()
        reloadCache()
    }

    private func openDatabase() {
        var ptr: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &ptr, flags, nil) == SQLITE_OK {
            handle.ptr = ptr
        }
    }

    private func createSchema() {
        guard let db else { return }
        let sql = """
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
            value TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_events_provider_id ON usage_events(provider, id DESC);
        CREATE INDEX IF NOT EXISTS idx_events_account_id ON usage_events(account_id, id DESC);
        CREATE INDEX IF NOT EXISTS idx_events_model ON usage_events(model);
        CREATE INDEX IF NOT EXISTS idx_events_timestamp ON usage_events(timestamp DESC, id DESC);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func tableColumns(_ table: String) -> Set<String> {
        guard let db else { return [] }
        var cols = Set<String>()
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let name = colText(stmt, 1) {
                    cols.insert(name)
                }
            }
            sqlite3_finalize(stmt)
        }
        return cols
    }

    /// Safe schema migration for existing v2.6.x databases.
    private func runMigrations() {
        guard let db else { return }

        let eventCols = tableColumns("usage_events")
        if !eventCols.contains("event_uid") {
            sqlite3_exec(db, "ALTER TABLE usage_events ADD COLUMN event_uid TEXT", nil, nil, nil)
        }
        if !eventCols.contains("device_id") {
            sqlite3_exec(db, "ALTER TABLE usage_events ADD COLUMN device_id TEXT NOT NULL DEFAULT ''", nil, nil, nil)
        }
        if !eventCols.contains("device_name") {
            sqlite3_exec(db, "ALTER TABLE usage_events ADD COLUMN device_name TEXT NOT NULL DEFAULT ''", nil, nil, nil)
        }
        if !eventCols.contains("synced_at") {
            sqlite3_exec(db, "ALTER TABLE usage_events ADD COLUMN synced_at TEXT", nil, nil, nil)
        }
        if !eventCols.contains("project") {
            sqlite3_exec(db, "ALTER TABLE usage_events ADD COLUMN project TEXT", nil, nil, nil)
        }
        sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS conversation_projects (conversation_id TEXT PRIMARY KEY, project TEXT NOT NULL)", nil, nil, nil)

        let acctCols = tableColumns("accounts")
        if !acctCols.contains("updated_at") {
            sqlite3_exec(db, "ALTER TABLE accounts ADD COLUMN updated_at TEXT", nil, nil, nil)
        }

        sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS sync_state (key TEXT PRIMARY KEY, value TEXT)", nil, nil, nil)
        sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_events_uid ON usage_events(event_uid)", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_events_timestamp ON usage_events(timestamp DESC, id DESC)", nil, nil, nil)
    }

    private func ensureLocalDeviceIdentity() {
        if let existingId = getSyncState("device_id"), !existingId.isEmpty {
            localDeviceId = existingId
        } else {
            let newId = UUID().uuidString.lowercased()
            setSyncState("device_id", newId)
            localDeviceId = newId
        }

        if let existingName = getSyncState("device_name"), !existingName.isEmpty {
            localDeviceName = existingName
        } else {
            let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let cleanHost = host.replacingOccurrences(of: ".local", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let defaultName = "\(cleanHost.isEmpty ? "Mac" : cleanHost) (macOS)"
            setSyncState("device_name", defaultName)
            localDeviceName = defaultName
        }
    }

    func updateLocalDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        localDeviceName = trimmed
        setSyncState("device_name", trimmed)
    }

    /// Backfills deterministic SHA-256 event_uid and local device_id/device_name for legacy rows.
    private func backfillLegacyEvents() {
        guard let db else { return }
        let selectSql = """
        SELECT id, timestamp, provider, account_id, model, scope, old_percent, new_percent,
               event_uid, device_id, device_name
        FROM usage_events
        WHERE event_uid IS NULL OR event_uid = '' OR device_id = '' OR device_name = ''
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSql, -1, &stmt, nil) == SQLITE_OK else { return }

        struct LegacyRow {
            let id: Int64
            let timestamp: String
            let provider: String
            let accountId: String
            let model: String
            let scope: String
            let oldPercent: Double
            let newPercent: Double
            let existingUid: String?
            let existingDevId: String
            let existingDevName: String
        }

        var rows: [LegacyRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(LegacyRow(
                id: sqlite3_column_int64(stmt, 0),
                timestamp: colText(stmt, 1) ?? "",
                provider: colText(stmt, 2) ?? "",
                accountId: colText(stmt, 3) ?? "",
                model: colText(stmt, 4) ?? "",
                scope: colText(stmt, 5) ?? "",
                oldPercent: sqlite3_column_double(stmt, 6),
                newPercent: sqlite3_column_double(stmt, 7),
                existingUid: colText(stmt, 8),
                existingDevId: colText(stmt, 9) ?? "",
                existingDevName: colText(stmt, 10) ?? ""
            ))
        }
        sqlite3_finalize(stmt)

        guard !rows.isEmpty else { return }

        sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil)
        let updateSql = "UPDATE usage_events SET event_uid = ?1, device_id = ?2, device_name = ?3 WHERE id = ?4"
        var uStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, updateSql, -1, &uStmt, nil) == SQLITE_OK {
            for r in rows {
                let seed = "\(r.timestamp)|\(r.provider)|\(r.accountId)|\(r.model)|\(r.scope)|\(fmt2(r.oldPercent))|\(fmt2(r.newPercent))"
                let uid = (r.existingUid?.isEmpty == false) ? r.existingUid! : Self.sha256Hex(seed)
                let devId = r.existingDevId.isEmpty ? localDeviceId : r.existingDevId
                let devName = r.existingDevName.isEmpty ? localDeviceName : r.existingDevName

                sqlite3_reset(uStmt)
                sqlite3_clear_bindings(uStmt)
                bindText(uStmt, 1, uid)
                bindText(uStmt, 2, devId)
                bindText(uStmt, 3, devName)
                sqlite3_bind_int64(uStmt, 4, r.id)
                if sqlite3_step(uStmt) != SQLITE_DONE {
                    // Fallback if two legacy rows had identical fields in the same second
                    let fallbackUid = Self.sha256Hex("\(seed)|\(r.id)")
                    sqlite3_reset(uStmt)
                    sqlite3_clear_bindings(uStmt)
                    bindText(uStmt, 1, fallbackUid)
                    bindText(uStmt, 2, devId)
                    bindText(uStmt, 3, devName)
                    sqlite3_bind_int64(uStmt, 4, r.id)
                    _ = sqlite3_step(uStmt)
                }
            }
            sqlite3_finalize(uStmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Events synced from Windows up to v2.8.2 carry local times with an offset. Event times are sorted and
    /// compared as text, so they must all be UTC.
    private func normalizeEventTimes() {
        guard let db else { return }
        sqlite3_exec(db, """
            UPDATE usage_events SET timestamp = strftime('%Y-%m-%dT%H:%M:%SZ', timestamp)
            WHERE (timestamp LIKE '%+__:__' OR timestamp LIKE '%-__:__')
              AND strftime('%Y-%m-%dT%H:%M:%SZ', timestamp) IS NOT NULL
            """, nil, nil, nil)
    }

    static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Migrates v1/v2.0 single Keychain `sessionKey` into `accounts` table if no Claude account exists yet.
    private func migrateLegacyClaudeKey() {
        guard let db else { return }
        let countSql = "SELECT COUNT(*) FROM accounts WHERE provider = 'Claude'"
        var stmt: OpaquePointer?
        var count: Int64 = 0
        if sqlite3_prepare_v2(db, countSql, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = sqlite3_column_int64(stmt, 0)
            }
            sqlite3_finalize(stmt)
        }
        guard count == 0 else { return }

        if let legacyKey = Keychain.get("sessionKey"), !legacyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let id = "claude_default"
            Keychain.set(legacyKey, for: "acct:\(id):secret")
            let orgId = Keychain.get("orgId")
            let acct = AccountRecord(
                id: id,
                provider: "Claude",
                label: "Claude (Mặc định)",
                email: nil,
                orgId: orgId,
                enabled: true,
                createdAt: ISO8601DateFormatter().string(from: Date())
            )
            _ = upsertAccount(acct)
        }
    }

    func reloadCache() {
        accounts = listAccounts(provider: nil)
        events = queryEvents(provider: nil, accountId: nil, limit: 300)
    }

    // MARK: - Accounts

    func listAccounts(provider: String? = nil) -> [AccountRecord] {
        guard let db else { return [] }
        let sql: String
        if provider != nil {
            sql = "SELECT id, provider, label, email, org_id, enabled, created_at, updated_at FROM accounts WHERE provider = ?1 ORDER BY created_at ASC"
        } else {
            sql = "SELECT id, provider, label, email, org_id, enabled, created_at, updated_at FROM accounts ORDER BY provider ASC, created_at ASC"
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        if let p = provider {
            bindText(stmt, 1, p)
        }

        var out: [AccountRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = colText(stmt, 0),
                  let prov = colText(stmt, 1),
                  let label = colText(stmt, 2),
                  let createdAt = colText(stmt, 6)
            else { continue }

            out.append(AccountRecord(
                id: id,
                provider: prov,
                label: label,
                email: colText(stmt, 3),
                orgId: colText(stmt, 4),
                enabled: sqlite3_column_int64(stmt, 5) != 0,
                createdAt: createdAt,
                updatedAt: colText(stmt, 7)
            ))
        }
        return out
    }

    @discardableResult
    func upsertAccount(_ acct: AccountRecord) -> Bool {
        guard let db else { return false }
        let nowIso = ISO8601DateFormatter().string(from: Date())
        let sql = """
        INSERT INTO accounts (id, provider, label, email, org_id, enabled, created_at, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        ON CONFLICT(id) DO UPDATE SET
            label = excluded.label,
            email = COALESCE(excluded.email, accounts.email),
            org_id = COALESCE(excluded.org_id, accounts.org_id),
            enabled = excluded.enabled,
            updated_at = excluded.updated_at
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, acct.id)
        bindText(stmt, 2, acct.provider)
        bindText(stmt, 3, acct.label)
        bindText(stmt, 4, acct.email)
        bindText(stmt, 5, acct.orgId)
        sqlite3_bind_int64(stmt, 6, acct.enabled ? 1 : 0)
        bindText(stmt, 7, acct.createdAt)
        bindText(stmt, 8, acct.updatedAt ?? nowIso)

        let ok = sqlite3_step(stmt) == SQLITE_DONE
        if ok {
            accounts = listAccounts(provider: nil)
        }
        return ok
    }

    func updateAccountMeta(id: String, email: String?, orgId: String?) {
        guard let db else { return }
        let nowIso = ISO8601DateFormatter().string(from: Date())
        let sql = "UPDATE accounts SET email = COALESCE(?2, email), org_id = COALESCE(?3, org_id), updated_at = ?4 WHERE id = ?1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, id)
        bindText(stmt, 2, email)
        bindText(stmt, 3, orgId)
        bindText(stmt, 4, nowIso)

        if sqlite3_step(stmt) == SQLITE_DONE {
            accounts = listAccounts(provider: nil)
        }
    }

    func setAccountEnabled(id: String, enabled: Bool) {
        guard let db else { return }
        let sql = "UPDATE accounts SET enabled = ?2 WHERE id = ?1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, id)
        sqlite3_bind_int64(stmt, 2, enabled ? 1 : 0)

        if sqlite3_step(stmt) == SQLITE_DONE {
            accounts = listAccounts(provider: nil)
        }
    }

    func deleteAccount(id: String) {
        Keychain.delete("acct:\(id):secret")
        Keychain.delete("acct:\(id):port")
        guard let db else { return }
        let sql = "DELETE FROM accounts WHERE id = ?1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_DONE {
            accounts = listAccounts(provider: nil)
        }
    }

    // MARK: - Usage Events

    @discardableResult
    func recordEvent(_ ev: NewUsageEvent, allowZeroDelta: Bool = false) -> Bool {
        let delta = round2(ev.newPercent - ev.oldPercent)
        if !allowZeroDelta && abs(delta) < 0.05 {
            return false
        }
        guard let db else { return false }

        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timeDisplay = df.string(from: now)

        let oldP = round2(min(max(ev.oldPercent, 0.0), 100.0))
        let newP = round2(min(max(ev.newPercent, 0.0), 100.0))
        let remP = round2(max(0.0, 100.0 - newP))

        let titleClean = ev.conversationTitle.flatMap { truncate($0, maxChars: 140) }
        let promptClean = ev.promptContent.flatMap { truncate($0, maxChars: 280) }
        let eventUid = UUID().uuidString.lowercased()

        let sql = """
        INSERT INTO usage_events (
            event_uid, timestamp, time_display, provider, account_id, account_label,
            model, effort, scope, conversation_id, conversation_title,
            prompt_content, surface, old_percent, new_percent, delta_percent,
            remaining_percent, resets_at, device_id, device_name, synced_at, project
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, NULL,
                  (SELECT project FROM conversation_projects WHERE conversation_id = ?10))
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, eventUid)
        bindText(stmt, 2, timestamp)
        bindText(stmt, 3, timeDisplay)
        bindText(stmt, 4, ev.provider)
        bindText(stmt, 5, ev.accountId)
        bindText(stmt, 6, ev.accountLabel)
        bindText(stmt, 7, ev.model)
        bindText(stmt, 8, ev.effort)
        bindText(stmt, 9, ev.scope)
        bindText(stmt, 10, ev.conversationId)
        bindText(stmt, 11, titleClean)
        bindText(stmt, 12, promptClean)
        bindText(stmt, 13, ev.surface)
        sqlite3_bind_double(stmt, 14, oldP)
        sqlite3_bind_double(stmt, 15, newP)
        sqlite3_bind_double(stmt, 16, delta)
        sqlite3_bind_double(stmt, 17, remP)
        bindText(stmt, 18, ev.resetsAt)
        bindText(stmt, 19, localDeviceId)
        bindText(stmt, 20, localDeviceName)

        let ok = sqlite3_step(stmt) == SQLITE_DONE
        if ok {
            events = queryEvents(provider: nil, accountId: nil, limit: 300)
            localEventRecorded.send()
        }
        return ok
    }

    /// Sets the title of every event of a conversation, when it is renamed or its real title becomes known.
    @discardableResult
    func syncConversationTitle(conversationId: String?, title: String?) -> Int {
        updateConversation(conversationId, column: "conversation_title", value: title)
    }

    /// Remembers which project a conversation belongs to, for its past and future events.
    @discardableResult
    func syncConversationProject(conversationId: String?, project: String?) -> Int {
        guard let db,
              let cid = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty,
              let name = project?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return 0 }
        execute("""
            INSERT INTO conversation_projects (conversation_id, project) VALUES (?1, ?2)
            ON CONFLICT(conversation_id) DO UPDATE SET project = excluded.project WHERE project != excluded.project
            """, on: db, [cid, String(name.prefix(140))])
        return updateConversation(cid, column: "project", value: name)
    }

    /// Changed events of this device go back to the sync queue, so the other devices get the correction.
    /// Only this month: files of earlier months are already compressed on Drive.
    private func updateConversation(_ conversationId: String?, column: String, value: String?) -> Int {
        guard let db,
              let cid = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty,
              let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return 0 }
        let changed = execute("""
            UPDATE usage_events
            SET \(column) = ?1,
                synced_at = CASE WHEN device_id = ?3 AND timestamp >= strftime('%Y-%m-01T00:00:00Z', 'now') THEN NULL ELSE synced_at END
            WHERE conversation_id = ?2 AND COALESCE(\(column), '') != ?1
            """, on: db, [String(value.prefix(140)), cid, localDeviceId])
        if changed > 0 {
            events = queryEvents(provider: nil, accountId: nil, limit: 300)
            localEventRecorded.send()
        }
        return changed
    }

    /// Replaces the prompt text of one event of this device.
    func replacePrompt(eventId: Int64, with prompt: String) {
        guard let db else { return }
        execute("""
                UPDATE usage_events
                SET prompt_content = ?1,
                    synced_at = CASE WHEN timestamp >= strftime('%Y-%m-01T00:00:00Z', 'now') THEN NULL ELSE synced_at END
                WHERE id = ?2 AND device_id = ?3
                """,
                on: db, [truncate(prompt, maxChars: 280) ?? "", String(eventId), localDeviceId])
    }

    /// Events of this device recorded from Claude Code, oldest first.
    func claudeCodeEvents() -> [UsageEvent] {
        guard let db else { return [] }
        let sql = """
        SELECT id, COALESCE(event_uid, ''), timestamp, time_display, provider, account_id, account_label,
               model, effort, scope, conversation_id, conversation_title,
               prompt_content, surface, old_percent, new_percent, delta_percent,
               remaining_percent, resets_at, COALESCE(device_id, ''), COALESCE(device_name, ''), synced_at, project
        FROM usage_events
        WHERE provider = 'Claude' AND conversation_id IS NOT NULL AND device_id = ?1
        ORDER BY timestamp ASC, id ASC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, localDeviceId)
        return readUsageEvents(stmt)
    }

    @discardableResult
    private func execute(_ sql: String, on db: OpaquePointer, _ values: [String]) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in values.enumerated() { bindText(stmt, Int32(i + 1), value) }
        return sqlite3_step(stmt) == SQLITE_DONE ? Int(sqlite3_changes(db)) : 0
    }

    func queryEvents(provider: String? = nil, accountId: String? = nil, deviceId: String? = nil, limit: Int = 200) -> [UsageEvent] {
        guard let db else { return [] }
        var clauses: [String] = []
        var bindValues: [String] = []
        if let provider {
            bindValues.append(provider)
            clauses.append("provider = ?\(bindValues.count)")
        }
        if let accountId {
            bindValues.append(accountId)
            clauses.append("account_id = ?\(bindValues.count)")
        }
        if let deviceId {
            bindValues.append(deviceId)
            clauses.append("device_id = ?\(bindValues.count)")
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        let sql = """
        SELECT id, COALESCE(event_uid, ''), timestamp, time_display, provider, account_id, account_label,
               model, effort, scope, conversation_id, conversation_title,
               prompt_content, surface, old_percent, new_percent, delta_percent,
               remaining_percent, resets_at, COALESCE(device_id, ''), COALESCE(device_name, ''), synced_at, project
        FROM usage_events
        \(whereSQL)
        ORDER BY timestamp DESC, id DESC
        LIMIT \(max(1, limit))
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        for (idx, val) in bindValues.enumerated() {
            bindText(stmt, Int32(idx + 1), val)
        }

        return readUsageEvents(stmt)
    }

    private func readUsageEvents(_ stmt: OpaquePointer?) -> [UsageEvent] {
        var out: [UsageEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(UsageEvent(
                id: sqlite3_column_int64(stmt, 0),
                eventUid: colText(stmt, 1) ?? "",
                timestamp: colText(stmt, 2) ?? "",
                timeDisplay: colText(stmt, 3) ?? "",
                provider: colText(stmt, 4) ?? "",
                accountId: colText(stmt, 5) ?? "",
                accountLabel: colText(stmt, 6) ?? "",
                model: colText(stmt, 7) ?? "",
                effort: colText(stmt, 8) ?? "Standard",
                scope: colText(stmt, 9) ?? "",
                conversationId: colText(stmt, 10),
                conversationTitle: colText(stmt, 11),
                promptContent: colText(stmt, 12),
                surface: colText(stmt, 13) ?? "Unknown",
                oldPercent: sqlite3_column_double(stmt, 14),
                newPercent: sqlite3_column_double(stmt, 15),
                deltaPercent: sqlite3_column_double(stmt, 16),
                remainingPercent: sqlite3_column_double(stmt, 17),
                resetsAt: colText(stmt, 18),
                deviceId: colText(stmt, 19) ?? "",
                deviceName: colText(stmt, 20) ?? "",
                syncedAt: colText(stmt, 21),
                project: colText(stmt, 22)
            ))
        }
        return out
    }

    // MARK: - Cross-Device Sync Helpers

    func unsyncedEvents(limit: Int = 500) -> [UsageEvent] {
        guard let db else { return [] }
        let sql = """
        SELECT id, COALESCE(event_uid, ''), timestamp, time_display, provider, account_id, account_label,
               model, effort, scope, conversation_id, conversation_title,
               prompt_content, surface, old_percent, new_percent, delta_percent,
               remaining_percent, resets_at, COALESCE(device_id, ''), COALESCE(device_name, ''), synced_at, project
        FROM usage_events
        WHERE synced_at IS NULL
          AND event_uid IS NOT NULL AND event_uid != ''
          AND (device_id = ?1 OR device_id = '')
        ORDER BY timestamp ASC, id ASC
        LIMIT ?2
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, localDeviceId)
        sqlite3_bind_int64(stmt, 2, Int64(max(1, limit)))
        return readUsageEvents(stmt)
    }

    func markSynced(eventUids: [String]) {
        guard let db, !eventUids.isEmpty else { return }
        let nowIso = ISO8601DateFormatter().string(from: Date())
        sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil)
        let sql = "UPDATE usage_events SET synced_at = ?1 WHERE event_uid = ?2"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for uid in eventUids {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, nowIso)
                bindText(stmt, 2, uid)
                _ = sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// A line for an event that already exists carries a later correction: the real title, project or prompt.
    @discardableResult
    func insertRemoteEvent(_ ev: SyncEventPayload) -> Bool {
        guard let db, !ev.event_uid.isEmpty else { return false }
        let nowIso = ISO8601DateFormatter().string(from: Date())
        let sql = """
        INSERT INTO usage_events (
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
           OR COALESCE(excluded.project, project, '') != COALESCE(project, '')
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, ev.event_uid)
        bindText(stmt, 2, ev.timestamp)
        bindText(stmt, 3, ev.time_display)
        bindText(stmt, 4, ev.provider)
        bindText(stmt, 5, ev.account_id)
        bindText(stmt, 6, ev.account_label)
        bindText(stmt, 7, ev.model)
        bindText(stmt, 8, ev.effort)
        bindText(stmt, 9, ev.scope)
        bindText(stmt, 10, ev.conversation_id)
        bindText(stmt, 11, ev.conversation_title)
        bindText(stmt, 12, ev.prompt_content)
        bindText(stmt, 13, ev.surface)
        sqlite3_bind_double(stmt, 14, round2(ev.old_percent))
        sqlite3_bind_double(stmt, 15, round2(ev.new_percent))
        sqlite3_bind_double(stmt, 16, round2(ev.delta_percent))
        sqlite3_bind_double(stmt, 17, round2(ev.remaining_percent))
        bindText(stmt, 18, ev.resets_at)
        bindText(stmt, 19, ev.device_id)
        bindText(stmt, 20, ev.device_name)
        bindText(stmt, 21, nowIso)
        bindText(stmt, 22, ev.project)

        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }

    func getSyncState(_ key: String) -> String? {
        guard let db else { return nil }
        let sql = "SELECT value FROM sync_state WHERE key = ?1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return colText(stmt, 0)
        }
        return nil
    }

    func setSyncState(_ key: String, _ value: String?) {
        guard let db else { return }
        if let value {
            let sql = """
            INSERT INTO sync_state (key, value) VALUES (?1, ?2)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            _ = sqlite3_step(stmt)
        } else {
            let sql = "DELETE FROM sync_state WHERE key = ?1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            _ = sqlite3_step(stmt)
        }
    }

    /// How many events `pruneOldEvents` would delete.
    func countEvents(olderThanDays: Int) -> Int {
        guard let db, olderThanDays > 0 else { return 0 }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(olderThanDays) * 86400.0))
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM usage_events WHERE timestamp < ?1", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, cutoff)
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    @discardableResult
    func pruneOldEvents(olderThanDays: Int) -> Int {
        guard let db, olderThanDays > 0 else { return 0 }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(olderThanDays) * 86400.0))
        let sql = "DELETE FROM usage_events WHERE timestamp < ?1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, cutoff)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
        let deleted = Int(sqlite3_changes(db))
        if deleted > 0 {
            reloadCache()
        }
        return deleted
    }

    func clearEvents() {
        guard let db else { return }
        sqlite3_exec(db, "DELETE FROM usage_events", nil, nil, nil)
        events = []
    }

    func countRecentEvents(provider: String, accountId: String, hours: Int) -> Int {
        guard let db else { return 0 }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(hours) * 3600.0))
        let sql = "SELECT COUNT(*) FROM usage_events WHERE provider = ?1 AND account_id = ?2 AND timestamp >= ?3"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, provider)
        bindText(stmt, 2, accountId)
        bindText(stmt, 3, cutoff)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return max(0, Int(sqlite3_column_int64(stmt, 0)))
        }
        return 0
    }

    func countProviderEvents(provider: String, hours: Int) -> Int {
        guard let db else { return 0 }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(hours) * 3600.0))
        let sql = "SELECT COUNT(*) FROM usage_events WHERE provider = ?1 AND timestamp >= ?2"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, provider)
        bindText(stmt, 2, cutoff)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return max(0, Int(sqlite3_column_int64(stmt, 0)))
        }
        return 0
    }

    func topModelsRecent(hours: Int, limit: Int) -> [(String, String, Int)] {
        guard let db else { return [] }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(hours) * 3600.0))
        let sql = """
        SELECT provider, model, COUNT(*) AS cnt
        FROM usage_events
        WHERE timestamp >= ?1
        GROUP BY provider, model
        ORDER BY cnt DESC
        LIMIT ?2
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, cutoff)
        sqlite3_bind_int64(stmt, 2, Int64(max(1, limit)))
        var out: [(String, String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let prov = colText(stmt, 0) ?? ""
            let model = colText(stmt, 1) ?? ""
            let cnt = max(0, Int(sqlite3_column_int64(stmt, 2)))
            if !model.isEmpty {
                out.append((prov, model, cnt))
            }
        }
        return out
    }

    func surfaceBreakdownRecent(hours: Int) -> [(String, Int)] {
        guard let db else { return [] }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(hours) * 3600.0))
        let sql = """
        SELECT surface, COUNT(*) AS cnt
        FROM usage_events
        WHERE timestamp >= ?1
        GROUP BY surface
        ORDER BY cnt DESC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, cutoff)
        var out: [(String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let surf = colText(stmt, 0) ?? "Unknown"
            let cnt = max(0, Int(sqlite3_column_int64(stmt, 1)))
            out.append((surf, cnt))
        }
        return out
    }

    @discardableResult
    func exportCSV() -> URL? {
        let allEvents = queryEvents(provider: nil, accountId: nil, limit: 5000)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        let fileURL = dataDir.appendingPathComponent("usage_export_\(df.string(from: Date())).csv")

        var csv = "\u{FEFF}Time,Provider,Account,Model,Effort,Scope,Surface,Old%,New%,Delta%,Remaining%,ConversationID,ConversationTitle,PromptContent,ResetsAt\n"
        for e in allEvents {
            let row = [
                csvEscape(e.timeDisplay),
                csvEscape(e.provider),
                csvEscape(e.accountLabel),
                csvEscape(e.model),
                csvEscape(e.effort),
                csvEscape(e.scope),
                csvEscape(e.surface),
                fmt2(e.oldPercent),
                fmt2(e.newPercent),
                fmtDelta2(e.deltaPercent),
                fmt2(e.remainingPercent),
                csvEscape(e.conversationId ?? ""),
                csvEscape(e.conversationTitle ?? ""),
                csvEscape(e.promptContent ?? ""),
                csvEscape(e.resetsAt ?? "")
            ].joined(separator: ",")
            csv.append(row)
            csv.append("\n")
        }

        do {
            try csv.write(to: fileURL, atomically: true, encoding: .utf8)
            return fileURL
        } catch {
            return nil
        }
    }

    func openDBFolder() {
        NSWorkspace.shared.open(dataDir)
    }

    // MARK: - Helpers

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            value.withCString { cStr in
                sqlite3_bind_text(stmt, index, cStr, -1, SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func colText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func truncate(_ s: String, maxChars: Int) -> String? {
        let cleaned = s
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxChars { return cleaned }
        return String(cleaned.prefix(maxChars)) + "…"
    }

    private func csvEscape(_ s: String) -> String {
        "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}
