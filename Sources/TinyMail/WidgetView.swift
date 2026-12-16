import AppKit
import SwiftUI

struct WidgetView: View {
    @ObservedObject var store = MailStore.shared
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var nav = KeyboardNav.shared
    var openSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            content
                .overlay(alignment: .bottom) { toastView }
                .overlay { if nav.showHelp { helpView } }
            footer
        }
        .background(VisualEffect().ignoresSafeArea())
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(nav.focused ? Color.accentColor.opacity(0.7) : .white.opacity(0.12), lineWidth: nav.focused ? 1.5 : 1))
        .animation(.snappy, value: store.toast)
        .animation(.easeOut(duration: 0.15), value: nav.showHelp)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope.fill").foregroundStyle(.secondary)
            Text("Inbox").font(.headline)
            if store.unreadCount > 0 {
                Text("\(store.unreadCount)")
                    .font(.caption.bold().monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundStyle(.white)
            }
            Spacer()
            Button { Task { await store.refreshAll(force: true) } } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
                    .animation(store.isRefreshing ? .linear(duration: 0.8).repeatForever(autoreverses: false) : .default,
                               value: store.isRefreshing)
            }
            .help("Refresh now")
            Button(action: openSettings) { Image(systemName: "gearshape") }
                .help("Settings")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(WindowDragArea())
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
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
              ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if prefs.layout == .combined {
                            ForEach(prefs.accounts) { a in statusBanner(a) }
                            ForEach(store.combined) { row($0, now: ctx.date) }
                            if store.combined.isEmpty && store.status.values.allSatisfy({ $0 == .ok }) { emptyNote }
                        } else {
                            ForEach(prefs.accounts) { a in
                                accountHeader(a)
                                statusBanner(a)
                                ForEach(store.items(for: a)) { row($0, now: ctx.date) }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .animation(.snappy, value: store.itemsByAccount.values.flatMap { $0.map(\.id) })
                }
                .onChange(of: nav.selected) { _, id in
                    guard let id, nav.focused else { return }
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) }
                }
              }
            }
        }
    }

    private var emptyNote: some View {
        Text(prefs.unreadOnly ? "No unread mail 🎉" : "Inbox is empty")
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.vertical, 20)
    }

    private func accountHeader(_ a: Account) -> some View {
        HStack(spacing: 6) {
            Circle().fill(a.color).frame(width: 7, height: 7)
            Text(a.email).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
    }

    @ViewBuilder private func statusBanner(_ a: Account) -> some View {
        switch store.status[a.email] {
        case .needsReauth:
            banner(a, "Sign-in expired. Re-add it in Settings.", "exclamationmark.triangle.fill", .orange)
        case .error(let msg):
            banner(a, msg, "exclamationmark.circle", .secondary)
        case .loading where store.items(for: a).isEmpty:
            HStack { ProgressView().controlSize(.small); Text("Loading \(a.email)…").font(.caption).foregroundStyle(.secondary) }
                .padding(.horizontal, 14).padding(.vertical, 6)
        default:
            EmptyView()
        }
    }

    private func banner(_ a: Account, _ text: String, _ icon: String, _ color: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon).foregroundStyle(color)
            Text(prefs.layout == .combined ? "\(a.email): \(text)" : text)
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private func row(_ item: MailItem, now: Date) -> some View {
        MailRow(item: item,
                color: prefs.accounts.first { $0.email == item.accountEmail }?.color ?? .gray,
                showSnippet: prefs.showSnippets,
                selected: nav.focused && nav.selected == item.id,
                now: now,
                onAction: { action in
                    PreviewController.shared.hide()
                    withAnimation(.snappy) { store.perform(action, on: item) }
                })
        .id(item.id)
        .transition(.asymmetric(insertion: .opacity, removal: .move(edge: .trailing).combined(with: .opacity)))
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
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.1)))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
            .padding(10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(t.id)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if let t = store.lastUpdated {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Text("Updated \(shortAgo(t, now: ctx.date))")
                }
            }
            Spacer()
            if nav.focused { Text("? keys").padding(.trailing, 14) }
        }
        .font(.caption2).foregroundStyle(.tertiary)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .overlay(alignment: .bottomTrailing) {
            ResizeGrip().frame(width: 16, height: 16).padding(3)
        }
    }

    private func shortAgo(_ d: Date, now: Date) -> String {
        let s = Int(now.timeIntervalSince(d))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        return "\(s / 3600)h ago"
    }
}

