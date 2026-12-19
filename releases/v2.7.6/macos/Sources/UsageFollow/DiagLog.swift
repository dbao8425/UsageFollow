import Foundation

/// Tiny file logger (~/Library/Logs/UsageFollow.log) for lifecycle events:
/// launch, sleep, wake, terminate. Rotates at ~256 KB.
enum DiagLog {
    private static let queue = DispatchQueue(label: "com.local.UsageFollow.diaglog", qos: .utility)
    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("UsageFollow.log")
    }()

    static func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [pid \(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
        queue.async {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > 256_000 {
                let old = url.deletingPathExtension().appendingPathExtension("old.log")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
            }
            if let data = line.data(using: .utf8) {
                if let h = try? FileHandle(forWritingTo: url) {
                    h.seekToEndOfFile()
                    h.write(data)
                    try? h.close()
                } else {
                    try? data.write(to: url)
                }
            }
        }
    }

    /// Synchronous variant for use right before the process exits.
    static func logSync(_ message: String) {
        log(message)
        queue.sync {}
    }
}
