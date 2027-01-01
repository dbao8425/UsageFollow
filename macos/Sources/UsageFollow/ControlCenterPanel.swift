import AppKit
import SwiftUI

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

    static let contentWidth: CGFloat = 404
    /// Transparent space on each side for the backdrop blur to fade out in.
    static let sideMargin: CGFloat = 64
    static let panelWidth: CGFloat = contentWidth + sideMargin * 2
    static let panelHeight: CGFloat = 820

    var isShown: Bool {
        panel?.isVisible ?? false
    }

    func setRootView<V: View>(_ rootView: V) {
        let wrapped = AnyView(rootView)
        if let hc = hostingController {
            hc.rootView = wrapped
        } else {
            let hc = NSHostingController(rootView: wrapped)
            hc.sizingOptions = [] // the panel sets the size; short screens get a shorter panel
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
            p.appearance = NSAppearance(named: .darkAqua)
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
            let panelH = min(Self.panelHeight, vis.height + 16)
            var x = btnRectOnScreen.midX - panelW / 2
            x = max(vis.minX - 24 - Self.sideMargin, min(x, vis.maxX - panelW + 24 + Self.sideMargin))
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
        providerKind != nil || self == .activity7d
    }
}

enum ControlCenterTileStyle: String, Codable {
    case circle // 1x1 circle
    case pill   // 2x1 capsule
    case square // 2x2 rounded square
    case triple // 3x1 capsule
    case wide   // 4x1 full-row capsule

    /// Number of grid columns the tile occupies.
    var columns: Int {
        switch self {
        case .circle: return 1
        case .pill, .square: return 2
        case .triple: return 3
        case .wide: return 4
        }
    }
}

struct ControlCenterTileItem: Codable, Identifiable, Equatable {
    let id: ControlCenterTileId
    var visible: Bool
    var style: ControlCenterTileStyle
    var pos: GridPos? = nil
}

@MainActor
final class ControlCenterStore: ObservableObject {
    private static let storageKey = "uf_control_center_tiles_v2"

