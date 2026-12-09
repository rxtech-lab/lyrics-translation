import AppKit
import AVFoundation
import RxAgentSDK

/// Reads the plan embedded in the playing version, including changes made after storyboard approval.
struct PreviewScene: Identifiable, Codable, Equatable {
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
    /// Shot titles keyed by the clips and stills they show.
    var assetTitles: [String: String] {
        var titles: [String: String] = [:]
        for shot in shots {
            guard let title = shot["title"]?.stringValue else { continue }
            let layers = (shot["layers"]?.arrayValue ?? []).compactMap { $0["src"]?.stringValue }
            for name in layers + [shot["clip"]?.stringValue].compactMap({ $0 }) where titles[name] == nil { titles[name] = title }
        }
        return titles
    }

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
        var shots = shots
        shots[index] = shot
        return try replacingShots(with: shots)
    }

    private func replacingShots(with shots: [[String: JSONValue]]) throws -> String {
        var root = root
        root["shots"] = .array(shots.map(JSONValue.object))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return source.replacingCharacters(in: range, with: String(decoding: try encoder.encode(root), as: UTF8.self))
    }

    /// Carries the rendered pictures forward when the storyboard still calls for the same artwork.
    func reusableImages(from previous: VideoStoryboard, in board: VideoStoryboard, assets: [String: Data]) -> Set<String> {
        guard board.drawsFrames, previous.artworkConfiguration == board.artworkConfiguration else { return [] }
        return Set(board.imageShots.compactMap { shot in
            guard let before = previous.shots.first(where: { $0.id == shot.id && $0.medium == .image }),
                  let staged = shots.first(where: { $0["id"]?.stringValue == shot.id }),
                  staged["clip"]?.stringValue?.isEmpty != false, let layers = staged["layers"]?.arrayValue, !layers.isEmpty,
                  layers.allSatisfy({ $0["src"]?.stringValue.flatMap { assets[$0] } != nil }),
                  (staged["mouths"]?["files"]?.arrayValue ?? []).allSatisfy({ $0.stringValue.flatMap { assets[$0] } != nil }),
                  shot.frame == before.frame, shot.layers == before.layers, shot.mouthSync == before.mouthSync,
                  board.frameKey(shot) == previous.frameKey(before) else { return nil }
            return shot.id
        })
    }

    /// Combines revised storyboard fields with rendered artwork and assets from the video being updated.
    func retainingImages(_ ids: Set<String>, from previous: PreviewScenePlan?, assets: inout [String: Data],
                         adding generated: [String: Data]) throws -> String {
        // The previous source can refer directly to its asset filenames.
        var renamed: [String: String] = [:]
        for (original, data) in generated {
            var name = original, suffix = 2
            while let existing = assets[name], existing != data {
                name = "update-\(suffix)-\(original)"
                suffix += 1
            }
            assets[name] = data
            renamed[original] = name
        }
        let revised = shots.map { shot in
            var shot = shot
            if let clip = shot["clip"]?.stringValue, let name = renamed[clip] { shot["clip"] = .string(name) }
            if let id = shot["id"]?.stringValue, ids.contains(id),
               let saved = previous?.shots.first(where: { $0["id"]?.stringValue == id }) {
                shot["layers"] = saved["layers"]
                shot["mouths"] = saved["mouths"]
                return shot
            }
            if let layers = shot["layers"]?.arrayValue {
                shot["layers"] = .array(layers.map { layer in
                    guard var fields = layer.objectValue, let src = fields["src"]?.stringValue,
                          let name = renamed[src] else { return layer }
                    fields["src"] = .string(name)
                    return .object(fields)
                })
            }
            if var mouths = shot["mouths"]?.objectValue, let files = mouths["files"]?.arrayValue {
                mouths["files"] = .array(files.map { file in
                    file.stringValue.flatMap { renamed[$0] }.map(JSONValue.string) ?? file
                })
                shot["mouths"] = .object(mouths)
            }
            return shot
        }
        return try replacingShots(with: revised)
    }

    /// Transfer the finished staging back to its editable shots, retaining their prompts and footage history.
    func apply(to board: inout VideoStoryboard, assets: [String: Data]) throws {
        let scenes = scenes
        if !scenes.isEmpty, scenes.count == shots.count {
            let saved = board.shots
            board.shots = scenes.map { scene in
                saved.first { $0.id == scene.id } ?? .init(id: scene.id, start: scene.start, end: scene.end, title: scene.title)
            }
        }
        for staged in shots {
            guard let scene = PreviewScene(staged),
                  let index = board.shots.firstIndex(where: { $0.id == scene.id }) else { continue }
            let before = board.shots[index]
            board.shots[index].title = scene.title
            board.shots[index].start = scene.start
            board.shots[index].end = scene.end
            if let camera = staged["camera"]?.stringValue { board.shots[index].camera = camera }
            if let transition = staged["transition"]?.stringValue { board.shots[index].transition = transition }
            if let effects = staged["effects"]?.arrayValue { board.shots[index].effects = effects.compactMap(\.stringValue) }
            if let energy = staged["energy"]?.numberValue { board.shots[index].energy = energy }
            if let lyrics = staged["lyrics"]?.stringValue { board.shots[index].lyrics = lyrics }
            if scene.medium != before.medium { board.shots[index].userMedium = scene.medium }

            // A conversion with a single image layer uses that exact frame, including stills extracted from clips.
            if scene.medium != before.medium, let layers = staged["layers"]?.arrayValue, layers.count == 1,
               let name = layers[0]["src"]?.stringValue {
                guard let frame = assets[name] else { throw ArtworkError("Missing image \(name) for \(scene.title).") }
                if frame != before.frame { board.receive(frame, medium: .image, at: index) }
            }
            if scene.medium == .video, let name = staged["clip"]?.stringValue {
                guard let clip = assets[name] else { throw ArtworkError("Missing clip \(name) for \(scene.title).") }
                if let movement = staged["movement"]?.stringValue { board.shots[index].movement = movement }
                if clip != before.clip {
                    board.receive(clip, medium: .video, at: index, sourceTake: board.shots[index].frameTakeID)
                } else if scene.medium != before.medium, let takeID = before.clipTakeID {
                    board.use(takeID, at: index)
                } else {
                    board.shots[index].clipKey = board.clipKey(board.shots[index])
                }
            }
        }
    }
}

