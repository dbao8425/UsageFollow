import AppKit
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
}

struct UsageEvent: Identifiable, Equatable, Sendable {
    let id: Int64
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
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS usage_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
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
            resets_at TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_events_provider_id ON usage_events(provider, id DESC);
        CREATE INDEX IF NOT EXISTS idx_events_account_id ON usage_events(account_id, id DESC);
        CREATE INDEX IF NOT EXISTS idx_events_model ON usage_events(model);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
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
            sql = "SELECT id, provider, label, email, org_id, enabled, created_at FROM accounts WHERE provider = ?1 ORDER BY created_at ASC"
        } else {
            sql = "SELECT id, provider, label, email, org_id, enabled, created_at FROM accounts ORDER BY provider ASC, created_at ASC"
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
                createdAt: createdAt
            ))
        }
        return out
    }

    @discardableResult
    func upsertAccount(_ acct: AccountRecord) -> Bool {
        guard let db else { return false }
        let sql = """
        INSERT INTO accounts (id, provider, label, email, org_id, enabled, created_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        ON CONFLICT(id) DO UPDATE SET
            label = excluded.label,
            email = COALESCE(excluded.email, accounts.email),
            org_id = COALESCE(excluded.org_id, accounts.org_id),
            enabled = excluded.enabled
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

        let ok = sqlite3_step(stmt) == SQLITE_DONE
        if ok {
            accounts = listAccounts(provider: nil)
        }
        return ok
    }

    func updateAccountMeta(id: String, email: String?, orgId: String?) {
        guard let db else { return }
        let sql = "UPDATE accounts SET email = COALESCE(?2, email), org_id = COALESCE(?3, org_id) WHERE id = ?1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, id)
        bindText(stmt, 2, email)
        bindText(stmt, 3, orgId)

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

        let sql = """
        INSERT INTO usage_events (
            timestamp, time_display, provider, account_id, account_label,
            model, effort, scope, conversation_id, conversation_title,
            prompt_content, surface, old_percent, new_percent, delta_percent,
            remaining_percent, resets_at
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, timestamp)
        bindText(stmt, 2, timeDisplay)
        bindText(stmt, 3, ev.provider)
        bindText(stmt, 4, ev.accountId)
        bindText(stmt, 5, ev.accountLabel)
        bindText(stmt, 6, ev.model)
        bindText(stmt, 7, ev.effort)
        bindText(stmt, 8, ev.scope)
        bindText(stmt, 9, ev.conversationId)
        bindText(stmt, 10, titleClean)
        bindText(stmt, 11, promptClean)
        bindText(stmt, 12, ev.surface)
        sqlite3_bind_double(stmt, 13, oldP)
        sqlite3_bind_double(stmt, 14, newP)
        sqlite3_bind_double(stmt, 15, delta)
        sqlite3_bind_double(stmt, 16, remP)
        bindText(stmt, 17, ev.resetsAt)

        let ok = sqlite3_step(stmt) == SQLITE_DONE
        if ok {
            events = queryEvents(provider: nil, accountId: nil, limit: 300)
        }
        return ok
    }

    func queryEvents(provider: String? = nil, accountId: String? = nil, limit: Int = 200) -> [UsageEvent] {
        guard let db else { return [] }
        var clauses: [String] = []
        if provider != nil { clauses.append("provider = ?1") }
        if accountId != nil { clauses.append(provider != nil ? "account_id = ?2" : "account_id = ?1") }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        let sql = """
        SELECT id, timestamp, time_display, provider, account_id, account_label,
               model, effort, scope, conversation_id, conversation_title,
               prompt_content, surface, old_percent, new_percent, delta_percent,
               remaining_percent, resets_at
        FROM usage_events
        \(whereSQL)
        ORDER BY id DESC
        LIMIT \(max(1, limit))
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        switch (provider, accountId) {
        case let (p?, a?):
            bindText(stmt, 1, p)
            bindText(stmt, 2, a)
        case let (p?, nil):
            bindText(stmt, 1, p)
        case let (nil, a?):
            bindText(stmt, 1, a)
        case (nil, nil):
            break
        }

        var out: [UsageEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(UsageEvent(
                id: sqlite3_column_int64(stmt, 0),
                timestamp: colText(stmt, 1) ?? "",
                timeDisplay: colText(stmt, 2) ?? "",
                provider: colText(stmt, 3) ?? "",
                accountId: colText(stmt, 4) ?? "",
                accountLabel: colText(stmt, 5) ?? "",
                model: colText(stmt, 6) ?? "",
                effort: colText(stmt, 7) ?? "Standard",
                scope: colText(stmt, 8) ?? "",
                conversationId: colText(stmt, 9),
                conversationTitle: colText(stmt, 10),
                promptContent: colText(stmt, 11),
                surface: colText(stmt, 12) ?? "Unknown",
                oldPercent: sqlite3_column_double(stmt, 13),
                newPercent: sqlite3_column_double(stmt, 14),
                deltaPercent: sqlite3_column_double(stmt, 15),
                remainingPercent: sqlite3_column_double(stmt, 16),
                resetsAt: colText(stmt, 17)
            ))
        }
        return out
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
