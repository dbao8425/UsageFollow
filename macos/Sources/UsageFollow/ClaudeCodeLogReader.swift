import Foundation

struct TokenWindowStats: Sendable {
    var turns: Int = 0
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var thinkingTokens: Int64 = 0
    var cacheReadTokens: Int64 = 0
    var cacheCreationTokens: Int64 = 0

    var totalTokens: Int64 {
        inputTokens + outputTokens + cacheReadTokens + cacheCreationTokens
    }

    var billableIOTokens: Int64 {
        inputTokens + outputTokens
    }
}

struct ModelTokenSummary: Identifiable, Sendable {
    var id: String { "\(model)|\(effort)" }
    let model: String
    let effort: String
    var turns: Int
    var inputTokens: Int64
    var outputTokens: Int64
    var thinkingTokens: Int64
    var cacheReadTokens: Int64
    var totalTokens: Int64
}

struct ClaudeCodeSessionInfo: Identifiable, Sendable {
    var id: String { sessionId }
    let sessionId: String
    let title: String
    let cwd: String?
    let gitBranch: String?
    let lastModel: String
    let lastEffort: String
    let turns: Int
    let totalTokens: Int64
    let lastActiveDisplay: String
}

struct ClaudeCodeLatestTurn: Sendable {
    let timestamp: Date
    let sessionId: String
    let title: String
    let model: String
    let effort: String
    let promptContent: String?
    let project: String?
}

struct ClaudeCodeLogSummary: Sendable {
    var hasLogs: Bool = false
    var fileCount: Int = 0
    var window5h: TokenWindowStats = TokenWindowStats()
    var window7d: TokenWindowStats = TokenWindowStats()
    var modelBreakdown7d: [ModelTokenSummary] = []
    var recentSessions: [ClaudeCodeSessionInfo] = []

    static let empty = ClaudeCodeLogSummary()
}

func formatTokenCount(_ n: Int64) -> String {
    if n >= 1_000_000 {
        return String(format: "%.2fM", Double(n) / 1_000_000.0)
    } else if n >= 1_000 {
        return String(format: "%.1fK", Double(n) / 1_000.0)
    }
    return "\(n)"
}

enum ClaudeCodeLogReader {
    private struct DedupedTurn {
        let timestamp: Date
        let sessionId: String
        let cwd: String?
        let gitBranch: String?
        let model: String
        let effort: String
        let inputTokens: Int64
        let outputTokens: Int64
        let thinkingTokens: Int64
        let cacheReadTokens: Int64
        let cacheCreationTokens: Int64
    }

    private struct SessionAgg {
        var cwd: String?
        var gitBranch: String?
        var lastModel: String
        var lastEffort: String
        var lastTs: Date
        var turns: Int
        var totalTokens: Int64
    }

    private static func parseISO8601(_ s: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }

