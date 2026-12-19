import Foundation
import CommonCrypto

/// Imports session or token from Claude Desktop for macOS
enum ClaudeDesktopImport {
    static func run(_ exe: String, _ args: [String]) -> (Int32, Data) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return (-1, Data()) }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, d)
    }

    /// Try to read sessionKey from Claude Desktop Cookies database
    static func importSessionKey() throws -> String {
        let claudeDir = NSHomeDirectory() + "/Library/Application Support/Claude"
        let cookiePath = "\(claudeDir)/Cookies"
        
        guard FileManager.default.fileExists(atPath: cookiePath) else {
            throw NSError(domain: "ClaudeDesktop", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy dữ liệu Claude Desktop."])
        }

        // 1. Copy Cookies db to temp to avoid locks
        let tmp = NSTemporaryDirectory() + "claude_cookies_\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        try FileManager.default.copyItem(atPath: cookiePath, toPath: tmp)

        let (st, out) = run("/usr/bin/sqlite3", [tmp,
            "select hex(encrypted_value) from cookies where name='sessionKey' and host_key like '%claude.ai' limit 1;"])
        
        guard st == 0, let hex = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !hex.isEmpty else {
            // Check if there are other cookies or token
            throw NSError(domain: "ClaudeDesktop", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chưa tìm thấy sessionKey trong Claude Desktop. Bạn hãy đảm bảo đã đăng nhập Claude Desktop."])
        }

        var enc = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            enc.append(UInt8(hex[i..<j], radix: 16) ?? 0)
            i = j
        }

        guard enc.count > 3, enc.prefix(3) == Data("v10".utf8) else {
            if let s = String(data: enc, encoding: .utf8), s.hasPrefix("sk-ant") { return s }
            throw NSError(domain: "ClaudeDesktop", code: 3, userInfo: [NSLocalizedDescriptionKey: "Định dạng cookie không hợp lệ."])
        }

        // Get key from Keychain: "Claude Safe Storage", account "Claude Key"
        let (ks, kout) = run("/usr/bin/security", ["find-generic-password", "-w", "-s", "Claude Safe Storage", "-a", "Claude Key"])
        guard ks == 0, let pass = String(data: kout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw NSError(domain: "ClaudeDesktop", code: 4, userInfo: [NSLocalizedDescriptionKey: "Cần cho phép truy cập Keychain (Claude Safe Storage)."])
        }

        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let salt = Array("saltysalt".utf8)
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass, pass.utf8.count, salt, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
        let cipher = [UInt8](enc.dropFirst(3))
        var plain = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var n = 0
        let iv = [UInt8](repeating: 0x20, count: 16)
        let r = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        key, key.count, iv, cipher, cipher.count, &plain, plain.count, &n)
        guard r == kCCSuccess else {
            throw NSError(domain: "ClaudeDesktop", code: 5, userInfo: [NSLocalizedDescriptionKey: "Giải mã cookie thất bại."])
        }
        let bytes = Array(plain.prefix(n))
        for skip in [32, 0] where bytes.count > skip {
            if let s = String(bytes: bytes.dropFirst(skip), encoding: .utf8), s.hasPrefix("sk-ant") {
                return s
            }
        }
        throw NSError(domain: "ClaudeDesktop", code: 6, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy sessionKey hợp lệ sau khi giải mã."])
    }
}
