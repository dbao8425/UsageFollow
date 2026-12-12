import Foundation
import UserNotifications

/// Native macOS notification service for quota alerts (ladder 80% → 90% → 95% → 100% = exhausted, and Reset).
///
/// - Each threshold fires once per quota "epoch". The epoch advances only when the usage actually
///   resets (percent drops), NOT when the reset countdown text changes — that text ("còn 3 giờ 12 phút")
///   changes on every poll and used to make every poll look like a new cycle (= notification spam).
/// - Alerts carry a "Tôi đã biết" action. Acknowledging dismisses the alert and snoozes that quota
///   until the next threshold on the ladder is reached.
/// - Alerts are never auto-removed by the app: they stay in macOS Notification Center until the user
///   acts. One alert per quota (stable identifier): a higher threshold replaces the lower one.
@MainActor
final class NotificationService: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let categoryId = "UF_QUOTA_ALERT"
    static let ackActionId = "UF_ACK"
    private static let ladder: [Double] = [80, 90, 95, 100]

    @Published var enabled: Bool = true

    private let db: UsageDatabase
    private var previousSnapshot: [String: (percent: Double, resetsAt: String)] = [:]
    private var authorizationRequested = false
    private var suppressSend = false

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    init(db: UsageDatabase) {
        self.db = db
        super.init()
        self.enabled = (db.getSyncState("notifications_enabled") ?? "1") != "0"
        if canUseUserNotifications {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            let ack = UNNotificationAction(identifier: Self.ackActionId, title: "Tôi đã biết", options: [])
            let category = UNNotificationCategory(
                identifier: Self.categoryId,
                actions: [ack],
                intentIdentifiers: [],
                options: []
            )
            center.setNotificationCategories([category])
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let quotaId = info["quotaId"] as? String
        let epoch = info["epoch"] as? String
        let threshold = info["threshold"] as? Double
        let identifier = response.notification.request.identifier
        let isAck = response.actionIdentifier == Self.ackActionId
        Task { @MainActor [weak self] in
            if isAck, let quotaId, let epoch, let threshold {
                self?.acknowledge(quotaId: quotaId, epoch: epoch, threshold: threshold)
            }
            if isAck {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            }
            completionHandler()
        }
    }

    /// Records that the user saw the alert at `threshold`; nothing fires again until a higher one is reached.
    private func acknowledge(quotaId: String, epoch: String, threshold: Double) {
        db.setSyncState("notif_ack:\(quotaId):\(epoch)", String(threshold))
        DiagLog.log("notification acknowledged quota=\(quotaId.prefix(8)) threshold=\(Int(threshold))")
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

        // One-time migration: the old dedup keys churned with the reset-countdown text. On the first run
        // of this logic, silently record the current levels instead of re-alerting for every quota >= 80%.
        suppressSend = db.getSyncState("notif_ladder_v2") == nil
        defer {
            if suppressSend { db.setSyncState("notif_ladder_v2", "1") }
            suppressSend = false
        }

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

        let quotaId = UsageDatabase.sha256Hex("\(provider)|\(accountId)|\(scope)")
        let prevKey = "notif_last:\(quotaId)"
        let epochKey = "notif_epoch:\(quotaId)"
        let prev: Double? = previousSnapshot[quotaId]?.percent ?? db.getSyncState(prevKey).flatMap(Double.init)
        var epochNum = db.getSyncState(epochKey).flatMap(Int.init) ?? 0

        // Persist the last seen percent only when it moved, to keep DB writes low.
        if prev == nil || abs((prev ?? 0) - percent) >= 0.5 {
            db.setSyncState(prevKey, String(percent))
        }
        previousSnapshot[quotaId] = (percent: percent, resetsAt: "")

        // Reset = real drop in usage (not a change of the countdown text).
        if let prev, prev >= 20.0, (percent <= 1.0 || percent < prev - 15.0) {
            epochNum += 1
            db.setSyncState(epochKey, String(epochNum))
            let epoch = "e\(epochNum)"
            sendIfNotDeduplicated(
                provider: provider, accountId: accountId, scope: scope, quotaId: quotaId, epoch: epoch,
                threshold: 0, thresholdKey: "reset",
                title: "\(provider) đã làm mới hạn mức",
                body: "\(accountLabel) (\(scope)) vừa reset về \(fmt2(percent))%. Bạn có thể quay lại làm việc."
            )
        }

        let epoch = "e\(epochNum)"
        let reached = Self.ladder.filter { percent >= $0 }
        guard let top = reached.last else { return }
        // Skipping straight to a higher level must not fire the lower ones later.
        for t in reached.dropLast() {
            markDeduplicated(provider: provider, accountId: accountId, scope: scope, cycleKey: epoch, threshold: String(Int(t)))
        }
        let exhausted = top >= 100
        let urgent = top >= 95
        sendIfNotDeduplicated(
            provider: provider, accountId: accountId, scope: scope, quotaId: quotaId, epoch: epoch,
            threshold: top, thresholdKey: String(Int(top)),
            title: exhausted
                ? "⛔ \(provider) đã hết hạn mức chu kỳ"
                : urgent
                    ? "⚠ \(provider) sắp cạn hạn mức (\(fmt2(percent))%)"
                    : "\(provider) đạt \(fmt2(percent))% hạn mức",
            body: exhausted
                ? "\(accountLabel) · \(scope) đã dùng hết hạn mức của chu kỳ này. Chờ reset để dùng tiếp."
                : urgent
                    ? "\(accountLabel) · \(scope) đã dùng \(fmt2(percent))%."
                    : "\(accountLabel) · \(scope) đã vượt ngưỡng \(Int(top))%."
        )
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
        quotaId: String,
        epoch: String,
        threshold: Double,
        thresholdKey: String,
        title: String,
        body: String
    ) {
        let key = dedupKey(provider: provider, accountId: accountId, scope: scope, cycleKey: epoch, threshold: thresholdKey)
        guard db.getSyncState(key) == nil else { return }
        db.setSyncState(key, "1")

        // Snoozed: the user already acknowledged this level (or a higher one) in this epoch.
        if threshold > 0,
           let acked = db.getSyncState("notif_ack:\(quotaId):\(epoch)").flatMap(Double.init),
           threshold <= acked {
            return
        }

        guard canUseUserNotifications, !suppressSend else { return }
        requestAuthorizationIfNeeded()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = threshold > 0 ? Self.categoryId : ""
        content.threadIdentifier = quotaId
        content.userInfo = ["quotaId": quotaId, "epoch": epoch, "threshold": threshold]

        // Stable identifier per quota: a higher threshold replaces the lower alert instead of stacking.
        // Reset notices use their own identifier so they never replace a pending quota alert.
        let identifier = threshold > 0 ? "quota:\(quotaId)" : "reset:\(quotaId):\(epoch)"
        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}