    private static func formatClaudeModel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Claude Code" }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("claude-") else { return trimmed }
        var parts = lower.split(separator: "-").dropFirst().map(String.init)
        if let last = parts.last, last == "latest" || (last.count == 8 && last.allSatisfy(\.isNumber)) {
            parts.removeLast()
        }
        guard !parts.isEmpty else { return "Claude" }
        let cap: (String) -> String = { $0.prefix(1).uppercased() + $0.dropFirst() }
        if parts[0].allSatisfy(\.isNumber) {
            let nums = parts.prefix { $0.allSatisfy(\.isNumber) }
            let rest = parts.dropFirst(nums.count).map(cap)
            return (["Claude", nums.joined(separator: ".")] + rest).joined(separator: " ")
        } else {
            let family = cap(parts[0])
            let nums = parts.dropFirst().prefix { $0.allSatisfy(\.isNumber) }
            let rest = parts.dropFirst(1 + nums.count).map(cap)
            var out = "Claude \(family)"
            if !nums.isEmpty { out += " " + nums.joined(separator: ".") }
            if !rest.isEmpty { out += " " + rest.joined(separator: " ") }
            return out
        }
    }

    private static func normalizeEffort(_ raw: String?) -> String? {
        guard let r = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else { return nil }
        switch r.lowercased() {
        case "xhigh", "extra_high", "extra-high", "extra high": return "Extra High"
        case "max": return "Max"
        case "high": return "High"
        case "medium", "med": return "Medium"
        case "low": return "Low"
        case "minimal", "min": return "Minimal"
        case "extended", "extended_thinking", "extended thinking", "thinking": return "Extended Thinking"
        case "standard", "normal", "default": return "Standard"
        case "auto": return "Auto"
        default: return r.prefix(1).uppercased() + r.dropFirst().lowercased()
        }
    }

    static func readSettingsEffort() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let e = normalizeEffort(obj["effortLevel"] as? String ?? obj["effort"] as? String) {
            return e
        }
        if let ms = obj["modelSettings"] as? [String: Any] {
            if let e = normalizeEffort(ms["effortLevel"] as? String ?? ms["effort"] as? String) {
                return e
            }
            for (_, v) in ms {
                if let sub = v as? [String: Any],
                   let e = normalizeEffort(sub["effortLevel"] as? String ?? sub["effort"] as? String) {
                    return e
                }
            }
        }
        if (obj["alwaysThinkingEnabled"] as? Bool) == true {
            return "Extended Thinking"
        }
        return nil
    }

    private static func extractEffort(rawField: String?, modelName: String, hasThinkingBlock: Bool = false) -> String {
        if let norm = normalizeEffort(rawField), norm != "Auto" {
            return norm
        }
        let tokens = modelName.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if tokens.contains("xhigh") || tokens.contains("extrahigh") { return "Extra High" }
        if tokens.contains("max") { return "Max" }
        if tokens.contains("high") { return "High" }
        if tokens.contains("medium") || tokens.contains("med") { return "Medium" }
        if tokens.contains("low") { return "Low" }
        if tokens.contains("minimal") { return "Minimal" }
        if tokens.contains("thinking") { return "Extended Thinking" }
        if tokens.contains("fast") || tokens.contains("flash") { return "Fast" }
        if hasThinkingBlock { return "Extended Thinking" }
        return readSettingsEffort() ?? "Standard"
    }

    private static func int64Val(_ v: Any?) -> Int64 {
        if let n = v as? Int64 { return n }
        if let n = v as? Int { return Int64(n) }
        if let n = v as? NSNumber { return n.int64Value }
        return 0
    }

    private struct CachedLogFile {
        let mtime: Date
        let fileSize: Int64
        let titles: [String: String]
        let turns: [String: DedupedTurn]
    }

    private static let cacheLock = NSLock()
    private static var fileCache: [String: CachedLogFile] = [:]

    private static func cachedTitle(for sessionId: String) -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        for entry in fileCache.values {
            if let title = entry.titles[sessionId] { return title }
        }
        return nil
    }

    /// Reads at most the last `maxBytes` of a file, dropping a partial leading line when truncated.
    private static func readTailText(url: URL, maxBytes: Int) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        let truncated = fileSize > UInt64(maxBytes)
        if truncated {
            try? fh.seek(toOffset: fileSize - UInt64(maxBytes))
        } else {
            try? fh.seek(toOffset: 0)
        }
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        if truncated, let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }
        return text
    }

    static func readLocalSummary() -> ClaudeCodeLogSummary {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)

        guard fm.fileExists(atPath: root.path) else {
            return .empty
        }

        let now = Date()
        let cutoffFile = now.addingTimeInterval(-8 * 24 * 3600)
        let cutoff7d = now.addingTimeInterval(-7 * 24 * 3600)
        let cutoff5h = now.addingTimeInterval(-5 * 3600)

        var jsonlFiles: [(url: URL, mtime: Date, fileSize: Int64)] = []
        if let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension.lowercased() == "jsonl" else { continue }
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mtime = vals?.contentModificationDate ?? .distantPast
                if mtime < cutoffFile {
                    continue
                }
                let size = Int64(vals?.fileSize ?? 0)
                jsonlFiles.append((url, mtime, size))
            }
        }

        guard !jsonlFiles.isEmpty else { return .empty }

        let activePaths = Set(jsonlFiles.map { $0.url.path })
        var titlesBySession: [String: String] = [:]
        var turnsByMsgId: [String: DedupedTurn] = [:]

        for item in jsonlFiles {
            let path = item.url.path
            cacheLock.lock()
            let cached = fileCache[path]
            cacheLock.unlock()

            if let cached, cached.mtime == item.mtime, cached.fileSize == item.fileSize {
                for (sid, t) in cached.titles { titlesBySession[sid] = t }
                for (msgId, turn) in cached.turns where turn.timestamp >= cutoff7d {
                    if let existing = turnsByMsgId[msgId] {
                        if turn.outputTokens > existing.outputTokens
                            || (turn.outputTokens == existing.outputTokens && turn.timestamp >= existing.timestamp) {
                            turnsByMsgId[msgId] = turn
                        }
                    } else {
                        turnsByMsgId[msgId] = turn
                    }
                }
                continue
            }

            var fileTitles: [String: String] = [:]
            var fileTurns: [String: DedupedTurn] = [:]
            let fallbackSession = item.url.deletingPathExtension().lastPathComponent

            autoreleasepool {
                guard let content = try? String(contentsOf: item.url, encoding: .utf8) else { return }
                content.enumerateLines { line, _ in
                    // Fast pre-filter: skip bulky user/tool_result lines without invoking JSONSerialization.
                    guard line.contains("\"assistant\"") || line.contains("\"custom-title\"") else { return }
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("{"),
                          let data = trimmed.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { return }

                    let recType = obj["type"] as? String ?? ""
                    let sidRaw = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sessionId = (sidRaw?.isEmpty == false) ? sidRaw! : fallbackSession

                    if recType == "custom-title" {
                        if let title = (obj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !title.isEmpty {
                            fileTitles[sessionId] = title
                        }
                        return
                    }

                    guard recType == "assistant",
                          let msg = obj["message"] as? [String: Any],
                          let usage = msg["usage"] as? [String: Any],
                          let tsStr = obj["timestamp"] as? String,
                          let ts = parseISO8601(tsStr),
                          ts >= cutoffFile
                    else { return }

                    let inputTok = int64Val(usage["input_tokens"])
                    let outputTok = int64Val(usage["output_tokens"])
                    let cacheReadTok = int64Val(usage["cache_read_input_tokens"])
                    let cacheCreateTok = int64Val(usage["cache_creation_input_tokens"])
                    let outDetails = usage["output_tokens_details"] as? [String: Any]
                    let thinkingTok = int64Val(outDetails?["thinking_tokens"] ?? usage["thinking_tokens"])

                    if inputTok == 0 && outputTok == 0 && cacheReadTok == 0 && cacheCreateTok == 0 {
                        return
                    }

                    let rawModel = (msg["model"] as? String) ?? "Claude Code"
                    let model = formatClaudeModel(rawModel)
                    let outCfg = msg["output_config"] as? [String: Any]
                    let thinkMeta = obj["thinkingMetadata"] as? [String: Any]
                    let rawEffort = (obj["perTurnEffort"] as? String)
                        ?? (obj["effort"] as? String)
                        ?? (obj["effortLevel"] as? String)
                        ?? (thinkMeta?["level"] as? String)
                        ?? (outCfg?["effort"] as? String)
                    let msgBlocks = msg["content"] as? [[String: Any]] ?? []
                    let hasThinking = msgBlocks.contains { ($0["type"] as? String) == "thinking" }
                    let effort = extractEffort(rawField: rawEffort, modelName: rawModel, hasThinkingBlock: hasThinking)

                    let cwd = (obj["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let gitBranch = (obj["gitBranch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

                    let msgId = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (obj["uuid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "\(sessionId):\(tsStr):\(outputTok)"

                    let turn = DedupedTurn(
                        timestamp: ts,
                        sessionId: sessionId,
                        cwd: (cwd?.isEmpty == false) ? cwd : nil,
                        gitBranch: (gitBranch?.isEmpty == false) ? gitBranch : nil,
                        model: model,
                        effort: effort,
                        inputTokens: inputTok,
                        outputTokens: outputTok,
                        thinkingTokens: thinkingTok,
                        cacheReadTokens: cacheReadTok,
                        cacheCreationTokens: cacheCreateTok
                    )

                    if let existing = fileTurns[msgId] {
                        if turn.outputTokens > existing.outputTokens
                            || (turn.outputTokens == existing.outputTokens && turn.timestamp >= existing.timestamp) {
                            fileTurns[msgId] = turn
                        }
                    } else {
                        fileTurns[msgId] = turn
                    }
                }
            }

            cacheLock.lock()
            fileCache[path] = CachedLogFile(mtime: item.mtime, fileSize: item.fileSize, titles: fileTitles, turns: fileTurns)
            cacheLock.unlock()

            for (sid, t) in fileTitles { titlesBySession[sid] = t }
            for (msgId, turn) in fileTurns where turn.timestamp >= cutoff7d {
                if let existing = turnsByMsgId[msgId] {
                    if turn.outputTokens > existing.outputTokens
                        || (turn.outputTokens == existing.outputTokens && turn.timestamp >= existing.timestamp) {
                        turnsByMsgId[msgId] = turn
                    }
                } else {
                    turnsByMsgId[msgId] = turn
                }
            }
        }

        cacheLock.lock()
        fileCache = fileCache.filter { activePaths.contains($0.key) }
        cacheLock.unlock()

        var win5h = TokenWindowStats()
        var win7d = TokenWindowStats()
        var byModel: [String: ModelTokenSummary] = [:]
        var bySession: [String: SessionAgg] = [:]

        for t in turnsByMsgId.values {
            win7d.turns += 1
            win7d.inputTokens += t.inputTokens
            win7d.outputTokens += t.outputTokens
            win7d.thinkingTokens += t.thinkingTokens
            win7d.cacheReadTokens += t.cacheReadTokens
            win7d.cacheCreationTokens += t.cacheCreationTokens

            if t.timestamp >= cutoff5h {
                win5h.turns += 1
                win5h.inputTokens += t.inputTokens
                win5h.outputTokens += t.outputTokens
                win5h.thinkingTokens += t.thinkingTokens
                win5h.cacheReadTokens += t.cacheReadTokens
                win5h.cacheCreationTokens += t.cacheCreationTokens
            }

            let turnTotal = t.inputTokens + t.outputTokens + t.cacheReadTokens + t.cacheCreationTokens
            let mKey = "\(t.model)|\(t.effort)"
            if var cur = byModel[mKey] {
                cur.turns += 1
                cur.inputTokens += t.inputTokens
                cur.outputTokens += t.outputTokens
                cur.thinkingTokens += t.thinkingTokens
                cur.cacheReadTokens += t.cacheReadTokens
                cur.totalTokens += turnTotal
                byModel[mKey] = cur
            } else {
                byModel[mKey] = ModelTokenSummary(
                    model: t.model,
                    effort: t.effort,
                    turns: 1,
                    inputTokens: t.inputTokens,
                    outputTokens: t.outputTokens,
                    thinkingTokens: t.thinkingTokens,
                    cacheReadTokens: t.cacheReadTokens,
                    totalTokens: turnTotal
                )
            }

            if var s = bySession[t.sessionId] {
                s.turns += 1
                s.totalTokens += turnTotal
                if t.timestamp >= s.lastTs {
                    s.lastTs = t.timestamp
                    s.lastModel = t.model
                    s.lastEffort = t.effort
                    if let c = t.cwd { s.cwd = c }
                    if let b = t.gitBranch { s.gitBranch = b }
                }
                bySession[t.sessionId] = s
            } else {
                bySession[t.sessionId] = SessionAgg(
                    cwd: t.cwd,
                    gitBranch: t.gitBranch,
                    lastModel: t.model,
                    lastEffort: t.effort,
                    lastTs: t.timestamp,
                    turns: 1,
                    totalTokens: turnTotal
                )
            }
        }

        let breakdown = byModel.values
            .sorted { $0.totalTokens > $1.totalTokens }
            .prefix(6)
            .map { $0 }

        let df = DateFormatter()
        df.dateFormat = "dd/MM HH:mm"

        let sessions = bySession
            .sorted { $0.value.lastTs > $1.value.lastTs }
            .prefix(5)
            .map { sid, agg -> ClaudeCodeSessionInfo in
                let folderName = agg.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
                let title = titlesBySession[sid] ?? folderName ?? "Phiên \(String(sid.prefix(8)))"
                return ClaudeCodeSessionInfo(
                    sessionId: sid,
                    title: title,
                    cwd: agg.cwd,
                    gitBranch: agg.gitBranch,
                    lastModel: agg.lastModel,
                    lastEffort: agg.lastEffort,
                    turns: agg.turns,
                    totalTokens: agg.totalTokens,
                    lastActiveDisplay: df.string(from: agg.lastTs)
                )
            }

        return ClaudeCodeLogSummary(
            hasLogs: win7d.turns > 0,
            fileCount: jsonlFiles.count,
            window5h: win5h,
            window7d: win7d,
            modelBreakdown7d: breakdown,
            recentSessions: sessions
        )
    }

    /// What the user typed in one "user" log record, readable: typed text as is, attachments and shell commands
    /// marked, wrappers added by Claude Code removed. nil when the record holds nothing from a turn.
    enum LoggedPrompt: Equatable {
        case text(String)
        /// Written right after the prompt it belongs to.
        case imageNote
    }

    static func loggedPrompt(_ obj: [String: Any]) -> LoggedPrompt? {
        guard obj["isSidechain"] as? Bool != true, obj["isCompactSummary"] as? Bool != true else { return nil }
        let content = (obj["message"] as? [String: Any])?["content"] ?? obj["content"]
        var texts: [String] = []
        var marks: [String] = []
        if let s = content as? String {
            texts = [s]
        } else if let blocks = content as? [[String: Any]] {
            for block in blocks {
                switch block["type"] as? String {
                case "text", nil: if let t = block["text"] as? String { texts.append(t) }
                case "image": if !marks.contains("[Ảnh]") { marks.append("[Ảnh]") }
                case "document": if !marks.contains("[File]") { marks.append("[File]") }
                default: break
                }
            }
        }
        let raw = texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if obj["isMeta"] as? Bool == true { return raw.hasPrefix("[Image") ? .imageNote : nil }
        let clean = ([readablePrompt(raw)] + marks).filter { !$0.isEmpty }.joined(separator: " ")
        return clean.isEmpty ? nil : .text(clean)
    }

    static func readablePrompt(_ raw: String) -> String {
        if raw.contains("<task-notification>") { return "Thông báo tự động" }
        if raw.hasPrefix("<local-command") || raw.hasPrefix("[Request interrupted") { return "" }
        func inner(_ tag: String) -> String? {
            guard let open = raw.range(of: "<\(tag)>"),
                  let close = raw.range(of: "</\(tag)>", range: open.upperBound..<raw.endIndex) else { return nil }
            return raw[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let command = inner("bash-input") { return "Lệnh: \(command)" }
        if let name = inner("command-name") {
            return "Lệnh: \(name) \(inner("command-args") ?? "")".trimmingCharacters(in: .whitespaces)
        }
        var text = raw
        for pattern in [#"(?s)<system-reminder>.*?</system-reminder>"#, #"(?s)<!--.*?-->"#, #"</?pasted_content[^>]*>"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prompts of one session with their times, and the folder it worked in.
    struct SessionPrompts: Sendable {
        var prompts: [(time: Date, text: String)] = []
        var project: String?
    }

    static func readPrompts(sessionId: String) -> SessionPrompts? {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        guard let url = folders.map({ $0.appendingPathComponent("\(sessionId).jsonl") })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var out = SessionPrompts()
        content.enumerateLines { line, _ in
            guard line.contains("\"type\":\"user\"") || out.project == nil,
                  let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
            if out.project == nil { out.project = projectName(cwd: obj["cwd"] as? String) }
            guard obj["type"] as? String == "user", let time = parseISO8601(obj["timestamp"] as? String ?? "") else { return }
            switch loggedPrompt(obj) {
            case .text(let text): out.prompts.append((time, text))
            case .imageNote: if let last = out.prompts.indices.last { out.prompts[last].text = withImageMark(out.prompts[last].text) }
            case nil: break
            }
        }
        return out
    }

    static func withImageMark(_ text: String) -> String { text.contains("[Ảnh]") ? text : text + " [Ảnh]" }

    /// Claude Code works in a folder; its name is the project. Worktrees count as their repository.
    static func projectName(cwd: String?) -> String? {
        guard var path = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        if let range = path.range(of: "/.claude/worktrees/") { path = String(path[..<range.lowerBound]) }
        let name = URL(fileURLWithPath: path).lastPathComponent
        // The Claude app gives chats without a folder a temporary "scratch-<date>-<id>" one.
        return name.isEmpty || name == "/" || name.hasPrefix("scratch-") ? nil : name
    }

    /// Returns the most recent Claude Code CLI turn within `maxAgeSeconds`, including exact model, effort, and user prompt.
    static func readLatestTurn(maxAgeSeconds: TimeInterval = 600) -> ClaudeCodeLatestTurn? {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)

        guard fm.fileExists(atPath: root.path) else { return nil }

        let now = Date()
        let cutoff = now.addingTimeInterval(-maxAgeSeconds)

        var candidates: [(URL, Date)] = []
        if let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension.lowercased() == "jsonl" else { continue }
                if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   mtime >= cutoff {
                    candidates.append((url, mtime))
                }
            }
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.1 > $1.1 }

        var bestTurn: ClaudeCodeLatestTurn?

        for (url, _) in candidates.prefix(5) {
            // Read only the tail 2 MB so huge 50-100 MB session logs don't stall CPU or spike RAM.
            guard let content = readTailText(url: url, maxBytes: 2 * 1024 * 1024) else { continue }
            let fallbackSession = url.deletingPathExtension().lastPathComponent
            var sessionTitle: String? = cachedTitle(for: fallbackSession)
            var lastPrompt: String?
            var lastCwd: String?

            content.enumerateLines { line, _ in
                guard line.contains("\"assistant\"") || line.contains("\"user\"") || line.contains("\"custom-title\"") else { return }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return }

                let recType = obj["type"] as? String ?? ""
                let sidRaw = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sessionId = (sidRaw?.isEmpty == false) ? sidRaw! : fallbackSession
                if sessionTitle == nil, let cached = cachedTitle(for: sessionId) {
                    sessionTitle = cached
                }

                if let c = (obj["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                    lastCwd = c
                }

                if recType == "custom-title",
                   let t = (obj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !t.isEmpty {
                    sessionTitle = t
                    return
                }

                if recType == "user" {
                    switch loggedPrompt(obj) {
                    case .text(let text): lastPrompt = text
                    case .imageNote: lastPrompt = lastPrompt.map(withImageMark)
                    case nil: break
                    }
                    return
                }

                guard recType == "assistant",
                      let msg = obj["message"] as? [String: Any],
                      let tsStr = obj["timestamp"] as? String,
                      let ts = parseISO8601(tsStr),
                      ts >= cutoff
                else { return }

                let rawModel = (msg["model"] as? String) ?? ""
                guard !rawModel.isEmpty else { return }
                let model = formatClaudeModel(rawModel)
                let outCfg = msg["output_config"] as? [String: Any]
                let thinkMeta = obj["thinkingMetadata"] as? [String: Any]
                let rawEffort = (obj["perTurnEffort"] as? String)
                    ?? (obj["effort"] as? String)
                    ?? (obj["effortLevel"] as? String)
                    ?? (thinkMeta?["level"] as? String)
                    ?? (outCfg?["effort"] as? String)
                let msgBlocks = msg["content"] as? [[String: Any]] ?? []
                let hasThinking = msgBlocks.contains { ($0["type"] as? String) == "thinking" }
                let effort = extractEffort(rawField: rawEffort, modelName: rawModel, hasThinkingBlock: hasThinking)
                let folderName = lastCwd.map { URL(fileURLWithPath: $0).lastPathComponent }
                let title = sessionTitle ?? folderName ?? "Phiên \(String(sessionId.prefix(8)))"

                if bestTurn == nil || ts > bestTurn!.timestamp {
                    bestTurn = ClaudeCodeLatestTurn(
                        timestamp: ts,
                        sessionId: sessionId,
                        title: title,
                        model: model,
                        effort: effort,
                        promptContent: lastPrompt,
                        project: projectName(cwd: lastCwd)
                    )
                }
            }
        }

        return bestTurn
    }
}
