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
        struct Ref: Decodable { let id: String; let threadId: String }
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

    static func recent(token: String, account: String, max: Int, unreadOnly: Bool) async throws -> [MailItem] {
        var c = URLComponents(string: "\(baseURL)/messages")!
        var q: [URLQueryItem] = [.init(name: "labelIds", value: "INBOX"), .init(name: "maxResults", value: String(max))]
        if unreadOnly { q.append(.init(name: "labelIds", value: "UNREAD")) }
        c.queryItems = q
        let list: ListResponse = try await fetch(c.url!.absoluteString, token: token)
        let refs = list.messages ?? []

        let items = try await withThrowingTaskGroup(of: (Int, MailItem?).self) { group in
            for (i, ref) in refs.enumerated() {
                group.addTask {
                    let url = "\(baseURL)/messages/\(ref.id)?format=metadata&metadataHeaders=From&metadataHeaders=Subject"
                    let m: Message = try await fetch(url, token: token)
                    return (i, item(from: m, account: account))
                }
            }
            var out = [(Int, MailItem)]()
            for try await (i, item) in group { if let item { out.append((i, item)) } }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return items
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
        if status == 401 { throw GmailError.unauthorized }
        let body = String(data: data, encoding: .utf8) ?? ""
        if status == 403, body.contains("insufficient") || body.contains("SCOPE_INSUFFICIENT") {
            throw GmailError.insufficientScope
        }
        guard (200..<300).contains(status) else { throw GmailError.http(status, body) }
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
