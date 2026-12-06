import AppKit
import SwiftUI
import Combine

private enum TickerProvider: String, CaseIterable {
    case claude
    case antigravity
    case gemini
    case chatgpt
}

private struct ProviderUsageSnapshot {
    var used5h: Double?
    var used7d: Double?
    var longTag: String = "1w"
}

private struct TickerEvent {
    let provider: TickerProvider
    let step1Text: String
    let step2Text: String?
    let step3Text: String?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let db = UsageDatabase.shared
    lazy var claudeService = UsageService(db: db)
    lazy var agyService = AntigravityService(db: db)
    lazy var geminiService = GeminiService(db: db)
    lazy var chatgptService = ChatGptService(db: db)
    lazy var updaterService = UpdaterService(db: db)
    lazy var syncService = SyncService(db: db)
    lazy var notificationService = NotificationService(db: db)
    let ingestServer = IngestServer()

    var item: NSStatusItem!
    let popover = NSPopover()
    var cancel = Set<AnyCancellable>()

    private var lastSnapshots: [TickerProvider: ProviderUsageSnapshot] = [:]
    private var tickerWorkItems: [DispatchWorkItem] = []
    private var iconCache: [TickerProvider: NSImage] = [:]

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

        renderIdle()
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
        checkUsageChangesAndAnimate()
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

    // MARK: - Idle Stopwatch & 5-Second 3-Step Menu Bar Ticker

    private func renderIdle() {
        guard let b = item.button else { return }
        let img = NSImage(systemSymbolName: "stopwatch", accessibilityDescription: "Usage Follow")
        img?.isTemplate = true
        b.image = img
        b.imagePosition = .imageOnly
        b.title = ""
        b.attributedTitle = NSAttributedString(string: "")
    }

