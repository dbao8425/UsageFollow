import Foundation
import Combine

struct UsageLimit: Decodable {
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

struct UsageResponse: Decodable {
    let five_hour: UsageLimit?
    let seven_day: UsageLimit?
    let seven_day_opus: UsageLimit?
    let seven_day_sonnet: UsageLimit?
}

@MainActor
final class UsageService: ObservableObject {
    @Published var usage: UsageResponse?
    @Published var error: String?
    @Published var lastUpdated: Date?
    @Published var loading = false
    @Published var hasKey: Bool

    // Cache mức cũ để tính chênh lệch
    private var lastFiveHourPercent: Double?
    private var lastSevenDayPercent: Double?

    private var timer: Timer?
    private let keyAccount = "sessionKey"
    private let orgAccount = "orgId"
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    init() {
        hasKey = Keychain.get("sessionKey") != nil
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func saveKey(_ raw: String) {
        var k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Accept a full cookie string, extract sessionKey=...
        if let r = k.range(of: "sessionKey=") {
            k = String(k[r.upperBound...]).components(separatedBy: ";").first ?? k
        }
        guard !k.isEmpty else { return }
        Keychain.set(k, for: keyAccount)
        Keychain.delete(orgAccount)
        hasKey = true
        lastFiveHourPercent = nil
        lastSevenDayPercent = nil
        refresh()
    }

    func importFromClaudeDesktop() {
        error = nil
        Task.detached {
            let result = Result { try ClaudeDesktopImport.importSessionKey() }
            await MainActor.run {
                switch result {
                case .success(let k):
                    self.saveKey(k)
                case .failure(let e):
                    self.error = e.localizedDescription
                }
            }
        }
    }

    func importFromBrowser() {
        error = nil
        Task.detached {
            let result = Result { try BrowserImport.importSessionKey() }
            await MainActor.run {
                switch result {
                case .success(let k): self.saveKey(k)
                case .failure(let e): self.error = e.localizedDescription
                }
            }
        }
    }

    func signOut() {
        Keychain.delete(keyAccount); Keychain.delete(orgAccount)
        hasKey = false; usage = nil; error = nil
        lastFiveHourPercent = nil
        lastSevenDayPercent = nil
    }

    func refresh() {
        guard let key = Keychain.get(keyAccount) else { hasKey = false; return }
        guard !loading else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let org = try await orgId(key)
                let data = try await get("https://claude.ai/api/organizations/\(org)/usage", key)
                let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)
                
                // Track usage log
                self.checkAndLogChanges(newUsage: decoded)

                usage = decoded
                lastUpdated = Date(); error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func checkAndLogChanges(newUsage: UsageResponse) {
        // Ghi log cho phiên 5h
        if let fiveHour = newUsage.five_hour {
            let cur = fiveHour.percent
            if let prev = lastFiveHourPercent {
                UsageLogger.shared.recordChange(scope: "Claude · Phiên 5h", oldVal: prev, newVal: cur, resetsAt: fiveHour.resets_at)
            }
            lastFiveHourPercent = cur
        }

        // Ghi log cho 7 ngày
        if let sevenDay = newUsage.seven_day {
            let cur = sevenDay.percent
            if let prev = lastSevenDayPercent {
                UsageLogger.shared.recordChange(scope: "Claude · Hàng tuần", oldVal: prev, newVal: cur, resetsAt: sevenDay.resets_at)
            }
            lastSevenDayPercent = cur
        }
    }

    private func orgId(_ key: String) async throws -> String {
        if let o = Keychain.get(orgAccount) { return o }
        let data = try await get("https://claude.ai/api/organizations", key)
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let id = (arr.first { ($0["capabilities"] as? [String])?.contains("chat") ?? false } ?? arr.first)?["uuid"] as? String
        else { throw NSError(domain: "Usage", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy organization"]) }
        Keychain.set(id, for: orgAccount)
        return id
    }

    private func get(_ url: String, _ key: String) async throws -> Data {
        var req = URLRequest(url: URL(string: url)!)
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
