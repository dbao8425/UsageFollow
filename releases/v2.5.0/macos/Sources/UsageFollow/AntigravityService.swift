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
    @Published var savedAccounts: [AccountRecord] = []
    @Published var manualConfigured: Bool = false

    private let db: UsageDatabase
    private var lastModelPercents: [String: Double] = [:]
    private var timer: Timer?
    private let tlsDelegate = LoopbackTLSDelegate()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        return URLSession(configuration: cfg, delegate: tlsDelegate, delegateQueue: nil)
    }()

    init(db: UsageDatabase) {
        self.db = db
        self.manualConfigured = !(Keychain.get("agyPort") ?? "").isEmpty && !(Keychain.get("agyToken") ?? "").isEmpty
        self.savedAccounts = db.listAccounts(provider: "Antigravity")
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

    func removeSavedAccount(id: String) {
        db.deleteAccount(id: id)
        savedAccounts = db.listAccounts(provider: "Antigravity")
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        error = nil

        let manualPort = Keychain.get("agyPort")
        let manualToken = Keychain.get("agyToken")

        Task.detached { [weak self] in
            guard let self else { return }
            let result = await self.fetchStatus(manualPort: manualPort, manualToken: manualToken)
            await MainActor.run {
                self.loading = false
                switch result {
                case .success(let (planInfo, quotas)):
                    let acctId: String
                    if let email = planInfo?.email, !email.isEmpty {
                        acctId = "agy:\(email)"
                    } else {
                        acctId = "agy:local"
                    }
                    let acctLabel = planInfo?.email ?? planInfo?.planName ?? "Antigravity"

                    self.db.upsertAccount(AccountRecord(
                        id: acctId,
                        provider: "Antigravity",
                        label: acctLabel,
                        email: planInfo?.email,
                        orgId: nil,
                        enabled: true,
                        createdAt: ISO8601DateFormatter().string(from: Date())
                    ))
                    self.savedAccounts = self.db.listAccounts(provider: "Antigravity")

                    let changedQuotas = quotas.filter { q in
                        guard let prev = self.lastModelPercents[q.label] else { return false }
                        return abs(round2(q.usedPercent - prev)) >= 0.05
                    }
                    let surface = changedQuotas.isEmpty ? "Antigravity IDE/App" : SurfaceDetector.detectSurface(for: "Antigravity")
                    let meta = changedQuotas.isEmpty ? nil : Self.readLatestBrainMetadata()

                    for q in quotas {
                        if let prev = self.lastModelPercents[q.label], abs(round2(q.usedPercent - prev)) >= 0.05 {
                            self.db.recordEvent(NewUsageEvent(
                                provider: "Antigravity",
                                accountId: acctId,
                                accountLabel: acctLabel,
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
                    self.plan = planInfo
                    self.models = quotas
                    self.lastUpdated = Date()
                    self.error = nil
                case .failure(let err):
                    self.connected = false
                    self.error = err.localizedDescription
                }
            }
        }
    }

    private nonisolated func fetchStatus(manualPort: String?, manualToken: String?) async -> Result<(AntigravityPlanInfo?, [AntigravityModelQuota]), Error> {
        // 1. Try manual override first if configured
        if let portStr = manualPort, let port = Int(portStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           let token = manualToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for scheme in ["https", "http"] {
                if let json = try? await callGetUserStatus(scheme: scheme, port: port, token: token) {
                    return parseStatus(json)
                }
            }
        }

        // 2. Auto-discover running Antigravity language_server processes
        let discovered = discoverServers()
        if discovered.isEmpty {
            return .failure(NSError(domain: "Antigravity", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Không phát hiện Antigravity đang chạy. Hãy mở Antigravity IDE/App rồi bấm Làm mới."
            ]))
        }

        var lastError: Error = NSError(domain: "Antigravity", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Không kết nối được tới cổng cục bộ của Antigravity."
        ])

        for srv in discovered {
            for port in srv.ports {
                for scheme in ["https", "http"] {
                    do {
                        let json = try await callGetUserStatus(scheme: scheme, port: port, token: srv.csrfToken)
                        return parseStatus(json)
                    } catch {
                        lastError = error
                    }
                }
            }
        }
        return .failure(lastError)
    }

    private nonisolated func callGetUserStatus(scheme: String, port: Int, token: String) async throws -> [String: Any] {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/GetUserStatus") else {
            throw NSError(domain: "Antigravity", code: 3, userInfo: [NSLocalizedDescriptionKey: "URL không hợp lệ"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        req.httpBody = #"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#.data(using: .utf8)

        let sess = await MainActor.run { self.session }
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
            guard let token = extractFlag(cmd, "--csrf_token") else { continue }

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
