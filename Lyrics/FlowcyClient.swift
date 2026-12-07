import Foundation
import Observation
import OSLog
import RxAuthSwift

@MainActor enum LyricAccount {
    static let storage = KeychainTokenStorage(serviceName: "app.rxlab.LyricStudio.auth")
    private static var existingManager: OAuthManager?
    static func manager() throws -> OAuthManager {
        if let existingManager { return existingManager }
        guard let client = Bundle.main.object(forInfoDictionaryKey: "RxAuthClientID") as? String,
              !client.isEmpty, !client.contains("$(") else { throw FlowcyError("Configure LyricStudio’s RxAuth client before signing in.") }
        let configuration = RxAuthConfiguration(
            issuer: "https://auth.rxlab.app", clientID: client,
            redirectURI: "lyricstudio://oauth-callback", scopes: ["openid", "read:profile", "read:email"],
            passkeyChallengePath: "/api/oauth/passkey/authenticate/options",
            passkeyVerificationPath: "/api/oauth/passkey/authenticate/verify",
            passkeyRegistrationChallengePath: "/api/oauth/passkey/register/options",
            passkeyRegistrationVerificationPath: "/api/oauth/passkey/register/verify",
            passkeyUpgradeChallengePath: "/api/oauth/passkey/upgrade/options",
            passkeyUpgradeVerificationPath: "/api/oauth/passkey/upgrade/verify",
            passkeyAccountCreationOptionsPath: "/api/oauth/passkey/account-creation/options",
            passkeyAccountCreationVerifyPath: "/api/oauth/passkey/account-creation/verify",
            passkeyRelyingPartyIdentifier: "rxlab.app",
            keychainServiceName: "app.rxlab.LyricStudio.auth"
        )
        let auth = OAuthManager(configuration: configuration, tokenStorage: storage)
        existingManager = auth
        return auth
    }
}

enum FlowcyCapability: String, CaseIterable {
    case translation, image, video

    var title: String { rawValue.capitalized }
    var key: String { "flowcy.model." + rawValue }
    var savedModelID: String { UserDefaults.standard.string(forKey: key) ?? "" }

    func includes(_ model: FlowcyModel) -> Bool {
        switch self {
        case .translation: ["chat", "work"].contains(model.capability)
        case .image: model.capability == "image"
        case .video: model.capability == "video" && ["google", "gateway"].contains(model.provider)
        }
    }
}

struct FlowcyModel: Decodable, Identifiable, Sendable {
    let id: String
    let displayName: String?
    let capability: String
    let provider: String
    var name: String { displayName ?? id }
}

struct FlowcyError: LocalizedError {
    let message: String
    let status: Int?
    init(_ message: String, status: Int? = nil) { self.message = message; self.status = status }
    var errorDescription: String? { message }

    static let signIn = FlowcyError("Sign in to Flowcy in Settings, then retry.", status: 401)
    static let interrupted = FlowcyError("Flowcy did not finish this step. Resume the translation to retry.")
    static func response(_ response: HTTPURLResponse, body: Data) -> Self {
        struct Reply: Decodable { let error: String?; let code: String? }
        let reply = try? JSONDecoder().decode(Reply.self, from: body)
        let reason = reply?.error ?? "Flowcy returned HTTP \(response.statusCode)."
        let message: String
        switch response.statusCode {
        case 300...399: message = "Flowcy redirected the request. Check the service address and retry."
        case 401: return .signIn
        case 403 where reason.localizedCaseInsensitiveContains("sign-in"): return .signIn
        case 429:
            if let seconds = response.value(forHTTPHeaderField: "Retry-After"), reply?.code != "allowance_exhausted" {
                message = "\(reason) Retry in \(seconds) seconds."
            } else {
                message = "\(reason) Check your Flowcy allowance or retry after it resets."
            }
        case 400 where reply?.code == "model_not_allowed":
            message = "\(reason) Review the selected model in Flowcy Settings."
        case 403 where reason.localizedCaseInsensitiveContains("model"):
            message = "\(reason) Choose an available model in Flowcy Settings."
        case 500...599: message = "\(reason) Retry when the service is available."
        default: message = reason
        }
        return FlowcyError(message, status: response.statusCode)
    }
}

/// A text-only NDJSON response becomes usable after the server's settlement and finish event.
struct FlowcyTextStream {
    private(set) var finished = false
    private(set) var text = ""

    mutating func consume(_ line: String) throws -> String? {
        struct Event: Decodable { let type: String; let text: String? }
        guard !line.isEmpty else { return nil }
        guard !finished, let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)) else {
            throw FlowcyError.interrupted
        }
        switch event.type {
        case "text":
            guard let delta = event.text else { throw FlowcyError.interrupted }
            text += delta
            return delta
        case "finish": finished = true; return nil
        default: throw FlowcyError.interrupted
        }
    }

    func result() throws -> String {
        guard finished, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FlowcyError.interrupted }
        return text
    }
}