    @Published var items: [ControlCenterTileItem] = TileGrid.seeded(ControlCenterStore.defaultItems) {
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
            if merged.contains(where: { $0.pos != nil }) {
                for idx in merged.indices where merged[idx].visible && merged[idx].pos == nil {
                    merged[idx].pos = Self.freeSpot(for: merged[idx], in: merged)
                }
                self.items = merged
            } else {
                self.items = TileGrid.seeded(merged) // saved before v2.8.2: no positions yet
            }
        }
    }

    func item(for id: ControlCenterTileId) -> ControlCenterTileItem {
        items.first(where: { $0.id == id }) ?? ControlCenterTileItem(id: id, visible: true, style: .pill)
    }

    private static func freeSpot(for item: ControlCenterTileItem, in items: [ControlCenterTileItem]) -> GridPos {
        TileGrid.firstFree(TileGrid.span(item), occupied: TileGrid.occupied(items, TileGrid.layout(of: items)))
    }

    func hide(_ id: ControlCenterTileId) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].visible = false
        items[idx].pos = nil
    }

    func show(_ id: ControlCenterTileId) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[idx]
        item.pos = Self.freeSpot(for: item, in: items)
        item.visible = true
        items[idx] = item
    }

    /// The items as they would be with `id` restyled and/or moved. Nothing is saved.
    func preview(_ id: ControlCenterTileId, style: ControlCenterTileStyle? = nil, at target: GridPos? = nil) -> [ControlCenterTileItem] {
        var draft = items
        guard let idx = draft.firstIndex(where: { $0.id == id }), let current = draft[idx].pos else { return draft }
        if let style { draft[idx].style = style }
        return TileGrid.applying(TileGrid.placing(id, at: target ?? current, items: draft), to: draft)
    }

    func cycleStyle(_ id: ControlCenterTileId) {
        guard id.supportsResize else { return }
        let next: ControlCenterTileStyle
        switch item(for: id).style {
        case .square where id == .activity7d: next = .wide
        case .circle: next = .pill
        case .pill: next = .triple
        case .triple: next = .wide
        case .wide: next = .square
        case .square: next = .circle
        }
        items = preview(id, style: next)
    }

    func finishEditing() {
        items = TileGrid.collapsingEmptyRows(items)
    }

    func resetDefaults() {
        items = TileGrid.seeded(Self.defaultItems)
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

    func colorForInner(_ pct: Double?) -> Color {
        guard let p = pct else { return Color.primary.opacity(0.14) }
        if p >= 95 { return Color(red: 1.0, green: 0.45, blue: 0.45) } // lighter red
        if p >= 80 { return Color(red: 1.0, green: 0.74, blue: 0.34) } // lighter amber
        return paletteColors().inner
    }

    func colorForOuter(_ pct: Double?) -> Color {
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

// MARK: - Long Tile Content (3x1 / 4x1)

struct TileQuota: Equatable {
    let label: String
    let percent: Double
    let isLongWindow: Bool // weekly / monthly: deeper tone, like the outer ring
}

struct TileQuotaGroup: Equatable {
    let title: String
    let shortTitle: String
    let fiveHour: Double?
    let weekly: Double?
}

/// Providers with a single quota group: straight bars.
struct QuotaBarsTileContent: View {
    let kind: ProviderKind
    let name: String
    let quotas: [TileQuota]
    let note: String

    var body: some View {
        HStack(spacing: 12) {
            ProviderLogo(kind: kind, size: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .layoutPriority(1)
                    if !quotas.isEmpty {
                        Spacer(minLength: 0)
                        noteText
                    }
                }
                if quotas.isEmpty { noteText }
                ForEach(quotas, id: \.label) { quotaRow($0) }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 16)
        .padding(.trailing, 20)
    }

    private var noteText: some View {
        Text(note)
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    private func quotaRow(_ quota: TileQuota) -> some View {
        let clamped = min(max(quota.percent, 0), 100)
        // Same tones as the rings, so a tile keeps its colors when it is resized.
        let ring = DualQuotaRing(kind: kind, innerPercent: nil, outerPercent: nil)
        let color = quota.isLongWindow ? ring.colorForOuter(clamped) : ring.colorForInner(clamped)
        return HStack(spacing: 5) {
            Text(quota.label)
                .foregroundStyle(.secondary)
                .frame(width: 25, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.14))
                    if clamped > 0 {
                        Capsule()
                            .fill(color)
                            .frame(width: max(4, geo.size.width * CGFloat(clamped / 100)))
                    }
                }
            }
            .frame(height: 4)
            Text("\(Int(clamped.rounded()))%")
                .fontWeight(.semibold)
                .foregroundStyle(clamped >= 80 ? Color.orange : Color.primary)
                .frame(width: 34, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .monospacedDigit()
        .frame(height: 13)
    }
}

/// Providers with several quota groups: one dual ring per group.
struct QuotaRingsTileContent: View {
    let kind: ProviderKind
    let groups: [TileQuotaGroup]
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 4 : 10) {
            ForEach(groups, id: \.title) { group in
                HStack(spacing: compact ? 6 : 8) {
                    DualQuotaRing(kind: kind, innerPercent: group.fiveHour, outerPercent: group.weekly, size: compact ? 38 : 44)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(compact ? group.shortTitle : group.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        percentText("5h", group.fiveHour)
                        percentText("1w", group.weekly)
                    }
                    .lineLimit(1)
                    .fixedSize()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
    }

    private func percentText(_ label: String, _ percent: Double?) -> some View {
        Text(percent.map { "\(label) \(Int($0.rounded()))%" } ?? "\(label) –")
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle((percent ?? 0) >= 80 ? Color.orange : ControlCenterInk.secondary)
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

// MARK: - Edit Mode Resize Corner Arc Handle (matches macOS 26 Control Center)

/// Arc that follows the tile's own bottom-right corner, just inside the edge.
private struct ResizeCornerArc: Shape {
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addArc(
            center: CGPoint(x: rect.maxX - cornerRadius, y: rect.maxY - cornerRadius),
            radius: cornerRadius - 5,
            startAngle: .degrees(20),
            endAngle: .degrees(70),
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

// MARK: - Control Center Ink

/// Control Center draws white content on gray glass in both light and dark mode. The dark scheme makes the system glass
/// that gray; the lighter secondary levels keep small text readable on it.
private struct ControlCenterInk: ViewModifier {
    static let secondary = Color.white.opacity(0.82)
    /// Slightly darker group background inside panels: small white text needs it, the panel glass itself stays light.
    static let card = Color.black.opacity(0.11)

    func body(content: Content) -> some View {
        content
            .foregroundStyle(Color.white, Self.secondary, Color.white.opacity(0.66))
            .environment(\.colorScheme, .dark)
    }
}

// MARK: - Shared Backdrop Blur

/// Blur behind the whole tile cluster, fading out towards its edges, so what lies between the tiles is soft too.
private struct BackdropBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> SoftBackdropView { SoftBackdropView() }
    func updateNSView(_ nsView: SoftBackdropView, context: Context) {}
}

private final class SoftBackdropView: NSVisualEffectView {
    /// Strongest blur, in the middle. Control Center keeps the screen behind it readable.
    private static let blurRadius: CGFloat = 2.2
    /// Distance over which the blur grows from nothing, so there is no visible border.
    private static let fade: CGFloat = 120
    private static let topFade: CGFloat = 44 // the menu bar is right above

    private var shapedSize: CGSize = .zero
    private var blurMask: CGImage?

    init() {
        super.init(frame: .zero)
        blendingMode = .behindWindow
        material = .hudWindow
        state = .active
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateLayer() {
        super.updateLayer()
        softenMaterial()
    }

    override func layout() {
        super.layout()
        softenMaterial()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in self?.softenMaterial() }
    }

    /// Turns the stock material (uniform blur, half-opaque white fill) into a progressive blur with a faint dim.
    /// AppKit has no API for this, so it adjusts the material's own layers. Should a future macOS drop any of them,
    /// the stock material stays, with its edges faded by `maskImage`.
    private func softenMaterial() {
        guard let root = layer, bounds.width > 1, bounds.height > 1 else { return }
        if shapedSize != bounds.size || blurMask == nil {
            shapedSize = bounds.size
            blurMask = Self.edgeRamp(size: bounds.size, alpha: 1)
        }
        guard let blurMask else { return }

        var layers: [String: CALayer] = [:]
        func collect(_ layer: CALayer) {
            if let name = layer.name { layers[name] = layer }
            layer.sublayers?.forEach(collect)
        }
        collect(root)

        let makeFilter = NSSelectorFromString("filterWithType:")
        guard let backdrop = layers["backdrop"], let fill = layers["fill"],
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type, filterClass.responds(to: makeFilter),
              let blur = filterClass.perform(makeFilter, with: "variableBlur")?.takeUnretainedValue() as? NSObject
        else {
            maskImage = NSImage(cgImage: blurMask, size: bounds.size)
            return
        }

        if maskImage != nil { maskImage = nil } // left by an early pass, before AppKit had built the layers
        blur.setValue(Self.blurRadius, forKey: "inputRadius")
        blur.setValue(blurMask, forKey: "inputMaskImage")
        blur.setValue(true, forKey: "inputNormalizeEdges")
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.setValue(1.0, forKey: "scale") // full resolution: the unblurred edge must match the screen exactly
        backdrop.filters = [blur]
        fill.backgroundColor = nil
        fill.contentsGravity = .resize
        fill.contents = Self.edgeRamp(size: bounds.size, alpha: isDark ? 0.24 : 0.09)
        // Tints and tone layers cover the whole rectangle evenly, which would show its outline.
        for layer in backdrop.superlayer?.sublayers ?? [] where layer !== backdrop && layer !== fill {
            layer.isHidden = true
        }
        CATransaction.commit()
    }

    /// Black image whose alpha rises smoothly from 0 at the edges to `alpha`. Quarter size; it is stretched when drawn.
    private static func edgeRamp(size: CGSize, alpha: CGFloat) -> CGImage? {
        let scale: CGFloat = 0.25
        let width = max(1, Int(size.width * scale)), height = max(1, Int(size.height * scale))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let py = (CGFloat(y) + 0.5) / scale
            let dy = max(0, 1 - py / topFade, 1 - (size.height - py) / fade)
            for x in 0..<width {
                let px = (CGFloat(x) + 0.5) / scale
                let dx = max(0, 1 - min(px, size.width - px) / fade)
                let t = max(0, 1 - hypot(dx, dy))
                let eased = t * t * t * (t * (t * 6 - 15) + 10)
                pixels[(y * width + x) * 4 + 3] = UInt8((eased * alpha * 255).rounded())
            }
        }
        return pixels.withUnsafeMutableBytes { raw in
            CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        }
    }
}

private struct GridHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Control Center Glass Surface Modifier (Pure Native macOS 26 Liquid Glass, No Hover)

private struct ControlCenterGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let highlighted: Bool
    /// `.regular` glass gets darker as it grows, so a panel would not match the tile it came from.
    /// Clear glass with a fixed dim keeps the same gray at any size.
    var isPanel = false

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .background(Color.black.opacity(isPanel ? 0.32 : 0), in: shape)
                .glassEffect(isPanel ? .clear : .regular, in: shape)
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

// MARK: - Tile <-> Panel Morph

/// The element a floating panel grows out of and shrinks back into.
enum PanelOrigin: Hashable {
    case tool(ControlCenterTileId)
    case activity
    case quickHistory
    case quickSettings
    case header
}

enum PanelContent: Equatable {
    case tool(ControlCenterTileId)
    case history
    case settings
}

struct PanelExpansion: Equatable {
    var content: PanelContent
    let origin: PanelOrigin
    let originRect: CGRect
}

private struct OriginFramesKey: PreferenceKey {
    static let defaultValue: [PanelOrigin: CGRect] = [:]
    static func reduce(value: inout [PanelOrigin: CGRect], nextValue: () -> [PanelOrigin: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Plain reference storage: frame updates must not re-render the grid.
private final class OriginFrames {
    var rects: [PanelOrigin: CGRect] = [:]
}

/// Heights measured inside a panel, used to work out how tall it needs to be.
private struct PanelFit: Equatable {
    var viewport: CGFloat = 0
    var content: CGFloat = 0
}

private struct PanelFitKey: PreferenceKey {
    static let defaultValue = PanelFit()
    static func reduce(value: inout PanelFit, nextValue: () -> PanelFit) {
        let next = nextValue()
        value = PanelFit(viewport: max(value.viewport, next.viewport), content: max(value.content, next.content))
    }
}

private struct NaturalHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The scrolling part of a panel. It reports its content's height so the panel can shrink to fit.
private struct PanelScrollView<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content.background(GeometryReader { geo in
                Color.clear.preference(key: PanelFitKey.self, value: PanelFit(content: geo.size.height))
            })
        }
        .background(GeometryReader { geo in
            Color.clear.preference(key: PanelFitKey.self, value: PanelFit(viewport: geo.size.height))
        })
    }
}

/// Calls back with the height at which the panel shows all its content without scrolling.
private struct NaturalHeightReader: ViewModifier {
    let onChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        content
            .backgroundPreferenceValue(PanelFitKey.self) { fit in
                GeometryReader { geo in
                    Color.clear.preference(
                        key: NaturalHeightKey.self,
                        value: fit.content > 0 ? (geo.size.height - fit.viewport + fit.content).rounded(.up) : 0
                    )
                }
            }
            .onPreferenceChange(NaturalHeightKey.self) { if $0 > 0 { onChange($0) } }
    }
}

/// One glass surface whose frame and corner radius are interpolated between the tile and the panel.
/// Tile and panel contents only cross-fade inside it, so nothing jumps when the real tile takes over again.
private struct MorphingPanel<Tile: View, Panel: View>: View, Animatable {
    var progress: CGFloat
    let from: CGRect
    let fromRadius: CGFloat
    var to: CGRect
    let highlighted: Bool
    @ViewBuilder let tile: Tile
    @ViewBuilder let panel: Panel

    /// The panel's height animates too: it follows its content while open.
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, to.height) }
        set {
            progress = newValue.first
            to.size.height = newValue.second
        }
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }

    private func ramp(_ start: CGFloat, _ end: CGFloat) -> Double {
        let t = min(max((progress - start) / (end - start), 0), 1)
        return Double(t * t * (3 - 2 * t))
    }

    var body: some View {
        let width = max(1, lerp(from.width, to.width))
        let height = max(1, lerp(from.height, to.height))
        let radius = min(lerp(fromRadius, 24), min(width, height) / 2)
        let shape = RoundedRectangle(cornerRadius: max(0, radius), style: .continuous)

        ZStack {
            Color.clear
                .overlay(alignment: .top) {
                    panel
                        .frame(width: to.width, height: to.height)
                        .scaleEffect(width / to.width, anchor: .top)
                        .opacity(ramp(0.15, 0.65))
                }
            tile
                .frame(width: from.width, height: from.height)
                .scaleEffect(1 + 0.25 * max(0, progress))
                .opacity(1 - ramp(0, 0.35))
                .allowsHitTesting(false)
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .modifier(ControlCenterGlassModifier(shape: shape, highlighted: false, isPanel: true))
        .overlay(
            shape
                .strokeBorder(Color.orange.opacity(highlighted ? 0.68 : 0), lineWidth: 1.2)
                .opacity(1 - ramp(0, 0.5))
        )
        .position(x: lerp(from.midX, to.midX), y: lerp(from.midY, to.midY))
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Strict 4-column Control Center unit grid (100% pixel-aligned)
    private let cell: CGFloat = 68
    private let gap: CGFloat = 10
    private var pillW: CGFloat { cell * 2 + gap } // 146
    private var tripleW: CGFloat { cell * 3 + gap * 2 } // 224
    private var gridW: CGFloat { cell * 4 + gap * 3 } // 302

    // Floating panel: `morph` runs 0 (tile) -> 1 (panel).
    @State private var expansion: PanelExpansion? = nil
    @State private var morph: CGFloat = 0
    @State private var isCollapsing = false
    @State private var collapseToken = 0
    @State private var originFrames = OriginFrames()
    @State private var gridHeight: CGFloat = 0
    @State private var showsCheckResult = false
    @State private var isEditing = false
    @State private var refreshSpinAngle: Double = 0

    // Real-time mouse drag resize & reorder state
    @State private var resizingId: ControlCenterTileId? = nil
    @State private var resizeDelta: CGSize = .zero
    @State private var draggingId: ControlCenterTileId? = nil
    @State private var dragTranslation: CGSize = .zero
    /// Arrangement shown while a tile is being dragged or resized; saved on release.
    @State private var draft: [ControlCenterTileItem]? = nil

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
    /// A shorter retention that would delete history, waiting for the user to confirm.
    @State private var pendingRetention: (choice: SyncRetention, deletes: Int)? = nil

    private static let maxPanelHeight: CGFloat = 540

    @State private var panelHeight: CGFloat = ControlCenterRootView.maxPanelHeight

    private var panelRect: CGRect {
        CGRect(
            x: ControlCenterPanelController.sideMargin + 38,
            y: 28,
            width: ControlCenterPanelController.contentWidth - 76,
            height: panelHeight
        )
    }

    /// Shrinks or grows the open panel to its content; longer content scrolls.
    private func fitPanel(to height: CGFloat, for content: PanelContent) {
        guard expansion?.content == content, !isCollapsing else { return }
        // Native controls round differently at each height, so the measurement wobbles by a point or two.
        // Leave that much slack and ignore smaller changes, or the panel would never settle.
        let fitted = min(max(height + 2, 120), Self.maxPanelHeight)
        guard abs(fitted - panelHeight) >= 3 else { return }
        withAnimation(morph == 0 || reduceMotion ? nil : Self.reflow) { panelHeight = fitted }
    }

    /// The window overlaps the menu bar by 20pt; the blur starts right below it.
    private static let backdropTop: CGFloat = 20

    /// Follows the tile grid, and the floating panel while one is open.
    private var backdropHeight: CGFloat {
        let fadeOut: CGFloat = 60
        let openHeight = panelRect.maxY + 38
        return gridHeight + (openHeight - gridHeight) * morph - Self.backdropTop + fadeOut
    }

    private func openPanel(_ content: PanelContent, from origin: PanelOrigin) {
        collapseToken += 1
        isCollapsing = false
        morph = 0
        pendingRetention = nil
        panelHeight = Self.maxPanelHeight
        expansion = PanelExpansion(
            content: content,
            origin: origin,
            originRect: originFrames.rects[origin] ?? panelRect.insetBy(dx: 40, dy: 60)
        )
        // Start on the next pass, once the surface has been laid out exactly over the tile.
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.40, dampingFraction: 0.90)) {
                morph = 1
            }
        }
    }

    private func closePanel() {
        guard expansion != nil, !isCollapsing else { return }
        collapseToken += 1
        let token = collapseToken
        isCollapsing = true
        // Critically damped: lands on the tile without bouncing past it.
        withAnimation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.36, dampingFraction: 1)) {
            morph = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) {
            guard token == collapseToken else { return }
            expansion = nil
            isCollapsing = false
        }
    }

    /// Reports the element's frame and hides it while the morphing surface stands in for it.
    private func panelOrigin<Content: View>(_ origin: PanelOrigin, @ViewBuilder content: () -> Content) -> some View {
        content()
            .opacity(expansion?.origin == origin && !reduceMotion ? 0 : 1)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: OriginFramesKey.self, value: [origin: geo.frame(in: .named("ccRoot"))])
                }
            )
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
            BackdropBlurView()
                .frame(height: max(0, backdropHeight))
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, Self.backdropTop)
                .allowsHitTesting(false)

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    if expansion != nil {
                        closePanel()
                    } else if isEditing {
                        toggleEditing()
                    } else {
                        onClosePanel()
                    }
                }

            controlCenterGrid
                .modifier(ControlCenterInk())
                .scaleEffect(reduceMotion ? 1 : 1 - 0.05 * morph)
                .opacity(Double(1 - min(max(morph * 1.4, 0), 1)))
                .allowsHitTesting(expansion == nil || isCollapsing)

            if let expansion {
                MorphingPanel(
                    progress: morph,
                    from: reduceMotion ? panelRect : expansion.originRect,
                    fromRadius: originRadius(expansion),
                    to: panelRect,
                    highlighted: originIsHighlighted(expansion.origin)
                ) {
                    if !reduceMotion { originLabel(expansion.origin) }
                } panel: {
                    ZStack {
                        switch expansion.content {
                        case .tool(let id):
                            toolDetailFloatingPanel(for: id)
                                .modifier(NaturalHeightReader { fitPanel(to: $0, for: .tool(id)) })
                                .transition(.opacity)
                        case .history:
                            historyFloatingPanel
                                .modifier(NaturalHeightReader { fitPanel(to: $0, for: .history) })
                                .transition(.opacity)
                        case .settings:
                            settingsFloatingPanel
                                .modifier(NaturalHeightReader { fitPanel(to: $0, for: .settings) })
                                .transition(.opacity)
                        }
                    }
                }
                .modifier(ControlCenterInk())
                .opacity(reduceMotion ? Double(morph) : 1)
                .allowsHitTesting(!isCollapsing)
            }
        }
        .coordinateSpace(name: "ccRoot")
        .onPreferenceChange(GridHeightKey.self) { height in
            withAnimation(gridHeight == 0 ? nil : Self.reflow) { gridHeight = height }
        }
        .onPreferenceChange(OriginFramesKey.self) { [originFrames] in originFrames.rects = $0 }
        .frame(width: ControlCenterPanelController.panelWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.clear)
    }

    // MARK: - Main Floating Grid (Normal + In-Place Edit Mode)

    private var controlCenterGrid: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                panelOrigin(.header) { topAppInfoRow }
                gridModules

                // Hidden tiles drawer when in Edit Mode (tap + to restore)
                if isEditing {
                    let hidden = store.items.filter { !$0.visible }
                    if !hidden.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Thêm lại thẻ đã ẩn")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: false))
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(hidden) { item in
                                        Button {
                                            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                                store.show(item.id)
                                            }
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: "plus.circle.fill")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(.white)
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
                        toggleEditing()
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
            .frame(width: ControlCenterPanelController.contentWidth)
            .frame(maxWidth: .infinity)
            .background(GeometryReader { geo in
                Color.clear.preference(key: GridHeightKey.self, value: geo.size.height)
            })
        }
        .modifier(ScrollClipDisabledModifier())
    }

    private var pitch: CGFloat { cell + gap }

    private func toggleEditing() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            if isEditing { store.finishEditing() }
            isEditing.toggle()
        }
    }

    private func origin(of pos: GridPos) -> CGPoint {
        CGPoint(x: CGFloat(pos.col) * pitch, y: CGFloat(pos.row) * pitch)
    }

    private var gridModules: some View {
        let items = (draft ?? store.items).filter { $0.visible && $0.pos != nil }
        let layout = TileGrid.layout(of: items)
        // Editing always leaves one empty row to move tiles into.
        let savedRows = TileGrid.rowCount(store.items, TileGrid.layout(of: store.items))
        let rows = max(1, isEditing ? max(TileGrid.rowCount(items, layout), savedRows + 1) : savedRows)

        return ZStack(alignment: .topLeading) {
            if isEditing {
                emptySlots(rows: rows, occupied: TileGrid.occupied(items, layout))
                    .transition(.opacity)
            }
            ForEach(items) { item in
                gridTile(item)
            }
        }
        .frame(width: gridW, height: CGFloat(rows) * pitch - gap, alignment: .topLeading)
    }

    private func emptySlots(rows: Int, occupied: Set<GridPos>) -> some View {
        ForEach(0..<(rows * TileGrid.columns), id: \.self) { index in
            let pos = GridPos(col: index % TileGrid.columns, row: index / TileGrid.columns)
            let point = origin(of: pos)
            Circle()
                .fill(Color.black.opacity(0.08))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                .frame(width: cell, height: cell)
                .opacity(occupied.contains(pos) ? 0 : 1)
                .offset(x: point.x, y: point.y)
        }
        .allowsHitTesting(false)
    }

    private func gridTile(_ item: ControlCenterTileItem) -> some View {
        let isDragged = draggingId == item.id
        let isResized = resizingId == item.id
        // A dragged tile follows the pointer from where it was picked up; the others follow the draft layout.
        let saved = store.item(for: item.id)
        let slot = origin(of: (isDragged ? saved.pos : item.pos) ?? GridPos(col: 0, row: 0))
        let size = isResized ? liveDimensions(for: saved) : baseSize(for: item)
        let x = min(slot.x, gridW - size.width) + (isDragged ? dragTranslation.width : 0)
        let y = slot.y + (isDragged ? dragTranslation.height : 0)

        return editableTileWrapper(isResized ? saved : item, size: size) {
            switch item.id {
            case .activity7d:
                panelOrigin(.activity) {
                    if item.style == .wide { activityWideTile } else { activitySquareTile }
                }
            case .quickActions: quickActionsRow
            default: aiTile(isResized ? saved : item)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .scaleEffect(isDragged ? 1.05 : 1)
        .shadow(color: .black.opacity(isDragged ? 0.28 : 0), radius: 14, y: 8)
        .offset(x: x, y: y)
        .zIndex(isDragged || isResized ? 20 : 0)
        .transition(.scale(scale: 0.6).combined(with: .opacity))
    }

    private var quickActionsRow: some View {
        HStack(spacing: gap) {
            panelOrigin(.quickHistory) {
                quickCircleButton(icon: "clock.arrow.circlepath", label: "Lịch sử") {
                    openPanel(.history, from: .quickHistory)
                }
            }

            quickCircleButton(icon: "arrow.clockwise", label: "Làm mới", spinAngle: refreshSpinAngle) {
                withAnimation(.easeInOut(duration: 0.55)) {
                    refreshSpinAngle += 360
                }
                refreshAll()
            }

            panelOrigin(.quickSettings) {
                quickCircleButton(icon: "gearshape", label: "Cài đặt") {
                    openPanel(.settings, from: .quickSettings)
                }
            }

            quickCircleButton(icon: "power", label: "Thoát") {
                NSApp.terminate(nil)
            }
        }
        .frame(width: gridW)
    }

    // MARK: - Dragging and resizing

    private static let reflow = Animation.spring(response: 0.34, dampingFraction: 0.80)

    /// Re-arranges the other tiles, animated, only when the outcome actually changes.
    private func updateDraft(_ next: [ControlCenterTileItem]) {
        guard next != (draft ?? store.items) else { return }
        withAnimation(Self.reflow) { draft = next }
    }

    private func commitDraft() {
        withAnimation(Self.reflow) {
            if let draft { store.items = draft }
            draft = nil
            draggingId = nil
            dragTranslation = .zero
            resizingId = nil
            resizeDelta = .zero
        }
    }

    private func moveGesture(_ id: ControlCenterTileId) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { val in
                guard resizingId == nil, let start = store.item(for: id).pos else { return }
                if draggingId == nil {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) { draggingId = id }
                }
                guard draggingId == id else { return }
                dragTranslation = val.translation
                let span = TileGrid.span(store.item(for: id))
                let lastRow = TileGrid.rowCount(store.items, TileGrid.layout(of: store.items))
                let target = GridPos(
                    col: min(max(start.col + Int((val.translation.width / pitch).rounded()), 0), TileGrid.columns - span.cols),
                    row: min(max(start.row + Int((val.translation.height / pitch).rounded()), 0), lastRow)
                )
                updateDraft(store.preview(id, at: target))
            }
            .onEnded { _ in
                if draggingId == id { commitDraft() }
            }
    }

    private func resizeGesture(_ id: ControlCenterTileId) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { val in
                guard draggingId == nil else { return }
                let item = store.item(for: id)
                // Activity only has two designs, so it snaps instead of stretching.
                if id != .activity7d { resizingId = id }
                resizeDelta = val.translation
                updateDraft(store.preview(id, style: snapStyle(for: item, delta: val.translation)))
            }
            .onEnded { _ in commitDraft() }
    }

    // MARK: - Top 1x4 Header Bar (No Logo: App Info + Update + Extension)

    private static let headerShape = RoundedRectangle(cornerRadius: 24, style: .continuous)

    private var topAppInfoRow: some View {
        topAppInfoContent
            .contentShape(Self.headerShape)
            .modifier(ControlCenterGlassModifier(shape: Self.headerShape, highlighted: updaterService.hasUpdate))
    }

    /// Laid out like the Display / Sound modules: small title on top, then icon + content + round buttons.
    private var topAppInfoContent: some View {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8.4"
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Usage Follow")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(appVer)
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: ingestServer.isListening ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ingestServer.isListening ? Color.primary : Color.orange)
                    .frame(width: 18)
                headerStatus
                    .frame(maxWidth: .infinity, alignment: .leading)
                headerButton(
                    icon: updaterService.checking ? "arrow.triangle.2.circlepath" : "arrow.down",
                    help: updaterService.hasUpdate ? "Có bản cập nhật mới" : "Kiểm tra cập nhật",
                    prominent: updaterService.hasUpdate
                ) {
                    if updaterService.hasUpdate {
                        openPanel(.settings, from: .header)
                    } else {
                        Task {
                            await updaterService.checkForUpdates(silent: false)
                            showsCheckResult = true
                            try? await Task.sleep(nanoseconds: 4_000_000_000)
                            showsCheckResult = false
                        }
                    }
                }
                headerButton(icon: "puzzlepiece.extension", help: "Mở thư mục Browser Extension") {
                    updaterService.openExtensionFolder()
                }
            }
            .frame(height: 26)
        }
        .lineLimit(1)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.bottom, 1)
        .frame(width: gridW, height: 62)
    }

    @ViewBuilder
    private var headerStatus: some View {
        if updaterService.downloading {
            HStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.16))
                        Capsule()
                            .fill(Color.primary)
                            .frame(width: geo.size.width * CGFloat(min(max(updaterService.downloadProgress, 0), 1)))
                    }
                }
                .frame(height: 5)
                Text("\(Int((min(max(updaterService.downloadProgress, 0), 1) * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
            }
        } else {
            Text(headerStatusText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private var headerStatusText: String {
        if updaterService.checking { return "Đang kiểm tra cập nhật" }
        if let manifest = updaterService.availableManifest { return "Có bản mới \(manifest.version)" }
        if showsCheckResult { return updaterService.error == nil ? "Đang dùng bản mới nhất" : "Không kiểm tra được" }
        return ingestServer.isListening ? "Đang kết nối · 47821" : "Chưa mở được cổng 47821"
    }

    private func headerButton(icon: String, help: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .frame(width: 26, height: 26)
                .background(prominent ? Color.accentColor : Color.primary.opacity(0.10), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: - Zero-Shift In-Place Edit Overlay (- Remove Badge + Real-Time Mouse Resize)

    private func baseSize(for item: ControlCenterTileItem) -> CGSize {
        let span = TileGrid.span(item)
        return CGSize(width: CGFloat(span.cols) * pitch - gap, height: CGFloat(span.rows) * pitch - gap)
    }

    private func resizedDimensions(for item: ControlCenterTileItem, delta: CGSize) -> CGSize {
        let base = baseSize(for: item)
        return CGSize(
            width: min(max(cell, base.width + delta.width), gridW),
            height: min(max(cell, base.height + delta.height), pillW)
        )
    }

    private func liveDimensions(for item: ControlCenterTileItem) -> CGSize {
        guard resizingId == item.id else { return baseSize(for: item) }
        return resizedDimensions(for: item, delta: resizeDelta)
    }

    private func snapStyle(for item: ControlCenterTileItem, delta: CGSize) -> ControlCenterTileStyle {
        let size = resizedDimensions(for: item, delta: delta)
        let mid = (cell + pillW) / 2
        if item.id == .activity7d {
            let wantsWide = size.width >= (pillW + gridW) / 2 && !(item.style == .wide && size.height >= mid)
            return wantsWide ? .wide : .square
        }
        if size.height >= mid {
            return .square
        } else if size.width >= (tripleW + gridW) / 2 {
            return .wide
        } else if size.width >= (pillW + tripleW) / 2 {
            return .triple
        } else if size.width >= mid {
            return .pill
        } else {
            return .circle
        }
    }

    private func editableTileWrapper<Content: View>(
        _ item: ControlCenterTileItem,
        size: CGSize,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack(alignment: .topLeading) {
            content()
                .allowsHitTesting(!isEditing)
        }
        .contentShape(Rectangle())
        .applyIf(isEditing) { $0.gesture(moveGesture(item.id)) }
        .overlay(alignment: .topLeading) {
            if isEditing {
                Button {
                    withAnimation(Self.reflow) { store.hide(item.id) }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black.opacity(0.8))
                        .frame(width: 20, height: 20)
                        .background(Color(white: 0.86), in: Circle())
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .offset(x: -5, y: -5)
            }
        }
        .overlay {
            if isEditing && item.id.supportsResize {
                let arc = ResizeCornerArc(cornerRadius: size.height > 100 ? 26 : cell / 2)
                ZStack {
                    // Dark edge under the white arc keeps it readable on light and dark backgrounds.
                    arc.stroke(Color.black.opacity(0.35), style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
                    arc.stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isEditing && item.id.supportsResize {
                Color.clear
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(Self.reflow) { store.cycleStyle(item.id) }
                    }
                    .gesture(resizeGesture(item.id))
                    .help("Kéo trực tiếp theo chuột hoặc bấm để đổi kích thước")
            }
        }
    }

    // MARK: - Tile Views (No Hover Effects, Matched Geometry Morph)

    private var agyGroupQuotas: [TileQuotaGroup] {
        func group(_ title: String, _ shortTitle: String, _ keywords: [String]) -> TileQuotaGroup {
            let windows = agyService.quotaGroups.first { group in
                keywords.contains { group.name.lowercased().contains($0) }
            }?.windows ?? []
            func percent(_ labels: [String]) -> Double? {
                windows.first { w in labels.contains { w.label.lowercased().contains($0) } }?.usedPercent
            }
            return TileQuotaGroup(
                title: title,
                shortTitle: shortTitle,
                fiveHour: percent(["5h"]),
                weekly: percent(["week", "7d"])
            )
        }
        return [group("Gemini", "Gemini", ["gemini"]), group("Claude & GPT", "Claude", ["claude", "gpt"])]
    }

    /// Real percentages only: Web AI turn-count estimates and the AI Studio RPM estimate stay out of the bars.
    private func barQuotas(for id: ControlCenterTileId) -> [TileQuota] {
        let m = quotaMetrics(for: id)
        let candidates: [(label: String, percent: Double?, isLongWindow: Bool)]
        switch id {
        case .aiStudio:
            candidates = [("RPD", m.inner, false)]
        case .chatgpt:
            candidates = [("5h", m.inner, false), (chatgptService.longWindowShortTag, m.outer, true)]
        case .perplexity, .grok, .poe, .deepseek, .qwen:
            let st = webAiService.status(for: id.displayName)
            candidates = [(st.windowTag, st.lastPercent, false)]
        default:
            candidates = [("5h", m.inner, false), ("1w", m.outer, true)]
        }
        return candidates.compactMap { c in
            c.percent.map { TileQuota(label: c.label, percent: $0, isLongWindow: c.isLongWindow) }
        }
    }

    /// Text beside the name. Dropped when the bars already say the same thing.
    private func barNote(for id: ControlCenterTileId, quotas: [TileQuota], subtitle: String) -> String {
        switch id {
        case .claude, .gemini, .chatgpt: return quotas.isEmpty ? subtitle : ""
        default: return subtitle
        }
    }

    private func quotaMetrics(for id: ControlCenterTileId) -> (inner: Double?, outer: Double?, subtitle: String, alert: Bool) {
        switch id {
        case .claude:
            let p5 = claudeService.maxFiveHourPercent
            let p7 = claudeService.accounts.filter(\.enabled).compactMap { $0.usage?.seven_day?.percent }.max()
            if p5 != nil || p7 != nil {
                let sub: String = {
                    if let p5, let p7 { return "5h \(Int(p5.rounded()))% · 1w \(Int(p7.rounded()))%" }
                    if let p5 { return "5h \(Int(p5.rounded()))%" }
                    return "1w \(Int((p7 ?? 0).rounded()))%"
                }()
                return (p5, p7, sub, (p5 ?? 0) >= 80 || (p7 ?? 0) >= 80)
            }
            let enabled = claudeService.accounts.filter(\.enabled)
            if enabled.contains(where: { $0.usage != nil }) {
                let turns5h = enabled.map(\.turnsLast5h).reduce(0, +)
                let est = min(79.0, Double(turns5h) * 4.0)
                let planLabel = enabled.compactMap(\.plan).first ?? "Free"
                let sub = turns5h > 0
                    ? "~\(Int(est.rounded()))% · \(turns5h) lượt/5h"
                    : "Gói \(planLabel) · 0 lượt/5h"
                return (est, nil, sub, false)
            }
            if claudeService.anyError != nil {
                return (nil, nil, "Lỗi kết nối", false)
            }
            return (nil, nil, claudeService.hasAnyAccount ? "Đang đồng bộ" : "Chưa đăng nhập", false)

        case .antigravity:
            let groups = agyGroupQuotas
            let (g5, g7) = (groups[0].fiveHour, groups[0].weekly)
            let (c5, c7) = (groups[1].fiveHour, groups[1].weekly)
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
                if let p5 { return "5h \(Int(p5.rounded()))%" }
                if let p7 { return "1w \(Int(p7.rounded()))%" }
                return "Chờ extension"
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
                if let p5 { return "5h \(Int(p5.rounded()))%" }
                if let p7 { return "\(chatgptService.longWindowShortTag) \(Int(p7.rounded()))%" }
                return chatgptService.signedIn ? "Đang đồng bộ" : "Chưa đăng nhập"
            }()
            return (p5, p7, sub, (p5 ?? 0) >= 80 || (p7 ?? 0) >= 80)

        case .perplexity, .grok, .poe, .deepseek, .qwen:
            let name = id.displayName
            let st = webAiService.status(for: name)
            // An estimate stays below the 80% where the ring turns orange.
            let p5 = st.lastPercent ?? st.estimated5h.map { min($0, 79) }
            let p7 = st.estimated7d.map { min($0, 79) }
            let sub: String = {
                if let percent = st.lastPercent { return "\(st.windowTag) \(Int(percent.rounded()))%" }
                if let note = st.statusNote, !note.isEmpty { return note }
                if let est = st.estimated5h { return "~\(Int(est.rounded()))% · \(st.turns5h) lượt/5h" }
                return st.turns7d > 0 ? "\(st.turns7d) lượt/tuần" : "Extension Web"
            }()
            return (p5, p7, sub, st.limitHit || (st.lastPercent ?? 0) >= 80)

        default:
            return (nil, nil, "", false)
        }
    }

    /// Unified dynamic AI tile that follows real-time drag dimensions smoothly (circle <-> pill <-> triple <-> wide <-> square)
    /// and locks to exact unit-grid dimensions (68x68, 146x68, 224x68, 302x68, 146x146) when idle.
    /// True for a line like "1w 88%" at or above the 80% warning level.
    private static func isAlertText(_ line: String) -> Bool {
        guard let percent = line.split(separator: " ").last, percent.hasSuffix("%") else { return false }
        return (Double(percent.dropLast()) ?? 0) >= 80
    }

    /// "+1%", "+0.25%", "12%": no padding zeros, so it stays on one line in the Activity tile.
    private static func shortPercent(_ value: Double, signed: Bool) -> String {
        var text = String(format: signed ? "%+.2f" : "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "%"
    }

    private func tileShape(_ dims: CGSize) -> RoundedRectangle {
        let isTall = dims.height >= (cell + pillW) * 0.48
        return RoundedRectangle(cornerRadius: isTall ? 26 : min(dims.width, dims.height) / 2, style: .continuous)
    }

    private func aiTile(_ item: ControlCenterTileItem) -> some View {
        let id = item.id
        let m = quotaMetrics(for: id)
        let shape = tileShape(liveDimensions(for: item))

        return panelOrigin(.tool(id)) {
            Button {
                openPanel(.tool(id), from: .tool(id))
            } label: {
                aiTileLabel(item).contentShape(shape)
            }
            .buttonStyle(.plain)
            .help("\(id.displayName) · \(m.subtitle)")
            .modifier(ControlCenterGlassModifier(shape: shape, highlighted: m.alert))
        }
    }

    private func aiTileLabel(_ item: ControlCenterTileItem) -> some View {
        let id = item.id
        let m = quotaMetrics(for: id)
        let dims = liveDimensions(for: item)
        let isWide = dims.width >= (cell + pillW) * 0.48
        let isTall = dims.height >= (cell + pillW) * 0.48
        let isLong = !isTall && dims.width >= (pillW + tripleW) / 2

        return Group {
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
                            .foregroundStyle(m.alert ? Color.orange : ControlCenterInk.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(12)
            } else if isLong, let kind = id.providerKind {
                if id == .antigravity {
                    QuotaRingsTileContent(
                        kind: kind,
                        groups: agyGroupQuotas,
                        compact: dims.width < (tripleW + gridW) / 2
                    )
                } else {
                    let quotas = barQuotas(for: id)
                    QuotaBarsTileContent(
                        kind: kind,
                        name: id.displayName,
                        quotas: quotas,
                        note: barNote(for: id, quotas: quotas, subtitle: m.subtitle)
                    )
                }
            } else if isWide {
                HStack(spacing: 8) {
                    if let kind = id.providerKind {
                        DualQuotaRing(kind: kind, innerPercent: m.inner, outerPercent: m.outer, size: 44)
                    }
                    // One value per line: "5h 8% · 1w 14%" does not fit next to the ring.
                    let lines = m.subtitle.components(separatedBy: " · ")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(id.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        ForEach(Array(lines.prefix(2).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(Self.isAlertText(line) ? Color.orange : ControlCenterInk.secondary)
                                .lineLimit(lines.count == 1 ? 2 : 1)
                        }
                    }
                    .minimumScaleFactor(0.8)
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
    }

    /// Glass-free copy of an origin element, drawn inside the morphing surface.
    @ViewBuilder
    private func originLabel(_ origin: PanelOrigin) -> some View {
        switch origin {
        case .tool(let id): aiTileLabel(store.item(for: id))
        case .activity:
            if (expansion?.originRect.width ?? 0) > pillW + gap { activityWideLabel } else { activitySquareLabel }
        case .quickHistory: quickCircleLabel(icon: "clock.arrow.circlepath", label: "Lịch sử")
        case .quickSettings: quickCircleLabel(icon: "gearshape", label: "Cài đặt")
        case .header: topAppInfoContent
        }
    }

    private func originRadius(_ expansion: PanelExpansion) -> CGFloat {
        if expansion.origin == .header { return 24 }
        return expansion.originRect.height > 100 ? 26 : expansion.originRect.height / 2
    }

    private func originIsHighlighted(_ origin: PanelOrigin) -> Bool {
        guard case .tool(let id) = origin else { return false }
        return quotaMetrics(for: id).alert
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
        Button {
            openPanel(.history, from: .activity)
        } label: {
            activitySquareLabel
        }
        .buttonStyle(.plain)
        .modifier(ControlCenterGlassModifier(shape: RoundedRectangle(cornerRadius: 26, style: .continuous), highlighted: false))
    }

    private var activitySquareLabel: some View {
        let sum = computeActivitySummary()
        let maxCount = max(1, sum.dailyCounts.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 6) {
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
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.22), in: Capsule())
            }

            // Latest prompt card (balanced middle, no empty gap)
            VStack(alignment: .leading, spacing: 3) {
                if let ev = sum.latest {
                    HStack(spacing: 4) {
                        // The logo names the provider; its name does not fit next to the time and the change.
                        if let k = providerKind(for: ev.provider) {
                            ProviderLogo(kind: k, size: 12)
                                .accessibilityLabel(ev.provider)
                        }
                        Text(relativeTimeShort(ev.timestamp))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Text(ev.deltaPercent != 0 ? Self.shortPercent(ev.deltaPercent, signed: true) : ev.newPercent > 0 ? Self.shortPercent(ev.newPercent, signed: false) : "")
                            .font(.system(size: 9.5, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(ev.deltaPercent > 0 ? Color.orange : ControlCenterInk.secondary)
                    }
                    .lineLimit(1)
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
                            .fill(isToday ? Color.white : Color.white.opacity(day.count > 0 ? 0.45 : 0.22))
                            .frame(maxWidth: .infinity)
                            .frame(height: barH)
                        Text(day.label)
                            .font(.system(size: 7.5, weight: isToday ? .bold : .regular))
                            .foregroundStyle(isToday ? Color.primary : ControlCenterInk.secondary)
                    }
                }
            }
            .frame(height: 33, alignment: .bottom)
        }
        .padding(11)
        .frame(width: pillW, height: pillW)
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var activityWideTile: some View {
        Button {
            openPanel(.history, from: .activity)
        } label: {
            activityWideLabel
        }
        .buttonStyle(.plain)
        .modifier(ControlCenterGlassModifier(shape: Capsule(), highlighted: false))
    }

    private var activityWideLabel: some View {
        let sum = computeActivitySummary()
        return HStack(spacing: 10) {
            if let ev = sum.latest, let k = providerKind(for: ev.provider) {
                ProviderLogo(kind: k, size: 22)
            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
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

    private func quickCircleButton(icon: String, label: String, spinAngle: Double = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            quickCircleLabel(icon: icon, label: label, spinAngle: spinAngle)
        }
        .buttonStyle(.plain)
        .modifier(ControlCenterGlassModifier(shape: Circle(), highlighted: false))
    }

    private func quickCircleLabel(icon: String, label: String, spinAngle: Double = 0) -> some View {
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

    // MARK: - Dedicated Borderless Tool Detail Floating Panel
    // Contains: Quota 5h/1w bars (+ account droplist if multi-account) -> 5 recent prompts -> Login controls at bottom

    private func toolDetailFloatingPanel(for id: ControlCenterTileId) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 8) {
                Button {
                    closePanel()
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

            PanelScrollView {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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

    /// Extracts a concise account identifier (preferring email) when meaningful.
    private static func shortAccountTag(_ ev: UsageEvent) -> String? {
        let label = ev.accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = label.firstIndex(of: "("), let close = label.lastIndex(of: ")"), open < close {
            let inner = String(label[label.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.contains("@") { return inner }
        }
        if label.contains("@") { return label }
        if ev.accountId.contains("@") {
            let afterColon = ev.accountId.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ev.accountId
            if afterColon.contains("@") { return afterColon }
        }
        if label.isEmpty || label.caseInsensitiveCompare(ev.provider) == .orderedSame
            || label.caseInsensitiveCompare("\(ev.provider) Web") == .orderedSame {
            return nil
        }
        return label
    }

    /// "Account · Project · where · when"
    private static func eventFootnote(_ ev: UsageEvent, includeAccount: Bool = true) -> String {
        var parts: [String] = []
        if includeAccount, let acct = shortAccountTag(ev) {
            parts.append(acct)
        }
        if let proj = ev.project, !proj.isEmpty { parts.append(proj) }
        if !ev.surface.isEmpty && parts.last?.caseInsensitiveCompare(ev.surface) != .orderedSame {
            parts.append(ev.surface)
        }
        if !ev.timeDisplay.isEmpty { parts.append(ev.timeDisplay) }
        return parts.joined(separator: " · ")
    }

    private static func withPlan(_ name: String, _ plan: String?) -> String {
        guard let plan, !plan.isEmpty else { return name }
        return "\(name) · \(plan)"
    }

    private static func localizedWindowLabel(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "5h limit" || lower == "5h" || lower.contains("5-hour") || lower.contains("5 hour") {
            return "Phiên 5 giờ"
        }
        if lower == "weekly limit" || lower == "weekly" || lower == "7d" || lower.contains("7-day") || lower.contains("7 day") {
            return "Hạn mức 1 tuần"
        }
        let parts = lower.split(separator: " ")
        if parts.count == 2, parts[1] == "limit", let unit = parts[0].last, let count = Int(parts[0].dropLast()) {
            if unit == "d" { return "Hạn mức \(count) ngày" }
            if unit == "h" { return "Hạn mức \(count) giờ" }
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
        .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func cleanQuotaRow(
        _ id: ControlCenterTileId,
        title: String,
        percent: Double,
        isLongWindow: Bool,
        subtitle: String,
        isEstimate: Bool = false
    ) -> some View {
        let clamped = min(max(percent, 0), 100)
        let tone = isEstimate ? min(clamped, 79) : clamped // an estimate never warns
        // Same tones and thresholds as the tiles.
        let ring = DualQuotaRing(kind: id.providerKind ?? .claude, innerPercent: nil, outerPercent: nil)
        let color = isLongWindow ? ring.colorForOuter(tone) : ring.colorForInner(tone)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(isEstimate ? "~\(Int(clamped.rounded()))%" : Self.compactPercentText(clamped))
                    .font(.system(size: 12.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(tone >= 80 ? Color.orange : clamped > 0 ? Color.primary : Color.secondary)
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
                        Text(Self.accountDisplayName(label: a.label, email: a.email, fallbackId: a.orgId ?? a.id, allLabels: claudeService.accounts.map(\.label))).tag(a.id)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .onAppear {
                    if selectedClaudeAccountId.isEmpty || !claudeService.accounts.contains(where: { $0.id == selectedClaudeAccountId }) {
                        selectedClaudeAccountId = claudeService.accounts.first?.id ?? ""
                    }
                }
            }
            if let acct = claudeService.accounts.first(where: { $0.id == selectedClaudeAccountId }) ?? claudeService.accounts.first {
                if let u = acct.usage {
                    quotaGroupCard(title: Self.withPlan(acct.label, acct.plan)) {
                        if let fh = u.five_hour {
                            cleanQuotaRow(
                                id,
                                title: "Phiên 5 giờ",
                                percent: fh.percent,
                                isLongWindow: false,
                                subtitle: Self.formatResetDate(fh.resetDate)
                            )
                        }
                        if let sd = u.seven_day {
                            cleanQuotaRow(
                                id,
                                title: "Hạn mức 1 tuần",
                                percent: sd.percent,
                                isLongWindow: true,
                                subtitle: Self.formatResetDate(sd.resetDate)
                            )
                        }
                        if u.five_hour == nil && u.seven_day == nil {
                            let est = min(79.0, Double(acct.turnsLast5h) * 4.0)
                            cleanQuotaRow(
                                id,
                                title: "Ước tính 5 giờ (~\(acct.turnsLast5h) lượt)",
                                percent: est,
                                isLongWindow: false,
                                subtitle: "Gói \(acct.plan ?? "Free") không công bố % · ước tính ~4%/lượt"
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
                                    id,
                                    title: Self.localizedWindowLabel(w.label),
                                    percent: w.usedPercent,
                                    isLongWindow: Self.localizedWindowLabel(w.label) != "Phiên 5 giờ",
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
                            id,
                            title: m.label,
                            percent: m.usedPercent,
                            isLongWindow: true,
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
                        Text(Self.accountDisplayName(label: a.label, email: a.email, fallbackId: a.id, allLabels: geminiService.accounts.map(\.label))).tag(a.id)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .onAppear {
                    if selectedGeminiAccountId.isEmpty || !geminiService.accounts.contains(where: { $0.id == selectedGeminiAccountId }) {
                        selectedGeminiAccountId = geminiService.accounts.first?.id ?? ""
                    }
                }
            }
            if let acct = geminiService.accounts.first(where: { $0.id == selectedGeminiAccountId }) ?? geminiService.accounts.first {
                quotaGroupCard(title: Self.withPlan(acct.label, acct.plan)) {
                    if let percent = acct.fiveHourPercent {
                        cleanQuotaRow(
                            id,
                            title: "Phiên 5 giờ",
                            percent: percent,
                            isLongWindow: false,
                            subtitle: acct.fiveHourResetText
                        )
                    }
                    if let percent = acct.sevenDayPercent {
                        cleanQuotaRow(
                            id,
                            title: "Hạn mức 1 tuần",
                            percent: percent,
                            isLongWindow: true,
                            subtitle: acct.sevenDayResetText
                        )
                    }
                    if acct.fiveHourPercent == nil && acct.sevenDayPercent == nil {
                        Text("Mở gemini.google.com để extension đọc hạn mức.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
                        id,
                        title: "Hạn mức ngày (\(aiStudioService.requestsToday)/\(aiStudioService.dailyLimit) RPD)",
                        percent: aiStudioService.effectiveUsedPercent,
                        isLongWindow: false,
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
                        id,
                        title: rowTitle,
                        percent: aiStudioService.effectiveUsedPercent,
                        isLongWindow: false,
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
                quotaGroupCard(title: Self.withPlan(chatgptService.email ?? "ChatGPT", chatgptService.plan?.capitalized)) {
                    ForEach(chatgptService.windows) { w in
                        cleanQuotaRow(
                            id,
                            title: Self.localizedWindowLabel(w.label),
                            percent: w.usedPercent,
                            isLongWindow: Self.localizedWindowLabel(w.label) != "Phiên 5 giờ",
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
            quotaGroupCard(title: Self.withPlan("\(id.displayName) Web", st.plan)) {
                if let percent = st.lastPercent {
                    cleanQuotaRow(id, title: st.windowTitle, percent: percent, isLongWindow: false, subtitle: st.statusNote ?? "")
                } else {
                    cleanQuotaRow(
                        id,
                        title: "5 giờ qua: \(st.turns5h) lượt",
                        percent: st.estimated5h ?? 0,
                        isLongWindow: false,
                        subtitle: st.statusNote ?? "",
                        isEstimate: true
                    )
                    cleanQuotaRow(
                        id,
                        title: "7 ngày qua: \(st.turns7d) lượt",
                        percent: st.estimated7d ?? 0,
                        isLongWindow: true,
                        subtitle: "Ước tính theo số lượt, không phải hạn mức thật",
                        isEstimate: true
                    )
                }
            }

        default:
            EmptyView()
        }
    }

    private func deduplicatedRecentEvents(for provider: String, accountId: String? = nil, limit: Int) -> [UsageEvent] {
        var result: [UsageEvent] = []
        for ev in db.events where ev.provider == provider {
            if let accountId, !accountId.isEmpty, ev.accountId != accountId { continue }
            if let last = result.last {
                let sameTitle = (last.conversationTitle ?? "") == (ev.conversationTitle ?? "")
                let samePrompt = (last.promptContent ?? "") == (ev.promptContent ?? "")
                let sameAcct = last.accountId == ev.accountId
                let d1 = parseEventDate(last.timestamp)?.timeIntervalSince1970 ?? 0
                let d2 = parseEventDate(ev.timestamp)?.timeIntervalSince1970 ?? 0
                if sameAcct && sameTitle && samePrompt && abs(d1 - d2) <= 5.0 {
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
        let scopedAccountId: String? = {
            switch id {
            case .claude where claudeService.accounts.count > 1:
                return selectedClaudeAccountId.isEmpty ? claudeService.accounts.first?.id : selectedClaudeAccountId
            case .gemini where geminiService.accounts.count > 1:
                return selectedGeminiAccountId.isEmpty ? geminiService.accounts.first?.id : selectedGeminiAccountId
            default:
                return nil
            }
        }()
        let recent = deduplicatedRecentEvents(for: prov, accountId: scopedAccountId, limit: 5)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("5 prompt gần nhất")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer()
                Button("Xem tất cả") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        expansion?.content = .history
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(.white)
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
                            Text(ev.deltaPercent != 0 ? "\(fmtDelta2(ev.deltaPercent))%" : ev.newPercent > 0 ? Self.compactPercentText(ev.newPercent) : "")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(ev.deltaPercent > 0 ? Color.orange : ControlCenterInk.secondary)
                        }
                        if let p = ev.promptContent, !p.isEmpty {
                            Text(p)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text(Self.eventFootnote(ev))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private static func accountDisplayName(label: String, email: String?, fallbackId: String, allLabels: [String]) -> String {
        let isDup = allLabels.filter { $0 == label }.count > 1
        if let email, !email.isEmpty, !label.contains(email) {
            return "\(label) (\(email))"
        }
        if isDup {
            return "\(label) (\(String(fallbackId.prefix(8))))"
        }
        return label
    }

    @ViewBuilder
    private func managedAccountRow(
        title: String,
        subtitle: String?,
        enabled: Bool,
        onToggle: @escaping (Bool) -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(ControlCenterInk.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: Binding(get: { enabled }, set: onToggle))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.red.opacity(0.85))
            }
            .buttonStyle(.plain)
            .help("Xoá tài khoản này")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func toolLoginFooter(for id: ControlCenterTileId) -> some View {
        switch id {
        case .claude:
            VStack(alignment: .leading, spacing: 8) {
                if !claudeService.accounts.isEmpty {
                    Text("Quản lý tài khoản (\(claudeService.accounts.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ControlCenterInk.secondary)
                    VStack(spacing: 5) {
                        ForEach(claudeService.accounts) { acct in
                            let sub = [acct.email, acct.plan, acct.orgId.map { "org \(String($0.prefix(8)))" }]
                                .compactMap { $0?.isEmpty == false ? $0 : nil }
                                .joined(separator: " · ")
                            managedAccountRow(
                                title: acct.label,
                                subtitle: sub.isEmpty ? acct.id : sub,
                                enabled: acct.enabled,
                                onToggle: { claudeService.toggleAccount(id: acct.id, enabled: $0) },
                                onDelete: {
                                    claudeService.removeAccount(id: acct.id)
                                    if selectedClaudeAccountId == acct.id {
                                        selectedClaudeAccountId = claudeService.accounts.first?.id ?? ""
                                    }
                                }
                            )
                        }
                    }
                }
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
            }

        case .antigravity:
            VStack(alignment: .leading, spacing: 8) {
                if !agyService.savedAccounts.isEmpty {
                    Text("Quản lý tài khoản (\(agyService.savedAccounts.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ControlCenterInk.secondary)
                    VStack(spacing: 5) {
                        ForEach(agyService.savedAccounts) { acct in
                            managedAccountRow(
                                title: acct.label,
                                subtitle: acct.email ?? acct.id,
                                enabled: acct.enabled,
                                onToggle: { agyService.toggleAccount(id: acct.id, enabled: $0) },
                                onDelete: { agyService.removeAccount(id: acct.id) }
                            )
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button("Đăng nhập Google") {
                        agyService.loginWithGoogle()
                    }
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                }
            }

        case .gemini:
            VStack(alignment: .leading, spacing: 8) {
                if !geminiService.accounts.isEmpty {
                    Text("Quản lý tài khoản (\(geminiService.accounts.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ControlCenterInk.secondary)
                    VStack(spacing: 5) {
                        ForEach(geminiService.accounts) { acct in
                            managedAccountRow(
                                title: acct.label,
                                subtitle: [acct.email, acct.plan].compactMap { $0 }.joined(separator: " · "),
                                enabled: acct.enabled,
                                onToggle: { geminiService.toggleAccount(id: acct.id, enabled: $0) },
                                onDelete: {
                                    geminiService.removeAccount(id: acct.id)
                                    if selectedGeminiAccountId == acct.id {
                                        selectedGeminiAccountId = geminiService.accounts.first?.id ?? ""
                                    }
                                }
                            )
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button("Mở thư mục Extension") {
                        updaterService.openExtensionFolder()
                    }
                    .nativeGlassButton()
                    .controlSize(.small)
                }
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
                    closePanel()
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
                                    active ? Color.white.opacity(0.26) : Color.primary.opacity(0.07),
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

            PanelScrollView {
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
                                    Text(ev.deltaPercent != 0 ? "\(fmtDelta2(ev.deltaPercent))%" : ev.newPercent > 0 ? "\(fmt2(ev.newPercent))%" : "")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(ev.deltaPercent > 0 ? Color.orange : ControlCenterInk.secondary)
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
                                    Text(Self.eventFootnote(ev))
                                }
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Drive Sync Data Options (prompt text + history retention)

    @ViewBuilder
    private var syncDataOptions: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Đồng bộ nội dung prompt", isOn: Binding(
                get: { syncService.syncPrompts },
                set: { syncService.setSyncPrompts($0) }
            ))
            .font(.caption2.weight(.medium))
            Text("Tắt thì các lượt đẩy lên Drive sau đó không kèm prompt. Prompt đã đẩy lên trước vẫn còn trên Drive.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Giữ lịch sử trên máy")
                    .font(.caption2.weight(.medium))
                Spacer(minLength: 4)
                Picker("Giữ lịch sử trên máy", selection: Binding(
                    get: { pendingRetention?.choice ?? syncService.retention },
                    set: { chooseRetention($0) }
                )) {
                    ForEach(SyncRetention.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .fixedSize()
            }
            if let pending = pendingRetention {
                Text("Xoá \(pending.deletes) lượt cũ hơn \(pending.choice.displayName) khỏi máy này? Không thể hoàn tác.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button("Xoá và áp dụng") {
                        syncService.setRetention(pending.choice)
                        pendingRetention = nil
                    }
                    Button("Huỷ") { pendingRetention = nil }
                }
                .nativeGlassButton()
                .controlSize(.small)
            }
        }
    }

    /// Applying a retention deletes older history right away, so ask first when there is any.
    private func chooseRetention(_ choice: SyncRetention) {
        let deletes = choice.days.map { db.countEvents(olderThanDays: $0) } ?? 0
        if choice != syncService.retention, deletes > 0 {
            pendingRetention = (choice, deletes)
        } else {
            pendingRetention = nil
            if choice != syncService.retention { syncService.setRetention(choice) }
        }
    }

    // MARK: - Unified Control Center Settings Panel (Same Liquid Glass Style)

    private var settingsFloatingPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Unified Control Center Header
            HStack(spacing: 8) {
                Button {
                    closePanel()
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

            PanelScrollView {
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
                    .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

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
                    .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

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
                            } else if syncService.needsSignInAgain {
                                Text("Cần đăng nhập lại")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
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
                            Button(syncService.signingIn ? "Đang đăng nhập..." : (syncService.needsSignInAgain ? "Đăng nhập lại Google" : "Đăng nhập Google Drive")) {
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

                        syncDataOptions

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
                    .background(ControlCenterInk.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            deviceNameInput = db.localDeviceName
            syncClientIdInput = syncService.clientId
            syncClientSecretInput = syncService.clientSecret
        }
    }
}
