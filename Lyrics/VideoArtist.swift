import Foundation

/// Draws storyboard pictures and scene layers with the user's configured image provider.
struct VideoArtist: Sendable {
    let configuration: ArtworkConfiguration
    let key: String
    private let cache: URL

    init(_ configuration: ArtworkConfiguration = .load(), cache: URL = Self.cacheDirectory) {
        self.cache = cache
        self.configuration = configuration
        key = configuration.usesEndpoint ? ArtworkKeychain.read(configuration) : ""
    }

    /// Image requests running at once.
    static let parallel = 4

    /// A normalized PNG. `reference` keeps characters and places consistent between pictures.
    /// `operation` tells a local model whether `reference` guides a new picture or is the frame being refined.
    func draw(_ prompt: String, transparent: Bool, reference: Data? = nil, plate: Bool = true, operation: MediaOperation? = nil) async throws -> Data {
        guard configuration.provider != .flowcy else { throw ArtworkError("Generate Flowcy images from the reviewed storyboard.") }
        let reference = try reference.map { try ArtworkPNG.encode($0, keyGreen: false, requireAlpha: false) }
        let raw: Data
        if configuration.provider == .local {
            guard let model = configuration.localModel else { throw ArtworkError("Choose a model on this Mac in Image settings.") }
            let operation = operation ?? (reference == nil ? .textToImage : .referenceImage)
            raw = try await LocalGeneration.image(model, operation: operation, prompt: ArtworkAPI.prompt(prompt, transparent: transparent, native: false, plate: plate),
                                                  width: 1024, height: transparent ? 1024 : 576, reference: reference).png
        } else if configuration.provider == .codex {
            var file: URL?
            if let reference {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("LyricArtwork-\(UUID().uuidString).png")
                try reference.write(to: url); file = url
            }
            defer { if let file { try? FileManager.default.removeItem(at: file) } }
            raw = try await CodexArtwork.generate(prompt: ArtworkAPI.prompt(prompt, transparent: transparent, native: true, plate: plate), reference: file)
        } else {
            raw = try await ArtworkAPI(configuration: configuration, key: key).generate(prompt: prompt, transparent: transparent, reference: reference, plate: plate)
        }
        try Task.checkCancellation()
        let keyed = transparent && configuration.provider != .codex && configuration.model?.nativeTransparency != true
        return try await Task.detached(priority: .userInitiated) { try ArtworkPNG.encode(raw, keyGreen: keyed, requireAlpha: transparent) }.value
    }

    /// A reference frame for the chat, small enough to keep in the document.
    func picture(_ prompt: String, reference: Data?, operation: MediaOperation? = nil) async throws -> Data {
        let png = try await draw(prompt, transparent: false, reference: reference, operation: operation)
        return try await Task.detached { try ArtworkPNG.jpeg(png, maxPixels: 1280, quality: 0.8) }.value
    }

    /// One provider request yields either a single frame or one sheet of up to four frames.
    func pictures(_ prompts: [String], reference: Data?, shotsPerImage: Int, operation: MediaOperation? = nil) async throws -> [Data] {
        // A local model draws each frame on its own; it is not trained on four-panel sheets.
        if configuration.provider == .local {
            var results: [Data] = []
            for prompt in prompts { results.append(try await picture(prompt, reference: reference, operation: operation)) }
            return results
        }
        switch shotsPerImage {
        case 1 where prompts.count == 1:
            return [try await picture(prompts[0], reference: reference, operation: operation)]
        case 4 where (1...4).contains(prompts.count):
            let prompt = Self.sheetPrompt(prompts)
            let sheet = try await draw(prompt, transparent: false, reference: reference)
            try Task.checkCancellation()
            return try await Task.detached(priority: .userInitiated) {
                try ArtworkPNG.storyboardFrames(from: sheet, count: prompts.count)
            }.value
        default:
            throw ArtworkError("Use one prompt for a single picture or one to four prompts for a storyboard sheet.")
        }
    }