// These API routes return JSON and NDJSON directly. Only the separate, unsigned clip
// download follows its storage URL. Never replay a bearer or a paid POST on a redirect.
final class FlowcyAPIRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static let shared = FlowcyAPIRedirectPolicy()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

@MainActor @Observable final class FlowcyClient {
    static let shared = FlowcyClient()
    private static let mediaLog = Logger(subsystem: "app.rxlab.LyricStudio", category: "FlowcyMedia")
    #if DEBUG
    static let server = URL(string: "http://localhost:3000")!
    #else
    static let server = URL(string: "https://www.flowcy.dev")!
    #endif

    private let session: URLSession
    private let storage: any TokenStorageProtocol
    private let defaults: UserDefaults

    init(session: URLSession = .shared, storage: any TokenStorageProtocol = LyricAccount.storage, defaults: UserDefaults = .standard) {
        self.session = session
        self.storage = storage
        self.defaults = defaults
    }

    private(set) var catalog: [FlowcyModel] = []
    private(set) var catalogLoaded = false
    private(set) var accountName: String?
    @ObservationIgnored private var profile: (token: String, user: User)?
    @ObservationIgnored private var refreshTask: Task<Void, Error>?
    var hasSession: Bool { storage.getAccessToken() != nil || storage.getRefreshToken() != nil }

