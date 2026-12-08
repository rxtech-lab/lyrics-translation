import CryptoKit
import Foundation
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
            let data: Data = try lock.withLock {
                guard let name = contents.keys.first(where: { url.path.hasSuffix("/" + $0) }), let data = contents[name] else {
                    throw LocalModelError("404 \(url.path)")
                }
                requests[name, default: 0] += 1
                active[name, default: 0] += 1
                mostConcurrent[name] = max(mostConcurrent[name, default: 0], active[name, default: 0])
                return data
            }
            let name = lock.withLock { contents.keys.first { url.path.hasSuffix("/" + $0) } ?? "" }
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