extension Song {
    /// Commit one refinement against the playing video's plan, even when the library has newer versions.
    @MainActor mutating func recordRefinement(_ video: inout LyricVideoScript, of previous: LyricVideoScript, note: String, designEdits: [VideoStoryboard.CharacterDesignEdit] = []) throws {
        video.follow(previous, note: note)
        if let index = storyboards.firstIndex(where: { $0.id == previous.storyboardID }),
           let base = storyboards[index].snapshot(previous.storyboardVersionID) {
            var board = storyboards[index]
            board.startVersion(note)
            if base.versionID != storyboards[index].versionID { board.replacePlan(with: base) }
            for edit in designEdits { try board.applyCharacterDesign(edit) }
            try PreviewScenePlan(video.files?["storyboard.ts"])?.apply(to: &board, assets: video.assets ?? [:])
            storyboards[index] = board
            video.storyboardVersionID = board.versionID
        } else if !designEdits.isEmpty {
            throw ArtworkError("The storyboard version for these design changes is no longer available.")
        }
        if let index = videoHistory.firstIndex(where: { $0.id == previous.id }) {
            videoHistory[index].refinementChat?.clearDraft()
            if videoHistory[index].refinementChat?.isEmpty == true { videoHistory[index].refinementChat = nil }
        }
        videoHistory.insert(video, at: 0)
    }
}

/// Converts the staged media in the director's working copy. The original video remains playable.
@MainActor struct PreviewSceneMedia {
    let video: LyricVideoScript
    var board: VideoStoryboard?
    /// The clip model captured when the refinement started. Nil when no compatible model was chosen.
    var videoChoice: VideoChoice?
    var onMediaBlocked: ((String) -> Void)?
    var onLocalClipProgress: ((LocalClipProgress?) -> Void)?

