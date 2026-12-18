import AppKit
import SwiftUI

struct WidgetView: View {
    @ObservedObject var store = MailStore.shared
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var nav = KeyboardNav.shared
    var openSettings: () -> Void
    @State private var hovering = false
    /// Mail that arrived while the widget was already showing, lit up briefly so a glance catches it.
    @State private var fresh: Set<String> = []
    /// The newest date seen so far; anything later is new mail rather than older mail loading in.
    @State private var newest: Date?

    private var windowShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: WidgetMetrics.cornerRadius, style: .continuous)
    }

    /// No header or footer: the menu bar has the unread count, Refresh and Settings, and polling is
    /// cheap enough that there's nothing to refresh by hand. The widget is just the mail.
    var body: some View {
        content
            .overlay(alignment: .bottom) { toastView }
            .overlay { if nav.showHelp { helpView } }
            .overlay(alignment: .bottomTrailing) {
                ResizeGrip().frame(width: 16, height: 16).padding(3)
                    .opacity(hovering ? 1 : 0)
            }
            // Whatever isn't a row (the margins, the gaps) moves the window; right-click it for the app menu.
            .background(dragArea)
            .background(VisualEffect().ignoresSafeArea())
            .clipShape(windowShape)
            .overlay(windowShape
                .strokeBorder(nav.focused ? Color.accentColor.opacity(0.7) : .white.opacity(0.12), lineWidth: nav.focused ? 1.5 : 1))
            .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
            .animation(.snappy, value: store.toast)
            .animation(.easeOut(duration: 0.15), value: nav.showHelp)
    }

    private var dragArea: WindowDragArea {
        WindowDragArea(menu: [
            ("Refresh", { Task { await MailStore.shared.refreshAll(force: true) } }),
            ("Settings…", openSettings),
            ("Hide Widget", { Prefs.shared.widgetVisible = false }),
        ])
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if prefs.accounts.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                Text("No Gmail accounts yet").font(.callout)
                Button("Open Settings", action: openSettings)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(spacing: 0) {
                // The height decides how many rows show at once; the rest are a scroll away.
                GeometryReader { geo in
                    let n = WidgetMetrics.rows(fitting: geo.size.height, snippets: prefs.showSnippets)
                    rows(height: geo.size.height)
                        .onAppear { store.setCapacity(n) }
                        .onChange(of: n) { _, v in store.setCapacity(v) }
                }
                problems
            }
        }
    }

    private func rows(height: CGFloat) -> some View {
        let items = Array(store.visibleItems)
        let tagAccounts = prefs.accounts.count > 1
        return TimelineView(.periodic(from: .now, by: 30)) { ctx in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            MailRow(item: item,
                                    color: tagAccounts ? prefs.accounts.first { $0.email == item.accountEmail }?.color : nil,
                                    showSnippet: prefs.showSnippets,
                                    selected: nav.focused && nav.selected == item.id,
                                    fresh: fresh.contains(item.id),
                                    now: ctx.date,
                                    onAction: { action in
                                        PreviewController.shared.hide()
                                        withAnimation(.snappy) { store.perform(action, on: item) }
                                    })
                            .id(item.id)
                            .transition(.asymmetric(insertion: .opacity, removal: .move(edge: .trailing).combined(with: .opacity)))
                            // Reaching the bottom loads the next page of older mail.
                            .onAppear { if item.id == items.last?.id { store.loadMore() } }
                        }
                        if items.isEmpty { placeholder }
                    }
                    .padding(.vertical, WidgetMetrics.inset)
                    .frame(minHeight: height, alignment: .top)
                    // Inside the scroll view, or it would swallow the clicks that move the window.
                    .background(dragArea)
                    .animation(.snappy, value: items.map(\.id))
                }
                .scrollIndicators(.automatic)
                // The margins fade, so the next row never peeks in under the last whole one, and rows
                // scrolling past dissolve into the glass instead of being sliced off at the edge.
                .mask(edgeFade)
                .onChange(of: items.map(\.id), initial: true) { _, _ in noteArrivals(items) }
                .onChange(of: nav.selected) { _, id in
                    guard let id, nav.focused else { return }
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) }
                }
            }
        }
    }

    private var edgeFade: some View {
        let edge = WidgetMetrics.inset
        return VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: edge)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: edge)
        }
    }

    /// New mail is whatever is newer than anything shown before. Older mail paging in, or an undo putting
    /// a row back, isn't new, and the first load lights nothing up.
    private func noteArrivals(_ items: [MailItem]) {
        guard let latest = items.map(\.date).max() else { return }
        let before = newest
        newest = max(before ?? latest, latest)
        guard let before else { return }
        let arrived = Set(items.filter { $0.date > before }.map(\.id))
        guard !arrived.isEmpty else { return }
        fresh.formUnion(arrived)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(.easeOut(duration: 1.2)) { fresh.subtract(arrived) }
        }
    }

    @ViewBuilder private var placeholder: some View {
        Group {
            if store.status.values.contains(.loading) {
                ProgressView().controlSize(.small)
            } else if store.status.values.allSatisfy({ $0 == .ok }) {
                Text(prefs.unreadOnly ? "No unread mail 🎉" : "Inbox is empty")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 20)
    }

    /// Only shown when something needs attention; a healthy widget has no status line at all.
    @ViewBuilder private var problems: some View {
        let lines: [(Account, String, String, Color)] = prefs.accounts.compactMap { a in
            switch store.status[a.email] {
            case .needsReauth: return (a, "Sign-in expired. Re-add it in Settings.", "exclamationmark.triangle.fill", .orange)
            case .error(let msg): return (a, msg, "exclamationmark.circle", .secondary)
            default: return nil
            }
        }
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.0.email) { a, text, icon, color in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: icon).foregroundStyle(color)
                        Text(prefs.accounts.count > 1 ? "\(a.email): \(text)" : text).lineLimit(1)
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.bottom, 10)
        }
    }

    // MARK: Keyboard help

    private var helpView: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Keys").font(.headline).padding(.bottom, 3)
            ForEach(KeyboardNav.help, id: \.keys) { k in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(k.keys).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .frame(width: 82, alignment: .leading)
                    Text(k.what).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .transition(.opacity)
        .onTapGesture { nav.showHelp = false }
    }

    // MARK: Toast

    private static let toastInset: CGFloat = 8
    private var toastShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: WidgetMetrics.concentric(Self.toastInset), style: .continuous)
    }

    @ViewBuilder private var toastView: some View {
        if let t = store.toast {
            HStack(spacing: 10) {
                Text(t.message).font(.callout).lineLimit(3)
                Spacer(minLength: 4)
                if let undo = t.undo {
                    Button("Undo") { withAnimation(.snappy) { undo() } }
                        .buttonStyle(.borderless).font(.callout.bold())
                }
                Button { store.dismissToast() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(toastShape.fill(.regularMaterial))
            .overlay(toastShape.strokeBorder(.white.opacity(0.1)))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
            .padding(Self.toastInset)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(t.id)
        }
    }
}

struct MailRow: View {
    let item: MailItem
    /// The account's colour, or nil when there's only one account and so nothing to tell apart.
    let color: Color?
    let showSnippet: Bool
    let selected: Bool
    /// Just arrived: a soft accent wash that fades out on its own.
    var fresh = false
    let now: Date
    let onAction: (MailStore.Action) -> Void
    @State private var hover = false

    /// Unread is said once, the way Gmail says it: in bold. Everything else looks the same either way.
    private var weight: Font.Weight { item.unread ? .bold : .regular }

    var body: some View {
        Button { NSWorkspace.shared.open(item.gmailURL) } label: {
            HStack(alignment: .top, spacing: 9) {
                if let color {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 3)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.from)
                            .font(.system(size: 12.5, weight: weight))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(Self.timeText(item.date, now: now))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .opacity(hover ? 0 : 1)
                    }
                    Text(item.subject)
                        .font(.system(size: 12, weight: weight))
                        .lineLimit(1)
                    if showSnippet {
                        Text(item.snippet.isEmpty ? " " : item.snippet)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: WidgetMetrics.rowHeight(snippets: showSnippet))
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(Color.accentColor.opacity(selected ? 0.6 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if hover {
                RowActions(item: item, onAction: onAction)
                    .padding(.top, 4).padding(.trailing, 6)
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)))
            }
        }
        .padding(.horizontal, WidgetMetrics.rowInset)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hover = h }
            if h { KeyboardNav.shared.hovered(item); PreviewController.shared.hoverBegan(item) } else { PreviewController.shared.hoverEnded(item) }
        }
        .onDisappear { if hover { PreviewController.shared.hoverEnded(item) } }
        .contextMenu {
            Button("Open in Gmail") { NSWorkspace.shared.open(item.gmailURL) }
            Button("Archive") { onAction(.archive) }
            Button("Archive all from \(item.fromAddress)") { onAction(.archiveAll) }
            Button("Unsubscribe (archive + tag)") { onAction(.unsubscribe) }
            Button("Nuke \(item.fromAddress)") { onAction(.nuke) }
            Divider()
            Text(item.accountEmail)
        }
        .help("\(item.accountEmail)\n\(item.subject)")
    }

    /// Concentric with the window: its corners sit `rowInset` in from the window's.
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: WidgetMetrics.concentric(WidgetMetrics.rowInset), style: .continuous)
    }

    private var fill: Color {
        if selected { return .accentColor.opacity(0.22) }
        if hover { return .primary.opacity(0.08) }
        if fresh { return .accentColor.opacity(0.14) }
        return .clear
    }

    static func timeLabel(_ d: Date, now: Date) -> String {
        let s = now.timeIntervalSince(d)
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return d.formatted(date: .omitted, time: .shortened) }
        if s < 6 * 86400 { return d.formatted(.dateTime.weekday(.abbreviated)) }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }

    /// `timeLabel`, with a clock time's AM/PM set small: the digits are what you read, the period just
    /// disambiguates. Uses the formatter's own field markup, so 24-hour locales (no period) are untouched.
    static func timeText(_ d: Date, now: Date) -> AttributedString {
        guard now.timeIntervalSince(d) >= 3600, Calendar.current.isDate(d, inSameDayAs: now) else {
            return AttributedString(timeLabel(d, now: now))
        }
        var s = d.formatted(.dateTime.hour().minute().attributed)
        for run in s.runs where run.foundation.dateField == .amPM {
            s[run.range].font = .system(size: 8.5, weight: .semibold)
        }
        return s
    }
}

