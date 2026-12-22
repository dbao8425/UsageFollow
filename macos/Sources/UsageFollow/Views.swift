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
    case gemini = "Gemini"
    case aiStudio = "AI Studio"
    case chatgpt = "ChatGPT"
    case history = "Lịch sử"
}

enum HistoryFilter: String, CaseIterable, Hashable {
    case all = "Tất cả"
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

    var providerQuery: String? {
        self == .all ? nil : rawValue
    }
}

enum HistoryDeviceFilter: String, CaseIterable, Hashable {
    case all = "Tất cả máy"
    case thisDevice = "Chỉ máy này"
}

private func relativeSeenText(_ iso: String) -> String {
    let f = ISO8601DateFormatter()
    guard let d = f.date(from: iso) else { return iso }
    let secs = max(0, Int(Date().timeIntervalSince(d)))
    if secs < 60 { return "vừa xong" }
    if secs < 3600 { return "\(secs / 60) phút trước" }
    if secs < 86400 { return "\(secs / 3600) giờ trước" }
    return "\(secs / 86400) ngày trước"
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

private struct FloatingGlassCapsuleModifier: ViewModifier {
    let active: Bool
    let hovered: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: .capsule)
                .overlay(
                    Capsule()
                        .strokeBorder(
                            active
                                ? Color.accentColor.opacity(0.55)
                                : Color.white.opacity(hovered ? 0.50 : 0.30),
                            lineWidth: active ? 1.25 : 0.9
                        )
                )
                .shadow(color: .black.opacity(hovered ? 0.22 : 0.14), radius: hovered ? 16 : 10, x: 0, y: 6)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        active
                            ? Color.accentColor.opacity(0.55)
                            : Color.white.opacity(hovered ? 0.48 : 0.28),
                        lineWidth: active ? 1.25 : 1.0
                    )
            )
            .shadow(color: .black.opacity(hovered ? 0.22 : 0.14), radius: hovered ? 16 : 10, x: 0, y: 6)
    }
}

private struct TabGlassSelectionModifier: ViewModifier {
    let active: Bool
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if active {
                content
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID(id, in: namespace)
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

private struct ContentCardSurface: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.68))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

extension View {
    func nativeLiquidGlass(cornerRadius: CGFloat = 14, interactive: Bool = false) -> some View {
        modifier(NativeLiquidGlassSurface(cornerRadius: cornerRadius, interactive: interactive))
    }

    func contentCard(cornerRadius: CGFloat = 14) -> some View {
        modifier(ContentCardSurface(cornerRadius: cornerRadius))
    }

    func nativeLiquidGlassCapsule(interactive: Bool = false) -> some View {
        modifier(NativeLiquidGlassCapsule(interactive: interactive))
    }

    func nativeGlassButton(prominent: Bool = false) -> some View {
        modifier(NativeGlassButtonModifier(prominent: prominent))
    }
}

// MARK: - Reusable Metric & Tag Components

struct MetricBarRow: View {
    let title: String
    let percent: Double
    let resetLabel: String
    var badge: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                }
                Spacer()
                Text("\(fmt2(percent))%")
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
                Text("Còn \(fmt2(max(0, 100.0 - percent)))%")
                    .monospacedDigit()
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TagBadge: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

private struct KpiTileView: View {
    let title: String
    let primaryText: String
    let primaryColor: Color
    let subtitle: String
    let footer: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(primaryText)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(primaryColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(footer)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .contentCard(cornerRadius: 12)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - History Event Card

private struct UsageEventCard: View {
    let event: UsageEvent
    var localDeviceId: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("\(event.provider) · \(event.accountLabel)")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                TagBadge(text: event.surface, tint: .blue)
                if !event.deviceName.isEmpty {
                    let isLocal = !localDeviceId.isEmpty && event.deviceId == localDeviceId
                    TagBadge(
                        text: event.deviceName,
                        tint: isLocal ? .teal : .indigo
                    )
                }
                Spacer()
                Text(event.timeDisplay)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Text(event.model)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                TagBadge(text: "Effort: \(event.effort)", tint: .purple)
                Spacer()
                if event.scope == "Prompt" && event.deltaPercent == 0 {
                    Text("Prompt · hạn mức \(fmt2(event.newPercent))%")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                } else if event.deltaPercent == 0 && event.newPercent == 0 {
                    Text("Phiên thủ công")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(fmtDelta2(event.deltaPercent))% → \(fmt2(event.newPercent))% (còn \(fmt2(event.remainingPercent))%)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundColor(event.deltaPercent > 0 ? .red : .green)
                }
            }

            if let rawTitle = event.conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty,
               rawTitle.caseInsensitiveCompare("Cách sử dụng") != .orderedSame {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("💬 Hội thoại:")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(rawTitle)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }

            if let prompt = event.promptContent?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("▸ Prompt:")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tertiary)
                    Text(prompt)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Main Popover View (Native Apple Liquid Glass)

struct PopoverView: View {
    @ObservedObject var claudeService: UsageService
    @ObservedObject var agyService: AntigravityService
    @ObservedObject var geminiService: GeminiService
    @ObservedObject var aiStudioService: AiStudioService
    @ObservedObject var chatgptService: ChatGptService
    @ObservedObject var ingestServer: IngestServer
    @ObservedObject var updaterService: UpdaterService
    @ObservedObject var syncService: SyncService
    @ObservedObject var notificationService: NotificationService
    @ObservedObject var db: UsageDatabase
    var onLogin: () -> Void = {}
    var initialTab: ProviderTab = .all
    var initialSettings: Bool = false
    var onBackToControlCenter: (() -> Void)? = nil

    @State private var selectedTab: ProviderTab = .all
    @State private var showTabDropdown = false
    @State private var dropdownExpanded = false
    @State private var hoveredTab: ProviderTab? = nil

