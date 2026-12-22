import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

struct ChatGptWindow: Identifiable, Hashable {
    var id: String { label }
    let label: String
    let usedPercent: Double
    let remainingPercent: Double
    let resetText: String
}

/// ChatGPT usage via OpenAI (Codex) OAuth PKCE loopback sign-in.
/// Tokens are stored in macOS Keychain via `Keychain`, and 5h / weekly windows are fetched
/// from `https://chatgpt.com/backend-api/wham/usage`.
@MainActor
final class ChatGptService: ObservableObject {
    @Published var signedIn: Bool = false
    @Published var loading: Bool = false
    @Published var loggingIn: Bool = false
    @Published var error: String?
    @Published var email: String?
    @Published var plan: String?
    @Published var windows: [ChatGptWindow] = []
    @Published var lastUpdated: Date?

    private static let clientId = "app_EMoamEEZ73f0CkXaXp7hrann"
    private static let issuer = "https://auth.openai.com"
    private static let scope = "openid profile email offline_access"
    private static let usageURL = "https://chatgpt.com/backend-api/wham/usage"

    private static let kAccess = "chatgpt:access"
    private static let kRefresh = "chatgpt:refresh"
    private static let kExpiry = "chatgpt:expiry"
    private static let kAccount = "chatgpt:account_id"
    private static let kEmail = "chatgpt:email"

    private let db: UsageDatabase
    private var lastWindowPercents: [String: Double] = [:]
    private var timer: Timer?

    var fiveHourWindow: ChatGptWindow? {
        windows.first { $0.label.lowercased().contains("5h") }
    }

    var weeklyWindow: ChatGptWindow? {
        windows.first { $0.label.lowercased().contains("weekly") }
    }

    var longWindow: ChatGptWindow? {
        windows.first { !$0.label.lowercased().contains("5h") }
    }

    var longWindowShortTag: String {
        guard let label = longWindow?.label.lowercased() else { return "1w" }
        if label.contains("weekly") { return "1w" }
        if let first = label.split(separator: " ").first, first.hasSuffix("d") {
            return String(first)
        }
        return "1w"
    }

    var maxUsedPercent: Double? {
        windows.map(\.usedPercent).max()
    }

    init(db: UsageDatabase) {
        self.db = db
        signedIn = (Keychain.get(Self.kRefresh) != nil || Keychain.get(Self.kAccess) != nil)
        email = Keychain.get(Self.kEmail)
    }

    /// Background poll when idle. Real-time updates come from prompt-triggered bursts (see `ingestWebPrompt`).
    private static let idlePollInterval: TimeInterval = 90
    /// Re-polls after a prompt, in seconds: the quota usually lands a few seconds after the answer finishes.
    private static let burstOffsets: [TimeInterval] = [6, 14, 28, 50, 90, 150, 240, 360, 480, 600, 900, 1200, 1800, 2400]
    private static let pendingPromptTTL: TimeInterval = 2700

    private struct PendingPrompt {
        let at: Date
        let model: String?
        let conversationId: String?
        let conversationTitle: String?
        let prompt: String?
        let surface: String?
    }
    /// Recent browser prompts not yet matched to a usage change (newest last).
    private var pendingPrompts: [PendingPrompt] = []
    private var burstGeneration = 0

