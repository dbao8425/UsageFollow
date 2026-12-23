import Foundation
import Combine

struct AiStudioProject: Identifiable, Sendable, Hashable {
    let id: String
    let name: String
}

/// Tracks Google AI Studio usage independently from Antigravity & Gemini Web:
/// 1) Web Extension (`content_aistudio.js` on `aistudio.google.com`) -> prompts & visible rate limits
/// 2) Google Cloud Monitoring API (OAuth) -> real API Key / script request counts (RPD / RPM / 429)
///    for `generativelanguage.googleapis.com` per GCP project.
@MainActor
final class AiStudioService: ObservableObject {
    @Published var signedIn = false
    @Published var loggingIn = false
    @Published var loading = false
    @Published var email: String?
    @Published var projectId: String = ""
    @Published var projects: [AiStudioProject] = []
    @Published var dailyLimit: Int = 1500

    // Cloud Monitoring metrics (API Key / OCR scripts)
    @Published var requestsToday: Int = 0
    @Published var requestsLastMinute: Int = 0
    @Published var rateLimitErrorsToday: Int = 0
    @Published var lastUpdated: Date?
    @Published var error: String?
    @Published var billingRequired = false

    // Web Extension metrics (aistudio.google.com)
    @Published var webPrompts24h: Int = 0
    @Published var webRateLimitPercent: Double?
    @Published var webRpdUsed: Int?
    @Published var webRpdLimit: Int?
    @Published var webLastModel: String?

    private let db: UsageDatabase
    private var timer: Timer?
    private var lastRecordedApiRequests: Int = -1

    private static let kAccessToken = "aistudio_oauth_access"
    private static let kRefreshToken = "aistudio_oauth_refresh"
    private static let kExpiresAt = "aistudio_oauth_expires"
    private static let kEmail = "aistudio_oauth_email"
    private static let kProjectId = "aistudio_gcp_project"
    private static let kDailyLimit = "aistudio_daily_rpd_limit"

    var effectiveUsedPercent: Double {
        if !signedIn || billingRequired {
            if let webPct = webRateLimitPercent { return webPct }
            if let u = webRpdUsed, let l = webRpdLimit, l > 0 {
                return min(100.0, (Double(u) / Double(l)) * 100.0)
            }
            return 0
        }
        guard dailyLimit > 0 else { return 0 }
        return min(100.0, (Double(requestsToday) / Double(dailyLimit)) * 100.0)
    }

    var usageWebURL: URL {
        var comps = URLComponents(string: "https://aistudio.google.com/usage")!
        if let em = email?.trimmingCharacters(in: .whitespacesAndNewlines), !em.isEmpty {
            comps.queryItems = [URLQueryItem(name: "authuser", value: em)]
        }
        return comps.url ?? URL(string: "https://aistudio.google.com/usage")!
    }

    var needsEnableMonitoringAPI: Bool {
        guard let err = error else { return false }
        return err.contains("Chưa bật Cloud Monitoring API") || err.contains("SERVICE_DISABLED") || err.contains("monitoring.googleapis.com")
    }

    var enableMonitoringURL: URL? {
        let pid = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty else { return nil }
        var comps = URLComponents(string: "https://console.cloud.google.com/apis/library/monitoring.googleapis.com")
        var items = [URLQueryItem(name: "project", value: pid)]
        if let em = email?.trimmingCharacters(in: .whitespacesAndNewlines), !em.isEmpty {
            items.append(URLQueryItem(name: "authuser", value: em))
        }
        comps?.queryItems = items
        return comps?.url
    }

    init(db: UsageDatabase) {
        self.db = db
        self.email = Keychain.get(Self.kEmail)
        self.projectId = Keychain.get(Self.kProjectId) ?? ""
        if let limStr = Keychain.get(Self.kDailyLimit), let lim = Int(limStr), lim > 0 {
            self.dailyLimit = lim
        }
        self.signedIn = !(Keychain.get(Self.kRefreshToken) ?? "").isEmpty
            || !(Keychain.get(Self.kAccessToken) ?? "").isEmpty
        self.webPrompts24h = db.countProviderEvents(provider: "AI Studio", hours: 24)
    }

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func setProjectId(_ newId: String) {
        let clean = newId.trimmingCharacters(in: .whitespacesAndNewlines)
        projectId = clean
        if clean.isEmpty {
            Keychain.delete(Self.kProjectId)
        } else {
            Keychain.set(clean, for: Self.kProjectId)
        }
        lastRecordedApiRequests = -1
        refresh()
    }

