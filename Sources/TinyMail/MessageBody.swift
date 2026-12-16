import Foundation

/// The full content of one message, for the hover preview.
struct MessageBody {
    var from: String
    var to: String
    var cc: String
    var html: String?
    var text: String?
    var attachments: [String]
}

extension Gmail {
    private struct FullMessage: Decodable {
        let payload: Part
    }

    struct Part: Decodable {
        struct Header: Decodable { let name: String; let value: String }
        struct Body: Decodable { let data: String?; let attachmentId: String? }
        let mimeType: String?
        let filename: String?
        let headers: [Header]?
        let body: Body?
        let parts: [Part]?

        func header(_ n: String) -> String {
            headers?.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }?.value ?? ""
        }
    }

    /// Fetches and parses a whole message. Reading via the API does NOT mark it as read.
    static func fullMessage(token: String, id: String) async throws -> MessageBody {
        let m: FullMessage = try await fetch("\(baseURL)/messages/\(id)?format=full", token: token)
        let p = m.payload
        var html: String?, text: String?, attachments: [String] = []
        walk(p, html: &html, text: &text, attachments: &attachments)
        return MessageBody(from: p.header("From"), to: p.header("To"), cc: p.header("Cc"),
                           html: html, text: text, attachments: attachments)
    }

    /// Depth-first over the MIME tree: first text/html and first text/plain win; named parts are attachments.
    private static func walk(_ part: Part, html: inout String?, text: inout String?, attachments: inout [String]) {
        let type = (part.mimeType ?? "").lowercased()
        if let name = part.filename, !name.isEmpty {
            attachments.append(name)
        } else if type == "text/html", html == nil, let s = decode(part) {
            html = s
        } else if type == "text/plain", text == nil, let s = decode(part) {
            text = s
        }
        for child in part.parts ?? [] { walk(child, html: &html, text: &text, attachments: &attachments) }
    }

    private static func decode(_ part: Part) -> String? {
        guard let b64 = part.body?.data else { return nil }
        var s = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let data = Data(base64Encoded: s) else { return nil }
        let enc = charset(part.header("Content-Type"))
        return String(data: data, encoding: enc) ?? String(data: data, encoding: .isoLatin1)
    }

    /// `text/html; charset="windows-1252"` → .windowsCP1252 (defaults to UTF-8)
    private static func charset(_ contentType: String) -> String.Encoding {
        guard let r = contentType.range(of: "charset=", options: .caseInsensitive) else { return .utf8 }
        let name = contentType[r.upperBound...]
            .split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")) ?? "utf-8"
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return .utf8 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}
