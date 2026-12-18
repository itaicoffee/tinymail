import AppKit
import SwiftUI
import WebKit

/// Shows a full message in a panel next to the widget while a row is hovered.
@MainActor
final class PreviewController: ObservableObject {
    static let shared = PreviewController()

    enum LoadState { case loading, loaded(MessageBody), failed(String) }

    @Published private(set) var item: MailItem?
    @Published private(set) var state: LoadState = .loading

    private weak var widget: NSWindow?
    private var panel: NSPanel?
    private var visible = false
    private var pending: MailItem?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?

    /// Delay before the first preview, so sweeping the mouse across the widget doesn't flash it.
    private let showDelay: Duration = .milliseconds(180)
    /// Grace period when leaving a row, so moving to the next row doesn't flicker.
    private let hideDelay: Duration = .milliseconds(120)

    func attach(widget: NSWindow) {
        self.widget = widget
        let p = NSPanel(contentRect: widget.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true          // purely a preview: clicks fall through
        p.level = .floating                  // visible even if the widget lives on the desktop layer
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: PreviewView())
        panel = p
    }

    func hoverBegan(_ item: MailItem) {
        guard Prefs.shared.previewOnHover else { return }
        hideTask?.cancel()
        if visible {
            present(item)
        } else {
            pending = item
            showTask?.cancel()
            showTask = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: self.showDelay)
                guard !Task.isCancelled, self.pending?.id == item.id else { return }
                self.present(item)
            }
        }
    }

    func hoverEnded(_ item: MailItem) {
        if pending?.id == item.id { showTask?.cancel(); pending = nil }
        guard visible, self.item?.id == item.id else { return }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.hideDelay)
            guard !Task.isCancelled else { return }
            self.hide()
        }
    }

    var isShowing: Bool { visible || pending != nil }

    /// Keyboard: show this item's preview right away.
    func showNow(_ item: MailItem) {
        showTask?.cancel(); hideTask?.cancel()
        present(item)
    }

    func hide() {
        showTask?.cancel(); hideTask?.cancel(); loadTask?.cancel()
        pending = nil
        visible = false
        panel?.orderOut(nil)
    }

    private func present(_ item: MailItem) {
        pending = nil
        if self.item?.id != item.id || !visible {
            self.item = item
            load(item)
        }
        guard let panel else { return }
        position(panel)
        if !visible {
            visible = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        }
    }

    private func load(_ item: MailItem) {
        loadTask?.cancel()
        if let cached = MailStore.shared.cachedBody(for: item) { state = .loaded(cached); return }
        state = .loading
        loadTask = Task { [weak self] in
            do {
                let body = try await MailStore.shared.body(for: item)
                guard let self, self.item?.id == item.id else { return }
                self.state = .loaded(body)
            } catch is CancellationError {
            } catch {
                guard let self, self.item?.id == item.id else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Same size as the widget, on whichever side has more room.
    private func position(_ panel: NSPanel) {
        guard let widget else { return }
        let wf = widget.frame
        let vf = (widget.screen ?? NSScreen.main)?.visibleFrame ?? wf
        let gap: CGFloat = 10
        let roomLeft = wf.minX - vf.minX
        let roomRight = vf.maxX - wf.maxX
        var x = roomLeft >= roomRight ? wf.minX - gap - wf.width : wf.maxX + gap
        x = min(max(x, vf.minX), vf.maxX - wf.width)
        panel.setFrame(NSRect(x: x, y: wf.minY, width: wf.width, height: wf.height), display: true)
    }
}

// MARK: - View

struct PreviewView: View {
    @ObservedObject var c = PreviewController.shared
    @ObservedObject var prefs = Prefs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let item = c.item {
                header(item)
                Divider().opacity(0.5)
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VisualEffect().ignoresSafeArea())
        .clipShape(RoundedRectangle(cornerRadius: WidgetMetrics.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: WidgetMetrics.cornerRadius, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }

    private func header(_ item: MailItem) -> some View {
        let color = prefs.accounts.first { $0.email == item.accountEmail }?.color ?? .gray
        let body: MessageBody? = { if case .loaded(let b) = c.state { return b } else { return nil } }()
        return VStack(alignment: .leading, spacing: 6) {
            Text(item.subject)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(item.from).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 6)
                Text(Self.dateLabel(item.date))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            if let b = body {
                let addr = Self.address(b.from) ?? b.from
                let to = b.to.isEmpty ? "" : "  →  \(b.to)\(b.cc.isEmpty ? "" : ", cc \(b.cc)")"
                Text(addr + to)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            if let b = body, !b.attachments.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "paperclip")
                    Text(b.attachments.joined(separator: ", ")).lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    /// The web view stays in the tree for the panel's whole life and is only hidden while not needed.
    /// Swapping it in and out per state (as a `switch` would) builds a new WKWebView, and with it a new
    /// WebContent process, for nearly every hover: by far the slowest part of showing a preview.
    private var content: some View {
        let html: String? = { if case .loaded(let b) = c.state { return b.html } else { return nil } }()
        return ZStack {
            HTMLView(html: html, allowRemote: prefs.previewRemoteImages)
                .padding(HTMLView.inset)
                .mask(fade)
                .opacity(html == nil ? 0 : 1)
            if html == nil { nonHTMLContent }
        }
    }

    @ViewBuilder private var nonHTMLContent: some View {
        switch c.state {
        case .loading:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.secondary)
                .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .loaded(let b):
            if b.html == nil {
                Text(Self.cleanText(b.text ?? "(empty message)"))
                    .font(.system(size: 12.5))
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(14)
                    .clipped()
                    .mask(fade)
            }
        }
    }

    /// Fades the bottom edge so cut-off long messages look intentional.
    private var fade: some View {
        VStack(spacing: 0) {
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 28)
        }
    }

    /// Today → "3:56 PM"; this year → "Dec 14, 3:56 PM"; older → "Mar 3, 2025"
    static func dateLabel(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDate(d, equalTo: .now, toGranularity: .year) {
            return d.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return d.formatted(.dateTime.month(.abbreviated).day().year())
    }

    static func address(_ from: String) -> String? {
        guard let lt = from.firstIndex(of: "<"), let gt = from.lastIndex(of: ">"), lt < gt else { return nil }
        return String(from[from.index(after: lt)..<gt])
    }

    /// Collapse runs of blank lines that plain-text emails love.
    static func cleanText(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - HTML rendering

/// Renders email HTML with JavaScript off and (by default) no remote loads, scaled to fit the width.
struct HTMLView: NSViewRepresentable {
    /// nil keeps whatever is showing (it's hidden then), so there's no needless reload.
    let html: String?
    let allowRemote: Bool
    static let inset: CGFloat = 8

    final class Coordinator: NSObject, WKNavigationDelegate {
        var last = ""
        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            // App-injected JS still runs with page JS disabled. Shrink wide (e.g. 600px newsletter) layouts to fit.
            web.evaluateJavaScript("Math.max(document.documentElement.scrollWidth, document.body ? document.body.scrollWidth : 0)") { r, _ in
                guard let w = (r as? NSNumber)?.doubleValue, w > 0 else { return }
                let avail = web.bounds.width
                if w > avail + 1 { web.pageZoom = max(0.45, avail / w) }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.wantsLayer = true
        // Concentric with the panel's bottom corners, which it sits `inset` in from.
        web.layer?.cornerRadius = WidgetMetrics.concentric(Self.inset)
        web.layer?.cornerCurve = .continuous
        web.layer?.masksToBounds = true
        web.loadHTMLString("", baseURL: nil) // start the WebContent process now, not on the first hover
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        guard let html else {
            // Blank it while hidden, so the last email doesn't flash before the next one renders.
            if !context.coordinator.last.isEmpty { context.coordinator.last = ""; web.loadHTMLString("", baseURL: nil) }
            return
        }
        let doc = Self.wrap(html, allowRemote: allowRemote)
        guard doc != context.coordinator.last else { return }
        context.coordinator.last = doc
        web.pageZoom = 1
        web.loadHTMLString(doc, baseURL: nil)
    }

    static func wrap(_ html: String, allowRemote: Bool) -> String {
        // CSP blocks remote images (tracking pixels), scripts, frames and forms. A <meta> placed before the
        // email's own <html> still lands in <head>, and multiple CSPs only ever tighten.
        let csp = allowRemote
            ? "default-src 'none'; img-src * data: cid:; style-src * 'unsafe-inline'; font-src * data:"
            : "default-src 'none'; img-src data: cid:; style-src 'unsafe-inline'; font-src data:"
        return """
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="color-scheme" content="light">
        <style>
          html { background: #fff; }
          body { margin: 14px; font: 13px -apple-system, Helvetica, Arial, sans-serif; color: #222;
                 overflow-wrap: break-word; }
          img { max-width: 100%; height: auto; }
          pre { white-space: pre-wrap; }
          ::-webkit-scrollbar { display: none; }
        </style>
        \(html)
        """
    }
}
