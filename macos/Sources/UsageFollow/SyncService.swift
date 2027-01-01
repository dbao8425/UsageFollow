import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation

enum SyncRetention: String, CaseIterable, Identifiable {
    case days90 = "90d"
    case days365 = "365d"
    case all = "all"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .days90: return "90 ngày"
        case .days365: return "1 năm"
        case .all: return "Tất cả"
        }
    }

    var days: Int? {
        switch self {
        case .days90: return 90
        case .days365: return 365
        case .all: return nil
        }
    }
}

struct SyncDeviceInfo: Codable, Identifiable, Equatable, Sendable {
    let device_id: String
    let device_name: String
    let os: String
    let last_seen: String

    var id: String { device_id }
}

private struct DevicesManifest: Codable, Sendable {
    var devices: [SyncDeviceInfo]
}

private struct DriveFileItem: Decodable, Sendable {
    let id: String
    let name: String
    let parents: [String]?
    let size: String?
    let md5Checksum: String?
    let modifiedTime: String?
    let trashed: Bool?
}

private struct DriveFileListResponse: Decodable {
    let files: [DriveFileItem]?
    let nextPageToken: String?
}

private struct DriveStartPageTokenResponse: Decodable {
    let startPageToken: String
}

private struct DriveChangeItem: Decodable {
    let fileId: String?
    let removed: Bool?
    let file: DriveFileItem?
}

private struct DriveChangesListResponse: Decodable {
    let nextPageToken: String?
    let newStartPageToken: String?
    let changes: [DriveChangeItem]?
}

/// Cross-device fast sync engine over Google Drive (`My Drive/UsageFollow/`).
/// Append-only per-device JSONL files + Drive Changes API + HTTP Range incremental pulls.
/// Strictly NEVER uploads session keys, OAuth tokens, or secrets.
@MainActor
final class SyncService: ObservableObject {
    @Published var signedIn: Bool = false
    @Published var signingIn: Bool = false
    @Published var syncing: Bool = false
    @Published var email: String?
    @Published var syncEnabled: Bool = true
    @Published var syncPrompts: Bool = true
    @Published var retention: SyncRetention = .days365
    @Published var lastSyncAt: Date?
    @Published var statusText: String?
    @Published var error: String?
    @Published var connectedDevices: [SyncDeviceInfo] = []

    @Published var clientId: String = ""
    @Published var clientSecret: String = ""

    private let db: UsageDatabase
    private var cancel = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var popoverVisible = false
    private var lastPruneAt: Date?
    private var lastCompressAt: Date?

    private nonisolated static let authURL = "https://accounts.google.com/o/oauth2/v2/auth"
    private nonisolated static let tokenURL = "https://oauth2.googleapis.com/token"
    private nonisolated static let scopes = "https://www.googleapis.com/auth/drive.file https://www.googleapis.com/auth/userinfo.email"

    private static let kClientId = "sync:google_client_id"
    private static let kClientSecret = "sync:google_client_secret"
    private static let kAccessToken = "sync:access_token"
    private static let kRefreshToken = "sync:refresh_token"
    private static let kExpiresAt = "sync:expires_at"

    private let cacheDir: URL

