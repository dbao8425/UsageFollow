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
    var shortTag5h: String = "5h"
    var longTag: String = "1w"
}

private struct TickerEvent {
    let provider: TickerProvider
    let step1Text: String
    let step2Text: String?
    let step3Text: String?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let db = UsageDatabase.shared
    lazy var claudeService = UsageService(db: db)
    lazy var agyService = AntigravityService(db: db)
    lazy var geminiService = GeminiService(db: db)
    lazy var aiStudioService = AiStudioService(db: db)
    lazy var chatgptService = ChatGptService(db: db)
    lazy var webAiService = WebAiService(db: db)
    lazy var updaterService = UpdaterService(db: db)
    lazy var syncService = SyncService(db: db)
    lazy var notificationService = NotificationService(db: db)
    let ingestServer = IngestServer()

    var item: NSStatusItem!
    let controlCenter = ControlCenterPanelController()
    var cancel = Set<AnyCancellable>()

    private var lastSnapshots: [String: ProviderUsageSnapshot] = [:]
    private var tickerWorkItems: [DispatchWorkItem] = []
    private var iconCache: [TickerProvider: NSImage] = [:]

    lazy var login = LoginWindowController { [weak self] key in
        self?.controlCenter.close()
        self?.claudeService.addAccount(label: "Claude Web", rawKey: key)
    }

    private var lifecycleActivity: NSObjectProtocol?

