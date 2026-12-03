import AppKit
import RxAgentSDK
import Security

struct ACPAuthMethod: Hashable, Sendable, Identifiable {
    struct EnvVar: Hashable, Sendable {
        var name: String
        var label: String?
        var secret: Bool
        var optional: Bool

        init(name: String, label: String? = nil, secret: Bool = true, optional: Bool = false) {
            self.name = name
            self.label = label
            self.secret = secret
            self.optional = optional
        }
    }

    enum Kind: Hashable, Sendable {
        /// The agent runs the flow itself when the client calls `authenticate`.
        case agent
        /// The client supplies credentials as environment variables at launch.
        case envVar(vars: [EnvVar], link: String?)
        /// The user signs in interactively by running the agent in a terminal.
        /// `command == nil` means "the agent's own launch command".
        case terminal(command: String?, args: [String], env: [String: String])
    }

    var id: String
    var name: String
    var description: String?
    var kind: Kind

    init(id: String, name: String, description: String? = nil, kind: Kind = .agent) {
        self.id = id
        self.name = name
        self.description = description
        self.kind = kind
    }

    /// Parses `authMethods` from an `initialize` result. Unknown method
    /// types are dropped so the UI never offers a flow it can't run.
    static func parse(initializeResult: JSONValue) -> [ACPAuthMethod] {
        guard let methods = initializeResult["authMethods"]?.arrayValue else { return [] }
        return methods.compactMap(parse(method:))
    }

    /// ACP permits `logout` only when the agent advertises this capability.
    static func supportsLogout(initializeResult: JSONValue) -> Bool {
        initializeResult["agentCapabilities"]?["auth"]?["logout"]?.objectValue != nil
    }

    static func parse(method value: JSONValue) -> ACPAuthMethod? {
        guard let id = value["id"]?.stringValue, !id.isEmpty else { return nil }
        let name = value["name"]?.stringValue ?? id
        let description = value["description"]?.stringValue

        switch value["type"]?.stringValue ?? "agent" {
        case "agent":
            if let terminal = value["_meta"]?["terminal-auth"], terminal.objectValue != nil {
                return ACPAuthMethod(
                    id: id,
                    name: terminal["label"]?.stringValue ?? name,
                    description: description,
                    kind: .terminal(
                        command: terminal["command"]?.stringValue,
                        args: stringArray(terminal["args"]),
                        env: stringMap(terminal["env"])
                    )
                )
            }
            return ACPAuthMethod(id: id, name: name, description: description)
        case "env_var":
            var vars: [EnvVar] = (value["vars"]?.arrayValue ?? []).compactMap { item in
                guard let varName = item["name"]?.stringValue, !varName.isEmpty else { return nil }
                return EnvVar(
                    name: varName,
                    label: item["label"]?.stringValue,
                    secret: item["secret"]?.boolValue ?? true,
                    optional: item["optional"]?.boolValue ?? false
                )
            }
            if vars.isEmpty, let varName = value["varName"]?.stringValue, !varName.isEmpty {
                vars = [EnvVar(name: varName)]
            }
            guard !vars.isEmpty else { return nil }
            return ACPAuthMethod(
                id: id, name: name, description: description,
                kind: .envVar(vars: vars, link: value["link"]?.stringValue)
            )
        case "terminal":
            return ACPAuthMethod(
                id: id, name: name, description: description,
                kind: .terminal(command: nil, args: stringArray(value["args"]), env: stringMap(value["env"]))
            )
        default:
            return nil
        }
    }

    private static func stringArray(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func stringMap(_ value: JSONValue?) -> [String: String] {
        (value?.objectValue ?? [:]).compactMapValues(\.stringValue)
    }
}

enum ACPAccount {
    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.rxlab.LyricStudio.acp",
         kSecAttrAccount as String: id]
    }

    static func credentials(for id: String) -> [String: String] {
        var query = query(id)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    static func clear(_ id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ACPFailure("Could not clear the client credentials from Keychain.") }
    }

    static func save(_ values: [String: String], for id: String) throws {
        let data = try JSONEncoder().encode(values)
        var item = query(id)
        var status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ACPFailure("Could not save the client credentials in Keychain.") }
    }
}

extension InstalledACPClient {
    private var isOpenCode: Bool { id == "opencode" || id == "opencode-v2" }

    func authMethods() async throws -> [ACPAuthMethod] {
        if id == "cursor" {
            return [.init(id: "cursor_login", name: "Cursor Login", kind: .terminal(command: "cursor-agent", args: ["login"], env: [:]))]
        }
        if isOpenCode {
            return [
                .init(id: "opencode-account", name: "OpenCode Account",
                      kind: .terminal(command: "opencode", args: ACPAuthenticationCommands.openCodeAccountAuthArguments(version: version), env: [:])),
                .init(id: "opencode-api-key", name: "OpenCode API Key",
                      kind: .envVar(vars: [.init(name: "OPENCODE_API_KEY", label: "API key")], link: "https://opencode.ai/auth")),
                .init(id: "opencode-providers", name: "Other Providers", kind: .terminal(command: "opencode", args: ["auth", "login"], env: [:]))
            ]
        }
        return try await rpc { _, info in ACPAuthMethod.parse(initializeResult: info) }
    }

