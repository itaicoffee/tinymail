import Foundation

enum GmailError: LocalizedError {
    case unauthorized
    case insufficientScope
    case http(Int, String)
    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Not authorized"
        case .insufficientScope: return "This account was added with fewer permissions than this needs. Remove and re-add it in Settings."
        case .http(let c, let b): return "Gmail HTTP \(c): \(b.prefix(160))"
        }
    }
}

enum Gmail {
    static let baseURL = "https://gmail.googleapis.com/gmail/v1/users/me"

    struct Profile: Decodable { let emailAddress: String; let historyId: String }
    private struct ListResponse: Decodable {
        struct Ref: Decodable { let id: String }
        let messages: [Ref]?
    }
    private struct Message: Decodable {
        struct Header: Decodable { let name: String; let value: String }
        struct Payload: Decodable { let headers: [Header]? }
        let id: String
        let threadId: String
        let labelIds: [String]?
        let snippet: String?
        let internalDate: String?
        let payload: Payload?
    }

    static func profile(token: String) async throws -> Profile {
        try await fetch("\(baseURL)/profile", token: token)
    }

    /// The newest inbox messages, newest first.
    ///
    /// A message's sender, subject, snippet and date never change; only its labels do. So messages
    /// already in `known` aren't downloaded again: a refresh is two ids-only list calls (inbox, and
    /// which of it is unread) plus one metadata call per message that's actually new, instead of
    /// one call per message every time anything in the mailbox changes.
    static func recent(token: String, account: String, max: Int, unreadOnly: Bool,
                       known: [String: MailItem] = [:]) async throws -> [MailItem] {
        async let inboxIds = listIds(token: token, labels: unreadOnly ? ["INBOX", "UNREAD"] : ["INBOX"], max: max)
        // Every unread message among the newest `max` in the inbox is among the newest `max` unread ones.
        async let unreadIds = listIds(token: token, labels: ["INBOX", "UNREAD"], max: unreadOnly ? 0 : max)
        let ids = try await inboxIds
        let unread = unreadOnly ? nil : Set(try await unreadIds)

        let new = ids.filter { known[$0] == nil }
        let fetched = try await withThrowingTaskGroup(of: MailItem.self) { group in
            for id in new {
                group.addTask {
                    let url = "\(baseURL)/messages/\(id)?format=metadata&metadataHeaders=From&metadataHeaders=Subject"
                    let m: Message = try await fetch(url, token: token)
                    return item(from: m, account: account)
                }
            }
            var out = [String: MailItem]()
            for try await item in group { out[item.id] = item }
            return out
        }
        return ids.compactMap { id -> MailItem? in
            guard var item = fetched[id] ?? known[id] else { return nil }
            item.unread = unread?.contains(id) ?? true
            return item
        }
    }

    /// Ids of the newest messages carrying all of `labels`. One cheap request: no message data.
    private static func listIds(token: String, labels: [String], max: Int) async throws -> [String] {
        guard max > 0 else { return [] }
        var c = URLComponents(string: "\(baseURL)/messages")!
        c.queryItems = labels.map { URLQueryItem(name: "labelIds", value: $0) }
            + [.init(name: "maxResults", value: String(max)), .init(name: "fields", value: "messages/id")]
        let list: ListResponse = try await fetch(c.url!.absoluteString, token: token)
        return list.messages?.map(\.id) ?? []
    }

    /// Archive = remove the INBOX label from the whole thread (same as Gmail's Archive button).
    static func archive(token: String, threadId: String) async throws {
        try await modifyThread(token: token, threadId: threadId, remove: ["INBOX"])
    }

    static func unarchive(token: String, threadId: String) async throws {
        try await modifyThread(token: token, threadId: threadId, add: ["INBOX"])
    }

    static func modifyThread(token: String, threadId: String, add: [String] = [], remove: [String] = []) async throws {
        _ = try await send("POST", "/threads/\(threadId)/modify", token: token,
                           body: ["addLabelIds": add, "removeLabelIds": remove])
    }

    /// Moves the thread to Trash (recoverable for 30 days). Permanent delete would need the full-mail scope.
    static func trash(token: String, threadId: String) async throws {
        _ = try await send("POST", "/threads/\(threadId)/trash", token: token)
    }

    static func untrash(token: String, threadId: String) async throws {
        _ = try await send("POST", "/threads/\(threadId)/untrash", token: token)
        try await modifyThread(token: token, threadId: threadId, add: ["INBOX"])
    }

    // MARK: Bulk (by search)

    private struct IdList: Decodable { struct Ref: Decodable { let id: String }; let messages: [Ref]?; let nextPageToken: String? }

