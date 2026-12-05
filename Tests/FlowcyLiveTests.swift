import SwiftUI
import XCTest
@testable import LyricStudio

final class FlowcyLiveTests: XCTestCase {
    /// Run in the Release configuration with TEST_RUNNER_FLOWCY_VERIFY_LIVE_CATALOG=1.
    /// Uses LyricStudio's normal RxAuth connection and performs a read-only catalog fetch.
    @MainActor func testConnectedProductionCatalog() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FLOWCY_VERIFY_LIVE_CATALOG"] == "1")
        try XCTSkipUnless(FlowcyClient.server.scheme == "https", "Select the Release configuration")
        let client = FlowcyClient.shared
        try await client.refreshCatalog()
        XCTAssertFalse((client.accountName ?? "").isEmpty)
        for capability in FlowcyCapability.allCases {
            let models = client.models(for: capability)
            XCTAssertFalse(models.isEmpty, "No enabled models for \(capability.title)")
            print("Flowcy \(capability.title): \(models.count) enabled models")
        }
    }
}

extension FlowcyLiveTests {
    private struct Selection: Codable {
        let account: String
        let text: String
        let image: String
        let video: String
    }

    private func chooseModels(_ catalog: Data, account: String) throws -> Selection {
        struct Catalog: Decodable {
            struct Row: Decodable {
                struct Price: Decodable { let usd: Double; let variants: [String: Double]? }
                let id: String, capability: String, provider: String
                let mediaPrice: Price?
            }
            let models: [Row]
        }
        let rows = try JSONDecoder().decode(Catalog.self, from: catalog).models
        func priced(_ kind: String) throws -> String {
            let choices = rows.filter { $0.capability == kind }.compactMap { row -> (String, Double)? in
                guard let price = row.mediaPrice else { return nil }
                let video = kind == "video"
                guard !video || ["google", "gateway"].contains(row.provider) else { return nil }
                let tier = video ? "720p" : row.provider == "google" ? "1k" : "medium"
                let unit = price.variants.map { $0[tier] } ?? price.usd
                guard let unit, unit > 0 else { return nil }
                let units = video ? (try? FlowcyVideoOptions.duration(modelID: row.id, provider: row.provider, sceneLength: 2)) ?? 4 : 1
                return (row.id, unit * Double(units))
            }
            return try XCTUnwrap(choices.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.first?.0, "No priced compatible \(kind) model")
        }
        let text = rows.filter { ["chat", "work"].contains($0.capability) }.map(\.id).sorted()
        let saved = FlowcyCapability.translation.savedModelID
        let chosen = text.first { $0 == saved } ?? text.first { id in
            ["flash", "mini", "haiku"].contains { id.lowercased().contains($0) }
        } ?? text.first
        return try Selection(account: account, text: XCTUnwrap(chosen), image: priced("image"), video: priced("video"))
    }

