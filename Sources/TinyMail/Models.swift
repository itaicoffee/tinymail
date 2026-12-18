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
    var unread: Bool       // the only part of a message that changes; see Gmail.recent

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

/// The widget's height is how many emails it shows: rows have a fixed height, the window snaps to whole
/// rows when resized, and the store fetches as many as fit (plus a few spare, so archiving one slides the
/// next up straight away).
enum WidgetMetrics {
    /// Top and bottom margin around the rows. It's also where you grab the borderless window to move it.
    static let inset: CGFloat = 8
    static let minRows = 2
    /// Horizontal gap between a row's highlight and the window edge.
    static let rowInset: CGFloat = 4
    /// The window's corner radius. Shapes nested inside it use `concentric(_:)`, so their corners run
    /// parallel to the window's instead of looking pinched (or bloated) next to it.
    static let cornerRadius: CGFloat = 16

    /// The radius for a shape inset `inset` points from the window edge.
    static func concentric(_ inset: CGFloat) -> CGFloat { max(4, cornerRadius - inset) }

    static func rowHeight(snippets: Bool) -> CGFloat { snippets ? 58 : 42 }

    static func rows(fitting height: CGFloat, snippets: Bool) -> Int {
        max(1, Int((height - 2 * inset + 0.5) / rowHeight(snippets: snippets)))
    }

    static func height(rows: Int, snippets: Bool) -> CGFloat {
        2 * inset + CGFloat(max(minRows, rows)) * rowHeight(snippets: snippets)
    }

    /// The nearest height that holds a whole number of rows.
    static func snap(height: CGFloat, snippets: Bool) -> CGFloat {
        let n = Int(((height - 2 * inset) / rowHeight(snippets: snippets)).rounded())
        return Self.height(rows: n, snippets: snippets)
    }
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
    @Published var unreadOnly: Bool { didSet { d.set(unreadOnly, forKey: "unreadOnly") } }
    @Published var placement: WindowPlacement { didSet { d.set(placement.rawValue, forKey: "placement") } }
    @Published var showSnippets: Bool { didSet { d.set(showSnippets, forKey: "showSnippets") } }
    @Published var widgetVisible: Bool { didSet { d.set(widgetVisible, forKey: "widgetVisible") } }
    @Published var previewOnHover: Bool { didSet { d.set(previewOnHover, forKey: "previewOnHover") } }
    @Published var previewRemoteImages: Bool { didSet { d.set(previewRemoteImages, forKey: "previewRemoteImages") } }

    private init() {
        clientID = d.string(forKey: "clientID") ?? ""
        accounts = (d.data(forKey: "accounts")).flatMap { try? JSONDecoder().decode([Account].self, from: $0) } ?? []
        unreadOnly = d.bool(forKey: "unreadOnly")
        placement = WindowPlacement(rawValue: d.string(forKey: "placement") ?? "") ?? .desktop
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