    init(db: UsageDatabase) {
        self.db = db
        self.cacheDir = db.dataDir.appendingPathComponent("sync_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        self.clientId = Keychain.get(Self.kClientId) ?? db.getSyncState("google_client_id") ?? ""
        self.clientSecret = Keychain.get(Self.kClientSecret) ?? ""
        self.email = db.getSyncState("sync_email")
        self.syncEnabled = (db.getSyncState("sync_enabled") ?? "1") != "0"
        self.syncPrompts = (db.getSyncState("sync_prompts") ?? "1") != "0"
        if let retRaw = db.getSyncState("sync_retention"), let ret = SyncRetention(rawValue: retRaw) {
            self.retention = ret
        }
        if let lastIso = db.getSyncState("last_sync_at") {
            self.lastSyncAt = ISO8601DateFormatter().date(from: lastIso)
        }
        self.signedIn = (Keychain.get(Self.kRefreshToken) != nil || Keychain.get(Self.kAccessToken) != nil) && !(email?.isEmpty ?? true)

        // Event-driven Push (~2s debounce on new DB event)
        db.localEventRecorded
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.pushPendingEvents()
                }
            }
            .store(in: &cancel)
    }

    func start() {
        schedulePollTimer()
        if signedIn && syncEnabled {
            Task { await syncNow() }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func setPopoverVisible(_ visible: Bool) {
        popoverVisible = visible
        schedulePollTimer()
        if visible && signedIn && syncEnabled {
            Task { await pullChanges() }
        }
    }

    private func schedulePollTimer() {
        pollTimer?.invalidate()
        let interval: TimeInterval = popoverVisible ? 8.0 : 45.0
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.signedIn, self.syncEnabled else { return }
                await self.pullChanges()
            }
        }
    }

    /// Signed in before, but Google ended the session.
    var needsSignInAgain: Bool { !signedIn && !(email?.isEmpty ?? true) }

    // MARK: - Settings

    func saveOAuthCredentials(clientId: String, clientSecret: String) {
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientId = cid
        self.clientSecret = csec
        if cid.isEmpty {
            Keychain.delete(Self.kClientId)
            db.setSyncState("google_client_id", nil)
        } else {
            Keychain.set(cid, for: Self.kClientId)
            db.setSyncState("google_client_id", cid)
        }
        if csec.isEmpty {
            Keychain.delete(Self.kClientSecret)
        } else {
            Keychain.set(csec, for: Self.kClientSecret)
        }
        error = nil
        statusText = "Đã lưu thông tin Google OAuth Client."
    }

    func setSyncPrompts(_ enabled: Bool) {
        syncPrompts = enabled
        db.setSyncState("sync_prompts", enabled ? "1" : "0")
    }

    func setRetention(_ newRetention: SyncRetention) {
        retention = newRetention
        db.setSyncState("sync_retention", newRetention.rawValue)
        applyRetentionIfNeeded(force: true)
    }

    func setSyncEnabled(_ enabled: Bool) {
        syncEnabled = enabled
        db.setSyncState("sync_enabled", enabled ? "1" : "0")
        if enabled && signedIn {
            Task { await syncNow() }
        }
    }

    // MARK: - Google OAuth Loopback

    func signIn() {
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else {
            error = "Vui lòng nhập Google OAuth Client ID trước khi đăng nhập."
            return
        }
        guard !signingIn else { return }
        signingIn = true
        error = nil
        statusText = "Đang mở trình duyệt đăng nhập Google..."

        Task { @MainActor [weak self] in
            let res = await Task.detached {
                Self.runOAuthLoopback(clientId: cid, clientSecret: csec)
            }.value
            guard let self else { return }
            self.signingIn = false
            switch res {
            case .success(let tokens):
                Keychain.set(tokens.accessToken, for: Self.kAccessToken)
                if let rt = tokens.refreshToken, !rt.isEmpty {
                    Keychain.set(rt, for: Self.kRefreshToken)
                }
                Keychain.set("\(tokens.expiresAt)", for: Self.kExpiresAt)
                self.signedIn = true
                self.error = nil
                self.statusText = "Đăng nhập thành công. Đang đồng bộ..."
                await self.fetchUserEmail(accessToken: tokens.accessToken)
                await self.syncNow()
            case .failure(let err):
                self.error = err.localizedDescription
                self.statusText = nil
            }
        }
    }

    func signOut() {
        Keychain.delete(Self.kAccessToken)
        Keychain.delete(Self.kRefreshToken)
        Keychain.delete(Self.kExpiresAt)
        db.setSyncState("sync_email", nil)
        db.setSyncState("drive_folder_id", nil)
        db.setSyncState("drive_page_token", nil)
        signedIn = false
        email = nil
        connectedDevices = []
        statusText = "Đã đăng xuất Google Sync."
        error = nil
    }

    private func validAccessToken() async throws -> String {
        let now = Int(Date().timeIntervalSince1970)
        if let token = Keychain.get(Self.kAccessToken),
           let expStr = Keychain.get(Self.kExpiresAt),
           let exp = Int(expStr),
           exp > now + 60, !token.isEmpty {
            return token
        }

        guard let refreshToken = Keychain.get(Self.kRefreshToken), !refreshToken.isEmpty else {
            expireSession()
            throw SyncError.sessionExpired
        }
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else {
            throw SyncError.auth("Thiếu Google OAuth Client ID.")
        }

        var params: [(String, String)] = [
            ("refresh_token", refreshToken),
            ("client_id", cid),
            ("grant_type", "refresh_token")
        ]
        if !csec.isEmpty {
            params.append(("client_secret", csec))
        }
        let refreshParams = params
        let refreshed = await Task.detached {
            Self.postTokenForm(refreshParams)
        }.value

        switch refreshed {
        case .success(let tokens):
            Keychain.set(tokens.accessToken, for: Self.kAccessToken)
            Keychain.set("\(tokens.expiresAt)", for: Self.kExpiresAt)
            if let rt = tokens.refreshToken, !rt.isEmpty {
                Keychain.set(rt, for: Self.kRefreshToken)
            }
            return tokens.accessToken
        case .failure(let err):
            if case SyncError.sessionExpired = err { expireSession() }
            throw err
        }
    }

    /// Drops the dead tokens so the UI offers sign-in again. Account, Drive folder and unsynced events are kept,
    /// so sync resumes where it stopped.
    private func expireSession() {
        Keychain.delete(Self.kAccessToken)
        Keychain.delete(Self.kRefreshToken)
        Keychain.delete(Self.kExpiresAt)
        signedIn = false
        statusText = nil
    }

    private func fetchUserEmail(accessToken: String) async {
        guard let url = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo") else { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let mail = json["email"] as? String, !mail.isEmpty {
            if let previous = email, previous != mail { // another account: its Drive folder is a different one
                db.setSyncState("drive_folder_id", nil)
                db.setSyncState("drive_page_token", nil)
            }
            self.email = mail
            db.setSyncState("sync_email", mail)
        }
    }

    // MARK: - Full Sync / Push / Pull

    func syncNow() async {
        guard signedIn, !syncing else { return }
        syncing = true
        error = nil
        defer { syncing = false }

        do {
            let token = try await validAccessToken()
            if email == nil || email?.isEmpty == true {
                await fetchUserEmail(accessToken: token)
            }
            let folderId = try await ensureUsageFollowFolder(token: token)
            try await pushPendingEventsInternal(token: token, folderId: folderId)
            try await pullChangesInternal(token: token, folderId: folderId, forceFullList: true)
            try await compressPreviousMonthsIfNeeded(token: token, folderId: folderId)
            applyRetentionIfNeeded(force: false)

            let now = Date()
            lastSyncAt = now
            db.setSyncState("last_sync_at", ISO8601DateFormatter().string(from: now))
            statusText = "Đã đồng bộ"
        } catch {
            self.error = error.localizedDescription
        }
    }

    func pushPendingEvents() async {
        guard signedIn, syncEnabled, !syncing else { return }
        let pending = db.unsyncedEvents(limit: 500)
        guard !pending.isEmpty else { return }

        syncing = true
        defer { syncing = false }
        do {
            let token = try await validAccessToken()
            let folderId = try await ensureUsageFollowFolder(token: token)
            try await pushPendingEventsInternal(token: token, folderId: folderId)
            let now = Date()
            lastSyncAt = now
            db.setSyncState("last_sync_at", ISO8601DateFormatter().string(from: now))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func pullChanges() async {
        guard signedIn, syncEnabled, !syncing else { return }
        syncing = true
        defer { syncing = false }
        do {
            let token = try await validAccessToken()
            let folderId = try await ensureUsageFollowFolder(token: token)
            try await pullChangesInternal(token: token, folderId: folderId, forceFullList: false)
            let now = Date()
            lastSyncAt = now
            db.setSyncState("last_sync_at", ISO8601DateFormatter().string(from: now))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Push Implementation

    private func pushPendingEventsInternal(token: String, folderId: String) async throws {
        let pending = db.unsyncedEvents(limit: 500)
        if !pending.isEmpty {
            // Group unsynced events by YYYY-MM
            var byMonth: [String: [UsageEvent]] = [:]
            for ev in pending {
                let ym = Self.yearMonth(from: ev.timestamp)
                byMonth[ym, default: []].append(ev)
            }

            let encoder = JSONEncoder()
            var syncedUids: [String] = []

            for (ym, evs) in byMonth.sorted(by: { $0.key < $1.key }) {
                let fileName = "events_\(db.localDeviceId)_\(ym).jsonl"
                var appendData = Data()
                for ev in evs {
                    let payload = SyncEventPayload(
                        event_uid: ev.eventUid,
                        timestamp: ev.timestamp,
                        time_display: ev.timeDisplay,
                        provider: ev.provider,
                        account_id: ev.accountId,
                        account_label: ev.accountLabel,
                        model: ev.model,
                        effort: ev.effort,
                        scope: ev.scope,
                        conversation_id: ev.conversationId,
                        conversation_title: ev.conversationTitle,
                        prompt_content: syncPrompts ? ev.promptContent : nil,
                        surface: ev.surface,
                        old_percent: ev.oldPercent,
                        new_percent: ev.newPercent,
                        delta_percent: ev.deltaPercent,
                        remaining_percent: ev.remainingPercent,
                        resets_at: ev.resetsAt,
                        device_id: ev.deviceId.isEmpty ? db.localDeviceId : ev.deviceId,
                        device_name: ev.deviceName.isEmpty ? db.localDeviceName : ev.deviceName,
                        project: ev.project
                    )
                    if let lineData = try? encoder.encode(payload) {
                        appendData.append(lineData)
                        appendData.append(0x0A) // '\n'
                        syncedUids.append(ev.eventUid)
                    }
                }
                guard !appendData.isEmpty else { continue }

                try await appendToDriveFile(
                    token: token,
                    folderId: folderId,
                    fileName: fileName,
                    mimeType: "application/x-ndjson",
                    appendBytes: appendData
                )
            }

            db.markSynced(eventUids: syncedUids)
        }

        // Always update devices.json heartbeat
        try await updateDevicesManifest(token: token, folderId: folderId)
    }

    private func appendToDriveFile(
        token: String,
        folderId: String,
        fileName: String,
        mimeType: String,
        appendBytes: Data
    ) async throws {
        let localCacheURL = cacheDir.appendingPathComponent(fileName)
        let existingRemote = try await findFile(token: token, folderId: folderId, name: fileName)

        var fullData = Data()
        if let existing = existingRemote {
            if let cached = try? Data(contentsOf: localCacheURL) {
                fullData = cached
            } else if let downloaded = try? await downloadDriveFile(token: token, fileId: existing.id, rangeStart: nil).data {
                fullData = downloaded
            }
            fullData.append(appendBytes)
            try? fullData.write(to: localCacheURL, options: .atomic)
            try await updateDriveFileMedia(token: token, fileId: existing.id, mimeType: mimeType, data: fullData)
        } else {
            fullData = appendBytes
            try? fullData.write(to: localCacheURL, options: .atomic)
            _ = try await createDriveFile(token: token, folderId: folderId, name: fileName, mimeType: mimeType, data: fullData)
        }
    }

    private func updateDevicesManifest(token: String, folderId: String) async throws {
        let existing = try await findFile(token: token, folderId: folderId, name: "devices.json")
        var manifest = DevicesManifest(devices: [])
        if let existing,
           let downloaded = try? await downloadDriveFile(token: token, fileId: existing.id, rangeStart: nil).data,
           let decoded = try? JSONDecoder().decode(DevicesManifest.self, from: downloaded) {
            manifest = decoded
        }

        let nowIso = ISO8601DateFormatter().string(from: Date())
        let me = SyncDeviceInfo(
            device_id: db.localDeviceId,
            device_name: db.localDeviceName,
            os: "macos",
            last_seen: nowIso
        )
        manifest.devices.removeAll { $0.device_id == db.localDeviceId }
        manifest.devices.append(me)
        manifest.devices.sort { $0.last_seen > $1.last_seen }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)

        if let existing {
            try await updateDriveFileMedia(token: token, fileId: existing.id, mimeType: "application/json", data: data)
        } else {
            _ = try await createDriveFile(token: token, folderId: folderId, name: "devices.json", mimeType: "application/json", data: data)
        }
        connectedDevices = manifest.devices
    }

    // MARK: - Pull Implementation (Changes API + HTTP Range)

    private func pullChangesInternal(token: String, folderId: String, forceFullList: Bool) async throws {
        var filesToProcess: [DriveFileItem] = []

        if let pageToken = db.getSyncState("drive_page_token"), !pageToken.isEmpty, !forceFullList {
            let (changedFiles, newToken) = try await fetchDriveChanges(token: token, pageToken: pageToken, folderId: folderId)
            if let newToken {
                db.setSyncState("drive_page_token", newToken)
            }
            filesToProcess = changedFiles
        } else {
            // Initialize pageToken first so we don't miss concurrent changes
            let startToken = try await fetchStartPageToken(token: token)
            db.setSyncState("drive_page_token", startToken)
            filesToProcess = try await listFolderFiles(token: token, folderId: folderId)
        }

        var insertedAny = false
        let localPrefix = "events_\(db.localDeviceId)_"

        for file in filesToProcess {
            if file.trashed == true { continue }

            if file.name == "devices.json" {
                if let downloaded = try? await downloadDriveFile(token: token, fileId: file.id, rangeStart: nil).data,
                   let decoded = try? JSONDecoder().decode(DevicesManifest.self, from: downloaded) {
                    connectedDevices = decoded.devices.sorted { $0.last_seen > $1.last_seen }
                }
                continue
            }

            // Skip our own device's event files (each device writes its own, reads others)
            if file.name.hasPrefix(localPrefix) { continue }

            if file.name.hasPrefix("events_") && file.name.hasSuffix(".jsonl") {
                let offsetKey = "remote_offset:\(file.id)"
                let prevOffset = Int64(db.getSyncState(offsetKey) ?? "0") ?? 0
                let result = try await downloadDriveFile(token: token, fileId: file.id, rangeStart: prevOffset > 0 ? prevOffset : nil)
                if result.statusCode == 416 {
                    // Already at EOF
                    continue
                }
                if !result.data.isEmpty {
                    let count = parseAndInsertJSONL(result.data)
                    if count > 0 { insertedAny = true }
                    let newOffset = (result.statusCode == 206) ? (prevOffset + Int64(result.data.count)) : Int64(result.data.count)
                    db.setSyncState(offsetKey, "\(newOffset)")
                }
            } else if file.name.hasPrefix("events_") && file.name.hasSuffix(".jsonl.gz") {
                let etagKey = "remote_etag:\(file.id)"
                let sig = file.md5Checksum ?? file.modifiedTime ?? file.size ?? ""
                if !sig.isEmpty && db.getSyncState(etagKey) == sig {
                    continue
                }
                let result = try await downloadDriveFile(token: token, fileId: file.id, rangeStart: nil)
                if !result.data.isEmpty, let decompressed = await Self.gunzip(result.data) {
                    let count = parseAndInsertJSONL(decompressed)
                    if count > 0 { insertedAny = true }
                    if !sig.isEmpty {
                        db.setSyncState(etagKey, sig)
                    }
                }
            }
        }

        if insertedAny {
            db.reloadCache()
        }
    }

    private func parseAndInsertJSONL(_ data: Data) -> Int {
        guard let text = String(data: data, encoding: .utf8) else { return 0 }
        let decoder = JSONDecoder()
        var inserted = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let lineData = line.data(using: .utf8) else { continue }
            if let payload = try? decoder.decode(SyncEventPayload.self, from: lineData) {
                if db.insertRemoteEvent(payload) {
                    inserted += 1
                }
            }
        }
        return inserted
    }

    // MARK: - Auto-Compress Previous Months & Retention

    private func compressPreviousMonthsIfNeeded(token: String, folderId: String) async throws {
        if let last = lastCompressAt, Date().timeIntervalSince(last) < 3600 { return }
        lastCompressAt = Date()

        let currentYM = Self.yearMonth(from: ISO8601DateFormatter().string(from: Date()))
        let prefix = "events_\(db.localDeviceId)_"
        let files = try await listFolderFiles(token: token, folderId: folderId)

        for file in files {
            guard file.trashed != true,
                  file.name.hasPrefix(prefix),
                  file.name.hasSuffix(".jsonl") else { continue }
            let ym = String(file.name.dropFirst(prefix.count).dropLast(".jsonl".count))
            guard ym.count == 7, ym < currentYM else { continue }

            let result = try await downloadDriveFile(token: token, fileId: file.id, rangeStart: nil)
            guard !result.data.isEmpty, let gzData = await Self.gzip(result.data) else { continue }
            let gzName = file.name + ".gz"
            if let existingGz = try await findFile(token: token, folderId: folderId, name: gzName) {
                try await updateDriveFileMedia(token: token, fileId: existingGz.id, mimeType: "application/gzip", data: gzData)
            } else {
                _ = try await createDriveFile(token: token, folderId: folderId, name: gzName, mimeType: "application/gzip", data: gzData)
            }
            try? await deleteDriveFile(token: token, fileId: file.id)
        }
    }

    private func applyRetentionIfNeeded(force: Bool) {
        if !force, let last = lastPruneAt, Date().timeIntervalSince(last) < 6 * 3600 { return }
        lastPruneAt = Date()
        if let days = retention.days {
            _ = db.pruneOldEvents(olderThanDays: days)
        }
    }

    // MARK: - Google Drive REST API

    enum SyncError: LocalizedError {
        case auth(String)
        case api(String)
        /// Google no longer accepts the saved sign-in (`invalid_grant`); only signing in again helps.
        case sessionExpired

        var errorDescription: String? {
            switch self {
            case .auth(let m): return m
            case .api(let m): return m
            case .sessionExpired: return "Google đã kết thúc phiên đăng nhập. Hãy đăng nhập lại để đồng bộ tiếp."
            }
        }
    }

    private func ensureUsageFollowFolder(token: String) async throws -> String {
        if let cached = db.getSyncState("drive_folder_id"), !cached.isEmpty {
            return cached
        }
        let q = "name = 'UsageFollow' and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "fields", value: "files(id,name)")
        ]
        var req = URLRequest(url: comps.url!, timeoutInterval: 20)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try checkHTTP(resp, data: data)

        if let list = try? JSONDecoder().decode(DriveFileListResponse.self, from: data),
           let first = list.files?.first {
            db.setSyncState("drive_folder_id", first.id)
            return first.id
        }

        // Create My Drive/UsageFollow/
        var createReq = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?fields=id")!, timeoutInterval: 20)
        createReq.httpMethod = "POST"
        createReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        createReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        createReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": "UsageFollow",
            "mimeType": "application/vnd.google-apps.folder"
        ])
        let (cData, cResp) = try await URLSession.shared.data(for: createReq)
        try checkHTTP(cResp, data: cData)
        guard let json = (try? JSONSerialization.jsonObject(with: cData)) as? [String: Any],
              let id = json["id"] as? String else {
            throw SyncError.api("Không tạo được thư mục UsageFollow trên Google Drive.")
        }
        db.setSyncState("drive_folder_id", id)
        return id
    }

    private func listFolderFiles(token: String, folderId: String) async throws -> [DriveFileItem] {
        var all: [DriveFileItem] = []
        var nextPage: String? = nil
        repeat {
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var items = [
                URLQueryItem(name: "q", value: "'\(folderId)' in parents and trashed = false"),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "pageSize", value: "100"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,parents,size,md5Checksum,modifiedTime,trashed)")
            ]
            if let nextPage { items.append(URLQueryItem(name: "pageToken", value: nextPage)) }
            comps.queryItems = items

            var req = URLRequest(url: comps.url!, timeoutInterval: 20)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            try checkHTTP(resp, data: data)
            let decoded = try JSONDecoder().decode(DriveFileListResponse.self, from: data)
            all.append(contentsOf: decoded.files ?? [])
            nextPage = decoded.nextPageToken
        } while nextPage != nil
        return all
    }

    private func findFile(token: String, folderId: String, name: String) async throws -> DriveFileItem? {
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: "'\(folderId)' in parents and name = '\(escaped)' and trashed = false"),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "fields", value: "files(id,name,parents,size,md5Checksum,modifiedTime,trashed)")
        ]
        var req = URLRequest(url: comps.url!, timeoutInterval: 20)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try checkHTTP(resp, data: data)
        let decoded = try JSONDecoder().decode(DriveFileListResponse.self, from: data)
        return decoded.files?.first
    }

    private func fetchStartPageToken(token: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/changes/startPageToken")!, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try checkHTTP(resp, data: data)
        return try JSONDecoder().decode(DriveStartPageTokenResponse.self, from: data).startPageToken
    }

    private func fetchDriveChanges(token: String, pageToken: String, folderId: String) async throws -> ([DriveFileItem], String?) {
        var currentToken: String? = pageToken
        var newStartToken: String? = nil
        var files: [DriveFileItem] = []

        while let pt = currentToken {
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/changes")!
            comps.queryItems = [
                URLQueryItem(name: "pageToken", value: pt),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "fields", value: "nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,parents,size,md5Checksum,modifiedTime,trashed))")
            ]
            var req = URLRequest(url: comps.url!, timeoutInterval: 20)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            try checkHTTP(resp, data: data)
            let decoded = try JSONDecoder().decode(DriveChangesListResponse.self, from: data)
            for ch in decoded.changes ?? [] {
                if ch.removed == true { continue }
                if let f = ch.file, (f.parents?.contains(folderId) ?? false) {
                    files.append(f)
                }
            }
            if let nst = decoded.newStartPageToken {
                newStartToken = nst
            }
            currentToken = decoded.nextPageToken
        }
        return (files, newStartToken)
    }

    private func downloadDriveFile(token: String, fileId: String, rangeStart: Int64?) async throws -> (statusCode: Int, data: Data) {
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileId)?alt=media")!
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let start = rangeStart, start > 0 {
            req.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 416 {
            return (416, Data())
        }
        guard (200..<300).contains(code) else {
            let short = (String(data: data, encoding: .utf8) ?? "").prefix(160)
            throw SyncError.api("Google Drive tải file lỗi (HTTP \(code)): \(short)")
        }
        return (code, data)
    }

    private func createDriveFile(token: String, folderId: String, name: String, mimeType: String, data: Data) async throws -> String {
        let boundary = "UsageFollowBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id")!
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let metaJSON = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "parents": [folderId]
        ])

        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(metaJSON)
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        req.httpBody = body

        let (respData, resp) = try await URLSession.shared.data(for: req)
        try checkHTTP(resp, data: respData)
        guard let json = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any],
              let id = json["id"] as? String else {
            throw SyncError.api("Google Drive không trả về ID file mới.")
        }
        return id
    }

    private func updateDriveFileMedia(token: String, fileId: String, mimeType: String, data: Data) async throws {
        let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(fileId)?uploadType=media")!
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "PATCH"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        let (respData, resp) = try await URLSession.shared.data(for: req)
        try checkHTTP(resp, data: respData)
    }

    private func deleteDriveFile(token: String, fileId: String) async throws {
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileId)")!
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "DELETE"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (respData, resp) = try await URLSession.shared.data(for: req)
        try checkHTTP(resp, data: respData)
    }

    private func checkHTTP(_ resp: URLResponse, data: Data) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let short = (String(data: data, encoding: .utf8) ?? "").prefix(180)
            if code == 401 {
                throw SyncError.auth("Google Drive từ chối xác thực (401). Vui lòng đăng nhập lại.")
            }
            throw SyncError.api("Google Drive lỗi (HTTP \(code)): \(short)")
        }
    }

    // MARK: - Gzip / Gunzip & Date Helpers

    private static func yearMonth(from iso: String) -> String {
        if iso.count >= 7 {
            let prefix = String(iso.prefix(7))
            if prefix.contains("-") { return prefix }
        }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM"
        return df.string(from: Date())
    }

    private static func gzip(_ data: Data) async -> Data? {
        await Task.detached(priority: .utility) {
            runFilterProcess("/usr/bin/gzip", ["-c"], input: data)
        }.value
    }

    private static func gunzip(_ data: Data) async -> Data? {
        await Task.detached(priority: .utility) {
            runFilterProcess("/usr/bin/gzip", ["-dc"], input: data)
        }.value
    }

    /// Runs a stdin->stdout filter process without pipe deadlock (feeds stdin concurrently while draining stdout).
    private nonisolated static func runFilterProcess(_ path: String, _ args: [String], input: Data) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let writer = inPipe.fileHandleForWriting
            let writeDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                defer {
                    try? writer.close()
                    writeDone.signal()
                }
                do {
                    try writer.write(contentsOf: input)
                } catch {
                    // Process exited early or closed stdin; stdout drain will finish cleanly.
                }
            }
            let output = outPipe.fileHandleForReading.readDataToEndOfFile()
            writeDone.wait()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 ? output : nil
        } catch {
            return nil
        }
    }

    // MARK: - Loopback OAuth Implementation

    private struct OAuthTokens: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Int
    }

    private nonisolated static func pctEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private nonisolated static func postTokenForm(_ params: [(String, String)]) -> Result<OAuthTokens, Error> {
        guard let url = URL(string: tokenURL) else {
            return .failure(SyncError.auth("URL token Google không hợp lệ."))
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
            return .failure(SyncError.auth("Lỗi kết nối Google OAuth: \(err.localizedDescription)"))
        }
        guard (200..<300).contains(statusCode) else {
            let json = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
            if json?["error"] as? String == "invalid_grant" { return .failure(SyncError.sessionExpired) }
            let short = (String(data: respData, encoding: .utf8) ?? "").prefix(200)
            return .failure(SyncError.auth("Google từ chối token (HTTP \(statusCode)): \(short)"))
        }
        guard let json = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty else {
            return .failure(SyncError.auth("Google không trả về access_token."))
        }
        let refresh = json["refresh_token"] as? String
        let expiresIn = (json["expires_in"] as? Int) ?? Int((json["expires_in"] as? Double) ?? 3600)
        let expiresAt = Int(Date().timeIntervalSince1970) + expiresIn
        return .success(OAuthTokens(accessToken: access, refreshToken: refresh, expiresAt: expiresAt))
    }

    private nonisolated static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private nonisolated static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private nonisolated static func makePKCE() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = base64URLEncode(Data(bytes))
        let hash = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URLEncode(Data(hash))
        return (verifier, challenge)
    }

    private nonisolated static func respondHTML(fd: Int32, ok: Bool, detail: String? = nil) {
        let detailHTML: String
        if let d = detail, !d.isEmpty {
            detailHTML = "<p style=\"color:#b91c1c;background:#fef2f2;padding:12px;border-radius:8px;font-family:ui-monospace,monospace;font-size:13px;word-break:break-word\">\(htmlEscape(d))</p>"
        } else {
            detailHTML = ""
        }
        let msg = ok
            ? "<h2>Usage Follow: Dang nhap Google Sync thanh cong.</h2><p>Ban co the dong tab nay.</p>"
            : "<h2>Usage Follow: Dang nhap Google Sync that bai.</h2>\(detailHTML)<p>Hay kiem tra lai Client ID / Client Secret (loai Desktop app) trong Usage Follow.</p>"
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

    private nonisolated static func runOAuthLoopback(clientId: String, clientSecret: String) -> Result<OAuthTokens, Error> {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(SyncError.auth("Không mở được socket cục bộ cho Google OAuth."))
        }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, Darwin.listen(fd, 8) == 0 else {
            return .failure(SyncError.auth("Không mở được cổng callback OAuth."))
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
        let state = "ufsync\(Int(Date().timeIntervalSince1970 * 1000))\(port)"
        let pkce = makePKCE()
        let urlStr = "\(authURL)?client_id=\(pctEncode(clientId))" +
            "&redirect_uri=\(pctEncode(redirectURI))" +
            "&response_type=code" +
            "&scope=\(pctEncode(scopes))" +
            "&access_type=offline" +
            "&prompt=consent" +
            "&code_challenge=\(pctEncode(pkce.challenge))" +
            "&code_challenge_method=S256" +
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

            var buf = [UInt8](repeating: 0, count: 8192)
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

            let comps = URLComponents(string: "http://127.0.0.1:\(port)\(target)")
            let qItems = comps?.queryItems ?? []
            let qVal: (String) -> String? = { name in qItems.first(where: { $0.name == name })?.value }

            if let err = qVal("error") {
                let msg = "Google OAuth bị từ chối: \(err)"
                respondHTML(fd: clientFD, ok: false, detail: msg)
                close(clientFD)
                return .failure(SyncError.auth(msg))
            }
            guard let code = qVal("code"), !code.isEmpty else {
                let msg = "Callback OAuth thiếu mã xác thực (target: \(target.prefix(120)))."
                respondHTML(fd: clientFD, ok: false, detail: msg)
                close(clientFD)
                return .failure(SyncError.auth(msg))
            }
            if qVal("state") != state {
                let msg = "State OAuth không khớp."
                respondHTML(fd: clientFD, ok: false, detail: msg)
                close(clientFD)
                return .failure(SyncError.auth(msg))
            }

            var tokenParams: [(String, String)] = [
                ("code", code),
                ("client_id", clientId),
                ("redirect_uri", redirectURI),
                ("code_verifier", pkce.verifier),
                ("grant_type", "authorization_code")
            ]
            if !clientSecret.isEmpty {
                tokenParams.append(("client_secret", clientSecret))
            }
            let res = postTokenForm(tokenParams)
            switch res {
            case .success:
                respondHTML(fd: clientFD, ok: true)
            case .failure(let err):
                respondHTML(fd: clientFD, ok: false, detail: err.localizedDescription)
            }
            close(clientFD)
            return res
        }

        return .failure(SyncError.auth("Hết thời gian chờ đăng nhập Google (3 phút)."))
    }
}
