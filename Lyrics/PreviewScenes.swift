import AppKit
import AVFoundation
import RxAgentSDK

/// Reads the plan embedded in the playing version, including changes made after storyboard approval.
struct PreviewScene: Identifiable, Equatable {
    let id: String
    let title: String
    let start: Double
    let end: Double
    let medium: StoryboardMedium

    init(_ shot: VideoStoryboard.Shot) {
        id = shot.id
        title = shot.title
        start = shot.start
        end = shot.end
        medium = shot.medium
    }

    init?(_ value: [String: JSONValue]) {
        guard let id = value["id"]?.stringValue, let start = value["start"]?.numberValue,
              let end = value["end"]?.numberValue, end > start else { return nil }
        self.id = id
        title = value["title"]?.stringValue ?? id
        self.start = start
        self.end = end
        medium = value["clip"]?.stringValue?.isEmpty == false ? .video : .image
    }
}

struct PreviewScenePlan {
    private let source: String
    private let range: Range<String.Index>
    private let root: [String: JSONValue]
    let shots: [[String: JSONValue]]
    var scenes: [PreviewScene] { shots.compactMap(PreviewScene.init) }

    init?(_ source: String?) {
        guard let source, let marker = source.range(of: #"export\s+const\s+storyboard\s*=\s*"#, options: .regularExpression),
              let end = source[marker.upperBound...].lastIndex(of: "}") else { return nil }
        let range = marker.upperBound..<source.index(after: end)
        guard let root = try? JSONDecoder().decode([String: JSONValue].self, from: Data(source[range].utf8)),
              let values = root["shots"]?.arrayValue else { return nil }
        let shots = values.compactMap(\.objectValue)
        guard shots.count == values.count else { return nil }
        self.source = source
        self.range = range
        self.root = root
        self.shots = shots
    }

    func replacing(_ index: Int, with shot: [String: JSONValue]) throws -> String {
        var root = root, shots = shots
        shots[index] = shot
        root["shots"] = .array(shots.map(JSONValue.object))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return source.replacingCharacters(in: range, with: String(decoding: try encoder.encode(root), as: UTF8.self))
    }
}

/// Converts the staged media in the director's working copy. The original video remains playable.
@MainActor struct PreviewSceneMedia {
    let video: LyricVideoScript
    let board: VideoStoryboard?

    func convert(id: String, to medium: StoryboardMedium, movement: String, in workspace: VideoWorkspace) async throws {
        let source = workspace.files()["storyboard.ts"]
        guard let plan = PreviewScenePlan(source), let index = plan.shots.firstIndex(where: { $0["id"]?.stringValue == id }),
              let scene = PreviewScene(plan.shots[index]) else { throw ArtworkError("Cannot find shot \(id) in the playing version.") }
        guard scene.medium != medium else { return }
        var staged = plan.shots[index]
        let original = board?.shots.first { $0.id == id }
        let layers = staged["layers"]?.arrayValue ?? []
        if medium == .image {
            guard let clip = staged["clip"]?.stringValue else { throw ArtworkError("The scene’s clip is missing.") }
            if layers.isEmpty {
                let url = try workspace.assetURL(named: clip)
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                let image = try await generator.image(at: .zero).image
                guard let picture = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.94]) else {
                    throw ArtworkError("Could not save the clip’s opening frame.")
                }
                let name = "still-\(UUID().uuidString).jpg"
                try Task.checkCancellation()
                try VideoWorkspace.writeAssets([name: picture], to: workspace.root)
                staged["layers"] = [["src": .string(name), "role": "background", "motion": "still", "x": 0.5, "y": 0.5,
                                     "height": 1, "aspect": .number(Double(image.width) / Double(image.height)), "edges": ""]]
            }
            staged["previousClip"] = staged.removeValue(forKey: "clip")
        } else if movement.isEmpty, let previous = staged["previousClip"]?.stringValue,
                  FileManager.default.fileExists(atPath: try workspace.assetURL(named: previous).path) {
            try await FlowcyMediaJournal.checkClip(workspace.assetURL(named: previous), duration: scene.end - scene.start)
            staged["clip"] = .string(previous)
        } else {
            let context = board ?? VideoStoryboard(id: video.familyID, track: video.track, look: .initial)
            var shot = original ?? VideoStoryboard.Shot(id: id, start: scene.start, title: scene.title, action: scene.title)
            shot.start = scene.start
            shot.end = scene.end
            if !movement.isEmpty { shot.movement = movement }
            if layers.count == 1, let src = layers[0]["src"]?.stringValue {
                shot.frame = try Data(contentsOf: workspace.assetURL(named: src))
            }
            let (name, clip) = try await generateClip(shot, in: context, progress: { workspace.onActivity?($0) })
            try Task.checkCancellation()
            try VideoWorkspace.writeAssets([name: clip], to: workspace.root)
            staged["clip"] = .string(name)
        }
        try Task.checkCancellation()
        guard workspace.files()["storyboard.ts"] == source else { throw ArtworkError("The shot plan changed during conversion. Read it again before retrying.") }
        try workspace.write(["storyboard.ts": plan.replacing(index, with: staged)])
    }

    private func generateClip(_ shot: VideoStoryboard.Shot, in board: VideoStoryboard, progress: (String) -> Void) async throws -> (String, Data) {
        let account = try await FlowcyClient.shared.accountID()
        let model = try await FlowcyClient.shared.selectedModel(.video)
        let next = try FlowcyMediaRequest.video(board: board, shot: shot, model: model.id, account: account, startsFromFrame: shot.frame != nil)
        let journal = FlowcyMediaJournal(boardID: video.id, root: VideoArtist.cacheDirectory.appending(path: "FlowcyRenderArtwork/PreviewClips"))
        let request: FlowcyMediaRequest
        if let saved = try journal.records().first(where: {
            $0.failure == nil && $0.account == account && $0.body == next.body && $0.scenes.first?.id == shot.id &&
            $0.scenes.first?.revision == next.scenes.first?.revision
        }) {
            request = saved
        } else {
            try journal.save(next)
            request = next
        }
        guard let clip = try await journal.run(request, progress: progress).first else { throw ArtworkError("Flowcy returned no clip for \(shot.title).") }
        return ("clip-\(request.id.uuidString).mp4", clip)
    }
}
