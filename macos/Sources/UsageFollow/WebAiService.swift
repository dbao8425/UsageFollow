import Foundation

struct WebAiStatus: Sendable {
    var turns5h: Int = 0
    var turns7d: Int = 0
    /// Only what the site itself reported.
    var lastPercent: Double? = nil
    /// Length of the limit behind `lastPercent`, when the site says it.
    var windowSeconds: Int? = nil
    var statusNote: String? = nil
    var lastModel: String? = nil
    var limitHit: Bool = false
    var lastUpdated: Date? = nil
    var plan: String? = nil

    var windowTitle: String {
        guard let s = windowSeconds, s > 0 else { return "Hạn mức" }
        return s % 86_400 == 0 ? "Hạn mức \(s / 86_400) ngày" : "Hạn mức \(max(1, s / 3600)) giờ"
    }

    var windowTag: String {
        guard let s = windowSeconds, s > 0 else { return "5h" }
        return s % 86_400 == 0 ? "\(s / 86_400)d" : "\(max(1, s / 3600))h"
    }

    /// Rough activity gauge for sites that publish no limit: 4% per turn in 5 hours, 1.5% per turn in a week.
    /// Never a reason to warn.
    var estimated5h: Double? { lastPercent == nil && turns5h > 0 ? min(95, Double(turns5h) * 4) : nil }
    var estimated7d: Double? { lastPercent == nil && turns7d > 0 ? min(95, Double(turns7d) * 1.5) : nil }
}

/// Unified tracker for Browser Extension Web AI providers:
/// Perplexity, Grok, Poe, DeepSeek, Qwen.
@MainActor
final class WebAiService: ObservableObject {
    static let supportedProviders = ["Perplexity", "Grok", "Poe", "DeepSeek", "Qwen"]

    @Published var statuses: [String: WebAiStatus] = [:]

    private let db: UsageDatabase

    init(db: UsageDatabase) {
        self.db = db
        refresh()
    }

    static func matches(_ provider: String) -> Bool {
        supportedProviders.contains { $0.caseInsensitiveCompare(provider) == .orderedSame }
    }

    static func canonicalName(_ provider: String) -> String {
        supportedProviders.first { $0.caseInsensitiveCompare(provider) == .orderedSame } ?? provider
    }

    func status(for provider: String) -> WebAiStatus {
        statuses[Self.canonicalName(provider)] ?? WebAiStatus()
    }

    func refresh() {
        var next = statuses
        for p in Self.supportedProviders {
            var st = next[p] ?? WebAiStatus()
            st.turns5h = db.countProviderEvents(provider: p, hours: 5)
            st.turns7d = db.countProviderEvents(provider: p, hours: 168)
            next[p] = st
        }
        statuses = next
    }

    func ingestWebEvent(
        provider rawProvider: String,
        model: String?,
        effort: String?,
        scope: String?,
        conversationId: String?,
        conversationTitle: String?,
        promptContent: String?,
        surface: String?,
        limitHit: Bool,
        limitMessage: String?,
        percent: Double?,
        windowSeconds: Int? = nil,
        plan: String? = nil
    ) {
        let provider = Self.canonicalName(rawProvider)
        let modelClean = (model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? provider
        let scopeClean = (scope?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "\(provider) Web"
        let surfaceClean = (surface?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Web (\(provider))"

        if let cid = conversationId, let t = conversationTitle, !t.isEmpty, t != promptContent {
            db.syncConversationTitle(conversationId: cid, title: t)
        }

        let isStatusOnly = scopeClean.lowercased().contains("status") && !limitHit && (promptContent?.isEmpty ?? true)
        var st = statuses[provider] ?? WebAiStatus()
        st.lastModel = modelClean
        st.lastUpdated = Date()
        if let msg = limitMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            st.statusNote = msg
        }
        if limitHit {
            st.limitHit = true
            st.lastPercent = 100.0
        } else if let p = percent {
            st.limitHit = false
            st.lastPercent = min(max(p, 0), 100)
            st.windowSeconds = windowSeconds
        } else if st.limitHit, !(promptContent?.isEmpty ?? true) {
            // A prompt went through again, so the limit is over.
            st.limitHit = false
            st.lastPercent = nil
            st.statusNote = nil
        }
        if let plan, !plan.isEmpty { st.plan = plan }

        if !isStatusOnly {
            // The history keeps real percentages only; without one the event is just a turn.
            let known = limitHit ? 100.0 : (percent ?? 0)
            _ = db.recordEvent(
                NewUsageEvent(
                    provider: provider,
                    accountId: "\(provider.lowercased()):web",
                    accountLabel: "\(provider) Web",
                    model: modelClean,
                    effort: effort ?? "Standard",
                    scope: scopeClean,
                    conversationId: conversationId,
                    conversationTitle: conversationTitle,
                    promptContent: limitHit ? (limitMessage ?? promptContent) : promptContent,
                    surface: surfaceClean,
                    oldPercent: known,
                    newPercent: known,
                    resetsAt: nil
                ),
                allowZeroDelta: true
            )
            st.turns5h = db.countProviderEvents(provider: provider, hours: 5)
            st.turns7d = db.countProviderEvents(provider: provider, hours: 168)
        }

        statuses[provider] = st
    }
}