/// The hover actions, as one floating pill rather than a row of separately boxed buttons.
struct RowActions: View {
    let item: MailItem
    let onAction: (MailStore.Action) -> Void
    @State private var holding = false
    @State private var fired = false

    var body: some View {
        HStack(spacing: 0) {
            if holding {
                // While Archive is held the pill becomes its label, growing leftward from the button.
                Text(fired ? "archiving…" : "all from \(item.fromAddress)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 170)
                    .padding(.leading, 8).padding(.trailing, 2)
                    .fixedSize()
                    .transition(.opacity)
            } else {
                Group {
                    PillButton(icon: "flame", tint: .red,
                               help: "Nuke: trash this and send all future mail from \(item.fromAddress) to Trash") { onAction(.nuke) }
                    separator
                    PillButton(icon: "bell.slash",
                               help: "Unsubscribe: archive and tag “\(MailStore.unsubscribeLabel)”") { onAction(.unsubscribe) }
                    separator
                }
                .transition(.opacity)
            }
            HoldButton(icon: "archivebox", holdIcon: "archivebox.fill",
                       help: "Archive · hold to archive everything from \(item.fromAddress)",
                       tap: { onAction(.archive) }, hold: { onAction(.archiveAll) },
                       showLabel: $holding, fired: $fired)
        }
        .padding(.horizontal, 2)
        .animation(.snappy(duration: 0.2), value: holding)
        .frame(height: RowActions.height)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(holding ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
    }

    static let height: CGFloat = 24
    static let buttonWidth: CGFloat = 26

    private var separator: some View {
        Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 12)
    }
}

private struct PillButton: View {
    let icon: String
    var tint: Color = .primary
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: RowActions.buttonWidth, height: RowActions.height - 4)
                .background(Capsule().fill(Color.primary.opacity(hover ? 0.1 : 0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
        .help(help)
    }
}

/// A row-action button that does one thing on click and another on a long press. While held, a ring
/// closes around it and a label says what letting go will do; it fires (with a haptic tick) once full.
struct HoldButton: View {
    let icon: String
    let holdIcon: String
    let help: String
    let tap: () -> Void
    let hold: () -> Void

    static let duration: Double = 0.6

    /// Owned by the pill around this button, which swaps its other buttons for a label saying what
    /// letting go will do.
    @Binding var showLabel: Bool
    @Binding var fired: Bool
    @State private var pressing = false
    @State private var progress: CGFloat = 0
    @State private var hover = false
    @State private var timer: Task<Void, Never>?

    var body: some View {
        button.animation(.easeOut(duration: 0.1), value: pressing)
    }

    /// Sits in the `RowActions` pill, so no box of its own. Holding draws a ring around the icon that
    /// closes as the hold completes.
    private var button: some View {
        ZStack {
            Capsule().fill(Color.primary.opacity(hover && !pressing ? 0.1 : 0))
            Circle().stroke(Color.primary.opacity(pressing ? 0.15 : 0), lineWidth: 1.5)
                .frame(width: 18, height: 18)
            Circle().trim(from: 0, to: progress)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 18, height: 18)
            Image(systemName: fired ? holdIcon : icon)
                .font(.system(size: fired ? 9.5 : 11, weight: .semibold))
                .foregroundStyle(fired ? Color.accentColor : .primary)
        }
        .frame(width: RowActions.buttonWidth, height: RowActions.height - 4)
        .scaleEffect(pressing ? 0.9 : 1)
        .contentShape(Capsule())
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !pressing { begin() } }
            .onEnded { v in end(inside: abs(v.translation.width) < 24 && abs(v.translation.height) < 22) })
        .help(help)
    }

    private func begin() {
        pressing = true
        fired = false
        timer = Task { @MainActor in
            // Grace period so a normal click doesn't flash the ring or the label.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            showLabel = true
            withAnimation(.linear(duration: Self.duration - 0.15)) { progress = 1 }
            try? await Task.sleep(for: .seconds(Self.duration - 0.15))
            guard !Task.isCancelled else { return }
            fired = true
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            hold()
        }
    }

    private func end(inside: Bool) {
        timer?.cancel()
        if !fired && inside { tap() }
        pressing = false
        showLabel = false
        fired = false
        withAnimation(.easeOut(duration: 0.15)) { progress = 0 }
    }
}

