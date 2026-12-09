import AppKit
import CryptoKit
import Foundation
import Network
import Security

/// The Hugging Face OAuth app registered for RxLab's Mac apps (huggingface.co/settings/applications).
/// A public client: PKCE, no secret. Sign-in completes on a fixed loopback port registered as its redirect URL.
enum HuggingFaceOAuth {
    static let clientID = "1473d348-300d-4581-a775-33cf2743f64c"
    static let callbackPort: UInt16 = 47617
    static let callbackURL = "http://localhost:\(callbackPort)/oauth/callback"
    static let authorizeURL = URL(string: "https://huggingface.co/oauth/authorize")!
    static let tokenURL = URL(string: "https://huggingface.co/oauth/token")!
    static let whoAmIURL = URL(string: "https://huggingface.co/api/whoami-v2")!
    /// Profile for the account row and public gated repositories the user was granted.
    static let scopes = "openid profile read-repos gated-repos"

    static func authorize(redirectURI: String = callbackURL) -> (url: URL, state: String, verifier: String) {
        let state = UUID().uuidString
        let verifier = UUID().uuidString + UUID().uuidString
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return (components.url!, state, verifier)
    }
}

/// The signed-in account's token, kept in this Mac's Keychain. Downloads and Hub requests share one refresh.
actor HuggingFaceCredentials {
    static let shared = HuggingFaceCredentials()

    struct Tokens: Codable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static let service = "app.rxlab.LyricStudio.huggingface"
    private var cached: Tokens?
    private var loaded = false
    private var refresh: Task<Tokens, Error>?

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "default"]
    }

    func save(_ tokens: Tokens) throws {
        let data = try JSONEncoder().encode(tokens)
        var status = SecItemUpdate(Self.query() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.query()
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure("Could not save the Hugging Face sign-in to Keychain.") }
        cached = tokens
        loaded = true
    }

    func clear() {
        refresh?.cancel()
        refresh = nil
        SecItemDelete(Self.query() as CFDictionary)
        cached = nil
        loaded = true
    }

    private func current() -> Tokens? {
        if !loaded {
            loaded = true
            var query = Self.query()
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
                cached = try? JSONDecoder().decode(Tokens.self, from: data)
            }
        }
        return cached
    }

    /// The token to send, refreshed shortly before it expires. Nil when signed out.
    func accessToken() async throws -> String? {
        guard let tokens = current() else { return nil }
        if let refresh { return try await refresh.value.accessToken }
        guard let expires = tokens.expiresAt, expires.timeIntervalSinceNow < 60,
              let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else { return tokens.accessToken }
        let task = Task { try await Self.requestTokens(["grant_type": "refresh_token", "refresh_token": refreshToken], previousRefresh: refreshToken) }
        refresh = task
        defer { refresh = nil }
        let renewed = try await task.value
        try save(renewed)
        return renewed.accessToken
    }

    static func requestTokens(_ fields: [String: String], previousRefresh: String? = nil) async throws -> Tokens {
        var request = URLRequest(url: HuggingFaceOAuth.tokenURL, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        var values = fields
        values["client_id"] = HuggingFaceOAuth.clientID
        request.httpBody = Data(values.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)"
        }.joined(separator: "&").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            if fields["grant_type"] == "refresh_token" { throw Failure("Your Hugging Face session expired. Sign in again in Settings → Models.") }
            throw Failure((body?["error_description"] ?? body?["error"]) as? String ?? "Hugging Face did not complete the sign-in.")
        }
        guard let access = body?["access_token"] as? String, !access.isEmpty else { throw Failure("Hugging Face returned an unexpected sign-in response.") }
        return Tokens(accessToken: access, refreshToken: (body?["refresh_token"] as? String) ?? previousRefresh,
                      expiresAt: (body?["expires_in"] as? NSNumber).map { Date().addingTimeInterval($0.doubleValue) })
    }
}

/// Who is signed in to Hugging Face. The summary is kept in defaults so the row shows without a Keychain read.
@MainActor @Observable final class HuggingFaceAccount {
    static let shared = HuggingFaceAccount()
    struct Profile: Codable, Equatable { let username: String; let fullName: String? }

