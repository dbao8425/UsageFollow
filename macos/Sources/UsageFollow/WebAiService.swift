import Foundation

struct WebAiStatus: Sendable {
    var turns5h: Int = 0
    var turns7d: Int = 0
    var lastPercent: Double? = nil
    var statusNote: String? = nil
    var lastModel: String? = nil
    var limitHit: Bool = false
    var lastUpdated: Date? = nil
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
        percent: Double?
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
            st.lastPercent = min(max(p, 0), 100)
        }

        if !isStatusOnly {
            let curCount5h = db.countProviderEvents(provider: provider, hours: 5)
            let estNewPct = limitHit ? 100.0 : (percent ?? min(95.0, Double(curCount5h + 1) * 4.0))
            let estOldPct = max(0.0, estNewPct - 4.0)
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
                    oldPercent: estOldPct,
                    newPercent: estNewPct,
                    resetsAt: nil
                ),
                allowZeroDelta: true
            )
            st.turns5h = db.countProviderEvents(provider: provider, hours: 5)
            st.turns7d = db.countProviderEvents(provider: provider, hours: 168)
            if st.lastPercent == nil {
                st.lastPercent = estNewPct
            }
        }

        statuses[provider] = st
    }
}
