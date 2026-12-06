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
}

/// Manages Gemini accounts & API model checks (strictly separate quota pool from Antigravity).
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
                models: prev?.models ?? []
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

    func logManualSession(
        accountId: String?,
        model: String,
        effort: String,
        title: String?,
        prompt: String?,
        surface: String? = nil
    ) {
        let acct = accounts.first(where: { $0.id == accountId }) ?? accounts.first
        let resolvedId = acct?.id ?? "gemini_manual"
        let resolvedLabel = acct?.label ?? "Gemini"
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalModel = cleanModel.isEmpty ? "Gemini 2.5 Pro" : cleanModel
        let cleanEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalEffort = cleanEffort.isEmpty ? "Standard" : cleanEffort
        let detectedSurface = (surface?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? SurfaceDetector.detectSurface(for: "Gemini")

        db.recordEvent(
            NewUsageEvent(
                provider: "Gemini",
                accountId: resolvedId,
                accountLabel: resolvedLabel,
                model: finalModel,
                effort: finalEffort,
                scope: "Gemini · Phiên thủ công",
                conversationId: nil,
                conversationTitle: title,
                promptContent: prompt,
                surface: detectedSurface,
                oldPercent: 0.0,
                newPercent: 0.0,
                resetsAt: nil
            ),
            allowZeroDelta: true
        )
    }

    private func updateAccount(id: String, _ mutate: (inout GeminiAccountState) -> Void) {
        if let idx = accounts.firstIndex(where: { $0.id == id }) {
            mutate(&accounts[idx])
        }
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
