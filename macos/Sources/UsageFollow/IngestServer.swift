import Foundation
import Darwin

/// Local HTTP Ingest Server (127.0.0.1:47821) for Usage Follow v2.7.1 on macOS.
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
    }

    func start(
        db: UsageDatabase,
        claudeService: UsageService,
        geminiService: GeminiService,
        agyService: AntigravityService
    ) {
        guard !running else { return }
        self.db = db
        self.claudeService = claudeService
        self.geminiService = geminiService
        self.agyService = agyService
        self.running = true

        queue.async { [weak self] in
            self?.runAcceptLoop()
        }
    }

    func stop() {
        running = false
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        isListening = false
    }

    private nonisolated func runAcceptLoop() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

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
            return
        }

        Task { @MainActor [weak self] in
            self?.listenFD = fd
            self?.isListening = true
        }

        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            queue.async { [weak self] in
                self?.handleClient(fd: clientFD)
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
                body: #"{"status":"ok","app":"UsageFollow","version":"2.7.1","extension_version":"2.7.1","platform":"macos"}"#
            )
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
        let provider = (p.provider ?? "Gemini").trimmingCharacters(in: .whitespacesAndNewlines)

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
                promptCount7d: p.prompt_count_7d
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
                surface: p.surface
            )
        } else if provider.caseInsensitiveCompare("Antigravity") == .orderedSame {
            if let addr = p.antigravity_ls_address?.trimmingCharacters(in: .whitespacesAndNewlines), !addr.isEmpty,
               let tok = p.antigravity_csrf_token?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty {
                agyService?.setRuntimeEndpoint(address: addr, csrfToken: tok)
            }
            if let db {
                db.recordEvent(
                    NewUsageEvent(
                        provider: "Antigravity",
                        accountId: "antigravity:hook",
                        accountLabel: "Antigravity",
                        model: p.model ?? "Antigravity",
                        effort: p.effort ?? "Auto",
                        scope: p.scope ?? "Antigravity Hook",
                        conversationId: p.conversation_id,
                        conversationTitle: p.conversation_title,
                        promptContent: p.prompt_content,
                        surface: p.surface ?? "Antigravity IDE",
                        oldPercent: 0,
                        newPercent: 0,
                        resetsAt: nil
                    ),
                    allowZeroDelta: true
                )
            }
            agyService?.refresh()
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