    static func sheetPrompt(_ prompts: [String]) -> String {
        let positions = ["Top left", "Top right", "Bottom left", "Bottom right"]
        let descriptions = positions.enumerated().map { index, position in
            let instruction = index < prompts.count ? prompts[index] : "Leave this entire cell a solid neutral gray."
            return "\(position) cell:\n\(instruction)"
        }
        return """
        Draw one landscape storyboard sheet on a 16:9 canvas. Divide the entire canvas into exactly two equal columns and two equal rows.
        Each cell is a separate full-bleed picture. Place the cuts exactly at the horizontal and vertical midpoints.
        Keep each composition inside its cell. Use no gutters, dividers, margins, numbers, labels or lettering.

        \(descriptions.joined(separator: "\n\n"))
        """
    }

    // MARK: Scene layers

    struct Layer: Sendable { var data: Data; var fileExtension: String; var aspect: Double; var edges: String }

    static var cacheDirectory: URL { URL.cachesDirectory.appendingPathComponent("LyricStudio/VideoArtwork", isDirectory: true) }

    /// The cache name of a layer: the request plus the model's identity, revision, and a local model's engine version and settings.
    static func layerKey(_ configuration: ArtworkConfiguration, engine: String, opaque: Bool, prompt: String, reference: Data?) -> String {
        VideoStoryboard.hash([configuration.provider.rawValue, configuration.baseURL, configuration.model?.id ?? "", configuration.localModel?.id ?? "", engine,
                              opaque ? "opaque-native-resolution" : "cutout", prompt,
                              reference.map { VideoStoryboard.hash($0) } ?? ""].joined(separator: "\u{1F}"))
    }

