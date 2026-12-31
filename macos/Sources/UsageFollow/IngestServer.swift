import Foundation
import Darwin

/// Local HTTP Ingest Server (127.0.0.1:47821) for Usage Follow v2.8.3 on macOS.
/// Receives automatic events from the Companion Browser Extension (Gemini Web / Google One)
/// and runtime endpoint bridges from Antigravity 2.0 hooks.
@MainActor
final class IngestServer: ObservableObject {
    static let port: UInt16 = 47821
    @Published var isListening = false
    @Published var lastEventAt: Date?

    private var listenFD: Int32 = -1
    private var running = false
    private let queue = DispatchQueue(label: "com.local.UsageFollow.ingest", qos: .utility, attributes: .concurrent)

    private weak var claudeService: UsageService?
    private weak var geminiService: GeminiService?
    private weak var agyService: AntigravityService?
    private weak var chatgptService: ChatGptService?
    private weak var aiStudioService: AiStudioService?
    private weak var webAiService: WebAiService?
    private weak var db: UsageDatabase?

    struct IngestPayload: Decodable {
        let provider: String?
        let org_id: String?
        let account_email: String?
        let account_label: String?
        let model: String?
        let effort: String?
        let scope: String?
        let conversation_id: String?
        let conversation_title: String?
        let prompt_content: String?
        let surface: String?
        let limit_hit: Bool?
        let limit_message: String?
        let five_hour_percent: Double?
        let five_hour_reset_at: String?
        let five_hour_reset_text: String?
        let seven_day_percent: Double?
        let seven_day_reset_at: String?
        let seven_day_reset_text: String?
        let prompt_count_5h: Int?
        let prompt_count_7d: Int?
        let antigravity_ls_address: String?
        let antigravity_csrf_token: String?
        let project_name: String?
        let plan_name: String?
        let limit_window_seconds: Int?
        /// True when the page shows every limit the plan has, so a missing one does not exist.
        let limits_complete: Bool?
    }

    /// Later news about a conversation: its real title or its project.
    struct ConversationPayload: Decodable {
        let conversation_id: String
        let conversation_title: String?
        let project_name: String?
    }

    func start(
        db: UsageDatabase,
        claudeService: UsageService,
        geminiService: GeminiService,
        agyService: AntigravityService,
        chatgptService: ChatGptService,
        aiStudioService: AiStudioService,
        webAiService: WebAiService
    ) {
        guard !running else { return }
        self.chatgptService = chatgptService
        self.aiStudioService = aiStudioService
        self.webAiService = webAiService
        self.db = db
        self.claudeService = claudeService
        self.geminiService = geminiService
        self.agyService = agyService
        self.running = true

        // A dead peer must never kill the process with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)

        let myGen = generation.bump()
        queue.async { [weak self] in
            self?.runAcceptLoop(generation: myGen)
        }
    }

    func stop() {
        running = false
        _ = generation.bump()
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        isListening = false
    }

    /// Rebuilds the listener (used after system wake).
    func restart() {
        guard let db, let claudeService, let geminiService, let agyService, let chatgptService, let aiStudioService, let webAiService else { return }
        stop()
        start(db: db, claudeService: claudeService, geminiService: geminiService, agyService: agyService, chatgptService: chatgptService, aiStudioService: aiStudioService, webAiService: webAiService)
    }

