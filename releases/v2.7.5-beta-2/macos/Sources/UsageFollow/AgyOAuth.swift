import AppKit
import Darwin
import Foundation

struct AgyOAuthTokens: Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Int
}

/// Google OAuth (loopback) login for Antigravity Cloud Mode on macOS.
/// Matches `windows/src/agy_oauth.rs`.
enum AgyOAuth {
    private static let clientId = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    private static let clientSecret = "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"
    private static let authURL = "https://accounts.google.com/o/oauth2/v2/auth"
    private static let tokenURL = "https://oauth2.googleapis.com/token"
    private static let scopes = "https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email"

    struct OAuthError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func pctEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func postTokenForm(_ params: [(String, String)]) -> Result<AgyOAuthTokens, Error> {
        guard let url = URL(string: tokenURL) else {
            return .failure(OAuthError(message: "URL token Google không hợp lệ."))
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = params.map { "\($0.0)=\(pctEncode($0.1))" }.joined(separator: "&")
        req.httpBody = Data(body.utf8)

        let sem = DispatchSemaphore(value: 0)
        var statusCode = 0
        var respData = Data()
        var respErr: Error?

        URLSession.shared.dataTask(with: req) { data, response, err in
            if let http = response as? HTTPURLResponse { statusCode = http.statusCode }
            if let data { respData = data }
            respErr = err
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 20)

        if let err = respErr {
            return .failure(OAuthError(message: "Lỗi kết nối Google OAuth: \(err.localizedDescription)"))
        }
        guard (200..<300).contains(statusCode) else {
            let short = (String(data: respData, encoding: .utf8) ?? "").prefix(200)
            return .failure(OAuthError(message: "Google từ chối token (HTTP \(statusCode)): \(short)"))
        }
        guard let json = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty else {
            return .failure(OAuthError(message: "Google không trả về access_token."))
        }
        let refresh = json["refresh_token"] as? String
        let expiresIn = (json["expires_in"] as? Int) ?? Int((json["expires_in"] as? Double) ?? 3600)
        let expiresAt = Int(Date().timeIntervalSince1970) + expiresIn
        return .success(AgyOAuthTokens(accessToken: access, refreshToken: refresh, expiresAt: expiresAt))
    }

    static func refreshAccessToken(_ refreshToken: String) -> Result<AgyOAuthTokens, Error> {
        postTokenForm([
            ("refresh_token", refreshToken),
            ("client_id", clientId),
            ("client_secret", clientSecret),
            ("grant_type", "refresh_token")
        ])
    }

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func respondHTML(fd: Int32, ok: Bool, detail: String? = nil) {
        let detailHTML = (detail?.isEmpty == false)
            ? "<p style=\"color:#b91c1c;background:#fef2f2;padding:12px;border-radius:8px;font-family:ui-monospace,monospace;font-size:13px;word-break:break-word\">\(htmlEscape(detail!))</p>"
            : ""
        let msg = ok
            ? "<h2>Usage Follow: Dang nhap Google thanh cong.</h2><p>Ban co the dong tab nay.</p>"
            : "<h2>Usage Follow: Dang nhap that bai.</h2>\(detailHTML)"
        let body = "<html><body style=\"font-family:system-ui;padding:40px;max-width:640px\">\(msg)</body></html>"
        let bodyData = Data(body.utf8)
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n" + body
        let payload = Data(resp.utf8)
        payload.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                _ = Darwin.send(fd, base, payload.count, 0)
            }
        }
    }

    static func loginViaBrowser() -> Result<AgyOAuthTokens, Error> {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(OAuthError(message: "Không mở được socket cục bộ cho Google OAuth."))
        }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // ephemeral port
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, Darwin.listen(fd, 8) == 0 else {
            return .failure(OAuthError(message: "Không mở được cổng callback cục bộ."))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let redirectURI = "http://127.0.0.1:\(port)/callback"
        let state = "uf\(Int(Date().timeIntervalSince1970 * 1000))\(port)"
        let urlStr = "\(authURL)?client_id=\(pctEncode(clientId))" +
            "&redirect_uri=\(pctEncode(redirectURI))" +
            "&response_type=code" +
            "&scope=\(pctEncode(scopes))" +
            "&access_type=offline" +
            "&prompt=consent" +
            "&state=\(pctEncode(state))"

        if let url = URL(string: urlStr) {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }

        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            var cAddr = sockaddr_in()
            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &cAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &cLen)
                }
            }
            if clientFD < 0 { continue }

            var buf = [UInt8](repeating: 0, count: 4096)
            let n = recv(clientFD, &buf, buf.count, 0)
            let reqStr = n > 0 ? (String(bytes: buf[..<n], encoding: .utf8) ?? "") : ""
            let firstLine = reqStr.components(separatedBy: "\r\n").first ?? ""
            let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""

            guard target.hasPrefix("/callback") else {
                let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                notFound.withUnsafeBytes { if let b = $0.baseAddress { _ = Darwin.send(clientFD, b, notFound.count, 0) } }
                close(clientFD)
                continue
            }

            let comps = URLComponents(string: "http://127.0.0.1\(target)")
            let qItems = comps?.queryItems ?? []
            let qVal: (String) -> String? = { name in qItems.first(where: { $0.name == name })?.value }

            if let err = qVal("error") {
                let msg = "Google OAuth bị từ chối: \(err)"
                respondHTML(fd: clientFD, ok: false, detail: msg)
                close(clientFD)
                return .failure(OAuthError(message: msg))
            }
            guard let code = qVal("code"), !code.isEmpty else {
                let msg = "Callback OAuth thiếu mã xác thực."
                respondHTML(fd: clientFD, ok: false, detail: msg)
                close(clientFD)
                return .failure(OAuthError(message: msg))
            }
            if qVal("state") != state {
                let msg = "State OAuth không khớp."
                respondHTML(fd: clientFD, ok: false, detail: msg)
                close(clientFD)
                return .failure(OAuthError(message: msg))
            }

            let res = postTokenForm([
                ("code", code),
                ("client_id", clientId),
                ("client_secret", clientSecret),
                ("redirect_uri", redirectURI),
                ("grant_type", "authorization_code")
            ])
            switch res {
            case .success:
                respondHTML(fd: clientFD, ok: true)
            case .failure(let err):
                respondHTML(fd: clientFD, ok: false, detail: err.localizedDescription)
            }
            close(clientFD)
            return res
        }

        return .failure(OAuthError(message: "Hết thời gian chờ đăng nhập Google (3 phút)."))
    }
}
