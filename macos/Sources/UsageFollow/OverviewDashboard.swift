import SwiftUI
import Charts
import AppKit

// MARK: - Provider identity (logo + color)

enum ProviderKind: String, CaseIterable {
    case claude = "Claude"
    case antigravity = "Antigravity"
    case gemini = "Gemini"
    case aiStudio = "AI Studio"
    case chatgpt = "ChatGPT"
    case perplexity = "Perplexity"
    case grok = "Grok"
    case poe = "Poe"
    case deepseek = "DeepSeek"
    case qwen = "Qwen"

    var iconFile: String {
        switch self {
        case .aiStudio: return "aistudio"
        default: return rawValue.lowercased()
        }
    }

    var color: Color {
        switch self {
        case .claude: return Color(red: 0.85, green: 0.36, blue: 0.19)
        case .antigravity: return Color(red: 0.50, green: 0.47, blue: 0.87)
        case .gemini: return Color(red: 0.22, green: 0.54, blue: 0.87)
        case .aiStudio: return Color(red: 0.16, green: 0.48, blue: 0.94)
        case .chatgpt: return Color(red: 0.11, green: 0.62, blue: 0.46)
        case .perplexity: return Color(red: 0.12, green: 0.66, blue: 0.68)
        case .grok: return Color(red: 0.55, green: 0.58, blue: 0.66)
        case .poe: return Color(red: 0.46, green: 0.38, blue: 0.90)
        case .deepseek: return Color(red: 0.24, green: 0.45, blue: 0.95)
        case .qwen: return Color(red: 0.44, green: 0.35, blue: 0.92)
        }
    }

    init?(providerName: String) {
        self.init(rawValue: providerName)
    }
}

extension ProviderTab {
    var kind: ProviderKind? {
        switch self {
        case .claude: return .claude
        case .antigravity: return .antigravity
        case .gemini: return .gemini
        case .aiStudio: return .aiStudio
        case .chatgpt: return .chatgpt
        default: return nil
        }
    }

    var symbolName: String? {
        switch self {
        case .all: return "square.grid.2x2"
        case .history: return "clock.arrow.circlepath"
        default: return nil
        }
    }
}

private enum LogoCache {
    @MainActor static var images: [String: NSImage] = [:]

    @MainActor static func image(_ file: String) -> NSImage? {
        if let c = images[file] { return c }
        guard let url = Bundle.main.resourceURL?
            .appendingPathComponent("ProviderIcons", isDirectory: true)
            .appendingPathComponent("\(file).png"),
              let img = NSImage(contentsOf: url) else { return nil }
        images[file] = img
        return img
    }
}

/// Official provider artwork from `Resources/ProviderIcons`. The ChatGPT mark is monochrome black,
/// so it is rendered as a template and follows the light/dark appearance.
struct ProviderLogo: View {
    let kind: ProviderKind
    var size: CGFloat = 18

    var body: some View {
        if let img = LogoCache.image(kind.iconFile) {
            if kind == .chatgpt || kind == .grok {
                Image(nsImage: img)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.primary)
                    .frame(width: size, height: size)
            } else {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
            }
        } else {
            Image(systemName: "sparkles")
                .frame(width: size, height: size)
                .foregroundStyle(kind.color)
        }
    }
}

// MARK: - Level color (matches the notification ladder: 80 / 95)

func levelColor(_ percent: Double) -> Color {
    percent >= 95 ? .red : percent >= 80 ? .orange : .green
}

// MARK: - Stats from SQLite

struct DayCount: Identifiable {
    let id = UUID()
    let day: Date
    let provider: String
    let count: Int
}

struct PctPoint: Identifiable {
    let id = UUID()
    let date: Date
    let provider: String
    let percent: Double
}

struct OverviewStats {
    var days: [DayCount] = []
    var points: [PctPoint] = []
    var totals: [String: Int] = [:]
    var recent: [UsageEvent] = []
}

