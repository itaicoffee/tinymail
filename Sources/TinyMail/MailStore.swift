import AppKit
import Combine
import Foundation

@MainActor
final class MailStore: ObservableObject {
    static let shared = MailStore()

    @Published private(set) var itemsByAccount: [String: [MailItem]] = [:]
    @Published private(set) var status: [String: AccountStatus] = [:]
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var signingIn = false
    @Published var signInError: String?
    @Published private(set) var toast: Toast?

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var message: String
        let undo: (() -> Void)?   // non-nil → show an Undo button
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    private let prefs = Prefs.shared
    private var accessTokens: [String: (token: String, expires: Date)] = [:]
    private var historyIds: [String: String] = [:]
    private var pollTask: Task<Void, Never>?
    private var loopback: LoopbackServer?
    private var bag = Set<AnyCancellable>()
    /// Threads archived locally whose removal Gmail hasn't confirmed yet, hidden even if a poll returns them.
    private var pendingArchive: Set<String> = []
    /// Account email → id of its "unsubscribe" label.
    private var unsubscribeLabelIds: [String: String] = [:]
    nonisolated static let unsubscribeLabel = "unsubscribe"

    private init() {
        // Settings that change what we fetch → force a refetch.
        Publishers.Merge(prefs.$count.map { _ in () }, prefs.$unreadOnly.map { _ in () })
            .dropFirst(2)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] in Task { await self?.refreshAll(force: true) } }
            .store(in: &bag)
        prefs.$refreshSeconds.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.startPolling() } }
            .store(in: &bag)

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3)) // let the network come back
                await self?.refreshAll(force: false)
            }
        }
    }

    // MARK: Derived

    var unreadCount: Int {
        itemsByAccount.values.reduce(0) { $0 + $1.filter(\.unread).count }
    }

    var combined: [MailItem] {
        Array(itemsByAccount.values.joined().sorted { $0.date > $1.date }.prefix(prefs.count))
    }

    func items(for account: Account) -> [MailItem] { itemsByAccount[account.email] ?? [] }

    /// Rows in the order the widget shows them.
    var visibleItems: [MailItem] {
        prefs.layout == .combined ? combined : prefs.accounts.flatMap { items(for: $0) }
    }

    // MARK: Full message bodies (hover preview)

    private var bodyCache: [String: MessageBody] = [:]
    private var bodyCacheOrder: [String] = []

    func cachedBody(for item: MailItem) -> MessageBody? { bodyCache[item.id] }

    func body(for item: MailItem) async throws -> MessageBody {
        if let b = bodyCache[item.id] { return b }
        let b: MessageBody
        if demo {
            try await Task.sleep(for: .milliseconds(250))
            b = Self.demoBody(item)
        } else {
            let token = try await accessToken(for: item.accountEmail)
            b = try await Gmail.fullMessage(token: token, id: item.id)
        }
        bodyCache[item.id] = b
        bodyCacheOrder.append(item.id)
        if bodyCacheOrder.count > 80 { bodyCache[bodyCacheOrder.removeFirst()] = nil }
        return b
    }

    // MARK: Polling

    /// `TINYMAIL_DEMO=1` shows fake emails and never touches the network (for UI work and screenshots).
    let demo = ProcessInfo.processInfo.environment["TINYMAIL_DEMO"] == "1"

    func startPolling() {
        if demo { loadDemo(); return }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshAll(force: false)
                let secs = self?.prefs.refreshSeconds ?? 60
                try? await Task.sleep(for: .seconds(max(15, secs)))
            }
        }
    }

    func refreshAll(force: Bool) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false; lastUpdated = Date() }

        await withTaskGroup(of: Void.self) { group in
            for account in prefs.accounts {
                group.addTask { await self.refresh(account, force: force) }
            }
        }
    }

    private func refresh(_ account: Account, force: Bool) async {
        let email = account.email
        if itemsByAccount[email] == nil { status[email] = .loading }
        do {
            let token = try await accessToken(for: email)
            let profile = try await Gmail.profile(token: token)
            // historyId changes on any mailbox change (new mail, read/unread, archive).
            if !force, historyIds[email] == profile.historyId, itemsByAccount[email] != nil {
                status[email] = .ok
                return
            }
            let items = try await Gmail.recent(token: token, account: email, max: prefs.count, unreadOnly: prefs.unreadOnly)
            itemsByAccount[email] = items.filter { !pendingArchive.contains($0.threadId) }
            historyIds[email] = profile.historyId
            status[email] = .ok
        } catch OAuthError.invalidGrant {
            status[email] = .needsReauth
        } catch GmailError.unauthorized {
            accessTokens[email] = nil // retry with a fresh token next cycle
            status[email] = .error("Unauthorized, retrying")
        } catch {
            status[email] = .error(error.localizedDescription)
        }
    }

    private func accessToken(for email: String) async throws -> String {
        if let t = accessTokens[email], t.expires > Date().addingTimeInterval(60) { return t.token }
        guard let refresh = Keychain.get(email) else { throw OAuthError.invalidGrant }
        let r = try await OAuth.refresh(clientID: prefs.trimmedClientID, clientSecret: prefs.clientSecret, refreshToken: refresh)
        if let newRefresh = r.refresh_token { Keychain.set(newRefresh, for: email) }
        accessTokens[email] = (r.access_token, Date().addingTimeInterval(TimeInterval(r.expires_in)))
        return r.access_token
    }

    // MARK: Row actions (archive / unsubscribe / nuke)

    enum Action {
        case archive
        case archiveAll    // archive this + all inbox mail from the sender (long-press Archive, or E)
        case unsubscribe   // archive this + all inbox mail from the sender; tag this one "unsubscribe" for a bot
        case nuke          // trash this + all mail from the sender; filter future mail from them to Trash

        var bySender: Bool { self != .archive }

        func startMessage(_ item: MailItem) -> String {
            switch self {
            case .archive: return "Archived"
            case .archiveAll, .unsubscribe: return "Archiving everything from \(item.fromAddress)…"
            case .nuke: return "Nuking \(item.fromAddress)…"
            }
        }

        func doneMessage(_ item: MailItem, count: Int) -> String {
            switch self {
            case .archive: return "Archived"
            case .archiveAll: return "Archived \(count) from \(item.fromAddress)"
            case .unsubscribe: return "Archived \(count) from \(item.fromAddress), tagged \(MailStore.unsubscribeLabel)"
            case .nuke: return "Nuked \(item.fromAddress): \(count) trashed, future mail goes to Trash"
            }
        }
    }

    /// Reverses a completed action, given a fresh access token.
    typealias Reverse = (_ token: String) async throws -> Void

    func perform(_ action: Action, on item: MailItem) {
        if action == .nuke, item.fromAddress.isEmpty {
            showToast("Can't nuke: no sender address on this email", undo: nil, seconds: 6)
            return
        }
        // Everything this hides from the widget: the row, plus that sender's other rows for bulk actions.
        let affected = (itemsByAccount[item.accountEmail] ?? []).filter {
            $0.threadId == item.threadId
                || (action.bySender && !item.fromAddress.isEmpty && $0.fromAddress == item.fromAddress)
        }
        let rows = affected.isEmpty ? [item] : affected
        rows.forEach { pendingArchive.insert($0.threadId); removeLocally($0) }

        // Resolves to how to undo, or nil if the action failed (nothing to undo).
        let op = Task<Reverse?, Never> {
            do {
                let (reverse, count) = demo ? ({ _ in }, rows.count) : try await run(action, on: item)
                if toast?.undo != nil, toast?.message == action.startMessage(item) {
                    toast?.message = action.doneMessage(item, count: count)
                }
                // Undo may have happened meanwhile; only refill if the rows are still meant to be gone.
                if !demo, pendingArchive.remove(item.threadId) != nil {
                    rows.forEach { pendingArchive.remove($0.threadId) }
                    await refresh(accountEmail: item.accountEmail)
                }
                return reverse
            } catch {
                rows.forEach { pendingArchive.remove($0.threadId); restoreLocally($0) }
                showToast(error.localizedDescription, undo: nil, seconds: 8)
                return nil
            }
        }
        showToast(action.startMessage(item), undo: { [weak self] in self?.undo(rows, op) },
                  seconds: action.bySender ? 10 : 5)
    }

    /// Does the action in Gmail. Returns how to undo it and how many messages it touched.
    private func run(_ action: Action, on item: MailItem) async throws -> (Reverse, Int) {
        let token = try await accessToken(for: item.accountEmail)
        let thread = item.threadId
        let from = item.fromAddress
        switch action {
        case .archive:
            try await Gmail.archive(token: token, threadId: thread)
            return ({ try await Gmail.unarchive(token: $0, threadId: thread) }, 1)

        case .archiveAll, .unsubscribe:
            // Unsubscribe tags only the clicked thread, so a bot sees each sender once.
            let label = action == .unsubscribe ? [try await unsubscribeLabelId(account: item.accountEmail, token: token)] : []
            try await Gmail.modifyThread(token: token, threadId: thread, add: label, remove: ["INBOX"])
            let inbox = from.isEmpty ? [] : try await Gmail.messageIds(token: token, query: "in:inbox " + Gmail.fromQuery(from))
            try await Gmail.batchModify(token: token, ids: inbox, remove: ["INBOX"])
            return ({ t in
                try await Gmail.modifyThread(token: t, threadId: thread, add: ["INBOX"], remove: label)
                try await Gmail.batchModify(token: t, ids: inbox, add: ["INBOX"])
            }, inbox.count + 1)

        case .nuke:
            // Filter first: if the account lacks the filter scope, nothing has been trashed yet.
            let filterId = try await Gmail.createTrashFilter(token: token, from: from)
            let all: [String], inbox: [String]
            do {
                // Search skips mail already in Trash/Spam, so undo won't resurrect those.
                all = try await Gmail.messageIds(token: token, query: Gmail.fromQuery(from))
                inbox = try await Gmail.messageIds(token: token, query: "in:inbox " + Gmail.fromQuery(from))
                try await Gmail.batchModify(token: token, ids: all, add: ["TRASH"], remove: ["INBOX"])
                try await Gmail.trash(token: token, threadId: thread)
            } catch {
                if let filterId { try? await Gmail.deleteFilter(token: token, id: filterId) }
                throw error
            }
            return ({ t in
                try await Gmail.untrash(token: t, threadId: thread)
                try await Gmail.batchModify(token: t, ids: all, remove: ["TRASH"])
                try await Gmail.batchModify(token: t, ids: inbox, add: ["INBOX"])
                if let filterId { try await Gmail.deleteFilter(token: t, id: filterId) }
            }, max(all.count, 1))
        }
    }

    private func unsubscribeLabelId(account: String, token: String) async throws -> String {
        if let id = unsubscribeLabelIds[account] { return id }
        let id = try await Gmail.labelId(named: Self.unsubscribeLabel, token: token)
        unsubscribeLabelIds[account] = id
        return id
    }

    private func undo(_ rows: [MailItem], _ op: Task<Reverse?, Never>) {
        guard let account = rows.first?.accountEmail else { return }
        toast = nil
        rows.forEach { pendingArchive.remove($0.threadId); restoreLocally($0) }
        if demo { return }
        Task {
            guard let reverse = await op.value else { return }
            do {
                let token = try await accessToken(for: account)
                try await reverse(token)
            } catch {
                showToast("Undo failed: \(error.localizedDescription)", undo: nil, seconds: 8)
            }
            await refresh(accountEmail: account)
        }
    }

    private func refresh(accountEmail: String) async {
        if let a = prefs.accounts.first(where: { $0.email == accountEmail }) { await refresh(a, force: true) }
    }

    func dismissToast() { toast = nil }

    private func removeLocally(_ item: MailItem) {
        itemsByAccount[item.accountEmail]?.removeAll { $0.threadId == item.threadId }
    }

    private func restoreLocally(_ item: MailItem) {
        var list = itemsByAccount[item.accountEmail] ?? []
        guard !list.contains(where: { $0.id == item.id }) else { return }
        list.append(item)
        list.sort { $0.date > $1.date }
        itemsByAccount[item.accountEmail] = list
    }

    private func showToast(_ message: String, undo: (() -> Void)?, seconds: Double = 5) {
        let t = Toast(message: message, undo: undo)
        toast = t
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if toast?.id == t.id { toast = nil }
        }
    }

    private static func demoBody(_ item: MailItem) -> MessageBody {
        let html = item.id == "d2" || item.id == "d6" ? """
        <div style="max-width:600px;margin:0 auto;font-family:Helvetica,Arial,sans-serif;color:#222">
          <div style="background:#635bff;color:#fff;padding:24px;border-radius:8px 8px 0 0"><h2 style="margin:0">\(item.subject)</h2></div>
          <div style="padding:24px;border:1px solid #eee;border-top:0">
            <p>Hi,</p><p>\(item.snippet). Here is a longer body so the preview has something to show, including a
            <a href="https://example.com">link</a>, a list, and a table.</p>
            <ul><li>Section 2: tighten the scope</li><li>Section 4: move the launch to March</li><li>Add owners per milestone</li></ul>
            <table style="width:100%;border-collapse:collapse"><tr><td style="border:1px solid #ddd;padding:8px">Milestone</td><td style="border:1px solid #ddd;padding:8px">Owner</td></tr>
            <tr><td style="border:1px solid #ddd;padding:8px">Beta</td><td style="border:1px solid #ddd;padding:8px">Dana</td></tr></table>
            <p>Thanks,<br>\(item.from)</p>
          </div>
        </div>
        """ : nil
        let text = """
        Hey!

        \(item.snippet).

        Let me know what works for you. Nothing urgent, but it'd be great to lock it in this week so I can tell the others.

        Also, did you see the photos from last weekend? I'll send them over later tonight.

        Talk soon,
        \(item.from)
        """
        return MessageBody(from: "\(item.from) <\(item.from.lowercased().replacingOccurrences(of: " ", with: "."))@example.com>",
                           to: item.accountEmail, cc: "", html: html, text: text,
                           attachments: item.id == "d6" ? ["invoice-4821.pdf"] : [])
    }

    private func loadDemo() {
        let accts = [Account(email: "me@gmail.com", colorIndex: 0), Account(email: "work@company.com", colorIndex: 3)]
        if prefs.accounts.isEmpty { prefs.accounts = accts }
        let now = Date()
        func m(_ i: Int, _ acct: String, _ from: String, _ subj: String, _ snip: String, _ mins: Double, _ unread: Bool) -> MailItem {
            MailItem(id: "d\(i)", threadId: "t\(i)", accountEmail: acct, from: from,
                     fromAddress: from.lowercased().replacingOccurrences(of: " ", with: ".") + "@example.com",
                     subject: subj, snippet: snip,
                     date: now.addingTimeInterval(-mins * 60), unread: unread)
        }
        let a = prefs.accounts[0].email, b = prefs.accounts[min(1, prefs.accounts.count - 1)].email
        itemsByAccount = [
            a: [m(1, a, "Maya Cohen", "Dinner Thursday?", "Are you still up for the place on Dizengoff? I can book for 8", 3, true),
                m(3, a, "GitHub", "[tinymail] PR #12 merged", "Your pull request was merged into main", 95, false),
                m(5, a, "Airbnb", "Your trip to Lisbon is coming up", "Here's everything you need for check-in", 60 * 26, false)],
            b: [m(2, b, "Dana Levi", "Q1 roadmap: review by Friday", "Left comments on sections 2 and 4, mostly about scope", 18, true),
                m(4, b, "Linear", "3 issues assigned to you", "ENG-214 Fix token refresh race · ENG-219 …", 240, false),
                m(6, b, "Stripe", "Your December invoice", "Invoice #4821 for $49.00 is now available", 60 * 50, false)],
        ]
        for acct in prefs.accounts { status[acct.email] = .ok }
        lastUpdated = now
    }

    // MARK: Accounts

    func addAccount() async {
        signInError = nil
        signingIn = true
        defer { signingIn = false; loopback = nil }
        let server = LoopbackServer()
        loopback = server
        do {
            let tokens = try await OAuth.signIn(clientID: prefs.trimmedClientID, clientSecret: prefs.clientSecret, server: server)
            let profile = try await Gmail.profile(token: tokens.access_token)
            let email = profile.emailAddress.lowercased()
            Keychain.set(tokens.refresh_token!, for: email)
            accessTokens[email] = (tokens.access_token, Date().addingTimeInterval(TimeInterval(tokens.expires_in)))
            historyIds[email] = nil
            if !prefs.accounts.contains(where: { $0.email == email }) {
                prefs.accounts.append(Account(email: email, colorIndex: prefs.nextColorIndex))
            }
            NSApp.activate(ignoringOtherApps: true)
            await refresh(prefs.accounts.first { $0.email == email }!, force: true)
        } catch OAuthError.cancelled {
            // user cancelled; nothing to report
        } catch {
            signInError = error.localizedDescription
        }
    }

    func cancelSignIn() { loopback?.cancel() }

    func removeAccount(_ account: Account) {
        let email = account.email
        if let refresh = Keychain.get(email) { Task { await OAuth.revoke(token: refresh) } }
        Keychain.delete(email)
        prefs.accounts.removeAll { $0.email == email }
        itemsByAccount[email] = nil
        status[email] = nil
        historyIds[email] = nil
        accessTokens[email] = nil
    }

    func setColor(_ index: Int, for account: Account) {
        guard let i = prefs.accounts.firstIndex(of: account) else { return }
        prefs.accounts[i].colorIndex = index
    }
}
