import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let db = UsageDatabase.shared
    lazy var claudeService = UsageService(db: db)
    lazy var agyService = AntigravityService(db: db)
    lazy var geminiService = GeminiService(db: db)
    lazy var chatgptService = ChatGptService()
    lazy var updaterService = UpdaterService(db: db)
    lazy var syncService = SyncService(db: db)
    lazy var notificationService = NotificationService(db: db)
    let ingestServer = IngestServer()

    var item: NSStatusItem!
    let popover = NSPopover()
    var cancel = Set<AnyCancellable>()

    lazy var login = LoginWindowController { [weak self] key in
        self?.popover.performClose(nil)
        self?.claudeService.addAccount(label: "Claude Web", rawKey: key)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        installMainMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.delegate = self
        popover.contentSize = NSSize(width: 440, height: 580)
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(
                claudeService: claudeService,
                agyService: agyService,
                geminiService: geminiService,
                chatgptService: chatgptService,
                ingestServer: ingestServer,
                updaterService: updaterService,
                syncService: syncService,
                notificationService: notificationService,
                db: db,
                onLogin: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.login.show()
                }
            )
        )

        claudeService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.onProviderUpdated() }
        }.store(in: &cancel)
        agyService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.onProviderUpdated() }
        }.store(in: &cancel)
        geminiService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.onProviderUpdated() }
        }.store(in: &cancel)
        chatgptService.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.onProviderUpdated() }
        }.store(in: &cancel)

        render()
        ingestServer.start(
            db: db,
            claudeService: claudeService,
            geminiService: geminiService,
            agyService: agyService
        )
        claudeService.start()
        agyService.start()
        geminiService.refresh()
        chatgptService.start()
        updaterService.start()
        syncService.start()
        notificationService.requestAuthorizationIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        ingestServer.stop()
        updaterService.stop()
        syncService.stop()
    }

    func popoverDidShow(_ notification: Notification) {
        syncService.setPopoverVisible(true)
    }

    func popoverDidClose(_ notification: Notification) {
        syncService.setPopoverVisible(false)
    }

    private func onProviderUpdated() {
        render()
        notificationService.evaluateAll(
            claude: claudeService,
            agy: agyService,
            gemini: geminiService,
            chatgpt: chatgptService
        )
    }

    /// Installs a minimal Edit menu so Cmd+C / Cmd+V / Cmd+X / Cmd+A / Cmd+Z work in
    /// SwiftUI TextFields and SecureFields inside an `.accessory` menu bar app.
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Usage Follow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc func toggle() {
        guard let b = item.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            NSApp.activate(ignoringOtherApps: true)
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