enum EventDate {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain = ISO8601DateFormatter()

    /// Events carry mixed formats (`...Z`, `...+07:00`, up to 9 fractional digits).
    static func parse(_ s: String) -> Date? {
        if let d = withFraction.date(from: s) { return d }
        if let d = plain.date(from: s) { return d }
        let stripped = s.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)
        return plain.date(from: stripped)
    }
}

@MainActor
func computeOverviewStats(db: UsageDatabase) -> OverviewStats {
    var stats = OverviewStats()
    let events = db.queryEvents(limit: 4000)
    let cal = Calendar.current
    let cutoff = cal.startOfDay(for: Date().addingTimeInterval(-6 * 86400))
    var perDay: [String: Int] = [:]   // "<dayTimestamp>|<provider>"

    for ev in events {
        guard let date = EventDate.parse(ev.timestamp), date >= cutoff else { continue }

        // Count "turns": skip background sync rows, and ChatGPT quota-delta rows (the Prompt row is the turn).
        let isSync = ev.scope == "UsageSync"
        let isChatGptDelta = ev.provider == "ChatGPT" && ev.scope != "Prompt"
        if !isSync && !isChatGptDelta {
            let day = cal.startOfDay(for: date)
            perDay["\(day.timeIntervalSince1970)|\(ev.provider)", default: 0] += 1
            stats.totals[ev.provider, default: 0] += 1
        }

        // Quota % over time: real quota rows only.
        let isTurnRow = ev.scope == "Prompt" || ev.scope == "UsageSync" || ev.scope == "Stop" || ev.scope.hasPrefix("Turn")
        if !isTurnRow, ev.newPercent > 0 {
            let short = ev.provider != "Claude" || ev.scope.contains("5h")
            if short {
                stats.points.append(PctPoint(date: date, provider: ev.provider, percent: ev.newPercent))
            }
        }
    }

    for (key, count) in perDay {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let ts = Double(parts[0]) else { continue }
        stats.days.append(DayCount(day: Date(timeIntervalSince1970: ts), provider: parts[1], count: count))
    }
    stats.points.sort { $0.date < $1.date }
    stats.recent = Array(events.filter { $0.scope != "UsageSync" }.prefix(3))
    return stats
}

// MARK: - Building blocks

struct UsageRing: View {
    let percent: Double?
    var size: CGFloat = 60
    var line: CGFloat = 6

    var body: some View {
        let p = max(0, min(100, percent ?? 0))
        ZStack {
            Circle().stroke(Color.primary.opacity(0.10), lineWidth: line)
            if percent != nil {
                Circle()
                    .trim(from: 0, to: p / 100)
                    .stroke(levelColor(p), style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            Text(percent.map { "\(fmt2($0))%" } ?? "--")
                .font(.system(size: size > 56 ? 12 : 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .padding(.horizontal, line)
        }
        .frame(width: size, height: size)
    }
}

struct LimitBar: View {
    let title: String
    let percent: Double?
    var trailing: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Text(percent.map { "\(fmt2($0))%" } ?? "--")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundColor(percent.map(levelColor) ?? .secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10))
                    if let p = percent {
                        Capsule()
                            .fill(levelColor(p))
                            .frame(width: geo.size.width * CGFloat(max(0, min(100, p)) / 100))
                    }
                }
            }
            .frame(height: 4)
            if !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }
}

private struct ProviderCardShell<Content: View>: View {
    let kind: ProviderKind
    let accountLine: String
    let badge: String
    let onTap: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    ProviderLogo(kind: kind, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(kind.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                        Text(accountLine.isEmpty ? "Chưa kết nối" : accountLine)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 2)
                    if !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(kind.color.opacity(0.14), in: Capsule())
                            .foregroundColor(kind.color)
                            .lineLimit(1)
                    }
                }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .contentCard(cornerRadius: 12)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Overview

