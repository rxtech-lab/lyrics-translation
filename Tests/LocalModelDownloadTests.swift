import CryptoKit
import Foundation
import Network
import os
import XCTest
@testable import LyricStudio

/// Downloads, disk space and file integrity, with the Hub replaced by an in-memory server.
@MainActor
final class LocalModelDownloadTests: XCTestCase {
    /// Serves files from memory in chunks, resuming from a partial file like a range request.
    final class FakeHub: @unchecked Sendable {
        private let lock = NSLock()
        private var contents: [String: Data] = [:]
        private(set) var requests: [String: Int] = [:]
        private var active: [String: Int] = [:]
        private(set) var mostConcurrent: [String: Int] = [:]
        var chunk = 20_000
        var delay: Duration = .milliseconds(5)

        func serve(_ name: String, _ data: Data) { lock.withLock { contents[name] = data } }
        func count(_ name: String) -> Int { lock.withLock { requests[name, default: 0] } }
        func concurrency(_ name: String) -> Int { lock.withLock { mostConcurrent[name, default: 0] } }

        func fetch(_ url: URL, _ destination: URL, _ progress: @escaping @Sendable (Int64) -> Void) async throws {
            let parts = url.pathComponents
            guard let resolve = parts.firstIndex(of: "resolve"), parts.count > resolve + 2 else {
                throw LocalModelError("Invalid Hub URL \(url.path)")
            }
            let name = parts[(resolve + 2)...].joined(separator: "/")
            let data: Data = try lock.withLock {
                guard let data = contents[name] else { throw LocalModelError("404 \(url.path)") }
                requests[name, default: 0] += 1
                active[name, default: 0] += 1
                mostConcurrent[name, default: 0] = max(mostConcurrent[name, default: 0], active[name, default: 0])
                return data
            }
            defer { lock.withLock { active[name, default: 0] -= 1 } }
            let manager = FileManager.default
            if !manager.fileExists(atPath: destination.path) { manager.createFile(atPath: destination.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            var offset = Int(try handle.seekToEnd())
            progress(Int64(offset))
            while offset < data.count {
                try Task.checkCancellation()
                try await Task.sleep(for: delay)
                let end = min(data.count, offset + chunk)
                try handle.write(contentsOf: data[offset..<end])
                offset = end
                progress(Int64(offset))
            }
        }
    }

    private var root: URL!
    private let hub = FakeHub()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "download-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func library() -> LocalModelLibrary {
        let library = LocalModelLibrary(root: root)
        let hub = hub
        library.fetcher = { url, _, destination, progress in try await hub.fetch(url, destination, progress) }
        return library
    }

    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func bytes(_ count: Int, seed: UInt8) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) ^ seed }) }

    private func hubFile(_ name: String, _ data: Data) -> HubFile {
        hub.serve(name, data)
        return HubFile(path: name, size: Int64(data.count), sha256: sha(data))
    }

    /// Retain the pinned cross-repository paths but serve small, valid tensors for offline checks.
    private func miniMaxFixturePlan(_ repo: HubRepository, hub: FakeHub) throws -> LocalModelPlan {
        var plan = try XCTUnwrap(LocalModelPlanner.variants(of: repo).first)
        let checkpoint = ExternalMLXPackage.Checkpoint.miniMaxH3
        let encoderShards = checkpoint.files.filter { $0.path.contains("/text_encoder/") && $0.path.hasSuffix(".safetensors") }
        let weightMap = Dictionary(uniqueKeysWithValues: encoderShards.map { file in
            (file.path, (file.path as NSString).lastPathComponent)
        })
        for index in plan.files.indices where plan.files[index].path.hasPrefix(checkpoint.directory + "/") {
            let path = plan.files[index].path
            let data: Data
            if path.hasSuffix(".safetensors.index.json") {
                data = try JSONSerialization.data(withJSONObject: ["weight_map": weightMap])
            } else if path.hasSuffix(".safetensors") {
                data = SafetensorsFixture.multi([(path, "BF16", [1], Data([0, 0]))])
            } else if path.hasSuffix("/vocab.json") {
                data = Data(#"{"bits":11516,"group_size":12345}"#.utf8)
            } else {
                data = Data("{}".utf8)
            }
            hub.serve(path, data)
            plan.files[index].size = Int64(data.count)
            plan.files[index].sha256 = sha(data)
        }
        return plan
    }

    private func repository(_ files: [HubFile]) -> HubRepository {
        HubRepository(id: "test/model", revision: String(repeating: "a", count: 40), pipelineTag: "text-to-image", gated: false,
                      libraryName: nil, tags: [], files: files, card: nil, configuration: nil)
    }

    private func plan(_ name: String, _ repository: HubRepository, _ paths: [String], mapping: EngineMapping? = nil) -> LocalModelPlan {
        LocalModelPlan(name: name, files: repository.files.filter { paths.contains($0.path) }.map {
            LocalModelFile(path: $0.path, size: $0.size, sha256: $0.sha256, origin: "\(repository.id)@\(repository.revision)")
        }, mapping: mapping)
    }

    private func wait(timeout: Double = 20, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testExternalMLXRecommendationDownloadsOnlyItsVariantAndRestoresFileLayout() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.directory == "8bit" })
        let weights = bytes(128, seed: 1)
        let config = Data("{}".utf8)
        let weightPath = "8bit/transformer/0.safetensors"
        let excludedPath = "4bit/transformer/0.safetensors"
        let repo = HubRepository(id: package.repo, revision: package.revision, pipelineTag: "text-to-image", gated: false,
                                 libraryName: "mlx", tags: [], files: [
                                     hubFile(weightPath, weights), hubFile("8bit/model_index.json", config),
                                     hubFile(excludedPath, bytes(128, seed: 2)),
                                 ], card: nil, configuration: nil)
        let plans = LocalModelPlanner.variants(of: repo)
        let plan = try XCTUnwrap(plans.first)
        XCTAssertEqual(plans.map(\.name), [package.title])
        XCTAssertEqual(plan.files.map(\.path), [weightPath, "8bit/model_index.json"])
        let library = library()
        let record = library.add(repo, plan: plan, group: .video)
        XCTAssertEqual(record.group, .image)
        XCTAssertNil(record.mapping)
        XCTAssertThrowsError(try library.externalMLXFolder(for: record))
        try await wait { library.record(record.ref)?.installed == true }
        let installed = try XCTUnwrap(LocalModelLibrary(root: root).record(record.ref))
        XCTAssertEqual(installed.hubLibraryName, "mlx")
        let folder = try library.externalMLXFolder(for: installed)
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "transformer/0.safetensors")), weights)
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "model_index.json")), config)
        XCTAssertEqual(hub.count(excludedPath), 0)
        XCTAssertEqual(try library.externalMLXFolder(for: installed), folder)
        try library.remove(record.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testExternalMLXCheckVerifiesMixedPrecisionShardedPackageAndPersistsAcrossRelaunch() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.repo == "pipenetwork/MiniMax-H3-MLX-4bit" })
        // 4-bit (g=64): weight [4, 8] U32 -> 8*32 = 256 == 1*64*4; 8-bit AdaLN (g=64): weight [4, 16] U32 -> 16*32 = 512 == 1*64*8.
        let shard1 = SafetensorsFixture.multi([
            ("blocks.0.attn.qkv_proj.weight", "U32", [4, 8], Data(repeating: 1, count: 4 * 8 * 4)),
            ("blocks.0.attn.qkv_proj.scales", "BF16", [4, 1], Data(repeating: 0, count: 4 * 2)),
            ("blocks.0.attn.qkv_proj.biases", "BF16", [4, 1], Data(repeating: 0, count: 4 * 2)),
            ("blocks.0.adaln_proj.linear.weight", "U32", [4, 16], Data(repeating: 2, count: 4 * 16 * 4)),
        ])
        let shard2 = SafetensorsFixture.multi([
            ("blocks.0.adaln_proj.linear.scales", "BF16", [4, 1], Data(repeating: 0, count: 4 * 2)),
            ("blocks.0.adaln_proj.linear.biases", "BF16", [4, 1], Data(repeating: 0, count: 4 * 2)),
            ("norm.weight", "BF16", [4], Data(repeating: 0, count: 4 * 2)),
        ])
        let indexJSON = try JSONSerialization.data(withJSONObject: [
            "weight_map": [
                "blocks.0.attn.qkv_proj.weight": "model-00001-of-00002.safetensors",
                "blocks.0.attn.qkv_proj.scales": "model-00001-of-00002.safetensors",
                "blocks.0.attn.qkv_proj.biases": "model-00001-of-00002.safetensors",
                "blocks.0.adaln_proj.linear.weight": "model-00001-of-00002.safetensors",
                "blocks.0.adaln_proj.linear.scales": "model-00002-of-00002.safetensors",
                "blocks.0.adaln_proj.linear.biases": "model-00002-of-00002.safetensors",
                "norm.weight": "model-00002-of-00002.safetensors",
            ]
        ])
        let configJSON = Data("{\"_class_name\": \"MiniMaxH3DiTModel\"}".utf8)
        let quantJSON = Data("{\"bits\": 4, \"group_size\": 64, \"adaln_bits\": 8, \"quantized_layers\": {\"4\": 1, \"8\": 1}}".utf8)
        let repo = HubRepository(
            id: package.repo, revision: package.revision, pipelineTag: "image-text-to-video", gated: false,
            libraryName: "mlx", tags: ["mlx"], files: [
                hubFile("config.json", configJSON),
                hubFile("quant_config.json", quantJSON),
                hubFile("model.safetensors.index.json", indexJSON),
                hubFile("model-00001-of-00002.safetensors", shard1),
                hubFile("model-00002-of-00002.safetensors", shard2),
            ], card: nil, configuration: nil
        )
        let plan = try miniMaxFixturePlan(repo, hub: hub)
        let library = library()
        library.spaceProvider = { 10_000_000 }
        library.runtimeDetector = { pkg in
            .init(name: pkg.runtime, installed: false, location: nil)
        }
        let record = library.add(repo, plan: plan, group: .video)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }

        library.checkExternalMLX(record.id)
        try await wait { library.activity[record.id] == nil && library.record(id: record.id)?.externalMLXCheck != nil }

        let checked = try XCTUnwrap(library.record(id: record.id))
        let result = try XCTUnwrap(library.externalMLXCheck(checked))
        XCTAssertEqual(result.state, .passed, result.reason ?? "")
        XCTAssertTrue(library.isExternalMLXVerified(checked))
        XCTAssertEqual(result.shardCount, 18)
        XCTAssertEqual(result.tensorCount, 23)
        XCTAssertEqual(result.quantizedTensorCount, 2)
        XCTAssertEqual(result.quantizationSummary, "4-bit / 8-bit MLX (g64)")
        XCTAssertEqual(result.configFiles.filter { !$0.contains("/") }, ["config.json", "quant_config.json"])
        XCTAssertTrue(result.configFiles.contains("FL2VA/processor/vocab.json"))
        XCTAssertEqual(result.runtime, .init(name: "minimax-h3-mlx", installed: false, location: nil))

        // Check result persists across relaunch.
        let reopened = LocalModelLibrary(root: root)
        let reopenedRecord = try XCTUnwrap(reopened.record(record.ref))
        XCTAssertTrue(reopened.isExternalMLXVerified(reopenedRecord))
        XCTAssertEqual(reopened.externalMLXCheck(reopenedRecord)?.tensorCount, 23)

        // Detecting an installed runtime updates the status on re-check.
        reopened.runtimeDetector = { pkg in
            .init(name: pkg.runtime, installed: true, location: "/opt/homebrew/bin/minimax-h3-mlx")
        }
        reopened.checkExternalMLX(reopenedRecord.id)
        try await wait { reopened.activity[reopenedRecord.id] == nil && reopened.record(id: reopenedRecord.id)?.externalMLXCheck?.runtime?.installed == true }
        XCTAssertEqual(reopened.record(id: reopenedRecord.id)?.externalMLXCheck?.runtime?.location, "/opt/homebrew/bin/minimax-h3-mlx")

        // Truncating a verified shard clears externalMLXCheck across relaunch until repaired.
        let shardFile = try XCTUnwrap(reopenedRecord.files.first { $0.path == "model-00001-of-00002.safetensors" })
        let handle = try FileHandle(forWritingTo: reopened.blobURL(shardFile))
        try handle.truncate(atOffset: 16)
        try handle.close()
        reopened.refresh()
        let corrupted = try XCTUnwrap(reopened.record(id: reopenedRecord.id))
        XCTAssertFalse(corrupted.installed)
        XCTAssertNil(corrupted.externalMLXCheck)
        XCTAssertFalse(reopened.isExternalMLXVerified(corrupted))
        XCTAssertNil(LocalModelLibrary(root: root).record(id: reopenedRecord.id)?.externalMLXCheck)
    }

    func testExternalMLXCheckSupportsMultiDirectorySubfolderPackageWithSameLocalTensorNames() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.directory == "8bit" })
        let transformerShard = SafetensorsFixture.multi([
            ("norm.weight", "BF16", [4], Data(repeating: 0, count: 4 * 2)),
            ("proj.weight", "U32", [4, 16], Data(repeating: 3, count: 4 * 16 * 4)),
            ("proj.scales", "F16", [4, 1], Data(repeating: 0, count: 4 * 2)),
            ("proj.biases", "F16", [4, 1], Data(repeating: 0, count: 4 * 2)),
        ])
        let vaeShard = SafetensorsFixture.multi([
            ("norm.weight", "BF16", [4], Data(repeating: 1, count: 4 * 2)),
        ])
        let repo = HubRepository(
            id: package.repo, revision: package.revision, pipelineTag: "text-to-image", gated: false,
            libraryName: "mlx", tags: ["mlx"], files: [
                hubFile("8bit/model_index.json", Data("{\"quantization\": {\"bits\": 8, \"group_size\": 64}}".utf8)),
                hubFile("8bit/transformer/0.safetensors", transformerShard),
                hubFile("8bit/vae/0.safetensors", vaeShard),
            ], card: nil, configuration: nil
        )
        let plan = try XCTUnwrap(LocalModelPlanner.variants(of: repo).first)
        let library = library()
        library.spaceProvider = { 10_000_000 }
        library.runtimeDetector = { .init(name: $0.runtime, installed: true, location: "/usr/local/bin/mflux-generate") }
        let record = library.add(repo, plan: plan, group: .image)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }

        library.checkExternalMLX(record.id)
        try await wait { library.activity[record.id] == nil && library.record(id: record.id)?.externalMLXCheck != nil }
        let checked = try XCTUnwrap(library.record(id: record.id))
        let result = try XCTUnwrap(library.externalMLXCheck(checked))
        XCTAssertEqual(result.state, .passed, result.reason ?? "")
        XCTAssertEqual(result.shardCount, 2)
        XCTAssertEqual(result.tensorCount, 5)
        XCTAssertEqual(result.quantizedTensorCount, 1)
        XCTAssertEqual(result.quantizationSummary, "8-bit MLX (g64)")
        XCTAssertEqual(result.runtime?.installed, true)
    }

    func testExternalMLXCheckDetectsConfigTruncationDTypeDuplicatesIndexQuantizationAndLayoutFailures() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.repo == "pipenetwork/MiniMax-H3-MLX-4bit" })

        func makeInstalledLibrary(files: [(String, Data)]) async throws -> (LocalModelLibrary, LocalModelRecord, URL, URL) {
            let subRoot = root.appending(path: "case-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let localHub = FakeHub()
            let hubFiles = files.map { name, data -> HubFile in
                localHub.serve(name, data)
                return HubFile(path: name, size: Int64(data.count), sha256: sha(data))
            }
            let repo = HubRepository(
                id: package.repo, revision: package.revision, pipelineTag: "image-text-to-video", gated: false,
                libraryName: "mlx", tags: ["mlx"], files: hubFiles, card: nil, configuration: nil
            )
            let plan = try miniMaxFixturePlan(repo, hub: localHub)
            let lib = LocalModelLibrary(root: subRoot)
            lib.spaceProvider = { 10_000_000 }
            lib.fetcher = { url, _, dest, progress in try await localHub.fetch(url, dest, progress) }
            lib.runtimeDetector = { .init(name: $0.runtime, installed: false, location: nil) }
            let record = lib.add(repo, plan: plan, group: .video)
            try await wait { lib.record(id: record.id)?.installed == true && lib.activity[record.id] == nil }
            let installed = try XCTUnwrap(lib.record(id: record.id))
            let layoutFolder = try lib.externalMLXFolder(for: installed)
            let layoutRoot = lib.prepared.appending(path: installed.ref.digest, directoryHint: .isDirectory)
                .appending(path: "MLX Files", directoryHint: .isDirectory)
            return (lib, installed, layoutRoot, layoutFolder)
        }

        let validShard = SafetensorsFixture.multi([
            ("layer.weight", "U32", [4, 8], Data(repeating: 1, count: 4 * 8 * 4)),
            ("layer.scales", "BF16", [4, 1], Data(repeating: 0, count: 4 * 2)),
            ("layer.biases", "BF16", [4, 1], Data(repeating: 0, count: 4 * 2)),
        ])

        // 1. Corrupt JSON config.
        do {
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [
                ("config.json", Data("{bad json".utf8)),
                ("model.safetensors", validShard),
            ])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("config.json") == true, res.reason ?? "")
        }

        // 2. Truncated safetensors payload (header claims bytes past EOF).
        do {
            let truncated = Data(validShard.dropLast(4))
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [("model.safetensors", truncated)])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("truncated") == true, res.reason ?? "")
        }

        // 3. Unsupported dtype (F64).
        do {
            let badDType = SafetensorsFixture.multi([("w", "F64", [2], Data(repeating: 0, count: 16))])
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [("model.safetensors", badDType)])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("F64") == true, res.reason ?? "")
        }

        // 4. Duplicate tensor across shards in the same directory.
        do {
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [
                ("model-00001-of-00002.safetensors", validShard),
                ("model-00002-of-00002.safetensors", validShard),
            ])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("Duplicate") == true, res.reason ?? "")
        }

        // 5. Shard index referencing missing tensor.
        do {
            let badIndex = Data("{\"weight_map\": {\"missing.weight\": \"model.safetensors\"}}".utf8)
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [
                ("model.safetensors.index.json", badIndex),
                ("model.safetensors", validShard),
            ])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("missing.weight") == true, res.reason ?? "")
        }

        // 6. Missing .scales/.biases on U32 quantized weight.
        do {
            let missingScales = SafetensorsFixture.multi([("layer.weight", "U32", [4, 8], Data(repeating: 1, count: 4 * 8 * 4))])
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [("model.safetensors", missingScales)])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("scales") == true, res.reason ?? "")
        }

        // 7. Quantized layer count mismatch with quant_config.json.
        do {
            let wrongCount = Data("{\"bits\": 4, \"group_size\": 64, \"quantized_layers\": {\"4\": 2}}".utf8)
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [
                ("quant_config.json", wrongCount),
                ("model.safetensors", validShard),
            ])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("quant_config.json") == true, res.reason ?? "")
        }

        // 8. Unsupported quantization declared in a model config.
        do {
            let (lib, rec, _, _) = try await makeInstalledLibrary(files: [
                ("config.json", Data(#"{"quantization":{"bits":11516}}"#.utf8)),
                ("model.safetensors", validShard),
            ])
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("config.json declares unsupported 11516-bit quantization") == true, res.reason ?? "")
        }

        // 9. Broken symlink in MLX Files layout folder.
        do {
            let (lib, rec, layoutRoot, _) = try await makeInstalledLibrary(files: [("model.safetensors", validShard)])
            try FileManager.default.removeItem(at: layoutRoot.appending(path: "model.safetensors"))
            lib.checkExternalMLX(rec.id)
            try await wait { lib.activity[rec.id] == nil && lib.record(id: rec.id)?.externalMLXCheck != nil }
            let res = try XCTUnwrap(lib.record(id: rec.id)?.externalMLXCheck)
            XCTAssertEqual(res.state, .failed)
            XCTAssertTrue(res.reason?.contains("layout link") == true, res.reason ?? "")

            // Key invalidates when revision changes.
            var mutated = rec
            mutated.ref.revision = String(repeating: "b", count: 40)
            XCTAssertNotEqual(lib.externalMLXCheckKey(rec), lib.externalMLXCheckKey(mutated))
        }
    }

    func testExternalMLXRuntimeInstallerInstallsGitHubPythonRepoCreatesLauncherAndRemovesCleanly() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.runtime == "minimax-h3-mlx" })
        let spec = try XCTUnwrap(package.runtimeInstall)

        // Build a fake GitHub source zip containing minimax-h3-mlx-main/{requirements.txt,scripts/generate.py}.
        let srcParent = root.appending(path: "github-src/minimax-h3-mlx-main", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: srcParent.appending(path: "scripts"), withIntermediateDirectories: true)
        try Data("mlx>=0.32.0\n".utf8).write(to: srcParent.appending(path: "requirements.txt"))
        try Data("print('ok')\n".utf8).write(to: srcParent.appending(path: "scripts/generate.py"))
        let zipPath = root.appending(path: "minimax-h3-mlx.zip")
        let zipProc = Process()
        zipProc.executableURL = URL(filePath: "/usr/bin/ditto")
        zipProc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", srcParent.path, zipPath.path]
        try zipProc.run()
        zipProc.waitUntilExit()
        XCTAssertEqual(zipProc.terminationStatus, 0)

        let runtimeRoot = root.appending(path: "Managed Runtimes With Spaces", directoryHint: .isDirectory)
        let fakePython = root.appending(path: "fake-python3")
        try Data("#!/bin/sh\necho 3.12\n".utf8).write(to: fakePython)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakePython.path)

        let installer = ExternalMLXRuntimeInstaller(
            root: runtimeRoot,
            commandRunner: { executable, arguments, environment, workingDirectory, onOutput in
                if executable == "/usr/bin/ditto" {
                    return try await ExternalMLXRuntimeInstaller.defaultRunCommand(
                        executable: executable, arguments: arguments, environment: environment,
                        workingDirectory: workingDirectory, onOutput: onOutput
                    )
                }
                if arguments.first == "-c", arguments.last?.contains("version_info") == true {
                    return .init(exitCode: 0, output: "3.12\n")
                }
                if arguments.count >= 3, arguments[0] == "-m", arguments[1] == "venv" {
                    let venvBin = URL(filePath: arguments[2]).appending(path: "bin", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: venvBin, withIntermediateDirectories: true)
                    let py = venvBin.appending(path: "python")
                    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: py)
                    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: py.path)
                    onOutput("Created venv\n")
                    return .init(exitCode: 0, output: "Created venv\n")
                }
                if arguments.contains("pip"), arguments.contains("-r") {
                    XCTAssertTrue(arguments.contains("mlx-vlm==0.6.13"))
                    XCTAssertTrue(arguments.contains("torch>=2.6"))
                    XCTAssertTrue(arguments.contains("torchvision"))
                    onOutput("Successfully installed mlx and mlx-vlm\n")
                    return .init(exitCode: 0, output: "")
                }
                if arguments.first == "-c", let script = arguments.last, script.contains("minimax_h3_mlx") {
                    XCTAssertNotNil(environment["PYTHONPATH"])
                    XCTAssertTrue(script.contains("from mlx_vlm.models.qwen3_vl.language import LanguageModel, Qwen3VLModel"))
                    XCTAssertTrue(script.contains("from transformers import AutoProcessor, AutoTokenizer"))
                    XCTAssertTrue(script.contains("vision_rows - inputs_embeds"))
                    return .init(exitCode: 0, output: "")
                }
                return .init(exitCode: 1, output: "Unexpected command: \(executable) \(arguments)")
            },
            downloader: { _ in
                let copy = FileManager.default.temporaryDirectory.appending(path: "test-gh-\(UUID().uuidString).zip")
                try FileManager.default.copyItem(at: zipPath, to: copy)
                return copy
            },
            environmentProvider: { [:] },
            binaryFinder: { name in name == "python3" ? fakePython.path : nil }
        )

        installer.install(spec)
        try await wait { !installer.isWorking(for: spec) && installer.installedRevision > 0 }
        XCTAssertEqual(installer.phase(for: spec), .idle)

        let managed = try XCTUnwrap(ExternalMLXRuntimeInstaller.managedLocation(for: spec, in: runtimeRoot))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: managed.path))
        XCTAssertTrue(ExternalMLXRuntimeInstaller.isManagedLocation(managed.path, for: spec, in: runtimeRoot))
        let script = try String(contentsOf: managed, encoding: .utf8)
        XCTAssertTrue(script.contains("Managed Runtimes With Spaces"))
        XCTAssertTrue(script.contains("scripts/generate.py"))

        let detected = await ExternalMLXPackageCheck.detectRuntime(for: package, managedRoot: runtimeRoot)
        XCTAssertTrue(detected.installed)
        XCTAssertEqual(detected.location, managed.path)

        let marker = ExternalMLXRuntimeInstaller.managedDirectory(for: spec, in: runtimeRoot).appending(path: ".installed")
        try "installed minimax-h3-mlx\n".write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertNil(ExternalMLXRuntimeInstaller.managedLocation(for: spec, in: runtimeRoot))

        try installer.remove(spec)
        XCTAssertNil(ExternalMLXRuntimeInstaller.managedLocation(for: spec, in: runtimeRoot))
        let afterRemove = await ExternalMLXPackageCheck.detectRuntime(for: package, managedRoot: runtimeRoot)
        XCTAssertFalse(afterRemove.installed)
    }

    func testExternalMLXRuntimeInstallerInstallsPythonPackageAndVerifiesAppArchiveSHA256() async throws {
        // 1. PyPI package install (mlx-vlm).
        let vlmPackage = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.runtime == "mlx-vlm" })
        let vlmSpec = try XCTUnwrap(vlmPackage.runtimeInstall)
        let runtimeRoot = root.appending(path: "Runtimes", directoryHint: .isDirectory)
        let fakePython = root.appending(path: "fake-py312")
        try Data("#!/bin/sh\necho 3.12\n".utf8).write(to: fakePython)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakePython.path)

        let vlmInstaller = ExternalMLXRuntimeInstaller(
            root: runtimeRoot,
            commandRunner: { _, arguments, _, _, onOutput in
                if arguments.first == "-c", arguments.last?.contains("version_info") == true {
                    return .init(exitCode: 0, output: "3.12\n")
                }
                if arguments.count >= 3, arguments[0] == "-m", arguments[1] == "venv" {
                    let venvBin = URL(filePath: arguments[2]).appending(path: "bin", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: venvBin, withIntermediateDirectories: true)
                    for binName in ["python", "mlx_vlm.generate"] {
                        let url = venvBin.appending(path: binName)
                        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
                        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: url.path)
                    }
                    return .init(exitCode: 0, output: "")
                }
                if arguments.contains("pip"), arguments.contains("mlx-vlm") {
                    onOutput("Installed mlx-vlm\n")
                    return .init(exitCode: 0, output: "Installed mlx-vlm\n")
                }
                if arguments.first == "-c", arguments.last == "import mlx_vlm" {
                    return .init(exitCode: 0, output: "")
                }
                return .init(exitCode: 1, output: "Unexpected args: \(arguments)")
            },
            environmentProvider: { [:] },
            binaryFinder: { name in name == "python3" ? fakePython.path : nil }
        )

        vlmInstaller.install(vlmSpec)
        try await wait { !vlmInstaller.isWorking(for: vlmSpec) && vlmInstaller.installedRevision > 0 }
        XCTAssertEqual(vlmInstaller.phase(for: vlmSpec), .idle)
        let vlmLoc = try XCTUnwrap(ExternalMLXRuntimeInstaller.managedLocation(for: vlmSpec, in: runtimeRoot))
        XCTAssertEqual(vlmLoc.lastPathComponent, "mlx_vlm.generate")

        // 2. macOS app archive install (Shuttrr) with SHA-256 verification.
        let fakeApp = root.appending(path: "app-src/Shuttrr.app/Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: fakeApp.appending(path: "Info.plist"))
        let appZip = root.appending(path: "Shuttrr-test.zip")
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", root.appending(path: "app-src/Shuttrr.app").path, appZip.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)
        let actualSHA = try LipSyncModelStore.sha256(of: appZip)

        let badSpec = ExternalMLXPackage.RuntimeInstallSpec(
            id: "shuttrr-test",
            displayName: "Shuttrr",
            sourceURL: URL(string: "https://example.test/shuttrr")!,
            sourceLabel: "example.test/shuttrr",
            licenseName: "MIT",
            licenseURL: URL(string: "https://example.test/license")!,
            summary: "Test app archive",
            method: .macOSAppArchive(
                archiveURL: URL(string: "https://example.test/Shuttrr.zip")!,
                version: "v0.4.3",
                sha256: String(repeating: "0", count: 64),
                archiveBytes: 100,
                appName: "Shuttrr.app"
            )
        )
        let appInstaller = ExternalMLXRuntimeInstaller(
            root: runtimeRoot,
            downloader: { _ in
                let copy = FileManager.default.temporaryDirectory.appending(path: "shuttrr-\(UUID().uuidString).zip")
                try FileManager.default.copyItem(at: appZip, to: copy)
                return copy
            }
        )
        appInstaller.install(badSpec)
        try await wait { !appInstaller.isWorking(for: badSpec) && appInstaller.installedRevision > 0 }
        if case .failed(let message) = appInstaller.phase(for: badSpec) {
            XCTAssertTrue(message.contains("SHA-256"), message)
        } else {
            XCTFail("Expected SHA-256 mismatch failure, got \(appInstaller.phase(for: badSpec))")
        }
        XCTAssertNil(ExternalMLXRuntimeInstaller.managedLocation(for: badSpec, in: runtimeRoot))

        let goodSpec = ExternalMLXPackage.RuntimeInstallSpec(
            id: "shuttrr-test",
            displayName: "Shuttrr",
            sourceURL: URL(string: "https://example.test/shuttrr")!,
            sourceLabel: "example.test/shuttrr",
            licenseName: "MIT",
            licenseURL: URL(string: "https://example.test/license")!,
            summary: "Test app archive",
            method: .macOSAppArchive(
                archiveURL: URL(string: "https://example.test/Shuttrr.zip")!,
                version: "v0.4.3",
                sha256: actualSHA,
                archiveBytes: 100,
                appName: "Shuttrr.app"
            )
        )
        let beforeRev = appInstaller.installedRevision
        appInstaller.install(goodSpec)
        try await wait { !appInstaller.isWorking(for: goodSpec) && appInstaller.installedRevision > beforeRev }
        XCTAssertEqual(appInstaller.phase(for: goodSpec), .idle)
        let installedApp = try XCTUnwrap(ExternalMLXRuntimeInstaller.managedLocation(for: goodSpec, in: runtimeRoot))
        XCTAssertEqual(installedApp.lastPathComponent, "Shuttrr.app")
    }

    func testRefreshExternalMLXRuntimeUpdatesPersistedCheckWithoutRescanningWeights() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.runtime == "minimax-h3-mlx" })
        let shard = SafetensorsFixture.multi([
            ("block.weight", "U32", [4, 8], Data(repeating: 1, count: 4 * 8 * 4)),
            ("block.scales", "BF16", [4, 1], Data(repeating: 2, count: 4 * 1 * 2)),
            ("block.biases", "BF16", [4, 1], Data(repeating: 0, count: 4 * 1 * 2)),
        ])
        let repo = HubRepository(
            id: package.repo, revision: package.revision, pipelineTag: "image-text-to-video", gated: false,
            libraryName: "mlx", tags: ["mlx"], files: [hubFile("model.safetensors", shard)],
            card: nil, configuration: nil
        )
        let plan = try miniMaxFixturePlan(repo, hub: hub)
        let lib = library()
        lib.spaceProvider = { 10_000_000 }
        lib.runtimeDetector = { pkg in .init(name: pkg.runtime, installed: false, location: nil) }
        let record = lib.add(repo, plan: plan, group: package.group)
        try await wait { lib.record(id: record.id)?.installed == true && lib.activity[record.id] == nil }

        lib.checkExternalMLX(record.id)
        try await wait { lib.activity[record.id] == nil && lib.record(id: record.id)?.externalMLXCheck != nil }
        let initial = try XCTUnwrap(lib.externalMLXCheck(try XCTUnwrap(lib.record(id: record.id))))
        XCTAssertEqual(initial.state, .passed)
        XCTAssertEqual(initial.tensorCount, 19)
        XCTAssertEqual(initial.runtime?.installed, false)

        // Now simulate runtime installation and refresh runtime status without re-running the weight scan.
        lib.runtimeDetector = { pkg in
            .init(name: pkg.runtime, installed: true, location: "/Library/LyricStudio/Runtimes/minimax-h3-mlx/bin/minimax-h3-mlx")
        }
        let updatedStatus = await lib.refreshExternalMLXRuntime(record.id)
        XCTAssertEqual(updatedStatus?.installed, true)

        let reopened = LocalModelLibrary(root: root)
        let persistedRecord = try XCTUnwrap(reopened.record(id: record.id))
        let persistedCheck = try XCTUnwrap(reopened.externalMLXCheck(persistedRecord))
        XCTAssertEqual(persistedCheck.state, .passed)
        XCTAssertEqual(persistedCheck.tensorCount, 19)
        XCTAssertEqual(persistedCheck.runtime?.installed, true)
        XCTAssertEqual(persistedCheck.runtime?.location, "/Library/LyricStudio/Runtimes/minimax-h3-mlx/bin/minimax-h3-mlx")
    }

    func testMiniMaxUpgradeResumesMissingCheckpointWithExistingTransformerLayout() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.checkpoint != nil })
        let original = SafetensorsFixture.multi([("dit.weight", "BF16", [1], Data([1, 0]))])
        let repo = HubRepository(id: package.repo, revision: package.revision, pipelineTag: "image-to-video",
                                 gated: false, tags: [], files: [hubFile("model.safetensors", original)])
        let plans = LocalModelPlanner.variants(of: repo)
        XCTAssertEqual(plans.count, 1)
        let fullPlan = try XCTUnwrap(plans.first)
        let checkpoint = try XCTUnwrap(package.checkpoint)
        XCTAssertEqual(checkpoint.files.filter { $0.path.hasSuffix(".safetensors") }.count, 16)
        XCTAssertEqual(fullPlan.bytes, 77_770_484_781 + Int64(original.count))

        // Persist the transformer-only record and layout written by the old app.
        let library = library()
        let legacy = plan(package.title, repo, ["model.safetensors"])
        let record = library.add(repo, plan: legacy, group: .video)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }
        library.update(record.id) {
            $0.externalMLXCheck = .init(state: .passed, key: "legacy", sample: .init(state: .failed, kind: .video))
        }
        let layout = library.prepared.appending(path: record.ref.digest).appending(path: "MLX Files")
        try FileManager.default.createDirectory(at: layout, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: layout.appending(path: "model.safetensors"),
                                                  withDestinationURL: library.blobURL(legacy.files[0]))

        let upgraded = LocalModelLibrary(root: root)
        let incomplete = try XCTUnwrap(upgraded.record(record.ref))
        XCTAssertEqual(incomplete.files, fullPlan.files)
        XCTAssertFalse(incomplete.installed)
        XCTAssertNil(incomplete.externalMLXCheck)
        XCTAssertEqual(upgraded.remainingBytes(incomplete.files), 77_770_484_781)

        let fixture = try miniMaxFixturePlan(repo, hub: hub)
        upgraded.update(record.id) { $0.files = fixture.files }
        let hub = self.hub
        let lastWeight = "FL2VA/video_vae/source/model.safetensors"
        upgraded.fetcher = { url, repo, destination, progress in
            XCTAssertEqual(repo, "MiniMaxAI/MiniMax-H3")
            XCTAssertTrue(url.path.hasPrefix("/MiniMaxAI/MiniMax-H3/resolve/12253298adb81e36757eabebb81d2ba1c0cc70cc/FL2VA/"))
            if url.path.hasSuffix(lastWeight) { throw LocalModelError("Interrupted") }
            try await hub.fetch(url, destination, progress)
        }
        upgraded.download(record.id)
        try await wait { upgraded.record(id: record.id)?.downloadProblem == "Interrupted" }
        XCTAssertFalse(try XCTUnwrap(upgraded.record(record.ref)).installed)

        upgraded.fetcher = { url, _, destination, progress in
            XCTAssertTrue(url.path.hasSuffix(lastWeight))
            try await hub.fetch(url, destination, progress)
        }
        upgraded.download(record.id)
        try await wait { upgraded.record(id: record.id)?.installed == true && upgraded.activity[record.id] == nil }
        let complete = try XCTUnwrap(upgraded.record(record.ref))
        let folder = try upgraded.externalMLXFolder(for: complete)
        for file in fixture.files {
            XCTAssertEqual(try Data(contentsOf: folder.appending(path: file.path)), try Data(contentsOf: upgraded.blobURL(file)))
        }
        XCTAssertEqual(hub.count("model.safetensors"), 1)
    }

    func testExternalMLXCheckGeneratesAndVerifiesSampleVideoAndCleansUpOnRemove() async throws {
        let package = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.runtime == "minimax-h3-mlx" })
        let shard = SafetensorsFixture.multi([
            ("block.weight", "U32", [4, 8], Data(repeating: 1, count: 4 * 8 * 4)),
            ("block.scales", "BF16", [4, 1], Data(repeating: 2, count: 4 * 1 * 2)),
            ("block.biases", "BF16", [4, 1], Data(repeating: 0, count: 4 * 1 * 2)),
        ])
        let repo = HubRepository(
            id: package.repo, revision: package.revision, pipelineTag: "image-text-to-video", gated: false,
            libraryName: "mlx", tags: ["mlx"], files: [hubFile("model.safetensors", shard)],
            card: nil, configuration: nil
        )
        let plan = try miniMaxFixturePlan(repo, hub: hub)

        // Create a dummy executable launcher path so isExecutableFile passes.
        let fakeLauncher = root.appending(path: "minimax-h3-mlx")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeLauncher)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakeLauncher.path)

        let lib = library()
        lib.spaceProvider = { 10_000_000 }
        lib.runtimeDetector = { pkg in .init(name: pkg.runtime, installed: true, location: fakeLauncher.path) }
        lib.sampleGenerator = { request, status in
            try await ExternalMLXPackageCheck.generateSample(
                request,
                commandRunner: { executable, arguments, environment, _, onOutput in
                    XCTAssertEqual(executable, fakeLauncher.path)
                    XCTAssertEqual(environment["PYTHONUNBUFFERED"], "1")
                    XCTAssertTrue(arguments.contains("-c"))
                    let checkpoint = request.layoutFolder.appending(path: "FL2VA", directoryHint: .isDirectory)
                    XCTAssertTrue(arguments.contains(checkpoint.path))
                    for file in ExternalMLXPackage.Checkpoint.miniMaxH3.files {
                        XCTAssertTrue(FileManager.default.isReadableFile(atPath: request.layoutFolder.appending(path: file.path).path))
                    }
                    XCTAssertTrue(arguments.contains("-t"))
                    XCTAssertTrue(arguments.contains(request.layoutFolder.path))
                    guard let outIdx = arguments.firstIndex(of: "-o"), outIdx + 1 < arguments.count else {
                        XCTFail("Missing -o argument in \(arguments)")
                        return .init(exitCode: 1, output: "missing -o")
                    }
                    let mp4URL = URL(filePath: arguments[outIdx + 1])
                    let frame0 = try LocalFrames.syntheticFrame(layout: 0, width: 256, height: 160)
                    let frame1 = try LocalFrames.syntheticFrame(layout: 1, width: 256, height: 160)
                    let img0 = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(frame0 as CFData, nil)!, 0, nil)!
                    let img1 = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(frame1 as CFData, nil)!, 0, nil)!
                    onOutput("  step 1/3  0.1s  eta 0.0 min\n")
                    try EngineVideo.write(width: 256, height: 160, frameCount: 5, fps: 24, to: mp4URL) { idx in
                        idx < 3 ? img0 : img1
                    }
                    return .init(exitCode: 0, output: "wrote \(mp4URL.path)\n")
                },
                environmentProvider: { [:] },
                status: status
            )
        }

        let record = lib.add(repo, plan: plan, group: package.group)
        try await wait { lib.record(id: record.id)?.installed == true && lib.activity[record.id] == nil }

        lib.checkExternalMLX(record.id)
        try await wait { lib.activity[record.id] == nil && lib.record(id: record.id)?.externalMLXCheck != nil }

        let media = MediaChoices(library: lib)
        let choice = MediaChoice.video(.local(record.ref))
        let needsStartFrame = MediaRequirement.video(startsFromFrame: true)
        let result = try XCTUnwrap(lib.externalMLXCheck(try XCTUnwrap(lib.record(id: record.id))))
        XCTAssertEqual(result.state, .passed)
        XCTAssertNil(media.problem(choice, needsStartFrame))
        XCTAssertEqual(media.resolve(.specific(choice), needsStartFrame).choice, choice)
        XCTAssertTrue(media.compatibleChoices(needsStartFrame).contains(choice))
        let sample = try XCTUnwrap(result.sample)
        XCTAssertEqual(sample.state, .passed, sample.reason ?? "")
        XCTAssertEqual(sample.kind, .video)
        XCTAssertEqual(sample.width, 256)
        XCTAssertEqual(sample.height, 160)
        XCTAssertEqual(sample.frameCount, 5)
        let samplePath = try XCTUnwrap(sample.outputPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: samplePath))

        // Verify persistence across relaunch.
        let reopened = LocalModelLibrary(root: root)
        let persistedSample = try XCTUnwrap(reopened.externalMLXCheck(try XCTUnwrap(reopened.record(id: record.id)))?.sample)
        XCTAssertEqual(persistedSample.state, .passed)
        XCTAssertEqual(persistedSample.outputPath, samplePath)

        // Removing the model also removes its cached sample file.
        try lib.remove(record.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: samplePath))
    }

    func testExternalMLXSampleVideoFallbackBlankRejectionAndImageSample() async throws {
        let videoPackage = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.runtime == "minimax-h3-mlx" })
        let fakeLauncher = root.appending(path: "minimax-h3-mlx-cli")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeLauncher)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakeLauncher.path)

        // PNG frame fallback assembles a valid MP4 when ffmpeg is missing.
        let fallbackDest = root.appending(path: "fallback-sample.mp4")
        let fallbackSample = try await ExternalMLXPackageCheck.generateSample(
            .init(
                package: videoPackage,
                layoutFolder: root,
                runtime: .init(name: videoPackage.runtime, installed: true, location: fakeLauncher.path),
                destinationURL: fallbackDest
            ),
            commandRunner: { _, arguments, _, _, _ in
                let outIdx = try XCTUnwrap(arguments.firstIndex(of: "-o"))
                let framesDir = URL(filePath: arguments[outIdx + 1]).deletingPathExtension()
                try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
                let f0 = try LocalFrames.syntheticFrame(layout: 0, width: 128, height: 96)
                let f1 = try LocalFrames.syntheticFrame(layout: 1, width: 128, height: 96)
                try f0.write(to: framesDir.appending(path: "frame_00000.png"))
                try f1.write(to: framesDir.appending(path: "frame_00001.png"))
                return .init(exitCode: 0, output: "ffmpeg unavailable; writing frames\n")
            },
            environmentProvider: { [:] }
        )
        XCTAssertEqual(fallbackSample.state, .passed)
        XCTAssertEqual(fallbackSample.frameCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDest.path))

        // 3. Blank video is rejected.
        let blankDest = root.appending(path: "blank-sample.mp4")
        do {
            _ = try await ExternalMLXPackageCheck.generateSample(
                .init(
                    package: videoPackage,
                    layoutFolder: root,
                    runtime: .init(name: videoPackage.runtime, installed: true, location: fakeLauncher.path),
                    destinationURL: blankDest
                ),
                commandRunner: { _, arguments, _, _, _ in
                    let outIdx = try XCTUnwrap(arguments.firstIndex(of: "-o"))
                    let mp4URL = URL(filePath: arguments[outIdx + 1])
                    let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                    ctx.setFillColor(gray: 0.5, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                    let flat = ctx.makeImage()!
                    try EngineVideo.write(width: 64, height: 64, frameCount: 3, fps: 24, to: mp4URL) { _ in flat }
                    return .init(exitCode: 0, output: "")
                },
                environmentProvider: { [:] }
            )
            XCTFail("Expected blank video to fail sample verification")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("blank"), error.localizedDescription)
        }

        // 4. Image external MLX sample generation (mlx-vlm).
        let imagePackage = try XCTUnwrap(ExternalMLXPackage.catalog.first { $0.runtime == "mlx-vlm" })
        let fakeVLM = root.appending(path: "mlx_vlm.generate")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeVLM)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakeVLM.path)
        let imgDest = root.appending(path: "sample-image.png")
        let imgSample = try await ExternalMLXPackageCheck.generateSample(
            .init(
                package: imagePackage,
                layoutFolder: root,
                runtime: .init(name: imagePackage.runtime, installed: true, location: fakeVLM.path),
                destinationURL: imgDest
            ),
            commandRunner: { executable, arguments, _, _, _ in
                XCTAssertEqual(executable, fakeVLM.path)
                XCTAssertTrue(arguments.contains("--output-modality"))
                let outIdx = try XCTUnwrap(arguments.firstIndex(of: "--output"))
                let pngURL = URL(filePath: arguments[outIdx + 1])
                try LocalFrames.syntheticFrame(layout: 0, width: 256, height: 256).write(to: pngURL)
                return .init(exitCode: 0, output: "")
            },
            environmentProvider: { [:] }
        )
        XCTAssertEqual(imgSample.state, .passed)
        XCTAssertEqual(imgSample.kind, .image)
        XCTAssertEqual(imgSample.width, 256)
        XCTAssertEqual(imgSample.height, 256)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imgDest.path))
    }

    func testReopeningMiniMaxUpgradesEncoderAndLinksExistingWeights() throws {
        let file = LocalModelFile(path: "weights.gguf", size: 4, sha256: sha(Data("test".utf8)))
        let repository = LocalModelPlanner.miniMaxH3GGUFRepository
        let ref = LocalModelRef(repo: repository, revision: "installed", variant: LocalModelPlanner.miniMaxH3Variant)
        let mapping = EngineMapping(components: [.init(flag: .diffusionModel, file: file.path)], settings: .init(steps: 20, cfgScale: 1),
                                    operations: [.video], inputs: [.startFrame], origin: .builtIn("MiniMax H3 FL2VA"), videoFormat: .miniMaxH3)
        let legacy = LocalModelRecord(ref: ref, group: .video, title: "MiniMax", gated: false, files: [file], hasCard: false, mapping: mapping,
                                      readiness: [.video: .init(state: .failed, key: "previous", reason: "signal 10")])
        var partial = legacy
        partial.ref.revision = "newer"
        partial.added.addTimeInterval(100)
        partial.files.append(.init(path: "extra.gguf", size: 10))
        var unrelated = legacy
        unrelated.ref.variant = "standalone"
        unrelated.mapping?.origin = .agent("custom", Date())
        let index = root.appending(path: "library.json")
        let library = library()
        try FileManager.default.createDirectory(at: library.blobs, withIntermediateDirectories: true)
        let temp = root.appending(path: "fixture")
        try Data("test".utf8).write(to: temp)
        try LocalModelLibrary.install(file, from: temp, to: library.blobURL(file))
        try JSONEncoder().encode([legacy, partial, unrelated]).write(to: index)

        let reopened = LocalModelLibrary(root: root)
        let linked = try XCTUnwrap(reopened.miniMaxH3Package)
        XCTAssertEqual(linked.ref, ref)
        XCTAssertTrue(linked.installed)
        XCTAssertTrue(ModelCategory.textToVideo.includes(linked))
        XCTAssertTrue(ModelCategory.imageToVideo.includes(linked))
        XCTAssertFalse(ModelCategory.textToImage.includes(linked))
        XCTAssertEqual(linked.mapping?.settings.clipOnCPU, true)
        XCTAssertTrue(linked.readiness.isEmpty)
        let saved = try JSONDecoder().decode([LocalModelRecord].self, from: Data(contentsOf: index))
        XCTAssertEqual(saved.first?.mapping?.settings.clipOnCPU, true)
        XCTAssertEqual(reopened.record(unrelated.ref)?.mapping, unrelated.mapping)
        try reopened.remove(linked.id)
        XCTAssertEqual(reopened.miniMaxH3Package?.ref, partial.ref)
        XCTAssertEqual(reopened.miniMaxH3Package?.installed, false)
        try reopened.remove(partial.id)
        XCTAssertNil(reopened.miniMaxH3Package)
    }

    func testReopeningMiniMaxImageMapsExistingFilesAndClearsAgentFailure() throws {
        let library = library()
        let paths = ["diffusion_models/minimax_h3_image_pruned_int8_convrot.safetensors",
                     "text_encoders/qwen3vl_32b_minimax_h3_int8_convrot.safetensors",
                     "vae/minimax_h3_image_vae_fp16.safetensors",
                     "text_encoders/qwen3.5_9b_w4a8_gptq.safetensors"]
        let files = paths.enumerated().map { index, path in
            LocalModelFile(path: path, size: 1, sha256: sha(Data([UInt8(index)])))
        }
        try FileManager.default.createDirectory(at: library.blobs, withIntermediateDirectories: true)
        for (index, file) in files.enumerated() {
            let url = library.blobURL(file)
            try Data([UInt8(index)]).write(to: url)
            try IntegrityMarker.write(url, key: file.integrityKey)
        }
        let ref = LocalModelRef(repo: "Comfy-Org/MiniMax-H3-Image", revision: "installed", variant: "Full repository")
        let legacy = LocalModelRecord(ref: ref, group: .image, title: "MiniMax H3 Image", gated: false, files: files, hasCard: false,
                                      installed: true, readiness: [.textToImage: .init(state: .failed, key: "previous")],
                                      mappingBlocker: "The agent could not map these weights.")
        let index = root.appending(path: "library.json")
        try JSONEncoder().encode([legacy]).write(to: index)

        let reopened = LocalModelLibrary(root: root)
        let record = try XCTUnwrap(reopened.record(ref))
        XCTAssertTrue(record.installed)
        XCTAssertEqual(record.files, files)
        XCTAssertNil(record.mappingBlocker)
        XCTAssertEqual(record.mapping?.imageFormat, .miniMaxH3)
        XCTAssertTrue(record.readiness.isEmpty)
        XCTAssertFalse(reopened.isReady(record, .textToImage))
        let saved = try XCTUnwrap(LocalModelLibrary(root: root).record(ref))
        XCTAssertEqual(saved.mapping, record.mapping)
        XCTAssertEqual(saved.mapping?.fingerprint, record.mapping?.fingerprint)
    }

    func testTransferRateExcludesResumedBytesAndResetsAfterRestart() {
        var rate = TransferRate()
        let start = ContinuousClock.now
        rate.record(500_000, at: start)
        rate.record(540_000, at: start + .milliseconds(250))
        XCTAssertNil(rate.bytesPerSecond)

        rate.record(600_000, at: start + .milliseconds(500))
        XCTAssertEqual(rate.bytesPerSecond, 200_000)

        rate.record(0, at: start + .milliseconds(750))
        XCTAssertNil(rate.bytesPerSecond)
        XCTAssertFalse(rate.record(630_000, at: start + .milliseconds(700)))
        rate.record(50_000, at: start + .milliseconds(1250))
        XCTAssertEqual(rate.bytesPerSecond, 100_000)
    }

    func testVerificationReportsBytesBeforeInstallingTheFile() throws {
        let data = Data(repeating: 0x44, count: 17 << 20)
        let partial = root.appending(path: "weights.part")
        let destination = root.appending(path: "weights")
        try data.write(to: partial)
        let file = LocalModelFile(path: "weights", size: Int64(data.count), sha256: sha(data))
        var checked: [Int64] = []

        try LocalModelLibrary.install(file, from: partial, to: destination) { bytes in
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            checked.append(bytes)
        }

        let first = try XCTUnwrap(checked.first)
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, Int64(data.count))
        XCTAssertEqual(checked.last, Int64(data.count))
        XCTAssertTrue(IntegrityMarker.matches(destination, key: file.integrityKey, expectedSize: file.size))
    }

    // MARK: Shared files

    func testVariantsSharingAFileUseOneTransferAndCancellingOneKeepsTheOther() async throws {
        let shared = bytes(400_000, seed: 1), first = bytes(60_000, seed: 2), second = bytes(80_000, seed: 3)
        let repo = repository([hubFile("encoder.bin", shared), hubFile("a.bin", first), hubFile("b.bin", second)])
        let library = library()
        library.spaceProvider = { 10_000_000 }
        let a = library.add(repo, plan: plan("A", repo, ["encoder.bin", "a.bin"]), group: .image)
        let b = library.add(repo, plan: plan("B", repo, ["encoder.bin", "b.bin"]), group: .image)

        try await wait { if case .downloading(_, let received, _, _)? = library.activity[a.id] { received > 40_000 } else { false } }
        library.cancel(a.id)
        try await wait { library.record(id: b.id)?.installed == true }
        try await wait { library.activity[a.id] == nil }

        XCTAssertEqual(hub.concurrency("encoder.bin"), 1, "One writer per shared file")
        XCTAssertEqual(hub.count("encoder.bin"), 1, "The shared file is fetched once")
        XCTAssertTrue(library.record(id: a.id)?.downloadProblem?.hasPrefix("Download cancelled") == true)
        XCTAssertNil(library.record(id: b.id)?.downloadProblem)
        let encoder = try XCTUnwrap(library.record(id: b.id)?.files.first { $0.path == "encoder.bin" })
        XCTAssertTrue(library.verified(encoder))
        XCTAssertEqual(try Data(contentsOf: library.blobURL(encoder)), shared, "The published checksum passed")
        let installedB = try XCTUnwrap(library.record(id: b.id))
        XCTAssertEqual(library.reclaimableBytes(installedB), library.installedBytes(installedB) - (library.blobBytes[encoder.blob] ?? 0),
                       "A still lists the encoder, so deleting B keeps it")

        // A now needs only its own file; exactly that much space is enough.
        let recordA = try XCTUnwrap(library.record(id: a.id))
        XCTAssertTrue(library.hasDownloaded(recordA.files[0]), "The other variant shows its shared encoder as downloaded")
        XCTAssertFalse(library.hasDownloaded(recordA.files[1]))
        XCTAssertEqual(library.remainingBytes(recordA.files), Int64(first.count) - library.partialBytes(recordA.files[1]))
        library.spaceProvider = { library.requiredSpace(recordA) }
        library.download(a.id)
        try await wait { library.record(id: a.id)?.installed == true }
        XCTAssertEqual(hub.count("encoder.bin"), 1)
    }

    func testPreflightCountsResumedBytesAndPreparationSpace() async throws {
        let shardA = SafetensorsFixture.shard(tensor: "a.weight", bytes: [UInt8](repeating: 1, count: 30_000))
        let shardB = SafetensorsFixture.shard(tensor: "b.weight", bytes: [UInt8](repeating: 2, count: 30_000))
        let unet = bytes(100_000, seed: 9)
        let repo = repository([hubFile("unet.safetensors", unet), hubFile("t5/one.safetensors", shardA), hubFile("t5/two.safetensors", shardB)])
        let mapping = SafetensorsFixture.mapping()
        let library = library()
        library.spaceProvider = { 0 }
        let record = library.add(repo, plan: plan("Prepared", repo, ["unet.safetensors", "t5/one.safetensors", "t5/two.safetensors"], mapping: mapping),
                                 group: .image)
        XCTAssertTrue(library.record(id: record.id)?.downloadProblem?.contains("to prepare") == true)

        // A cancelled download left 40 000 bytes of the unet.
        let unetFile = try XCTUnwrap(record.files.first { $0.path == "unet.safetensors" })
        try FileManager.default.createDirectory(at: library.blobs, withIntermediateDirectories: true)
        try unet.prefix(40_000).write(to: library.blobURL(unetFile).appendingPathExtension("part"))
        let total = Int64(unet.count + shardA.count + shardB.count)
        XCTAssertEqual(library.remainingBytes(record.files), total - 40_000)
        XCTAssertEqual(library.preparationBytes(record), Int64(shardA.count + shardB.count))

        let needed = library.requiredSpace(record)
        library.spaceProvider = { needed - 1 }
        library.download(record.id)
        XCTAssertTrue(library.record(id: record.id)?.downloadProblem?.hasPrefix("Not enough space") == true)
        library.spaceProvider = { needed }
        library.download(record.id)
        try await wait { library.record(id: record.id)?.installed == true }
        XCTAssertEqual(hub.count("unet.safetensors"), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.preparedURL("t5xxl.safetensors", record).path))
        XCTAssertEqual(library.preparationBytes(record), 0)
    }

    func testInterruptAndRetryPreservesCumulativeProgressAndResumesPartialFile() async throws {
        let first = bytes(100_000, seed: 11)
        let second = bytes(200_000, seed: 22)
        let repo = repository([hubFile("first.bin", first), hubFile("second.bin", second)])
        let library = library()
        library.spaceProvider = { 10_000_000 }
        let hub = self.hub
        hub.chunk = 20_000
        hub.delay = .milliseconds(5)

        let secondStarted = OSAllocatedUnfairLock(initialState: false)
        library.fetcher = { url, _, destination, progress in
            if url.lastPathComponent == "second.bin" {
                let manager = FileManager.default
                if !manager.fileExists(atPath: destination.path) { manager.createFile(atPath: destination.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: destination)
                defer { try? handle.close() }
                let existing = Int(try handle.seekToEnd())
                progress(Int64(existing))
                if !secondStarted.withLock({ let was = $0; $0 = true; return was }) {
                    // Write 80 KB then simulate a mid-file network drop.
                    let partialEnd = min(second.count, 80_000)
                    try handle.write(contentsOf: second[existing..<partialEnd])
                    progress(Int64(partialEnd))
                    throw LocalModelError("The network connection was lost.")
                }
                XCTAssertEqual(existing, 80_000, "Retry must resume from the 80 KB partial offset")
                try await hub.fetch(url, destination, progress)
                return
            }
            try await hub.fetch(url, destination, progress)
        }

        let record = library.add(repo, plan: plan("TwoFiles", repo, ["first.bin", "second.bin"]), group: .image)
        try await wait { library.record(id: record.id)?.downloadProblem == "The network connection was lost." && library.activity[record.id] == nil }

        let stopped = try XCTUnwrap(library.record(id: record.id))
        let secondFile = try XCTUnwrap(stopped.files.first { $0.path == "second.bin" })
        XCTAssertEqual(library.partialBytes(secondFile), 80_000)
        XCTAssertEqual(library.downloadedBytes(stopped.files), 180_000)
        XCTAssertEqual(library.remainingBytes(stopped.files), 120_000)

        var observedDuringRetry: [(received: Int64, total: Int64?)] = []
        library.download(record.id)
        try await wait {
            if case .downloading(_, let received, let total, _)? = library.activity[record.id] {
                observedDuringRetry.append((received, total))
            }
            return library.record(id: record.id)?.installed == true && library.activity[record.id] == nil
        }

        XCTAssertFalse(observedDuringRetry.isEmpty)
        for sample in observedDuringRetry {
            XCTAssertEqual(sample.total, 300_000, "Retry must keep the full model total instead of resetting to remaining bytes")
            XCTAssertGreaterThanOrEqual(sample.received, 180_000, "Retry must continue from prior downloaded bytes instead of resetting to 0")
        }
        XCTAssertEqual(hub.count("first.bin"), 1, "Already-verified file must not be downloaded again")
        XCTAssertEqual(try Data(contentsOf: library.blobURL(secondFile)), second)
    }

    func testPrematureEOFPreservesPartialFileAndCompletePartialSkipsRefetch() async throws {
        let payload = bytes(120_000, seed: 33)
        let repo = repository([hubFile("weights.bin", payload)])
        let library = library()
        library.spaceProvider = { 10_000_000 }

        // 1. Fetcher stops early without throwing (simulating premature EOF): install must NOT delete .part.
        library.fetcher = { _, _, destination, progress in
            try payload.prefix(50_000).write(to: destination)
            progress(50_000)
        }
        let record = library.add(repo, plan: plan("Single", repo, ["weights.bin"]), group: .image)
        try await wait { library.record(id: record.id)?.downloadProblem != nil && library.activity[record.id] == nil }

        let file = try XCTUnwrap(library.record(id: record.id)?.files.first)
        XCTAssertEqual(library.partialBytes(file), 50_000, "Incomplete transfer must preserve .part bytes instead of deleting them")
        XCTAssertEqual(library.downloadedBytes([file]), 50_000)

        // 2. If .part already holds 100% of the bytes (e.g. interrupted during verification), Retry verifies without fetching again.
        try payload.write(to: library.blobURL(file).appendingPathExtension("part"))
        let fetchCalls = OSAllocatedUnfairLock(initialState: 0)
        library.fetcher = { _, _, _, _ in
            fetchCalls.withLock { $0 += 1 }
            throw LocalModelError("Should not re-fetch a complete partial file")
        }
        library.download(record.id)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }
        XCTAssertEqual(fetchCalls.withLock { $0 }, 0)
        XCTAssertEqual(try Data(contentsOf: library.blobURL(file)), payload)
    }

    func testImmediateRetryWhilePreviousBlobCancellationFinishesRecoversCleanly() async throws {
        let payload = bytes(90_000, seed: 44)
        let repo = repository([hubFile("slow.bin", payload)])
        let library = library()
        library.spaceProvider = { 10_000_000 }
        let hub = self.hub
        let attempt = OSAllocatedUnfairLock(initialState: 0)

        library.fetcher = { url, _, destination, progress in
            let current = attempt.withLock { $0 += 1; return $0 }
            if current == 1 {
                try payload.prefix(30_000).write(to: destination)
                progress(30_000)
                // Simulate a slow cancellation that throws a non-CancellationError (like NSURLErrorNetworkConnectionLost).
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                try? await Task.sleep(for: .milliseconds(120))
                throw URLError(.networkConnectionLost)
            }
            let existing = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            XCTAssertEqual(existing, 30_000)
            try await hub.fetch(url, destination, progress)
        }

        let record = library.add(repo, plan: plan("Slow", repo, ["slow.bin"]), group: .image)
        try await wait {
            if case .downloading(_, let received, _, _)? = library.activity[record.id] { return received >= 30_000 }
            return false
        }
        library.cancel(record.id)
        try await wait { library.activity[record.id] == nil && library.record(id: record.id)?.downloadProblem != nil }

        // Immediately retry while attempt 1 is still winding down in the background.
        library.download(record.id)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }
        XCTAssertEqual(attempt.withLock { $0 }, 2)
        let file = try XCTUnwrap(library.record(id: record.id)?.files.first)
        XCTAssertEqual(try Data(contentsOf: library.blobURL(file)), payload)
    }

    func testHubDownloadHandlesRange206PrematureEOFAnd416() async throws {
        XCTAssertEqual(HubDownload.parseContentRange("bytes 100-199/500"), .range(start: 100, end: 199, total: 500))
        XCTAssertEqual(HubDownload.parseContentRange("bytes */500"), .unsatisfied(total: 500))
        XCTAssertNil(HubDownload.parseContentRange("invalid"))

        let payload = bytes(64_000, seed: 55)
        let mode = OSAllocatedUnfairLock(initialState: "truncate-once")
        let seenRanges = OSAllocatedUnfairLock(initialState: [String]())
        let dropTrigger = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let dropFired = OSAllocatedUnfairLock(initialState: false)

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let ready = expectation(description: "HTTP listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .userInitiated))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let requestText = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let lines = requestText.components(separatedBy: "\r\n")
                let rangeHeader = lines.first { $0.lowercased().hasPrefix("range:") }
                    .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
                if let rangeHeader { seenRanges.withLock { $0.append(rangeHeader) } }

                var offset = 0
                if let rangeHeader, rangeHeader.hasPrefix("bytes="), let dash = rangeHeader.firstIndex(of: "-") {
                    offset = Int(rangeHeader[rangeHeader.index(rangeHeader.startIndex, offsetBy: 6)..<dash]) ?? 0
                }

                if offset >= payload.count {
                    let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(payload.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    return
                }

                let shouldTruncate = mode.withLock { current -> Bool in
                    if current == "truncate-once" { current = "full"; return true }
                    return false
                }
                let remaining = payload.count - offset
                let sendCount = shouldTruncate ? min(remaining, 20_000) : remaining
                let header: String
                if offset > 0 {
                    header = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(offset)-\(payload.count - 1)/\(payload.count)\r\nContent-Length: \(remaining)\r\nConnection: close\r\n\r\n"
                } else {
                    header = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                }
                var body = Data(header.utf8)
                body.append(payload[offset..<(offset + sendCount)])
                if shouldTruncate {
                    // Hold the socket open until the client has written the 20 KB chunk, then drop mid-stream.
                    let drop: @Sendable () -> Void = { connection.cancel() }
                    let alreadyReady = dropFired.withLock { $0 }
                    if alreadyReady {
                        connection.send(content: body, completion: .contentProcessed { _ in drop() })
                    } else {
                        dropTrigger.withLock { $0 = drop }
                        connection.send(content: body, completion: .contentProcessed { _ in })
                    }
                } else {
                    connection.send(content: body, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: .global(qos: .userInitiated))
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let url = URL(string: "http://127.0.0.1:\(port)/file.bin")!
        let part = root.appending(path: "hub-test.part")

        // 1. First request drops after client receives 20 KB -> throws, but keeps 20 KB on disk.
        do {
            try await HubDownload.fetch(url, repo: "test/model", to: part) { written in
                if written >= 20_000 {
                    let trigger = dropTrigger.withLock { fn -> (@Sendable () -> Void)? in
                        let current = fn
                        fn = nil
                        return current
                    }
                    dropFired.withLock { $0 = true }
                    trigger?()
                }
            }
            XCTFail("Expected premature EOF to fail")
        } catch {}
        let keptAfterDrop = (try FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value
        XCTAssertEqual(keptAfterDrop, 20_000)

        // 2. Second request resumes with Range: bytes=20000- and finishes the file.
        try await HubDownload.fetch(url, repo: "test/model", to: part) { _ in }
        XCTAssertEqual(try Data(contentsOf: part), payload)
        XCTAssertTrue(seenRanges.withLock { $0.contains("bytes=20000-") })

        // 3. Third request with complete .part receives 416 bytes */64000 -> succeeds without losing bytes.
        try await HubDownload.fetch(url, repo: "test/model", to: part) { _ in }
        XCTAssertEqual(try Data(contentsOf: part), payload)

        // 4. Fourth request with oversized corrupt .part receives 416 bytes */64000 -> automatically restarts from 0.
        try (payload + Data(repeating: 9, count: 100)).write(to: part)
        try await HubDownload.fetch(url, repo: "test/model", to: part) { _ in }
        XCTAssertEqual(try Data(contentsOf: part), payload)
    }

    // MARK: Integrity

    private func readyRecord() async throws -> (LocalModelLibrary, LocalModelRecord) {
        let shardA = SafetensorsFixture.shard(tensor: "a.weight", bytes: [UInt8](repeating: 1, count: 3000))
        let shardB = SafetensorsFixture.shard(tensor: "b.weight", bytes: [UInt8](repeating: 2, count: 3000))
        let repo = repository([hubFile("unet.safetensors", bytes(50_000, seed: 4)), hubFile("t5/one.safetensors", shardA),
                               hubFile("t5/two.safetensors", shardB)])
        let library = library()
        library.spaceProvider = { 10_000_000 }
        let record = library.add(repo, plan: plan("Prepared", repo, ["unet.safetensors", "t5/one.safetensors", "t5/two.safetensors"],
                                                  mapping: SafetensorsFixture.mapping()), group: .image)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }
        let installed = try XCTUnwrap(library.record(id: record.id))
        library.update(record.id) {
            $0.readiness[.textToImage] = OperationReadiness(state: .ready, key: library.readinessKey(installed, .textToImage), seconds: 3)
        }
        XCTAssertTrue(library.isReady(try XCTUnwrap(library.record(id: record.id)), .textToImage))
        return (library, try XCTUnwrap(library.record(id: record.id)))
    }

    func testTruncatedFileClearsReadinessAcrossRelaunchUntilRepaired() async throws {
        let (library, record) = try await readyRecord()
        let unet = try XCTUnwrap(record.files.first { $0.path == "unet.safetensors" })
        let handle = try FileHandle(forWritingTo: library.blobURL(unet))
        try handle.truncate(atOffset: 1000)
        try handle.close()

        library.refresh()
        var current = try XCTUnwrap(library.record(id: record.id))
        XCTAssertFalse(current.installed)
        XCTAssertFalse(library.isReady(current, .textToImage))
        XCTAssertTrue(current.readiness.isEmpty, "Results for the old files are cleared")
        XCTAssertEqual(current.integrityProblem, "unet.safetensors changed on disk since it was verified.")
        let local = MediaChoice.image(StoryboardImageModel(provider: .local, model: nil, localModel: record.ref))
        XCTAssertEqual(MediaChoices(defaults: UserDefaults(suiteName: "probe-\(UUID())")!, library: library).problem(local, .textToImage), "Needs repair",
                       "The operation is unavailable and points at the repair")

        // Relaunch offline: the problem is still reported.
        let relaunched = LocalModelLibrary(root: root)
        relaunched.fetcher = library.fetcher
        relaunched.spaceProvider = { 10_000_000 }
        current = try XCTUnwrap(relaunched.record(id: record.id))
        XCTAssertFalse(current.installed)
        XCTAssertNotNil(current.integrityProblem)

        relaunched.download(record.id)
        try await wait { relaunched.record(id: record.id)?.installed == true && relaunched.activity[record.id] == nil }
        current = try XCTUnwrap(relaunched.record(id: record.id))
        XCTAssertNil(current.integrityProblem)
        XCTAssertFalse(relaunched.isReady(current, .textToImage), "The check has to run again")
        XCTAssertEqual(hub.count("unet.safetensors"), 2, "Only the changed file was fetched again")
        XCTAssertEqual(hub.count("t5/one.safetensors"), 1)
    }

    func testTouchedButUnchangedFileIsReverifiedWithoutDownloading() async throws {
        let (library, record) = try await readyRecord()
        let unet = try XCTUnwrap(record.files.first { $0.path == "unet.safetensors" })
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: library.blobURL(unet).path)
        library.refresh()
        XCTAssertFalse(try XCTUnwrap(library.record(id: record.id)).installed)
        library.download(record.id)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }
        XCTAssertEqual(hub.count("unet.safetensors"), 1, "The checksum still matched")
    }

    func testDeletedPreparedFileIsRecreatedByRepair() async throws {
        let (library, record) = try await readyRecord()
        let output = library.preparedURL("t5xxl.safetensors", record)
        try FileManager.default.removeItem(at: output)
        library.refresh()
        let current = try XCTUnwrap(library.record(id: record.id))
        XCTAssertFalse(current.installed)
        XCTAssertEqual(current.integrityProblem, "The prepared file t5xxl.safetensors is missing or changed.")
        XCTAssertFalse(library.isReady(current, .textToImage))

        library.download(record.id)
        try await wait { library.record(id: record.id)?.installed == true && library.activity[record.id] == nil }
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try SafetensorsFile.entries(output).map(\.name).sorted(), ["a.weight", "b.weight"])
        XCTAssertEqual(hub.count("unet.safetensors"), 1, "Nothing was downloaded again")
    }

    // MARK: Clip checks

    func testSamplingReportsARepaintBeforeTheNextStep() {
        let updates = expectation(description: "Single sampling update")
        let log = EngineProcess.Log { step in
            XCTAssertEqual(step, .init(done: 3, total: 20, rate: "12.34s/it"))
            updates.fulfill()
        }
        log.consume(Data("\r|######| 4/4 - 1.23GB/s\u{1b}[K\r|==>  | 3/".utf8))
        log.consume(Data("20 - 12.34s/it - ETA 03:45\u{1b}[".utf8))
        log.consume(Data("K".utf8))
        wait(for: [updates], timeout: 1)
    }

    func testClipChecksRequireExactFramesRateAndMovement() async throws {
        let moving = try await clip(frames: 33, fps: 16) { $0 % 2 }
        let inspection = try await EngineVideo.inspect(moving)
        XCTAssertEqual(inspection.frames, 33)
        XCTAssertFalse(inspection.hasAudio)
        XCTAssertEqual(inspection.fps, 16, accuracy: 0.5)
        XCTAssertNil(EngineVideo.problem(inspection, width: 320, height: 192, frames: 33, fps: 16))
        XCTAssertEqual(EngineVideo.problem(inspection, width: 320, height: 192, frames: 9, fps: 16), "The clip has 33 frames instead of 9.")
        XCTAssertEqual(EngineVideo.problem(inspection, width: 320, height: 192, frames: 33, fps: 24), "The clip plays at 16.0 fps instead of 24.")
        XCTAssertNotNil(EngineVideo.problem(inspection, width: 832, height: 480, frames: 33, fps: 16))

        let frozen = try await EngineVideo.inspect(try await clip(frames: 33, fps: 16) { _ in 0 })
        XCTAssertEqual(EngineVideo.problem(frozen, width: 320, height: 192, frames: 33, fps: 16), "The clip does not move: its frames are nearly identical.")
    }

    func testClipExportKeepsStereoSoundtrack() async throws {
        let sampleRate = 32_000
        let frameCount = 90
        let soundtrack = EngineVideo.Soundtrack(sampleRate: sampleRate, channels: 2,
                                                pcm: Data(count: frameCount * sampleRate / 24 * 2 * 2))
        let video = try await clip(frames: frameCount, fps: 24, soundtrack: soundtrack) { $0 % 2 }
        let inspection = try await EngineVideo.inspect(video)
        XCTAssertEqual(inspection.frames, frameCount)
        XCTAssertTrue(inspection.hasAudio)
    }

    private func clip(frames: Int, fps: Int, soundtrack: EngineVideo.Soundtrack? = nil, layout: (Int) -> Int) async throws -> Data {
        let pictures = try (0..<frames).map { try LocalFrames.syntheticFrame(layout: layout($0), width: 320, height: 192) }
        let url = root.appending(path: "clip-\(UUID().uuidString).mp4")
        let contents = EngineVideo.Contents(fps: Double(fps), width: 320, height: 192, frames: pictures, soundtrack: soundtrack)
        try EngineVideo.write(contents, fps: Double(fps), to: url)
        return try Data(contentsOf: url)
    }
}

