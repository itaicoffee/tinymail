import Foundation
import SwiftUI

struct Account: Codable, Identifiable, Hashable {
    var email: String
    var colorIndex: Int
    var id: String { email }

    var color: Color { Palette.color(colorIndex) }
}

enum Palette {
    static let colors: [Color] = [
        Color(red: 0.26, green: 0.52, blue: 0.96), // blue
        Color(red: 0.92, green: 0.34, blue: 0.30), // red
        Color(red: 0.20, green: 0.66, blue: 0.40), // green
        Color(red: 0.98, green: 0.67, blue: 0.15), // amber
        Color(red: 0.62, green: 0.38, blue: 0.92), // purple
        Color(red: 0.10, green: 0.70, blue: 0.75), // teal
        Color(red: 0.93, green: 0.40, blue: 0.70), // pink
    ]
    static func color(_ i: Int) -> Color { colors[((i % colors.count) + colors.count) % colors.count] }
}

struct MailItem: Identifiable, Hashable {
    let id: String          // Gmail message id
    let threadId: String
    let accountEmail: String
    let from: String
    var fromAddress: String = ""
    let subject: String
    let snippet: String
    let date: Date
    let unread: Bool

    var gmailURL: URL {
        var c = URLComponents(string: "https://mail.google.com/mail/u/")!
        c.queryItems = [URLQueryItem(name: "authuser", value: accountEmail)]
        c.fragment = "all/\(threadId)"
        return c.url!
    }
}

enum AccountStatus: Equatable {
    case ok
    case loading
    case needsReauth
    case error(String)
}

enum LayoutMode: String, CaseIterable, Identifiable {
    case combined, byAccount
    var id: String { rawValue }
    var label: String { self == .combined ? "Combined" : "By account" }
}

enum WindowPlacement: String, CaseIterable, Identifiable {
    case desktop, floating
    var id: String { rawValue }
    var label: String { self == .desktop ? "On desktop (behind windows)" : "Floating (above windows)" }
}

/// User preferences, persisted in UserDefaults.
final class Prefs: ObservableObject {
    static let shared = Prefs()
    // Demo mode keeps its own settings so fake accounts never touch the real ones.
    private let d = ProcessInfo.processInfo.environment["TINYMAIL_DEMO"] == "1"
        ? UserDefaults(suiteName: "com.itaihs.tinymail.demo")!
        : UserDefaults.standard

    @Published var clientID: String { didSet { d.set(clientID, forKey: "clientID") } }
    var trimmedClientID: String { clientID.trimmingCharacters(in: .whitespacesAndNewlines) }
    @Published var accounts: [Account] { didSet { save(accounts, "accounts") } }
    @Published var count: Int { didSet { d.set(count, forKey: "count") } }
    @Published var unreadOnly: Bool { didSet { d.set(unreadOnly, forKey: "unreadOnly") } }
    @Published var layout: LayoutMode { didSet { d.set(layout.rawValue, forKey: "layout") } }
    @Published var placement: WindowPlacement { didSet { d.set(placement.rawValue, forKey: "placement") } }
    @Published var refreshSeconds: Int { didSet { d.set(refreshSeconds, forKey: "refreshSeconds") } }
    @Published var showSnippets: Bool { didSet { d.set(showSnippets, forKey: "showSnippets") } }
    @Published var widgetVisible: Bool { didSet { d.set(widgetVisible, forKey: "widgetVisible") } }
    @Published var previewOnHover: Bool { didSet { d.set(previewOnHover, forKey: "previewOnHover") } }
    @Published var previewRemoteImages: Bool { didSet { d.set(previewRemoteImages, forKey: "previewRemoteImages") } }

    private init() {
        clientID = d.string(forKey: "clientID") ?? ""
        accounts = (d.data(forKey: "accounts")).flatMap { try? JSONDecoder().decode([Account].self, from: $0) } ?? []
        count = d.object(forKey: "count") as? Int ?? 10
        unreadOnly = d.bool(forKey: "unreadOnly")
        layout = LayoutMode(rawValue: d.string(forKey: "layout") ?? "") ?? .combined
        placement = WindowPlacement(rawValue: d.string(forKey: "placement") ?? "") ?? .desktop
        refreshSeconds = d.object(forKey: "refreshSeconds") as? Int ?? 60
        showSnippets = d.object(forKey: "showSnippets") as? Bool ?? true
        widgetVisible = d.object(forKey: "widgetVisible") as? Bool ?? true
        previewOnHover = d.object(forKey: "previewOnHover") as? Bool ?? true
        previewRemoteImages = d.bool(forKey: "previewRemoteImages")
    }

    private func save<T: Encodable>(_ v: T, _ key: String) {
        if let data = try? JSONEncoder().encode(v) { d.set(data, forKey: key) }
    }

    var clientSecret: String {
        get { Keychain.get("__client_secret__") ?? "" }
        set { newValue.isEmpty ? Keychain.delete("__client_secret__") : Keychain.set(newValue, for: "__client_secret__") }
    }

    var nextColorIndex: Int {
        let used = Set(accounts.map(\.colorIndex))
        return (0..<Palette.colors.count).first { !used.contains($0) } ?? accounts.count
    }
}