    /// Ids of every message matching a Gmail search (`q`), up to `limit`.
    static func messageIds(token: String, query: String, limit: Int = 10_000) async throws -> [String] {
        var ids: [String] = []
        var page: String?
        repeat {
            var c = URLComponents(string: "\(baseURL)/messages")!
            c.queryItems = [.init(name: "q", value: query), .init(name: "maxResults", value: "500")]
            if let page { c.queryItems!.append(.init(name: "pageToken", value: page)) }
            // URLComponents leaves "+" alone, which the server would read as a space (a+b@x.com).
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            let r: IdList = try await fetch(c.url!.absoluteString, token: token)
            ids += r.messages?.map(\.id) ?? []
            page = r.nextPageToken
        } while page != nil && ids.count < limit
        return ids
    }

    /// Changes labels on many messages, 1000 per request (the API's cap).
    static func batchModify(token: String, ids: [String], add: [String] = [], remove: [String] = []) async throws {
        for start in stride(from: 0, to: ids.count, by: 1000) {
            let chunk = Array(ids[start..<min(start + 1000, ids.count)])
            _ = try await send("POST", "/messages/batchModify", token: token,
                               body: ["ids": chunk, "addLabelIds": add, "removeLabelIds": remove])
        }
    }

    static func fromQuery(_ address: String) -> String { "from:(\(address))" }

    // MARK: Labels

    private struct LabelList: Decodable { struct L: Decodable { let id: String; let name: String }; let labels: [L]? }
    private struct Created: Decodable { let id: String }

    /// The id of the user label called `name` (case-insensitive), creating it if needed.
    static func labelId(named name: String, token: String) async throws -> String {
        let list: LabelList = try await fetch("\(baseURL)/labels", token: token)
        if let l = list.labels?.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return l.id }
        let data = try await send("POST", "/labels", token: token, body: [
            "name": name, "labelListVisibility": "labelShow", "messageListVisibility": "show",
        ])
        return try JSONDecoder().decode(Created.self, from: data).id
    }

    // MARK: Filters (need the gmail.settings.basic scope)

    /// Creates a filter that sends all future mail from `address` to Trash. Returns its id,
    /// or nil if an identical filter already exists (then undo must leave it alone).
    static func createTrashFilter(token: String, from address: String) async throws -> String? {
        do {
            let data = try await send("POST", "/settings/filters", token: token, body: [
                "criteria": ["from": address],
                "action": ["addLabelIds": ["TRASH"], "removeLabelIds": ["INBOX"]],
            ])
            return try JSONDecoder().decode(Created.self, from: data).id
        } catch GmailError.http(400, let body) where body.localizedCaseInsensitiveContains("already exists") {
            return nil
        }
    }

    static func deleteFilter(token: String, id: String) async throws {
        _ = try await send("DELETE", "/settings/filters/\(id)", token: token)
    }

    private static func send(_ method: String, _ path: String, token: String, body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: URL(string: baseURL + path)!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data)
        return data
    }

    private static func check(_ resp: URLResponse, _ data: Data) throws {
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return } // don't copy a (possibly multi-MB) body we won't read
        if status == 401 { throw GmailError.unauthorized }
        let body = String(data: data, encoding: .utf8) ?? ""
        if status == 403, body.contains("insufficient") || body.contains("SCOPE_INSUFFICIENT") {
            throw GmailError.insufficientScope
        }
        throw GmailError.http(status, body)
    }

    private static func item(from m: Message, account: String) -> MailItem {
        let headers = m.payload?.headers ?? []
        func h(_ n: String) -> String { headers.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }?.value ?? "" }
        let ms = Double(m.internalDate ?? "0") ?? 0
        let subject = h("Subject")
        return MailItem(
            id: m.id,
            threadId: m.threadId,
            accountEmail: account,
            from: displayName(h("From")),
            fromAddress: address(h("From")),
            subject: subject.isEmpty ? "(no subject)" : subject,
            snippet: decodeEntities(m.snippet ?? ""),
            date: Date(timeIntervalSince1970: ms / 1000),
            unread: m.labelIds?.contains("UNREAD") ?? false
        )
    }

    /// `"Jane Doe" <jane@x.com>` → `Jane Doe`; `jane@x.com` → `jane@x.com`
    static func displayName(_ from: String) -> String {
        if let lt = from.firstIndex(of: "<") {
            let name = from[..<lt].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !name.isEmpty { return name }
            return from[from.index(after: lt)...].trimmingCharacters(in: CharacterSet(charactersIn: "> "))
        }
        return from.isEmpty ? "(unknown)" : from
    }

    /// `"Jane Doe" <Jane@X.com>` → `jane@x.com`
    static func address(_ from: String) -> String {
        var s = Substring(from)
        if let lt = s.lastIndex(of: "<"), let gt = s[lt...].firstIndex(of: ">") { s = s[s.index(after: lt)..<gt] }
        return s.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func decodeEntities(_ s: String) -> String {
        var r = s
        for (k, v) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&nbsp;": " "] {
            r = r.replacingOccurrences(of: k, with: v)
        }
        return r
    }

    static func fetch<T: Decodable>(_ url: String, token: String) async throws -> T {
        var req = URLRequest(url: URL(string: url)!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
