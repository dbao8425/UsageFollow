import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Borderless Transparent NSPanel (macOS 26 Control Center Style)

final class FloatingControlCenterPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class ControlCenterPanelController: NSObject {
    private var panel: FloatingControlCenterPanel?
    private var hostingController: NSHostingController<AnyView>?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    var onVisibilityChanged: ((Bool) -> Void)?

    static let panelWidth: CGFloat = 404
    static let panelHeight: CGFloat = 680

    var isShown: Bool {
        panel?.isVisible ?? false
    }

    func setRootView<V: View>(_ rootView: V) {
        let wrapped = AnyView(rootView)
        if let hc = hostingController {
            hc.rootView = wrapped
        } else {
            let hc = NSHostingController(rootView: wrapped)
            hc.view.wantsLayer = true
            hc.view.layer?.backgroundColor = NSColor.clear.cgColor
            self.hostingController = hc

            let p = FloatingControlCenterPanel(
                contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.isMovableByWindowBackground = false
            p.hidesOnDeactivate = false
            p.contentViewController = hc
            self.panel = p
        }
    }

    func toggle(relativeTo button: NSStatusBarButton) {
        if isShown {
            close()
        } else {
            show(relativeTo: button)
        }
    }

    func show(relativeTo button: NSStatusBarButton) {
        guard let panel else { return }
        if let btnWin = button.window {
            let btnRectInWin = button.convert(button.bounds, to: nil)
            let btnRectOnScreen = btnWin.convertToScreen(btnRectInWin)
            let screen = btnWin.screen ?? NSScreen.main ?? NSScreen.screens.first
            let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            let panelW = Self.panelWidth
            let panelH = Self.panelHeight
            var x = btnRectOnScreen.midX - panelW / 2
            x = max(vis.minX - 24, min(x, vis.maxX - panelW + 24))
            let y = max(vis.minY + 4, btnRectOnScreen.minY - panelH + 20)
            panel.setFrame(NSRect(x: x, y: y, width: panelW, height: panelH), display: true)
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        installMonitors()
        onVisibilityChanged?(true)
    }

    func close() {
        removeMonitors()
        panel?.orderOut(nil)
        onVisibilityChanged?(false)
    }

    private func installMonitors() {
        removeMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if !panel.frame.contains(loc) {
                    self.close()
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                Task { @MainActor [weak self] in
                    self?.close()
                }
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}

// MARK: - Customizable Control Center Tile Config

enum ControlCenterTileId: String, Codable, CaseIterable, Identifiable {
    case claude
    case antigravity
    case gemini
    case aiStudio
    case chatgpt
    case perplexity
    case grok
    case poe
    case deepseek
    case qwen
    case activity7d
    case quickActions

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini"
        case .aiStudio: return "AI Studio"
        case .chatgpt: return "ChatGPT"
        case .perplexity: return "Perplexity"
        case .grok: return "Grok"
        case .poe: return "Poe"
        case .deepseek: return "DeepSeek"
        case .qwen: return "Qwen"
        case .activity7d: return "Hoạt động"
        case .quickActions: return "Nút nhanh"
        }
    }

    var providerName: String? {
        switch self {
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini"
        case .aiStudio: return "AI Studio"
        case .chatgpt: return "ChatGPT"
        case .perplexity: return "Perplexity"
        case .grok: return "Grok"
        case .poe: return "Poe"
        case .deepseek: return "DeepSeek"
        case .qwen: return "Qwen"
        default: return nil
        }
    }

    var providerKind: ProviderKind? {
        switch self {
        case .claude: return .claude
        case .antigravity: return .antigravity
        case .gemini: return .gemini
        case .aiStudio: return .aiStudio
        case .chatgpt: return .chatgpt
        case .perplexity: return .perplexity
        case .grok: return .grok
        case .poe: return .poe
        case .deepseek: return .deepseek
        case .qwen: return .qwen
        default: return nil
        }
    }

    var webURL: URL? {
        switch self {
        case .perplexity: return URL(string: "https://www.perplexity.ai")
        case .grok: return URL(string: "https://grok.com")
        case .poe: return URL(string: "https://poe.com")
        case .deepseek: return URL(string: "https://chat.deepseek.com")
        case .qwen: return URL(string: "https://chat.qwen.ai")
        default: return nil
        }
    }

    var supportsResize: Bool {
        providerKind != nil
    }
}

enum ControlCenterTileStyle: String, Codable {
    case circle // 1x1 circle
    case pill   // 2x1 capsule
    case square // 2x2 rounded square
}

struct ControlCenterTileItem: Codable, Identifiable, Equatable {
    let id: ControlCenterTileId
    var visible: Bool
    var style: ControlCenterTileStyle
}

@MainActor
final class ControlCenterStore: ObservableObject {
    private static let storageKey = "uf_control_center_tiles_v2"

    @Published var items: [ControlCenterTileItem] = ControlCenterStore.defaultItems {
        didSet { save() }
    }

    static let defaultItems: [ControlCenterTileItem] = [
        ControlCenterTileItem(id: .claude, visible: true, style: .pill),
        ControlCenterTileItem(id: .antigravity, visible: true, style: .pill),
        ControlCenterTileItem(id: .gemini, visible: true, style: .circle),
        ControlCenterTileItem(id: .aiStudio, visible: true, style: .circle),
        ControlCenterTileItem(id: .chatgpt, visible: true, style: .pill),
        ControlCenterTileItem(id: .perplexity, visible: false, style: .circle),
        ControlCenterTileItem(id: .grok, visible: false, style: .circle),
        ControlCenterTileItem(id: .poe, visible: false, style: .circle),
        ControlCenterTileItem(id: .deepseek, visible: false, style: .circle),
        ControlCenterTileItem(id: .qwen, visible: false, style: .circle),
        ControlCenterTileItem(id: .activity7d, visible: true, style: .square),
        ControlCenterTileItem(id: .quickActions, visible: true, style: .pill),
    ]

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([ControlCenterTileItem].self, from: data),
           !decoded.isEmpty {
            var merged = decoded
            for def in Self.defaultItems where !merged.contains(where: { $0.id == def.id }) {
                merged.append(def)
            }
            self.items = merged
        }
    }

    func item(for id: ControlCenterTileId) -> ControlCenterTileItem {
        items.first(where: { $0.id == id }) ?? ControlCenterTileItem(id: id, visible: true, style: .pill)
    }

    func setVisible(_ id: ControlCenterTileId, _ visible: Bool) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].visible = visible
    }

    func setStyle(_ id: ControlCenterTileId, _ style: ControlCenterTileStyle) {
        guard let idx = items.firstIndex(where: { $0.id == id }), id.supportsResize else { return }
        items[idx].style = style
    }

    func cycleStyle(_ id: ControlCenterTileId) {
        guard let idx = items.firstIndex(where: { $0.id == id }), id.supportsResize else { return }
        switch items[idx].style {
        case .circle: items[idx].style = .pill
        case .pill: items[idx].style = .square
        case .square: items[idx].style = .circle
        }
    }

    func moveItem(from sourceId: ControlCenterTileId, to targetId: ControlCenterTileId) {
        guard sourceId != targetId,
              let fromIdx = items.firstIndex(where: { $0.id == sourceId }),
              let toIdx = items.firstIndex(where: { $0.id == targetId }) else { return }
        let moved = items.remove(at: fromIdx)
        items.insert(moved, at: toIdx)
    }

    func resetDefaults() {
        items = Self.defaultItems
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - Concentric Dual Quota Ring (Inner 5h = Lighter Tone, Outer 1w = Deeper Tone)

struct DualQuotaRing: View {
    let kind: ProviderKind
    let innerPercent: Double? // 5h session or RPD (lighter tone)
    let outerPercent: Double? // 1w weekly limit (deeper tone)
    var size: CGFloat = 46

    /// Returns distinct (innerLight, outerDeep) tones in the same palette for each provider.
    private func paletteColors() -> (inner: Color, outer: Color) {
        switch kind {
        case .claude:
            return (Color(red: 1.00, green: 0.68, blue: 0.45), Color(red: 0.85, green: 0.32, blue: 0.14))
        case .antigravity:
            return (Color(red: 0.60, green: 0.72, blue: 1.00), Color(red: 0.38, green: 0.34, blue: 0.86))
        case .gemini:
            return (Color(red: 0.50, green: 0.82, blue: 1.00), Color(red: 0.14, green: 0.44, blue: 0.88))
        case .aiStudio:
            return (Color(red: 0.44, green: 0.90, blue: 0.70), Color(red: 0.08, green: 0.54, blue: 0.78))
        case .chatgpt:
            return (Color(red: 0.48, green: 0.90, blue: 0.76), Color(red: 0.06, green: 0.56, blue: 0.42))
        case .perplexity:
            return (Color(red: 0.46, green: 0.88, blue: 0.90), Color(red: 0.08, green: 0.54, blue: 0.58))
        case .grok:
            return (Color(red: 0.78, green: 0.80, blue: 0.86), Color(red: 0.42, green: 0.45, blue: 0.54))
        case .poe:
            return (Color(red: 0.68, green: 0.62, blue: 1.00), Color(red: 0.36, green: 0.28, blue: 0.84))
        case .deepseek:
            return (Color(red: 0.52, green: 0.70, blue: 1.00), Color(red: 0.18, green: 0.38, blue: 0.90))
        case .qwen:
            return (Color(red: 0.66, green: 0.58, blue: 1.00), Color(red: 0.36, green: 0.26, blue: 0.86))
        }
    }

    private func colorForInner(_ pct: Double?) -> Color {
        guard let p = pct else { return Color.primary.opacity(0.14) }
        if p >= 95 { return Color(red: 1.0, green: 0.45, blue: 0.45) } // lighter red
        if p >= 80 { return Color(red: 1.0, green: 0.74, blue: 0.34) } // lighter amber
        return paletteColors().inner
    }

    private func colorForOuter(_ pct: Double?) -> Color {
        guard let p = pct else { return Color.primary.opacity(0.16) }
        if p >= 95 { return Color(red: 0.86, green: 0.12, blue: 0.16) } // deep red
        if p >= 80 { return Color(red: 0.90, green: 0.42, blue: 0.06) } // deep orange
        return paletteColors().outer
    }

    var body: some View {
        let strokeW = max(2.8, size * 0.074)
        let innerSize = size * 0.71
        let outerProg = min(max((outerPercent ?? 0) / 100.0, 0), 1)
        let innerProg = min(max((innerPercent ?? 0) / 100.0, 0), 1)

        ZStack {
            // Outer ring (1w - deeper tone)
            Circle()
                .stroke(Color.primary.opacity(0.13), lineWidth: strokeW)
                .frame(width: size, height: size)
            if outerPercent != nil {
                Circle()
                    .trim(from: 0, to: max(0.02, outerProg))
                    .stroke(
                        colorForOuter(outerPercent),
                        style: StrokeStyle(lineWidth: strokeW, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: size, height: size)
            }

            // Inner ring (5h / RPD - lighter tone)
            Circle()
                .stroke(Color.primary.opacity(0.09), lineWidth: strokeW)
                .frame(width: innerSize, height: innerSize)
            if innerPercent != nil {
                Circle()
                    .trim(from: 0, to: max(0.02, innerProg))
                    .stroke(
                        colorForInner(innerPercent),
                        style: StrokeStyle(lineWidth: strokeW, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: innerSize, height: innerSize)
            }

            // Center official provider logo
            ProviderLogo(kind: kind, size: size * 0.40)
        }
        .frame(width: size + strokeW, height: size + strokeW)
    }
}

private extension View {
    @ViewBuilder
    func applyIf<Content: View>(_ condition: Bool, transform: (Self) -> Content) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}

// MARK: - Edit Mode Drag & Drop Reorder Delegate

private struct ControlCenterTileDropDelegate: DropDelegate {
    let targetId: ControlCenterTileId
    @Binding var draggingId: ControlCenterTileId?
    let store: ControlCenterStore

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingId, dragged != targetId else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            store.moveItem(from: dragged, to: targetId)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingId = nil
        return true
    }
}

// MARK: - Edit Mode Resize Corner Arc Handle (matches macOS 26 Control Center)

private struct ResizeCornerArc: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addArc(
            center: CGPoint(x: rect.minX, y: rect.minY),
            radius: min(rect.width, rect.height),
            startAngle: .degrees(12),
            endAngle: .degrees(78),
            clockwise: false
        )
        return p
    }
}