private enum OverviewChartMode: String, CaseIterable {
    case bars = "Lượt/ngày"
    case line = "Mức dùng %"
}

struct OverviewView: View {
    @ObservedObject var claudeService: UsageService
    @ObservedObject var agyService: AntigravityService
    @ObservedObject var geminiService: GeminiService
    @ObservedObject var chatgptService: ChatGptService
    let db: UsageDatabase
    let onSelect: (ProviderTab) -> Void

    @State private var stats = OverviewStats()
    @State private var chartMode: OverviewChartMode = .bars

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            alertBanner
            antigravityCard
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                claudeCard
                chatgptCard
                geminiCard
                totalsTile
            }
            chartCard
            recentCard
        }
        .onAppear { refreshStats() }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in refreshStats() }
    }

    private func refreshStats() {
        stats = computeOverviewStats(db: db)
    }

    // MARK: Data helpers

    private struct Alert { let name: String; let percent: Double; let reset: String }

    private var alerts: [Alert] {
        var out: [Alert] = []
        for a in claudeService.accounts where a.enabled {
            if let fh = a.usage?.five_hour { out.append(Alert(name: "Claude · Phiên 5h", percent: fh.percent, reset: resetText(fh.resetDate))) }
            if let sd = a.usage?.seven_day { out.append(Alert(name: "Claude · Tuần", percent: sd.percent, reset: resetText(sd.resetDate))) }
        }
        for g in agyService.quotaGroups {
            for w in g.windows {
                out.append(Alert(name: "Antigravity · \(shortGroupName(g.name)) · \(shortWindow(w.label))", percent: w.usedPercent, reset: resetText(w.resetDate)))
            }
        }
        for a in geminiService.accounts {
            if let p = a.fiveHourPercent { out.append(Alert(name: "Gemini · Phiên 5h", percent: p, reset: a.fiveHourResetText)) }
            if let p = a.sevenDayPercent { out.append(Alert(name: "Gemini · Tuần", percent: p, reset: a.sevenDayResetText)) }
        }
        if chatgptService.signedIn {
            for w in chatgptService.windows { out.append(Alert(name: "ChatGPT · \(w.label)", percent: w.usedPercent, reset: w.resetText)) }
        }
        return out.filter { $0.percent >= 80 }.sorted { $0.percent > $1.percent }
    }

    private func shortGroupName(_ n: String) -> String {
        n.lowercased().contains("gemini") ? "Gemini" : "Claude/GPT"
    }

    private func shortWindow(_ l: String) -> String {
        l.hasPrefix("5h") ? "5h" : l.lowercased().contains("week") ? "Tuần" : l
    }

    // MARK: Alert banner

    @ViewBuilder private var alertBanner: some View {
        let list = alerts
        if let top = list.first {
            HStack(spacing: 8) {
                Image(systemName: top.percent >= 100 ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(levelColor(top.percent))
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(top.name) · \(fmt2(top.percent))%")
                        .font(.system(size: 11, weight: .semibold))
                    if !top.reset.isEmpty {
                        Text(top.reset).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if list.count > 1 {
                    Text("+\(list.count - 1) cảnh báo")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(levelColor(top.percent).opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: Antigravity (two model groups)

    private func agyWindow(group: AgyQuotaGroup?, prefix: String) -> AgyQuotaWindow? {
        group?.windows.first { $0.label.lowercased().hasPrefix(prefix) }
    }

    private var antigravityCard: some View {
        let groups = agyService.quotaGroups
        let claudeGroup = groups.first { !$0.name.lowercased().contains("gemini") }
        let geminiGroup = groups.first { $0.name.lowercased().contains("gemini") }
        let info = [agyService.plan?.email, agyService.plan?.planName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return ProviderCardShell(
            kind: .antigravity,
            accountLine: agyService.connected ? info : "",
            badge: agyService.connectionMode ?? "Ngoại tuyến",
            onTap: { onSelect(.antigravity) }
        ) {
            HStack(alignment: .top, spacing: 8) {
                agyGroupPanel(title: "Claude và GPT", group: claudeGroup)
                agyGroupPanel(title: "Gemini", group: geminiGroup)
            }
        }
    }

    private func agyGroupPanel(title: String, group: AgyQuotaGroup?) -> some View {
        let w5 = agyWindow(group: group, prefix: "5h")
        let wk = agyWindow(group: group, prefix: "weekly")
        let worst = [w5?.usedPercent, wk?.usedPercent].compactMap { $0 }.max() ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Text("cao nhất").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
            HStack(spacing: 8) {
                UsageRing(percent: [w5?.usedPercent, wk?.usedPercent].compactMap { $0 }.max(), size: 52, line: 5)
                VStack(alignment: .leading, spacing: 4) {
                    LimitBar(title: "5h", percent: w5?.usedPercent, trailing: resetText(w5?.resetDate))
                    LimitBar(title: "Tuần", percent: wk?.usedPercent, trailing: resetText(wk?.resetDate))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(levelColor(worst).opacity(worst >= 80 ? 0.55 : 0), lineWidth: 1)
        )
    }

    // MARK: Claude / ChatGPT / Gemini

    private var claudeCard: some View {
        let accts = claudeService.accounts.filter(\.enabled)
        let primary = accts.max { ($0.usage?.five_hour?.percent ?? -1) < ($1.usage?.five_hour?.percent ?? -1) }
        let who = primary.map { $0.email ?? $0.label } ?? ""
        let extra = accts.count > 1 ? " +\(accts.count - 1)" : ""
        return ProviderCardShell(kind: .claude, accountLine: who + extra, badge: "", onTap: { onSelect(.claude) }) {
            ringWithBars(
                ring: primary?.usage?.five_hour?.percent,
                ringCaption: "Phiên 5h · " + resetText(primary?.usage?.five_hour?.resetDate),
                barTitle: "Tuần",
                bar: primary?.usage?.seven_day?.percent
            )
        }
    }

    private var chatgptCard: some View {
        let first = chatgptService.fiveHourWindow ?? chatgptService.windows.first
        let long = chatgptService.longWindow.flatMap { $0.id == first?.id ? nil : $0 }
        let info = [chatgptService.email, chatgptService.plan].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return ProviderCardShell(kind: .chatgpt, accountLine: chatgptService.signedIn ? info : "", badge: "", onTap: { onSelect(.chatgpt) }) {
            ringWithBars(
                ring: first?.usedPercent,
                ringCaption: first.map { "\($0.label)" + ($0.resetText.isEmpty ? "" : " · \($0.resetText)") } ?? (chatgptService.signedIn ? "Đang tải..." : "Chưa đăng nhập"),
                barTitle: (long == nil || chatgptService.longWindowShortTag == "1w") ? "Tuần" : chatgptService.longWindowShortTag,
                bar: long?.usedPercent
            )
        }
    }

    private var geminiCard: some View {
        let accts = geminiService.accounts
        let primary = accts.max { ($0.fiveHourPercent ?? -1) < ($1.fiveHourPercent ?? -1) }
        let who = primary.map { $0.email ?? $0.label } ?? ""
        let extra = accts.count > 1 ? " +\(accts.count - 1)" : ""
        return ProviderCardShell(kind: .gemini, accountLine: who + extra, badge: "", onTap: { onSelect(.gemini) }) {
            ringWithBars(
                ring: primary?.fiveHourPercent,
                ringCaption: "Phiên 5h" + ((primary?.fiveHourResetText.isEmpty == false) ? " · \(primary!.fiveHourResetText)" : ""),
                barTitle: "Tuần",
                bar: primary?.sevenDayPercent
            )
        }
    }

    private func ringWithBars(ring: Double?, ringCaption: String, barTitle: String, bar: Double?) -> some View {
        HStack(spacing: 8) {
            UsageRing(percent: ring, size: 56, line: 5)
            VStack(alignment: .leading, spacing: 5) {
                Text(ringCaption)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                LimitBar(title: barTitle, percent: bar)
            }
        }
    }

    private var totalsTile: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Lượt 7 ngày")
                .font(.system(size: 12, weight: .semibold))
            ForEach(ProviderKind.allCases, id: \.self) { k in
                HStack(spacing: 6) {
                    ProviderLogo(kind: k, size: 12)
                    Text(k.rawValue).font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(stats.totals[k.rawValue] ?? 0)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .contentCard(cornerRadius: 12)
    }

    // MARK: Charts

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Hoạt động 7 ngày")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("", selection: $chartMode) {
                    ForEach(OverviewChartMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
            }
            let domain = ProviderKind.allCases.map(\.rawValue)
            let range = ProviderKind.allCases.map(\.color)
            Group {
                switch chartMode {
                case .bars:
                    if stats.days.isEmpty {
                        emptyChart
                    } else {
                        Chart(stats.days) { d in
                            BarMark(
                                x: .value("Ngày", d.day, unit: .day),
                                y: .value("Lượt", d.count)
                            )
                            .foregroundStyle(by: .value("Công cụ", d.provider))
                        }
                        .chartForegroundStyleScale(domain: domain, range: range)
                        .chartXAxis { AxisMarks(values: .stride(by: .day)) { _ in AxisValueLabel(format: .dateTime.weekday(.abbreviated)) } }
                        .environment(\.locale, Locale(identifier: "vi_VN"))
                    }
                case .line:
                    if stats.points.isEmpty {
                        emptyChart
                    } else {
                        Chart(stats.points) { p in
                            LineMark(
                                x: .value("Thời gian", p.date),
                                y: .value("%", p.percent)
                            )
                            .foregroundStyle(by: .value("Công cụ", p.provider))
                            .interpolationMethod(.monotone)
                            PointMark(
                                x: .value("Thời gian", p.date),
                                y: .value("%", p.percent)
                            )
                            .foregroundStyle(by: .value("Công cụ", p.provider))
                            .symbolSize(14)
                        }
                        .chartForegroundStyleScale(domain: domain, range: range)
                        .chartYScale(domain: 0...100)
                        .chartYAxis { AxisMarks(values: [0, 50, 80, 100]) }
                    }
                }
            }
            .frame(height: 120)
        }
        .padding(10)
        .contentCard(cornerRadius: 12)
    }

    private var emptyChart: some View {
        Text("Chưa có dữ liệu trong 7 ngày gần đây.")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Recent

    private var recentCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Gần đây").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Xem tất cả") { onSelect(.history) }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if stats.recent.isEmpty {
                Text("Chưa có sự kiện.").font(.caption2).foregroundStyle(.secondary)
            } else {
                ForEach(stats.recent) { ev in
                    HStack(spacing: 8) {
                        if let k = ProviderKind(providerName: ev.provider) {
                            ProviderLogo(kind: k, size: 16)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(eventTitle(ev))
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Text("\(ev.provider) · \(ev.timeDisplay)")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text(ev.scope == "Prompt" || ev.deltaPercent == 0 ? "Prompt" : "\(fmtDelta2(ev.deltaPercent))%")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundColor(ev.deltaPercent > 0 ? levelColor(ev.newPercent) : .secondary)
                    }
                    .padding(.top, 4)
                    .overlay(alignment: .top) { Divider().opacity(0.4) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .contentCard(cornerRadius: 12)
    }

    private func eventTitle(_ ev: UsageEvent) -> String {
        if let raw = ev.promptContent {
            // Claude Code prompts can embed "[Image: source: /path…]" attachment markers.
            let p = raw.replacingOccurrences(of: "\\[Image: source:[^\\]]*\\]?", with: "[ảnh]", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !p.isEmpty { return p }
        }
        if let t = ev.conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return ev.model
    }
}