    func setDailyLimit(_ newLimit: Int) {
        let clamped = max(10, newLimit)
        dailyLimit = clamped
        Keychain.set(String(clamped), for: Self.kDailyLimit)
    }

    func loginGoogleCloud() {
        guard !loggingIn else { return }
        loggingIn = true
        error = nil
        Task.detached { [weak self] in
            let result = AgyOAuth.loginViaBrowser()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loggingIn = false
                switch result {
                case .success(let tokens):
                    Keychain.set(tokens.accessToken, for: Self.kAccessToken)
                    if let rt = tokens.refreshToken, !rt.isEmpty {
                        Keychain.set(rt, for: Self.kRefreshToken)
                    }
                    Keychain.set(String(tokens.expiresAt), for: Self.kExpiresAt)
                    self.signedIn = true
                    self.error = nil
                    self.discoverProjectsAndRefresh()
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    func logoutGoogleCloud() {
        Keychain.delete(Self.kAccessToken)
        Keychain.delete(Self.kRefreshToken)
        Keychain.delete(Self.kExpiresAt)
        Keychain.delete(Self.kEmail)
        signedIn = false
        email = nil
        projects = []
        requestsToday = 0
        requestsLastMinute = 0
        rateLimitErrorsToday = 0
        error = nil
        billingRequired = false
        lastRecordedApiRequests = -1
    }

    func ingestWebEvent(
        accountEmail: String?,
        model: String?,
        effort: String?,
        scope: String?,
        conversationId: String?,
        conversationTitle: String?,
        promptContent: String?,
        surface: String?,
        usedPercent: Double?,
        rpdUsed: Int?,
        rpdLimit: Int?
    ) {
        let acctEmail = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let acctId = "aistudio:\((acctEmail?.isEmpty == false ? acctEmail! : "web").lowercased())"
        let acctLabel = (acctEmail?.isEmpty == false) ? acctEmail! : "Google AI Studio"
        let modelClean = (model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Gemini API"
        let scopeClean = (scope?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "AI Studio Web"
        let surfaceClean = (surface?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Web (AI Studio)"

        if let cid = conversationId, let t = conversationTitle, !t.isEmpty, t != promptContent {
            db.syncConversationTitle(conversationId: cid, title: t)
        }

        webLastModel = modelClean
        if let pct = usedPercent { webRateLimitPercent = pct }
        if let u = rpdUsed { webRpdUsed = u }
        if let l = rpdLimit, l > 0 {
            webRpdLimit = l
            if dailyLimit == 1500 { dailyLimit = l }
        }

        let isRateLimitSync = scopeClean.lowercased().contains("rate limit")
        if !isRateLimitSync {
            let pct = usedPercent ?? effectiveUsedPercent
            _ = db.recordEvent(
                NewUsageEvent(
                    provider: "AI Studio",
                    accountId: acctId,
                    accountLabel: acctLabel,
                    model: modelClean,
                    effort: effort ?? "Standard",
                    scope: scopeClean,
                    conversationId: conversationId,
                    conversationTitle: conversationTitle,
                    promptContent: promptContent,
                    surface: surfaceClean,
                    oldPercent: pct,
                    newPercent: pct,
                    resetsAt: nil
                ),
                allowZeroDelta: true
            )
            webPrompts24h = db.countProviderEvents(provider: "AI Studio", hours: 24)
        }
        lastUpdated = Date()
    }

    func discoverProjectsAndRefresh() {
        Task { [weak self] in
            guard let self else { return }
            guard let token = await self.validAccessToken() else { return }
            if let fetchedEmail = await Self.fetchUserEmail(accessToken: token) {
                self.email = fetchedEmail
                Keychain.set(fetchedEmail, for: Self.kEmail)
            }
            let list = await Self.fetchProjects(accessToken: token)
            self.projects = list
            if self.projectId.isEmpty, let preferred = list.first(where: { $0.id.hasPrefix("gen-lang-client-") }) ?? list.first {
                self.projectId = preferred.id
                Keychain.set(preferred.id, for: Self.kProjectId)
            }
            self.refresh()
        }
    }

    func refresh() {
        webPrompts24h = db.countProviderEvents(provider: "AI Studio", hours: 24)
        guard signedIn else { return }
        guard !loading else { return }
        loading = true
        error = nil

        Task { [weak self] in
            guard let self else { return }
            defer { self.loading = false }

            guard let token = await self.validAccessToken() else {
                self.error = "Phiên OAuth Google Cloud đã hết hạn. Vui lòng đăng nhập lại."
                return
            }

            if self.projects.isEmpty {
                let list = await Self.fetchProjects(accessToken: token)
                self.projects = list
                if self.projectId.isEmpty, let preferred = list.first(where: { $0.id.hasPrefix("gen-lang-client-") }) ?? list.first {
                    self.projectId = preferred.id
                    Keychain.set(preferred.id, for: Self.kProjectId)
                }
            }

            let pid = self.projectId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty else {
                self.error = "Chưa chọn GCP Project ID (thường có dạng gen-lang-client-...)."
                return
            }

            do {
                let stats = try await Self.fetchMonitoringStats(projectId: pid, accessToken: token)
                let prevReqs = self.lastRecordedApiRequests
                self.requestsToday = stats.requests24h
                self.requestsLastMinute = stats.requests1m
                self.rateLimitErrorsToday = stats.errors429
                self.lastUpdated = Date()
                self.billingRequired = false
                self.error = nil

                if prevReqs >= 0 && stats.requests24h > prevReqs && self.dailyLimit > 0 {
                    let oldPct = min(100.0, (Double(prevReqs) / Double(self.dailyLimit)) * 100.0)
                    let newPct = min(100.0, (Double(stats.requests24h) / Double(self.dailyLimit)) * 100.0)
                    let deltaReq = stats.requests24h - prevReqs
                    let acctId = "aistudio:gcp:\(pid)"
                    let acctLabel = self.email ?? pid
                    _ = self.db.recordEvent(
                        NewUsageEvent(
                            provider: "AI Studio",
                            accountId: acctId,
                            accountLabel: acctLabel,
                            model: "Gemini API (\(pid))",
                            effort: "API",
                            scope: "AI Studio · RPD",
                            conversationId: nil,
                            conversationTitle: "Google AI Studio API (+\(deltaReq) req)",
                            promptContent: "Project \(pid): \(stats.requests24h)/\(self.dailyLimit) RPD · \(stats.requests1m) RPM · \(stats.errors429) lỗi 429",
                            surface: "API (AI Studio)",
                            oldPercent: oldPct,
                            newPercent: newPct,
                            resetsAt: nil
                        ),
                        allowZeroDelta: deltaReq > 0
                    )
                }
                self.lastRecordedApiRequests = stats.requests24h
            } catch let nsErr as NSError where nsErr.domain == "AiStudioBilling" {
                self.billingRequired = true
                self.error = nil
            } catch {
                self.billingRequired = false
                self.error = error.localizedDescription
            }
        }
    }

    private func validAccessToken() async -> String? {
        let now = Int(Date().timeIntervalSince1970)
        if let tok = Keychain.get(Self.kAccessToken), !tok.isEmpty,
           let expStr = Keychain.get(Self.kExpiresAt), let exp = Int(expStr),
           exp > now + 120 {
            return tok
        }
        guard let rt = Keychain.get(Self.kRefreshToken), !rt.isEmpty else {
            return Keychain.get(Self.kAccessToken)
        }
        let refreshed: Result<AgyOAuthTokens, Error> = await Task.detached {
            AgyOAuth.refreshAccessToken(rt)
        }.value
        switch refreshed {
        case .success(let tokens):
            Keychain.set(tokens.accessToken, for: Self.kAccessToken)
            Keychain.set(String(tokens.expiresAt), for: Self.kExpiresAt)
            if let newRt = tokens.refreshToken, !newRt.isEmpty {
                Keychain.set(newRt, for: Self.kRefreshToken)
            }
            return tokens.accessToken
        case .failure:
            return nil
        }
    }

    private nonisolated static func fetchUserEmail(accessToken: String) async -> String? {
        guard let url = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = json["email"] as? String, !email.isEmpty else {
            return nil
        }
        return email
    }

    private nonisolated static func fetchProjects(accessToken: String) async -> [AiStudioProject] {
        guard let url = URL(string: "https://cloudresourcemanager.googleapis.com/v1/projects?filter=lifecycleState:ACTIVE") else {
            return []
        }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = json["projects"] as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { obj -> AiStudioProject? in
            guard let id = obj["projectId"] as? String, !id.isEmpty else { return nil }
            let name = (obj["name"] as? String) ?? id
            return AiStudioProject(id: id, name: name)
        }.sorted { a, b in
            let aGen = a.id.hasPrefix("gen-lang-client-")
            let bGen = b.id.hasPrefix("gen-lang-client-")
            if aGen != bGen { return aGen }
            return a.id < b.id
        }
    }

    private struct MonitoringStats {
        let requests24h: Int
        let requests1m: Int
        let errors429: Int
    }

    private nonisolated static func fetchMonitoringStats(projectId: String, accessToken: String) async throws -> MonitoringStats {
        let now = Date()
        // AI Studio RPD resets at midnight America/Los_Angeles (Pacific Time)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -28800)!
        let startOfDayPT = cal.startOfDay(for: now)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let startStr = iso.string(from: startOfDayPT)
        let endStr = iso.string(from: now)

        var comps = URLComponents(string: "https://monitoring.googleapis.com/v3/projects/\(projectId)/timeSeries")!
        comps.queryItems = [
            URLQueryItem(
                name: "filter",
                value: #"metric.type="serviceruntime.googleapis.com/api/request_count" AND resource.labels.service="generativelanguage.googleapis.com""#
            ),
            URLQueryItem(name: "interval.startTime", value: startStr),
            URLQueryItem(name: "interval.endTime", value: endStr),
            URLQueryItem(name: "aggregation.alignmentPeriod", value: "60s"),
            URLQueryItem(name: "aggregation.perSeriesAligner", value: "ALIGN_SUM")
        ]

        guard let url = comps.url else {
            throw NSError(domain: "AiStudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL Cloud Monitoring không hợp lệ."])
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(projectId, forHTTPHeaderField: "X-Goog-User-Project")

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let apiMsg: String = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let err = obj["error"] as? [String: Any],
                   let m = err["message"] as? String, !m.isEmpty {
                    return m
                }
                return String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? "HTTP \(code)"
            }()
            let lower = apiMsg.lowercased()
            if code == 403 && (lower.contains("requires billing") || lower.contains("billing to be enabled") || lower.contains("billing_disabled")) {
                throw NSError(domain: "AiStudioBilling", code: code, userInfo: [
                    NSLocalizedDescriptionKey: "Project Free Tier chưa bật Billing."
                ])
            }
            if code == 403 && (lower.contains("has not been used in project") || lower.contains("is disabled") || lower.contains("service_disabled")) {
                throw NSError(domain: "AiStudio", code: code, userInfo: [
                    NSLocalizedDescriptionKey: "Chưa bật Cloud Monitoring API cho project \(projectId). Bấm nút bên dưới để bật rồi nhấn Làm mới."
                ])
            }
            throw NSError(domain: "AiStudio", code: code, userInfo: [
                NSLocalizedDescriptionKey: "Cloud Monitoring HTTP \(code): \(apiMsg)"
            ])
        }

        let root = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let series = (root["timeSeries"] as? [[String: Any]]) ?? []
        var totalDay = 0
        var totalLastMin = 0
        var total429 = 0
        let twoMinAgo = now.addingTimeInterval(-120)

        for ts in series {
            let metric = ts["metric"] as? [String: Any]
            let labels = metric?["labels"] as? [String: Any]
            let respCode = (labels?["response_code"] as? String) ?? ""
            let is429 = (respCode == "429")

            let points = (ts["points"] as? [[String: Any]]) ?? []
            for pt in points {
                let valObj = pt["value"] as? [String: Any]
                let count: Int = {
                    if let s = valObj?["int64Value"] as? String, let n = Int(s) { return n }
                    if let n = valObj?["int64Value"] as? Int { return n }
                    if let d = valObj?["doubleValue"] as? Double { return Int(d.rounded()) }
                    return 0
                }()
                totalDay += count
                if is429 { total429 += count }

                if let interval = pt["interval"] as? [String: Any],
                   let endT = interval["endTime"] as? String,
                   let d = iso.date(from: endT), d >= twoMinAgo {
                    totalLastMin += count
                }
            }
        }
        return MonitoringStats(requests24h: totalDay, requests1m: totalLastMin, errors429: total429)
    }
}