    func convert(id: String, to medium: StoryboardMedium, movement: String, in workspace: VideoWorkspace) async throws {
        let source = workspace.files()["storyboard.ts"]
        guard let plan = PreviewScenePlan(source), let index = plan.shots.firstIndex(where: { $0["id"]?.stringValue == id }),
              let scene = PreviewScene(plan.shots[index]) else { throw ArtworkError("Cannot find shot \(id) in the playing version.") }
        let movement = movement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard scene.medium != medium || (medium == .video && !movement.isEmpty) else { return }
        var staged = plan.shots[index]
        let original = board?.shots.first { $0.id == id }
        let layers = staged["layers"]?.arrayValue ?? []
        if medium == .image {
            guard let clip = staged["clip"]?.stringValue else { throw ArtworkError("The scene’s clip is missing.") }
            if layers.isEmpty {
                let (picture, aspect) = try await openingFrame(workspace.assetURL(named: clip))
                let name = "still-\(UUID().uuidString).jpg"
                try Task.checkCancellation()
                try VideoWorkspace.writeAssets([name: picture], to: workspace.root)
                staged["layers"] = [["src": .string(name), "role": "background", "motion": "still", "x": 0.5, "y": 0.5,
                                     "height": 1, "aspect": .number(aspect), "edges": ""]]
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
            if shot.frame == nil, context.drawsFrames, let clip = staged["clip"]?.stringValue {
                shot.frame = try await openingFrame(workspace.assetURL(named: clip)).data
            }
            let (name, clip) = try await generateClip(shot, in: context, onPercent: { workspace.onClipProgress?(id, $0) },
                                                      progress: { workspace.onActivity?($0) })
            try Task.checkCancellation()
            try VideoWorkspace.writeAssets([name: clip], to: workspace.root)
            staged["clip"] = .string(name)
            staged["movement"] = .string(shot.movement)
        }
        try Task.checkCancellation()
        guard workspace.files()["storyboard.ts"] == source else { throw ArtworkError("The shot plan changed during conversion. Read it again before retrying.") }
        try workspace.write(["storyboard.ts": plan.replacing(index, with: staged)])
    }

    private func openingFrame(_ url: URL) async throws -> (data: Data, aspect: Double) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        let image = try await generator.image(at: .zero).image
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.94]) else {
            throw ArtworkError("Could not save the clip’s opening frame.")
        }
        return (data, Double(image.width) / Double(image.height))
    }

    private func generateClip(_ shot: VideoStoryboard.Shot, in board: VideoStoryboard, onPercent: @escaping (Int) -> Void,
                              progress: @escaping @MainActor (String) -> Void) async throws -> (String, Data) {
        guard let videoChoice else {
            let message = "No clip model is chosen in the editor's Clips menu."
            onMediaBlocked?(message)
            throw ArtworkError(message + " The scene is unchanged. Tell the user to choose a compatible model and send the request again.")
        }
        let choice = MediaChoice.video(videoChoice)
        do {
            let result: (String, Data)
            switch videoChoice {
            case .flowcy(let id): result = try await flowcyClip(shot, in: board, modelID: id, onPercent: onPercent, progress: progress)
            case .local(let model): result = try await localClip(shot, in: board, model: model, onPercent: onPercent, progress: progress)
            }
            MediaChoices.shared.recordSuccess(choice, .video)
            return result
        } catch {
            if !(error is CancellationError) { MediaChoices.shared.recordFailure(choice, .video) }
            throw error
        }
    }

    private func localClip(_ shot: VideoStoryboard.Shot, in board: VideoStoryboard, model: LocalModelRef,
                           onPercent: @escaping (Int) -> Void,
                           progress: @escaping @MainActor (String) -> Void) async throws -> (String, Data) {
        let record = LocalModelLibrary.shared.record(model)
        let fps = record?.videoFrameRate ?? 16
        let frames = min(81, max(9, Int((shot.end - shot.start) * Double(fps))))
        let startFrame = record?.acceptsVideoStartFrame == true ? shot.frame : nil
        defer { onLocalClipProgress?(nil) }
        let clip = try await LocalGeneration.video(model, prompt: board.clipGenerationPrompt(shot), width: 832, height: 480,
                                                   frames: frames, fps: fps, startFrame: startFrame,
                                                   showPreview: onLocalClipProgress != nil) { update in
            progress(update.label)
            onPercent(update.clipPercent)
            onLocalClipProgress?(update)
        }
        return ("clip-\(UUID().uuidString).mp4", clip.mp4)
    }

    private func flowcyClip(_ shot: VideoStoryboard.Shot, in board: VideoStoryboard, modelID: String, onPercent: (Int) -> Void,
                            progress: (String) -> Void) async throws -> (String, Data) {
        let account = try await FlowcyClient.shared.accountID()
        let model = try await FlowcyClient.shared.videoGenerationModel(id: modelID)
        let next = try FlowcyMediaRequest.video(board: board, shot: shot, model: model.id, provider: model.provider, account: account, startsFromFrame: shot.frame != nil)
        let journal = FlowcyMediaJournal(boardID: video.id, root: VideoArtist.cacheDirectory.appending(path: "FlowcyRenderArtwork/PreviewClips"))
        let request: FlowcyMediaRequest
        let latest = try journal.records().first {
            $0.account == account && $0.body == next.body && $0.scenes.first?.id == shot.id &&
            $0.scenes.first?.revision == next.scenes.first?.revision && $0.frameTakeID == next.frameTakeID
        }
        if let saved = latest, saved.failure == nil, !saved.hasUnconfirmedSubmission {
            request = saved
        } else {
            try journal.save(next)
            request = next
        }
        guard let clip = try await journal.run(request, onPercent: onPercent, progress: progress).first else { throw ArtworkError("Flowcy returned no clip for \(shot.title).") }
        return ("clip-\(request.id.uuidString).mp4", clip)
    }
}
