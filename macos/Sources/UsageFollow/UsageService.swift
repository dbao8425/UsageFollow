import Foundation
import Combine

struct UsageLimit: Decodable, Sendable {
    let utilization: Double?   // percent 0...100
    let resets_at: String?

    var percent: Double { min(max(utilization ?? 0, 0), 100) }
    var resetDate: Date? {
        guard let s = resets_at else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

struct UsageResponse: Decodable, Sendable {
    let five_hour: UsageLimit?
    let seven_day: UsageLimit?
    let seven_day_opus: UsageLimit?
    let seven_day_sonnet: UsageLimit?
}

struct ClaudeAccountState: Identifiable {
    let id: String
    var label: String
    var email: String?
    var orgId: String?
    var enabled: Bool
    var loading: Bool = false
    var error: String?
    var lastUpdated: Date?
    var lastWebSync: Date? = nil
    var usage: UsageResponse?
    /// "Pro", "Max 5x", "Team"...
    var plan: String? = nil
    /// Turn count in the last 5h (used for ~4%/turn estimate on Free plans that do not publish %).
    var turnsLast5h: Int = 0
}

private struct ConversationSnapshot: Sendable {
    let model: String
    let effort: String
    let conversationId: String?
    let conversationTitle: String?
    let promptContent: String?
    let updatedAt: Date?
    let surfaceOverride: String?
    var project: String? = nil
}

@MainActor
final class UsageService: ObservableObject {
    @Published var accounts: [ClaudeAccountState] = []
    @Published var localCodeSummary: ClaudeCodeLogSummary = .empty
    @Published var loading = false
    @Published var error: String?
    @Published var lastUpdated: Date?

    private let db: UsageDatabase
    private var lastFiveHourPercent: [String: Double] = [:]
    private var lastSevenDayPercent: [String: Double] = [:]
    private var lastFreeTurnSignature: [String: String] = [:]
    private var timer: Timer?

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    init(db: UsageDatabase) {
        self.db = db
        loadAccounts()
        refreshLocalCodeLogs()
        repairClaudeCodeHistory()
    }

    func refreshLocalCodeLogs() {
        Task.detached(priority: .utility) {
            let summary = ClaudeCodeLogReader.readLocalSummary()
            await MainActor.run { [weak self] in
                self?.localCodeSummary = summary
            }
        }
    }

    /// Up to v2.8.2 notes that Claude Code writes after a prompt replaced the prompt itself. Restores what was
    /// typed from the logs still on this Mac, and adds the project. Runs once.
    private func repairClaudeCodeHistory() {
        let key = "claude_code_history_repaired"
        guard db.getSyncState(key) == nil else { return }
        let events = db.claudeCodeEvents()
        Task.detached(priority: .utility) { [db] in
            for (sessionId, events) in Dictionary(grouping: events, by: { $0.conversationId ?? "" }) {
                guard let session = ClaudeCodeLogReader.readPrompts(sessionId: sessionId) else { continue }
                await MainActor.run { _ = db.syncConversationProject(conversationId: sessionId, project: session.project) }
                for event in events {
                    guard let time = ISO8601DateFormatter().date(from: event.timestamp),
                          let prompt = session.prompts.last(where: { $0.time <= time })?.text,
                          event.promptContent.map({ $0.hasPrefix("<") || $0.hasPrefix("[Image") }) ?? true else { continue }
                    await MainActor.run { db.replacePrompt(eventId: event.id, with: prompt) }
                }
            }
            await MainActor.run { db.setSyncState(key, "1"); db.reloadCache() }
        }
    }

    var hasAnyAccount: Bool { !accounts.isEmpty }

    var maxFiveHourPercent: Double? {
        accounts.filter(\.enabled).compactMap { $0.usage?.five_hour?.percent }.max()
    }

    var anyError: String? {
        error ?? accounts.first(where: { $0.enabled && $0.error != nil })?.error
    }

    func loadAccounts() {
        let existing = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let records = db.listAccounts(provider: "Claude")
        accounts = records.map { rec in
            let prev = existing[rec.id]
            return ClaudeAccountState(
                id: rec.id,
                label: rec.label,
                email: rec.email,
                orgId: rec.orgId,
                enabled: rec.enabled,
                loading: prev?.loading ?? false,
                error: prev?.error,
                lastUpdated: prev?.lastUpdated,
                usage: prev?.usage,
                plan: prev?.plan,
                turnsLast5h: db.countRecentEvents(provider: "Claude", accountId: rec.id, hours: 5)
            )
        }
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func addAccount(label: String, rawKey: String) {
        var k = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = k.range(of: "sessionKey=") {
            k = String(k[r.upperBound...]).components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? k
        }
        guard !k.isEmpty else {
            error = "Vui lòng nhập sessionKey hợp lệ."
            return
        }

        // Reuse existing account if this exact sessionKey is already saved.
        if let existing = accounts.first(where: { Keychain.get("acct:\($0.id):secret") == k }) {
            if !existing.enabled {
                db.setAccountEnabled(id: existing.id, enabled: true)
            }
            error = nil
            loadAccounts()
            refresh()
            return
        }

        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? "Claude (\(accounts.count + 1))" : cleanLabel
        let id = "claude_\(UUID().uuidString.prefix(8).lowercased())"

        Keychain.set(k, for: "acct:\(id):secret")
        db.upsertAccount(AccountRecord(
            id: id,
            provider: "Claude",
            label: finalLabel,
            email: nil,
            orgId: nil,
            enabled: true,
            createdAt: ISO8601DateFormatter().string(from: Date())
        ))
        error = nil
        loadAccounts()
        refresh()
    }

    func importFromClaudeDesktop(label: String = "") {
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Claude Desktop" : label
        Task.detached {
            let result = Result { try ClaudeDesktopImport.importSessionKey() }
            await MainActor.run {
                switch result {
                case .success(let k):
                    self.addAccount(label: targetLabel, rawKey: k)
                case .failure(let e):
                    self.error = e.localizedDescription
                }
            }
        }
    }

    func importFromBrowser(label: String = "") {
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Claude Browser" : label
        Task.detached {
            let result = Result { try BrowserImport.importSessionKey() }
            await MainActor.run {
                switch result {
                case .success(let k):
                    self.addAccount(label: targetLabel, rawKey: k)
                case .failure(let e):
                    self.error = e.localizedDescription
                }
            }
        }
    }

    func removeAccount(id: String) {
        db.deleteAccount(id: id)
        lastFiveHourPercent.removeValue(forKey: id)
        lastSevenDayPercent.removeValue(forKey: id)
        loadAccounts()
    }

    func toggleAccount(id: String, enabled: Bool) {
        db.setAccountEnabled(id: id, enabled: enabled)
        loadAccounts()
        if enabled {
            refresh()
        }
    }

    func signOutAll() {
        for acct in accounts {
            db.deleteAccount(id: acct.id)
        }
        Keychain.delete("sessionKey")
        Keychain.delete("orgId")
        lastFiveHourPercent.removeAll()
        lastSevenDayPercent.removeAll()
        error = nil
        loadAccounts()
    }

    func refresh() {
        refreshLocalCodeLogs()
        loadAccounts()
        let enabledAccounts = accounts.filter(\.enabled)
        guard !enabledAccounts.isEmpty else { return }
        guard !loading else { return }

        loading = true
        error = nil
        for idx in accounts.indices where accounts[idx].enabled {
            accounts[idx].loading = true
            accounts[idx].error = nil
        }

        Task {
            defer { loading = false }
            for acct in enabledAccounts {
                await refreshSingleAccount(acct)
            }
        }
    }

    private func refreshSingleAccount(_ acct: ClaudeAccountState) async {
        guard let key = Keychain.get("acct:\(acct.id):secret"), !key.isEmpty else {
            updateAccount(id: acct.id) {
                $0.loading = false
                $0.error = "Thiếu sessionKey trong Keychain."
            }
            return
        }

        do {
            let (org, fetchedEmail) = try await resolveOrgAndEmail(acct: acct, key: key)
            // If a newly added account (orgId == nil) resolves to the same orgId as an existing account,
            // refresh the existing account's key and remove the duplicate row.
            if acct.orgId == nil,
               let existing = accounts.first(where: { $0.id != acct.id && $0.orgId == org }) {
                Keychain.set(key, for: "acct:\(existing.id):secret")
                if let fetchedEmail, fetchedEmail != existing.email {
                    db.updateAccountMeta(id: existing.id, email: fetchedEmail, orgId: org)
                }
                if !existing.enabled {
                    db.setAccountEnabled(id: existing.id, enabled: true)
                }
                removeAccount(id: acct.id)
                DispatchQueue.main.async { [weak self] in self?.refresh() }
                return
            }
            if org != acct.orgId || (fetchedEmail != nil && fetchedEmail != acct.email) {
                db.updateAccountMeta(id: acct.id, email: fetchedEmail, orgId: org)
            }

            let data = try await get("https://claude.ai/api/organizations/\(org)/usage", key)
            let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)
            let plan = acct.plan == nil ? await fetchPlan(orgId: org, key: key) : acct.plan
            DiagLog.log("claude poll id=\(acct.id) plan=\(plan ?? "nil") 5h=\(decoded.five_hour?.utilization.map { String($0) } ?? "nil") 7d=\(decoded.seven_day?.utilization.map { String($0) } ?? "nil")")

            await checkAndLogChanges(acct: acct, orgId: org, key: key, plan: plan, newUsage: decoded)

            let turns5h = db.countRecentEvents(provider: "Claude", accountId: acct.id, hours: 5)
            let now = Date()
            updateAccount(id: acct.id) {
                $0.loading = false
                $0.orgId = org
                $0.plan = plan
                if let fetchedEmail { $0.email = fetchedEmail }
                $0.usage = decoded
                $0.turnsLast5h = turns5h
                $0.lastUpdated = now
                $0.error = nil
            }
            self.lastUpdated = now
        } catch {
            DiagLog.log("claude poll err id=\(acct.id) \(error.localizedDescription)")
            updateAccount(id: acct.id) {
                $0.loading = false
                let freshWebSync = ($0.lastWebSync.map { Date().timeIntervalSince($0) < 300 } ?? false) && $0.usage != nil
                $0.error = freshWebSync ? nil : error.localizedDescription
            }
        }
    }

    func ingestWebUsage(
        orgId: String?,
        email: String?,
        label: String?,
        fiveHourPercent: Double?,
        fiveHourResetAt: String?,
        sevenDayPercent: Double?,
        sevenDayResetAt: String?,
        model: String?,
        effort: String?,
        conversationId: String?,
        conversationTitle: String?,
        promptContent: String?,
        surface: String?,
        plan: String? = nil,
        limitsComplete: Bool = false
    ) {
        let orgClean = orgId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let emailClean = email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let labelClean = label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let fhResetClean = fiveHourResetAt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let sdResetClean = sevenDayResetAt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        let targetIdx: Int
        if let oid = orgClean, let idx = accounts.firstIndex(where: { $0.orgId == oid }) {
            targetIdx = idx
        } else if let em = emailClean,
                  let idx = accounts.firstIndex(where: { $0.email?.caseInsensitiveCompare(em) == .orderedSame }) {
            targetIdx = idx
        } else if let idx = accounts.firstIndex(where: { $0.enabled }) {
            targetIdx = idx
        } else {
            let suffix = emailClean?.lowercased() ?? orgClean ?? "default"
            let newId = "claude_web:\(suffix)"
            let newLabel = labelClean ?? emailClean.map { "Claude Web (\($0))" } ?? "Claude Web"
            let rec = AccountRecord(
                id: newId,
                provider: "Claude",
                label: newLabel,
                email: emailClean,
                orgId: orgClean,
                enabled: true,
                createdAt: ISO8601DateFormatter().string(from: Date())
            )
            db.upsertAccount(rec)
            accounts.append(ClaudeAccountState(
                id: rec.id,
                label: rec.label,
                email: rec.email,
                orgId: rec.orgId,
                enabled: true
            ))
            targetIdx = accounts.count - 1
        }

        if let oid = orgClean, (accounts[targetIdx].orgId?.isEmpty ?? true) {
            accounts[targetIdx].orgId = oid
        }
        if let em = emailClean, (accounts[targetIdx].email?.isEmpty ?? true) {
            accounts[targetIdx].email = em
        }

        let prevUsage = accounts[targetIdx].usage
        let newFiveHour: UsageLimit?
        if fiveHourPercent != nil || fhResetClean != nil {
            let clamped = fiveHourPercent.map { min(max($0, 0.0), 100.0) }
            newFiveHour = UsageLimit(
                utilization: clamped ?? prevUsage?.five_hour?.utilization,
                resets_at: fhResetClean ?? prevUsage?.five_hour?.resets_at
            )
        } else {
            newFiveHour = limitsComplete ? nil : prevUsage?.five_hour
        }

        let newSevenDay: UsageLimit?
        if sevenDayPercent != nil || sdResetClean != nil {
            let clamped = sevenDayPercent.map { min(max($0, 0.0), 100.0) }
            newSevenDay = UsageLimit(
                utilization: clamped ?? prevUsage?.seven_day?.utilization,
                resets_at: sdResetClean ?? prevUsage?.seven_day?.resets_at
            )
        } else {
            newSevenDay = limitsComplete ? nil : prevUsage?.seven_day
        }

        let mergedUsage = UsageResponse(
            five_hour: newFiveHour,
            seven_day: newSevenDay,
            seven_day_opus: prevUsage?.seven_day_opus,
            seven_day_sonnet: prevUsage?.seven_day_sonnet
        )

        let acctId = accounts[targetIdx].id
        let acctLabel = accounts[targetIdx].label
        let resolvedOrg = accounts[targetIdx].orgId
        let resolvedEmail = accounts[targetIdx].email

        let prev5h = lastFiveHourPercent[acctId]
        let prev7d = lastSevenDayPercent[acctId]
        let cur5h = mergedUsage.five_hour?.percent
        let cur7d = mergedUsage.seven_day?.percent

        if let c5 = cur5h { lastFiveHourPercent[acctId] = c5 }
        if let c7 = cur7d { lastSevenDayPercent[acctId] = c7 }

        let now = Date()
        accounts[targetIdx].usage = mergedUsage
        if let plan = plan?.nilIfEmpty { accounts[targetIdx].plan = plan }
        accounts[targetIdx].lastUpdated = now
        accounts[targetIdx].lastWebSync = now
        accounts[targetIdx].loading = false
        accounts[targetIdx].error = nil
        self.lastUpdated = now

        db.updateAccountMeta(id: acctId, email: resolvedEmail, orgId: resolvedOrg)

        let delta5h = (prev5h != nil && cur5h != nil && abs(round2(cur5h! - prev5h!)) >= 0.05)
        let delta7d = (prev7d != nil && cur7d != nil && abs(round2(cur7d! - prev7d!)) >= 0.05)
        guard delta5h || delta7d else { return }

        let incomingModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let incomingEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let incomingConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let incomingTitle = conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let incomingPrompt = promptContent?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let incomingSurface = surface?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Web (Claude)"

        Task { [weak self] in
            guard let self else { return }
            var enrichedSnap: ConversationSnapshot?
            if incomingModel == nil || incomingPrompt == nil {
                var webSnap: ConversationSnapshot?
                if let oid = resolvedOrg, !oid.isEmpty,
                   let key = Keychain.get("acct:\(acctId):secret"), !key.isEmpty {
                    webSnap = await self.fetchLatestConversationSnapshot(orgId: oid, key: key)
                }
                let codeTurn = await Task.detached(priority: .utility) {
                    ClaudeCodeLogReader.readLatestTurn(maxAgeSeconds: 600)
                }.value
                if let ct = codeTurn,
                   (webSnap == nil || webSnap?.updatedAt == nil || ct.timestamp > webSnap!.updatedAt!) {
                    enrichedSnap = ConversationSnapshot(
                        model: ct.model,
                        effort: ct.effort,
                        conversationId: ct.sessionId,
                        conversationTitle: ct.title,
                        promptContent: ct.promptContent,
                        updatedAt: ct.timestamp,
                        surfaceOverride: "Claude Code CLI",
                        project: ct.project
                    )
                } else {
                    enrichedSnap = webSnap
                }
            }

            let resolvedModel = incomingModel ?? enrichedSnap?.model ?? "Claude Web"
            let resolvedEffort = incomingEffort ?? enrichedSnap?.effort ?? "Standard"
            let resolvedConvId = incomingConvId ?? enrichedSnap?.conversationId
            let resolvedTitle = incomingTitle ?? enrichedSnap?.conversationTitle
            let resolvedPrompt = incomingPrompt ?? enrichedSnap?.promptContent
            let resolvedSurface = enrichedSnap?.surfaceOverride ?? incomingSurface

            self.db.syncConversationTitle(conversationId: resolvedConvId, title: resolvedTitle)
            if incomingConvId == nil || incomingConvId == enrichedSnap?.conversationId {
                self.db.syncConversationProject(conversationId: resolvedConvId, project: enrichedSnap?.project)
            }

            if delta5h, let p5 = prev5h, let fh = mergedUsage.five_hour {
                self.db.recordEvent(NewUsageEvent(
                    provider: "Claude",
                    accountId: acctId,
                    accountLabel: acctLabel,
                    model: resolvedModel,
                    effort: resolvedEffort,
                    scope: "Claude · Phiên 5h",
                    conversationId: resolvedConvId,
                    conversationTitle: resolvedTitle,
                    promptContent: resolvedPrompt,
                    surface: resolvedSurface,
                    oldPercent: p5,
                    newPercent: fh.percent,
                    resetsAt: fh.resets_at
                ))
            }
            if delta7d, let p7 = prev7d, let sd = mergedUsage.seven_day {
                self.db.recordEvent(NewUsageEvent(
                    provider: "Claude",
                    accountId: acctId,
                    accountLabel: acctLabel,
                    model: resolvedModel,
                    effort: resolvedEffort,
                    scope: "Claude · Hàng tuần",
                    conversationId: resolvedConvId,
                    conversationTitle: resolvedTitle,
                    promptContent: resolvedPrompt,
                    surface: resolvedSurface,
                    oldPercent: p7,
                    newPercent: sd.percent,
                    resetsAt: sd.resets_at
                ))
            }
        }
    }

    private func updateAccount(id: String, _ mutate: (inout ClaudeAccountState) -> Void) {
        if let idx = accounts.firstIndex(where: { $0.id == id }) {
            mutate(&accounts[idx])
        }
    }

    private func checkAndLogChanges(acct: ClaudeAccountState, orgId: String, key: String, plan: String?, newUsage: UsageResponse) async {
        var fhDeltaTriggered = false
        var sdDeltaTriggered = false

        if let fh = newUsage.five_hour, let prev = lastFiveHourPercent[acct.id] {
            if abs(round2(fh.percent - prev)) >= 0.05 {
                fhDeltaTriggered = true
            }
        }
        if let sd = newUsage.seven_day, let prev = lastSevenDayPercent[acct.id] {
            if abs(round2(sd.percent - prev)) >= 0.05 {
                sdDeltaTriggered = true
            }
        }

        // Free / unpublished plans (either both limits nil, or Free plan with 0% delta):
        // track turns from chat_conversations so prompts/chats/projects still log and ~4%/turn estimate updates.
        let noLimits = (newUsage.five_hour == nil && newUsage.seven_day == nil)
        let isFreeNoDelta = (plan == "Free" && !fhDeltaTriggered && !sdDeltaTriggered)
        if noLimits || isFreeNoDelta {
            if let webSnap = await fetchLatestConversationSnapshot(orgId: orgId, key: key) {
                let tsSec = Int(webSnap.updatedAt?.timeIntervalSince1970 ?? 0)
                let sig = "\(webSnap.conversationId ?? "")|\(tsSec)|\(webSnap.promptContent ?? "")"
                let prevSig = lastFreeTurnSignature[acct.id]
                lastFreeTurnSignature[acct.id] = sig

                let shouldLog: Bool = {
                    if let prevSig { return prevSig != sig }
                    // First poll after launch: log only if updated within last 10 minutes and not already in DB.
                    guard let updated = webSnap.updatedAt, Date().timeIntervalSince(updated) < 600 else { return false }
                    let dup = db.events.prefix(20).contains { ev in
                        ev.provider == "Claude"
                            && ev.conversationId == webSnap.conversationId
                            && (ev.promptContent ?? "") == (webSnap.promptContent ?? "")
                    }
                    return !dup
                }()

                db.syncConversationTitle(conversationId: webSnap.conversationId, title: webSnap.conversationTitle)
                db.syncConversationProject(conversationId: webSnap.conversationId, project: webSnap.project)

                if shouldLog {
                    let surface = SurfaceDetector.detectSurface(for: "Claude")
                    db.recordEvent(NewUsageEvent(
                        provider: "Claude",
                        accountId: acct.id,
                        accountLabel: acct.label,
                        model: webSnap.model,
                        effort: webSnap.effort,
                        scope: "Claude · Ước tính",
                        conversationId: webSnap.conversationId,
                        conversationTitle: webSnap.conversationTitle,
                        promptContent: webSnap.promptContent,
                        surface: surface,
                        oldPercent: 0,
                        newPercent: 0,
                        resetsAt: nil
                    ), allowZeroDelta: true)
                    DiagLog.log("claude free turn logged conv=\(webSnap.conversationId ?? "") title=\(webSnap.conversationTitle ?? "")")
                }
            }
            if noLimits { return }
        }

        var snapshot: ConversationSnapshot?
        if fhDeltaTriggered || sdDeltaTriggered {
            let webSnap = await fetchLatestConversationSnapshot(orgId: orgId, key: key)
            let codeTurn = await Task.detached(priority: .utility) {
                ClaudeCodeLogReader.readLatestTurn(maxAgeSeconds: 600)
            }.value

            if let ct = codeTurn,
               (webSnap == nil || webSnap?.updatedAt == nil || ct.timestamp > webSnap!.updatedAt!) {
                snapshot = ConversationSnapshot(
                    model: ct.model,
                    effort: ct.effort,
                    conversationId: ct.sessionId,
                    conversationTitle: ct.title,
                    promptContent: ct.promptContent,
                    updatedAt: ct.timestamp,
                    surfaceOverride: "Claude Code CLI",
                    project: ct.project
                )
            } else {
                snapshot = webSnap
            }
        }
        db.syncConversationTitle(conversationId: snapshot?.conversationId, title: snapshot?.conversationTitle)
        db.syncConversationProject(conversationId: snapshot?.conversationId, project: snapshot?.project)
        let frontSurface = (fhDeltaTriggered || sdDeltaTriggered) ? SurfaceDetector.detectSurface(for: "Claude") : "Claude (Web/Desktop)"
        let surface: String = {
            // If Claude Code wrote a turn within the last 45s, trust Claude Code CLI
            if snapshot?.surfaceOverride == "Claude Code CLI",
               let ts = snapshot?.updatedAt,
               Date().timeIntervalSince(ts) < 45 {
                return "Claude Code CLI"
            }
            if frontSurface.hasPrefix("MS ") {
                return frontSurface
            }
            return snapshot?.surfaceOverride ?? frontSurface
        }()

        if let fh = newUsage.five_hour {
            let cur = fh.percent
            if fhDeltaTriggered, let prev = lastFiveHourPercent[acct.id] {
                let modelName = snapshot?.model ?? "Claude (Phiên 5h)"
                db.recordEvent(NewUsageEvent(
                    provider: "Claude",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    model: modelName,
                    effort: snapshot?.effort ?? "Standard",
                    scope: "Claude · Phiên 5h",
                    conversationId: snapshot?.conversationId,
                    conversationTitle: snapshot?.conversationTitle,
                    promptContent: snapshot?.promptContent,
                    surface: surface,
                    oldPercent: prev,
                    newPercent: cur,
                    resetsAt: fh.resets_at
                ))
            }
            lastFiveHourPercent[acct.id] = cur
        }

        if let sd = newUsage.seven_day {
            let cur = sd.percent
            if sdDeltaTriggered, let prev = lastSevenDayPercent[acct.id] {
                let modelName = snapshot?.model ?? "Claude (Hàng tuần)"
                db.recordEvent(NewUsageEvent(
                    provider: "Claude",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    model: modelName,
                    effort: snapshot?.effort ?? "Standard",
                    scope: "Claude · Hàng tuần",
                    conversationId: snapshot?.conversationId,
                    conversationTitle: snapshot?.conversationTitle,
                    promptContent: snapshot?.promptContent,
                    surface: surface,
                    oldPercent: prev,
                    newPercent: cur,
                    resetsAt: sd.resets_at
                ))
            }
            lastSevenDayPercent[acct.id] = cur
        }
    }

    private static func parseISO8601(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }

    private func fetchLatestConversationSnapshot(orgId: String, key: String) async -> ConversationSnapshot? {
        do {
            let listData = try await get("https://claude.ai/api/organizations/\(orgId)/chat_conversations?limit=5", key)
            guard let arr = try JSONSerialization.jsonObject(with: listData) as? [[String: Any]], !arr.isEmpty else {
                return nil
            }
            // Pick the conversation with the newest updated_at
            let latest = arr.max { a, b in
                (a["updated_at"] as? String ?? "") < (b["updated_at"] as? String ?? "")
            } ?? arr[0]
            guard let uuid = latest["uuid"] as? String else { return nil }

            let fallbackTitle = (latest["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackModelRaw = latest["model"] as? String
            let listUpdatedAt = Self.parseISO8601(latest["updated_at"] as? String)

            let detailData = try await get("https://claude.ai/api/organizations/\(orgId)/chat_conversations/\(uuid)", key)
            guard let detail = try JSONSerialization.jsonObject(with: detailData) as? [String: Any] else {
                return ConversationSnapshot(
                    model: Self.formatClaudeModel(fallbackModelRaw),
                    effort: "Standard",
                    conversationId: uuid,
                    conversationTitle: fallbackTitle,
                    promptContent: nil,
                    updatedAt: listUpdatedAt,
                    surfaceOverride: nil
                )
            }

            let detailTitle = (detail["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (detailTitle?.isEmpty == false ? detailTitle : nil) ?? fallbackTitle
            let detailUpdatedAt = Self.parseISO8601(detail["updated_at"] as? String) ?? listUpdatedAt

            let messages = detail["chat_messages"] as? [[String: Any]] ?? []
            let lastHuman = messages.last { ($0["sender"] as? String) == "human" }
            let lastAssistant = messages.last { ($0["sender"] as? String) == "assistant" }

            let promptContent = Self.extractMessageText(lastHuman)
            let latestMsgModel = messages.reversed().compactMap { m -> String? in
                guard let s = (m["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !s.isEmpty else { return nil }
                return s
            }.first
            let rawModel = latestMsgModel
                ?? (detail["model"] as? String)
                ?? fallbackModelRaw

            let settings = detail["settings"] as? [String: Any]
            let rawEffort = (settings?["effort_level"] as? String)
                ?? (settings?["effort"] as? String)
                ?? (settings?["reasoning_effort"] as? String)
                ?? (lastAssistant?["effort"] as? String)
                ?? (lastAssistant?["effort_level"] as? String)
                ?? (lastAssistant?["reasoning_effort"] as? String)
                ?? (lastHuman?["effort"] as? String)
                ?? (detail["effort"] as? String)

            let paprika = (settings?["paprika_mode"] as? String)?.lowercased() == "extended"
            let extendedFlag = (settings?["enabled_extended_thinking"] as? Bool)
                ?? (settings?["extended_thinking"] as? Bool)
                ?? (settings?["thinking"] as? Bool)
                ?? false
            let hasThinkingBlock = Self.hasThinkingContent(lastAssistant)
            let effort: String
            if let norm = Self.normalizeClaudeEffort(rawEffort) {
                effort = norm
            } else if paprika || extendedFlag || hasThinkingBlock {
                effort = "Extended Thinking"
            } else {
                effort = "Standard"
            }

            let msgUpdatedAt = Self.parseISO8601((lastAssistant?["updated_at"] as? String) ?? (lastHuman?["updated_at"] as? String))
            return ConversationSnapshot(
                model: Self.formatClaudeModel(rawModel),
                effort: effort,
                conversationId: uuid,
                conversationTitle: title,
                promptContent: promptContent,
                updatedAt: msgUpdatedAt ?? detailUpdatedAt,
                surfaceOverride: nil,
                project: (detail["project"] as? [String: Any])?["name"] as? String
                    ?? (latest["project"] as? [String: Any])?["name"] as? String
            )
        } catch {
            DiagLog.log("claude fetchLatestConversationSnapshot err=\(error.localizedDescription)")
            return nil
        }
    }

    private static func extractMessageText(_ msg: [String: Any]?) -> String? {
        guard let msg else { return nil }
        if let text = msg["text"] as? String {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { return clean }
        }
        if let contentStr = msg["content"] as? String {
            let clean = contentStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { return clean }
        }
        if let blocks = msg["content"] as? [[String: Any]] {
            let joined = blocks
                .compactMap { b -> String? in
                    if let t = b["type"] as? String, t != "text" { return nil }
                    return b["text"] as? String
                }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }
        // Only files were sent: name them instead of leaving the prompt empty.
        var names: [String] = []
        for key in ["attachments", "files", "files_v2"] {
            for file in msg[key] as? [[String: Any]] ?? [] {
                if let name = file["file_name"] as? String, !name.isEmpty, !names.contains(name) { names.append(name) }
            }
        }
        return names.isEmpty ? nil : "[Gửi file: \(names.joined(separator: ", "))]"
    }

    private static func hasThinkingContent(_ msg: [String: Any]?) -> Bool {
        guard let blocks = msg?["content"] as? [[String: Any]] else { return false }
        return blocks.contains { ($0["type"] as? String) == "thinking" }
    }

    private static func normalizeClaudeEffort(_ raw: String?) -> String? {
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
        default: return r.prefix(1).uppercased() + r.dropFirst().lowercased()
        }
    }

    nonisolated static func formatClaudeModel(_ raw: String?) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "Claude"
        }
        let lower = raw.lowercased()
        // Strip date suffix like -20250929 or -20250514
        let parts = lower.split(separator: "-").map(String.init).filter { part in
            !(part.count == 8 && part.allSatisfy(\.isNumber))
        }
        guard parts.first == "claude" else { return raw }

        let rest = Array(parts.dropFirst())
        // Handle e.g. claude-opus-4-5, claude-sonnet-4-5, claude-sonnet-4, claude-3-7-sonnet, claude-3-5-sonnet
        let familyKeywords = ["opus", "sonnet", "haiku"]
        if let familyIdx = rest.firstIndex(where: { familyKeywords.contains($0) }) {
            let family = rest[familyIdx].capitalized
            let numsBefore = rest[..<familyIdx].filter { $0.allSatisfy(\.isNumber) }
            let numsAfter = rest[(familyIdx + 1)...].filter { $0.allSatisfy(\.isNumber) }
            if !numsAfter.isEmpty {
                let ver = numsAfter.joined(separator: ".")
                return "Claude \(family) \(ver)"
            }
            if !numsBefore.isEmpty {
                let ver = numsBefore.joined(separator: ".")
                return "Claude \(ver) \(family)"
            }
            return "Claude \(family)"
        }
        return raw
    }

    private func resolveOrgAndEmail(acct: ClaudeAccountState, key: String) async throws -> (String, String?) {
        if let org = acct.orgId, !org.isEmpty {
            var email = acct.email
            if email == nil { email = await fetchAccountEmail(key: key) }
            return (org, email)
        }
        let data = try await get("https://claude.ai/api/organizations", key)
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let target = arr.first(where: { ($0["capabilities"] as? [String])?.contains("chat") ?? false }) ?? arr.first,
              let id = target["uuid"] as? String
        else {
            throw NSError(domain: "Usage", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy organization"])
        }

        var email = acct.email
        if email == nil {
            email = await fetchAccountEmail(key: key)
        }
        return (id, email)
    }

    private func fetchPlan(orgId: String, key: String) async -> String? {
        guard let data = try? await get("https://claude.ai/api/organizations", key),
              let orgs = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let org = orgs.first(where: { $0["uuid"] as? String == orgId }) else { return nil }
        return Self.planName(capabilities: org["capabilities"] as? [String] ?? [], tier: org["rate_limit_tier"] as? String)
    }

    static func planName(capabilities: [String], tier: String?) -> String? {
        let tier = tier ?? ""
        if capabilities.contains("claude_max") || tier.contains("max") {
            return tier.contains("20x") ? "Max 20x" : tier.contains("5x") ? "Max 5x" : "Max"
        }
        if capabilities.contains("claude_pro") { return "Pro" }
        if capabilities.contains("raven") { return "Team" }
        return capabilities.contains("chat") ? "Free" : nil
    }

    private func fetchAccountEmail(key: String) async -> String? {
        guard let data = try? await get("https://claude.ai/api/auth/current_account", key),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let nested = obj["account"] as? [String: Any]
        return (obj["email_address"] as? String)
            ?? (obj["email"] as? String)
            ?? (nested?["email_address"] as? String)
            ?? (nested?["email"] as? String)
    }

    private func get(_ url: String, _ key: String) async throws -> Data {
        guard let u = URL(string: url) else {
            throw NSError(domain: "Usage", code: 0, userInfo: [NSLocalizedDescriptionKey: "URL không hợp lệ"])
        }
        var req = URLRequest(url: u)
        req.setValue("sessionKey=\(key)", forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://claude.ai/", forHTTPHeaderField: "Referer")
        req.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("web_claude_ai", forHTTPHeaderField: "anthropic-client-platform")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 {
            throw NSError(domain: "Usage", code: code, userInfo: [NSLocalizedDescriptionKey: "Session key hết hạn hoặc bị chặn (HTTP \(code))"])
        }
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Usage", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        return data
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