// MARK: - Live Behind-Window Translucent Blur (Soft, Non-Opaque macOS Glass)

private struct BehindWindowBlurView: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.material = material
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.blendingMode != .behindWindow { nsView.blendingMode = .behindWindow }
        if nsView.state != .active { nsView.state = .active }
        if nsView.material != material { nsView.material = material }
    }
}

// MARK: - Control Center Glass Surface Modifier (Pure Native macOS 26 Liquid Glass, No Hover)

private struct ControlCenterGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let highlighted: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        highlighted ? Color.orange.opacity(0.68) : Color.clear,
                        lineWidth: highlighted ? 1.2 : 0
                    )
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
        content
            .background(
                BehindWindowBlurView(material: .hudWindow)
                    .clipShape(shape)
            )
            .overlay(
                shape.strokeBorder(
                    highlighted ? Color.orange.opacity(0.68) : Color.white.opacity(0.22),
                    lineWidth: highlighted ? 1.2 : 0.75
                )
            )
            .shadow(color: .black.opacity(0.20), radius: 10, x: 0, y: 5)
    }
}

private struct ScrollClipDisabledModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.scrollClipDisabled(true)
        } else {
            content
        }
    }
}

// MARK: - Control Center Root View

struct ControlCenterRootView: View {
    @ObservedObject var claudeService: UsageService
    @ObservedObject var agyService: AntigravityService
    @ObservedObject var geminiService: GeminiService
    @ObservedObject var aiStudioService: AiStudioService
    @ObservedObject var chatgptService: ChatGptService
    @ObservedObject var webAiService: WebAiService
    @ObservedObject var ingestServer: IngestServer
    @ObservedObject var updaterService: UpdaterService
    @ObservedObject var syncService: SyncService
    @ObservedObject var notificationService: NotificationService
    @ObservedObject var db: UsageDatabase
    var onLogin: () -> Void = {}
    var onClosePanel: () -> Void = {}

    @StateObject private var store = ControlCenterStore()
    @Namespace private var morphNS

    // Strict 4-column Control Center unit grid (100% pixel-aligned)
    private let cell: CGFloat = 68
    private let gap: CGFloat = 10
    private var pillW: CGFloat { cell * 2 + gap } // 146
    private var gridW: CGFloat { cell * 4 + gap * 3 } // 302

    @State private var activeToolDetail: ControlCenterTileId? = nil
    @State private var showFullSheet: FullSheetMode? = nil
    @State private var isEditing = false
    @State private var refreshSpinAngle: Double = 0

    // Real-time mouse drag resize & reorder state
    @State private var resizingId: ControlCenterTileId? = nil
    @State private var resizeDelta: CGSize = .zero
    @State private var draggingId: ControlCenterTileId? = nil

    // Per-tool detail state
    @State private var selectedClaudeAccountId: String = ""
    @State private var selectedGeminiAccountId: String = ""
    @State private var aiStudioProjectInput: String = ""
    @State private var aiStudioLimitInput: String = ""

    // Unified History & Settings state
    @State private var historyFilter: HistoryFilter = .all
    @State private var historyDeviceFilter: HistoryDeviceFilter = .all
    @State private var exportNotice: String? = nil
    @State private var deviceNameInput: String = ""
    @State private var syncClientIdInput: String = ""
    @State private var syncClientSecretInput: String = ""
    @State private var showSyncCreds: Bool = false

    enum FullSheetMode: Equatable {
        case history
        case settings
    }

