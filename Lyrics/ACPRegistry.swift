import CryptoKit
import Foundation
import Observation
import RxAgentSDK

struct ACPRegistryAgent: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let description: String
    let version: String
    let distribution: Distribution

    struct Distribution: Codable, Hashable, Sendable {
        let binary: [String: Binary]?
        let npx: Package?
        let uvx: Package?
    }

    struct Binary: Codable, Hashable, Sendable {
        let archive: URL
        let cmd: String
        let args: [String]?
        let env: [String: String]?
        let sha256: String?
    }

    struct Package: Codable, Hashable, Sendable {
        let package: String
        let args: [String]?
        let env: [String: String]?
    }

    var platformBinary: Binary? {
        #if arch(arm64)
        distribution.binary?["darwin-aarch64"]
        #else
        distribution.binary?["darwin-x86_64"]
        #endif
    }

    var isCompatible: Bool {
        platformBinary != nil || distribution.npx != nil || distribution.uvx != nil
    }
}

struct InstalledACPClient: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let version: String
    let executable: String
    let arguments: [String]
    let environment: [String: String]

    static let root = URL.applicationSupportDirectory.appending(path: "LyricStudio/ACP/clients")

    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]*/) != nil
    }

    static func lookup(_ id: String) -> Self? {
        guard validID(id),
              let data = try? Data(contentsOf: root.appending(path: id).appending(path: "client.json")),
              let client = try? JSONDecoder().decode(Self.self, from: data), client.id == id
        else { return nil }
        return client
    }

    var launchEnvironment: [String: String] {
        environment.merging(ACPAccount.credentials(for: id)) { _, credential in credential }
    }

    func makeClient() -> ACPClient {
        ACPClient(binaryFile: URL(fileURLWithPath: executable), args: arguments, env: launchEnvironment,
                  id: .acp(id), displayName: name)
    }

    func models() async throws -> [AgentModelOption] {
        try await ACPConnection.models(executable: executable, arguments: arguments, environment: launchEnvironment)
    }
}

@MainActor @Observable
final class ACPRegistryStore {
    static let shared = ACPRegistryStore()
    private(set) var installed: [InstalledACPClient]
    private(set) var agents: [ACPRegistryAgent] = []
    private(set) var revision = 0
    private var clientRevisions: [String: Int] = [:]
    private var installing = Set<String>()
    private let snapshot = InstalledACPClient.root.deletingLastPathComponent().appending(path: "registry.json")

    private struct Catalog: Codable { let agents: [ACPRegistryAgent] }

    init() {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: InstalledACPClient.root.path)) ?? []
        installed = entries.compactMap(InstalledACPClient.lookup).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let data = try? Data(contentsOf: snapshot), let catalog = try? JSONDecoder().decode(Catalog.self, from: data) {
            agents = catalog.agents
        }
    }

    func refresh() async throws {
        let url = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        var ids = Set<String>()
        agents = catalog.agents.filter { InstalledACPClient.validID($0.id) && ids.insert($0.id).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Catalog(agents: agents)).write(to: snapshot, options: .atomic)
    }

    func install(_ agent: ACPRegistryAgent) async throws {
        guard InstalledACPClient.validID(agent.id) else { throw ACPFailure("Invalid registry client ID.") }
        guard !installed.contains(where: { $0.id == agent.id }) else { return }
        guard installing.insert(agent.id).inserted else { throw ACPFailure("Installation is already in progress.") }
        defer { installing.remove(agent.id) }
        let client = try await ACPInstaller.install(agent)
        installed.append(client)
        installed.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        clientChanged(client.id)
    }

    func uninstall(_ client: InstalledACPClient) async throws {
        guard InstalledACPClient.validID(client.id), installed.contains(client) else { return }
        let directory = InstalledACPClient.root.appending(path: client.id)
        let removed = InstalledACPClient.root.appending(path: ".uninstalled-" + UUID().uuidString)
        try FileManager.default.moveItem(at: directory, to: removed)
        do {
            try ACPAccount.clear(client.id)
        } catch {
            try FileManager.default.moveItem(at: removed, to: directory)
            throw error
        }
        installed.removeAll { $0.id == client.id }
        UserDefaults.standard.removeObject(forKey: "acp.lastAuthMethod.\(client.id)")
        clientChanged(client.id)
        try await Task.detached(priority: .utility) {
            try FileManager.default.removeItem(at: removed)
        }.value
    }

    func clientRevision(_ id: String) -> Int { clientRevisions[id, default: 0] }

    func clientChanged(_ id: String) {
        clientRevisions[id, default: 0] += 1
        revision += 1
    }
}