    private(set) var profile: Profile?
    private(set) var signingIn = false
    @ObservationIgnored private var receiver: LoopbackCallback?
    private static let key = "huggingFace.account"

    init() { profile = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Profile.self, from: $0) } }

    /// Authorization code flow with PKCE in the default browser.
    func signIn() async throws {
        receiver?.stop()
        let receiver = LoopbackCallback(port: HuggingFaceOAuth.callbackPort)
        self.receiver = receiver
        signingIn = true
        defer { receiver.stop(); if self.receiver === receiver { self.receiver = nil }; signingIn = false }
        let (url, state, verifier) = HuggingFaceOAuth.authorize()
        let callback = try await receiver.wait(path: "/oauth/callback") { NSWorkspace.shared.open(url) }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = items.first(where: { $0.name == "error" })?.value {
            throw HuggingFaceCredentials.Failure(items.first { $0.name == "error_description" }?.value ?? error)
        }
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw HuggingFaceCredentials.Failure("Hugging Face returned an unexpected sign-in response.")
        }
        let tokens = try await HuggingFaceCredentials.requestTokens([
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": HuggingFaceOAuth.callbackURL,
        ])
        let profile = try await Self.fetchProfile(token: tokens.accessToken)
        try await HuggingFaceCredentials.shared.save(tokens)
        set(profile)
    }

    func cancelSignIn() { receiver?.stop(); receiver = nil; signingIn = false }

    func signOut() async {
        await HuggingFaceCredentials.shared.clear()
        set(nil)
    }

    private func set(_ profile: Profile?) {
        self.profile = profile
        if let profile, let data = try? JSONEncoder().encode(profile) { UserDefaults.standard.set(data, forKey: Self.key) }
        else { UserDefaults.standard.removeObject(forKey: Self.key) }
    }

    nonisolated static func fetchProfile(token: String) async throws -> Profile {
        var request = URLRequest(url: HuggingFaceOAuth.whoAmIURL, timeoutInterval: 30)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? String else { throw HuggingFaceCredentials.Failure("Hugging Face rejected the sign-in.") }
        return Profile(username: name, fullName: object["fullname"] as? String)
    }
}

/// Receives one OAuth redirect on 127.0.0.1 and answers the browser with a short page.
final class LoopbackCallback: @unchecked Sendable {
    private let port: UInt16
    private let lock = NSLock()
    private var listener: NWListener?
    private var continuation: CheckedContinuation<URL, Error>?

    init(port: UInt16) { self.port = port }

    func wait(path: String, open: @escaping @MainActor () -> Void) async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch {
            throw HuggingFaceCredentials.Failure("Port \(port) is in use. Close other sign-in windows and try again.")
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { self.continuation = continuation; self.listener = listener }
                listener.newConnectionHandler = { [weak self] connection in self?.handle(connection, path: path) }
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: Task { @MainActor in open() }
                    case .failed: self?.finish(.failure(HuggingFaceCredentials.Failure("Port \(self?.port ?? 0) is in use. Close other sign-in windows and try again.")))
                    default: break
                    }
                }
                listener.start(queue: .global(qos: .userInitiated))
            }
        } onCancel: { self.stop() }
    }

    private func handle(_ connection: NWConnection, path: String) {
        connection.start(queue: .global(qos: .userInitiated))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            let head = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let target = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let url = URL(string: "http://localhost:\(self?.port ?? 0)" + target)
            let matched = url?.path == path
            let page = matched ? "Signed in. You can return to Lyric Studio." : "Not found"
            let response = "HTTP/1.1 \(matched ? "200 OK" : "404 Not Found")\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            if matched, let url { self?.finish(.success(url)) }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<URL, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
        stop()
    }

    func stop() {
        let (listener, continuation) = lock.withLock { () -> (NWListener?, CheckedContinuation<URL, Error>?) in
            defer { self.listener = nil; self.continuation = nil }
            return (self.listener, self.continuation)
        }
        listener?.cancel()
        continuation?.resume(throwing: CancellationError())
    }
}