struct MailRow: View {
    let item: MailItem
    let color: Color
    let showSnippet: Bool
    let selected: Bool
    let now: Date
    let onAction: (MailStore.Action) -> Void
    @State private var hover = false

    var body: some View {
        Button { NSWorkspace.shared.open(item.gmailURL) } label: {
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 2).fill(color)
                    .frame(width: 3)
                    .opacity(item.unread ? 1 : 0.35)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.from)
                            .font(.system(size: 12.5, weight: item.unread ? .bold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(Self.timeLabel(item.date, now: now))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(item.unread ? .primary : .secondary)
                            .opacity(hover ? 0 : 1)
                    }
                    Text(item.subject)
                        .font(.system(size: 12, weight: item.unread ? .semibold : .regular))
                        .foregroundStyle(item.unread ? .primary : .secondary)
                        .lineLimit(1)
                    if showSnippet && !item.snippet.isEmpty {
                        Text(item.snippet)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(
                selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(hover ? 0.08 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(selected ? 0.6 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if hover {
                HStack(spacing: 4) {
                    actionButton("flame", "Nuke: trash this and send all future mail from \(item.fromAddress) to Trash",
                                 tint: .red) { onAction(.nuke) }
                    actionButton("bell.slash", "Unsubscribe: archive and tag “\(MailStore.unsubscribeLabel)”") { onAction(.unsubscribe) }
                    HoldButton(icon: "archivebox", holdIcon: "archivebox.fill",
                               help: "Archive · hold to archive everything from \(item.fromAddress)",
                               holdLabel: "all from \(item.fromAddress)",
                               tap: { onAction(.archive) }, hold: { onAction(.archiveAll) })
                }
                .padding(.top, 4).padding(.trailing, 8)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 4)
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

    private func actionButton(_ icon: String, _ help: String, tint: Color = .primary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(.regularMaterial))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help(help)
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
}

/// A row-action button that does one thing on click and another on a long press. While held, it fills
/// up and a label says what letting go will do; it fires (with a haptic tick) once full.
struct HoldButton: View {
    let icon: String
    let holdIcon: String
    let help: String
    let holdLabel: String
    let tap: () -> Void
    let hold: () -> Void

    static let duration: Double = 0.6

    @State private var pressing = false
    @State private var showLabel = false
    @State private var fired = false
    @State private var progress: CGFloat = 0
    @State private var timer: Task<Void, Never>?

    var body: some View {
        button
            // Floats over the neighbouring buttons (rather than shoving them aside) while held.
            .overlay(alignment: .trailing) {
                if showLabel {
                    Text(fired ? "archiving…" : holdLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 170)
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(Capsule().fill(.regularMaterial))
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.5)))
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: -28)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: showLabel)
            .animation(.easeOut(duration: 0.1), value: pressing)
    }

    private var button: some View {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 6).fill(.regularMaterial)
                Rectangle().fill(Color.accentColor.opacity(0.45))
                    .frame(height: 22 * progress)
                Image(systemName: fired ? holdIcon : icon)
                    .font(.system(size: 11, weight: .semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: 24, height: 22)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(pressing ? Color.accentColor.opacity(0.8) : Color.primary.opacity(0.12)))
            .scaleEffect(pressing ? 0.92 : 1)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressing { begin() } }
                .onEnded { v in end(inside: abs(v.translation.width) < 24 && abs(v.translation.height) < 22) })
            .help(help)
    }

    private func begin() {
        pressing = true
        fired = false
        timer = Task { @MainActor in
            // Grace period so a normal click doesn't flash the fill or the label.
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

/// Drag anywhere on this area to move the borderless window.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ v: NSView, context: Context) {}
}

/// Bottom-right grip that resizes the window while keeping its top-left corner fixed.
struct ResizeGrip: NSViewRepresentable {
    final class GripView: NSView {
        private var startMouse: NSPoint = .zero
        private var startFrame: NSRect = .zero
        static let minSize = NSSize(width: 260, height: 180)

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
            let w = max(Self.minSize.width, startFrame.width + dx)
            let h = max(Self.minSize.height, startFrame.height - dy)
            let top = startFrame.maxY
            window.setFrame(NSRect(x: startFrame.minX, y: top - h, width: w, height: h), display: true)
        }
    }
    func makeNSView(context: Context) -> NSView { GripView() }
    func updateNSView(_ v: NSView, context: Context) {}
}
