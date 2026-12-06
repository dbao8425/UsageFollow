import CryptoKit
import Foundation
import IOKit

/// Local AES-256-GCM encrypted secret store (`~/Library/Application Support/UsageFollow/secrets.enc`, mode `0600`).
/// Replaces macOS Keychain `SecItem*` APIs so ad-hoc signed builds and auto-updates never trigger
/// repeated macOS Keychain password prompts.
enum Keychain {
    private static let lock = NSLock()
    private static var loaded = false
    private static var cache: [String: String] = [:]

    private static let fileURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("UsageFollow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("secrets.enc")
    }()

    private static let symmetricKey: SymmetricKey = {
        let machineId = hardwarePlatformUUID() ?? "\(NSUserName())|\(NSHomeDirectory())"
        let seed = "\(machineId)|com.local.UsageFollow.secretstore.v1"
        let digest = SHA256.hash(data: Data(seed.utf8))
        return SymmetricKey(data: digest)
    }()

    private static func hardwarePlatformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            kIOPlatformUUIDKey as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else {
            return nil
        }
        let trimmed = prop.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let encrypted = try? Data(contentsOf: fileURL), !encrypted.isEmpty else {
            cache = [:]
            return
        }
        do {
            let box = try AES.GCM.SealedBox(combined: encrypted)
            let plain = try AES.GCM.open(box, using: symmetricKey)
            if let dict = try? JSONDecoder().decode([String: String].self, from: plain) {
                cache = dict
            }
        } catch {
            cache = [:]
        }
    }

    private static func saveLocked() {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        guard let plain = try? JSONEncoder().encode(cache),
              let sealed = try? AES.GCM.seal(plain, using: symmetricKey),
              let combined = sealed.combined else {
            return
        }

        let tmpURL = dir.appendingPathComponent("secrets.enc.tmp.\(UUID().uuidString)")
        if fm.createFile(atPath: tmpURL.path, contents: combined, attributes: [.posixPermissions: 0o600]) {
            _ = try? fm.replaceItemAt(fileURL, withItemAt: tmpURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    static func get(_ account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return cache[account]
    }

    static func set(_ value: String, for account: String) {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        cache[account] = value
        saveLocked()
    }

    static func delete(_ account: String) {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if cache.removeValue(forKey: account) != nil {
            saveLocked()
        }
    }
}
