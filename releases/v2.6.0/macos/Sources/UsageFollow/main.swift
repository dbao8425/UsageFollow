import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let db = UsageDatabase.shared
    lazy var claudeService = UsageService(db: db)
    lazy var agyService = AntigravityService(db: db)
    lazy var geminiService = GeminiService(db: db)

    var item: NSStatusItem!
    let popover = NSPopover()
    var cancel = Set<AnyCancellable>()

    lazy var login = LoginWindowController { [weak self] key in
        self?.popover.performClose(nil)
        self?.claudeService.addAccount(label: "Claude Web", rawKey: key)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(
                claudeService: claudeService,
                agyService: agyService,
                geminiService: geminiService,
                db: db,
                onLogin: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.login.show()
                }
            )
        )

        claudeService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.render() }
        }.store(in: &cancel)
        agyService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.render() }
        }.store(in: &cancel)
        geminiService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.render() }
        }.store(in: &cancel)

        render()
        claudeService.start()
        agyService.start()
        geminiService.refresh()
    }

    @objc func toggle() {
        guard let b = item.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// Classic status bar ring gauge + 2-decimal percentage across Claude and Antigravity.
    func render() {
        guard let b = item.button else { return }
        let claudePct = claudeService.maxFiveHourPercent
        let agyPct = agyService.connected ? agyService.maxUsedPercent : nil
        let topPct = [claudePct, agyPct].compactMap { $0 }.max()

        guard let p = topPct else {
            b.image = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: nil)
            b.title = (claudeService.anyError != nil && agyService.error != nil) ? " !" : ""
            return
        }

        let color = p >= 90 ? NSColor.systemRed : p >= 70 ? .systemOrange : .systemGreen
        b.image = ring(p, color)

        var parts: [String] = []
        if let c = claudePct { parts.append("C:\(fmt2(c))%") }
        if let a = agyPct { parts.append("A:\(fmt2(a))%") }
        let title = " " + parts.joined(separator: " · ")
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        ])
    }

    func ring(_ p: Double, _ color: NSColor) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size, flipped: false) { r in
            let c = NSPoint(x: r.midX, y: r.midY), rad: CGFloat = 6
            let bg = NSBezierPath(); bg.appendArc(withCenter: c, radius: rad, startAngle: 0, endAngle: 360)
            bg.lineWidth = 2.5; NSColor.tertiaryLabelColor.setStroke(); bg.stroke()
            let fg = NSBezierPath()
            fg.appendArc(withCenter: c, radius: rad, startAngle: 90, endAngle: 90 - CGFloat(p) / 100 * 360, clockwise: true)
            fg.lineWidth = 2.5; fg.lineCapStyle = .round; color.setStroke(); fg.stroke()
            return true
        }
        img.isTemplate = false
        return img
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