    /// Finished layers are cached by their exact request, so a cancelled or failed video continues where it stopped.
    func layer(_ prompt: String, opaque: Bool, figure: Bool = false, reference: Data?) async throws -> Layer {
        // The model's identity and revision are part of the key, so a redraw with another model never reuses this layer.
        // A local model's engine version and settings are part of it too.
        var engine = ""
        if let local = configuration.localModel {
            engine = await MainActor.run {
                guard let record = LocalModelLibrary.shared.record(local), let mapping = record.mapping else {
                    return StableDiffusionBuild.version + "|"
                }
                if mapping.engine == .mlx {
                    return "mlx|\(MLXEngineBuild.version)|\(mapping.mlxIdentity(files: record.files))"
                }
                return StableDiffusionBuild.version + "|" + mapping.fingerprint
            }
        }
        let name = Self.layerKey(configuration, engine: engine, opaque: opaque, prompt: prompt, reference: reference) + (opaque ? ".jpg" : ".png")
        let file = cache.appendingPathComponent(name)
        let data: Data
        if let cached = try? Data(contentsOf: file) {
            data = cached
        } else {
            let png = try await draw(prompt, transparent: !opaque, reference: reference)
            data = opaque ? try await Task.detached { try ArtworkPNG.fullResolutionJPEG(png) }.value : png
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        if opaque { return Layer(data: data, fileExtension: "jpg", aspect: 16 / 9, edges: "") }
        let cutout = try await Task.detached { try ArtworkPNG.cutout(data, figure: figure) }.value
        return Layer(data: cutout.png, fileExtension: "png", aspect: cutout.aspect, edges: cutout.edges)
    }

    /// Paints every layer of the storyboard, several at a time. Each shot's approved frame is the reference for its layers.
    func paint(_ board: VideoStoryboard, excluding retainedImages: Set<String> = [],
               progress: @escaping @MainActor (Int, Int) -> Void) async throws -> (assets: [String: Data], placed: [String: [VideoStoryboard.Placed]]) {
        struct Job: Sendable {
            let shot: String
            let index: Int
            let attempts: Int
            let render: @Sendable () async throws -> Layer
        }
        // A singing still supplies its own complete frames.
        let imageShots = board.imageShots.filter { !retainedImages.contains($0.id) && !board.hasCurrentMouthSync($0) }
        var finished: [String: [Int: Layer]] = [:]
        var jobs: [Job] = []
        if configuration.provider == .flowcy {
            // A legacy frame has no provenance. It may be a sheet crop or a downscaled preview.
            var pending: [VideoStoryboard.Shot] = []
            for shot in imageShots {
                if shot.frameIsFullResolution == true, shot.frameProvider == "Flowcy",
                   shot.frameKey == board.frameKey(shot), let frame = shot.frame {
                    finished[shot.id] = [0: Layer(data: frame, fileExtension: "jpg", aspect: 16.0 / 9.0, edges: "")]
                } else {
                    pending.append(shot)
                }
            }
            if !pending.isEmpty {
                let account = try await FlowcyClient.shared.accountID()
                let model = try await FlowcyClient.shared.selectedModel(.image, id: board.flowcyImageModelID)
                let journal = FlowcyMediaJournal(boardID: board.id, root: cache.appending(path: "FlowcyRenderArtwork"))
                let requests = try await journal.productionRequests(board: board, shots: pending, model: model.id, account: account)
                for (id, request) in requests {
                    jobs.append(Job(shot: id, index: 0, attempts: 1) {
                        let images = try await journal.run(request) { _ in }
                        return Layer(data: images[0], fileExtension: "jpg", aspect: 16.0 / 9.0, edges: "")
                    })
                }
            }
        } else {
            for shot in imageShots {
                let frame = board.hasCurrentFrame(shot) ? shot.frame : nil
                let characters = frame == nil ? try ArtworkPNG.referenceSheet(board.characterReferences(for: shot)) : nil
                for (index, plan) in shot.layers.enumerated() {
                    let reference = frame ?? (plan.role == "subject" ? characters : nil)
                    let prompt = board.layerPrompt(plan, in: shot)
                    jobs.append(Job(shot: shot.id, index: index, attempts: 2) {
                        try await layer(prompt, opaque: plan.role == "background", figure: plan.role == "subject" && !shot.cast.isEmpty, reference: reference)
                    })
                }
            }
        }
        var failures: [String] = [], done = 0
        await progress(0, jobs.count)
        let concurrency = configuration.provider == .local ? 1 : Self.parallel
        await withTaskGroup(of: (Job, Result<Layer, any Error>).self) { group in
            var waiting = jobs.makeIterator()
            func next() {
                guard !Task.isCancelled, failures.count < 3, let job = waiting.next() else { return }
                group.addTask {
                    var last: (any Error)?
                    for _ in 0..<job.attempts {
                        do { return (job, .success(try await job.render())) }
                        catch { last = error; if Task.isCancelled { break } }
                    }
                    return (job, .failure(last ?? CancellationError()))
                }
            }
            for _ in 0..<concurrency { next() }
            for await (job, result) in group {
                switch result {
                case .success(let layer): finished[job.shot, default: [:]][job.index] = layer; done += 1; await progress(done, jobs.count)
                case .failure(let error): failures.append("\(job.shot): \(error.localizedDescription)")
                }
                next()
            }
        }
        try Task.checkCancellation()
        guard failures.isEmpty else {
            throw ArtworkError("\(done) of \(jobs.count) scene pictures are ready and saved. Create the video again to continue.\n\n\(failures.prefix(3).joined(separator: "\n"))")
        }
        var assets: [String: Data] = [:], placed: [String: [VideoStoryboard.Placed]] = [:]
        for (number, shot) in board.shots.enumerated() {
            guard shot.medium == .image, !retainedImages.contains(shot.id) else { continue }
            if let still = board.singingStill(shot, index: number) {
                assets.merge(still.assets) { $1 }
                placed[shot.id] = [still.placed]
                continue
            }
            if configuration.provider == .flowcy, let frame = finished[shot.id]?[0] {
                let name = VideoStoryboard.frameFilename(index: number)
                assets[name] = frame.data
                placed[shot.id] = [.init(file: name, aspect: frame.aspect, edges: "", isCompleteFrame: true)]
                continue
            }
            placed[shot.id] = shot.layers.indices.compactMap { index in
                guard let layer = finished[shot.id]?[index] else { return nil }
                let file = "shot-\(String(format: "%02d", number + 1))-\(index + 1)-\(shot.layers[index].role).\(layer.fileExtension)"
                assets[file] = layer.data
                return VideoStoryboard.Placed(file: file, aspect: (layer.aspect * 1000).rounded() / 1000, edges: layer.edges)
            }
        }
        return (assets, placed)
    }
}
