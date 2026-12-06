import Foundation
import Combine

struct UsageLimit: Decodable, Sendable {
    let utilization: Double?   // percent 0...100
    let resets_at: String?

    var percent: Double { min(max(utilization ?? 0, 0), 100) }
    var resetDate: Date? {
        guard let s = resets_at else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

struct UsageResponse: Decodable, Sendable {
    let five_hour: UsageLimit?
    let seven_day: UsageLimit?
    let seven_day_opus: UsageLimit?
    let seven_day_sonnet: UsageLimit?
}

struct ClaudeAccountState: Identifiable {
    let id: String
    var label: String
    var email: String?
    var orgId: String?
    var enabled: Bool
    var loading: Bool = false
    var error: String?
    var lastUpdated: Date?
    var usage: UsageResponse?
}

private struct ConversationSnapshot: Sendable {
    let model: String
    let effort: String
    let conversationId: String?
    let conversationTitle: String?
    let promptContent: String?
}

@MainActor
final class UsageService: ObservableObject {
    @Published var accounts: [ClaudeAccountState] = []
    @Published var loading = false
    @Published var error: String?
    @Published var lastUpdated: Date?

    private let db: UsageDatabase
    private var lastFiveHourPercent: [String: Double] = [:]
    private var lastSevenDayPercent: [String: Double] = [:]
    private var timer: Timer?

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    init(db: UsageDatabase) {
        self.db = db
        loadAccounts()
    }

    var hasAnyAccount: Bool { !accounts.isEmpty }

    var maxFiveHourPercent: Double? {
        accounts.filter(\.enabled).compactMap { $0.usage?.five_hour?.percent }.max()
    }

    var anyError: String? {
        error ?? accounts.first(where: { $0.enabled && $0.error != nil })?.error
    }

    func loadAccounts() {
        let existing = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let records = db.listAccounts(provider: "Claude")
        accounts = records.map { rec in
            let prev = existing[rec.id]
            return ClaudeAccountState(
                id: rec.id,
                label: rec.label,
                email: rec.email,
                orgId: rec.orgId,
                enabled: rec.enabled,
                loading: prev?.loading ?? false,
                error: prev?.error,
                lastUpdated: prev?.lastUpdated,
                usage: prev?.usage
            )
        }
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func addAccount(label: String, rawKey: String) {
        var k = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = k.range(of: "sessionKey=") {
            k = String(k[r.upperBound...]).components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? k
        }
        guard !k.isEmpty else {
            error = "Vui lòng nhập sessionKey hợp lệ."
            return
        }

        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? "Claude (\(accounts.count + 1))" : cleanLabel
        let id = "claude_\(UUID().uuidString.prefix(8).lowercased())"

        Keychain.set(k, for: "acct:\(id):secret")
        db.upsertAccount(AccountRecord(
            id: id,
            provider: "Claude",
            label: finalLabel,
            email: nil,
            orgId: nil,
            enabled: true,
            createdAt: ISO8601DateFormatter().string(from: Date())
        ))
        error = nil
        loadAccounts()
        refresh()
    }

    func importFromClaudeDesktop(label: String = "") {
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Claude Desktop" : label
        Task.detached {
            let result = Result { try ClaudeDesktopImport.importSessionKey() }
            await MainActor.run {
                switch result {
                case .success(let k):
                    self.addAccount(label: targetLabel, rawKey: k)
                case .failure(let e):
                    self.error = e.localizedDescription
                }
            }
        }
    }

    func importFromBrowser(label: String = "") {
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Claude Browser" : label
        Task.detached {
            let result = Result { try BrowserImport.importSessionKey() }
            await MainActor.run {
                switch result {
                case .success(let k):
                    self.addAccount(label: targetLabel, rawKey: k)
                case .failure(let e):
                    self.error = e.localizedDescription
                }
            }
        }
    }

    func removeAccount(id: String) {
        db.deleteAccount(id: id)
        lastFiveHourPercent.removeValue(forKey: id)
        lastSevenDayPercent.removeValue(forKey: id)
        loadAccounts()
    }

    func toggleAccount(id: String, enabled: Bool) {
        db.setAccountEnabled(id: id, enabled: enabled)
        loadAccounts()
        if enabled {
            refresh()
        }
    }

    func signOutAll() {
        for acct in accounts {
            db.deleteAccount(id: acct.id)
        }
        Keychain.delete("sessionKey")
        Keychain.delete("orgId")
        lastFiveHourPercent.removeAll()
        lastSevenDayPercent.removeAll()
        error = nil
        loadAccounts()
    }

    func refresh() {
        loadAccounts()
        let enabledAccounts = accounts.filter(\.enabled)
        guard !enabledAccounts.isEmpty else { return }
        guard !loading else { return }

        loading = true
        error = nil
        for idx in accounts.indices where accounts[idx].enabled {
            accounts[idx].loading = true
            accounts[idx].error = nil
        }

        Task {
            defer { loading = false }
            for acct in enabledAccounts {
                await refreshSingleAccount(acct)
            }
        }
    }

    private func refreshSingleAccount(_ acct: ClaudeAccountState) async {
        guard let key = Keychain.get("acct:\(acct.id):secret"), !key.isEmpty else {
            updateAccount(id: acct.id) {
                $0.loading = false
                $0.error = "Thiếu sessionKey trong Keychain."
            }
            return
        }

        do {
            let (org, fetchedEmail) = try await resolveOrgAndEmail(acct: acct, key: key)
            if org != acct.orgId || (fetchedEmail != nil && fetchedEmail != acct.email) {
                db.updateAccountMeta(id: acct.id, email: fetchedEmail, orgId: org)
            }

            let data = try await get("https://claude.ai/api/organizations/\(org)/usage", key)
            let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)

            await checkAndLogChanges(acct: acct, orgId: org, key: key, newUsage: decoded)

            let now = Date()
            updateAccount(id: acct.id) {
                $0.loading = false
                $0.orgId = org
                if let fetchedEmail { $0.email = fetchedEmail }
                $0.usage = decoded
                $0.lastUpdated = now
                $0.error = nil
            }
            self.lastUpdated = now
        } catch {
            updateAccount(id: acct.id) {
                $0.loading = false
                $0.error = error.localizedDescription
            }
        }
    }

    private func updateAccount(id: String, _ mutate: (inout ClaudeAccountState) -> Void) {
        if let idx = accounts.firstIndex(where: { $0.id == id }) {
            mutate(&accounts[idx])
        }
    }

    private func checkAndLogChanges(acct: ClaudeAccountState, orgId: String, key: String, newUsage: UsageResponse) async {
        var fhDeltaTriggered = false
        var sdDeltaTriggered = false

        if let fh = newUsage.five_hour, let prev = lastFiveHourPercent[acct.id] {
            if abs(round2(fh.percent - prev)) >= 0.05 {
                fhDeltaTriggered = true
            }
        }
        if let sd = newUsage.seven_day, let prev = lastSevenDayPercent[acct.id] {
            if abs(round2(sd.percent - prev)) >= 0.05 {
                sdDeltaTriggered = true
            }
        }

        var snapshot: ConversationSnapshot?
        if fhDeltaTriggered || sdDeltaTriggered {
            snapshot = await fetchLatestConversationSnapshot(orgId: orgId, key: key)
        }
        let surface = (fhDeltaTriggered || sdDeltaTriggered) ? SurfaceDetector.detectSurface(for: "Claude") : "Claude (Web/Desktop)"

        if let fh = newUsage.five_hour {
            let cur = fh.percent
            if fhDeltaTriggered, let prev = lastFiveHourPercent[acct.id] {
                let modelName = snapshot?.model ?? inferFallbackModel(newUsage: newUsage, defaultName: "Claude (5h)")
                db.recordEvent(NewUsageEvent(
                    provider: "Claude",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    model: modelName,
                    effort: snapshot?.effort ?? "Standard",
                    scope: "Claude · Phiên 5h",
                    conversationId: snapshot?.conversationId,
                    conversationTitle: snapshot?.conversationTitle,
                    promptContent: snapshot?.promptContent,
                    surface: surface,
                    oldPercent: prev,
                    newPercent: cur,
                    resetsAt: fh.resets_at
                ))
            }
            lastFiveHourPercent[acct.id] = cur
        }

        if let sd = newUsage.seven_day {
            let cur = sd.percent
            if sdDeltaTriggered, let prev = lastSevenDayPercent[acct.id] {
                let modelName = snapshot?.model ?? inferFallbackModel(newUsage: newUsage, defaultName: "Claude (7 ngày)")
                db.recordEvent(NewUsageEvent(
                    provider: "Claude",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    model: modelName,
                    effort: snapshot?.effort ?? "Standard",
                    scope: "Claude · Hàng tuần",
                    conversationId: snapshot?.conversationId,
                    conversationTitle: snapshot?.conversationTitle,
                    promptContent: snapshot?.promptContent,
                    surface: surface,
                    oldPercent: prev,
                    newPercent: cur,
                    resetsAt: sd.resets_at
                ))
            }
            lastSevenDayPercent[acct.id] = cur
        }
    }

    private func inferFallbackModel(newUsage: UsageResponse, defaultName: String) -> String {
        if let op = newUsage.seven_day_opus, op.percent > 0 { return "Claude Opus" }
        if let sn = newUsage.seven_day_sonnet, sn.percent > 0 { return "Claude Sonnet" }
        return defaultName
    }

    private func fetchLatestConversationSnapshot(orgId: String, key: String) async -> ConversationSnapshot? {
        do {
            let listData = try await get("https://claude.ai/api/organizations/\(orgId)/chat_conversations?limit=3", key)
            guard let arr = try JSONSerialization.jsonObject(with: listData) as? [[String: Any]],
                  let latest = arr.first,
                  let uuid = latest["uuid"] as? String
            else { return nil }

            let fallbackTitle = latest["name"] as? String
            let fallbackModelRaw = latest["model"] as? String

            let detailData = try await get("https://claude.ai/api/organizations/\(orgId)/chat_conversations/\(uuid)", key)
            guard let detail = try JSONSerialization.jsonObject(with: detailData) as? [String: Any] else {
                return ConversationSnapshot(
                    model: Self.formatClaudeModel(fallbackModelRaw),
                    effort: "Standard",
                    conversationId: uuid,
                    conversationTitle: fallbackTitle,
                    promptContent: nil
                )
            }

            let title = (detail["name"] as? String) ?? fallbackTitle
            let messages = detail["chat_messages"] as? [[String: Any]] ?? []
            let lastHuman = messages.last { ($0["sender"] as? String) == "human" }
            let lastAssistant = messages.last { ($0["sender"] as? String) == "assistant" }

            let promptContent = Self.extractMessageText(lastHuman)
            let rawModel = (detail["model"] as? String)
                ?? (lastAssistant?["model"] as? String)
                ?? (lastHuman?["model"] as? String)
                ?? fallbackModelRaw

            let settings = detail["settings"] as? [String: Any]
            let paprika = (settings?["paprika_mode"] as? String)?.lowercased() == "extended"
            let extendedFlag = (settings?["extended_thinking"] as? Bool) ?? (settings?["thinking"] as? Bool) ?? false
            let hasThinkingBlock = Self.hasThinkingContent(lastAssistant)
            let effort = (paprika || extendedFlag || hasThinkingBlock) ? "Extended Thinking" : "Standard"

            return ConversationSnapshot(
                model: Self.formatClaudeModel(rawModel),
                effort: effort,
                conversationId: uuid,
                conversationTitle: title,
                promptContent: promptContent
            )
        } catch {
            return nil
        }
    }

    private static func extractMessageText(_ msg: [String: Any]?) -> String? {
        guard let msg else { return nil }
        if let text = msg["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if let blocks = msg["content"] as? [[String: Any]] {
            let joined = blocks
                .filter { ($0["type"] as? String) == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }
        return nil
    }

    private static func hasThinkingContent(_ msg: [String: Any]?) -> Bool {
        guard let blocks = msg?["content"] as? [[String: Any]] else { return false }
        return blocks.contains { ($0["type"] as? String) == "thinking" }
    }

    nonisolated static func formatClaudeModel(_ raw: String?) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "Claude"
        }
        let lower = raw.lowercased()
        // Strip date suffix like -20250929 or -20250514
        let parts = lower.split(separator: "-").map(String.init).filter { part in
            !(part.count == 8 && part.allSatisfy(\.isNumber))
        }
        guard parts.first == "claude" else { return raw }

        let rest = Array(parts.dropFirst())
        // Handle e.g. claude-opus-4-5, claude-sonnet-4-5, claude-sonnet-4, claude-3-7-sonnet, claude-3-5-sonnet
        let familyKeywords = ["opus", "sonnet", "haiku"]
        if let familyIdx = rest.firstIndex(where: { familyKeywords.contains($0) }) {
            let family = rest[familyIdx].capitalized
            let numsBefore = rest[..<familyIdx].filter { $0.allSatisfy(\.isNumber) }
            let numsAfter = rest[(familyIdx + 1)...].filter { $0.allSatisfy(\.isNumber) }
            if !numsAfter.isEmpty {
                let ver = numsAfter.joined(separator: ".")
                return "Claude \(family) \(ver)"
            }
            if !numsBefore.isEmpty {
                let ver = numsBefore.joined(separator: ".")
                return "Claude \(ver) \(family)"
            }
            return "Claude \(family)"
        }
        return raw
    }

    private func resolveOrgAndEmail(acct: ClaudeAccountState, key: String) async throws -> (String, String?) {
        if let org = acct.orgId, !org.isEmpty {
            return (org, acct.email)
        }
        let data = try await get("https://claude.ai/api/organizations", key)
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let target = arr.first(where: { ($0["capabilities"] as? [String])?.contains("chat") ?? false }) ?? arr.first,
              let id = target["uuid"] as? String
        else {
            throw NSError(domain: "Usage", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy organization"])
        }

        var email = acct.email
        if email == nil {
            email = await fetchAccountEmail(key: key)
        }
        return (id, email)
    }

    private func fetchAccountEmail(key: String) async -> String? {
        guard let data = try? await get("https://claude.ai/api/auth/current_account", key),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return (obj["email_address"] as? String) ?? (obj["email"] as? String)
    }

    private func get(_ url: String, _ key: String) async throws -> Data {
        guard let u = URL(string: url) else {
            throw NSError(domain: "Usage", code: 0, userInfo: [NSLocalizedDescriptionKey: "URL không hợp lệ"])
        }
        var req = URLRequest(url: u)
        req.setValue("sessionKey=\(key)", forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 {
            throw NSError(domain: "Usage", code: code, userInfo: [NSLocalizedDescriptionKey: "Session key hết hạn hoặc bị chặn (HTTP \(code))"])
        }
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Usage", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        return data
    }
}
