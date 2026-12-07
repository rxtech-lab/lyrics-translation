import Foundation
import RxAgentSDK

extension AgentSetting {
    func toolPermissions(fallback: any PermissionResolving) -> (mode: PermissionMode, resolver: any PermissionResolving) {
        // ACP adapters send approval requests back to the host even in bypass mode.
        if provider == "ACP" { return (.bypassPermissions, AllowAllPermissions()) }
        return (.default, fallback)
    }

    func client(imageGeneration: Bool = false, toolTimeoutSeconds: Int? = nil) throws -> any AgentClient {
        switch provider {
        case "Flowcy":
            throw PipelineError.invalid("Flowcy supports text-only translation steps. Choose a storyboard agent for tool-based planning.")
        case "Claude Code":
            return ClaudeCodeClient()
        case "ACP":
            if let client = try installedACPClient() { return client.makeClient() }
            return ACPClient(binaryFile: URL(fileURLWithPath: executable), args: legacyArguments)
        default:
            var overrides = imageGeneration ? ["features.image_generation=true"] : []
            if let toolTimeoutSeconds {
                overrides.append("mcp_servers.\(LocalToolServer.serverName).tool_timeout_sec=\(toolTimeoutSeconds)")
            }
            return CodexClient(configOverrides: overrides)
        }
    }

    /// Earlier documents stored the launch path and arguments instead of a registry ID.
    fileprivate var legacyArguments: [String] { arguments.split(separator: "\n").map(String.init) }

    fileprivate func installedACPClient() throws -> InstalledACPClient? {
        guard let acpClientID else {
            guard executable.hasPrefix("/") else {
                throw PipelineError.invalid("Choose an installed ACP client, or install one in Settings.")
            }
            return nil
        }
        guard let client = InstalledACPClient.lookup(acpClientID) else {
            throw PipelineError.invalid("The selected ACP client (\(acpClientID)) is unavailable. Reinstall it in Settings or choose another client.")
        }
        return client
    }
}

enum ProviderModels {
    static func load(_ setting: AgentSetting) async throws -> [AgentModelOption] {
        guard setting.provider == "ACP" else { return try await setting.client().availableModels() }
        if let client = try setting.installedACPClient() { return try await client.models() }
        return try await ACPConnection.models(executable: setting.executable, arguments: setting.legacyArguments)
    }

    static func parse(_ result: JSONValue) -> [AgentModelOption] {
        var options: [AgentModelOption] = []
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["category"]?.stringValue == "model", config["type"]?.stringValue == "select" else { continue }
            options = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { value in
                    guard let id = value["value"]?.stringValue, !id.isEmpty else { return nil }
                    return AgentModelOption(id: id, displayName: value["name"]?.stringValue ?? id, modelDescription: value["description"]?.stringValue)
                }
            }
            if !options.isEmpty { break }
        }
        if options.isEmpty {
            options = (result["models"]?["availableModels"]?.arrayValue ?? []).compactMap { value in
                guard let id = value["modelId"]?.stringValue, !id.isEmpty else { return nil }
                return AgentModelOption(id: id, displayName: value["name"]?.stringValue ?? id, modelDescription: value["description"]?.stringValue)
            }
        }
        var seen = Set<String>()
        return options.filter { seen.insert($0.id).inserted }
    }
}