/// Never forward the Hub token to the pre-signed storage hosts that file downloads redirect to.
final class HuggingFaceRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = HuggingFaceRedirectGuard()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Self.stripping(request, from: task.originalRequest)
    }
    static func stripping(_ request: URLRequest, from original: URLRequest?) -> URLRequest {
        guard request.url?.host != original?.url?.host else { return request }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: "Authorization")
        return copy
    }
}

// MARK: Hub API

struct HubFile: Codable, Hashable, Sendable {
    var path: String
    /// Nil when the Hub did not report it.
    var size: Int64?
    /// The Git LFS SHA-256 of large files, verified after download.
    var sha256: String?
}

struct HubSearchResult: Identifiable, Hashable, Sendable {
    let id: String
    let pipelineTag: String?
    let downloads: Int
    let likes: Int
    let gated: Bool
    let libraryName: String?
}

/// A repository resolved to a fixed commit, with what is needed to plan a download.
struct HubRepository: Sendable, Equatable {
    var id: String
    var revision: String
    var pipelineTag: String?
    var gated: Bool
    var libraryName: String?
    var tags: [String]
    var files: [HubFile]
    /// The README at `revision`; nil when the repository has none.
    var card: String?
    /// config.json / model_index.json at `revision`, when present.
    var configuration: String?
}

enum HubError: LocalizedError, Equatable {
    case signInRequired(String)
    case accessRequired(String)
    case notFound(String)
    case http(Int)
    case invalidLink

    var errorDescription: String? {
        switch self {
        case .signInRequired(let repo): "\(repo) is a restricted repository. Sign in to Hugging Face in Settings → Models, then retry."
        case .accessRequired(let repo): "Your Hugging Face account has not been granted access to \(repo). Open the repository page, accept its terms, then retry."
        case .notFound(let repo): "\(repo) was not found on Hugging Face."
        case .http(let status): "Hugging Face returned HTTP \(status). Check your connection and retry."
        case .invalidLink: "Enter a Hugging Face model name such as owner/model, or a huggingface.co link."
        }
    }
}

enum HuggingFaceHub {
    static let base = URL(string: "https://huggingface.co")!