    /// Called when the browser extension reports a prompt sent on chatgpt.com.
    /// Remembers it, then polls usage in a short burst so the % change is seen within seconds
    /// and the prompt can be attached to the resulting history event.
    func ingestWebPrompt(
        model: String?,
        conversationId: String?,
        conversationTitle: String?,
        promptContent: String?,
        surface: String?
    ) {
        DiagLog.log("chatgpt web prompt received (signedIn=\(signedIn)) conv=\(conversationId ?? "-")")
        guard signedIn else { return }

        // Always record the prompt + conversation immediately, independent of any quota change
        // (e.g. Deep Research only consumes quota minutes later). Zero delta on purpose.
        let acctId = "chatgpt:\(email?.lowercased() ?? "default")"
        let acctLabel = email ?? "ChatGPT"
        let currentPct = windows.first?.usedPercent ?? 0
        if let cid = conversationId, let t = conversationTitle, !t.isEmpty, t != promptContent {
            db.syncConversationTitle(conversationId: cid, title: t)
        }
        _ = db.recordEvent(NewUsageEvent(
            provider: "ChatGPT",
            accountId: acctId,
            accountLabel: acctLabel,
            model: model ?? "ChatGPT",
            effort: "Standard",
            scope: "Prompt",
            conversationId: conversationId,
            conversationTitle: conversationTitle,
            promptContent: promptContent,
            surface: surface ?? "Web (ChatGPT)",
            oldPercent: currentPct,
            newPercent: currentPct,
            resetsAt: nil
        ), allowZeroDelta: true)

        pendingPrompts.removeAll { Date().timeIntervalSince($0.at) > Self.pendingPromptTTL }
        pendingPrompts.append(PendingPrompt(
            at: Date(),
            model: model,
            conversationId: conversationId,
            conversationTitle: conversationTitle,
            prompt: promptContent,
            surface: surface
        ))
        if pendingPrompts.count > 10 { pendingPrompts.removeFirst(pendingPrompts.count - 10) }
        burstGeneration += 1
        let gen = burstGeneration
        for offset in Self.burstOffsets {
            DispatchQueue.main.asyncAfter(deadline: .now() + offset) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.burstGeneration == gen, !self.pendingPrompts.isEmpty else { return }
                    self.refresh()
                }
            }
        }
    }

    func start() {
        if signedIn {
            refresh()
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.idlePollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                if self?.signedIn == true {
                    self?.refresh()
                }
            }
        }
    }

    func login() {
        guard !loggingIn else { return }
        loggingIn = true
        error = nil

        Task.detached(priority: .userInitiated) {
            let result = Self.loginViaBrowserBlocking()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loggingIn = false
                switch result {
                case .success:
                    self.signedIn = true
                    self.email = Keychain.get(Self.kEmail)
                    self.error = nil
                    self.refresh()
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    func logout() {
        for k in [Self.kAccess, Self.kRefresh, Self.kExpiry, Self.kAccount, Self.kEmail] {
            Keychain.delete(k)
        }
        signedIn = false
        windows = []
        plan = nil
        email = nil
        error = nil
        lastUpdated = nil
        lastWindowPercents.removeAll()
    }

    func refresh() {
        guard Keychain.get(Self.kRefresh) != nil || Keychain.get(Self.kAccess) != nil else {
            signedIn = false
            loading = false
            return
        }
        guard !loading else { return }
        loading = true

        Task.detached(priority: .utility) {
            let result = Self.fetchUsageBlocking()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loading = false
                self.signedIn = true
                self.email = Keychain.get(Self.kEmail) ?? self.email
                switch result {
                case .success(let (plan, wins)):
                    let acctId = "chatgpt:\(self.email?.lowercased() ?? "default")"
                    let acctLabel = self.email ?? "ChatGPT"
                    self.db.upsertAccount(AccountRecord(
                        id: acctId,
                        provider: "ChatGPT",
                        label: acctLabel,
                        email: self.email,
                        orgId: nil,
                        enabled: true,
                        createdAt: ISO8601DateFormatter().string(from: Date())
                    ))

                    let modelName = plan.flatMap { $0.isEmpty ? nil : "ChatGPT (\($0.uppercased()))" } ?? "ChatGPT"
                    // Attach recent browser prompts (if any) to the first usage change they caused.
                    self.pendingPrompts.removeAll { Date().timeIntervalSince($0.at) > Self.pendingPromptTTL }
                    let pending: PendingPrompt? = {
                        guard let last = self.pendingPrompts.last else { return nil }
                        let texts = self.pendingPrompts.reversed().compactMap { $0.prompt }.prefix(3)
                        let joined = texts.joined(separator: " ▸ ")
                        let extra = self.pendingPrompts.count > texts.count ? " (+\(self.pendingPrompts.count - texts.count))" : ""
                        return PendingPrompt(at: last.at, model: last.model, conversationId: last.conversationId,
                                             conversationTitle: last.conversationTitle,
                                             prompt: joined.isEmpty ? nil : joined + extra, surface: last.surface)
                    }()
                    let surface = pending?.surface ?? SurfaceDetector.detectSurface(for: "ChatGPT")
                    var attachedPending = false
                    for w in wins {
                        if let prev = self.lastWindowPercents[w.label],
                           abs(round2(w.usedPercent - prev)) >= 0.05 {
                            self.db.recordEvent(NewUsageEvent(
                                provider: "ChatGPT",
                                accountId: acctId,
                                accountLabel: acctLabel,
                                model: pending?.model ?? modelName,
                                effort: "Standard",
                                scope: w.label,
                                conversationId: pending?.conversationId,
                                conversationTitle: pending?.conversationTitle,
                                promptContent: pending?.prompt,
                                surface: surface,
                                oldPercent: prev,
                                newPercent: w.usedPercent,
                                resetsAt: w.resetText.isEmpty ? nil : w.resetText
                            ))
                            if pending != nil { attachedPending = true }
                        }
                        self.lastWindowPercents[w.label] = w.usedPercent
                    }
                    if attachedPending { self.pendingPrompts.removeAll() }

                    self.plan = plan
                    self.windows = wins
                    self.error = nil
                    self.lastUpdated = Date()
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    // MARK: - OAuth & HTTP Helpers (nonisolated)

    private struct SimpleError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private nonisolated static func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private nonisolated static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    private nonisolated static func pctEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private nonisolated static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private nonisolated static func storeTokens(_ json: [String: Any]) -> Result<Void, Error> {
        guard let access = json["access_token"] as? String, !access.isEmpty else {
            return .failure(SimpleError(message: "OpenAI không trả về access_token."))
        }
        let idToken = (json["id_token"] as? String) ?? ""
        let expiresIn = (json["expires_in"] as? Double) ?? Double((json["expires_in"] as? Int) ?? 3600)
        let expiry = Int(Date().timeIntervalSince1970 + expiresIn)

        Keychain.set(access, for: kAccess)
        Keychain.set(String(expiry), for: kExpiry)
        if let rt = json["refresh_token"] as? String, !rt.isEmpty {
            Keychain.set(rt, for: kRefresh)
        }

        for tok in [idToken, access] where !tok.isEmpty {
            if let claims = jwtClaims(tok) {
                if let auth = claims["https://api.openai.com/auth"] as? [String: Any],
                   let accId = auth["chatgpt_account_id"] as? String, !accId.isEmpty {
                    Keychain.set(accId, for: kAccount)
                }
                let em = (claims["email"] as? String)
                    ?? ((claims["https://api.openai.com/profile"] as? [String: Any])?["email"] as? String)
                if let em, em.contains("@") {
                    Keychain.set(em, for: kEmail)
                }
            }
        }
        return .success(())
    }

    private nonisolated static func syncRequest(_ req: URLRequest) -> Result<(Int, Data), Error> {
        let sem = DispatchSemaphore(value: 0)
        var statusCode = 0
        var respData = Data()
        var respErr: Error?

        let task = URLSession.shared.dataTask(with: req) { data, response, err in
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
            }
            if let data { respData = data }
            respErr = err
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 25)
        if let err = respErr {
            return .failure(err)
        }
        return .success((statusCode, respData))
    }

    private nonisolated static func refreshTokensBlocking() -> Result<Void, Error> {
        guard let rt = Keychain.get(kRefresh)?.trimmingCharacters(in: .whitespacesAndNewlines), !rt.isEmpty else {
            return .failure(SimpleError(message: "Chưa đăng nhập ChatGPT."))
        }
        guard let url = URL(string: "\(issuer)/oauth/token") else {
            return .failure(SimpleError(message: "URL OAuth không hợp lệ."))
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "client_id": clientId,
            "grant_type": "refresh_token",
            "refresh_token": rt
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        switch syncRequest(req) {
        case .failure(let err):
            return .failure(SimpleError(message: "Không làm mới được phiên ChatGPT: \(err.localizedDescription)"))
        case .success(let (code, data)):
            guard (200..<300).contains(code),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return .failure(SimpleError(message: "Không làm mới được phiên ChatGPT (HTTP \(code)), hãy đăng nhập lại."))
            }
            return storeTokens(json)
        }
    }

    private nonisolated static func validAccessTokenBlocking() -> Result<String, Error> {
        let expiry = Int(Keychain.get(kExpiry) ?? "0") ?? 0
        let now = Int(Date().timeIntervalSince1970)
        let current = Keychain.get(kAccess)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if current == nil || current?.isEmpty == true || expiry < now + 90 {
            if case .failure(let err) = refreshTokensBlocking() {
                return .failure(err)
            }
        }
        if let tok = Keychain.get(kAccess)?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty {
            return .success(tok)
        }
        return .failure(SimpleError(message: "Chưa đăng nhập ChatGPT."))
    }

    private nonisolated static func bindLoopbackPort(_ ports: [UInt16]) -> (Int32, UInt16)? {
        for p in ports {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = p.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok == 0 && Darwin.listen(fd, 8) == 0 {
                return (fd, p)
            }
            close(fd)
        }
        return nil
    }

    private nonisolated static func respondHTML(fd: Int32, ok: Bool) {
        let msg = ok
            ? "<h2>Usage Follow: Dang nhap ChatGPT thanh cong.</h2><p>Ban co the dong tab nay.</p>"
            : "<h2>Usage Follow: Dang nhap that bai.</h2>"
        let body = "<html><body style=\"font-family:system-ui;padding:40px\">\(msg)</body></html>"
        let bodyData = Data(body.utf8)
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n" + body
        let payload = Data(resp.utf8)
        payload.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                _ = Darwin.send(fd, base, payload.count, 0)
            }
        }
    }

    private nonisolated static func loginViaBrowserBlocking() -> Result<Void, Error> {
        guard let (listenFD, port) = bindLoopbackPort([1455, 1457]) else {
            return .failure(SimpleError(message: "Cổng 1455/1457 đang bận (có thể Codex CLI đang đăng nhập). Hãy đóng rồi thử lại."))
        }
        defer { close(listenFD) }

        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(listenFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let redirectURI = "http://127.0.0.1:\(port)/auth/callback"
        let verifier = b64url(randomBytes(64))
        let challenge = b64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = b64url(randomBytes(32))

        let authURLStr = "\(issuer)/oauth/authorize?response_type=code" +
            "&client_id=\(pctEncode(clientId))" +
            "&redirect_uri=\(pctEncode(redirectURI))" +
            "&scope=\(pctEncode(scope))" +
            "&code_challenge=\(pctEncode(challenge))" +
            "&code_challenge_method=S256" +
            "&id_token_add_organizations=true" +
            "&codex_cli_simplified_flow=true" +
            "&state=\(pctEncode(state))" +
            "&originator=codex_cli_rs"

        if let authURL = URL(string: authURLStr) {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(authURL)
            }
        }

        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            var cAddr = sockaddr_in()
            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &cAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &cLen)
                }
            }
            if clientFD < 0 { continue }

            var buf = [UInt8](repeating: 0, count: 8192)
            let n = recv(clientFD, &buf, buf.count, 0)
            let reqStr = n > 0 ? (String(bytes: buf[..<n], encoding: .utf8) ?? "") : ""
            let firstLine = reqStr.components(separatedBy: "\r\n").first ?? ""
            let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""

            guard target.hasPrefix("/auth/callback") else {
                let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                notFound.withUnsafeBytes { if let b = $0.baseAddress { _ = Darwin.send(clientFD, b, notFound.count, 0) } }
                close(clientFD)
                continue
            }

            let comps = URLComponents(string: "http://127.0.0.1\(target)")
            let qItems = comps?.queryItems ?? []
            let qVal: (String) -> String? = { name in qItems.first(where: { $0.name == name })?.value }

            if let err = qVal("error") {
                respondHTML(fd: clientFD, ok: false)
                close(clientFD)
                return .failure(SimpleError(message: "OpenAI từ chối đăng nhập: \(err)"))
            }
            if qVal("state") != state {
                respondHTML(fd: clientFD, ok: false)
                close(clientFD)
                return .failure(SimpleError(message: "State OAuth không khớp."))
            }
            guard let code = qVal("code"), !code.isEmpty else {
                respondHTML(fd: clientFD, ok: false)
                close(clientFD)
                return .failure(SimpleError(message: "Callback OAuth thiếu mã xác thực."))
            }

            guard let tokenURL = URL(string: "\(issuer)/oauth/token") else {
                respondHTML(fd: clientFD, ok: false)
                close(clientFD)
                return .failure(SimpleError(message: "URL token không hợp lệ."))
            }
            var req = URLRequest(url: tokenURL, timeoutInterval: 20)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let form = [
                "grant_type=authorization_code",
                "code=\(pctEncode(code))",
                "redirect_uri=\(pctEncode(redirectURI))",
                "client_id=\(pctEncode(clientId))",
                "code_verifier=\(pctEncode(verifier))"
            ].joined(separator: "&")
            req.httpBody = Data(form.utf8)

            let exchangeResult: Result<Void, Error>
            switch syncRequest(req) {
            case .failure(let err):
                exchangeResult = .failure(SimpleError(message: "OpenAI từ chối đổi mã: \(err.localizedDescription)"))
            case .success(let (httpCode, data)):
                if (200..<300).contains(httpCode),
                   let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    exchangeResult = storeTokens(json)
                } else {
                    exchangeResult = .failure(SimpleError(message: "OpenAI từ chối đổi mã (HTTP \(httpCode))."))
                }
            }

            if case .success = exchangeResult {
                respondHTML(fd: clientFD, ok: true)
            } else {
                respondHTML(fd: clientFD, ok: false)
            }
            close(clientFD)
            return exchangeResult
        }

        return .failure(SimpleError(message: "Hết thời gian chờ đăng nhập ChatGPT (3 phút)."))
    }

    private nonisolated static func windowLabel(_ secs: Int64) -> String {
        switch secs {
        case 17_000...19_000: return "5h limit"
        case 600_000...610_000: return "Weekly limit"
        case 2_400_000...2_700_000: return "30d limit"
        default:
            if secs >= 86_400 && secs % 86_400 == 0 { return "\(secs / 86_400)d limit" }
            if secs > 0 && secs % 3600 == 0 { return "\(secs / 3600)h limit" }
            return "Limit"
        }
    }

    private nonisolated static func formatResetSecs(_ secs: Int64) -> String {
        if secs <= 0 { return "Đã reset" }
        let h = secs / 3600
        let m = (secs % 3600) / 60
        if h >= 24 { return "Reset sau \(h / 24) ngày \(h % 24) giờ" }
        if h > 0 { return "Reset sau \(h) giờ \(m) phút" }
        return "Reset sau \(m) phút"
    }

    private nonisolated static func parseWindow(_ dict: [String: Any]) -> ChatGptWindow? {
        guard let usedRaw = (dict["used_percent"] as? Double) ?? (dict["used_percent"] as? Int).map(Double.init) else {
            return nil
        }
        let used = min(max(usedRaw, 0.0), 100.0)
        let winSecs = (dict["limit_window_seconds"] as? Int64)
            ?? (dict["limit_window_seconds"] as? Int).map(Int64.init)
            ?? 0
        let resetAfter: Int64? = (dict["reset_after_seconds"] as? Int64)
            ?? (dict["reset_after_seconds"] as? Int).map(Int64.init)
            ?? ((dict["reset_at"] as? Int64) ?? (dict["reset_at"] as? Int).map(Int64.init)).map {
                $0 - Int64(Date().timeIntervalSince1970)
            }
        return ChatGptWindow(
            label: windowLabel(winSecs),
            usedPercent: used,
            remainingPercent: max(0.0, 100.0 - used),
            resetText: resetAfter.map(formatResetSecs) ?? ""
        )
    }

    private nonisolated static func fetchUsageBlocking() -> Result<(String?, [ChatGptWindow]), Error> {
        let token: String
        switch validAccessTokenBlocking() {
        case .success(let t): token = t
        case .failure(let e): return .failure(e)
        }

        guard let url = URL(string: usageURL) else {
            return .failure(SimpleError(message: "URL usage ChatGPT không hợp lệ."))
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
        if let acc = Keychain.get(kAccount)?.trimmingCharacters(in: .whitespacesAndNewlines), !acc.isEmpty {
            req.setValue(acc, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        switch syncRequest(req) {
        case .failure(let err):
            return .failure(SimpleError(message: "Lỗi gọi usage ChatGPT: \(err.localizedDescription)"))
        case .success(let (code, data)):
            if code == 401 || code == 403 {
                return .failure(SimpleError(message: "ChatGPT từ chối token (401/403). Hãy bấm đăng nhập lại."))
            }
            guard (200..<300).contains(code),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return .failure(SimpleError(message: "Lỗi gọi usage ChatGPT (HTTP \(code))."))
            }
            let plan = json["plan_type"] as? String
            var windows: [ChatGptWindow] = []
            if let rl = json["rate_limit"] as? [String: Any] {
                for key in ["primary_window", "secondary_window"] {
                    if let wDict = rl[key] as? [String: Any], let w = parseWindow(wDict) {
                        windows.append(w)
                    }
                }
            }
            guard !windows.isEmpty else {
                return .failure(SimpleError(message: "Usage ChatGPT không có cửa sổ giới hạn nhận diện được."))
            }
            windows.sort { a, b in
                let rank: (ChatGptWindow) -> Int = { w in
                    let l = w.label.lowercased()
                    if l.contains("5h") { return 0 }
                    if l.contains("weekly") { return 1 }
                    if l.contains("30d") { return 2 }
                    return 3
                }
                return rank(a) < rank(b)
            }
            return .success((plan, windows))
        }
    }
}
