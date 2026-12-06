import AppKit
import Foundation

struct UsageLogEntry: Codable, Identifiable {
    var id: String { timestamp.ISO8601Format() + scope }
    let timestamp: Date
    let scope: String          // e.g. "Phiên 5h", "Hàng tuần"
    let oldPercent: Double     // Ví dụ: 30%
    let newPercent: Double     // Ví dụ: 45% (sử dụng tăng lên)
    let deltaPercent: Double   // +15%
    let remainingPercent: Double // 100 - newPercent = 55% còn lại
    let resetsAt: String?

    var changeDescription: String {
        let diff = abs(deltaPercent)
        let sign = deltaPercent > 0 ? "Tăng dùng" : "Reset/Giảm"
        return "\(sign) \(String(format: "%.1f", diff))% (còn \(String(format: "%.1f", remainingPercent))%)"
    }
}

@MainActor
final class UsageLogger: ObservableObject {
    static let shared = UsageLogger()

    @Published var history: [UsageLogEntry] = []

    private let logFileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.local.ClaudeUsage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("usage_history.json")
    }()

    private let textLogURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.local.ClaudeUsage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("usage.log")
    }()

    init() {
        loadHistory()
    }

    func loadHistory() {
        guard let data = try? Data(contentsOf: logFileURL) else { return }
        if let decoded = try? JSONDecoder().decode([UsageLogEntry].self, from: data) {
            self.history = decoded
        }
    }

    private func saveHistory() {
        // Giữ lại 300 logs gần nhất
        if history.count > 300 {
            history = Array(history.prefix(300))
        }
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: logFileURL)
        }
    }

    /// Theo dõi thay đổi của từng scope (5h, 7d,...)
    func recordChange(scope: String, oldVal: Double, newVal: Double, resetsAt: String?) {
        let delta = newVal - oldVal
        // Chỉ ghi nhận khi có sự thay đổi đáng kể (>= 0.5%)
        guard abs(delta) >= 0.5 else { return }

        let remaining = max(0, 100.0 - newVal)
        let entry = UsageLogEntry(
            timestamp: Date(),
            scope: scope,
            oldPercent: oldVal,
            newPercent: newVal,
            deltaPercent: delta,
            remainingPercent: remaining,
            resetsAt: resetsAt
        )

        // Đưa vào đầu danh sách hiển thị
        history.insert(entry, at: 0)
        saveHistory()

        // Ghi thêm vào file text log đọc dạng line
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timeStr = f.string(from: entry.timestamp)
        let direction = delta > 0 ? "[- Tiêu thụ: \(String(format: "%.1f", delta))%]" : "[+ Hồi phục: \(String(format: "%.1f", abs(delta)))%]"
        let line = "[\(timeStr)] [\(scope)] \(direction) Mức dùng: \(String(format: "%.1f", oldVal))% -> \(String(format: "%.1f", newVal))% (Còn lại: \(String(format: "%.1f", remaining))%)\n"

        if let handle = try? FileHandle(forWritingTo: textLogURL) {
            handle.seekToEndOfFile()
            if let d = line.data(using: .utf8) {
                handle.write(d)
            }
            try? handle.close()
        } else {
            try? line.data(using: .utf8)?.write(to: textLogURL)
        }
    }

    func clearHistory() {
        history.removeAll()
        try? FileManager.default.removeItem(at: logFileURL)
        try? FileManager.default.removeItem(at: textLogURL)
    }

    func openLogFolder() {
        let dir = logFileURL.deletingLastPathComponent()
        NSWorkspace.shared.open(dir)
    }
}
