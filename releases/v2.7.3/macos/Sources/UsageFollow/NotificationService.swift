import Foundation
import UserNotifications

/// Native macOS notification service for quota alerts (>=80%, >=95%, and Reset).
/// Deduplicates alerts per `(provider, account_id, scope, resets_at, threshold)` in `sync_state`.
@MainActor
final class NotificationService: ObservableObject {
    @Published var enabled: Bool = true

    private let db: UsageDatabase
    private var previousSnapshot: [String: (percent: Double, resetsAt: String)] = [:]
    private var authorizationRequested = false

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    init(db: UsageDatabase) {
        self.db = db
        self.enabled = (db.getSyncState("notifications_enabled") ?? "1") != "0"
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        db.setSyncState("notifications_enabled", value ? "1" : "0")
        if value {
            requestAuthorizationIfNeeded()
        }
    }

    func requestAuthorizationIfNeeded() {
        guard canUseUserNotifications, !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func evaluateAll(
        claude: UsageService,
        agy: AntigravityService,
        gemini: GeminiService,
        chatgpt: ChatGptService
    ) {
        guard enabled else { return }

        // 1. Claude
        for acct in claude.accounts where acct.enabled {
            if let fh = acct.usage?.five_hour {
                evaluate(
                    provider: "Claude",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    scope: "Phiên 5h",
                    percent: fh.percent,
                    resetsAt: fh.resets_at
                )
            }
            if let sd = acct.usage?.seven_day {
                evaluate(
                    provider: "Claude",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    scope: "Tuần 7d",
                    percent: sd.percent,
                    resetsAt: sd.resets_at
                )
            }
        }

        // 2. Antigravity
        if agy.connected {
            let acctId = agy.plan?.email ?? "antigravity"
            let acctLabel = agy.plan?.email ?? "Antigravity"
            for m in agy.models {
                evaluate(
                    provider: "Antigravity",
                    accountId: acctId,
                    accountLabel: acctLabel,
                    scope: m.label,
                    percent: m.usedPercent,
                    resetsAt: m.resetsAt
                )
            }
            for grp in agy.quotaGroups {
                for w in grp.windows {
                    evaluate(
                        provider: "Antigravity",
                        accountId: acctId,
                        accountLabel: acctLabel,
                        scope: "\(grp.name) · \(w.label)",
                        percent: w.usedPercent,
                        resetsAt: w.resetsAt
                    )
                }
            }
        }

        // 3. Gemini
        for acct in gemini.accounts where acct.enabled {
            if let fh = acct.fiveHourPercent {
                evaluate(
                    provider: "Gemini",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    scope: "Phiên 5h",
                    percent: fh,
                    resetsAt: acct.fiveHourResetText.isEmpty ? nil : acct.fiveHourResetText
                )
            }
            if let sd = acct.sevenDayPercent {
                evaluate(
                    provider: "Gemini",
                    accountId: acct.id,
                    accountLabel: acct.label,
                    scope: "Tuần 7d",
                    percent: sd,
                    resetsAt: acct.sevenDayResetText.isEmpty ? nil : acct.sevenDayResetText
                )
            }
        }

        // 4. ChatGPT
        if chatgpt.signedIn {
            let acctId = chatgpt.email ?? "chatgpt"
            let acctLabel = chatgpt.email ?? "ChatGPT"
            for w in chatgpt.windows {
                evaluate(
                    provider: "ChatGPT",
                    accountId: acctId,
                    accountLabel: acctLabel,
                    scope: w.label,
                    percent: w.usedPercent,
                    resetsAt: w.resetText.isEmpty ? nil : w.resetText
                )
            }
        }
    }

    func evaluate(
        provider: String,
        accountId: String,
        accountLabel: String,
        scope: String,
        percent: Double,
        resetsAt: String?
    ) {
        guard enabled else { return }

        let cycleKey = (resetsAt?.isEmpty == false) ? resetsAt! : "no_reset"
        let snapKey = "\(provider)|\(accountId)|\(scope)"
        let prev = previousSnapshot[snapKey]
        previousSnapshot[snapKey] = (percent: percent, resetsAt: cycleKey)

        // Check Reset transition: dropped from >= 20% to <= 1%, or new resets_at cycle with significant drop
        if let prev {
            let droppedToZero = prev.percent >= 20.0 && percent <= 1.0
            let newCycleReset = prev.resetsAt != cycleKey && prev.percent >= 20.0 && percent < prev.percent - 15.0
            if droppedToZero || newCycleReset {
                sendIfNotDeduplicated(
                    provider: provider,
                    accountId: accountId,
                    scope: scope,
                    cycleKey: cycleKey,
                    threshold: "reset",
                    title: "\(provider) đã làm mới hạn mức",
                    body: "\(accountLabel) (\(scope)) vừa reset về \(fmt2(percent))%. Bạn có thể quay lại làm việc."
                )
            }
        }

        // Check >= 95% (urgent)
        if percent >= 95.0 {
            sendIfNotDeduplicated(
                provider: provider,
                accountId: accountId,
                scope: scope,
                cycleKey: cycleKey,
                threshold: "95",
                title: "⚠ \(provider) sắp cạn hạn mức (\(fmt2(percent))%)",
                body: "\(accountLabel) · \(scope) đã dùng \(fmt2(percent))%."
            )
            // Also mark 80% as seen so we don't fire 80% later in the same cycle
            markDeduplicated(provider: provider, accountId: accountId, scope: scope, cycleKey: cycleKey, threshold: "80")
        } else if percent >= 80.0 {
            sendIfNotDeduplicated(
                provider: provider,
                accountId: accountId,
                scope: scope,
                cycleKey: cycleKey,
                threshold: "80",
                title: "\(provider) đạt \(fmt2(percent))% hạn mức",
                body: "\(accountLabel) · \(scope) đã vượt ngưỡng 80%."
            )
        }
    }

    private func dedupKey(provider: String, accountId: String, scope: String, cycleKey: String, threshold: String) -> String {
        let raw = "\(provider)|\(accountId)|\(scope)|\(cycleKey)|\(threshold)"
        return "notif:\(UsageDatabase.sha256Hex(raw))"
    }

    private func markDeduplicated(provider: String, accountId: String, scope: String, cycleKey: String, threshold: String) {
        let key = dedupKey(provider: provider, accountId: accountId, scope: scope, cycleKey: cycleKey, threshold: threshold)
        db.setSyncState(key, "1")
    }

    private func sendIfNotDeduplicated(
        provider: String,
        accountId: String,
        scope: String,
        cycleKey: String,
        threshold: String,
        title: String,
        body: String
    ) {
        let key = dedupKey(provider: provider, accountId: accountId, scope: scope, cycleKey: cycleKey, threshold: threshold)
        guard db.getSyncState(key) == nil else { return }
        db.setSyncState(key, "1")

        guard canUseUserNotifications else { return }
        requestAuthorizationIfNeeded()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let req = UNNotificationRequest(identifier: key, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}
