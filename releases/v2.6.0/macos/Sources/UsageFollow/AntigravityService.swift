import Foundation
import Combine

struct AntigravityModelQuota: Identifiable, Sendable {
    let id: String
    let label: String
    let effort: String
    let usedPercent: Double
    let remainingPercent: Double
    let resetsAt: String?
    let resetDate: Date?
}

struct AntigravityPlanInfo: Sendable {
    let email: String?
    let planName: String?
    let availableCredits: Int?
    let monthlyCredits: Int?
}

struct AntigravityConversationSummary: Identifiable, Sendable {
    let id: String
    let title: String
    let model: String?
}

private final class LoopbackTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.host == "127.0.0.1",
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

@MainActor
final class AntigravityService: ObservableObject {
    @Published var connected = false
    @Published var loading = false
    @Published var error: String?
    @Published var lastUpdated: Date?
    @Published var plan: AntigravityPlanInfo?
    @Published var models: [AntigravityModelQuota] = []
    @Published var recentConversations: [AntigravityConversationSummary] = []
    @Published var savedAccounts: [AccountRecord] = []
    @Published var manualConfigured: Bool = false
    @Published var connectionMode: String?
    @Published var turnCount5h: Int = 0
    @Published var turnCount7d: Int = 0

    private let db: UsageDatabase
    private var lastModelPercents: [String: Double] = [:]
    private var timer: Timer?
    private let tlsDelegate = LoopbackTLSDelegate()
    private lazy var loopbackSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        return URLSession(configuration: cfg, delegate: tlsDelegate, delegateQueue: nil)
    }()
    private let cloudSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg)
    }()

    init(db: UsageDatabase) {
        self.db = db
        self.manualConfigured = !(Keychain.get("agyPort") ?? "").isEmpty && !(Keychain.get("agyToken") ?? "").isEmpty
        self.savedAccounts = db.listAccounts(provider: "Antigravity")
        self.turnCount5h = db.countProviderEvents(provider: "Antigravity", hours: 5)
        self.turnCount7d = db.countProviderEvents(provider: "Antigravity", hours: 168)
    }

    var maxUsedPercent: Double? {
        models.map(\.usedPercent).max()
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func saveManualConfig(port: String, token: String) {
        let p = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !t.isEmpty else { return }
        Keychain.set(p, for: "agyPort")
        Keychain.set(t, for: "agyToken")
        manualConfigured = true
        error = nil
        refresh()
    }

    func clearManualConfig() {
        Keychain.delete("agyPort")
        Keychain.delete("agyToken")
        manualConfigured = false
        error = nil
        refresh()
    }

    func addCloudAccountToken(label: String, accessToken: String) {
        var cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanToken.lowercased().hasPrefix("bearer ") {
            cleanToken = String(cleanToken.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleanToken.isEmpty else {
            error = "Vui lòng nhập Google OAuth Access Token hợp lệ."
            return
        }

        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? "Antigravity Cloud" : cleanLabel
        let id = "agy_cloud:\(Int(Date().timeIntervalSince1970))"

        Keychain.set(cleanToken, for: "acct:\(id):secret")
        db.upsertAccount(AccountRecord(
            id: id,
            provider: "Antigravity",
            label: finalLabel,
            email: nil,
            orgId: nil,
            enabled: true,
            createdAt: ISO8601DateFormatter().string(from: Date())
        ))
        savedAccounts = db.listAccounts(provider: "Antigravity")
        error = nil
        refresh()
    }

    func importGcloudToken(label: String = "") {
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Antigravity Cloud (gcloud)"
            : label.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached { [weak self] in
            let tokenResult = Self.readGcloudAccessToken()
            await MainActor.run {
                guard let self else { return }
                switch tokenResult {
                case .success(let token):
                    self.addCloudAccountToken(label: targetLabel, accessToken: token)
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    func toggleAccount(id: String, enabled: Bool) {
        db.setAccountEnabled(id: id, enabled: enabled)
        savedAccounts = db.listAccounts(provider: "Antigravity")
        if enabled {
            refresh()
        }
    }

    func removeAccount(id: String) {
        db.deleteAccount(id: id)
        savedAccounts = db.listAccounts(provider: "Antigravity")
        refresh()
    }

    func removeSavedAccount(id: String) {
        removeAccount(id: id)
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        error = nil

        turnCount5h = db.countProviderEvents(provider: "Antigravity", hours: 5)
        turnCount7d = db.countProviderEvents(provider: "Antigravity", hours: 168)

        let manualPort = Keychain.get("agyPort")
        let manualToken = Keychain.get("agyToken")

        let allAccounts = db.listAccounts(provider: "Antigravity")
        savedAccounts = allAccounts
        let cloudAccounts: [(AccountRecord, String)] = allAccounts
            .filter { $0.enabled && $0.id.hasPrefix("agy_cloud:") }
            .compactMap { acct in
                guard let tok = Keychain.get("acct:\(acct.id):secret"), !tok.isEmpty else { return nil }
                return (acct, tok)
            }

        Task.detached { [weak self] in
            guard let self else { return }

            let localRes = await self.fetchLocalStatus(manualPort: manualPort, manualToken: manualToken)

            var cloudResults: [(AccountRecord, AntigravityPlanInfo?, [AntigravityModelQuota])] = []
            var cloudLastError: Error?
            for (acct, tok) in cloudAccounts {
                do {
                    let (cPlan, cModels) = try await self.fetchCloudStatus(accessToken: tok, fallbackLabel: acct.label)
                    cloudResults.append((acct, cPlan, cModels))
                } catch {
                    cloudLastError = error
                }
            }

            await MainActor.run {
                self.loading = false

                var mergedPlan: AntigravityPlanInfo?
                var mergedModels: [AntigravityModelQuota] = []
                var seenLabels = Set<String>()
                var convs: [AntigravityConversationSummary] = []
                var modes: [String] = []
                var primaryAcctId = "agy:local"
                var primaryAcctLabel = "Antigravity"

                if case .success(let local) = localRes {
                    mergedPlan = local.plan
                    convs = local.conversations
                    modes.append(local.mode)
                    if let email = local.plan?.email, !email.isEmpty {
                        primaryAcctId = "agy:\(email)"
                        primaryAcctLabel = email
                    } else if let pn = local.plan?.planName, !pn.isEmpty {
                        primaryAcctLabel = pn
                    }

                    self.db.upsertAccount(AccountRecord(
                        id: primaryAcctId,
                        provider: "Antigravity",
                        label: primaryAcctLabel,
                        email: local.plan?.email,
                        orgId: nil,
                        enabled: true,
                        createdAt: ISO8601DateFormatter().string(from: Date())
                    ))

                    for q in local.quotas where seenLabels.insert(q.label).inserted {
                        mergedModels.append(q)
                    }
                }

                if !cloudResults.isEmpty {
                    modes.append("Cloud OAuth")
                    for (acct, cPlan, cModels) in cloudResults {
                        if mergedPlan == nil {
                            mergedPlan = cPlan
                            primaryAcctId = acct.id
                            primaryAcctLabel = cPlan?.email ?? acct.label
                        }
                        if let email = cPlan?.email, !email.isEmpty {
                            self.db.updateAccountMeta(id: acct.id, email: email, orgId: nil)
                        }
                        for q in cModels where seenLabels.insert(q.label).inserted {
                            mergedModels.append(q)
                        }
                    }
                }

                self.savedAccounts = self.db.listAccounts(provider: "Antigravity")

                if !modes.isEmpty {
                    let changedQuotas = mergedModels.filter { q in
                        guard let prev = self.lastModelPercents[q.label] else { return false }
                        return abs(round2(q.usedPercent - prev)) >= 0.05
                    }
                    let surface = changedQuotas.isEmpty ? "Antigravity IDE/App" : SurfaceDetector.detectSurface(for: "Antigravity")
                    let meta = changedQuotas.isEmpty ? nil : Self.readLatestBrainMetadata()

                    for q in mergedModels {
                        if let prev = self.lastModelPercents[q.label], abs(round2(q.usedPercent - prev)) >= 0.05 {
                            self.db.recordEvent(NewUsageEvent(
                                provider: "Antigravity",
                                accountId: primaryAcctId,
                                accountLabel: primaryAcctLabel,
                                model: q.label,
                                effort: q.effort,
                                scope: "AGY · \(q.label)",
                                conversationId: meta?.conversationId,
                                conversationTitle: meta?.title,
                                promptContent: meta?.prompt,
                                surface: surface,
                                oldPercent: prev,
                                newPercent: q.usedPercent,
                                resetsAt: q.resetsAt
                            ))
                        }
                        self.lastModelPercents[q.label] = q.usedPercent
                    }

                    self.connected = true
                    self.plan = mergedPlan
                    self.models = mergedModels
                    self.recentConversations = convs
                    self.connectionMode = modes.joined(separator: " + ")
                    self.lastUpdated = Date()
                    self.error = nil
                    self.turnCount5h = self.db.countProviderEvents(provider: "Antigravity", hours: 5)
                    self.turnCount7d = self.db.countProviderEvents(provider: "Antigravity", hours: 168)
                } else {
                    self.connected = false
                    self.connectionMode = nil
                    if let cErr = cloudLastError {
                        self.error = cErr.localizedDescription
                    } else if case .failure(let lErr) = localRes {
                        self.error = lErr.localizedDescription
                    }
                }
            }
        }
    }

    // MARK: - Cloud Mode (cloudcode-pa.googleapis.com)

    private nonisolated func fetchCloudStatus(
        accessToken: String,
        fallbackLabel: String
    ) async throws -> (AntigravityPlanInfo?, [AntigravityModelQuota]) {
        let sess = await MainActor.run { self.cloudSession }

        var loadReq = URLRequest(url: URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!)
        loadReq.httpMethod = "POST"
        loadReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        loadReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loadReq.httpBody = #"{"metadata":{"ideType":"ANTIGRAVITY"}}"#.data(using: .utf8)

        let (loadData, loadResp) = try await sess.data(for: loadReq)
        let loadCode = (loadResp as? HTTPURLResponse)?.statusCode ?? 0
        if loadCode == 401 || loadCode == 403 {
            throw NSError(domain: "AntigravityCloud", code: loadCode, userInfo: [
                NSLocalizedDescriptionKey: "OAuth token Cloud Mode hết hạn hoặc bị từ chối (HTTP \(loadCode))."
            ])
        }
        guard (200..<300).contains(loadCode) else {
            throw NSError(domain: "AntigravityCloud", code: loadCode, userInfo: [
                NSLocalizedDescriptionKey: "Cloud Mode loadCodeAssist HTTP \(loadCode)"
            ])
        }

        let loadJson = (try? JSONSerialization.jsonObject(with: loadData) as? [String: Any]) ?? [:]
        var projectId: String?
        if let pStr = loadJson["cloudaicompanionProject"] as? String {
            projectId = pStr
        } else if let pObj = loadJson["cloudaicompanionProject"] as? [String: Any] {
            projectId = pObj["id"] as? String
        }

        let paidTier = loadJson["paidTier"] as? [String: Any]
        let curTier = loadJson["currentTier"] as? [String: Any]
        let tierName = (paidTier?["name"] as? String)
            ?? (curTier?["name"] as? String)
            ?? (paidTier?["id"] as? String)
            ?? (curTier?["id"] as? String)
            ?? "Cloud OAuth"

        let email = (loadJson["email"] as? String) ?? (loadJson["userEmail"] as? String)

        var modelsReq = URLRequest(url: URL(string: "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!)
        modelsReq.httpMethod = "POST"
        modelsReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        modelsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let projectId, !projectId.isEmpty {
            let bodyDict = ["project": projectId]
            modelsReq.httpBody = try? JSONSerialization.data(withJSONObject: bodyDict)
        } else {
            modelsReq.httpBody = "{}".data(using: .utf8)
        }

        let (modelsData, modelsResp) = try await sess.data(for: modelsReq)
        let modelsCode = (modelsResp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(modelsCode) else {
            throw NSError(domain: "AntigravityCloud", code: modelsCode, userInfo: [
                NSLocalizedDescriptionKey: "Cloud Mode fetchAvailableModels HTTP \(modelsCode)"
            ])
        }

        let modelsRoot = (try? JSONSerialization.jsonObject(with: modelsData) as? [String: Any]) ?? [:]
        var quotas: [AntigravityModelQuota] = []
        var seen = Set<String>()

        if let modelDict = modelsRoot["models"] as? [String: [String: Any]] {
            for (modelId, info) in modelDict.sorted(by: { $0.key < $1.key }) {
                guard let qi = info["quotaInfo"] as? [String: Any] else { continue }
                let label = (info["displayName"] as? String) ?? (info["label"] as? String) ?? modelId
                guard seen.insert(label).inserted else { continue }
                let remFrac = min(max((qi["remainingFraction"] as? Double) ?? 1.0, 0.0), 1.0)
                let remPct = remFrac * 100.0
                let usedPct = max(0.0, min(100.0, 100.0 - remPct))
                let resetsAt = qi["resetTime"] as? String
                quotas.append(AntigravityModelQuota(
                    id: modelId,
                    label: label,
                    effort: Self.parseEffort(from: label),
                    usedPercent: usedPct,
                    remainingPercent: remPct,
                    resetsAt: resetsAt,
                    resetDate: parseISO(resetsAt)
                ))
            }
        } else if let modelArr = modelsRoot["models"] as? [[String: Any]] {
            for info in modelArr {
                guard let qi = info["quotaInfo"] as? [String: Any] else { continue }
                let modelId = (info["model"] as? String) ?? (info["id"] as? String) ?? UUID().uuidString
                let label = (info["displayName"] as? String) ?? (info["label"] as? String) ?? modelId
                guard seen.insert(label).inserted else { continue }
                let remFrac = min(max((qi["remainingFraction"] as? Double) ?? 1.0, 0.0), 1.0)
                let remPct = remFrac * 100.0
                let usedPct = max(0.0, min(100.0, 100.0 - remPct))
                let resetsAt = qi["resetTime"] as? String
                quotas.append(AntigravityModelQuota(
                    id: modelId,
                    label: label,
                    effort: Self.parseEffort(from: label),
                    usedPercent: usedPct,
                    remainingPercent: remPct,
                    resetsAt: resetsAt,
                    resetDate: parseISO(resetsAt)
                ))
            }
        }

        let planInfo = AntigravityPlanInfo(
            email: email ?? (fallbackLabel.contains("@") ? fallbackLabel : nil),
            planName: tierName,
            availableCredits: nil,
            monthlyCredits: nil
        )
        return (planInfo, quotas)
    }

    private nonisolated static func readGcloudAccessToken() -> Result<String, Error> {
        let candidates = [
            "/opt/homebrew/bin/gcloud",
            "/usr/local/bin/gcloud",
            NSHomeDirectory() + "/google-cloud-sdk/bin/gcloud",
            "/usr/bin/gcloud"
        ]
        guard let exe = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return .failure(NSError(domain: "AntigravityCloud", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Không tìm thấy gcloud CLI. Hãy cài Google Cloud SDK hoặc dán OAuth Bearer token thủ công."
            ]))
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["auth", "print-access-token"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do {
            try p.run()
            p.waitUntilExit()
            let token = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if p.terminationStatus == 0 && !token.isEmpty {
                return .success(token)
            }
            return .failure(NSError(domain: "AntigravityCloud", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "gcloud chưa đăng nhập. Hãy chạy `gcloud auth login` rồi thử lại."
            ]))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Local IDE Discovery

    private struct LocalStatusResult {
        let plan: AntigravityPlanInfo?
        let quotas: [AntigravityModelQuota]
        let conversations: [AntigravityConversationSummary]
        let mode: String
    }

    private nonisolated func fetchLocalStatus(manualPort: String?, manualToken: String?) async -> Result<LocalStatusResult, Error> {
        if let portStr = manualPort, let port = Int(portStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           let token = manualToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let res = await tryEndpoint(port: port, token: token, mode: "Manual Port/Token") {
                return .success(res)
            }
        }

        let discovered = discoverServers()
        if discovered.isEmpty {
            return .failure(NSError(domain: "Antigravity", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Không phát hiện Antigravity đang chạy (Local IDE). Có thể dùng Cloud Mode OAuth hoặc mở Antigravity."
            ]))
        }

        for srv in discovered {
            for port in srv.ports {
                if let res = await tryEndpoint(port: port, token: srv.csrfToken, mode: "Local IDE") {
                    return .success(res)
                }
            }
        }

        return .failure(NSError(domain: "Antigravity", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Không kết nối được tới cổng cục bộ của Antigravity."
        ]))
    }

    private nonisolated func tryEndpoint(port: Int, token: String, mode: String) async -> LocalStatusResult? {
        var parsedStatus: (AntigravityPlanInfo?, [AntigravityModelQuota])?
        for scheme in ["https", "http"] {
            if let json = try? await callRPC(
                scheme: scheme,
                port: port,
                path: "/exa.language_server_pb.LanguageServerService/GetUserStatus",
                body: #"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#,
                token: token
            ), case .success(let pair) = parseStatus(json) {
                parsedStatus = pair
                break
            }
        }

        var convs: [AntigravityConversationSummary] = []
        for scheme in ["http", "https"] {
            if let json = try? await callRPC(
                scheme: scheme,
                port: port,
                path: "/product.v1.ConversationService/ListConversations",
                body: #"{"pageSize":10,"includeArchived":false}"#,
                token: token
            ) {
                convs = parseConversations(json)
                if !convs.isEmpty { break }
            }
        }

        if let (planInfo, quotas) = parsedStatus {
            return LocalStatusResult(plan: planInfo, quotas: quotas, conversations: convs, mode: mode)
        }
        if !convs.isEmpty {
            return LocalStatusResult(plan: nil, quotas: [], conversations: convs, mode: "\(mode) (ConversationService)")
        }
        return nil
    }

    private nonisolated func callRPC(scheme: String, port: Int, path: String, body: String, token: String) async throws -> [String: Any] {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(path)") else {
            throw NSError(domain: "Antigravity", code: 3, userInfo: [NSLocalizedDescriptionKey: "URL không hợp lệ"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        req.setValue(token, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = body.data(using: .utf8)

        let sess = await MainActor.run { self.loopbackSession }
        let (data, resp) = try await sess.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Antigravity", code: code, userInfo: [NSLocalizedDescriptionKey: "Antigravity HTTP \(code)"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Antigravity", code: 4, userInfo: [NSLocalizedDescriptionKey: "JSON không hợp lệ"])
        }
        return obj
    }

    private nonisolated func parseConversations(_ json: [String: Any]) -> [AntigravityConversationSummary] {
        guard let arr = json["conversations"] as? [[String: Any]] else { return [] }
        var out: [AntigravityConversationSummary] = []
        for item in arr {
            let id = (item["id"] as? String) ?? (item["conversationId"] as? String) ?? ""
            let title = (item["title"] as? String)
                ?? ((item["state"] as? [String: Any])?["summary"] as? String)
                ?? "Hội thoại Antigravity"
            let model = (item["model"] as? String)
                ?? ((item["metadata"] as? [String: Any])?["model"] as? String)
            if !id.isEmpty || !title.isEmpty {
                out.append(AntigravityConversationSummary(id: id.isEmpty ? title : id, title: title, model: model))
            }
        }
        return out
    }

    private nonisolated func parseStatus(_ json: [String: Any]) -> Result<(AntigravityPlanInfo?, [AntigravityModelQuota]), Error> {
        let userStatus = (json["userStatus"] as? [String: Any]) ?? json
        let email = userStatus["email"] as? String
        let planStatus = userStatus["planStatus"] as? [String: Any]
        let planInfoDict = planStatus?["planInfo"] as? [String: Any]
        let planName = (planInfoDict?["planName"] as? String) ?? (planInfoDict?["teamsTier"] as? String)
        let availCredits = planStatus?["availablePromptCredits"] as? Int
        let monthlyCredits = (planInfoDict?["monthlyPromptCredits"] as? Int) ?? (planStatus?["monthlyPromptCredits"] as? Int)

        let planInfo: AntigravityPlanInfo? = (email != nil || planName != nil || availCredits != nil)
            ? AntigravityPlanInfo(email: email, planName: planName, availableCredits: availCredits, monthlyCredits: monthlyCredits)
            : nil

        let configs = ((userStatus["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"] as? [[String: Any]]) ?? []
        var seen = Set<String>()
        var quotas: [AntigravityModelQuota] = []

        for item in configs {
            guard let label = item["label"] as? String,
                  let qi = item["quotaInfo"] as? [String: Any],
                  seen.insert(label).inserted
            else { continue }

            let remFrac = min(max((qi["remainingFraction"] as? Double) ?? 1.0, 0.0), 1.0)
            let remPct = remFrac * 100.0
            let usedPct = max(0.0, min(100.0, 100.0 - remPct))
            let resetsAt = qi["resetTime"] as? String
            let resetDate = parseISO(resetsAt)
            quotas.append(AntigravityModelQuota(
                id: label,
                label: label,
                effort: Self.parseEffort(from: label),
                usedPercent: usedPct,
                remainingPercent: remPct,
                resetsAt: resetsAt,
                resetDate: resetDate
            ))
        }

        return .success((planInfo, quotas))
    }

    nonisolated static func parseEffort(from label: String) -> String {
        let lower = label.lowercased()
        if lower.contains("(high)") { return "High" }
        if lower.contains("(medium)") { return "Medium" }
        if lower.contains("(low)") { return "Low" }
        if lower.contains("(minimal)") { return "Minimal" }
        return "Auto"
    }

    private nonisolated static func readLatestBrainMetadata() -> (conversationId: String, title: String?, prompt: String?)? {
        let brainURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: brainURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let latestDir = dirs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }

        guard let dir = latestDir else { return nil }
        let convId = dir.lastPathComponent

        var title: String?
        let taskURL = dir.appendingPathComponent("task.md")
        if let taskText = try? String(contentsOf: taskURL, encoding: .utf8) {
            if let firstLine = taskText.split(separator: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                title = firstLine.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
            }
        }

        var prompt: String?
        let transcriptURL = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        if let raw = try? String(contentsOf: transcriptURL, encoding: .utf8) {
            for line in raw.split(separator: "\n").reversed() {
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["role"] as? String) == "user" || (obj["type"] as? String) == "user"
                else { continue }
                if let content = obj["content"] as? String, !content.isEmpty {
                    prompt = content
                    break
                }
                if let text = obj["text"] as? String, !text.isEmpty {
                    prompt = text
                    break
                }
            }
        }

        return (convId, title, prompt)
    }

    private nonisolated func parseISO(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    private struct Discovered {
        let csrfToken: String
        let ports: [Int]
    }

    private nonisolated func discoverServers() -> [Discovered] {
        guard let psOut = runCmd("/bin/ps", ["-ax", "-o", "pid=,command="]) else { return [] }
        var servers: [Discovered] = []

        for line in psOut.split(separator: "\n") {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            guard s.contains("language_server"), s.contains("csrf_token"), s.lowercased().contains("antigravity") else {
                continue
            }
            guard let firstSpace = s.firstIndex(of: " "),
                  let pid = Int(s[..<firstSpace])
            else { continue }
            let cmd = String(s[firstSpace...])
            guard let token = extractFlag(cmd, "--csrf_token") ?? extractFlag(cmd, "--extension_server_csrf_token") else { continue }

            var ports: [Int] = []
            if let lsofOut = runCmd("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN"]) {
                for l in lsofOut.split(separator: "\n") {
                    if let range = l.range(of: "127.0.0.1:") ?? l.range(of: "*:") {
                        let rest = l[range.upperBound...]
                        let digits = rest.prefix { $0.isNumber }
                        if let p = Int(digits), !ports.contains(p) {
                            ports.append(p)
                        }
                    }
                }
            }
            if let ep = extractFlag(cmd, "--extension_server_port").flatMap(Int.init), !ports.contains(ep) {
                ports.append(ep)
            }
            if !ports.isEmpty {
                servers.append(Discovered(csrfToken: token, ports: ports))
            }
        }
        return servers
    }

    private nonisolated func extractFlag(_ cmd: String, _ flag: String) -> String? {
        guard let r = cmd.range(of: flag) else { return nil }
        var rest = cmd[r.upperBound...]
        if rest.first == "=" { rest = rest.dropFirst() }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        return trimmed.split(separator: " ").first.map(String.init)
    }

    private nonisolated func runCmd(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
