import Foundation
import CommonCrypto

/// Imports the claude.ai `sessionKey` cookie from a Chromium-based browser where the user is already logged in
/// (works for Google sign-in, which is blocked inside embedded web views).
enum BrowserImport {
    struct Browser { let name: String; let dir: String; let keychainService: String }
    static let browsers = [
        Browser(name: "Chrome", dir: "Google/Chrome", keychainService: "Chrome Safe Storage"),
        Browser(name: "Brave", dir: "BraveSoftware/Brave-Browser", keychainService: "Brave Safe Storage"),
        Browser(name: "Edge", dir: "Microsoft Edge", keychainService: "Microsoft Edge Safe Storage"),
        Browser(name: "Arc", dir: "Arc/User Data", keychainService: "Arc Safe Storage"),
    ]

    static func run(_ exe: String, _ args: [String]) -> (Int32, Data) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return (-1, Data()) }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, d)
    }

    /// Returns the decrypted sessionKey or throws a user-readable error.
    static func importSessionKey() throws -> String {
        let base = NSHomeDirectory() + "/Library/Application Support/"
        var found = false
        for b in browsers {
            let root = base + b.dir
            guard let profiles = try? FileManager.default.contentsOfDirectory(atPath: root) else { continue }
            for prof in profiles.sorted() {
                for rel in ["/Network/Cookies", "/Cookies"] {
                    let path = "\(root)/\(prof)\(rel)"
                    guard FileManager.default.fileExists(atPath: path) else { continue }
                    found = true
                    if let key = try extract(from: path, browser: b) { return key }
                }
            }
        }
        throw err(found ? "Không thấy sessionKey. Hãy đăng nhập claude.ai (Google) trong Chrome trước rồi thử lại."
                        : "Không tìm thấy trình duyệt Chromium (Chrome/Brave/Edge/Arc).")
    }

    private static func extract(from db: String, browser b: Browser) throws -> String? {
        // Copy: the live DB is locked while the browser runs.
        let tmp = NSTemporaryDirectory() + "cu_cookies_\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        try? FileManager.default.copyItem(atPath: db, toPath: tmp)
        let (st, out) = run("/usr/bin/sqlite3", [tmp,
            "select hex(encrypted_value) from cookies where name='sessionKey' and host_key like '%claude.ai' limit 1;"])
        guard st == 0, let hex = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hex.isEmpty else { return nil }
        var enc = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            enc.append(UInt8(hex[i..<j], radix: 16) ?? 0); i = j
        }
        guard enc.count > 3, enc.prefix(3) == Data("v10".utf8) else { return String(data: enc, encoding: .utf8) }

        // Triggers a macOS Keychain prompt ("Chrome Safe Storage"); user must allow.
        let (ks, kout) = run("/usr/bin/security", ["find-generic-password", "-w", "-s", b.keychainService])
        guard ks == 0, let pass = String(data: kout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { throw err("Cần cho phép truy cập Keychain (\(b.keychainService)) để đọc cookie.") }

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
        guard r == kCCSuccess else { throw err("Giải mã cookie thất bại.") }
        let bytes = Array(plain.prefix(n))
        // Newer Chromium prepends a 32-byte SHA256 of the host; try both layouts.
        for skip in [32, 0] where bytes.count > skip {
            if let s = String(bytes: bytes.dropFirst(skip), encoding: .utf8), s.hasPrefix("sk-ant") { return s }
        }
        throw err("Giải mã cookie thất bại.")
    }

    private static func err(_ m: String) -> NSError {
        NSError(domain: "BrowserImport", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
}