    private func providerIcon(for provider: TickerProvider) -> NSImage? {
        if let cached = iconCache[provider] {
            return cached
        }
        if let url = Bundle.main.resourceURL?
            .appendingPathComponent("ProviderIcons", isDirectory: true)
            .appendingPathComponent("\(provider.rawValue).png"),
           let raw = NSImage(contentsOf: url) {
            let finalImg: NSImage
            if provider == .chatgpt {
                // Monochrome black OpenAI glyph -> tint crisp white for high contrast inside the dark pill
                let tinted = NSImage(size: NSSize(width: 36, height: 36), flipped: false) { rect in
                    raw.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
                    NSColor.white.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.isTemplate = false
                finalImg = tinted
            } else {
                raw.isTemplate = false
                finalImg = raw
            }
            iconCache[provider] = finalImg
            return finalImg
        }
        let fallback = NSImage(systemSymbolName: "sparkles", accessibilityDescription: provider.rawValue)
        fallback?.isTemplate = true
        return fallback
    }

    private func compactPct(_ value: Double) -> String {
        let clamped = max(0.0, min(100.0, value))
        let rounded1 = (clamped * 10.0).rounded() / 10.0
        if abs(rounded1 - rounded1.rounded()) < 0.05 {
            return "\(Int(rounded1.rounded()))%"
        }
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), rounded1)
    }

    private func currentSnapshot(for provider: TickerProvider) -> ProviderUsageSnapshot {
        switch provider {
        case .claude:
            let enabled = claudeService.accounts.filter(\.enabled)
            let u5 = enabled.compactMap { $0.usage?.five_hour?.percent }.max()
            let u7 = enabled.compactMap { $0.usage?.seven_day?.percent }.max()
            return ProviderUsageSnapshot(used5h: u5, used7d: u7)
        case .antigravity:
            guard agyService.connected else { return ProviderUsageSnapshot(used5h: nil, used7d: nil) }
            let windows = agyService.quotaGroups.flatMap(\.windows)
            let w5 = windows
                .filter { $0.label.lowercased().contains("5h") }
                .map(\.usedPercent)
                .max()
            let w7 = windows
                .filter { $0.label.lowercased().contains("week") }
                .map(\.usedPercent)
                .max()
            return ProviderUsageSnapshot(used5h: w5 ?? agyService.maxUsedPercent, used7d: w7)
        case .gemini:
            let enabled = geminiService.accounts.filter(\.enabled)
            let u5 = enabled.compactMap(\.fiveHourPercent).max()
            let u7 = enabled.compactMap(\.sevenDayPercent).max()
            return ProviderUsageSnapshot(used5h: u5, used7d: u7)
        case .chatgpt:
            guard chatgptService.signedIn else { return ProviderUsageSnapshot(used5h: nil, used7d: nil) }
            let u5 = chatgptService.fiveHourWindow?.usedPercent
            let uLong = chatgptService.longWindow?.usedPercent
            let tag = chatgptService.longWindowShortTag
            return ProviderUsageSnapshot(used5h: u5, used7d: uLong, longTag: tag)
        }
    }

    private func checkUsageChangesAndAnimate() {
        var latestEvent: TickerEvent?

        for provider in TickerProvider.allCases {
            let cur = currentSnapshot(for: provider)
            guard cur.used5h != nil || cur.used7d != nil else { continue }

            guard var prev = lastSnapshots[provider] else {
                // First observation establishes baseline only (never fire on startup hydration)
                lastSnapshots[provider] = cur
                continue
            }

            let d5: Double? = {
                guard let old5 = prev.used5h, let new5 = cur.used5h else { return nil }
                let diff = round2(new5 - old5)
                return abs(diff) >= 0.05 ? diff : nil
            }()
            let d7: Double? = {
                guard let old7 = prev.used7d, let new7 = cur.used7d else { return nil }
                let diff = round2(new7 - old7)
                return abs(diff) >= 0.05 ? diff : nil
            }()

            // Update baseline values (only overwrite with non-nil readings)
            if let u5 = cur.used5h { prev.used5h = u5 }
            if let u7 = cur.used7d { prev.used7d = u7 }
            prev.longTag = cur.longTag
            lastSnapshots[provider] = prev

            guard d5 != nil || d7 != nil else { continue }

            let longTag = prev.longTag
            let rem5 = prev.used5h.map { max(0.0, min(100.0, 100.0 - $0)) }
            let rem7 = prev.used7d.map { max(0.0, min(100.0, 100.0 - $0)) }

            let step1: String
            if let delta5 = d5, let new5 = cur.used5h {
                let isReset = (new5 <= 0.05 && delta5 < 0) || (delta5 <= -15.0)
                if isReset {
                    step1 = "Reset! (5h)"
                } else if delta5 > 0 {
                    step1 = "-\(compactPct(delta5)) (5h)"
                } else {
                    step1 = "+\(compactPct(abs(delta5))) (5h)"
                }
            } else if let delta7 = d7, let new7 = cur.used7d {
                let isReset = (new7 <= 0.05 && delta7 < 0) || (delta7 <= -15.0)
                if isReset {
                    step1 = "Reset! (\(longTag))"
                } else if delta7 > 0 {
                    step1 = "-\(compactPct(delta7)) (\(longTag))"
                } else {
                    step1 = "+\(compactPct(abs(delta7))) (\(longTag))"
                }
            } else {
                continue
            }

            let step2: String?
            let step3: String?
            if let r5 = rem5, let r7 = rem7 {
                step2 = "còn \(compactPct(r5)) (5h)"
                step3 = "còn \(compactPct(r7)) (\(longTag))"
            } else if let r5 = rem5 {
                step2 = "còn \(compactPct(r5)) (5h)"
                step3 = nil
            } else if let r7 = rem7 {
                step2 = "còn \(compactPct(r7)) (\(longTag))"
                step3 = nil
            } else {
                step2 = nil
                step3 = nil
            }

            latestEvent = TickerEvent(
                provider: provider,
                step1Text: step1,
                step2Text: step2,
                step3Text: step3
            )
        }

        if let ev = latestEvent {
            playTicker(ev)
        }
    }

    private func renderTickerPill(provider: TickerProvider, text: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrText.size()

        let pillHeight: CGFloat = 20
        let leftPad: CGFloat = 8
        let iconSize: CGFloat = 15
        let gap: CGFloat = 5
        let rightPad: CGFloat = 9
        let pillWidth = ceil(leftPad + iconSize + gap + textSize.width + rightPad)

        let icon = providerIcon(for: provider)
        let img = NSImage(size: NSSize(width: pillWidth, height: pillHeight), flipped: false) { rect in
            let insetRect = rect.insetBy(dx: 0.25, dy: 0.25)
            let path = NSBezierPath(roundedRect: insetRect, xRadius: 10, yRadius: 10)
            NSColor(white: 0.08, alpha: 0.82).setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.14).setStroke()
            path.lineWidth = 0.5
            path.stroke()

            if let icon {
                let iconRect = NSRect(
                    x: leftPad,
                    y: (pillHeight - iconSize) / 2.0,
                    width: iconSize,
                    height: iconSize
                )
                icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            let textPoint = NSPoint(
                x: leftPad + iconSize + gap,
                y: (pillHeight - textSize.height) / 2.0 + 0.5
            )
            attrText.draw(at: textPoint)
            return true
        }
        img.isTemplate = false
        return img
    }

    private func setMenuBarTickerFrame(provider: TickerProvider, text: String) {
        guard let b = item.button else { return }
        b.image = renderTickerPill(provider: provider, text: text)
        b.imagePosition = .imageOnly
        b.title = ""
        b.attributedTitle = NSAttributedString(string: "")
    }

    private func playTicker(_ event: TickerEvent) {
        tickerWorkItems.forEach { $0.cancel() }
        tickerWorkItems.removeAll()

        // Step 1 (0.0s -> 3.0s): delta or Reset
        setMenuBarTickerFrame(provider: event.provider, text: event.step1Text)
        var nextDelay: TimeInterval = 3.0

        // Step 2 (3.0s -> 6.0s): remaining 5h (or 1w if only 1w exists)
        if let s2 = event.step2Text {
            let w2 = DispatchWorkItem { [weak self] in
                self?.setMenuBarTickerFrame(provider: event.provider, text: s2)
            }
            tickerWorkItems.append(w2)
            DispatchQueue.main.asyncAfter(deadline: .now() + nextDelay, execute: w2)
            nextDelay += 3.0
        }

        // Step 3 (6.0s -> 9.0s): remaining 1w (only when both 5h and 1w exist)
        if let s3 = event.step3Text {
            let w3 = DispatchWorkItem { [weak self] in
                self?.setMenuBarTickerFrame(provider: event.provider, text: s3)
            }
            tickerWorkItems.append(w3)
            DispatchQueue.main.asyncAfter(deadline: .now() + nextDelay, execute: w3)
            nextDelay += 3.0
        }

        // Return to idle stopwatch after all steps (6.0s or 9.0s)
        let wEnd = DispatchWorkItem { [weak self] in
            self?.renderIdle()
            self?.tickerWorkItems.removeAll()
        }
        tickerWorkItems.append(wEnd)
        DispatchQueue.main.asyncAfter(deadline: .now() + nextDelay, execute: wEnd)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