enum SafetensorsFixture {
    static func multi(_ tensors: [(name: String, dtype: String, shape: [Int], data: Data)]) -> Data {
        var header: [String: Any] = [:]
        var body = Data()
        for item in tensors {
            let start = body.count
            body.append(item.data)
            header[item.name] = ["dtype": item.dtype, "shape": item.shape, "data_offsets": [start, body.count]]
        }
        let headerData = try! JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var count = UInt64(headerData.count).littleEndian
        var data = Data(bytes: &count, count: 8)
        data.append(headerData)
        data.append(body)
        return data
    }

    static func shard(tensor: String, bytes: [UInt8]) -> Data {
        let header = try! JSONSerialization.data(withJSONObject: [tensor: ["dtype": "U8", "shape": [bytes.count], "data_offsets": [0, bytes.count]]])
        var count = UInt64(header.count).littleEndian
        var data = Data(bytes: &count, count: 8)
        data.append(header)
        data.append(contentsOf: bytes)
        return data
    }

    static func mapping() -> EngineMapping {
        EngineMapping(components: [.init(flag: .diffusionModel, file: "unet.safetensors"), .init(flag: .t5xxl, file: "t5xxl.safetensors", prepared: true)],
                      preparations: [.init(kind: .mergeSafetensors, inputs: ["t5/one.safetensors", "t5/two.safetensors"], output: "t5xxl.safetensors")],
                      settings: .init(steps: 4, cfgScale: 1, sampler: "euler"), operations: [.textToImage], inputs: [], origin: .builtIn("Test"))
    }
}
