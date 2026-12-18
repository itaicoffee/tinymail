import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

final class WidgetWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var widget: WidgetWindow!
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var toggleItem: NSMenuItem!
    private var bag = Set<AnyCancellable>()
    private let prefs = Prefs.shared
    private let store = MailStore.shared
    private let nav = KeyboardNav.shared
    private var hotKey: GlobalHotKey?
    private var previousApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        makeWidgetWindow()
        PreviewController.shared.attach(widget: widget)
        makeStatusItem()

        prefs.$placement.sink { [weak self] p in self?.applyPlacement(p) }.store(in: &bag)
        prefs.$widgetVisible.sink { [weak self] v in self?.setWidgetVisible(v) }.store(in: &bag)
        // Turning the preview line on or off changes row height: keep the same number of rows.
        prefs.$showSnippets.dropFirst().removeDuplicates().sink { [weak self] snippets in
            guard let self else { return }
            self.setWidgetHeight(WidgetMetrics.height(rows: self.store.capacity, snippets: snippets))
        }.store(in: &bag)
        store.$itemsByAccount.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusTitle() }
        }.store(in: &bag)

        setUpKeyboard()
        store.startPolling()
        if prefs.accounts.isEmpty { showSettings() }
    }

    // MARK: Widget window

    /// Demo mode keeps its own frame, so screenshots never move the real widget.
    private var frameName: String { store.demo ? "TinyMailDemoFrame" : "TinyMailFrame" }

    private func makeWidgetWindow() {
        let w = WidgetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: WidgetMetrics.height(rows: 7, snippets: prefs.showSnippets)),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.isMovableByWindowBackground = false
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: WidgetView(openSettings: { [weak self] in self?.showSettings() }))
        host.sizingOptions = [] // the window's size drives the layout, not the other way round
        w.contentView = host

        if w.setFrameUsingName(frameName) {
            // AppKit restores only the position of a window that isn't .resizable (a borderless one isn't),
            // so put the saved size back too: the height is how many emails the widget shows.
            let saved = (UserDefaults.standard.string(forKey: "NSWindow Frame \(frameName)") ?? "")
                .split(separator: " ").compactMap { Double($0) }
            if saved.count >= 4 {
                let top = w.frame.maxY
                w.setFrame(NSRect(x: w.frame.minX, y: top - saved[3], width: saved[2], height: saved[3]), display: false)
            }
        } else if let screen = NSScreen.main {
            let v = screen.visibleFrame
            w.setFrameTopLeftPoint(NSPoint(x: v.maxX - 340 - 24, y: v.maxY - 24))
        }
        w.setFrameAutosaveName(frameName)
        widget = w
        // A frame saved by an older build may not hold a whole number of rows.
        setWidgetHeight(WidgetMetrics.snap(height: w.frame.height, snippets: prefs.showSnippets))
    }

    /// Resizes the widget keeping its top edge where it is.
    private func setWidgetHeight(_ h: CGFloat) {
        var f = widget.frame
        f.origin.y = f.maxY - h
        f.size.height = h
        widget.setFrame(f, display: true, animate: widget.isVisible)
    }

    private func applyPlacement(_ p: WindowPlacement) {
        switch p {
        case .desktop where widget.isKeyWindow:
            widget.level = .floating // while focused, a desktop-level widget comes to the front
        case .desktop:
            widget.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        case .floating:
            widget.level = .floating
        }
    }

    private func setWidgetVisible(_ v: Bool) {
        if v { widget.orderFront(nil) } else { widget.orderOut(nil); PreviewController.shared.hide() }
        toggleItem?.title = v ? "Hide Widget" : "Show Widget"
    }

    // MARK: Keyboard

    private func setUpKeyboard() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.widget else { return e }
            return self.nav.handle(e) ? nil : e
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: widget, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyPlacement(self.prefs.placement)
                self.nav.setFocused(true)
            }
        }
        center.addObserver(forName: NSWindow.didResignKeyNotification, object: widget, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyPlacement(self.prefs.placement)
                self.nav.setFocused(false)
                PreviewController.shared.hide()
            }
        }
        nav.release = { [weak self] in self?.releaseFocus() }
        // ⌃⌥M: focus the widget from anywhere (press again to give focus back).
        hotKey = GlobalHotKey(keyCode: kVK_ANSI_M, modifiers: controlKey | optionKey) { [weak self] in
            MainActor.assumeIsolated { self?.toggleFocus() }
        }
    }

    private func toggleFocus() {
        if widget.isKeyWindow && NSApp.isActive { releaseFocus(); return }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        if !prefs.widgetVisible { prefs.widgetVisible = true }
        NSApp.activate(ignoringOtherApps: true)
        widget.makeKeyAndOrderFront(nil)
    }

    private func releaseFocus() {
        PreviewController.shared.hide()
        widget.resignKey()
        if let app = previousApp, !app.isTerminated { app.activate() } else { NSApp.deactivate() }
        previousApp = nil
    }

    // MARK: Menu bar

    private func makeStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "envelope", accessibilityDescription: "TinyMail")
        statusItem.button?.imagePosition = .imageLeading

        let menu = NSMenu()
        menu.addItem(withTitle: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r").target = self
        toggleItem = menu.addItem(withTitle: prefs.widgetVisible ? "Hide Widget" : "Show Widget",
                                  action: #selector(toggleWidget), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(withTitle: "Open Gmail", action: #selector(openGmail), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showSettingsAction), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit TinyMail", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    private func updateStatusTitle() {
        let n = store.unreadCount
        statusItem.button?.title = n > 0 ? " \(n)" : ""
        statusItem.button?.image = NSImage(systemSymbolName: n > 0 ? "envelope.badge" : "envelope",
                                           accessibilityDescription: "TinyMail")
    }

    @objc private func refreshNow() { Task { await store.refreshAll(force: true) } }
    @objc private func toggleWidget() { prefs.widgetVisible.toggle() }
    @objc private func openGmail() { NSWorkspace.shared.open(URL(string: "https://mail.google.com")!) }
    @objc private func showSettingsAction() { showSettings() }

    // MARK: Settings window

    func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "TinyMail Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Accessory apps have no menu bar, but text fields still need an Edit menu for ⌘C/⌘V/⌘A.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}