    func signIn(_ method: ACPAuthMethod, values: [String: String] = [:]) async throws {
        switch method.kind {
        case let .envVar(vars, _):
            var credentials: [String: String] = [:]
            for field in vars {
                let value = values[field.name] ?? ""
                guard !value.isEmpty || field.optional else { throw ACPFailure("Enter \(field.label ?? field.name).") }
                if !value.isEmpty { credentials[field.name] = value }
            }
            try ACPAccount.save(credentials, for: id)
        case let .terminal(command, args, env):
            let argv = ACPAuthenticationCommands.terminalLoginCommand(executable: executable, launchArgs: arguments, extraArgs: [], command: command, args: args)
            try await terminal(argv, environment: environment.merging(env) { _, new in new })
            try ACPAccount.clear(id)
        case .agent:
            _ = try await rpc(timeout: .seconds(300)) { connection, _ in
                try await connection.request("authenticate", params: .object(["methodId": .string(method.id)]))
            }
            try ACPAccount.clear(id)
        }
        UserDefaults.standard.set(method.id, forKey: "acp.lastAuthMethod.\(id)")
        await ACPRegistryStore.shared.clientChanged(id)
    }

    func signOut() async throws {
        if !ACPAccount.credentials(for: id).isEmpty {
            try ACPAccount.clear(id)
        } else if id == "cursor" {
            let argv = ACPAuthenticationCommands.terminalLoginCommand(executable: executable, launchArgs: arguments, extraArgs: [], command: "cursor-agent", args: ["logout"])
            try await terminal(argv, environment: environment)
        } else if isOpenCode {
            let account = UserDefaults.standard.string(forKey: "acp.lastAuthMethod.\(id)") == "opencode-account"
            let args = account ? ACPAuthenticationCommands.openCodeAccountAuthArguments(version: version, action: "logout") : ["auth", "logout"]
            let argv = ACPAuthenticationCommands.terminalLoginCommand(executable: executable, launchArgs: arguments, extraArgs: [], command: "opencode", args: args)
            try await terminal(argv, environment: environment)
        } else {
            _ = try await rpc { connection, info in
                guard ACPAuthMethod.supportsLogout(initializeResult: info) else {
                    throw ACPFailure("\(name) does not advertise ACP logout. Use the client’s own account settings to sign out.")
                }
                return try await connection.request("logout", params: .object([:]))
            }
        }
        UserDefaults.standard.removeObject(forKey: "acp.lastAuthMethod.\(id)")
        await ACPRegistryStore.shared.clientChanged(id)
    }

    private func rpc<T: Sendable>(timeout: Duration = .seconds(90), _ body: @escaping @Sendable (JSONRPCConnection, JSONValue) async throws -> T) async throws -> T {
        try await ACPConnection.withClient(executable: executable, arguments: arguments, environment: launchEnvironment, timeout: timeout, body)
    }

    private func terminal(_ argv: [String], environment: [String: String]) async throws {
        // Terminal owns the TTY. Only non-secret launch settings are included in this private, temporary script.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "LyricStudio-ACP-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let script = folder.appending(path: "Account.command")
        let status = folder.appending(path: "status")
        var exports = environment
        if let path = await ShellEnvironment.shared.environment()["PATH"] { exports["PATH"] = path }
        let quote = ACPAuthenticationCommands.shellQuoted
        let commands = exports.keys.sorted().compactMap { key -> String? in
            guard key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil, let value = exports[key] else { return nil }
            return "export \(key)=\(quote(value))"
        }
        let lines = ["#!/bin/zsh", "cd ~", "trap 'exit 130' HUP INT TERM",
                     "status_file=\(quote(status.path))", "trap 'print -r -- $? > \"$status_file\"' EXIT"]
            + commands + [argv.map(quote).joined(separator: " ")]
        try Data(lines.joined(separator: "\n").utf8).write(to: script, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let terminalApp = try await MainActor.run {
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                throw ACPFailure("Terminal is unavailable.")
            }
            return app
        }
        _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminalApp, configuration: .init())
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        while ContinuousClock.now < deadline {
            if let contents = try? String(contentsOf: status, encoding: .utf8), let code = Int(contents.trimmingCharacters(in: .whitespacesAndNewlines)) {
                guard code == 0 else { throw ACPFailure("The account command exited with status \(code).") }
                return
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw ACPFailure("The account command timed out. Check the Terminal window.")
    }
}

enum ACPConnection {
    static func models(executable: String, arguments: [String], environment: [String: String] = [:]) async throws -> [AgentModelOption] {
        try await withClient(executable: executable, arguments: arguments, environment: environment, timeout: .seconds(45)) { connection, _ in
            let result = try await connection.request("session/new", params: .object([
                "cwd": .string(FileManager.default.temporaryDirectory.path), "mcpServers": .array([])
            ]))
            return ProviderModels.parse(result)
        }
    }

    static func withClient<T: Sendable>(
        executable: String, arguments: [String], environment: [String: String], timeout: Duration,
        _ body: @escaping @Sendable (JSONRPCConnection, JSONValue) async throws -> T
    ) async throws -> T {
        let env = await ShellEnvironment.shared.environment().merging(environment) { _, override in override }
        try Task.checkCancellation()
        let process = try ManagedProcess.launch(executable: executable, arguments: arguments, environment: env,
                                                workingDirectory: FileManager.default.temporaryDirectory.path)
        let connection = JSONRPCConnection(process: process)
        await connection.start()
        do {
            let value = try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask {
                    let info = try await connection.request("initialize", params: .object([
                        "protocolVersion": .number(1),
                        "clientCapabilities": .object(["_meta": .object(["terminal-auth": .bool(true)])])
                    ]))
                    return try await body(connection, info)
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw ACPFailure("The ACP client timed out.")
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            await connection.close()
            await process.terminate()
            return value
        } catch {
            await connection.close()
            await process.terminate()
            if let error = error as? JSONRPCConnection.JSONRPCError { throw ACPFailure(error.message) }
            throw error
        }
    }
}