// MARK: - AppKit helpers

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Drag anywhere on this area to move the borderless window; right-click it for `menu`.
struct WindowDragArea: NSViewRepresentable {
    var menu: [(String, () -> Void)] = []

    final class DragView: NSView {
        var items: [(String, () -> Void)] = []
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func menu(for event: NSEvent) -> NSMenu? {
            guard !items.isEmpty else { return nil }
            let m = NSMenu()
            for (title, action) in items { m.addItem(ClosureMenuItem(title, action)) }
            return m
        }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ v: NSView, context: Context) { (v as? DragView)?.items = menu }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// Bottom-right grip that resizes the window while keeping its top-left corner fixed. Its height snaps
/// to whole rows, so the list never starts with a half-row cut off at the bottom.
struct ResizeGrip: NSViewRepresentable {
    final class GripView: NSView {
        private var startMouse: NSPoint = .zero
        private var startFrame: NSRect = .zero
        static let minWidth: CGFloat = 260

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.tertiaryLabelColor.setStroke()
            for i in 1...3 {
                let o = CGFloat(i) * 4
                let p = NSBezierPath()
                p.move(to: NSPoint(x: bounds.maxX - o, y: bounds.minY + 1))
                p.line(to: NSPoint(x: bounds.maxX - 1, y: bounds.minY + o))
                p.lineWidth = 1
                p.stroke()
            }
        }

        override func mouseDown(with event: NSEvent) {
            startMouse = NSEvent.mouseLocation
            startFrame = window?.frame ?? .zero
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window else { return }
            let now = NSEvent.mouseLocation
            let dx = now.x - startMouse.x
            let dy = now.y - startMouse.y // screen y grows upward
            let w = max(Self.minWidth, startFrame.width + dx)
            // Snaps to whole rows, so there's never a half-row or a gap at the bottom.
            let h = WidgetMetrics.snap(height: startFrame.height - dy, snippets: Prefs.shared.showSnippets)
            let top = startFrame.maxY
            window.setFrame(NSRect(x: startFrame.minX, y: top - h, width: w, height: h), display: true)
        }
    }
    func makeNSView(context: Context) -> NSView { GripView() }
    func updateNSView(_ v: NSView, context: Context) {}
}