    /// Menu-bar agent with no windows is a candidate for macOS Automatic/Sudden Termination
    /// (especially around sleep). Opt out explicitly and keep the process "in use".
    private func preventSystemTermination() {
        ProcessInfo.processInfo.disableAutomaticTermination("Usage Follow menu bar agent")
        ProcessInfo.processInfo.disableSuddenTermination()
        lifecycleActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Usage Follow tracks AI quota in the background"
        )
    }

    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            DiagLog.log("willSleep")
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DiagLog.log("didWake")
            Task { @MainActor [weak self] in await self?.handleWake() }
        }
    }

    /// After wake: rebuild the local listener, then refresh providers once the network is back.
    private func handleWake() async {
        ingestServer.restart()
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        DiagLog.log("post-wake refresh (ingest listening=\(ingestServer.isListening))")
        claudeService.refresh()
        agyService.refresh()
        geminiService.refresh()
        aiStudioService.refresh()
        chatgptService.refresh()
        webAiService.refresh()
        syncService.start()
        if !ingestServer.isListening { ingestServer.restart() }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        DiagLog.log("launch v\(UpdaterService.currentVersion)")
        SurfaceDetector.startTracking()
        preventSystemTermination()
        observeSleepWake()
        installMainMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        controlCenter.onVisibilityChanged = { [weak self] visible in
            self?.syncService.setPopoverVisible(visible)
        }
        controlCenter.setRootView(
            ControlCenterRootView(
                claudeService: claudeService,
                agyService: agyService,
                geminiService: geminiService,
                aiStudioService: aiStudioService,
                chatgptService: chatgptService,
                webAiService: webAiService,
                ingestServer: ingestServer,
                updaterService: updaterService,
                syncService: syncService,
                notificationService: notificationService,
                db: db,
                onLogin: { [weak self] in
                    self?.controlCenter.close()
                    self?.login.show()
                },
                onClosePanel: { [weak self] in
                    self?.controlCenter.close()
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
            agyService: agyService,
            chatgptService: chatgptService,
            aiStudioService: aiStudioService,
            webAiService: webAiService
        )
        claudeService.start()
        agyService.start()
        geminiService.refresh()
        aiStudioService.start()
        chatgptService.start()
        updaterService.start()
        syncService.start()
        notificationService.requestAuthorizationIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagLog.logSync("willTerminate")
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
        controlCenter.toggle(relativeTo: b)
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
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 16, height: 16)
            // ChatGPT logo is monochrome black -> template adapts automatically to dark/light menu bars.
            // Claude, Antigravity, and Gemini keep their official full-color artwork.
            img.isTemplate = (provider == .chatgpt)
            iconCache[provider] = img
            return img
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

    private func currentTracks() -> [(key: String, provider: TickerProvider, snapshot: ProviderUsageSnapshot)] {
        var tracks: [(String, TickerProvider, ProviderUsageSnapshot)] = []

        // 1. Claude
        let enabledClaude = claudeService.accounts.filter(\.enabled)
        let c5 = enabledClaude.compactMap { $0.usage?.five_hour?.percent }.max()
        let c7 = enabledClaude.compactMap { $0.usage?.seven_day?.percent }.max()
        tracks.append(("claude", .claude, ProviderUsageSnapshot(used5h: c5, used7d: c7)))

        // 2. Antigravity — track each quota group independently so Gemini Models & Claude/GPT never mask each other
        if agyService.connected {
            if !agyService.quotaGroups.isEmpty {
                for grp in agyService.quotaGroups {
                    let lowerName = grp.name.lowercased()
                    let isClaudeGroup = lowerName.contains("claude") || lowerName.contains("gpt")
                    let key = isClaudeGroup ? "antigravity_claude" : "antigravity_gemini"
                    let prefix = isClaudeGroup ? "Claude" : "Gemini"
                    let w5 = grp.windows.first(where: { $0.label.lowercased().contains("5h") })?.usedPercent
                    let w7 = grp.windows.first(where: { $0.label.lowercased().contains("week") })?.usedPercent
                    tracks.append((
                        key,
                        .antigravity,
                        ProviderUsageSnapshot(
                            used5h: w5,
                            used7d: w7,
                            shortTag5h: "\(prefix) 5h",
                            longTag: "\(prefix) 1w"
                        )
                    ))
                }
            } else {
                tracks.append(("antigravity", .antigravity, ProviderUsageSnapshot(used5h: agyService.maxUsedPercent, used7d: nil)))
            }
        }

        // 3. Gemini
        let enabledGemini = geminiService.accounts.filter(\.enabled)
        let g5 = enabledGemini.compactMap(\.fiveHourPercent).max()
        let g7 = enabledGemini.compactMap(\.sevenDayPercent).max()
        tracks.append(("gemini", .gemini, ProviderUsageSnapshot(used5h: g5, used7d: g7)))

        // 4. ChatGPT
        if chatgptService.signedIn {
            let u5 = chatgptService.fiveHourWindow?.usedPercent
            let uLong = chatgptService.longWindow?.usedPercent
            let tag = chatgptService.longWindowShortTag
            tracks.append(("chatgpt", .chatgpt, ProviderUsageSnapshot(used5h: u5, used7d: uLong, shortTag5h: "5h", longTag: tag)))
        }

        return tracks
    }

    private func checkUsageChangesAndAnimate() {
        var latestEvent: TickerEvent?

        for (trackKey, provider, cur) in currentTracks() {
            guard cur.used5h != nil || cur.used7d != nil else { continue }

            guard var prev = lastSnapshots[trackKey] else {
                // First observation establishes baseline only (never fire on startup hydration)
                lastSnapshots[trackKey] = cur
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
            prev.shortTag5h = cur.shortTag5h
            prev.longTag = cur.longTag
            lastSnapshots[trackKey] = prev

            guard d5 != nil || d7 != nil else { continue }

            let tag5h = prev.shortTag5h
            let longTag = prev.longTag
            let rem5 = prev.used5h.map { max(0.0, min(100.0, 100.0 - $0)) }
            let rem7 = prev.used7d.map { max(0.0, min(100.0, 100.0 - $0)) }

            let step1: String
            if let delta5 = d5, let new5 = cur.used5h {
                let isReset = (new5 <= 0.05 && delta5 < 0) || (delta5 <= -15.0)
                if isReset {
                    step1 = "Reset! (\(tag5h))"
                } else if delta5 > 0 {
                    step1 = "-\(compactPct(delta5)) (\(tag5h))"
                } else {
                    step1 = "+\(compactPct(abs(delta5))) (\(tag5h))"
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
                step2 = "còn \(compactPct(r5)) (\(tag5h))"
                step3 = "còn \(compactPct(r7)) (\(longTag))"
            } else if let r5 = rem5 {
                step2 = "còn \(compactPct(r5)) (\(tag5h))"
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

    private func setMenuBarTickerFrame(provider: TickerProvider, text: String) {
        guard let b = item.button else { return }
        b.image = providerIcon(for: provider)
        b.imagePosition = .imageLeading
        b.attributedTitle = NSAttributedString(string: " " + text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        ])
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