    private func refreshAll() {
        claudeService.refresh()
        agyService.refresh()
        geminiService.refresh()
        aiStudioService.refresh()
        chatgptService.refresh()
        webAiService.refresh()
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    if activeToolDetail != nil {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            activeToolDetail = nil
                        }
                    } else if showFullSheet != nil {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                            showFullSheet = nil
                        }
                    } else if isEditing {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            isEditing = false
                        }
                    } else {
                        onClosePanel()
                    }
                }

            if let toolId = activeToolDetail {
                toolDetailFloatingPanel(for: toolId)
                    .padding(.horizontal, 38)
                    .padding(.top, 28)
                    .padding(.bottom, 38)
                    .matchedGeometryEffect(id: "cc_tile_\(toolId.rawValue)", in: morphNS)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.86, anchor: .center).combined(with: .opacity),
                        removal: .scale(scale: 0.88, anchor: .center).combined(with: .opacity)
                    ))
            } else if let mode = showFullSheet {
                Group {
                    switch mode {
                    case .history:
                        historyFloatingPanel
                            .matchedGeometryEffect(id: "cc_sheet_history", in: morphNS)
                    case .settings:
                        settingsFloatingPanel
                            .matchedGeometryEffect(id: "cc_sheet_settings", in: morphNS)
                    }
                }
                .padding(.horizontal, 38)
                .padding(.top, 28)
                .padding(.bottom, 38)
                .transition(.asymmetric(
                    insertion: .scale(scale: 0.84, anchor: .center).combined(with: .opacity),
                    removal: .scale(scale: 0.86, anchor: .center).combined(with: .opacity)
                ))
            } else {
                controlCenterGrid
            }
        }
        .frame(width: ControlCenterPanelController.panelWidth, height: ControlCenterPanelController.panelHeight, alignment: .top)
        .background(Color.clear)
    }

    // MARK: - Main Floating Grid (Normal + In-Place Edit Mode)

    private var controlCenterGrid: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                topAppInfoRow
                gridModules

                // Hidden tiles drawer when in Edit Mode (tap + to restore)
                if isEditing {
                    let hidden = store.items.filter { !$0.visible }
                    if !hidden.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Thêm lại thẻ đã ẩn")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(hidden) { item in
                                        Button {
                                            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                                store.setVisible(item.id, true)
                                            }
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: "plus.circle.fill")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(Color.accentColor)
                                                Text(item.id.displayName)
                                                    .font(.caption2.weight(.medium))
                                            }
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 5)
                                        }
                                        .buttonStyle(.plain)
                                        .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: false))
                                    }
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                // Bottom Control Center Footer (like "Edit Controls")
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                            isEditing.toggle()
                        }
                    } label: {
                        Text(isEditing ? "Xong" : "Edit Controls")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: isEditing))

                    if isEditing {
                        Button {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                                store.resetDefaults()
                            }
                        } label: {
                            Text("Đặt lại")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                        .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: false))
                    }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 51)
            .padding(.top, 28)
            .padding(.bottom, 42)
            .frame(maxWidth: .infinity)
        }
        .modifier(ScrollClipDisabledModifier())
    }

    @ViewBuilder
    private var gridModules: some View {
        let visibleAI = store.items.filter { $0.visible && $0.id.providerKind != nil }
        let showActivity = store.item(for: .activity7d).visible
        let showQuick = store.item(for: .quickActions).visible

        let pills = visibleAI.filter { $0.style == .pill }
        let circles = visibleAI.filter { $0.style == .circle }
        let squares = visibleAI.filter { $0.style == .square }

        // Top block: pair first 2 pills on left + Activity 7d square on right (exact 146 + 10 + 146 = 302)
        if showActivity && pills.count >= 2 {
            HStack(alignment: .top, spacing: gap) {
                VStack(spacing: gap) {
                    editableTileWrapper(pills[0]) { aiTile(pills[0]) }
                    editableTileWrapper(pills[1]) { aiTile(pills[1]) }
                }
                .frame(width: pillW)

                editableTileWrapper(store.item(for: .activity7d)) {
                    activitySquareTile
                }
                .frame(width: pillW)
            }
            .frame(width: gridW, alignment: .leading)
            renderRemainingAi(pills: Array(pills.dropFirst(2)), circles: circles, squares: squares)
        } else {
            renderRemainingAi(pills: pills, circles: circles, squares: squares)
            if showActivity {
                editableTileWrapper(store.item(for: .activity7d)) {
                    activityWideTile
                }
            }
        }

        // Quick Actions Row (exact 4 x 68 + 3 x 10 = 302)
        if showQuick {
            editableTileWrapper(store.item(for: .quickActions)) {
                HStack(spacing: gap) {
                    quickCircleButton(icon: "clock.arrow.circlepath", label: "Lịch sử") {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            showFullSheet = .history
                        }
                    }
                    .matchedGeometryEffect(id: "cc_sheet_history", in: morphNS)

                    quickCircleButton(icon: "arrow.clockwise", label: "Làm mới", spinAngle: refreshSpinAngle) {
                        withAnimation(.easeInOut(duration: 0.55)) {
                            refreshSpinAngle += 360
                        }
                        refreshAll()
                    }

                    quickCircleButton(icon: "gearshape", label: "Cài đặt") {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            showFullSheet = .settings
                        }
                    }
                    .matchedGeometryEffect(id: "cc_sheet_settings", in: morphNS)

                    quickCircleButton(icon: "power", label: "Thoát") {
                        NSApp.terminate(nil)
                    }
                }
                .frame(width: gridW)
            }
        }
    }

    @ViewBuilder
    private func renderRemainingAi(
        pills: [ControlCenterTileItem],
        circles: [ControlCenterTileItem],
        squares: [ControlCenterTileItem]
    ) -> some View {
        // Squares (2x2): exact 146x146 each
        let sqPairs = (squares.count + 1) / 2
        ForEach(0..<sqPairs, id: \.self) { r in
            HStack(alignment: .top, spacing: gap) {
                editableTileWrapper(squares[r * 2]) { aiTile(squares[r * 2]) }
                if r * 2 + 1 < squares.count {
                    editableTileWrapper(squares[r * 2 + 1]) { aiTile(squares[r * 2 + 1]) }
                } else {
                    Spacer(minLength: 0)
                }
            }
            .frame(width: gridW, alignment: .leading)
        }

        // Pair 2 circles (68+10+68=146) + 1 pill (146) -> exact 302
        let pairCount = min(circles.count / 2, pills.count)
        ForEach(0..<pairCount, id: \.self) { i in
            HStack(alignment: .top, spacing: gap) {
                editableTileWrapper(circles[i * 2]) { aiTile(circles[i * 2]) }
                editableTileWrapper(circles[i * 2 + 1]) { aiTile(circles[i * 2 + 1]) }
                editableTileWrapper(pills[i]) { aiTile(pills[i]) }
            }
            .frame(width: gridW, alignment: .leading)
        }

        let leftCircles = Array(circles.dropFirst(pairCount * 2))
        let leftPills = Array(pills.dropFirst(pairCount))

        let pillRowCount = (leftPills.count + 1) / 2
        ForEach(0..<pillRowCount, id: \.self) { r in
            HStack(alignment: .top, spacing: gap) {
                editableTileWrapper(leftPills[r * 2]) { aiTile(leftPills[r * 2]) }
                if r * 2 + 1 < leftPills.count {
                    editableTileWrapper(leftPills[r * 2 + 1]) { aiTile(leftPills[r * 2 + 1]) }
                } else {
                    Spacer(minLength: 0)
                }
            }
            .frame(width: gridW, alignment: .leading)
        }

        if !leftCircles.isEmpty {
            let circleRows: [[ControlCenterTileItem]] = stride(from: 0, to: leftCircles.count, by: 4).map { idx in
                Array(leftCircles[idx..<min(idx + 4, leftCircles.count)])
            }
            ForEach(Array(circleRows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: gap) {
                    ForEach(row) { c in
                        editableTileWrapper(c) { aiTile(c) }
                    }
                    if row.count < 4 {
                        Spacer(minLength: 0)
                    }
                }
                .frame(width: gridW, alignment: .leading)
            }
        }
    }

    // MARK: - Top 1x4 Header Bar (No Logo: App Info + Update + Extension)

    private var topAppInfoRow: some View {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8.1"
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text("Usage Follow")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("v\(appVer)")
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Circle()
                        .fill(ingestServer.isListening ? Color.green : Color.orange)
                        .frame(width: 5.5, height: 5.5)
                    Text(updaterService.hasUpdate ? "Có bản cập nhật mới" : (ingestServer.isListening ? "Đang kết nối · 47821" : "Đang khởi động..."))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button {
                if updaterService.hasUpdate {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        showFullSheet = .settings
                    }
                } else {
                    Task { await updaterService.checkForUpdates(silent: false) }
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    HStack(spacing: 4) {
                        Image(systemName: updaterService.checking ? "arrow.triangle.2.circlepath" : "arrow.down.circle")
                            .font(.system(size: 11, weight: .semibold))
                        Text(updaterService.hasUpdate ? "Mới" : "Cập nhật")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(updaterService.hasUpdate ? Color.accentColor : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.08), in: Capsule())

                    if updaterService.hasUpdate {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6, height: 6)
                            .offset(x: 1, y: -1)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(updaterService.hasUpdate ? "Có bản cập nhật mới" : "Kiểm tra cập nhật")

            Button {
                updaterService.openExtensionFolder()
            } label: {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Mở thư mục Browser Extension")
        }
        .padding(.horizontal, 14)
        .frame(width: gridW, height: 48)
        .contentShape(Capsule())
        .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: updaterService.hasUpdate))
    }

    // MARK: - Zero-Shift In-Place Edit Overlay (- Remove Badge + Real-Time Mouse Resize)

    private func baseSize(for style: ControlCenterTileStyle) -> CGSize {
        switch style {
        case .circle: return CGSize(width: cell, height: cell)
        case .pill: return CGSize(width: pillW, height: cell)
        case .square: return CGSize(width: pillW, height: pillW)
        }
    }

    private func liveDimensions(for item: ControlCenterTileItem) -> CGSize {
        let base = baseSize(for: item.style)
        guard resizingId == item.id else { return base }
        let w = min(max(cell, base.width + resizeDelta.width), pillW)
        let h = min(max(cell, base.height + resizeDelta.height), pillW)
        return CGSize(width: w, height: h)
    }

    private func snapStyle(for size: CGSize) -> ControlCenterTileStyle {
        let mid = (cell + pillW) / 2
        if size.height >= mid {
            return .square
        } else if size.width >= mid {
            return .pill
        } else {
            return .circle
        }
    }

    @ViewBuilder
    private func editableTileWrapper<Content: View>(
        _ item: ControlCenterTileItem,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            content()
                .allowsHitTesting(!isEditing)
        }
        .opacity(draggingId == item.id ? 0.55 : 1.0)
        .zIndex(resizingId == item.id ? 20 : 0)
        .contentShape(Rectangle())
        .applyIf(isEditing) { view in
            view
                .onDrag {
                    draggingId = item.id
                    return NSItemProvider(object: item.id.rawValue as NSString)
                }
                .onDrop(
                    of: [UTType.plainText],
                    delegate: ControlCenterTileDropDelegate(
                        targetId: item.id,
                        draggingId: $draggingId,
                        store: store
                    )
                )
        }
        .overlay(alignment: .topLeading) {
                if isEditing {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            store.setVisible(item.id, false)
                        }
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(Color.black.opacity(0.68), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)
                    .offset(x: -5, y: -5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isEditing && item.id.supportsResize {
                    ResizeCornerArc()
                        .stroke(Color.white.opacity(0.95), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .frame(width: 18, height: 18)
                        .padding(3)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                store.cycleStyle(item.id)
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                                .onChanged { val in
                                    resizingId = item.id
                                    resizeDelta = val.translation
                                }
                                .onEnded { val in
                                    let base = baseSize(for: item.style)
                                    let finalSize = CGSize(
                                        width: min(max(cell, base.width + val.translation.width), pillW),
                                        height: min(max(cell, base.height + val.translation.height), pillW)
                                    )
                                    let snapped = snapStyle(for: finalSize)
                                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                        resizingId = nil
                                        resizeDelta = .zero
                                        store.setStyle(item.id, snapped)
                                    }
                                }
                        )
                        .help("Kéo trực tiếp theo chuột hoặc bấm để đổi kích thước")
                }
            }
    }

    // MARK: - Tile Views (No Hover Effects, Matched Geometry Morph)

    private func quotaMetrics(for id: ControlCenterTileId) -> (inner: Double?, outer: Double?, subtitle: String, alert: Bool) {
        switch id {
        case .claude:
            let p5 = claudeService.maxFiveHourPercent
            let p7 = claudeService.accounts.filter(\.enabled).compactMap { $0.usage?.seven_day?.percent }.max()
            let sub: String = {
                if let p5, let p7 { return "5h \(Int(p5.rounded()))% · 1w \(Int(p7.rounded()))%" }
                if let p5 { return "5h \(fmt2(p5))%" }
                return "Chưa đăng nhập"
            }()
            return (p5, p7, sub, (p5 ?? 0) >= 80 || (p7 ?? 0) >= 80)

        case .antigravity:
            let gem = agyService.quotaGroups.first(where: { $0.name.lowercased().contains("gemini") })
            let cla = agyService.quotaGroups.first(where: { $0.name.lowercased().contains("claude") || $0.name.lowercased().contains("gpt") })
            let g5 = gem?.windows.first(where: { $0.label.lowercased().contains("5h") })?.usedPercent
            let c5 = cla?.windows.first(where: { $0.label.lowercased().contains("5h") })?.usedPercent
            let g7 = gem?.windows.first(where: { $0.label.lowercased().contains("week") || $0.label.lowercased().contains("7d") })?.usedPercent
            let c7 = cla?.windows.first(where: { $0.label.lowercased().contains("week") || $0.label.lowercased().contains("7d") })?.usedPercent
            let inner = [g5, c5].compactMap { $0 }.max() ?? agyService.maxUsedPercent
            let outer = [g7, c7].compactMap { $0 }.max()
            let sub: String = {
                if let g5, let c5 { return "Gem \(Int(g5.rounded()))% · Cla \(Int(c5.rounded()))%" }
                if let m = agyService.maxUsedPercent { return "Đã dùng \(fmt2(m))%" }
                return agyService.connected ? "Đang hoạt động" : "Chưa kết nối"
            }()
            return (inner, outer, sub, (inner ?? 0) >= 80 || (outer ?? 0) >= 80)

        case .gemini:
            let p5 = geminiService.accounts.filter(\.enabled).compactMap(\.fiveHourPercent).max()
            let p7 = geminiService.accounts.filter(\.enabled).compactMap(\.sevenDayPercent).max()
            let sub: String = {
                if let p5, let p7 { return "5h \(Int(p5.rounded()))% · 1w \(Int(p7.rounded()))%" }
                if let p5 { return "5h \(fmt2(p5))%" }
                return "Google One"
            }()
            return (p5, p7, sub, (p5 ?? 0) >= 80 || (p7 ?? 0) >= 80)

        case .aiStudio:
            let pct = aiStudioService.signedIn ? aiStudioService.effectiveUsedPercent : aiStudioService.webRateLimitPercent
            let rpmPct: Double? = aiStudioService.signedIn ? min(100, Double(aiStudioService.requestsLastMinute) * 5.0) : nil
            let sub: String = {
                if aiStudioService.signedIn { return "\(aiStudioService.requestsToday)/\(aiStudioService.dailyLimit) RPD" }
                return aiStudioService.webPrompts24h > 0 ? "\(aiStudioService.webPrompts24h) lượt Web" : "Web & API Key"
            }()
            return (pct, rpmPct, sub, (pct ?? 0) >= 80)

        case .chatgpt:
            let p5 = chatgptService.fiveHourWindow?.usedPercent
            let p7 = chatgptService.longWindow?.usedPercent
            let sub: String = {
                if let p5, let p7 { return "5h \(Int(p5.rounded()))% · \(chatgptService.longWindowShortTag) \(Int(p7.rounded()))%" }
                if let p5 { return "5h \(fmt2(p5))%" }
                return chatgptService.signedIn ? "Đang đồng bộ" : "Chưa đăng nhập"
            }()
            return (p5, p7, sub, (p5 ?? 0) >= 80 || (p7 ?? 0) >= 80)

        case .perplexity, .grok, .poe, .deepseek, .qwen:
            let name = id.displayName
            let st = webAiService.status(for: name)
            let p5: Double? = st.lastPercent ?? (st.turns5h > 0 ? min(95, Double(st.turns5h) * 4.0) : nil)
            let p7: Double? = st.turns7d > 0 ? min(100, Double(st.turns7d) * 1.5) : nil
            let sub: String = {
                if let note = st.statusNote, !note.isEmpty { return note }
                if st.turns5h > 0 { return "\(st.turns5h) lượt/5h · \(st.turns7d)/1w" }
                return st.turns7d > 0 ? "\(st.turns7d) lượt/1w" : "Extension Web"
            }()
            return (p5, p7, sub, st.limitHit || (p5 ?? 0) >= 80)

        default:
            return (nil, nil, "", false)
        }
    }

    /// Unified dynamic AI tile that follows real-time drag dimensions smoothly (circle <-> pill <-> square)
    /// and locks to exact unit-grid dimensions (68x68, 146x68, 146x146) when idle.
    private func aiTile(_ item: ControlCenterTileItem) -> some View {
        let id = item.id
        let m = quotaMetrics(for: id)
        let dims = liveDimensions(for: item)
        let isWide = dims.width >= (cell + pillW) * 0.48
        let isTall = dims.height >= (cell + pillW) * 0.48
        let cornerR: CGFloat = isTall ? 26 : (min(dims.width, dims.height) / 2)
        let shape = RoundedRectangle(cornerRadius: cornerR, style: .continuous)

        return Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                activeToolDetail = id
            }
        } label: {
            Group {
                if isTall {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            if let kind = id.providerKind {
                                DualQuotaRing(kind: kind, innerPercent: m.inner, outerPercent: m.outer, size: 50)
                            }
                            Spacer(minLength: 0)
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(id.displayName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(m.subtitle)
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(m.alert ? Color.orange : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(12)
                } else if isWide {
                    HStack(spacing: 8) {
                        if let kind = id.providerKind {
                            DualQuotaRing(kind: kind, innerPercent: m.inner, outerPercent: m.outer, size: 44)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(id.displayName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(m.subtitle)
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(m.alert ? Color.orange : Color.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 9)
                    .padding(.trailing, 10)
                } else {
                    ZStack {
                        if let kind = id.providerKind {
                            DualQuotaRing(kind: kind, innerPercent: m.inner, outerPercent: m.outer, size: 50)
                        }
                    }
                }
            }
            .frame(width: dims.width, height: dims.height)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help("\(id.displayName) · \(m.subtitle)")
        .modifier(ControlCenterGlassModifier(shape: shape, highlighted: m.alert))
        .matchedGeometryEffect(id: "cc_tile_\(id.rawValue)", in: morphNS)
    }

    private struct ActivitySummaryData {
        let latest: UsageEvent?
        let todayCount: Int
        let topProviderLine: String
        let dailyCounts: [(label: String, count: Int)]
    }

    private static let isoFracFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private func parseEventDate(_ isoStr: String) -> Date? {
        Self.isoFracFormatter.date(from: isoStr) ?? Self.isoPlainFormatter.date(from: isoStr)
    }

    private func computeActivitySummary() -> ActivitySummaryData {
        let cal = Calendar.current
        let now = Date()
        let todayStart = cal.startOfDay(for: now)
        let weekdaySymbols = ["CN", "T2", "T3", "T4", "T5", "T6", "T7"]

        var buckets: [(dayStart: Date, label: String, count: Int)] = []
        for offset in (0..<7).reversed() {
            let d = cal.date(byAdding: .day, value: -offset, to: todayStart) ?? todayStart
            let wd = cal.component(.weekday, from: d)
            let lbl = weekdaySymbols[(wd - 1) % 7]
            buckets.append((d, lbl, 0))
        }

        var todayByProvider: [String: Int] = [:]
        var todayTotal = 0
        for ev in db.events {
            guard let evDate = parseEventDate(ev.timestamp) else { continue }
            if evDate >= todayStart {
                todayTotal += 1
                todayByProvider[ev.provider, default: 0] += 1
            }
            let evDay = cal.startOfDay(for: evDate)
            if let idx = buckets.firstIndex(where: { $0.dayStart == evDay }) {
                buckets[idx].count += 1
            }
        }

        let topLine = todayByProvider
            .sorted { $0.value > $1.value }
            .prefix(2)
            .map { "\($0.key) \($0.value)" }
            .joined(separator: " · ")

        return ActivitySummaryData(
            latest: db.events.first,
            todayCount: todayTotal,
            topProviderLine: topLine.isEmpty ? "Chưa có lượt hôm nay" : topLine,
            dailyCounts: buckets.map { ($0.label, $0.count) }
        )
    }

    private func relativeTimeShort(_ isoStr: String) -> String {
        guard let d = parseEventDate(isoStr) else { return "" }
        let diff = max(0, Int(Date().timeIntervalSince(d)))
        if diff < 60 { return "vừa xong" }
        if diff < 3600 { return "\(diff / 60)p" }
        if diff < 86400 { return "\(diff / 3600)g" }
        return "\(diff / 86400)ng"
    }

    private func providerKind(for name: String) -> ProviderKind? {
        switch name.lowercased() {
        case "claude": return .claude
        case "antigravity": return .antigravity
        case "gemini": return .gemini
        case "ai studio": return .aiStudio
        case "chatgpt": return .chatgpt
        case "perplexity": return .perplexity
        case "grok": return .grok
        case "poe": return .poe
        case "deepseek": return .deepseek
        case "qwen": return .qwen
        default: return nil
        }
    }

    private var activitySquareTile: some View {
        let sum = computeActivitySummary()
        let maxCount = max(1, sum.dailyCounts.map(\.count).max() ?? 1)
        return Button {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                showFullSheet = .history
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                // Header: Live dot + Title + Today count pill
                HStack(spacing: 4) {
                    Circle()
                        .fill(ingestServer.isListening ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text("Hoạt động")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    Text("\(sum.todayCount) lượt")
                        .font(.system(size: 9.5, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }

                // Latest prompt card (balanced middle, no empty gap)
                VStack(alignment: .leading, spacing: 3) {
                    if let ev = sum.latest {
                        HStack(spacing: 4) {
                            if let k = providerKind(for: ev.provider) {
                                ProviderLogo(kind: k, size: 12)
                            }
                            Text(ev.provider)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(ev.deltaPercent != 0 ? "\(fmtDelta2(ev.deltaPercent))%" : "\(fmt2(ev.newPercent))%")
                                .font(.system(size: 9.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(ev.deltaPercent > 0 ? Color.orange : Color.secondary)
                            Text("· \(relativeTimeShort(ev.timestamp))")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        Text(ev.conversationTitle?.isEmpty == false ? ev.conversationTitle! : ev.model)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Chưa có hoạt động")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(sum.topProviderLine)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                // Real 7-day sparkline with weekday initials
                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(Array(sum.dailyCounts.enumerated()), id: \.offset) { idx, day in
                        let isToday = (idx == sum.dailyCounts.count - 1)
                        let ratio = CGFloat(day.count) / CGFloat(maxCount)
                        let barH = day.count == 0 ? 3.5 : max(6, ratio * 22)
                        VStack(spacing: 2) {
                            Capsule()
                                .fill(isToday ? Color.accentColor : Color.primary.opacity(day.count > 0 ? 0.30 : 0.12))
                                .frame(maxWidth: .infinity)
                                .frame(height: barH)
                            Text(day.label)
                                .font(.system(size: 7.5, weight: isToday ? .bold : .regular))
                                .foregroundStyle(isToday ? Color.primary : Color.secondary)
                        }
                    }
                }
                .frame(height: 33, alignment: .bottom)
            }
            .padding(11)
            .frame(width: pillW, height: pillW)
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .modifier(ControlCenterGlassModifier(shape: RoundedRectangle(cornerRadius: 26, style: .continuous), highlighted: false))
    }

    private var activityWideTile: some View {
        let sum = computeActivitySummary()
        return Button {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                showFullSheet = .history
            }
        } label: {
            HStack(spacing: 10) {
                if let ev = sum.latest, let k = providerKind(for: ev.provider) {
                    ProviderLogo(kind: k, size: 22)
                } else {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(sum.latest?.conversationTitle ?? "Hoạt động gần nhất")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("\(sum.todayCount) lượt hôm nay · \(sum.topProviderLine)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(width: gridW, height: cell)
        }
        .buttonStyle(.plain)
        .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: false))
    }

    private func quickCircleButton(icon: String, label: String, spinAngle: Double = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .rotationEffect(.degrees(spinAngle))
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: cell, height: cell)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(ControlCenterGlassModifier(shape: Circle(), highlighted: false))
    }

    // MARK: - Dedicated Borderless Tool Detail Floating Panel
    // Contains: Quota 5h/1w bars (+ account droplist if multi-account) -> 5 recent prompts -> Login controls at bottom

    private func toolDetailFloatingPanel(for id: ControlCenterTileId) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        activeToolDetail = nil
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)

                if let kind = id.providerKind {
                    ProviderLogo(kind: kind, size: 18)
                }
                Text(id.displayName)
                    .font(.headline)
                Spacer()

                Button {
                    refreshTool(id)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    // 1. Account Droplist (if multi-account) + Grouped Quota Cards
                    toolQuotaSection(for: id)

                    // 2. Recent 5 distinct prompts for this tool
                    recentFivePromptsSection(for: id)

                    // 3. Login / Account Controls at bottom
                    toolLoginFooter(for: id)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: 540, alignment: .top)
        .modifier(ControlCenterGlassModifier(shape: RoundedRectangle(cornerRadius: 24, style: .continuous), highlighted: false))
    }

    private static func formatResetDate(_ date: Date?) -> String {
        guard let date else { return "Chưa rõ lịch reset" }
        let secs = Int(date.timeIntervalSinceNow)
        if secs <= 0 { return "Sắp làm mới" }
        let d = secs / 86400
        let h = (secs % 86400) / 3600
        let m = (secs % 3600) / 60
        if d > 0 { return "Reset sau \(d) ngày \(h) giờ" }
        if h > 0 { return "Reset sau \(h) giờ \(m) phút" }
        return "Reset sau \(max(1, m)) phút"
    }

    private func refreshTool(_ id: ControlCenterTileId) {
        switch id {
        case .claude: claudeService.refresh()
        case .antigravity: agyService.refresh()
        case .gemini: geminiService.refresh()
        case .aiStudio: aiStudioService.refresh()
        case .chatgpt: chatgptService.refresh()
        default: refreshAll()
        }
    }

    // MARK: - Apple HIG Quota Components (Visual Hierarchy + Gestalt Grouping + Clean Signal)

    private static func localizedWindowLabel(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "5h limit" || lower == "5h" || lower.contains("5-hour") || lower.contains("5 hour") {
            return "Phiên 5 giờ"
        }
        if lower == "weekly limit" || lower == "weekly" || lower == "7d" || lower.contains("7-day") || lower.contains("7 day") {
            return "Hạn mức 1 tuần"
        }
        return raw
    }

    private static func localizedGroupName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "gemini models" { return "Nhóm Gemini" }
        if lower == "claude and gpt models" { return "Nhóm Claude & GPT" }
        return raw
    }

    private static func compactPercentText(_ pct: Double) -> String {
        let clamped = min(max(pct, 0), 100)
        if clamped == 0 { return "0%" }
        if clamped >= 100 { return "100%" }
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), clamped)
    }

    private func quotaGroupCard<Content: View>(
        title: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func cleanQuotaRow(title: String, percent: Double, subtitle: String) -> some View {
        let clamped = min(max(percent, 0), 100)
        let color = usageColor(clamped)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Self.compactPercentText(clamped))
                    .font(.system(size: 12.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(clamped > 0 ? color : .secondary)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    if clamped > 0 {
                        Capsule()
                            .fill(color)
                            .frame(width: max(5, geo.size.width * CGFloat(clamped / 100.0)))
                    }
                }
            }
            .frame(height: 5)

            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func toolQuotaSection(for id: ControlCenterTileId) -> some View {
        switch id {
        case .claude:
            if claudeService.accounts.count > 1 {
                Picker("Tài khoản", selection: $selectedClaudeAccountId) {
                    ForEach(claudeService.accounts) { a in
                        Text(a.label).tag(a.id)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .onAppear {
                    if selectedClaudeAccountId.isEmpty {
                        selectedClaudeAccountId = claudeService.accounts.first?.id ?? ""
                    }
                }
            }
            if let acct = claudeService.accounts.first(where: { $0.id == selectedClaudeAccountId }) ?? claudeService.accounts.first {
                if let u = acct.usage {
                    quotaGroupCard(title: acct.label) {
                        if let fh = u.five_hour {
                            cleanQuotaRow(
                                title: "Phiên 5 giờ",
                                percent: fh.percent,
                                subtitle: Self.formatResetDate(fh.resetDate)
                            )
                        }
                        if let sd = u.seven_day {
                            cleanQuotaRow(
                                title: "Hạn mức 1 tuần",
                                percent: sd.percent,
                                subtitle: Self.formatResetDate(sd.resetDate)
                            )
                        }
                    }
                } else {
                    quotaGroupCard {
                        Text(acct.error ?? "Đang tải hạn mức Claude...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                quotaGroupCard {
                    Text("Chưa kết nối tài khoản Claude.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .antigravity:
            if !agyService.quotaGroups.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(agyService.quotaGroups) { grp in
                        quotaGroupCard(title: Self.localizedGroupName(grp.name)) {
                            ForEach(grp.windows) { w in
                                cleanQuotaRow(
                                    title: Self.localizedWindowLabel(w.label),
                                    percent: w.usedPercent,
                                    subtitle: Self.formatResetDate(w.resetDate)
                                )
                            }
                        }
                    }
                }
            } else if !agyService.models.isEmpty {
                quotaGroupCard(title: "Hạn mức theo Model") {
                    ForEach(agyService.models.prefix(4)) { m in
                        cleanQuotaRow(
                            title: m.label,
                            percent: m.usedPercent,
                            subtitle: Self.formatResetDate(m.resetDate)
                        )
                    }
                }
            } else {
                quotaGroupCard {
                    Text("Chưa có dữ liệu hạn mức Antigravity.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .gemini:
            if geminiService.accounts.count > 1 {
                Picker("Tài khoản", selection: $selectedGeminiAccountId) {
                    ForEach(geminiService.accounts) { a in
                        Text(a.label).tag(a.id)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .onAppear {
                    if selectedGeminiAccountId.isEmpty {
                        selectedGeminiAccountId = geminiService.accounts.first?.id ?? ""
                    }
                }
            }
            if let acct = geminiService.accounts.first(where: { $0.id == selectedGeminiAccountId }) ?? geminiService.accounts.first {
                quotaGroupCard(title: acct.label) {
                    cleanQuotaRow(
                        title: "Phiên 5 giờ",
                        percent: acct.fiveHourPercent ?? 0,
                        subtitle: acct.fiveHourResetText.isEmpty ? "Google One / Web" : acct.fiveHourResetText
                    )
                    cleanQuotaRow(
                        title: "Hạn mức 1 tuần",
                        percent: acct.sevenDayPercent ?? 0,
                        subtitle: acct.sevenDayResetText.isEmpty ? "Google One / Web" : acct.sevenDayResetText
                    )
                }
            } else {
                quotaGroupCard {
                    Text("Chưa có dữ liệu Gemini Web (mở gemini.google.com với Extension).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .aiStudio:
            quotaGroupCard(title: aiStudioService.signedIn && !aiStudioService.billingRequired ? "Google Cloud API" : "AI Studio Web") {
                if aiStudioService.signedIn && !aiStudioService.billingRequired {
                    if aiStudioService.projects.count > 1 {
                        Picker("Project", selection: Binding(
                            get: { aiStudioService.projectId },
                            set: { aiStudioService.setProjectId($0) }
                        )) {
                            ForEach(aiStudioService.projects) { p in
                                Text("\(p.name) (\(p.id))").tag(p.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.caption)
                    }
                    cleanQuotaRow(
                        title: "Hạn mức ngày (\(aiStudioService.requestsToday)/\(aiStudioService.dailyLimit) RPD)",
                        percent: aiStudioService.effectiveUsedPercent,
                        subtitle: "RPM: \(aiStudioService.requestsLastMinute) · Lỗi 429: \(aiStudioService.rateLimitErrorsToday)"
                    )
                } else {
                    let rowTitle: String = {
                        if let u = aiStudioService.webRpdUsed, let l = aiStudioService.webRpdLimit, l > 0 {
                            return "Hạn mức ngày (\(u)/\(l) RPD)"
                        }
                        return "Hoạt động 24 giờ (\(aiStudioService.webPrompts24h) lượt)"
                    }()
                    let subText: String = {
                        if let m = aiStudioService.webLastModel, aiStudioService.webRpdUsed != nil {
                            return "\(m) · \(aiStudioService.webPrompts24h) lượt chat"
                        }
                        return "Tự bắt khi chat trên aistudio.google.com"
                    }()
                    cleanQuotaRow(
                        title: rowTitle,
                        percent: aiStudioService.effectiveUsedPercent,
                        subtitle: subText
                    )
                    HStack(spacing: 8) {
                        Button("Mở AI Studio Usage") {
                            NSWorkspace.shared.open(aiStudioService.usageWebURL)
                        }
                        .nativeGlassButton(prominent: true)
                        .controlSize(.small)
                        Spacer()
                        if aiStudioService.billingRequired {
                            Text("Free Tier")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let err = aiStudioService.error, !err.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if aiStudioService.needsEnableMonitoringAPI, let url = aiStudioService.enableMonitoringURL {
                            Button("Bật Cloud Monitoring API") {
                                NSWorkspace.shared.open(url)
                            }
                            .nativeGlassButton(prominent: true)
                            .controlSize(.small)
                        }
                    }
                }
            }

        case .chatgpt:
            if chatgptService.signedIn && !chatgptService.windows.isEmpty {
                quotaGroupCard(title: chatgptService.email ?? "ChatGPT") {
                    ForEach(chatgptService.windows) { w in
                        cleanQuotaRow(
                            title: Self.localizedWindowLabel(w.label),
                            percent: w.usedPercent,
                            subtitle: w.resetText
                        )
                    }
                }
            } else {
                quotaGroupCard {
                    Text(chatgptService.error ?? "Chưa đăng nhập ChatGPT OAuth.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .perplexity, .grok, .poe, .deepseek, .qwen:
            let st = webAiService.status(for: id.displayName)
            let p5 = st.lastPercent ?? min(95.0, Double(st.turns5h) * 4.0)
            let p7 = min(100.0, Double(st.turns7d) * 1.5)
            quotaGroupCard(title: "\(id.displayName) Web") {
                cleanQuotaRow(
                    title: "Phiên 5 giờ (\(st.turns5h) lượt)",
                    percent: p5,
                    subtitle: st.statusNote ?? "Tự bắt từ Extension trên web"
                )
                cleanQuotaRow(
                    title: "Hạn mức 1 tuần (\(st.turns7d) lượt)",
                    percent: p7,
                    subtitle: st.lastModel.map { "Model gần nhất: \($0)" } ?? "Web (\(id.displayName))"
                )
            }

        default:
            EmptyView()
        }
    }

    private func deduplicatedRecentEvents(for provider: String, limit: Int) -> [UsageEvent] {
        var result: [UsageEvent] = []
        for ev in db.events where ev.provider == provider {
            if let last = result.last {
                let sameTitle = (last.conversationTitle ?? "") == (ev.conversationTitle ?? "")
                let samePrompt = (last.promptContent ?? "") == (ev.promptContent ?? "")
                let d1 = parseEventDate(last.timestamp)?.timeIntervalSince1970 ?? 0
                let d2 = parseEventDate(ev.timestamp)?.timeIntervalSince1970 ?? 0
                if sameTitle && samePrompt && abs(d1 - d2) <= 5.0 {
                    // Collapse paired 5h + 1w records from the same prompt turn
                    continue
                }
            }
            result.append(ev)
            if result.count >= limit { break }
        }
        return result
    }

    private func recentFivePromptsSection(for id: ControlCenterTileId) -> some View {
        let prov = id.providerName ?? ""
        let recent = deduplicatedRecentEvents(for: prov, limit: 5)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("5 prompt gần nhất")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer()
                Button("Xem tất cả") {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        activeToolDetail = nil
                        showFullSheet = .history
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }

            if recent.isEmpty {
                Text("Chưa có lịch sử cho \(id.displayName).")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(recent) { ev in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(ev.conversationTitle?.isEmpty == false ? ev.conversationTitle! : ev.model)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(ev.deltaPercent != 0 ? "\(fmtDelta2(ev.deltaPercent))%" : Self.compactPercentText(ev.newPercent))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(ev.deltaPercent > 0 ? Color.orange : Color.secondary)
                        }
                        if let p = ev.promptContent, !p.isEmpty {
                            Text(p)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text("\(ev.surface) · \(ev.timeDisplay)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    @ViewBuilder
    private func toolLoginFooter(for id: ControlCenterTileId) -> some View {
        switch id {
        case .claude:
            HStack(spacing: 8) {
                Button("Đăng nhập Claude") {
                    onLogin()
                }
                .nativeGlassButton(prominent: true)
                .controlSize(.small)

                Button("Import Desktop") {
                    claudeService.importFromClaudeDesktop()
                }
                .nativeGlassButton()
                .controlSize(.small)
            }

        case .antigravity:
            HStack(spacing: 8) {
                Button("Đăng nhập Google") {
                    agyService.loginWithGoogle()
                }
                .nativeGlassButton(prominent: true)
                .controlSize(.small)
            }

        case .gemini:
            HStack(spacing: 8) {
                Button("Mở thư mục Extension") {
                    updaterService.openExtensionFolder()
                }
                .nativeGlassButton()
                .controlSize(.small)
            }

        case .aiStudio:
            VStack(alignment: .leading, spacing: 8) {
                if !aiStudioService.signedIn {
                    Button(aiStudioService.loggingIn ? "Đang chờ Google..." : "Kết nối Google Cloud") {
                        aiStudioService.loginGoogleCloud()
                    }
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(aiStudioService.loggingIn)
                } else {
                    HStack(spacing: 8) {
                        TextField("Project ID", text: $aiStudioProjectInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .onAppear {
                                if aiStudioProjectInput.isEmpty { aiStudioProjectInput = aiStudioService.projectId }
                                if aiStudioLimitInput.isEmpty { aiStudioLimitInput = String(aiStudioService.dailyLimit) }
                            }
                        TextField("RPD", text: $aiStudioLimitInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .frame(width: 60)
                        Button("Lưu") {
                            aiStudioService.setProjectId(aiStudioProjectInput)
                            if let lim = Int(aiStudioLimitInput), lim > 0 {
                                aiStudioService.setDailyLimit(lim)
                            }
                        }
                        .nativeGlassButton(prominent: true)
                        .controlSize(.small)
                    }
                    HStack {
                        Spacer()
                        Button("Đăng xuất Google Cloud") {
                            aiStudioService.logoutGoogleCloud()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.red.opacity(0.85))
                    }
                }
            }

        case .chatgpt:
            HStack(spacing: 8) {
                if !chatgptService.signedIn {
                    Button(chatgptService.loggingIn ? "Đang chờ..." : "Đăng nhập ChatGPT") {
                        chatgptService.login()
                    }
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(chatgptService.loggingIn)
                } else {
                    Spacer()
                    Button("Đăng xuất ChatGPT") {
                        chatgptService.logout()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.85))
                }
            }

        case .perplexity, .grok, .poe, .deepseek, .qwen:
            HStack(spacing: 8) {
                if let url = id.webURL {
                    Button("Mở \(id.displayName) Web") {
                        NSWorkspace.shared.open(url)
                    }
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                }
                Button("Thư mục Extension") {
                    updaterService.openExtensionFolder()
                }
                .nativeGlassButton()
                .controlSize(.small)
            }

        default:
            EmptyView()
        }
    }

    // MARK: - Unified Control Center History Panel (Same Liquid Glass Style)

    private var historyFloatingPanel: some View {
        let filteredEvents = db.events.filter { ev in
            if let prov = historyFilter.providerQuery, ev.provider != prov {
                return false
            }
            if historyDeviceFilter == .thisDevice, ev.deviceId != db.localDeviceId {
                return false
            }
            return true
        }

        return VStack(alignment: .leading, spacing: 10) {
            // Unified Control Center Header
            HStack(spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                        showFullSheet = nil
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)

                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .semibold))
                Text("Lịch sử")
                    .font(.headline)
                Spacer()

                Button {
                    db.openDBFolder()
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Mở thư mục DB")

                Button {
                    if let url = db.exportCSV() {
                        exportNotice = "Đã xuất \(url.lastPathComponent)"
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Xuất CSV")
            }

            // Compact Filter Capsules
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(HistoryFilter.allCases, id: \.self) { f in
                        let active = historyFilter == f
                        Button {
                            historyFilter = f
                        } label: {
                            Text(f.rawValue)
                                .font(.caption2.weight(active ? .semibold : .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    active ? Color.accentColor.opacity(0.24) : Color.primary.opacity(0.07),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 6) {
                ForEach(HistoryDeviceFilter.allCases, id: \.self) { df in
                    let active = historyDeviceFilter == df
                    Button {
                        historyDeviceFilter = df
                    } label: {
                        Text(df.rawValue)
                            .font(.system(size: 10, weight: active ? .semibold : .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                active ? Color.primary.opacity(0.16) : Color.primary.opacity(0.05),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("\(filteredEvents.count) mục")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let notice = exportNotice {
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(.green)
            }

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if filteredEvents.isEmpty {
                        Text("Chưa có dữ liệu lịch sử phù hợp.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 16)
                    } else {
                        ForEach(filteredEvents.prefix(80)) { ev in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    if let kind = ProviderKind(providerName: ev.provider) {
                                        ProviderLogo(kind: kind, size: 13)
                                    }
                                    Text(ev.conversationTitle?.isEmpty == false ? ev.conversationTitle! : ev.model)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(ev.deltaPercent != 0 ? "\(fmtDelta2(ev.deltaPercent))%" : "\(fmt2(ev.newPercent))%")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(ev.deltaPercent > 0 ? Color.orange : Color.secondary)
                                }
                                if let p = ev.promptContent, !p.isEmpty {
                                    Text(p)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                HStack(spacing: 6) {
                                    Text("\(ev.model) · \(ev.effort)")
                                    Spacer()
                                    Text("\(ev.surface) · \(ev.timeDisplay)")
                                }
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: 540, alignment: .top)
        .modifier(ControlCenterGlassModifier(shape: RoundedRectangle(cornerRadius: 24, style: .continuous), highlighted: false))
    }

    // MARK: - Unified Control Center Settings Panel (Same Liquid Glass Style)

    private var settingsFloatingPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Unified Control Center Header
            HStack(spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                        showFullSheet = nil
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)

                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14, weight: .semibold))
                Text("Cài đặt")
                    .font(.headline)
                Spacer()
                Text("v\(UpdaterService.currentVersion)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    // 1. Notifications
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Thông báo hạn mức (80/90/95/100%)", isOn: Binding(
                            get: { notificationService.enabled },
                            set: { notificationService.setEnabled($0) }
                        ))
                        .font(.caption.weight(.semibold))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    // 2. Updates & Extension
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Cập nhật & Extension")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { updaterService.channel },
                                set: { updaterService.setChannel($0) }
                            )) {
                                Text("Stable").tag(UpdateChannel.stable)
                                Text("Beta").tag(UpdateChannel.beta)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 115)
                        }
                        if let st = updaterService.statusText, !st.isEmpty {
                            Text(st).font(.caption2).foregroundStyle(.secondary)
                        }
                        if let err = updaterService.error, !err.isEmpty {
                            Text(err).font(.caption2).foregroundStyle(.red)
                        }
                        HStack(spacing: 6) {
                            Button(updaterService.checking ? "Đang kiểm tra..." : "Kiểm tra bản mới") {
                                Task { await updaterService.checkForUpdates(silent: false) }
                            }
                            .nativeGlassButton()
                            .controlSize(.small)
                            .disabled(updaterService.checking)

                            if updaterService.availableManifest != nil {
                                Button(updaterService.downloading ? "Đang tải..." : "Cài ngay") {
                                    Task { await updaterService.downloadAndInstall() }
                                }
                                .nativeGlassButton(prominent: true)
                                .controlSize(.small)
                                .disabled(updaterService.downloading)
                            }
                        }
                        Button("Mở thư mục Extension") {
                            updaterService.openExtensionFolder()
                        }
                        .nativeGlassButton()
                        .controlSize(.mini)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    // 3. Google Drive Multi-Device Sync
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Đồng bộ Google Drive")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            if syncService.signedIn {
                                Text(syncService.syncing ? "Đang đồng bộ..." : "Đã kết nối")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }

                        if let em = syncService.email, !em.isEmpty {
                            Text(em).font(.caption2).foregroundStyle(.secondary)
                        }
                        if let st = syncService.statusText, !st.isEmpty {
                            Text(st).font(.caption2).foregroundStyle(.secondary)
                        }
                        if let err = syncService.error, !err.isEmpty {
                            Text(err).font(.caption2).foregroundStyle(.red)
                        }

                        HStack(spacing: 6) {
                            TextField("Tên máy", text: $deviceNameInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption2)
                            Button("Lưu") {
                                let clean = deviceNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !clean.isEmpty { db.updateLocalDeviceName(clean) }
                            }
                            .nativeGlassButton()
                            .controlSize(.small)
                        }

                        if !syncService.signedIn {
                            Button(syncService.signingIn ? "Đang đăng nhập..." : "Đăng nhập Google Drive") {
                                syncService.signIn()
                            }
                            .nativeGlassButton(prominent: true)
                            .controlSize(.small)
                            .disabled(syncService.signingIn)
                        } else {
                            HStack(spacing: 6) {
                                Button("Đồng bộ ngay") {
                                    Task { await syncService.syncNow() }
                                }
                                .nativeGlassButton(prominent: true)
                                .controlSize(.small)
                                .disabled(syncService.syncing)

                                Button("Đăng xuất") {
                                    syncService.signOut()
                                }
                                .nativeGlassButton()
                                .controlSize(.small)
                            }
                        }

                        DisclosureGroup("OAuth Client ID / Secret", isExpanded: $showSyncCreds) {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Client ID", text: $syncClientIdInput)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption2)
                                SecureField("Client Secret", text: $syncClientSecretInput)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption2)
                                Button("Lưu OAuth") {
                                    syncService.saveOAuthCredentials(clientId: syncClientIdInput, clientSecret: syncClientSecretInput)
                                }
                                .nativeGlassButton()
                                .controlSize(.mini)
                            }
                            .padding(.top, 4)
                        }
                        .font(.caption2.weight(.medium))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    // 4. Local DB & Quit
                    HStack(spacing: 8) {
                        Button("Mở thư mục DB") {
                            db.openDBFolder()
                        }
                        .nativeGlassButton()
                        .controlSize(.small)
                        Spacer()
                        Button("Thoát Usage Follow") {
                            NSApp.terminate(nil)
                        }
                        .nativeGlassButton()
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: 540, alignment: .top)
        .modifier(ControlCenterGlassModifier(shape: RoundedRectangle(cornerRadius: 24, style: .continuous), highlighted: false))
        .onAppear {
            deviceNameInput = db.localDeviceName
            syncClientIdInput = syncService.clientId
            syncClientSecretInput = syncService.clientSecret
        }
    }
}
