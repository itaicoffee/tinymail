import AppKit
import Combine
import Foundation

@MainActor
final class MailStore: ObservableObject {
    static let shared = MailStore()

    // Every @Published write, even of an equal value, re-renders the whole widget. So writes that
    // may repeat (each poll) go through `setStatus` / `setItems`, which skip no-op writes.
    @Published private(set) var itemsByAccount: [String: [MailItem]] = [:] { didSet { rebuildMerged() } }
    @Published private(set) var status: [String: AccountStatus] = [:]
    /// How many rows the widget has room for. The widget sets it from its height.
    @Published private(set) var capacity = 7
    /// Not @Published: no view shows it, and publishing it re-rendered the widget twice per poll.
    private(set) var isRefreshing = false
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
    /// Account → the last fetch's messages by id, so a refresh downloads only messages it hasn't seen.
    private var knownMessages: [String: [String: MailItem]] = [:]
    /// How many messages the last fetch asked each account for.
    private var fetchedLimit: [String: Int] = [:]
    private var capacityTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var loopback: LoopbackServer?
    private var bag = Set<AnyCancellable>()
    /// Threads archived locally whose removal Gmail hasn't confirmed yet, hidden even if a poll returns them.
    private var pendingArchive: Set<String> = []
    /// Account email → id of its "unsubscribe" label.
    private var unsubscribeLabelIds: [String: String] = [:]
    nonisolated static let unsubscribeLabel = "unsubscribe"

    private init() {
        prefs.$unreadOnly.dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { await self?.refreshAll(force: true) } }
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

    /// Every account's items, newest first. Kept sorted on write rather than sorted on every read:
    /// the widget body, the menu bar and each keypress all read it.
    private var merged: [MailItem] = []
    private(set) var unreadCount = 0

    private func rebuildMerged() {
        merged = itemsByAccount.values.joined().sorted { $0.date > $1.date }
        unreadCount = merged.reduce(0) { $0 + ($1.unread ? 1 : 0) }
    }

    /// Rows in the order the widget shows them: the newest across all accounts, as many as are loaded.
    /// Each account has fetched `fetchLimit`, so the newest `fetchLimit` of them all leave no gaps.
    var visibleItems: ArraySlice<MailItem> { merged.prefix(fetchLimit) }

    private func setStatus(_ s: AccountStatus, for email: String) {
        if status[email] != s { status[email] = s }
    }

    private func setItems(_ items: [MailItem], for email: String) {
        if itemsByAccount[email] != items { itemsByAccount[email] = items }
    }

    /// Spare rows fetched beyond what fits, so an archived row is replaced without waiting for Gmail.
    private static let spare = 5
    /// Rows loaded below the fold for scrolling, grown by `loadMore` as the list is scrolled to its end.
    private static let page = 25
    private static let maxDepth = 300
    private var depth = page
    /// Accounts whose last fetch came back short: there's nothing older to load.
    private var reachedEnd: Set<String> = []
    private var fetchLimit: Int { min(Self.maxDepth, max(depth, capacity + Self.spare)) }

    /// Called as the widget is resized. Fetches more only when it grows past what's already loaded.
    func setCapacity(_ n: Int) {
        guard n != capacity else { return }
        capacity = n
        fetchIfShort(delay: .milliseconds(400)) // still dragging
    }

    /// Called when the list is scrolled to its last row: load the next page of older mail.
    func loadMore() {
        let accounts = prefs.accounts
        guard !demo, depth < Self.maxDepth,
              !accounts.allSatisfy({ reachedEnd.contains($0.email) }),
              accounts.allSatisfy({ (fetchedLimit[$0.email] ?? 0) >= fetchLimit }) // the last page is in
        else { return }
        depth = min(Self.maxDepth, fetchLimit + Self.page)
        fetchIfShort(delay: .zero)
    }