    private func openTabDropdown() {
        showTabDropdown = true
        dropdownExpanded = false
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                dropdownExpanded = true
            }
        }
    }

    private func closeTabDropdown(select tab: ProviderTab? = nil) {
        if let tab {
            selectedTab = tab
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            dropdownExpanded = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            if !dropdownExpanded {
                showTabDropdown = false
            }
        }
    }
    @State private var showSettingsPanel = false

    // Settings / Sync inputs
    @State private var syncClientIdInput = ""
    @State private var syncClientSecretInput = ""
    @State private var showSyncOAuthFields = false
    @State private var deviceNameInput = ""

    // Claude inputs
    @State private var showAddClaude = false
    @State private var claudeLabelInput = ""
    @State private var claudeKeyInput = ""

    // Antigravity Cloud & Manual inputs
    @State private var showCloudAgy = false
    @State private var agyCloudLabelInput = ""
    @State private var agyCloudTokenInput = ""
    @State private var showManualAgy = false
    @State private var showAgyModelDetails = false
    @State private var agyPortInput = ""
    @State private var agyTokenInput = ""

    // Gemini inputs
    @State private var showAddGemini = false
    @State private var geminiLabelInput = ""
    @State private var geminiEmailInput = ""
    @State private var geminiKeyInput = ""

    @State private var showManualGeminiLog = false
    @State private var manualGeminiAccountId = ""
    @State private var manualGeminiModel = "Gemini 2.5 Pro"
    @State private var manualGeminiEffort = "Standard"
    @State private var manualGeminiSurface = ""
    @State private var manualGeminiTitle = ""
    @State private var manualGeminiPrompt = ""
    @State private var aiStudioProjectInput = ""
    @State private var aiStudioLimitInput = ""

    // History inputs
    @State private var historyFilter: HistoryFilter = .all
    @State private var historyDeviceFilter: HistoryDeviceFilter = .all
    @State private var exportNotice: String?

    @Namespace private var glassNS
    @Namespace private var historyFilterNS

    var body: some View {
        mainLayout
    }

    private var mainLayout: some View {
        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 10) {
                headerBar

                if let manifest = updaterService.availableManifest, !showSettingsPanel {
                    updateBanner(manifest: manifest)
                }

                if showSettingsPanel {
                    ScrollView(.vertical, showsIndicators: true) {
                        settingsAndSyncPanel
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                } else {
                    tabBar

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 10) {
                            switch selectedTab {
                            case .all:
                                dashboardOverview
                            case .claude:
                                claudeSection(compact: false)
                            case .antigravity:
                                antigravitySection(compact: false)
                            case .gemini:
                                geminiSection
                            case .aiStudio:
                                aiStudioSection
                            case .chatgpt:
                                chatgptSection
                            case .history:
                                historySection
                            }
                        }
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }

                footerBar
            }
            .padding(12)
            .blur(radius: dropdownExpanded ? 10 : 0)
            .scaleEffect(dropdownExpanded ? 0.96 : 1.0)
            .allowsHitTesting(!showTabDropdown)
            .animation(.spring(response: 0.36, dampingFraction: 0.82), value: dropdownExpanded)

            if showTabDropdown && !showSettingsPanel {
                Color.black.opacity(dropdownExpanded ? 0.22 : 0.0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .animation(.easeOut(duration: 0.24), value: dropdownExpanded)
                    .onTapGesture {
                        closeTabDropdown()
                    }

                controlCenterTabOverlay
                    .padding(.top, 54)
                    .padding(.horizontal, 26)
            }
        }
        .frame(maxWidth: onBackToControlCenter != nil ? .infinity : 420, maxHeight: onBackToControlCenter != nil ? .infinity : 576)
        .onAppear {
            selectedTab = initialTab
            showSettingsPanel = initialSettings
            syncClientIdInput = syncService.clientId
            syncClientSecretInput = syncService.clientSecret
            deviceNameInput = db.localDeviceName
        }
        .onChange(of: initialTab) { newVal in
            selectedTab = newVal
        }
        .onChange(of: initialSettings) { newVal in
            showSettingsPanel = newVal
        }
    }

    // MARK: - Header, Tabs & Footer

    private var headerBar: some View {
        HStack(spacing: 8) {
            if let onBack = onBackToControlCenter {
                Button {
                    onBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Quay lại Control Center")
            }
            Text("Usage Follow").font(.headline)
            Text("v\(UpdaterService.currentVersion)")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.08), in: Capsule())
            if syncService.signedIn {
                Image(systemName: syncService.syncing ? "arrow.triangle.2.circlepath" : "icloud.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(syncService.error != nil ? Color.orange : Color.accentColor)
                    .help(syncService.email ?? "Google Sync đang bật")
            }
            Spacer()
            if claudeService.loading || agyService.loading || geminiService.loading || aiStudioService.loading || chatgptService.loading || syncService.syncing {
                ProgressView().controlSize(.small)
            }
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    showSettingsPanel.toggle()
                    if showSettingsPanel {
                        syncClientIdInput = syncService.clientId
                        syncClientSecretInput = syncService.clientSecret
                        deviceNameInput = db.localDeviceName
                    }
                }
            } label: {
                Image(systemName: showSettingsPanel ? "xmark" : "gearshape")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(
                        (showSettingsPanel || updaterService.hasUpdate ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.08)),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help("Cài đặt Đồng bộ, Thông báo & Cập nhật")

            Button {
                claudeService.refresh()
                agyService.refresh()
                geminiService.refresh()
                aiStudioService.refresh()
                chatgptService.refresh()
                if syncService.signedIn && syncService.syncEnabled {
                    Task { await syncService.syncNow() }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .nativeLiquidGlass(cornerRadius: 14)
    }

    private func updateBanner(manifest: UpdateManifest) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(Color.accentColor)
            Text("Có bản mới v\(manifest.version)")
                .font(.caption.weight(.semibold))
            Spacer()
            Button("Xem & Cập nhật") {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    showSettingsPanel = true
                }
            }
            .controlSize(.mini)
            .nativeGlassButton(prominent: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.3), lineWidth: 1))
    }

    // MARK: - Settings, Auto-Updater, Google Sync & Notifications Panel

    private var settingsAndSyncPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. Auto-Updater Card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("CẬP NHẬT ỨNG DỤNG").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Kênh", selection: Binding(
                        get: { updaterService.channel },
                        set: { updaterService.setChannel($0) }
                    )) {
                        ForEach(UpdateChannel.allCases) { ch in
                            Text(ch.displayName).tag(ch)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 130)
                    .controlSize(.mini)
                }

                HStack(spacing: 8) {
                    Text("Hiện tại: v\(UpdaterService.currentVersion)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(updaterService.checking ? "Đang kiểm tra..." : "Kiểm tra cập nhật") {
                        Task { await updaterService.checkForUpdates(silent: false) }
                    }
                    .controlSize(.small)
                    .nativeGlassButton()
                    .disabled(updaterService.checking || updaterService.downloading)
                }

                if let manifest = updaterService.availableManifest {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TagBadge(text: "Có bản mới v\(manifest.version)", tint: .green)
                            if let pub = manifest.published_at, !pub.isEmpty {
                                Text(String(pub.prefix(10)))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        if let notes = manifest.notes, !notes.isEmpty {
                            Text(notes)
                                .font(.caption2)
                                .foregroundStyle(.primary)
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                        }
                        if updaterService.downloading {
                            ProgressView(value: updaterService.downloadProgress, total: 1.0)
                            Text("\(Int(updaterService.downloadProgress * 100))% · \(updaterService.statusText ?? "Đang tải...")")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Cập nhật & Khởi động lại") {
                                Task { await updaterService.downloadAndInstall() }
                            }
                            .controlSize(.small)
                            .nativeGlassButton(prominent: true)
                        }
                    }
                } else if let st = updaterService.statusText, !st.isEmpty {
                    Text(st).font(.caption2).foregroundStyle(.secondary)
                }

                if let err = updaterService.error, !err.isEmpty {
                    Text(err).font(.caption2).foregroundStyle(.red)
                }
            }
            .padding(10)
            .contentCard(cornerRadius: 14)

            // 2. Native Notifications Card
            VStack(alignment: .leading, spacing: 6) {
                Text("THÔNG BÁO HỆ THỐNG").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Toggle(isOn: Binding(
                    get: { notificationService.enabled },
                    set: { notificationService.setEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cảnh báo hạn mức & Reset")
                            .font(.caption.weight(.medium))
                        Text("Thông báo khi Claude, Antigravity, Gemini hoặc ChatGPT đạt 80%, 95% hoặc vừa Reset.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(10)
            .contentCard(cornerRadius: 14)

            // 3. Google Drive Cloud Sync Card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("ĐỒNG BỘ CLOUD (GOOGLE DRIVE)").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    Spacer()
                    if syncService.signedIn {
                        TagBadge(text: "Đã kết nối", tint: .green)
                    } else {
                        TagBadge(text: "Chưa kết nối", tint: .secondary)
                    }
                }

                // Device Name
                HStack(spacing: 6) {
                    Text("Tên máy:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("Tên thiết bị", text: $deviceNameInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Button("Lưu") {
                        db.updateLocalDeviceName(deviceNameInput)
                    }
                    .controlSize(.mini)
                    .nativeGlassButton()
                }

                // OAuth Client Credentials
                DisclosureGroup("Cấu hình Google Cloud OAuth (Client ID / Secret)", isExpanded: $showSyncOAuthFields) {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Google OAuth Client ID (Desktop app)", text: $syncClientIdInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        SecureField("Google OAuth Client Secret", text: $syncClientSecretInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        HStack {
                            Button("Lưu OAuth") {
                                syncService.saveOAuthCredentials(
                                    clientId: syncClientIdInput,
                                    clientSecret: syncClientSecretInput
                                )
                            }
                            .controlSize(.small)
                            .nativeGlassButton(prominent: true)
                            Spacer()
                            Text("Scope: drive.file")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption2.weight(.semibold))

                if syncService.signedIn {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(syncService.email ?? "Google Drive Sync")
                                .font(.caption.weight(.semibold))
                            if let t = syncService.lastSyncAt {
                                Text("Đồng bộ gần nhất: \(t.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button(syncService.syncing ? "Đang đồng bộ..." : "Đồng bộ ngay") {
                            Task { await syncService.syncNow() }
                        }
                        .controlSize(.small)
                        .nativeGlassButton(prominent: true)
                        .disabled(syncService.syncing)

                        Button("Đăng xuất") {
                            syncService.signOut()
                        }
                        .controlSize(.small)
                        .nativeGlassButton()
                    }
                } else {
                    Button(syncService.signingIn ? "Đang chờ Google..." : "Đăng nhập Google Sync") {
                        syncService.saveOAuthCredentials(
                            clientId: syncClientIdInput,
                            clientSecret: syncClientSecretInput
                        )
                        syncService.signIn()
                    }
                    .controlSize(.small)
                    .nativeGlassButton(prominent: true)
                    .disabled(syncService.signingIn)
                }

                if let err = syncService.error, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }

                Toggle("Đồng bộ nội dung prompt", isOn: Binding(
                    get: { syncService.syncPrompts },
                    set: { syncService.setSyncPrompts($0) }
                ))
                .font(.caption)
                .toggleStyle(.switch)
                .controlSize(.small)

                HStack {
                    Text("Thời gian lưu trữ:")
                        .font(.caption)
                    Spacer()
                    Picker("Retention", selection: Binding(
                        get: { syncService.retention },
                        set: { syncService.setRetention($0) }
                    )) {
                        ForEach(SyncRetention.allCases) { r in
                            Text(r.displayName).tag(r)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                    .controlSize(.mini)
                }

                if !syncService.connectedDevices.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Thiết bị đang liên thông (\(syncService.connectedDevices.count))")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                        ForEach(syncService.connectedDevices) { dev in
                            HStack(spacing: 6) {
                                Image(systemName: dev.os.lowercased().contains("win") ? "desktopcomputer" : "laptopcomputer")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(dev.device_name)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                if dev.device_id == db.localDeviceId {
                                    TagBadge(text: "Máy này", tint: .teal)
                                }
                                Spacer()
                                Text(relativeSeenText(dev.last_seen))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(6)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }

                if let st = syncService.statusText, !st.isEmpty {
                    Text(st).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .contentCard(cornerRadius: 14)
        }
    }

    private var aiProviderTabs: [ProviderTab] {
        [.claude, .antigravity, .gemini, .aiStudio, .chatgpt]
    }

    private var isOnAiProviderTab: Bool {
        aiProviderTabs.contains(selectedTab)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            // 1. Tổng quan (1-click)
            let overviewActive = selectedTab == .all
            Button {
                if showTabDropdown {
                    closeTabDropdown(select: .all)
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        selectedTab = .all
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Tổng quan")
                        .font(.caption.weight(overviewActive ? .semibold : .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(overviewActive ? Color.primary.opacity(0.12) : Color.clear, in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 2. Droplist chỉ gồm 5 công cụ AI
            Button {
                if showTabDropdown {
                    closeTabDropdown()
                } else {
                    openTabDropdown()
                }
            } label: {
                HStack(spacing: 6) {
                    if isOnAiProviderTab, let kind = selectedTab.kind {
                        ProviderLogo(kind: kind, size: 15)
                        Text(selectedTab.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Công cụ AI")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    if isOnAiProviderTab, let pctText = tabLiveBadge(for: selectedTab) {
                        Text(pctText)
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showTabDropdown ? 180 : 0))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(
                    (isOnAiProviderTab || showTabDropdown) ? Color.primary.opacity(0.12) : Color.clear,
                    in: Capsule()
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 3. Lịch sử (1-click)
            let historyActive = selectedTab == .history
            Button {
                if showTabDropdown {
                    closeTabDropdown(select: .history)
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        selectedTab = .history
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Lịch sử")
                        .font(.caption.weight(historyActive ? .semibold : .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(historyActive ? Color.primary.opacity(0.12) : Color.clear, in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(4)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
    }

    /// Floating iOS/macOS 26 Control Center-style separate Liquid Glass capsules (no outer box).
    private var controlCenterTabOverlay: some View {
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 10) {
                    floatingCapsuleStack
                }
            } else {
                floatingCapsuleStack
            }
            #else
            floatingCapsuleStack
            #endif
        }
    }

    private var floatingCapsuleStack: some View {
        VStack(spacing: 10) {
            ForEach(Array(aiProviderTabs.enumerated()), id: \.element) { idx, tab in
                let active = selectedTab == tab
                let hovered = hoveredTab == tab
                Button {
                    closeTabDropdown(select: tab)
                } label: {
                    ZStack {
                        // Centered title + subtitle (matches iOS 26 Focus capsule layout)
                        VStack(spacing: 2) {
                            Text(tab.rawValue)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                            if let sub = tabLiveSubtitle(for: tab) {
                                Text(sub)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 44)

                        // Left logo + Right checkmark/indicator
                        HStack {
                            if let kind = tab.kind {
                                ProviderLogo(kind: kind, size: 22)
                            }
                            Spacer()
                            if active {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                            } else {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary.opacity(0.75))
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .modifier(FloatingGlassCapsuleModifier(active: active, hovered: hovered))
                .offset(y: dropdownExpanded ? 0 : -CGFloat(idx) * 64 - 24)
                .scaleEffect(dropdownExpanded ? (hovered ? 1.02 : 1.0) : (idx == 0 ? 0.78 : 0.62), anchor: .top)
                .opacity(dropdownExpanded ? 1.0 : 0.0)
                .animation(
                    .spring(response: dropdownExpanded ? 0.42 : 0.26, dampingFraction: dropdownExpanded ? 0.78 : 0.88)
                        .delay(dropdownExpanded ? Double(idx) * 0.032 : Double(aiProviderTabs.count - 1 - idx) * 0.018),
                    value: dropdownExpanded
                )
                .animation(.spring(response: 0.22, dampingFraction: 0.82), value: hovered)
                .onHover { inside in
                    hoveredTab = inside ? tab : (hoveredTab == tab ? nil : hoveredTab)
                }
            }
        }
    }

    private func tabLiveSubtitle(for tab: ProviderTab) -> String? {
        switch tab {
        case .claude:
            if let p = claudeService.maxFiveHourPercent { return "Phiên 5h · \(fmt2(p))%" }
            return "Web · Desktop · Code · Office"
        case .antigravity:
            if let p = agyService.maxUsedPercent { return "Đã dùng · \(fmt2(p))%" }
            return "Gemini & Claude/GPT pools"
        case .gemini:
            if let p = geminiService.accounts.filter(\.enabled).compactMap(\.fiveHourPercent).max() {
                return "Google One · \(fmt2(p))%"
            }
            return "Gemini Web & Google One"
        case .aiStudio:
            if aiStudioService.signedIn {
                return "API hôm nay · \(aiStudioService.requestsToday)/\(aiStudioService.dailyLimit) RPD"
            }
            return aiStudioService.webPrompts24h > 0
                ? "Web 24h · \(aiStudioService.webPrompts24h) lượt"
                : "Web & API Key (Cloud Monitoring)"
        case .chatgpt:
            if let p = chatgptService.fiveHourWindow?.usedPercent { return "Phiên 5h · \(fmt2(p))%" }
            return "ChatGPT / Codex OAuth"
        case .all, .history:
            return nil
        }
    }

    private func tabLiveBadge(for tab: ProviderTab) -> String? {
        switch tab {
        case .claude:
            if let p = claudeService.maxFiveHourPercent { return "\(fmt2(p))%" }
            return nil
        case .antigravity:
            if let p = agyService.maxUsedPercent { return "\(fmt2(p))%" }
            return nil
        case .gemini:
            let p = geminiService.accounts.filter(\.enabled).compactMap(\.fiveHourPercent).max()
            return p.map { "\(fmt2($0))%" }
        case .aiStudio:
            if aiStudioService.signedIn {
                return "\(aiStudioService.requestsToday)/\(aiStudioService.dailyLimit)"
            }
            return aiStudioService.webPrompts24h > 0 ? "\(aiStudioService.webPrompts24h) lượt" : nil
        case .chatgpt:
            if let p = chatgptService.fiveHourWindow?.usedPercent { return "\(fmt2(p))%" }
            return nil
        case .all, .history:
            return nil
        }
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(ingestServer.isListening ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
                .help(ingestServer.isListening ? "Bridge extension đang nghe tại 127.0.0.1:47821" : "Bridge extension chưa bật (cổng 47821)")
            if let t = [claudeService.lastUpdated, agyService.lastUpdated, geminiService.lastUpdated, aiStudioService.lastUpdated, chatgptService.lastUpdated].compactMap({ $0 }).max() {
                Text("Cập nhật \(t.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(ingestServer.isListening ? "Bridge :47821 · Sẵn sàng" : "SQLite · 2-decimal")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Mở DB") { db.openDBFolder() }
                .controlSize(.small)
                .nativeGlassButton()
            Button("Thoát") { NSApp.terminate(nil) }
                .controlSize(.small)
                .nativeGlassButton()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .nativeLiquidGlass(cornerRadius: 12)
    }

    // MARK: - v2.6.0 Dashboard Overview

    private var dashboardOverview: some View {
        OverviewView(
            claudeService: claudeService,
            agyService: agyService,
            geminiService: geminiService,
            chatgptService: chatgptService,
            db: db,
            onSelect: { tab in
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    selectedTab = tab
                }
            }
        )
    }

    // MARK: - Claude Section

    @ViewBuilder
    private func claudeSection(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("CLAUDE").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(claudeService.accounts.filter(\.enabled).count)/\(claudeService.accounts.count) tài khoản")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if claudeService.accounts.isEmpty {
                Button(action: { claudeService.importFromClaudeDesktop(label: claudeLabelInput) }) {
                    Text("Đồng bộ từ Claude Desktop (1-Click)").frame(maxWidth: .infinity)
                }
                .nativeGlassButton(prominent: true)
                .controlSize(.small)

                if !compact {
                    Button("Đồng bộ từ Trình duyệt (1-Click)") {
                        claudeService.importFromBrowser(label: claudeLabelInput)
                    }
                    .nativeGlassButton()
                    .controlSize(.small)
                }
            } else {
                ForEach(claudeService.accounts) { acct in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(acct.label)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            if let email = acct.email, !email.isEmpty {
                                Text(email)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if acct.loading {
                                ProgressView().controlSize(.mini)
                            }
                            if !compact {
                                Toggle("", isOn: Binding(
                                    get: { acct.enabled },
                                    set: { claudeService.toggleAccount(id: acct.id, enabled: $0) }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .labelsHidden()

                                Button {
                                    claudeService.removeAccount(id: acct.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption2)
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if acct.enabled, let u = acct.usage {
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
                        } else if !acct.enabled {
                            Text("Đã tắt theo dõi")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if acct.loading {
                            Text("Đang tải hạn mức...")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if let err = acct.error {
                            Text(err).font(.caption2).foregroundStyle(.red)
                        }
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if let globalErr = claudeService.error {
                Text(globalErr).font(.caption2).foregroundStyle(.red)
            }

            if claudeService.localCodeSummary.hasLogs {
                let cc = claudeService.localCodeSummary
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("CLAUDE CODE · LOG CỤC BỘ (MÁY NÀY)")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(Color(red: 0.85, green: 0.47, blue: 0.34))
                        Spacer()
                        Text("\(cc.fileCount) file · Offline")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("5 giờ qua (\(cc.window5h.turns) lượt)")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text("\(formatTokenCount(cc.window5h.totalTokens)) tok (Think \(formatTokenCount(cc.window5h.thinkingTokens)))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("7 ngày qua (\(cc.window7d.turns) lượt)")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text("\(formatTokenCount(cc.window7d.totalTokens)) tok (I/O \(formatTokenCount(cc.window7d.billableIOTokens)) · Cache \(formatTokenCount(cc.window7d.cacheReadTokens)))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    if !compact && !cc.modelBreakdown7d.isEmpty {
                        Text("Theo Model & Effort (7 ngày):")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(cc.modelBreakdown7d) { m in
                            HStack {
                                Text("\(m.model) · \(m.effort)")
                                    .font(.caption2)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(m.turns) lượt · \(formatTokenCount(m.totalTokens))")
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if !compact && !cc.recentSessions.isEmpty {
                        Text("Phiên gần đây:")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(cc.recentSessions.prefix(4)) { s in
                            HStack {
                                Text(s.gitBranch.map { "\(s.title) (\($0))" } ?? s.title)
                                    .font(.caption2)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(s.lastActiveDisplay) · \(formatTokenCount(s.totalTokens))")
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }

            if !compact {
                DisclosureGroup("Thêm tài khoản Claude", isExpanded: $showAddClaude) {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Nhãn tài khoản (vd: Cá nhân, Công việc)", text: $claudeLabelInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                        HStack(spacing: 6) {
                            Button("Claude Desktop") {
                                claudeService.importFromClaudeDesktop(label: claudeLabelInput)
                                claudeLabelInput = ""
                            }
                            .nativeGlassButton(prominent: true)
                            .controlSize(.small)

                            Button("Trình duyệt") {
                                claudeService.importFromBrowser(label: claudeLabelInput)
                                claudeLabelInput = ""
                            }
                            .nativeGlassButton()
                            .controlSize(.small)

                            Button("Web Login") { onLogin() }
                                .nativeGlassButton()
                                .controlSize(.small)
                        }

                        HStack(spacing: 6) {
                            SecureField("sk-ant-sid...", text: $claudeKeyInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            Button("Lưu") {
                                claudeService.addAccount(label: claudeLabelInput, rawKey: claudeKeyInput)
                                claudeLabelInput = ""
                                claudeKeyInput = ""
                            }
                            .nativeGlassButton()
                            .controlSize(.small)
                            .disabled(claudeKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }

    // MARK: - Antigravity Section (Local + Cloud Mode)

    @ViewBuilder
    private func antigravitySection(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("ANTIGRAVITY").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                if let mode = agyService.connectionMode, !mode.isEmpty {
                    TagBadge(text: mode, tint: .green)
                }
                if let plan = agyService.plan {
                    if let email = plan.email, !email.isEmpty {
                        TagBadge(text: email, tint: .teal)
                    }
                    if let pName = plan.planName, !pName.isEmpty {
                        TagBadge(text: pName, tint: .indigo)
                    }
                }
                Spacer()
                Text(agyService.connected ? "Đang chạy" : "Ngoại tuyến")
                    .font(.caption2)
                    .foregroundStyle(agyService.connected ? .green : .secondary)
            }

            HStack(spacing: 6) {
                TagBadge(text: "5h: \(agyService.turnCount5h) lượt", tint: .blue)
                TagBadge(text: "7 ngày: \(agyService.turnCount7d) lượt", tint: .purple)
                Spacer()
                if !compact {
                    Button(agyService.hookInstalled ? "Cập nhật Hook 2.0" : "Cài Hook Antigravity 2.0") {
                        agyService.installAntigravityHook()
                    }
                    .font(.caption2)
                    .nativeGlassButton(prominent: !agyService.hookInstalled)
                    .controlSize(.mini)
                }
            }

            if let hookNote = agyService.hookNotice, !hookNote.isEmpty, !compact {
                Text(hookNote)
                    .font(.caption2)
                    .foregroundStyle(.green)
            }

            if let plan = agyService.plan,
               let avail = plan.availableCredits,
               let monthly = plan.monthlyCredits,
               monthly > 0 {
                let pct = Double(max(0, monthly - avail)) / Double(monthly) * 100.0
                MetricBarRow(title: "Prompt Credits (\(avail)/\(monthly))", percent: pct, resetLabel: plan.planName ?? "Chu kỳ tháng")
            }

            if !agyService.quotaGroups.isEmpty {
                ForEach(agyService.quotaGroups) { grp in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(grp.name)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                        ForEach(grp.windows) { w in
                            MetricBarRow(
                                title: w.label,
                                percent: w.usedPercent,
                                resetLabel: resetText(w.resetDate)
                            )
                        }
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            let list = compact ? Array(agyService.models.prefix(3)) : agyService.models
            if !list.isEmpty {
                if !agyService.quotaGroups.isEmpty && !compact {
                    DisclosureGroup("Chi tiết theo model (\(agyService.models.count))", isExpanded: $showAgyModelDetails) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(agyService.models) { m in
                                MetricBarRow(
                                    title: m.label,
                                    percent: m.usedPercent,
                                    resetLabel: resetText(m.resetDate),
                                    badge: m.effort
                                )
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption.weight(.semibold))
                } else {
                    ForEach(list) { m in
                        MetricBarRow(
                            title: m.label,
                            percent: m.usedPercent,
                            resetLabel: resetText(m.resetDate),
                            badge: compact ? nil : m.effort
                        )
                    }
                }
            }

            if agyService.quotaGroups.isEmpty,
               let note = agyService.quotaNote, !note.isEmpty {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }

            if let e = agyService.error {
                Text(e)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            }

            if !compact {
                if !agyService.recentConversations.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Hội thoại gần đây (Antigravity)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(agyService.recentConversations.prefix(5)) { conv in
                            HStack(spacing: 6) {
                                Text(conv.title)
                                    .font(.caption2)
                                    .lineLimit(1)
                                Spacer()
                                if let m = conv.model, !m.isEmpty {
                                    TagBadge(text: m, tint: .secondary)
                                }
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 6)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }

                if !agyService.savedAccounts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tài khoản Antigravity đã lưu")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(agyService.savedAccounts) { acct in
                            HStack(spacing: 6) {
                                Text(acct.label).font(.caption2).lineLimit(1)
                                if acct.id.hasPrefix("agy_cloud:") {
                                    TagBadge(text: "Cloud", tint: .blue)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { acct.enabled },
                                    set: { agyService.toggleAccount(id: acct.id, enabled: $0) }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .labelsHidden()

                                Button {
                                    agyService.removeAccount(id: acct.id)
                                } label: {
                                    Image(systemName: "trash").font(.caption2).foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 6)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }

                Button {
                    agyService.loginWithGoogle(label: agyCloudLabelInput)
                    agyCloudLabelInput = ""
                } label: {
                    HStack {
                        Image(systemName: "person.badge.key.fill")
                        Text(agyService.loggingInGoogle ? "Đang chờ đăng nhập Google trên trình duyệt..." : "Đăng nhập Google (OAuth)")
                    }
                    .frame(maxWidth: .infinity)
                }
                .nativeGlassButton(prominent: true)
                .controlSize(.small)
                .disabled(agyService.loggingInGoogle)

                DisclosureGroup("Kết nối Antigravity Cloud Mode (OAuth)", isExpanded: $showCloudAgy) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Truy vấn trực tiếp cloudcode-pa.googleapis.com bằng Google OAuth (không cần mở IDE).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        TextField("Nhãn tài khoản Cloud (vd: Công việc)", text: $agyCloudLabelInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                        HStack(spacing: 6) {
                            Button(agyService.loggingInGoogle ? "Đang chờ Google..." : "Đăng nhập Google (OAuth)") {
                                agyService.loginWithGoogle(label: agyCloudLabelInput)
                                agyCloudLabelInput = ""
                            }
                            .nativeGlassButton(prominent: true)
                            .controlSize(.small)
                            .disabled(agyService.loggingInGoogle)

                            Button("Import gcloud CLI") {
                                agyService.importGcloudToken(label: agyCloudLabelInput)
                                agyCloudLabelInput = ""
                            }
                            .nativeGlassButton()
                            .controlSize(.small)
                        }

                        HStack(spacing: 6) {
                            SecureField("Google OAuth Access Token (ya29....)", text: $agyCloudTokenInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            Button("Lưu Cloud Token") {
                                agyService.addCloudAccountToken(label: agyCloudLabelInput, accessToken: agyCloudTokenInput)
                                agyCloudLabelInput = ""
                                agyCloudTokenInput = ""
                            }
                            .nativeGlassButton()
                            .controlSize(.small)
                            .disabled(agyCloudTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption.weight(.semibold))

                DisclosureGroup("Cấu hình thủ công (Port / CSRF Token)", isExpanded: $showManualAgy) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("Port (vd: 42100)", text: $agyPortInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .frame(width: 110)
                            SecureField("CSRF Token", text: $agyTokenInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }
                        HStack {
                            Button("Lưu Port/Token") {
                                agyService.saveManualConfig(port: agyPortInput, token: agyTokenInput)
                            }
                            .nativeGlassButton(prominent: true)
                            .controlSize(.small)
                            .disabled(agyPortInput.isEmpty || agyTokenInput.isEmpty)

                            if agyService.manualConfigured {
                                Button("Xoá cấu hình") {
                                    agyService.clearManualConfig()
                                    agyPortInput = ""
                                    agyTokenInput = ""
                                }
                                .nativeGlassButton()
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }

    // MARK: - Gemini Section (Separate Pool + 5h/7d Windows)

    private var geminiSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("GEMINI").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                TagBadge(text: "Pool độc lập với Antigravity", tint: .orange)
                Spacer()
                Button("Mở thư mục Extension") {
                    updaterService.openExtensionFolder()
                }
                .font(.caption2)
                .nativeGlassButton()
                .controlSize(.mini)
            }

            Text("Quota Gemini Web / Gemini API sử dụng hạn mức riêng biệt, không dùng chung pool với Antigravity IDE.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

            if geminiService.accounts.isEmpty {
                Text("Chưa có tài khoản Gemini nào.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(geminiService.accounts) { acct in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(acct.label).font(.caption.weight(.semibold)).lineLimit(1)
                            if let email = acct.email, !email.isEmpty {
                                Text(email).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if acct.verified {
                                TagBadge(text: "API OK", tint: .green)
                            } else if acct.hasApiKey {
                                TagBadge(text: "Có API Key", tint: .blue)
                            } else {
                                TagBadge(text: "Web/App", tint: .secondary)
                            }
                            Spacer()
                            if acct.loading { ProgressView().controlSize(.mini) }
                            Button {
                                geminiService.removeAccount(id: acct.id)
                            } label: {
                                Image(systemName: "trash").font(.caption2).foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        }

                        if let fh = acct.fiveHourPercent {
                            MetricBarRow(
                                title: "Phiên 5 giờ (\(acct.promptCount5h) lượt)",
                                percent: fh,
                                resetLabel: acct.fiveHourResetText
                            )
                        }
                        if let sd = acct.sevenDayPercent {
                            MetricBarRow(
                                title: "Hàng tuần 7 ngày (\(acct.promptCount7d) lượt)",
                                percent: sd,
                                resetLabel: acct.sevenDayResetText
                            )
                        }
                        if acct.fiveHourPercent == nil && acct.sevenDayPercent == nil {
                            HStack(spacing: 6) {
                                TagBadge(text: "5h: \(acct.promptCount5h) lượt", tint: .blue)
                                TagBadge(text: "24h: \(acct.promptCount24h) lượt", tint: .teal)
                                TagBadge(text: "7d: \(acct.promptCount7d) lượt", tint: .purple)
                            }
                        }

                        if let lm = acct.lastModel {
                            HStack(spacing: 6) {
                                Text("Gần nhất: \(lm)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if let le = acct.lastEffort {
                                    TagBadge(text: le, tint: .purple)
                                }
                            }
                        }

                        if let warn = acct.limitWarning, !warn.isEmpty {
                            Text("⚠ \(warn)")
                                .font(.caption2)
                                .foregroundColor(.orange)
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                        }

                        if !acct.models.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(acct.models.prefix(5)) { model in
                                    HStack {
                                        Text(model.displayName).font(.caption2.weight(.medium)).lineLimit(1)
                                        Spacer()
                                        Text(model.id).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        if let err = acct.error {
                            Text(err).font(.caption2).foregroundStyle(.red)
                        }
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            DisclosureGroup("Thêm tài khoản Gemini (API Key)", isExpanded: $showAddGemini) {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Nhãn (vd: Gemini Pro Cá nhân)", text: $geminiLabelInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    TextField("Email (tuỳ chọn)", text: $geminiEmailInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    SecureField("Gemini API Key (AIza... - tuỳ chọn)", text: $geminiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Button("Lưu tài khoản Gemini") {
                        geminiService.addAccount(
                            label: geminiLabelInput,
                            email: geminiEmailInput.isEmpty ? nil : geminiEmailInput,
                            apiKey: geminiKeyInput.isEmpty ? nil : geminiKeyInput
                        )
                        geminiLabelInput = ""
                        geminiEmailInput = ""
                        geminiKeyInput = ""
                    }
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .font(.caption.weight(.semibold))

            DisclosureGroup("Ghi phiên Gemini thủ công (Web/App)", isExpanded: $showManualGeminiLog) {
                VStack(alignment: .leading, spacing: 6) {
                    if !geminiService.accounts.isEmpty {
                        Picker("Tài khoản", selection: $manualGeminiAccountId) {
                            ForEach(geminiService.accounts) { a in
                                Text(a.label).tag(a.id)
                            }
                        }
                        .font(.caption)
                    }
                    HStack(spacing: 6) {
                        TextField("Model (vd: Gemini 2.5 Pro)", text: $manualGeminiModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        Picker("Effort", selection: $manualGeminiEffort) {
                            Text("Standard").tag("Standard")
                            Text("Deep Think").tag("Deep Think")
                            Text("High").tag("High")
                            Text("Medium").tag("Medium")
                            Text("Low").tag("Low")
                        }
                        .frame(width: 120)
                        .font(.caption)
                    }
                    TextField("Bề mặt (để trống = tự nhận diện)", text: $manualGeminiSurface)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    TextField("Tiêu đề hội thoại (tuỳ chọn)", text: $manualGeminiTitle)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    TextField("Nội dung prompt (tuỳ chọn)", text: $manualGeminiPrompt)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Button("Ghi vào lịch sử DB") {
                        let chosenId = manualGeminiAccountId.isEmpty ? geminiService.accounts.first?.id : manualGeminiAccountId
                        geminiService.logManualSession(
                            accountId: chosenId,
                            model: manualGeminiModel,
                            effort: manualGeminiEffort,
                            title: manualGeminiTitle.isEmpty ? nil : manualGeminiTitle,
                            prompt: manualGeminiPrompt.isEmpty ? nil : manualGeminiPrompt,
                            surface: manualGeminiSurface.isEmpty ? nil : manualGeminiSurface
                        )
                        manualGeminiTitle = ""
                        manualGeminiPrompt = ""
                    }
                    .nativeGlassButton()
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .font(.caption.weight(.semibold))
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }

    // MARK: - Google AI Studio Section (Web Extension + Cloud Monitoring OAuth)

    private var aiStudioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("GOOGLE AI STUDIO").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                TagBadge(text: "Web & API Key", tint: .blue)
                Spacer()
                if aiStudioService.loading || aiStudioService.loggingIn {
                    ProgressView().scaleEffect(0.6)
                }
                if aiStudioService.signedIn {
                    Button("Làm mới") { aiStudioService.refresh() }
                        .nativeGlassButton()
                        .controlSize(.mini)
                    Button("Đăng xuất") { aiStudioService.logoutGoogleCloud() }
                        .nativeGlassButton()
                        .controlSize(.mini)
                }
            }

            Text("Theo dõi độc lập với Antigravity: tự bắt prompt & Rate Limits trên aistudio.google.com (Extension) và đếm RPD/RPM/429 cho API Key qua Google Cloud Monitoring.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let err = aiStudioService.error, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            if !aiStudioService.signedIn {
                Button {
                    aiStudioService.loginGoogleCloud()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "key.icloud.fill")
                        Text(aiStudioService.loggingIn ? "Đang chờ đăng nhập Google..." : "Kết nối Google Cloud (OAuth cho API Key)")
                    }
                    .frame(maxWidth: .infinity)
                }
                .nativeGlassButton(prominent: true)
                .controlSize(.small)
                .disabled(aiStudioService.loggingIn)
            } else {
                if let em = aiStudioService.email, !em.isEmpty {
                    Text("Tài khoản: \(em)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if !aiStudioService.projects.isEmpty {
                    Picker("GCP Project", selection: Binding(
                        get: { aiStudioService.projectId },
                        set: { aiStudioService.setProjectId($0) }
                    )) {
                        ForEach(aiStudioService.projects) { p in
                            Text("\(p.name) (\(p.id))").tag(p.id)
                        }
                    }
                    .font(.caption)
                }

                HStack(spacing: 6) {
                    TextField("Project ID (vd: gen-lang-client-...)", text: $aiStudioProjectInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onAppear {
                            if aiStudioProjectInput.isEmpty { aiStudioProjectInput = aiStudioService.projectId }
                            if aiStudioLimitInput.isEmpty { aiStudioLimitInput = String(aiStudioService.dailyLimit) }
                        }
                    Button("Áp dụng") {
                        aiStudioService.setProjectId(aiStudioProjectInput)
                    }
                    .nativeGlassButton()
                    .controlSize(.small)
                }

                HStack(spacing: 6) {
                    Text("Giới hạn RPD:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("1500", text: $aiStudioLimitInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(width: 80)
                    Button("Lưu RPD") {
                        if let lim = Int(aiStudioLimitInput.trimmingCharacters(in: .whitespacesAndNewlines)), lim > 0 {
                            aiStudioService.setDailyLimit(lim)
                        }
                    }
                    .nativeGlassButton()
                    .controlSize(.small)
                    Spacer()
                }

                MetricBarRow(
                    title: "API hôm nay (\(aiStudioService.requestsToday)/\(aiStudioService.dailyLimit) RPD)",
                    percent: aiStudioService.effectiveUsedPercent,
                    resetLabel: "RPM: \(aiStudioService.requestsLastMinute) · Lỗi 429: \(aiStudioService.rateLimitErrorsToday) · Reset 00:00 PT",
                    badge: aiStudioService.projectId.isEmpty ? nil : aiStudioService.projectId
                )
            }

            HStack(spacing: 8) {
                Text("Web AI Studio (24h): \(aiStudioService.webPrompts24h) lượt")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let rpdU = aiStudioService.webRpdUsed, let rpdL = aiStudioService.webRpdLimit {
                    Text("· Rate Limit Web: \(rpdU)/\(rpdL)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }

    // MARK: - ChatGPT Section (OpenAI Codex OAuth)

    private var chatgptSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ChatGPT / Codex").font(.subheadline.weight(.semibold))
                if let plan = chatgptService.plan, !plan.isEmpty {
                    TagBadge(text: plan.uppercased(), tint: .green)
                }
                Spacer()
                if chatgptService.loading || chatgptService.loggingIn {
                    ProgressView().controlSize(.small)
                }
                if chatgptService.signedIn {
                    Button("Làm mới") { chatgptService.refresh() }
                        .font(.caption2)
                        .nativeGlassButton()
                        .controlSize(.mini)
                    Button("Đăng xuất") { chatgptService.logout() }
                        .font(.caption2)
                        .nativeGlassButton()
                        .controlSize(.mini)
                }
            }

            if let email = chatgptService.email, !email.isEmpty {
                Text(email)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = chatgptService.error, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            if !chatgptService.signedIn {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Đăng nhập bằng tài khoản ChatGPT (OAuth PKCE qua trình duyệt) để theo dõi hạn mức 5 giờ và hằng tuần giống bản Windows.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        chatgptService.login()
                    } label: {
                        HStack {
                            Image(systemName: "person.badge.key.fill")
                            Text(chatgptService.loggingIn ? "Đang chờ đăng nhập trên trình duyệt..." : "Đăng nhập ChatGPT (OAuth)")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .nativeGlassButton(prominent: true)
                    .disabled(chatgptService.loggingIn)
                }
            } else if chatgptService.windows.isEmpty {
                Text("Đang lấy dữ liệu hạn mức từ ChatGPT...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(chatgptService.windows) { w in
                    MetricBarRow(
                        title: w.label,
                        percent: w.usedPercent,
                        resetLabel: w.resetText
                    )
                }
            }
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }

    // MARK: - History Section (SQLite)

    private var recentHistorySnippet: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("HOẠT ĐỘNG GẦN ĐÂY").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Button("Xem tất cả lịch sử →") {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        selectedTab = .history
                    }
                }
                .font(.caption2)
                .buttonStyle(.borderless)
            }

            if db.events.isEmpty {
                Text("Chưa có biến động >= 0.05% (tự kiểm tra mỗi 60s)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(db.events.prefix(5)) { ev in
                    UsageEventCard(event: ev, localDeviceId: db.localDeviceId)
                }
            }
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LỊCH SỬ TIÊU THỤ (SQLite)").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Button("Xuất CSV") {
                    if let url = db.exportCSV() {
                        exportNotice = "Đã xuất \(url.lastPathComponent)"
                    }
                }
                .font(.caption2)
                .nativeGlassButton()
                .controlSize(.mini)

                Button("Mở DB") {
                    db.openDBFolder()
                }
                .font(.caption2)
                .nativeGlassButton()
                .controlSize(.mini)

                Button("Xoá") {
                    db.clearEvents()
                    exportNotice = nil
                }
                .font(.caption2)
                .nativeGlassButton()
                .controlSize(.mini)
            }

            HStack(spacing: 4) {
                ForEach(HistoryFilter.allCases, id: \.self) { f in
                    let active = historyFilter == f
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            historyFilter = f
                        }
                    } label: {
                        Text(f.rawValue)
                            .font(.caption2.weight(active ? .semibold : .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .modifier(TabGlassSelectionModifier(active: active, id: "historyFilter", namespace: historyFilterNS))
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            HStack(spacing: 4) {
                ForEach(HistoryDeviceFilter.allCases, id: \.self) { df in
                    let active = historyDeviceFilter == df
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            historyDeviceFilter = df
                        }
                    } label: {
                        Text(df.rawValue)
                            .font(.caption2.weight(active ? .semibold : .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .background(active ? Color.accentColor.opacity(0.20) : Color.clear, in: Capsule())
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.05), in: Capsule())

            if let exportNotice {
                Text(exportNotice)
                    .font(.caption2)
                    .foregroundStyle(.green)
            }

            let filtered = db.events.filter { ev in
                if let prov = historyFilter.providerQuery, ev.provider != prov {
                    return false
                }
                if historyDeviceFilter == .thisDevice && ev.deviceId != db.localDeviceId {
                    return false
                }
                return true
            }

            if filtered.isEmpty {
                Text("Chưa có bản ghi phù hợp.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(filtered.prefix(60)) { ev in
                        UsageEventCard(event: ev, localDeviceId: db.localDeviceId)
                    }
                }
            }
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
    }
}
