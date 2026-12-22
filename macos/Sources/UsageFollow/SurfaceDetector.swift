import AppKit
import Foundation

/// Event-driven Surface Detector (macOS).
/// Uses NSWorkspace.didActivateApplicationNotification (zero polling) so if the user
/// sent a prompt in Claude Desktop and switched to Word/Excel while waiting for a reply,
/// the quota jump is still attributed to Claude Desktop instead of MS Office plugin.
@MainActor
enum SurfaceDetector {
    private static var trackingStarted = false
    private static var lastClaudeDesktopActiveAt: Date?
    private static var lastOfficeActiveAt: Date?

    static func startTracking() {
        guard !trackingStarted else { return }
        trackingStarted = true
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            Task { @MainActor in
                if bid.contains("claudefordesktop") || name.contains("claude") {
                    lastClaudeDesktopActiveAt = Date()
                } else if microsoftOfficeSurface(bundleId: bid, appName: name, provider: "Claude") != nil {
                    lastOfficeActiveAt = Date()
                }
            }
        }
    }

    static func detectSurface(for provider: String) -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return defaultSurface(for: provider)
        }

        let bundleId = (app.bundleIdentifier ?? "").lowercased()
        let appName = (app.localizedName ?? "").lowercased()

        if bundleId.contains("claudefordesktop") || appName.contains("claude") {
            return "Desktop App (Claude)"
        }
        if let office = microsoftOfficeSurface(bundleId: bundleId, appName: appName, provider: provider) {
            // If user was just in Claude Desktop (< 20s ago) and switched to Word/Excel while
            // Claude Desktop was still generating, attribute to Claude Desktop instead of Office plugin.
            if provider == "Claude",
               let cdAt = lastClaudeDesktopActiveAt,
               Date().timeIntervalSince(cdAt) < 20 {
                return "Desktop App (Claude)"
            }
            return office
        }
        if bundleId.contains("antigravity") || appName.contains("antigravity") {
            return "Desktop App (Antigravity)"
        }
        if bundleId.contains("vscode")
            || bundleId.contains("cursor")
            || bundleId.contains("windsurf")
            || bundleId.contains("zed")
            || appName.contains("code")
            || appName.contains("cursor")
            || appName.contains("windsurf")
        {
            return "IDE (Antigravity)"
        }
        if bundleId == "com.apple.terminal"
            || bundleId.contains("iterm")
            || bundleId.contains("warp")
            || bundleId.contains("ghostty")
            || bundleId.contains("alacritty")
            || bundleId.contains("kitty")
            || bundleId.contains("wezterm")
            || appName.contains("terminal")
            || appName.contains("iterm")
        {
            return "CLI / Terminal"
        }

        if let browser = browserName(bundleId: bundleId, appName: appName) {
            return "Web (\(browser))"
        }

        return defaultSurface(for: provider)
    }

    private static func microsoftOfficeSurface(bundleId: String, appName: String, provider: String) -> String? {
        let suffix = provider == "Claude" ? " (Claude)" : ""
        if bundleId == "com.microsoft.word" || appName.contains("microsoft word") || appName == "word" {
            return "MS Word\(suffix)"
        }
        if bundleId == "com.microsoft.excel" || appName.contains("microsoft excel") || appName == "excel" {
            return "MS Excel\(suffix)"
        }
        if bundleId == "com.microsoft.powerpoint" || appName.contains("microsoft powerpoint") || appName == "powerpoint" {
            return "MS PowerPoint\(suffix)"
        }
        if bundleId == "com.microsoft.outlook" || appName.contains("microsoft outlook") || appName == "outlook" {
            return "MS Outlook\(suffix)"
        }
        return nil
    }

    private static func browserName(bundleId: String, appName: String) -> String? {
        if bundleId.contains("safari") || appName.contains("safari") { return "Safari" }
        if bundleId.contains("chrome") || appName.contains("chrome") { return "Chrome" }
        if bundleId.contains("thebrowser.browser") || appName == "arc" { return "Arc" }
        if bundleId.contains("brave") || appName.contains("brave") { return "Brave" }
        if bundleId.contains("edgemac") || appName.contains("edge") { return "Edge" }
        if bundleId.contains("firefox") || appName.contains("firefox") { return "Firefox" }
        if bundleId.contains("opera") || appName.contains("opera") { return "Opera" }
        if bundleId.contains("vivaldi") || appName.contains("vivaldi") { return "Vivaldi" }
        return nil
    }

    private static func defaultSurface(for provider: String) -> String {
        switch provider {
        case "Claude": return "Claude (Web/Desktop)"
        case "Antigravity": return "Antigravity IDE/App"
        case "Gemini": return "Gemini (Web/API)"
        case "AI Studio": return "Google AI Studio (Web/API)"
        default: return "Unknown"
        }
    }
}
