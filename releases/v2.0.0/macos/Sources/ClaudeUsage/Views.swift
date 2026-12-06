import SwiftUI

func usageColor(_ p: Double) -> Color { p >= 90 ? .red : p >= 70 ? .orange : .green }

func resetText(_ d: Date?) -> String {
    guard let d else { return "" }
    let s = Int(d.timeIntervalSinceNow)
    if s <= 0 { return "Đã reset" }
    let h = s / 3600, m = (s % 3600) / 60
    if h >= 24 { return "Reset sau \(h / 24) ngày \(h % 24) giờ" }
    return h > 0 ? "Reset sau \(h) giờ \(m) phút" : "Reset sau \(m) phút"
}

enum ProviderTab: String, CaseIterable, Hashable {
    case all = "Tổng quan"
    case claude = "Claude"
    case antigravity = "Antigravity"
}

// MARK: - Native Apple Liquid Glass Modifiers (macOS 26 Tahoe+)

private struct NativeLiquidGlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let cornerRadius: CGFloat
    let interactive: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !reduceTransparency {
            content.glassEffect(
                interactive ? .regular.interactive() : .regular,
                in: .rect(cornerRadius: cornerRadius)
            )
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

private struct NativeLiquidGlassCapsule: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let interactive: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !reduceTransparency {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
        #else
        content.background(.regularMaterial, in: Capsule())
        #endif
    }
}

private struct NativeGlassButtonModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private extension View {
    func nativeLiquidGlass(cornerRadius: CGFloat = 14, interactive: Bool = false) -> some View {
        modifier(NativeLiquidGlassSurface(cornerRadius: cornerRadius, interactive: interactive))
    }

    func nativeLiquidGlassCapsule(interactive: Bool = false) -> some View {
        modifier(NativeLiquidGlassCapsule(interactive: interactive))
    }

    func nativeGlassButton(prominent: Bool = false) -> some View {
        modifier(NativeGlassButtonModifier(prominent: prominent))
    }
}

// MARK: - Metric & History Views

