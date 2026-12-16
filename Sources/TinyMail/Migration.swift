import Foundation

/// One-time import of settings and tokens from the app's old name (GWidget, `com.local.gwidget`).
/// Runs before anything reads Prefs; does nothing once there are settings under the new name.
enum LegacyMigration {
    private static let oldDomain = "com.local.gwidget"

    static func run() {
        let new = UserDefaults.standard
        guard new.object(forKey: "accounts") == nil,
              let old = UserDefaults.standard.persistentDomain(forName: oldDomain),
              !old.isEmpty else { return }

        for (key, value) in old where !key.hasPrefix("NS") || key.hasPrefix("NSWindow Frame") {
            let key = key.replacingOccurrences(of: "GWidgetFrame", with: "TinyMailFrame")
            new.set(value, forKey: key)
        }

        var keys = ["__client_secret__"]
        if let data = old["accounts"] as? Data,
           let accounts = try? JSONDecoder().decode([Account].self, from: data) {
            keys += accounts.map(\.email)
        }
        for key in keys {
            if let value = Keychain.get(key, service: oldDomain) { Keychain.set(value, for: key) }
        }
    }
}
