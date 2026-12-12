import AppKit
import CryptoKit
import Foundation

enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable = "stable"
    case beta = "beta"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .stable: return "Stable"
        case .beta: return "Beta"
        }
    }
}

struct UpdateAsset: Codable, Sendable {
    let url: String
    let sha256: String
    let version: String?
}

struct UpdateManifest: Codable, Sendable {
    let version: String
    let channel: String?
    let published_at: String?
    let notes: String?
    let macos: UpdateAsset?
    let extensionAsset: UpdateAsset?

    enum CodingKeys: String, CodingKey {
        case version
        case channel
        case published_at
        case notes
        case macos
        case extensionAsset = "extension"
    }
}

private struct GitHubReleaseAsset: Decodable {
    let name: String
    let browser_download_url: String
}

private struct GitHubRelease: Decodable {
    let tag_name: String
    let draft: Bool?
    let prerelease: Bool?
    let assets: [GitHubReleaseAsset]?
}

struct SemVer: Comparable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let preRelease: [String]

    init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        // Strip build metadata (+...)
        if let plusIdx = s.firstIndex(of: "+") {
            s = String(s[..<plusIdx])
        }
        let dashParts = s.split(separator: "-", maxSplits: 1).map(String.init)
        let coreParts = dashParts[0].split(separator: ".").compactMap { Int($0) }
        guard coreParts.count >= 2 else { return nil }
        self.major = coreParts[0]
        self.minor = coreParts[1]
        self.patch = coreParts.count >= 3 ? coreParts[2] : 0
        if dashParts.count > 1, !dashParts[1].isEmpty {
            self.preRelease = dashParts[1].split(separator: ".").map(String.init)
        } else {
            self.preRelease = []
        }
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Stable release (empty preRelease) > any pre-release
        if lhs.preRelease.isEmpty && rhs.preRelease.isEmpty { return false }
        if lhs.preRelease.isEmpty { return false }
        if rhs.preRelease.isEmpty { return true }

        let count = max(lhs.preRelease.count, rhs.preRelease.count)
        for i in 0..<count {
            if i >= lhs.preRelease.count { return true }
            if i >= rhs.preRelease.count { return false }
            let a = lhs.preRelease[i]
            let b = rhs.preRelease[i]
            if a == b { continue }
            if let ai = Int(a), let bi = Int(b) {
                return ai < bi
            }
            return a < b
        }
        return false
    }
}

/// In-app Auto-Updater & Extension 0-Click updater via GitHub Releases (`dbao8425/UsageFollow`).
@MainActor
final class UpdaterService: ObservableObject {
    static let currentVersion = "2.7.5-beta-3"
    static let currentExtensionVersion = "2.7.7"
    private static let repo = "dbao8425/UsageFollow"

    @Published var channel: UpdateChannel = .stable
    @Published var checking = false
    @Published var downloading = false
    @Published var downloadProgress: Double = 0
    @Published var statusText: String?
    @Published var error: String?
    @Published var availableManifest: UpdateManifest?
    @Published var lastCheckedAt: Date?

    private let db: UsageDatabase
    private var periodicTimer: Timer?
    private var initialCheckTask: Task<Void, Never>?

    var hasUpdate: Bool { availableManifest != nil }