struct MetricBarRow: View {
    let title: String
    let percent: Double
    let resetLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer()
                Text("\(Int(percent.rounded()))%")
                    .monospacedDigit()
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(usageColor(percent))
            }
            ProgressView(value: min(max(percent, 0), 100), total: 100)
                .tint(usageColor(percent))
            HStack {
                if !resetLabel.isEmpty {
                    Text(resetLabel).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text("Còn \(max(0, 100 - Int(percent.rounded())))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct LogHistoryView: View {
    @ObservedObject var logger = UsageLogger.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Lịch sử tiêu thụ")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Xem log") { logger.openLogFolder() }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                if !logger.history.isEmpty {
                    Button("Xoá") { logger.clearHistory() }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                }
            }

            if logger.history.isEmpty {
                Text("Chưa có ghi nhận thay đổi (tự kiểm tra mỗi 60s)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(logger.history.prefix(8)) { entry in
                            HStack {
                                Text(entry.scope).font(.caption2.weight(.semibold)).lineLimit(1)
                                Spacer()
                                let sign = entry.deltaPercent > 0 ? "+" : "-"
                                Text("\(sign)\(String(format: "%.1f", abs(entry.deltaPercent)))% → \(Int(entry.newPercent))%")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundColor(entry.deltaPercent > 0 ? .red : .green)
                                Text(entry.timestamp.formatted(date: .omitted, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(maxHeight: 130)
            }
        }
        .padding(10)
        .nativeLiquidGlass(cornerRadius: 14)
    }
}

// MARK: - Main Popover View (Native Apple Liquid Glass)

struct PopoverView: View {
    @ObservedObject var claudeService: UsageService
    @ObservedObject var agyService: AntigravityService
    var onLogin: () -> Void = {}

    @State private var selectedTab: ProviderTab = .all
    @State private var keyInput = ""
    @Namespace private var glassNS

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 10) {
                mainLayout
            }
        } else {
            mainLayout
        }
        #else
        mainLayout
        #endif
    }

    private var mainLayout: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar
            tabBar

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if selectedTab == .all || selectedTab == .claude {
                        claudeSection(compact: selectedTab == .all)
                    }
                    if selectedTab == .all || selectedTab == .antigravity {
                        antigravitySection(compact: selectedTab == .all)
                    }
                    LogHistoryView()
                }
            }
            .frame(maxHeight: 410)

            footerBar
        }
        .padding(12)
        .frame(width: 360)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("Usage Follow").font(.headline)
            Text("v2")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .nativeLiquidGlassCapsule()
            Spacer()
            if claudeService.loading || agyService.loading {
                ProgressView().controlSize(.small)
            }
            Button {
                claudeService.refresh()
                agyService.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .nativeLiquidGlassCapsule(interactive: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .nativeLiquidGlass(cornerRadius: 14)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(ProviderTab.allCases, id: \.self) { tab in
                let active = selectedTab == tab
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        selectedTab = tab
                    }
                } label: {
                    Text(tab.rawValue)
                        .font(.caption.weight(active ? .semibold : .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .modifier(TabGlassSelectionModifier(active: active, namespace: glassNS))
            }
        }
        .padding(4)
        .nativeLiquidGlassCapsule()
    }

    private var footerBar: some View {
        HStack {
            if let t = claudeService.lastUpdated ?? agyService.lastUpdated {
                Text("Cập nhật \(t.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if claudeService.hasKey {
                Button("Đăng xuất") { claudeService.signOut() }
                    .controlSize(.small)
                    .nativeGlassButton()
            }
            Button("Thoát") { NSApp.terminate(nil) }
                .controlSize(.small)
                .nativeGlassButton()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .nativeLiquidGlass(cornerRadius: 12)
    }

    @ViewBuilder
    private func claudeSection(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("CLAUDE").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Text(claudeService.hasKey ? "Đã kết nối" : "Chưa kết nối")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !claudeService.hasKey {
                Button(action: { claudeService.importFromClaudeDesktop() }) {
                    Text("Đồng bộ từ Claude Desktop (1-Click)").frame(maxWidth: .infinity)
                }
                .nativeGlassButton(prominent: true)
                .controlSize(.small)

                if !compact {
                    Button("Đăng nhập Web Claude") { onLogin() }
                        .nativeGlassButton()
                        .controlSize(.small)
                    HStack {
                        SecureField("sk-ant-sid...", text: $keyInput).textFieldStyle(.roundedBorder)
                        Button("Lưu") { claudeService.saveKey(keyInput); keyInput = "" }
                            .nativeGlassButton()
                            .disabled(keyInput.isEmpty)
                    }
                }
            } else if let u = claudeService.usage {
                if let fh = u.five_hour {
                    MetricBarRow(title: "Phiên 5 giờ", percent: fh.percent, resetLabel: resetText(fh.resetDate))
                }
                if let sd = u.seven_day {
                    MetricBarRow(title: "Hàng tuần (tất cả model)", percent: sd.percent, resetLabel: resetText(sd.resetDate))
                }
                if !compact {
                    if let op = u.seven_day_opus {
                        MetricBarRow(title: "Hàng tuần - Opus", percent: op.percent, resetLabel: resetText(op.resetDate))
                    }
                    if let sn = u.seven_day_sonnet {
                        MetricBarRow(title: "Hàng tuần - Sonnet", percent: sn.percent, resetLabel: resetText(sn.resetDate))
                    }
                }
            }

            if let e = claudeService.error {
                Text(e).font(.caption2).foregroundStyle(.red)
            }
        }
        .padding(10)
        .nativeLiquidGlass(cornerRadius: 14)
    }

    @ViewBuilder
    private func antigravitySection(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ANTIGRAVITY").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Text(agyService.connected ? "Đang chạy" : "Ngoại tuyến")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let plan = agyService.plan,
               let avail = plan.availableCredits,
               let monthly = plan.monthlyCredits,
               monthly > 0 {
                let pct = Double(max(0, monthly - avail)) / Double(monthly) * 100.0
                MetricBarRow(title: "Prompt Credits (\(avail)/\(monthly))", percent: pct, resetLabel: plan.planName ?? "Chu kỳ tháng")
            }

            let list = compact ? Array(agyService.models.prefix(3)) : agyService.models
            ForEach(list) { m in
                MetricBarRow(title: m.label, percent: m.usedPercent, resetLabel: resetText(m.resetDate))
            }

            if let e = agyService.error {
                Text(e).font(.caption2).foregroundStyle(.red)
            }
        }
        .padding(10)
        .nativeLiquidGlass(cornerRadius: 14)
    }
}

private struct TabGlassSelectionModifier: ViewModifier {
    let active: Bool
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if active {
                content
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("activeTab", in: namespace)
            } else {
                content
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        if active {
            content.background(Color.accentColor.opacity(0.22), in: Capsule())
        } else {
            content
        }
    }
}