    /// Thread-safe generation counter: a loop exits as soon as it is no longer current.
    private final class Generation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        func current() -> Int { lock.lock(); defer { lock.unlock() }; return value }
    }
    private let generation = Generation()

    private nonisolated func runAcceptLoop(generation myGen: Int) {
        // Outer loop: re-create the listening socket if it ever fails (e.g. after sleep/wake).
        while generation.current() == myGen {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                Thread.sleep(forTimeInterval: 1)
                continue
            }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = Self.port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(fd, 32) == 0 else {
                close(fd)
                Task { @MainActor [weak self] in self?.isListening = false }
                Thread.sleep(forTimeInterval: 2)
                continue
            }

            Task { @MainActor [weak self] in
                guard let self, self.generation.current() == myGen else { return }
                self.listenFD = fd
                self.isListening = true
            }

            while generation.current() == myGen {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if generation.current() != myGen { break }
                    // Transient errors: keep accepting. Anything else: rebuild the socket.
                    if errno == EINTR || errno == ECONNABORTED || errno == EAGAIN || errno == EMFILE {
                        if errno == EMFILE { Thread.sleep(forTimeInterval: 0.2) }
                        continue
                    }
                    break
                }
                var one: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                queue.async { [weak self] in
                    self?.handleClient(fd: clientFD)
                }
            }

            if generation.current() == myGen {
                // Socket failed on its own: close and retry.
                close(fd)
                Task { @MainActor [weak self] in
                    guard let self, self.generation.current() == myGen else { return }
                    self.listenFD = -1
                    self.isListening = false
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    private nonisolated func handleClient(fd: Int32) {
        defer { close(fd) }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var headerEndIndex: Int? = nil
        var contentLength = 0

        while data.count < 1024 * 1024 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(buf, count: n)

            if headerEndIndex == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                headerEndIndex = range.upperBound
                if let headerStr = String(data: data[..<range.lowerBound], encoding: .utf8) {
                    for line in headerStr.components(separatedBy: "\r\n") {
                        let lower = line.lowercased()
                        if lower.hasPrefix("content-length:") {
                            let val = lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            contentLength = min(Int(val) ?? 0, 1024 * 1024)
                        }
                    }
                }
            }

            if let endIdx = headerEndIndex, data.count >= endIdx + contentLength {
                break
            }
        }

        guard let endIdx = headerEndIndex,
              let headerStr = String(data: data[..<endIdx], encoding: .utf8),
              let firstLine = headerStr.components(separatedBy: "\r\n").first else {
            return
        }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

        if method == "OPTIONS" {
            Self.writeResponse(fd: fd, status: "204 No Content", body: "")
            return
        }

        if method == "GET" && path == "/api/health" {
            Self.writeResponse(
                fd: fd,
                status: "200 OK",
                body: #"{"status":"ok","app":"UsageFollow","version":"2.8.3","extension_version":"2.8.3","platform":"macos"}"#
            )
            return
        }

        if method == "POST" && path == "/api/conversation" {
            let bodyData = data.subdata(in: endIdx..<min(data.count, endIdx + contentLength))
            guard let payload = try? JSONDecoder().decode(ConversationPayload.self, from: bodyData) else {
                Self.writeResponse(fd: fd, status: "400 Bad Request", body: #"{"error":"Invalid JSON"}"#)
                return
            }
            Task { @MainActor [weak self] in
                self?.db?.syncConversationTitle(conversationId: payload.conversation_id, title: payload.conversation_title)
                self?.db?.syncConversationProject(conversationId: payload.conversation_id, project: payload.project_name)
            }
            Self.writeResponse(fd: fd, status: "200 OK", body: #"{"ok":true}"#)
            return
        }

        if method == "POST" && path == "/api/ingest" {
            let bodyData = data.subdata(in: endIdx..<min(data.count, endIdx + contentLength))
            guard let payload = try? JSONDecoder().decode(IngestPayload.self, from: bodyData) else {
                Self.writeResponse(fd: fd, status: "400 Bad Request", body: #"{"error":"Invalid JSON"}"#)
                return
            }

            Task { @MainActor [weak self] in
                self?.dispatchPayload(payload)
            }
            Self.writeResponse(fd: fd, status: "200 OK", body: #"{"ok":true}"#)
            return
        }

        Self.writeResponse(fd: fd, status: "404 Not Found", body: #"{"error":"Not found"}"#)
    }

    private func dispatchPayload(_ p: IngestPayload) {
        lastEventAt = Date()
        if p.five_hour_percent != nil || p.seven_day_percent != nil {
            DiagLog.log("ingest real-usage provider=\(p.provider ?? "?") 5h=\(p.five_hour_percent.map { String($0) } ?? "-") 7d=\(p.seven_day_percent.map { String($0) } ?? "-")")
        }
        let provider = (p.provider ?? "Gemini").trimmingCharacters(in: .whitespacesAndNewlines)
        db?.syncConversationProject(conversationId: p.conversation_id, project: p.project_name)

        if provider.caseInsensitiveCompare("Gemini") == .orderedSame {
            geminiService?.ingestWebEvent(
                accountEmail: p.account_email,
                accountLabel: p.account_label,
                model: p.model ?? "Gemini Web",
                effort: p.effort ?? "Auto",
                scope: p.scope ?? "Google One / Web",
                conversationId: p.conversation_id,
                conversationTitle: p.conversation_title,
                promptContent: p.prompt_content,
                surface: p.surface ?? "Web (Gemini)",
                limitHit: p.limit_hit ?? false,
                limitMessage: p.limit_message,
                fiveHourPercent: p.five_hour_percent,
                fiveHourResetAt: p.five_hour_reset_at,
                fiveHourResetText: p.five_hour_reset_text,
                sevenDayPercent: p.seven_day_percent,
                sevenDayResetAt: p.seven_day_reset_at,
                sevenDayResetText: p.seven_day_reset_text,
                promptCount5h: p.prompt_count_5h,
                promptCount7d: p.prompt_count_7d,
                plan: p.plan_name,
                limitsComplete: p.limits_complete ?? false
            )
        } else if provider.caseInsensitiveCompare("Claude") == .orderedSame {
            claudeService?.ingestWebUsage(
                orgId: p.org_id,
                email: p.account_email,
                label: p.account_label,
                fiveHourPercent: p.five_hour_percent,
                fiveHourResetAt: p.five_hour_reset_at,
                sevenDayPercent: p.seven_day_percent,
                sevenDayResetAt: p.seven_day_reset_at,
                model: p.model,
                effort: p.effort,
                conversationId: p.conversation_id,
                conversationTitle: p.conversation_title,
                promptContent: p.prompt_content,
                surface: p.surface,
                plan: p.plan_name,
                limitsComplete: p.limits_complete ?? false
            )
        } else if provider.caseInsensitiveCompare("ChatGPT") == .orderedSame {
            chatgptService?.ingestWebPrompt(
                model: p.model,
                conversationId: p.conversation_id,
                conversationTitle: p.conversation_title,
                promptContent: p.prompt_content,
                surface: p.surface ?? "Web (ChatGPT)"
            )
        } else if provider.caseInsensitiveCompare("AI Studio") == .orderedSame {
            aiStudioService?.ingestWebEvent(
                accountEmail: p.account_email,
                model: p.model,
                effort: p.effort,
                scope: p.scope,
                conversationId: p.conversation_id,
                conversationTitle: p.conversation_title,
                promptContent: p.prompt_content,
                surface: p.surface,
                usedPercent: p.five_hour_percent,
                rpdUsed: p.prompt_count_5h,
                rpdLimit: p.prompt_count_7d
            )
        } else if WebAiService.matches(provider) {
            webAiService?.ingestWebEvent(
                provider: provider,
                model: p.model,
                effort: p.effort,
                scope: p.scope,
                conversationId: p.conversation_id,
                conversationTitle: p.conversation_title,
                promptContent: p.prompt_content,
                surface: p.surface,
                limitHit: p.limit_hit ?? false,
                limitMessage: p.limit_message,
                percent: p.five_hour_percent,
                windowSeconds: p.limit_window_seconds,
                plan: p.plan_name
            )
        } else if provider.caseInsensitiveCompare("Antigravity") == .orderedSame {
            agyService?.ingestHookEvent(
                model: p.model,
                effort: p.effort,
                scope: p.scope,
                conversationId: p.conversation_id,
                conversationTitle: p.conversation_title,
                promptContent: p.prompt_content,
                surface: p.surface,
                lsAddress: p.antigravity_ls_address,
                csrfToken: p.antigravity_csrf_token
            )
        }
    }

    private nonisolated static func writeResponse(fd: Int32, status: String, body: String) {
        let bodyBytes = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(bodyBytes.count)\r\n" +
            "Access-Control-Allow-Origin: *\r\n" +
            "Access-Control-Allow-Methods: POST, GET, OPTIONS\r\n" +
            "Access-Control-Allow-Headers: Content-Type\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(bodyBytes)
        payload.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.send(fd, base.advanced(by: sent), payload.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