struct ACPFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private enum ACPInstaller {
    static func install(_ agent: ACPRegistryAgent) async throws -> InstalledACPClient {
        let fm = FileManager.default
        let directory = InstalledACPClient.root.appending(path: agent.id)
        // The manifest is written last. A directory without it is an interrupted installation.
        if let existing = InstalledACPClient.lookup(agent.id) { return existing }
        if fm.fileExists(atPath: directory.path) { try fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let launch: (URL, [String], [String: String])
            if let binary = agent.platformBinary {
                let payload = directory.appending(path: "payload")
                try fm.createDirectory(at: payload, withIntermediateDirectories: false)
                let file = try await installBinary(binary, in: payload)
                launch = (file, binary.args ?? [], binary.env ?? [:])
            } else if let npm = agent.distribution.npx {
                let file = try await installPackage(npm.package, version: agent.version, in: directory, npm: true)
                launch = (file, npm.args ?? [], npm.env ?? [:])
            } else if let uv = agent.distribution.uvx {
                let file = try await installPackage(uv.package, version: agent.version, in: directory, npm: false)
                launch = (file, uv.args ?? [], uv.env ?? [:])
            } else {
                throw ACPFailure("This client has no distribution for this Mac.")
            }
            try Task.checkCancellation()
            guard fm.isExecutableFile(atPath: launch.0.path) else { throw ACPFailure("The package did not install its advertised executable.") }
            let client = InstalledACPClient(id: agent.id, name: agent.name, version: agent.version, executable: launch.0.path,
                                            arguments: launch.1, environment: launch.2)
            try JSONEncoder().encode(client).write(to: directory.appending(path: "client.json"), options: .atomic)
            return client
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    private static func installBinary(_ binary: ACPRegistryAgent.Binary, in dir: URL) async throws -> URL {
        guard binary.archive.scheme == "https", !binary.cmd.hasPrefix("/"), !binary.cmd.split(separator: "/").contains("..") else {
            throw ACPFailure("The registry contains an invalid binary distribution.")
        }
        let (download, response) = try await URLSession.shared.download(from: binary.archive)
        defer { try? FileManager.default.removeItem(at: download) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        let bytes = try Data(contentsOf: download, options: .mappedIfSafe)
        if let expected = binary.sha256 {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == expected.lowercased() else { throw ACPFailure("The downloaded client did not match the registry checksum.") }
        }
        let file = dir.appending(path: binary.cmd)
        // Some registry entries provide a bare Mach-O executable. BSD tar handles zip and compressed tar distributions.
        let magic = Array(bytes.prefix(4))
        if [[0xcf,0xfa,0xed,0xfe], [0xca,0xfe,0xba,0xbe], [0xca,0xfe,0xba,0xbf]].contains(magic) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: download, to: file)
        } else {
            try await run("/usr/bin/tar", ["-xf", download.path, "-C", dir.path], in: dir)
        }
        let resolved = file.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(dir.resolvingSymlinksInPath().standardizedFileURL.path + "/"),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ACPFailure("The downloaded archive did not contain its advertised executable.")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resolved.path)
        return file.standardizedFileURL
    }

    private static func installPackage(_ spec: String, version: String, in dir: URL, npm: Bool) async throws -> URL {
        let name: String
        if npm, let suffix = spec.dropFirst().lastIndex(of: "@") {
            name = String(spec[..<suffix])
        } else if npm {
            name = spec
        } else {
            name = String(spec.prefix { $0 != "@" && $0 != "=" })
        }
        guard name.wholeMatch(of: /(?:@[A-Za-z0-9_.-]+\/)?[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil,
              version.wholeMatch(of: /[0-9][0-9A-Za-z.+_-]*/) != nil else {
            throw ACPFailure("The registry contains an invalid package name or version.")
        }
        let runner = npm ? "npm" : "uv"
        guard let executable = await ShellEnvironment.shared.findBinary(named: runner) else {
            throw ACPFailure("Install \(runner) to use this registry distribution.")
        }
        if npm {
            try await run(executable, ["install", "--prefix", dir.path, "--no-audit", "--no-fund", "\(name)@\(version)"], in: dir)
            let modules = dir.appending(path: "node_modules")
            let manifest = try Data(contentsOf: modules.appending(path: name).appending(path: "package.json"))
            let package = try JSONDecoder().decode(JSONValue.self, from: manifest)
            let shortName = String(name.split(separator: "/").last!)
            let bins = package["bin"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
            let command: String?
            if package["bin"]?.stringValue != nil || bins[shortName] != nil {
                command = shortName
            } else {
                command = Set(bins.values).count == 1 ? bins.keys.sorted().first : nil
            }
            guard let command, !command.contains("/"), command != ".." else { throw ACPFailure("The npm package has no executable.") }
            return modules.appending(path: ".bin").appending(path: command)
        }
        let bin = dir.appending(path: "bin")
        try await run(executable, ["tool", "install", "\(name)==\(version)"], in: dir,
                      environment: ["UV_TOOL_DIR": dir.appending(path: "tools").path, "UV_TOOL_BIN_DIR": bin.path])
        let files = try FileManager.default.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        if let preferred = files.first(where: { $0.lastPathComponent == name }) { return preferred }
        guard files.count == 1, let file = files.first else { throw ACPFailure("Could not identify the uv tool’s executable.") }
        return file
    }

    private static func run(_ executable: String, _ args: [String], in dir: URL, environment: [String: String] = [:]) async throws {
        let env = await ShellEnvironment.shared.environment().merging(environment) { _, new in new }
        let process = try ManagedProcess.launch(executable: executable, arguments: args, environment: env, workingDirectory: dir.path)
        process.closeStdin()
        let output = Task { for await _ in process.stdoutLines() {} }
        defer { output.cancel() }
        let code = await withTaskCancellationHandler {
            await process.waitForExit()
        } onCancel: {
            Task { await process.terminate() }
        }
        try Task.checkCancellation()
        guard code == 0 else {
            let detail = await process.collectedStderr()
            throw ACPFailure("\(URL(fileURLWithPath: executable).lastPathComponent) exited with status \(code). \(detail.suffix(800))")
        }
    }
}