    static var extensionDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("UsageFollow", isDirectory: true)
            .appendingPathComponent("extension", isDirectory: true)
    }

    init(db: UsageDatabase) {
        self.db = db
        if let saved = db.getSyncState("update_channel"), let ch = UpdateChannel(rawValue: saved) {
            self.channel = ch
        } else {
            self.channel = .stable
        }
    }

    func start() {
        ensureExtensionDirectory()
        initialCheckTask?.cancel()
        initialCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000) // 10s after launch
            guard !Task.isCancelled else { return }
            await self?.checkForUpdates(silent: true)
        }

        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkForUpdates(silent: true)
            }
        }
    }

    func stop() {
        initialCheckTask?.cancel()
        periodicTimer?.invalidate()
        periodicTimer = nil
    }

    func setChannel(_ newChannel: UpdateChannel) {
        channel = newChannel
        db.setSyncState("update_channel", newChannel.rawValue)
        Task { await checkForUpdates(silent: false) }
    }

    func ensureExtensionDirectory() {
        try? FileManager.default.createDirectory(at: Self.extensionDirectory, withIntermediateDirectories: true)
    }

    func openExtensionFolder() {
        ensureExtensionDirectory()
        NSWorkspace.shared.open(Self.extensionDirectory)
    }

    func checkForUpdates(silent: Bool = false) async {
        guard !checking, !downloading else { return }
        checking = true
        if !silent {
            error = nil
            statusText = "Đang kiểm tra cập nhật..."
        }
        defer {
            checking = false
            lastCheckedAt = Date()
        }

        do {
            let manifest = try await fetchLatestManifest(channel: channel)
            guard let remoteVer = SemVer(manifest.version),
                  let localVer = SemVer(Self.currentVersion) else {
                if !silent {
                    error = "Phiên bản manifest không hợp lệ: \(manifest.version)"
                }
                return
            }

            if remoteVer > localVer {
                availableManifest = manifest
                statusText = "Có bản mới v\(manifest.version)"
                error = nil
            } else {
                availableManifest = nil
                if !silent {
                    statusText = "Bạn đang dùng bản mới nhất (v\(Self.currentVersion))."
                }
            }
        } catch {
            if !silent {
                self.error = "Không kiểm tra được cập nhật: \(error.localizedDescription)"
                self.statusText = nil
            }
        }
    }

    func downloadAndInstall() async {
        guard let manifest = availableManifest else { return }
        guard let macAsset = manifest.macos else {
            error = "Bản phát hành chưa có gói macOS."
            return
        }
        guard !downloading else { return }

        let currentAppURL = Bundle.main.bundleURL
        guard currentAppURL.pathExtension == "app" else {
            error = "Chỉ tự cập nhật khi chạy từ UsageFollow.app (không phải binary dev)."
            return
        }

        downloading = true
        downloadProgress = 0
        error = nil
        statusText = "Đang tải UsageFollow v\(manifest.version)..."

        let workDir = URL(fileURLWithPath: "/tmp/UsageFollowUpdate/\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            // 1. Download macOS zip with progress
            let macZipURL = workDir.appendingPathComponent("UsageFollow-macOS.zip")
            try await downloadFile(from: macAsset.url, to: macZipURL) { [weak self] frac in
                Task { @MainActor in
                    self?.downloadProgress = frac * 0.75
                }
            }

            // 2. Verify SHA-256
            statusText = "Đang xác thực SHA-256..."
            let actualHash = try Self.sha256File(macZipURL)
            guard actualHash.caseInsensitiveCompare(macAsset.sha256.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame else {
                throw UpdaterError.checksumMismatch("macOS zip SHA-256 không khớp.")
            }

            // 3. Extract with ditto -xk
            statusText = "Đang giải nén UsageFollow.app..."
            downloadProgress = 0.80
            let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try await runProcess("/usr/bin/ditto", ["-xk", macZipURL.path, extractDir.path])

            guard let newAppURL = findAppBundle(in: extractDir) else {
                throw UpdaterError.invalidArchive("Không tìm thấy UsageFollow.app trong gói tải về.")
            }

            // 4. Verify codesign
            statusText = "Đang kiểm tra chữ ký ứng dụng..."
            downloadProgress = 0.85
            try await runProcess("/usr/bin/codesign", ["--verify", "--deep", newAppURL.path])

            // 5. Optional: Download & update Extension 0-Click directory
            if let extAsset = manifest.extensionAsset {
                statusText = "Đang cập nhật Browser Extension..."
                downloadProgress = 0.90
                let extZipURL = workDir.appendingPathComponent("UsageFollow-Extension.zip")
                try await downloadFile(from: extAsset.url, to: extZipURL, onProgress: nil)
                let extHash = try Self.sha256File(extZipURL)
                guard extHash.caseInsensitiveCompare(extAsset.sha256.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame else {
                    throw UpdaterError.checksumMismatch("Extension zip SHA-256 không khớp.")
                }
                try await installExtensionArchive(extZipURL, workDir: workDir)
            }

            // 6. Launch background swap script with .bak rollback and relaunch
            statusText = "Đang cài đặt và khởi động lại..."
            downloadProgress = 1.0
            try launchSwapScript(currentApp: currentAppURL, newApp: newAppURL)
            NSApp.terminate(nil)
        } catch {
            self.error = error.localizedDescription
            self.statusText = nil
            self.downloading = false
        }
    }

    // MARK: - Networking & Helpers

    enum UpdaterError: LocalizedError {
        case network(String)
        case noManifest
        case checksumMismatch(String)
        case invalidArchive(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .network(let m): return m
            case .noManifest: return "Không tìm thấy update-manifest.json trong GitHub Release."
            case .checksumMismatch(let m): return m
            case .invalidArchive(let m): return m
            case .commandFailed(let m): return m
            }
        }
    }

    private func fetchLatestManifest(channel: UpdateChannel) async throws -> UpdateManifest {
        let apiURLString: String
        switch channel {
        case .stable:
            apiURLString = "https://api.github.com/repos/\(Self.repo)/releases/latest"
        case .beta:
            apiURLString = "https://api.github.com/repos/\(Self.repo)/releases?per_page=10"
        }

        guard let url = URL(string: apiURLString) else {
            throw UpdaterError.network("URL GitHub Releases không hợp lệ.")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("UsageFollow-macOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw UpdaterError.network("GitHub API trả về HTTP \(code).")
        }

        var manifestURLString: String?
        if channel == .stable {
            let rel = try JSONDecoder().decode(GitHubRelease.self, from: data)
            manifestURLString = rel.assets?.first(where: { $0.name == "update-manifest.json" })?.browser_download_url
        } else {
            let rels = try JSONDecoder().decode([GitHubRelease].self, from: data)
            let candidates = rels.filter { ($0.draft ?? false) == false }
            var bestVer: SemVer?
            for rel in candidates {
                guard let asset = rel.assets?.first(where: { $0.name == "update-manifest.json" }) else { continue }
                if let sv = SemVer(rel.tag_name) {
                    if bestVer == nil || sv > bestVer! {
                        bestVer = sv
                        manifestURLString = asset.browser_download_url
                    }
                } else if manifestURLString == nil {
                    manifestURLString = asset.browser_download_url
                }
            }
        }

        guard let mStr = manifestURLString, let mURL = URL(string: mStr) else {
            throw UpdaterError.noManifest
        }

        var mReq = URLRequest(url: mURL, timeoutInterval: 20)
        mReq.setValue("UsageFollow-macOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let (mData, mResp) = try await URLSession.shared.data(for: mReq)
        guard let mHttp = mResp as? HTTPURLResponse, (200..<300).contains(mHttp.statusCode) else {
            throw UpdaterError.network("Không tải được update-manifest.json.")
        }
        return try JSONDecoder().decode(UpdateManifest.self, from: mData)
    }

    private func downloadFile(from urlString: String, to destination: URL, onProgress: ((Double) -> Void)?) async throws {
        guard let url = URL(string: urlString) else {
            throw UpdaterError.network("URL tải về không hợp lệ.")
        }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.setValue("UsageFollow-macOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw UpdaterError.network("Tải gói thất bại (HTTP \(code)).")
        }

        let expected = response.expectedContentLength
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let fh = try FileHandle(forWritingTo: destination)
        defer { try? fh.close() }

        var buffer = Data()
        buffer.reserveCapacity(65536)
        var received: Int64 = 0

        for try await byte in asyncBytes {
            buffer.append(byte)
            received += 1
            if buffer.count >= 65536 {
                try fh.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if expected > 0 {
                    onProgress?(min(1.0, Double(received) / Double(expected)))
                }
            }
        }
        if !buffer.isEmpty {
            try fh.write(contentsOf: buffer)
        }
        onProgress?(1.0)
    }

    private static func sha256File(_ url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = try fh.read(upToCount: 65536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func findAppBundle(in dir: URL) -> URL? {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            if let direct = items.first(where: { $0.pathExtension == "app" }) {
                return direct
            }
            for item in items {
                if let sub = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil),
                   let found = sub.first(where: { $0.pathExtension == "app" }) {
                    return found
                }
            }
        }
        return nil
    }

    private func installExtensionArchive(_ zipURL: URL, workDir: URL) async throws {
        let staging = workDir.appendingPathComponent("ext_stage", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try await runProcess("/usr/bin/ditto", ["-xk", zipURL.path, staging.path])

        let fm = FileManager.default
        let sourceDir: URL
        let nested = staging.appendingPathComponent("extension", isDirectory: true)
        if fm.fileExists(atPath: nested.appendingPathComponent("manifest.json").path) {
            sourceDir = nested
        } else {
            sourceDir = staging
        }

        let targetDir = Self.extensionDirectory
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        if let existing = try? fm.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil) {
            for item in existing {
                try? fm.removeItem(at: item)
            }
        }
        let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
        for item in items where !item.lastPathComponent.hasPrefix("__MACOSX") {
            let dst = targetDir.appendingPathComponent(item.lastPathComponent)
            try fm.copyItem(at: item, to: dst)
        }
    }

    private func runProcess(_ path: String, _ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: path)
                proc.arguments = args
                let errPipe = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume()
                    } else {
                        let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                        cont.resume(throwing: UpdaterError.commandFailed("\(path) lỗi (\(proc.terminationStatus)): \(errStr.prefix(180))"))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func launchSwapScript(currentApp: URL, newApp: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptURL = URL(fileURLWithPath: "/tmp/UsageFollowUpdate/swap_\(pid).sh")
        let script = """
        #!/bin/zsh
        OLD_PID="$1"
        CURRENT_APP="$2"
        NEW_APP="$3"
        BAK_APP="${CURRENT_APP}.bak"
        for i in {1..100}; do
            kill -0 "$OLD_PID" 2>/dev/null || break
            sleep 0.1
        done
        rm -rf "$BAK_APP"
        if mv "$CURRENT_APP" "$BAK_APP"; then
            if mv "$NEW_APP" "$CURRENT_APP"; then
                rm -rf "$BAK_APP"
                open "$CURRENT_APP"
                rm -f "$0"
                exit 0
            else
                mv "$BAK_APP" "$CURRENT_APP"
                open "$CURRENT_APP"
                rm -f "$0"
                exit 1
            fi
        fi
        open "$CURRENT_APP"
        rm -f "$0"
        exit 1
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [scriptURL.path, "\(pid)", currentApp.path, newApp.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }
}