    func models(for capability: FlowcyCapability) -> [FlowcyModel] {
        var seen = Set<String>()
        return catalog.filter { capability.includes($0) && seen.insert($0.id).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func cachedModel(_ capability: FlowcyCapability) -> FlowcyModel? {
        models(for: capability).first { $0.id == defaults.string(forKey: capability.key) }
    }

    private static let lastVideoModelKey = "flowcy.lastVideoModel"

    func retryVideoModelID(previousRequest: String? = nil) -> String {
        defaults.string(forKey: Self.lastVideoModelKey) ?? previousRequest ?? defaults.string(forKey: FlowcyCapability.video.key) ?? ""
    }

    func videoGenerationModel(id: String? = nil) async throws -> FlowcyModel {
        let model = try await selectedModel(.video, id: id)
        defaults.set(model.id, forKey: Self.lastVideoModelKey)
        return model
    }

    func accountID() async throws -> String { try await credentials().user.id }

    private func credentials() async throws -> (token: String, user: User) {
        if storage.getAccessToken() == nil || storage.isTokenExpired() {
            guard storage.getRefreshToken() != nil else { throw FlowcyError.signIn }
            if let refreshTask { try await refreshTask.value }
            else {
                let task = Task { try await LyricAccount.manager().refreshTokenIfNeeded() }
                refreshTask = task
                defer { refreshTask = nil }
                do { try await task.value } catch {
                    if !hasSession { throw FlowcyError.signIn }
                    throw error
                }
            }
        }
        guard let token = storage.getAccessToken() else { throw FlowcyError.signIn }
        if let profile, profile.token == token { return profile }
        // Userinfo resolves the owner of this exact token, including opaque RxAuth tokens.
        var request = URLRequest(url: URL(string: "https://auth.rxlab.app/api/oauth/userinfo")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request, delegate: FlowcyAPIRedirectPolicy.shared)
        try Self.check(response, data)
        let user = try JSONDecoder().decode(User.self, from: data)
        guard token == storage.getAccessToken() else { throw FlowcyError("Your account changed. Retry with the connected account.") }
        if profile?.user.id != user.id { catalog = []; catalogLoaded = false }
        profile = (token, user)
        if let name = user.name, !name.isEmpty, let email = user.email, !email.isEmpty {
            accountName = "\(name) (\(email))"
        } else {
            accountName = [user.email, user.name].compactMap { $0 }.first { !$0.isEmpty } ?? user.id
        }
        return (token, user)
    }

    func refreshCatalog() async throws {
        struct Catalog: Decodable { let models: [FlowcyModel] }
        let account = try await credentials()
        let request = try Self.request(path: "/api/v1/models", token: account.token)
        let (data, response) = try await session.data(for: request, delegate: FlowcyAPIRedirectPolicy.shared)
        try Self.check(response, data)
        let result = try JSONDecoder().decode(Catalog.self, from: data)
        try Task.checkCancellation()
        guard account.token == storage.getAccessToken() else { throw FlowcyError.signIn }
        catalog = result.models
        catalogLoaded = true
    }

    func selectedModel(_ capability: FlowcyCapability, id: String? = nil) async throws -> FlowcyModel {
        try await refreshCatalog()
        let selected = id ?? defaults.string(forKey: capability.key) ?? ""
        guard let model = models(for: capability).first(where: { $0.id == selected }) else {
            let reason = selected.isEmpty ? "Choose a \(capability.rawValue) model" : "Replace the unavailable \(capability.rawValue) model “\(selected)”"
            let settings = capability == .image && id != nil ? "Storyboard Settings" : "Flowcy Settings"
            throw FlowcyError(reason + " in \(settings).")
        }
        return model
    }

    private static func request(path: String, token: String, body: Data? = nil, key: String? = nil) throws -> URLRequest {
        guard path.hasPrefix("/api/v1/"), !path.contains(".."), !path.contains("\\"),
              let url = URL(string: path, relativeTo: server)?.absoluteURL, url.host == server.host else {
            throw FlowcyError("Flowcy returned an invalid request address.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 320)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        if let key { request.setValue(key, forHTTPHeaderField: "Idempotency-Key") }
        return request
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw FlowcyError("Flowcy returned an invalid response.") }
        guard (200..<300).contains(http.statusCode) else { throw FlowcyError.response(http, body: data) }
    }

    func data(path: String, body: Data? = nil, idempotencyKey: String? = nil, accountID: String) async throws -> Data {
        let account = try await credentials()
        guard account.user.id == accountID else { throw FlowcyError("Sign in with the account that started this generation to resume it.") }
        let request = try Self.request(path: path, token: account.token, body: body, key: idempotencyKey)
        let started = ProcessInfo.processInfo.systemUptime
        let (data, response) = try await session.data(for: request, delegate: FlowcyAPIRedirectPolicy.shared)
        if let http = response as? HTTPURLResponse, (500..<600).contains(http.statusCode) {
            let elapsedMS = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            let details = Self.failureLog(request: request, response: http, data: data)
            Self.mediaLog.error("\(details, privacy: .public) elapsed_ms=\(elapsedMS)")
        }
        try Self.check(response, data)
        return data
    }

    /// Only log identifiers and media options. Proxy error pages, prompts, and signed storage URLs can contain private data.
    static func failureLog(request: URLRequest, response: HTTPURLResponse, data: Data) -> String {
        func identifier(_ value: String?) -> String {
            guard let value, value.utf8.count <= 128,
                  value.wholeMatch(of: /[A-Za-z0-9._\/-]+/) != nil
            else { return "-" }
            return value
        }
        let route = request.url?.path ?? ""
        var fields = ["\(request.httpMethod ?? "GET") \(identifier(route))", "host=\(identifier(request.url?.host))", "status=\(response.statusCode)",
                      "request_key=\(identifier(request.value(forHTTPHeaderField: "Idempotency-Key")))"]
        if route == "/api/v1/ai/videos", let body = request.httpBody,
           let options = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            fields.append("model=\(identifier(options["model"] as? String))")
            if let duration = options["duration_seconds"] as? Int { fields.append("duration_s=\(duration)") }
            fields.append("first_frame=\(options["first_frame"] != nil)")
        }
        struct Reply: Decodable { let code: String? }
        let reply = data.count <= 16_384 ? try? JSONDecoder().decode(Reply.self, from: data) : nil
        fields += ["type=\(identifier(response.mimeType))", "code=\(identifier(reply?.code))",
                   "request_id=\(identifier(response.value(forHTTPHeaderField: "X-Request-ID")))",
                   "cf_ray=\(identifier(response.value(forHTTPHeaderField: "CF-Ray")))"]
        return fields.joined(separator: " ")
    }

    func chat(modelID: String?, instructions: String, prompt: String, onText: (String) -> Void) async throws -> String {
        let model = try await selectedModel(.translation, id: modelID)
        let body = try JSONSerialization.data(withJSONObject: [
            "modelId": model.id, "label": model.capability, "tools": [],
            "messages": [["role": "user", "content": instructions + "\n\n" + prompt]]
        ])
        let account = try await credentials()
        var request = try Self.request(path: "/api/v1/agent/chat", token: account.token, body: body)
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: FlowcyAPIRedirectPolicy.shared)
        guard let http = response as? HTTPURLResponse else { throw FlowcyError.interrupted }
        guard (200..<300).contains(http.statusCode) else {
            var errorData = Data()
            for try await byte in bytes { errorData.append(byte); if errorData.count >= 16_384 { break } }
            throw FlowcyError.response(http, body: errorData)
        }
        var stream = FlowcyTextStream()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if let delta = try stream.consume(line) { onText(delta) }
        }
        return try stream.result()
    }
}
