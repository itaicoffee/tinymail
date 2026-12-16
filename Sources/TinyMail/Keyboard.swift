import AppKit
import Carbon.HIToolbox

/// Keyboard control of the widget (vim-style, Omarchy-inspired). Active while the widget is the key window.
@MainActor
final class KeyboardNav: ObservableObject {
    static let shared = KeyboardNav()

    /// MailItem.id of the selected row.
    @Published var selected: String?
    @Published private(set) var focused = false
    @Published var showHelp = false

    /// Set by the app delegate: give focus back to whatever app had it.
    var release: () -> Void = {}

    private let store = MailStore.shared
    private var lastKeyNav = Date.distantPast

    static let help: [(keys: String, what: String)] = [
        ("j k  ↓ ↑", "move"),
        ("g  G", "top / bottom"),
        ("l  →  space", "preview"),
        ("h  ←", "close preview"),
        ("⏎  o", "open in Gmail"),
        ("e", "archive"),
        ("E", "archive all from sender"),
        ("u", "unsubscribe (archive all from sender + tag)"),
        ("n", "nuke (trash all from sender + filter)"),
        ("z  ⌘Z", "undo"),
        ("r", "refresh"),
        ("?", "this help"),
        ("esc", "close / leave"),
        ("⌃⌥M", "focus widget (from anywhere)"),
    ]

    func setFocused(_ f: Bool) {
        focused = f
        if f, selectedItem == nil { selected = store.visibleItems.first?.id }
        if !f { showHelp = false }
    }

    /// Mouse hover selects too, so "hover + e" works. Ignored right after keyboard moves,
    /// since scrolling slides rows under a still cursor and would steal the selection.
    func hovered(_ item: MailItem) {
        guard Date().timeIntervalSince(lastKeyNav) > 0.4 else { return }
        selected = item.id
    }

    var selectedItem: MailItem? { store.visibleItems.first { $0.id == selected } }

    /// Returns true if the key was handled.
    func handle(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        let ch = e.charactersIgnoringModifiers ?? ""

        if mods == .command { // leave ⌘Q, ⌘W etc. to the menu
            if ch == "z" { undo(); return true }
            return false
        }
        guard mods.isEmpty else { return false }

        if showHelp {
            if e.keyCode == UInt16(kVK_Escape) || ch == "?" || ch == "q" { showHelp = false }
            return true
        }

        switch Int(e.keyCode) {
        case kVK_DownArrow: move(1); return true
        case kVK_UpArrow: move(-1); return true
        case kVK_RightArrow: preview(true); return true
        case kVK_LeftArrow: preview(false); return true
        case kVK_Return, kVK_ANSI_KeypadEnter: open(); return true
        case kVK_Space: preview(!PreviewController.shared.isShowing); return true
        case kVK_Escape:
            if PreviewController.shared.isShowing { PreviewController.shared.hide() }
            else if store.toast != nil { store.dismissToast() }
            else { release() }
            return true
        default: break
        }

        switch ch {
        case "j": move(1)
        case "k": move(-1)
        case "g": jump(toEnd: false)
        case "G": jump(toEnd: true)
        case "l": preview(true)
        case "h": preview(false)
        case "o": open()
        case "e": act(.archive)
        case "E": act(.archiveAll)
        case "u": act(.unsubscribe)
        case "n": act(.nuke)
        case "z": undo()
        case "r": Task { await store.refreshAll(force: true) }
        case "?": showHelp = true; PreviewController.shared.hide()
        default: return false
        }
        return true
    }

    // MARK: Actions

    private func move(_ delta: Int) {
        let items = store.visibleItems
        guard !items.isEmpty else { return }
        lastKeyNav = Date()
        let i = items.firstIndex { $0.id == selected }
        let next = i.map { min(max($0 + delta, 0), items.count - 1) } ?? (delta > 0 ? 0 : items.count - 1)
        select(items[next])
    }

    private func jump(toEnd: Bool) {
        let items = store.visibleItems
        guard let item = toEnd ? items.last : items.first else { return }
        lastKeyNav = Date()
        select(item)
    }

    private func select(_ item: MailItem) {
        selected = item.id
        if PreviewController.shared.isShowing { PreviewController.shared.showNow(item) }
    }

    private func preview(_ show: Bool) {
        if show, let item = selectedItem { PreviewController.shared.showNow(item) }
        else if !show { PreviewController.shared.hide() }
    }

    private func open() {
        guard let item = selectedItem else { return }
        NSWorkspace.shared.open(item.gmailURL)
    }

    private func act(_ action: MailStore.Action) {
        guard let item = selectedItem else { return }
        // Land on the next row that survives the action (bulk actions remove the sender's other rows too).
        let items = store.visibleItems
        let gone: (MailItem) -> Bool = {
            $0.threadId == item.threadId
                || (action.bySender && !item.fromAddress.isEmpty && $0.fromAddress == item.fromAddress
                    && $0.accountEmail == item.accountEmail)
        }
        let i = items.firstIndex { $0.id == item.id } ?? 0
        let next = items[(i + 1)...].first { !gone($0) } ?? items[..<i].last { !gone($0) }
        let wasPreviewing = PreviewController.shared.isShowing
        PreviewController.shared.hide()
        store.perform(action, on: item)
        selected = next?.id
        if wasPreviewing, let next { PreviewController.shared.showNow(next) }
    }

    private func undo() {
        store.toast?.undo?()
    }
}

/// A system-wide hotkey (Carbon; needs no Accessibility permission).
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    nonisolated(unsafe) private static var handlers: [UInt32: () -> Void] = [:]
    nonisolated(unsafe) private static var installed = false
    nonisolated(unsafe) private static var nextId: UInt32 = 1

    init(keyCode: Int, modifiers: Int, handler: @escaping () -> Void) {
        Self.installHandler()
        let id = Self.nextId
        Self.nextId += 1
        Self.handlers[id] = handler
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers),
                            EventHotKeyID(signature: OSType(0x4757_4454), id: id), // "GWDT"
                            GetApplicationEventTarget(), 0, &ref)
    }

    deinit { if let ref { UnregisterEventHotKey(ref) } }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { GlobalHotKey.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
