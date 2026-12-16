import AppKit
import CryptoKit
import Foundation
import Network

enum OAuthError: LocalizedError {
    case missingClient
    case cancelled
    case timedOut
    case denied(String)
    case stateMismatch
    case invalidGrant
    case http(Int, String)
    case noRefreshToken

    var errorDescription: String? {
        switch self {
        case .missingClient: return "Add your Google OAuth client ID and secret first."
        case .cancelled: return "Sign-in cancelled."
        case .timedOut: return "Sign-in timed out."
        case .denied(let e): return "Google returned: \(e)"
        case .stateMismatch: return "Sign-in response didn't match the request (state mismatch)."
        case .invalidGrant: return "Google revoked or expired this sign-in. Re-add the account."
        case .http(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .noRefreshToken: return "Google didn't return a refresh token. Remove the app at myaccount.google.com/permissions and try again."
        }
    }
}

struct TokenResponse: Decodable {
    let access_token: String
    let expires_in: Int
    let refresh_token: String?
}

enum OAuth {
    /// gmail.modify is the narrowest scope that can archive, label and trash. It also permits
    /// sending/drafting, which TinyMail never does; it can't permanently delete mail.
    /// gmail.settings.basic lets Nuke create a "from:X → Trash" filter.
    static let scope = "https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/gmail.settings.basic"
    static let authURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    /// Runs the installed-app flow: loopback redirect + PKCE. Returns tokens.
    static func signIn(clientID: String, clientSecret: String, server: LoopbackServer) async throws -> TokenResponse {
        guard !clientID.isEmpty, !clientSecret.isEmpty else { throw OAuthError.missingClient }

        let verifier = randomURLSafe(32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomURLSafe(16)

        let port = try await server.start()
        let redirect = "http://127.0.0.1:\(port)"

        var c = URLComponents(url: authURL, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"),
        ]
        let url = c.url!
        await MainActor.run { _ = NSWorkspace.shared.open(url) }

        let params = try await server.waitForRedirect(timeout: 300)
        if let err = params["error"] { throw OAuthError.denied(err) }
        guard params["state"] == state else { throw OAuthError.stateMismatch }
        guard let code = params["code"] else { throw OAuthError.denied("no code") }

        let tokens: TokenResponse = try await postForm(tokenURL, [
            "client_id": clientID,
            "client_secret": clientSecret,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirect,
        ])
        guard tokens.refresh_token != nil else { throw OAuthError.noRefreshToken }
        return tokens
    }

    static func refresh(clientID: String, clientSecret: String, refreshToken: String) async throws -> TokenResponse {
        try await postForm(tokenURL, [
            "client_id": clientID,
            "client_secret": clientSecret,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token",
        ])
    }

    static func revoke(token: String) async {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncode(["token": token])
        _ = try? await URLSession.shared.data(for: req)
    }

    private static func postForm<T: Decodable>(_ url: URL, _ form: [String: String]) async throws -> T {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncode(form)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if body.contains("invalid_grant") { throw OAuthError.invalidGrant }
            throw OAuthError.http(status, body)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func formEncode(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(form.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&").utf8)
    }

    private static func randomURLSafe(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return Data(b).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// One-shot HTTP listener on 127.0.0.1 that catches Google's OAuth redirect.
/// All mutable state is touched only on `queue`.
final class LoopbackServer: @unchecked Sendable {
    private var listener: NWListener?
    private var continuation: CheckedContinuation<[String: String], Error>?
    private let queue = DispatchQueue(label: "tinymail.loopback")

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }

        final class Once: @unchecked Sendable { var done = false } // only touched on `queue`
        let once = Once()
        return try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let e):
                    once.done = true
                    cont.resume(throwing: e)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func waitForRedirect(timeout: TimeInterval) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.continuation = cont
                self.queue.asyncAfter(deadline: .now() + timeout) { self.finish(.failure(OAuthError.timedOut)) }
            }
        }
    }

    func cancel() {
        queue.async { self.finish(.failure(OAuthError.cancelled)) }
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard let c = continuation else { return }
        continuation = nil
        listener?.cancel()
        listener = nil
        c.resume(with: result)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count > 1 ? String(parts[1]) : "/"
            let comps = URLComponents(string: "http://127.0.0.1\(target)")
            var params: [String: String] = [:]
            comps?.queryItems?.forEach { params[$0.name] = $0.value ?? "" }

            let isCallback = params["code"] != nil || params["error"] != nil
            let html = isCallback
                ? "<html><body style='font-family:-apple-system;text-align:center;padding-top:80px'><h2>TinyMail is connected ✓</h2><p>You can close this tab.</p></body></html>"
                : "<html><body></body></html>"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })

            if isCallback { self.finish(.success(params)) }
        }
    }
}