    /// `owner/name` from a name or any huggingface.co model link (including /tree/<rev> and /blob/<rev>/file).
    static func reference(from text: String) -> (repo: String, revision: String?)? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var revision: String?
        if let url = URL(string: value), let host = url.host?.lowercased() {
            guard host == "huggingface.co" || host == "www.huggingface.co" || host == "hf.co" else { return nil }
            var parts = url.path.split(separator: "/").map(String.init)
            if parts.first == "models" { parts.removeFirst() }
            guard parts.count >= 2 else { return nil }
            if parts.count >= 4, ["tree", "blob", "resolve"].contains(parts[2]) { revision = parts[3] }
            value = parts[0] + "/" + parts[1]
        }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && part != ".." && part.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        }) else { return nil }
        return (value, revision)
    }

    static func search(_ query: String, task: String? = nil, tag: String? = nil, limit: Int = 40) async throws -> [HubSearchResult] {
        var components = URLComponents(url: base.appending(path: "api/models"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "sort", value: "downloads"), URLQueryItem(name: "direction", value: "-1"),
                     URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "full", value: "false")]
        for field in ["pipeline_tag", "downloads", "likes", "gated", "library_name"] { items.append(URLQueryItem(name: "expand[]", value: field)) }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { items.append(URLQueryItem(name: "search", value: trimmed)) }
        if let task { items.append(URLQueryItem(name: "pipeline_tag", value: task)) }
        if let tag { items.append(URLQueryItem(name: "filter", value: tag)) }
        components.queryItems = items
        let (data, _) = try await get(components.url!, repo: trimmed)
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw HubError.http(0) }
        return rows.compactMap { row in
            guard let id = row["id"] as? String ?? row["modelId"] as? String else { return nil }
            return HubSearchResult(id: id, pipelineTag: row["pipeline_tag"] as? String, downloads: row["downloads"] as? Int ?? 0,
                                   likes: row["likes"] as? Int ?? 0, gated: isGated(row["gated"]), libraryName: row["library_name"] as? String)
        }
    }

    static func isGated(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let text = value as? String { return text != "false" && !text.isEmpty }
        return false
    }

    /// Resolves `revision` (a branch, tag or commit; main by default) to its commit and reads the repository at that commit.
    static func repository(_ id: String, revision: String? = nil) async throws -> HubRepository {
        let ref = revision ?? "main"
        let (data, _) = try await get(base.appending(path: "api/models/\(id)/revision/\(ref)"), repo: id)
        guard let info = try JSONSerialization.jsonObject(with: data) as? [String: Any], let sha = info["sha"] as? String else {
            throw HubError.http(0)
        }
        let files = try await tree(id, revision: sha)
        var repository = HubRepository(id: id, revision: sha, pipelineTag: info["pipeline_tag"] as? String, gated: isGated(info["gated"]),
                                       libraryName: info["library_name"] as? String, tags: info["tags"] as? [String] ?? [], files: files)
        if files.contains(where: { $0.path.caseInsensitiveCompare("README.md") == .orderedSame }) {
            repository.card = try? await text(id, revision: sha, path: "README.md")
        }
        for name in ["model_index.json", "config.json"] where files.contains(where: { $0.path == name }) {
            if let configuration = try? await text(id, revision: sha, path: name) { repository.configuration = configuration; break }
        }
        return repository
    }

    static func tree(_ id: String, revision: String) async throws -> [HubFile] {
        var components = URLComponents(url: base.appending(path: "api/models/\(id)/tree/\(revision)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "recursive", value: "true"), URLQueryItem(name: "expand", value: "false")]
        var next: URL? = components.url
        var files: [HubFile] = []
        while let url = next, files.count < 5_000 {
            let (data, response) = try await get(url, repo: id)
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw HubError.http(0) }
            for row in rows where row["type"] as? String == "file" {
                guard let path = row["path"] as? String else { continue }
                let lfs = row["lfs"] as? [String: Any]
                files.append(HubFile(path: path, size: (row["size"] as? NSNumber)?.int64Value, sha256: lfs?["oid"] as? String))
            }
            next = nextPage(response.value(forHTTPHeaderField: "Link"))
        }
        return files
    }

    static func nextPage(_ header: String?) -> URL? {
        guard let header else { return nil }
        for link in header.split(separator: ",") where link.contains("rel=\"next\"") {
            guard let open = link.firstIndex(of: "<"), let close = link.firstIndex(of: ">") else { continue }
            return URL(string: String(link[link.index(after: open)..<close]))
        }
        return nil
    }

    static func fileURL(_ id: String, revision: String, path: String) -> URL {
        base.appending(path: "\(id)/resolve/\(revision)/\(path)")
    }

    static func text(_ id: String, revision: String, path: String) async throws -> String {
        let (data, _) = try await get(fileURL(id, revision: revision, path: path), repo: id)
        return String(decoding: data.prefix(2_000_000), as: UTF8.self)
    }

    /// Strips the YAML metadata a model card starts with.
    static func cardBody(_ markdown: String) -> String {
        guard markdown.hasPrefix("---") else { return markdown }
        let lines = markdown.components(separatedBy: "\n")
        guard let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return markdown }
        return lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func authorized(_ url: URL) async throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 60)
        if let token = try await HuggingFaceCredentials.shared.accessToken() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    static func get(_ url: URL, repo: String) async throws -> (Data, HTTPURLResponse) {
        let request = try await authorized(url)
        let (data, response) = try await URLSession.shared.data(for: request, delegate: HuggingFaceRedirectGuard.shared)
        guard let http = response as? HTTPURLResponse else { throw HubError.http(0) }
        try check(http, repo: repo, signedIn: request.value(forHTTPHeaderField: "Authorization") != nil)
        return (data, http)
    }

    static func check(_ http: HTTPURLResponse, repo: String, signedIn: Bool) throws {
        switch http.statusCode {
        case 200..<300, 206: return
        case 401: throw signedIn ? HubError.accessRequired(repo) : HubError.signInRequired(repo)
        case 403: throw HubError.accessRequired(repo)
        case 404: throw HubError.notFound(repo)
        default: throw HubError.http(http.statusCode)
        }
    }
}
