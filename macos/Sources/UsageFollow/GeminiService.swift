import Foundation
import Combine

struct GeminiModelInfo: Identifiable, Sendable {
    let id: String
    let displayName: String
    let version: String?
    let inputTokenLimit: Int?
    let outputTokenLimit: Int?
}

struct GeminiAccountState: Identifiable {
    let id: String
    var label: String
    var email: String?
    var enabled: Bool
    var hasApiKey: Bool
    var verified: Bool = false
    var loading: Bool = false
    var error: String?
    var lastUpdated: Date?
    var models: [GeminiModelInfo] = []

    // v2.6.0 unified 5h & 7d rolling window metrics
    var fiveHourPercent: Double? = nil
    var fiveHourResetText: String = ""
    var sevenDayPercent: Double? = nil
    var sevenDayResetText: String = ""
    var promptCount5h: Int = 0
    var promptCount7d: Int = 0
    var promptCount24h: Int = 0
    var lastModel: String? = nil
    var lastEffort: String? = nil
    var limitWarning: String? = nil
    /// "Google AI Pro"...
    var plan: String? = nil
}

/// Manages Gemini accounts, rolling 5h/7d windows & API model checks (strictly separate quota pool from Antigravity).
@MainActor
final class GeminiService: ObservableObject {
    @Published var accounts: [GeminiAccountState] = []
    @Published var loading: Bool = false
    @Published var error: String?
    @Published var lastUpdated: Date?

