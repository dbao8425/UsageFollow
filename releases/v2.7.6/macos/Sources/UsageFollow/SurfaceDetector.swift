import AppKit
import Foundation

/// Event-driven Surface Detector (macOS).
/// Called on-demand ONLY when a usage delta is detected — zero background polling.
enum SurfaceDetector {
    @MainActor
    static func detectSurface(for provider: String) -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return defaultSurface(for: provider)
        }

        let bundleId = (app.bundleIdentifier ?? "").lowercased()
        let appName = (app.localizedName ?? "").lowercased()

        if bundleId.contains("claudefordesktop") || appName.contains("claude") {
            return "Desktop App (Claude)"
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
        default: return "Unknown"
        }
    }
}