    /// Explicit opt-in only. Reuse the same private run directory to replay a paid media request.
    @MainActor func testProductionTranslationImagesAndVideo() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["FLOWCY_VERIFY_LIVE_GENERATION"] == "1" && FlowcyClient.server.scheme == "https")
        let path = try XCTUnwrap(env["FLOWCY_LIVE_RUN_DIRECTORY"], "Set an absolute, private directory for this run")
        guard path.hasPrefix("/") else { throw FlowcyError("Use an absolute fixture directory.") }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let shared = FlowcyClient.shared
        let account = try await shared.accountID()
        let selectionFile = root.appending(path: "models.json")
        let models: Selection
        if fm.fileExists(atPath: selectionFile.path) {
            models = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionFile))
            guard models.account == account else { throw FlowcyError("Resume with the account that started this run.") }
        } else {
            let catalog = try await shared.data(path: "/api/v1/models", accountID: account)
            models = try chooseModels(catalog, account: account)
            try JSONEncoder().encode(models).write(to: selectionFile, options: .atomic)
        }
        print("Live Flowcy models: \(models.text), \(models.image), \(models.video)")
        let file = root.appending(path: "live.lyricstudio")
        var song: Song
        if fm.fileExists(atPath: file.path) {
            song = try JSONDecoder().decode(Song.self, from: Data(contentsOf: file))
        } else {
            song = Song()
            song.lines = [LyricLine(original: "Bonjour"), LyricLine(original: "Merci"),
                          LyricLine(original: "La mer", translated: "The sea", approved: true)]
            var board = VideoStoryboard(track: "original", look: VideoLook())
            board.title = "Daybreak at the shore"
            board.planningMode = .suggestVideo
            board.imageModel = .init(provider: .flowcy, model: .init(id: models.image, name: models.image, chat: false))
            board.shots = [
                .init(id: "shore", start: 0, end: 2, title: "Shore", picture: "A quiet blue shoreline at dawn, soft watercolor, no lettering.", userMedium: .image),
                .init(id: "wave", start: 2, end: 4, title: "Wave", picture: "Waves on the beach.", userMedium: .video, movementPrompt: "A small wave rolls across a quiet blue shoreline at dawn. Static wide shot, no people, no lettering."),
                .init(id: "shell", start: 4, end: 6, title: "Shell", picture: "A single white seashell in wet blue sand at dawn, watercolor, no lettering.", userMedium: .image)
            ]
            song.storyboards = [board]
            try JSONEncoder().encode(song).write(to: file, options: .atomic)
        }
        let untouched = song.lines[2]
        if song.jobs.first?.state != .completed {
            let suite = "test.flowcy.live." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(models.text, forKey: FlowcyCapability.translation.key)
            let pipeline = Pipeline(flowcy: FlowcyClient(defaults: defaults))
            var saveError: Error?
            let binding = Binding(get: { song }, set: { updated in
                song = updated
                do { try JSONEncoder().encode(updated).write(to: file, options: .atomic) }
                catch { saveError = error }
            })
            if let job = song.jobs.first { pipeline.resume(job, song: binding) }
            else {
                pipeline.start(song: binding, lines: Set(song.lines.prefix(2).map(\.id)), instruction: "Translate into plain English. Use Hello and Thank you where appropriate.", useFlowcy: true)
            }
            while pipeline.running { try await Task.sleep(for: .milliseconds(250)) }
            if let saveError { throw saveError }
            if let error = pipeline.error { XCTFail("Live translation: \(error)") }
        }
        XCTAssertEqual(song.jobs.first?.state, .completed)
        XCTAssertEqual(song.lines[2], untouched)
        XCTAssertTrue(song.lines.prefix(2).allSatisfy { !$0.translated.isEmpty && $0.syllables > 0 && !$0.review.isEmpty })
        var board = try XCTUnwrap(song.storyboards.first)
        let journal = FlowcyMediaJournal(boardID: board.id, root: root.appending(path: "journal"))
        for index in [0, 2, 1] {
            let shot = board.shots[index]
            let isClip = shot.medium == .video
            if isClip ? shot.clip != nil : shot.frame != nil { continue }
            let request: FlowcyMediaRequest
            if let stored = try journal.records().first(where: { $0.scenes.first?.id == shot.id }) {
                if let failure = stored.failure { throw FlowcyError(failure) }
                request = stored
            } else {
                if isClip {
                    let model = try await shared.selectedModel(.video, id: models.video)
                    request = try .video(board: board, shot: shot, model: model.id, provider: model.provider, account: account)
                } else {
                    request = try .image(board: board, shots: [shot], model: models.image, account: account, sheet: false)
                }
                try journal.save(request)
            }
            let acceptance = root.appending(path: "first-acceptance.json")
            func usage(_ stage: String) async throws {
                let destination = root.appending(path: "usage-\(stage).json")
                guard !fm.fileExists(atPath: destination.path) else { return }
                let data = try await shared.data(path: "/api/v1/agent/usage", accountID: account)
                try data.write(to: destination, options: .atomic)
            }
            if isClip {
                try await usage("before")
                if !fm.fileExists(atPath: acceptance.path) {
                    let response = try await shared.data(path: "/api/v1/ai/videos", body: request.body,
                                                         idempotencyKey: request.id.uuidString, accountID: account)
                    _ = try JSONDecoder().decode(FlowcyMediaJournal.Accepted.self, from: response)
                    // Save only to the observer. The app's journal still has no job ID.
                    try response.write(to: acceptance, options: .atomic)
                }
                try await usage("accepted")
            }
            let media = try await journal.run(request) { print("Live \(shot.id): \($0)") }
            let bytes = try XCTUnwrap(media.first)
            if isClip {
                let recovered = try XCTUnwrap(journal.records().first { $0.id == request.id })
                let first = try JSONDecoder().decode(FlowcyMediaJournal.Accepted.self, from: Data(contentsOf: acceptance))
                XCTAssertEqual(recovered.jobID, first.job_id)
                XCTAssertEqual(recovered.pollPath, first.poll_url)
                try await FlowcyMediaJournal.checkClip(journal.result(recovered), duration: shot.end - shot.start)
                try await usage("recovered")
                board.shots[index].clip = bytes
                board.shots[index].clipRequestID = request.id
                board.shots[index].clipKey = board.clipKey(shot)
                print("Recovered original Flowcy job \(first.job_id)")
            } else {
                board.shots[index].frame = bytes
                board.shots[index].frameKey = board.frameKey(shot)
                board.shots[index].frameRequestID = request.id
                board.shots[index].frameProvider = "Flowcy"
                board.shots[index].frameIsFullResolution = !request.sheet
            }
            song.storyboards = [board]
            try JSONEncoder().encode(song).write(to: file, options: .atomic)
        }
        let reopened = try JSONDecoder().decode(Song.self, from: Data(contentsOf: file))
        XCTAssertEqual(reopened.storyboards.first?.shots.compactMap(\.frame).count, 2)
        XCTAssertEqual(reopened.storyboards.first?.shots.compactMap(\.clip).count, 1)
    }
}