    private func fetchIfShort(delay: Duration) {
        guard !demo, prefs.accounts.contains(where: { (fetchedLimit[$0.email] ?? 0) < fetchLimit }) else { return }
        capacityTask?.cancel()
        capacityTask = Task {
            try? await Task.sleep(for: delay)
            while isRefreshing && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            await refreshAll(force: false)
        }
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

    /// Cheap: a poll is one profile call per account, and mail is only re-downloaded when it changed.
    private static let pollSeconds = 30

    /// `TINYMAIL_DEMO=1` shows fake emails and never touches the network (for UI work and screenshots).
    let demo = ProcessInfo.processInfo.environment["TINYMAIL_DEMO"] == "1"

    func startPolling() {
        if demo { loadDemo(); return }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshAll(force: false)
                try? await Task.sleep(for: .seconds(Self.pollSeconds))
            }
        }
    }

    func refreshAll(force: Bool) async {
        if demo { demoArrival(); return }
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        await withTaskGroup(of: Void.self) { group in
            for account in prefs.accounts {
                group.addTask { await self.refresh(account, force: force) }
            }
        }
    }

    private func refresh(_ account: Account, force: Bool) async {
        let email = account.email
        if itemsByAccount[email] == nil { setStatus(.loading, for: email) }
        do {
            let token = try await accessToken(for: email)
            let profile = try await Gmail.profile(token: token)
            // historyId changes on any mailbox change (new mail, read/unread, archive).
            let limit = fetchLimit
            if !force, historyIds[email] == profile.historyId, itemsByAccount[email] != nil,
               (fetchedLimit[email] ?? 0) >= limit {
                setStatus(.ok, for: email)
                return
            }
            let items = try await Gmail.recent(token: token, account: email, max: limit, unreadOnly: prefs.unreadOnly,
                                               known: knownMessages[email] ?? [:])
            knownMessages[email] = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            if items.count < limit { reachedEnd.insert(email) } else { reachedEnd.remove(email) }
            historyIds[email] = profile.historyId
            fetchedLimit[email] = limit
            setItems(items.filter { !pendingArchive.contains($0.threadId) }, for: email)
            setStatus(.ok, for: email)
        } catch OAuthError.invalidGrant {
            setStatus(.needsReauth, for: email)
        } catch GmailError.unauthorized {
            accessTokens[email] = nil // retry with a fresh token next cycle
            setStatus(.error("Unauthorized, retrying"), for: email)
        } catch {
            setStatus(.error(error.localizedDescription), for: email)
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
                m(5, a, "Airbnb", "Your trip to Lisbon is coming up", "Here's everything you need for check-in", 60 * 26, false),
                m(7, a, "Yoav Mizrahi", "Photos from Saturday", "Finally uploaded them, the sunset ones came out great", 60 * 60, false),
                m(9, a, "The Browser", "Five essays for the weekend", "On attention, slow software, and the last lighthouse keepers", 60 * 24 * 4, false),
                m(11, a, "Wolt", "Your order is on its way", "Estimated arrival 20–25 min", 60 * 24 * 6, false)],
            b: [m(2, b, "Dana Levi", "Q1 roadmap: review by Friday", "Left comments on sections 2 and 4, mostly about scope", 18, true),
                m(4, b, "Linear", "3 issues assigned to you", "ENG-214 Fix token refresh race · ENG-219 …", 240, false),
                m(6, b, "Stripe", "Your December invoice", "Invoice #4821 for $49.00 is now available", 60 * 50, false),
                m(8, b, "Figma", "Noa commented on Onboarding v3", "“Can we try the empty state without the illustration?”", 60 * 75, false),
                m(10, b, "Notion", "Weekly digest", "4 pages you follow were updated this week", 60 * 24 * 5, false)],
        ]
        for acct in prefs.accounts { status[acct.email] = .ok }
    }

    /// Demo Refresh delivers a new email, to see how arriving mail looks.
    private func demoArrival() {
        guard let acct = prefs.accounts.randomElement()?.email else { return }
        let n = (itemsByAccount.values.joined().count) + 1
        let (from, subj, snip) = [
            ("Noa Peretz", "Quick question about the deck", "Do you have the version with the updated numbers?"),
            ("Calendar", "Reminder: Design review at 4pm", "Today · Room 3 · Noa, Dana, you"),
            ("Amit Bar", "Lunch?", "Thinking the falafel place, 12:30"),
        ][n % 3]
        let item = MailItem(id: "d\(n)-\(UUID().uuidString.prefix(4))", threadId: "t\(n)", accountEmail: acct,
                            from: from, fromAddress: from.lowercased().replacingOccurrences(of: " ", with: ".") + "@example.com",
                            subject: subj, snippet: snip, date: Date(), unread: true)
        itemsByAccount[acct, default: []].insert(item, at: 0)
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
        fetchedLimit[email] = nil
        knownMessages[email] = nil
        reachedEnd.remove(email)
        accessTokens[email] = nil
    }

    func setColor(_ index: Int, for account: Account) {
        guard let i = prefs.accounts.firstIndex(of: account) else { return }
        prefs.accounts[i].colorIndex = index
    }
}
