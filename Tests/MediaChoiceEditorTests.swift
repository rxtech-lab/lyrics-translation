import Foundation
import XCTest
@testable import LyricStudio

/// Menu entries, editor submissions and agent mapping against a library in a temporary folder.
@MainActor
final class MediaChoiceEditorTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "media-choice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "blobs"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// An installed record whose files are verified on disk.
    private func installed(_ title: String, files: [String: Data], mapping: EngineMapping?) throws -> LocalModelRecord {
        let entries = files.map { path, data in LocalModelFile(path: path, size: Int64(data.count), sha256: VideoStoryboard.hash(data)) }
        for entry in entries {
            let url = root.appending(path: "blobs/\(entry.blob)")
            try files[entry.path]!.write(to: url)
            try IntegrityMarker.write(url, key: entry.integrityKey)
        }
        return LocalModelRecord(ref: LocalModelRef(repo: "test/\(title.lowercased())", revision: String(repeating: "b", count: 40), variant: "main"),
                                group: .image, title: title, pipelineTag: nil, gated: false, files: entries, hasCard: false, installed: true,
                                mapping: mapping)
    }

    private func save(_ records: [LocalModelRecord]) throws {
        try JSONEncoder().encode(records).write(to: root.appending(path: "library.json"))
    }

    private func defaults() -> UserDefaults {
        let suite = "media-choice-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    private let textOnly = EngineMapping(components: [.init(flag: .diffusionModel, file: "flux.safetensors")], settings: .init(steps: 4, cfgScale: 1),
                                         operations: [.textToImage], inputs: [], origin: .builtIn("Test"))

    // MARK: Menu entries

    func testEditorShowsIncompatibleDefaultsAsDisabledEntriesWithReasons() throws {
        let flux = try installed("Flux", files: ["flux.safetensors": Data(repeating: 1, count: 1000)], mapping: textOnly)
        try save([flux])
        let library = LocalModelLibrary(root: root)
        let fluxChoice = StoryboardImageModel(provider: .local, model: nil, localModel: flux.ref)
        let media = MediaChoices(defaults: defaults(), library: library, imageDefault: { fluxChoice })
        let deleted = StoryboardImageModel(provider: .local, model: nil, localModel: LocalModelRef(repo: "gone/refiner", revision: "c", variant: "main"))
        media.recordSuccess(.image(deleted), .refineFrame)

        let entries = media.entries(MediaRequirement.refine.forEditor)
        XCTAssertEqual(entries.map(\.label), ["System Settings — Flux (Cannot refine frames)", "Last Used — refiner (Deleted)"])
        XCTAssertEqual(entries.map(\.disabled), [true, true])
        XCTAssertNil(media.resolve(.automatic, MediaRequirement.refine.forEditor).choice, "Refinement waits for a compatible model")
        XCTAssertEqual(media.resolve(.automatic, MediaRequirement.refine.forEditor).label, "Choose a compatible model")

        let codex = MediaChoice.image(StoryboardImageModel(provider: .codex, model: nil))
        XCTAssertEqual(media.resolve(.specific(codex), MediaRequirement.refine.forEditor).choice, codex, "Choosing a compatible model lets it run")
        XCTAssertEqual(media.resolve(.lastUsed, .textToImage).label, "Choose a compatible model")
    }

    func testFlowcyIsOfferedForStoryboardsButNotEditorLayers() {
        let media = MediaChoices(defaults: defaults(), library: LocalModelLibrary(root: root))
        let flowcy = MediaChoice.image(StoryboardImageModel(provider: .flowcy, model: ArtworkModel(id: "flux", name: "Flux", chat: false)))
        XCTAssertNil(media.problem(flowcy, .reference))
        XCTAssertEqual(media.problem(flowcy, MediaRequirement.reference.forEditor), "Draws only from the reviewed storyboard")
        XCTAssertFalse(media.compatibleChoices(MediaRequirement.textToImage.forEditor).contains(flowcy))
    }

    func testRemoteFallbackAfterALocalFailureNeedsConsent() throws {
        let flux = try installed("Flux", files: ["flux.safetensors": Data(repeating: 1, count: 1000)], mapping: textOnly)
        try save([flux])
        let media = MediaChoices(defaults: defaults(), library: LocalModelLibrary(root: root))
        let codex = MediaChoice.image(StoryboardImageModel(provider: .codex, model: nil))
        XCTAssertFalse(media.needsRemoteConsent(codex, .reference))
        media.recordFailure(.image(StoryboardImageModel(provider: .local, model: nil, localModel: flux.ref)), .referenceImage)
        XCTAssertTrue(media.needsRemoteConsent(codex, .reference), "Project pictures would leave this Mac")
        XCTAssertFalse(media.needsRemoteConsent(.image(StoryboardImageModel(provider: .local, model: nil, localModel: flux.ref)), .reference))
    }

    // MARK: Editor submissions

    private func scene(_ id: String, _ medium: StoryboardMedium = .image) -> PreviewScene {
        var shot = VideoStoryboard.Shot(id: id, start: 4, title: "Window", action: "Window")
        shot.end = 8
        shot.userMedium = medium
        return PreviewScene(shot)
    }

    func testLyricEditProceedsWhileABlockedClipConversionStaysQueued() {
        let chat = PreviewRefinementChat()
        chat.draft = "Fix the typo in the second line."
        chat.queue(ShotRefinement(scene: scene("window"), medium: .video))
        XCTAssertTrue(chat.convertsToVideo)

        let blocked = chat.blockedShots(videoAvailable: false)
        XCTAssertEqual(blocked, ["window"])
        XCTAssertTrue(chat.hasWork(excluding: blocked), "The typed edit still runs")
        let instruction = chat.instruction(excluding: blocked)
        XCTAssertTrue(instruction.contains("Fix the typo"))
        XCTAssertFalse(instruction.contains("Switch from"), "The director is not asked to convert the scene")

        chat.beginRefinement(holding: blocked)
        chat.endRefinement(reply: "Fixed the typo.", succeeded: true)
        XCTAssertEqual(chat.shots.map(\.id), ["window"], "The blocked conversion stays queued")
        XCTAssertEqual(chat.draft, "")
        XCTAssertEqual(chat.messages.first?.shots, [], "The sent message did not include the conversion")
        XCTAssertFalse(chat.hasWork(excluding: chat.blockedShots(videoAvailable: false)), "Nothing else is waiting")

        // After a compatible model is chosen, the conversion runs once.
        let ready = chat.blockedShots(videoAvailable: true)
        XCTAssertTrue(ready.isEmpty)
        XCTAssertTrue(chat.instruction(excluding: ready).contains("Switch from"))
        chat.beginRefinement(holding: ready)
        chat.endRefinement(reply: "Converted.", succeeded: true)
        XCTAssertTrue(chat.shots.isEmpty)
    }

    func testQueuedStillsAskForAModelThatRefinesFrames() {
        let chat = PreviewRefinementChat()
        XCTAssertEqual(chat.imageRequirement, MediaRequirement.textToImage.forEditor)
        chat.queue(ShotRefinement(scene: scene("window"), medium: .image, note: "Make the sky warmer"))
        XCTAssertEqual(chat.imageRequirement, MediaRequirement.refine.forEditor)
    }

    // MARK: Agent mapping

    func testAgentSeesTheSavedConfigurationAndCanReportAnUnsupportedModel() async throws {
        let library = LocalModelLibrary(root: root)
        library.spaceProvider = { 1_000_000 }
        let configuration = #"{"_class_name": "StableDiffusionXLRefinerPipeline"}"#
        let repository = HubRepository(id: "test/refiner", revision: String(repeating: "d", count: 40), pipelineTag: "image-to-image", gated: false,
                                       libraryName: "diffusers", tags: [], files: [], card: "# Refiner", configuration: configuration)
        let record = library.add(repository, plan: LocalModelPlan(name: "Weights", files: []), group: .image)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(library.configuration(for: try XCTUnwrap(library.record(id: record.id))), configuration)

        var prompts: [String] = []
        do {
            try await ModelMappingAgent.map(record.id, agent: AgentSetting(id: "Mapper", provider: "Claude Code"), library: library) { _, prompt in
                prompts.append(prompt)
                return #"{"unsupported": "The engine has no SDXL refiner pipeline."}"#
            }
            XCTFail("An unsupported model is not mapped")
        } catch let error as ModelMappingAgent.Unsupported {
            XCTAssertEqual(error.reason, "The engine has no SDXL refiner pipeline.")
        }
        XCTAssertEqual(prompts.count, 1, "An unsupported answer ends the mapping")
        XCTAssertTrue(prompts[0].contains("StableDiffusionXLRefinerPipeline"))
        XCTAssertEqual(library.record(id: record.id)?.mappingBlocker, "The engine has no SDXL refiner pipeline.")
        XCTAssertNil(library.record(id: record.id)?.mapping)
        XCTAssertThrowsError(try ModelMappingAgent.parse(#"{"unsupported": "x", "steps": 4}"#))
    }

    func testAMappingWhosePreparationFailsIsNotSaved() async throws {
        let record = try installed("Broken", files: ["weights.pth": Data("not a checkpoint".utf8)], mapping: nil)
        try save([record])
        let library = LocalModelLibrary(root: root)
        let reply = """
        {"components": [{"flag": "diffusion-model", "file": "unet.safetensors", "prepared": true}],
         "preparations": [{"kind": "torchToSafetensors", "inputs": ["weights.pth"], "output": "unet.safetensors"}],
         "settings": {"steps": 20, "cfgScale": 5}, "operations": ["textToImage"]}
        """
        do {
            try await ModelMappingAgent.map(record.id, agent: AgentSetting(id: "Mapper", provider: "Claude Code"), library: library) { _, _ in reply }
            XCTFail("Preparation should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Preparing the files for this mapping failed"))
        }
        XCTAssertNil(library.record(id: record.id)?.mapping)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.preparedURL("unet.safetensors", record).path))
        XCTAssertNil(library.activity[record.id])
    }

    // MARK: Cache identity

    func testLayerCacheKeysFollowTheModelAndItsRevision() {
        var first = ArtworkConfiguration()
        first.provider = .local
        first.localModel = LocalModelRef(repo: "a/flux", revision: "1", variant: "main")
        var revised = first
        revised.localModel = LocalModelRef(repo: "a/flux", revision: "2", variant: "main")
        var other = first
        other.localModel = LocalModelRef(repo: "b/sd", revision: "1", variant: "main")
        func key(_ configuration: ArtworkConfiguration, engine: String = "e1") -> String {
            VideoArtist.layerKey(configuration, engine: engine, opaque: true, prompt: "a red ball", reference: nil)
        }
        XCTAssertNotEqual(key(first), key(revised))
        XCTAssertNotEqual(key(first), key(other))
        XCTAssertNotEqual(key(first), key(first, engine: "e2"), "A new engine version or mapping redraws")
        XCTAssertEqual(key(first), key(first))
    }
}