    private let db: UsageDatabase
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg)
    }()

    init(db: UsageDatabase) {
        self.db = db
        loadAccounts()
    }

    func loadAccounts() {
        let existingMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let records = db.listAccounts(provider: "Gemini")
        accounts = records.map { rec in
            let prev = existingMap[rec.id]
            let hasKey = !(Keychain.get("acct:\(rec.id):secret") ?? "").isEmpty
            let count5h = db.countRecentEvents(provider: "Gemini", accountId: rec.id, hours: 5)
            let count7d = db.countRecentEvents(provider: "Gemini", accountId: rec.id, hours: 168)
            let count24h = db.countRecentEvents(provider: "Gemini", accountId: rec.id, hours: 24)
            let latest = db.queryEvents(provider: "Gemini", accountId: rec.id, limit: 1).first

            var limitWarn = prev?.limitWarning
            if limitWarn == nil, let latest, latest.newPercent >= 99.9 {
                limitWarn = latest.promptContent ?? "Đã ghi nhận cảnh báo chạm giới hạn Google One."
            }

            return GeminiAccountState(
                id: rec.id,
                label: rec.label,
                email: rec.email,
                enabled: rec.enabled,
                hasApiKey: hasKey,
                verified: prev?.verified ?? false,
                loading: prev?.loading ?? false,
                error: prev?.error,
                lastUpdated: prev?.lastUpdated,
                models: prev?.models ?? [],
                fiveHourPercent: prev?.fiveHourPercent,
                fiveHourResetText: prev?.fiveHourResetText ?? "",
                sevenDayPercent: prev?.sevenDayPercent,
                sevenDayResetText: prev?.sevenDayResetText ?? "",
                promptCount5h: max(prev?.promptCount5h ?? 0, count5h),
                promptCount7d: max(prev?.promptCount7d ?? 0, count7d),
                promptCount24h: count24h,
                lastModel: prev?.lastModel ?? latest?.model,
                lastEffort: prev?.lastEffort ?? latest?.effort,
                limitWarning: limitWarn,
                plan: prev?.plan ?? db.getSyncState("plan:\(rec.id)")
            )
        }
    }

    func addAccount(label: String, email: String?, apiKey: String?) {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? "Gemini" : cleanLabel
        let cleanEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalEmail = (cleanEmail?.isEmpty == false) ? cleanEmail : nil
        let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)

        let id = "gemini_\(UUID().uuidString.prefix(8).lowercased())"
        if let key = cleanKey, !key.isEmpty {
            Keychain.set(key, for: "acct:\(id):secret")
        }

        db.upsertAccount(AccountRecord(
            id: id,
            provider: "Gemini",
            label: finalLabel,
            email: finalEmail,
            orgId: nil,
            enabled: true,
            createdAt: ISO8601DateFormatter().string(from: Date())
        ))
        error = nil
        loadAccounts()
        refresh()
    }

    func removeAccount(id: String) {
        db.deleteAccount(id: id)
        loadAccounts()
    }

    func toggleAccount(id: String, enabled: Bool) {
        db.setAccountEnabled(id: id, enabled: enabled)
        loadAccounts()
        if enabled {
            refresh()
        }
    }

    func refresh() {
        guard !loading else { return }
        loadAccounts()

        let targets = accounts.filter { $0.enabled && $0.hasApiKey }
        guard !targets.isEmpty else { return }

        loading = true
        error = nil

        for idx in accounts.indices where accounts[idx].enabled && accounts[idx].hasApiKey {
            accounts[idx].loading = true
            accounts[idx].error = nil
        }

        Task {
            defer { loading = false }

            for target in targets {
                guard let key = Keychain.get("acct:\(target.id):secret"), !key.isEmpty else {
                    updateAccount(id: target.id) { acct in
                        acct.loading = false
                        acct.hasApiKey = false
                        acct.verified = false
                    }
                    continue
                }

                do {
                    let models = try await fetchGeminiModels(apiKey: key)
                    updateAccount(id: target.id) { acct in
                        acct.loading = false
                        acct.verified = true
                        acct.models = models
                        acct.error = nil
                        acct.lastUpdated = Date()
                    }
                    self.lastUpdated = Date()
                } catch {
                    updateAccount(id: target.id) { acct in
                        acct.loading = false
                        acct.verified = false
                        acct.error = error.localizedDescription
                    }
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func ingestWebEvent(
        accountEmail: String? = nil,
        accountLabel: String? = nil,
        model: String = "Gemini Web",
        effort: String = "Auto",
        scope: String = "Google One / Web",
        conversationId: String? = nil,
        conversationTitle: String? = nil,
        promptContent: String? = nil,
        surface: String? = nil,
        limitHit: Bool = false,
        limitMessage: String? = nil,
        fiveHourPercent: Double? = nil,
        fiveHourResetAt: String? = nil,
        fiveHourResetText: String? = nil,
        sevenDayPercent: Double? = nil,
        sevenDayResetAt: String? = nil,
        sevenDayResetText: String? = nil,
        promptCount5h: Int? = nil,
        promptCount7d: Int? = nil,
        plan: String? = nil,
        limitsComplete: Bool = false
    ) {
        let emailClean = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedEmail = (emailClean?.isEmpty == false) ? emailClean : nil

        let accountId: String
        if let e = resolvedEmail {
            accountId = "gemini:\(e.lowercased())"
        } else {
            accountId = "gemini:web"
        }

        let labelClean = accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel: String
        if let l = labelClean, !l.isEmpty {
            resolvedLabel = l
        } else if let e = resolvedEmail {
            resolvedLabel = "Google One (\(e))"
        } else {
            resolvedLabel = "Gemini Web (Google One)"
        }

        let modelClean = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Gemini Web" : model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effortClean = effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Auto" : effort.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeClean = scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Google One / Web" : scope.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSurface = (surface?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? SurfaceDetector.detectSurface(for: "Gemini")

        db.upsertAccount(AccountRecord(
            id: accountId,
            provider: "Gemini",
            label: resolvedLabel,
            email: resolvedEmail,
            orgId: nil,
            enabled: true,
            createdAt: ISO8601DateFormatter().string(from: Date())
        ))

        let isSyncOnly = (scopeClean.caseInsensitiveCompare("Sync") == .orderedSame
            || scopeClean.caseInsensitiveCompare("UsageSync") == .orderedSame) && !limitHit

        let cleanTitle: String? = {
            guard let raw = conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            let lower = raw.lowercased()
            if lower == "cách sử dụng" || lower == "usage" || lower == "gemini" {
                return nil
            }
            return raw
        }()

        if let cid = conversationId, let t = cleanTitle {
            db.syncConversationTitle(conversationId: cid, title: t)
        }

        if !isSyncOnly {
            // Only the last percentage Google reported; a prompt alone says nothing about the limit.
            let known = fiveHourPercent ?? accounts.first { $0.id == accountId }?.fiveHourPercent ?? 0
            let newP = limitHit ? 100.0 : known
            let oldP = newP
            let effectivePrompt = limitHit ? (limitMessage ?? promptContent) : promptContent

            db.recordEvent(
                NewUsageEvent(
                    provider: "Gemini",
                    accountId: accountId,
                    accountLabel: resolvedLabel,
                    model: modelClean,
                    effort: effortClean,
                    scope: scopeClean,
                    conversationId: conversationId,
                    conversationTitle: cleanTitle,
                    promptContent: effectivePrompt,
                    surface: resolvedSurface,
                    oldPercent: oldP,
                    newPercent: newP,
                    resetsAt: fiveHourResetAt
                ),
                allowZeroDelta: true
            )
        }

        let count5hAfter = promptCount5h ?? db.countRecentEvents(provider: "Gemini", accountId: accountId, hours: 5)
        let count7dAfter = promptCount7d ?? db.countRecentEvents(provider: "Gemini", accountId: accountId, hours: 168)
        let count24hAfter = db.countRecentEvents(provider: "Gemini", accountId: accountId, hours: 24)
        let fhResetRaw = fiveHourResetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sdResetRaw = sevenDayResetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fhReset = !fhResetRaw.isEmpty ? fhResetRaw : Self.formatResetCountdown(iso: fiveHourResetAt)
        let sdReset = !sdResetRaw.isEmpty ? sdResetRaw : Self.formatResetCountdown(iso: sevenDayResetAt)

        loadAccounts()
        updateAccount(id: accountId) { acct in
            acct.label = resolvedLabel
            if let resolvedEmail { acct.email = resolvedEmail }
            if let fiveHourPercent { acct.fiveHourPercent = min(max(fiveHourPercent, 0.0), 100.0) }
            else if limitsComplete { acct.fiveHourPercent = nil }
            if !fhReset.isEmpty { acct.fiveHourResetText = fhReset }
            if let sevenDayPercent { acct.sevenDayPercent = min(max(sevenDayPercent, 0.0), 100.0) }
            else if limitsComplete { acct.sevenDayPercent = nil }
            if !sdReset.isEmpty { acct.sevenDayResetText = sdReset }
            if let plan, !plan.isEmpty {
                acct.plan = plan
                self.db.setSyncState("plan:\(accountId)", plan)
            }
            acct.promptCount5h = count5hAfter
            acct.promptCount7d = count7dAfter
            acct.promptCount24h = count24hAfter
            if !isSyncOnly {
                acct.lastModel = modelClean
                acct.lastEffort = effortClean
            }
            if limitHit {
                acct.limitWarning = limitMessage ?? "Đã đạt giới hạn gói Google One / Gemini."
            }
            acct.lastUpdated = Date()
        }
        lastUpdated = Date()
    }

    func logManualSession(
        accountId: String?,
        model: String,
        effort: String,
        title: String?,
        prompt: String?,
        surface: String? = nil
    ) {
        let acct = accounts.first(where: { $0.id == accountId }) ?? accounts.first
        ingestWebEvent(
            accountEmail: acct?.email,
            accountLabel: acct?.label ?? "Gemini",
            model: model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Gemini 2.5 Pro" : model,
            effort: effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Standard" : effort,
            scope: "Gemini · Phiên thủ công",
            conversationTitle: title,
            promptContent: prompt,
            surface: surface
        )
    }

    private func updateAccount(id: String, _ mutate: (inout GeminiAccountState) -> Void) {
        if let idx = accounts.firstIndex(where: { $0.id == id }) {
            mutate(&accounts[idx])
        }
    }

    private static func formatResetCountdown(iso: String?) -> String {
        guard let iso, !iso.isEmpty else { return "" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = f.date(from: iso)
        if date == nil {
            f.formatOptions = [.withInternetDateTime]
            date = f.date(from: iso)
        }
        guard let d = date else { return "" }
        let secs = Int(d.timeIntervalSinceNow)
        if secs <= 0 { return "Đã reset" }
        let h = secs / 3600
        let m = (secs % 3600) / 60
        if h >= 24 { return "Reset sau \(h / 24) ngày \(h % 24) giờ" }
        return h > 0 ? "Reset sau \(h) giờ \(m) phút" : "Reset sau \(m) phút"
    }

    private nonisolated func fetchGeminiModels(apiKey: String) async throws -> [GeminiModelInfo] {
        var comps = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models")!
        comps.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = comps.url else {
            throw NSError(domain: "Gemini", code: 1, userInfo: [NSLocalizedDescriptionKey: "URL Gemini API không hợp lệ"])
        }

        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let sess = await MainActor.run { self.session }
        let (data, resp) = try await sess.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Gemini", code: code, userInfo: [NSLocalizedDescriptionKey: "Gemini API HTTP \(code)"])
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawModels = root["models"] as? [[String: Any]]
        else {
            throw NSError(domain: "Gemini", code: 2, userInfo: [NSLocalizedDescriptionKey: "Phản hồi Gemini API không hợp lệ"])
        }

        var list: [GeminiModelInfo] = []
        for item in rawModels {
            guard let fullName = item["name"] as? String else { continue }
            let shortId = fullName.replacingOccurrences(of: "models/", with: "")
            guard shortId.lowercased().contains("gemini") else { continue }
            let methods = item["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { continue }

            let displayName = (item["displayName"] as? String) ?? Self.formatModelName(shortId)
            let version = item["version"] as? String
            let inLim = item["inputTokenLimit"] as? Int
            let outLim = item["outputTokenLimit"] as? Int
            list.append(GeminiModelInfo(
                id: shortId,
                displayName: displayName,
                version: version,
                inputTokenLimit: inLim,
                outputTokenLimit: outLim
            ))
        }

        return list.sorted { a, b in
            a.displayName > b.displayName
        }
    }

    private nonisolated static func formatModelName(_ rawId: String) -> String {
        rawId
            .split(separator: "-")
            .map { part in
                let s = String(part)
                if s.first?.isNumber == true { return s }
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            .joined(separator: " ")
    }
}
