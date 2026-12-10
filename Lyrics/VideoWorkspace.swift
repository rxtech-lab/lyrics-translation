import Foundation
import ImageIO
import RxAgentSDK

/// Project folder the video director edits through sandboxed file tools, plus a check that compiles and test-renders it.
///
/// Layout: `src/index.tsx` (app entry) and `src/song.json` (timings) belong to the app; everything else under
/// `src/` belongs to the agent, with `src/video.tsx` exporting the root `Video` component.
@MainActor final class VideoWorkspace {
    nonisolated static let reviewToolName = "review_scene"
    nonisolated static let reviewServerName = "lyric-video-review"
    nonisolated static let toolNames: Set<String> = Set(["list_files", "read_file", "write_file", "edit_file", "delete_file", "import_image", "generate_image", "set_scene_medium", "read_latest_lyrics", "refresh_video_lyrics", "check_video", reviewToolName]).union(CharacterDesignTools.names)
    static let reserved: Set<String> = ["index.tsx", "song.json"]
    static let extensions: Set<String> = ["tsx", "ts", "jsx", "js", "css"]
    private static let maxFileSize = 200_000, maxFiles = 24

    let root: URL
    var src: URL { root.appendingPathComponent("src", isDirectory: true) }
    /// Short description of each tool call, for the progress overlay.
    var onActivity: ((String) -> Void)?
    /// Shot ID and percentage of the clip being generated for it.
    var onClipProgress: ((String, Int) -> Void)?
    private(set) var checks = 0
    private let engine = MotionVideoEngine()
    private var probeFrame: Int
    /// Moments to render in every check. Labelled ones also appear on the contact sheets.
    struct Moment { var frame: Int; var label = "" }
    private let moments: [Moment]
    /// App-owned files the director reads and imports but cannot change.
    private let locked: [String: String]
    private let drawsArtwork: Bool
    private let artist: VideoArtist
    var sceneMedia: PreviewSceneMedia?
    /// Image models captured when the refinement started, per operation. Nil keeps the video's own artwork settings.
    var imageChoices: [MediaOperation: StoryboardImageModel]?
    /// Called when a media tool cannot run because no compatible model is chosen.
    var onMediaBlocked: ((String) -> Void)?
    var characterBoard: VideoStoryboard?
    private(set) var designEdits: [VideoStoryboard.CharacterDesignEdit] = []
    var onDesignChange: ((VideoStoryboard) -> Void)?

    func stageCharacterDesign(_ edit: VideoStoryboard.CharacterDesignEdit) throws {
        guard !closed, var board = characterBoard else { throw ArtworkError("No storyboard designs are available.") }
        try board.applyCharacterDesign(edit)
        characterBoard = board
        sceneMedia?.board = board
        designEdits.append(edit)
        onDesignChange?(board)
    }

    struct PreviewLyrics {
        let document: () -> Song
        let mode: VideoLyricMode
        let checkFPS: Int
        var preview: LyricVideoView.SongData
    }

    var previewLyrics: PreviewLyrics?
    private var lyricRefreshFailure: String?
    private var conversion: Task<Void, Error>?
    private struct SceneConversion {
        let id: String
        let medium: StoryboardMedium
        let movement: String
    }
    private var queuedConversions: [SceneConversion] = []
    private var conversionQueue: Task<Void, Never>?
    var isConvertingScene: Bool { conversion != nil || conversionQueue != nil }
    var expectedMedia: [String: StoryboardMedium] = [:]
    private var convertedMedia: [String: StoryboardMedium] = [:]
    private var conversionFailures: [String: String] = [:]
    private var refinementReferences: [String: Data] = [:]

    /// Local generation can outlive the director's individual tool requests.
    private func enqueueSceneConversion(_ id: String, to medium: StoryboardMedium, movement: String) throws {
        guard !closed, sceneMedia != nil else { throw ArtworkError("Scene conversion is unavailable.") }
        if let requested = expectedMedia[id], requested != medium { throw ArtworkError("The user selected \(requested.label) for \(id).") }
        guard PreviewScenePlan(files()["storyboard.ts"])?.scenes.contains(where: { $0.id == id }) == true else {
            throw ArtworkError("Cannot find shot \(id) in the playing version.")
        }
        if let existing = queuedConversions.first(where: { $0.id == id }) {
            guard existing.medium == medium, existing.movement == movement else {
                throw ArtworkError("A different conversion is already queued for shot \(id).")
            }
            return
        }
        queuedConversions.append(SceneConversion(id: id, medium: medium, movement: movement))
        guard conversionQueue == nil else { return }
        conversionQueue = Task {
            defer {
                queuedConversions.removeAll()
                conversionQueue = nil
            }
            while let request = queuedConversions.first, !Task.isCancelled {
                // convertScene records the outcome for the final check, including the underlying model error.
                try? await convertScene(request.id, to: request.medium, movement: request.movement)
                queuedConversions.removeFirst()
            }
        }
    }

    func waitForSceneConversions() async throws {
        if let queue = conversionQueue {
            await withTaskCancellationHandler { await queue.value } onCancel: { queue.cancel() }
        }
        try Task.checkCancellation()
    }

    func convertScene(_ id: String, to medium: StoryboardMedium, movement: String) async throws {
        guard !closed, conversion == nil, let sceneMedia else { throw ArtworkError("Scene conversion is unavailable or already running.") }
        if let requested = expectedMedia[id], requested != medium { throw ArtworkError("The user selected \(requested.label) for \(id).") }
        let work = Task { try await sceneMedia.convert(id: id, to: medium, movement: movement, in: self) }
        conversion = work
        defer { conversion = nil }
        do {
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            convertedMedia[id] = medium
            conversionFailures[id] = nil
        } catch {
            conversionFailures[id] = error.localizedDescription
            throw error
        }
    }

    private var generatingImage = false
    private var imageTask: Task<Data, Error>?
    private var isRendering = false
    private var screenshotTask: Task<[Data], Error>?
    private let reviewServer = LoopbackHTTPServer()
    private let reviewPath = "/mcp/\(UUID().uuidString)"
    private var closed = false

    init(root: URL, probeFrame: Int, moments: [Moment] = [], locked: [String: String] = [:], drawsArtwork: Bool = true,
         artwork: ArtworkConfiguration = .load()) {
        self.root = root.resolvingSymlinksInPath()
        self.probeFrame = probeFrame
        self.moments = moments
        self.locked = locked
        self.drawsArtwork = drawsArtwork
        artist = VideoArtist(artwork)
    }

    func close() {
        closed = true
        conversionQueue?.cancel()
        conversion?.cancel()
        imageTask?.cancel()
        screenshotTask?.cancel()
        engine.closeAll()
        Task { [reviewServer] in await reviewServer.stop() }
    }

    /// Agent-owned files keyed by path relative to src/.
    func files() -> [String: String] {
        guard let enumerator = FileManager.default.enumerator(at: src, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
        var result: [String: String] = [:]
        let base = src.resolvingSymlinksInPath().path + "/"
        for case let url as URL in enumerator {
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(base), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let relative = String(path.dropFirst(base.count))
            guard !Self.reserved.contains(relative), Self.extensions.contains(url.pathExtension.lowercased()),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            result[relative] = text
        }
        return result
    }

    /// Puts back the app-owned files, in case a client edited them with its own file tools.
    func restoreLocked() throws {
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for (path, text) in locked { try text.write(to: src.appendingPathComponent(path), atomically: true, encoding: .utf8) }
    }

    func write(_ files: [String: String]) throws {
        for (path, text) in files where locked[path] == nil {
            let url = try resolve(path, writing: true)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Images live outside src/ so Remotion can wait for them using Img + staticFile.
    var assetDirectory: URL { root.appendingPathComponent("public/scenes", isDirectory: true) }

    func assetURL(named name: String) throws -> URL {
        guard Self.validAssetName(name) else { throw PipelineError.invalid("Invalid scene asset filename.") }
        let resolved = assetDirectory.appendingPathComponent(name).resolvingSymlinksInPath()
        guard resolved.deletingLastPathComponent() == assetDirectory.resolvingSymlinksInPath() else {
            throw PipelineError.invalid("Scene assets must stay in public/scenes/.")
        }
        return resolved
    }

    private func assetExists(_ name: String) throws -> Bool {
        FileManager.default.fileExists(atPath: try assetURL(named: name).path)
    }

    func assets() throws -> [String: Data] {
        guard FileManager.default.fileExists(atPath: assetDirectory.path) else { return [:] }
        var result: [String: Data] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: assetDirectory, includingPropertiesForKeys: nil) {
            guard Self.validAssetName(url.lastPathComponent) else { continue }
            result[url.lastPathComponent] = try Data(contentsOf: assetURL(named: url.lastPathComponent))
        }
        return result
    }

    nonisolated static func validAssetName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") &&
        name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) } &&
        ["png", "jpg", "jpeg", "webp", "mp4"].contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }

    static func writeAssets(_ assets: [String: Data], to root: URL) throws {
        let directory = root.appendingPathComponent("public/scenes", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, data) in assets {
            guard validAssetName(name) else { throw PipelineError.invalid("Invalid scene asset filename.") }
            let destination = directory.appendingPathComponent(name).resolvingSymlinksInPath()
            guard destination.deletingLastPathComponent() == directory.resolvingSymlinksInPath() else {
                throw PipelineError.invalid("Scene assets must stay in public/scenes/.")
            }
            try data.write(to: destination, options: .atomic)
        }
    }

    func installRefinementReferences(_ references: [String: Data]) throws {
        guard !references.isEmpty else { return }
        let directory = root.appendingPathComponent("refinement-references", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for (name, data) in references {
            let destination = directory.appendingPathComponent(name).standardizedFileURL
            guard name == destination.lastPathComponent, destination.deletingLastPathComponent().path == directory.path else {
                throw PipelineError.invalid("Invalid refinement reference filename.")
            }
            try data.write(to: destination, options: .atomic)
        }
        refinementReferences = references
    }

    private func importImage(source: String, name: String) -> AgentToolResult {
        do {
            guard Self.validAssetName(name), !name.lowercased().hasSuffix(".mp4") else { return .error("Use a filename such as scene-01-background.png (PNG, JPEG or WebP).") }
            let sourceURL = URL(fileURLWithPath: source, relativeTo: root).standardizedFileURL.resolvingSymlinksInPath()
            let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
            let generated = codexHome.appendingPathComponent("generated_images").resolvingSymlinksInPath()
            guard [root, generated].contains(where: { sourceURL.path.hasPrefix($0.path + "/") }) else {
                return .error("Import only generated images from this project or CODEX_HOME/generated_images/. Pass the image tool's saved local path.")
            }
            let size = (try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]))
            guard size.isRegularFile == true, let bytes = size.fileSize, bytes <= 20_000_000 else {
                return .error("Each scene layer must be a regular image file under 20 MB.")
            }
            let data = try Data(contentsOf: sourceURL)
            guard let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) == 1,
                  CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else {
                return .error("The generated file is not a supported still image.")
            }
            guard try !assetExists(name) else { return .error("That layer already exists. Import a new version with a different filename.") }
            onActivity?("Saving scene layer \(name)")
            try Self.writeAssets([name: data], to: root)
            return .text("Saved public/scenes/\(name). Render with <Img src={staticFile('scenes/\(name)')} /> from remotion. The app preserves this layer for reopening, revisions and export.")
        } catch { return .error(error.localizedDescription) }
    }

    private func generateImage(_ arguments: JSONValue) async -> AgentToolResult {
        guard !closed else { return .error("The video workspace is closed.") }
        guard !generatingImage else { return .error("An image is already generating. Wait for it before starting another layer.") }
        guard let prompt = arguments["prompt"]?.stringValue, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.count <= 16000, let name = arguments["name"]?.stringValue,
              Self.validAssetName(name), name.hasSuffix(".png") else {
            return .error("Provide a prompt (up to 16000 characters) and a unique .png filename.")
        }
        generatingImage = true
        defer { generatingImage = false }
        do {
            guard try !assetExists(name) else { throw ArtworkError("That layer already exists. Generate a new version with a different filename.") }
            let referenceName = arguments["reference_name"]?.stringValue
            var reference = referenceName.flatMap { refinementReferences[$0] }
            let usesPastedReference = reference != nil
            if let referenceName, reference == nil {
                guard Self.validAssetName(referenceName), !referenceName.lowercased().hasSuffix(".mp4"), try assetExists(referenceName) else {
                    throw ArtworkError("reference_name must be an existing scene image or refinement reference filename.")
                }
                reference = try Data(contentsOf: assetURL(named: referenceName))
            }
            let transparent = arguments["transparent"]?.boolValue ?? true
            // A saved scene layer as the reference edits that frame; a pasted reference guides a new picture.
            let operation: MediaOperation = reference == nil ? .textToImage
                : usesPastedReference ? .referenceImage : .refineFrame
            var artist = artist
            var choice: StoryboardImageModel?
            if let imageChoices {
                guard let captured = imageChoices[operation] else {
                    let message = "No image model that can \(operation.title.lowercased()) is chosen in the editor's Images menu."
                    onMediaBlocked?(message)
                    throw ArtworkError(message + " The scene is unchanged. Tell the user to choose a compatible model and send the request again.")
                }
                choice = captured
                artist = VideoArtist(captured.configuration)
            }
            let modelName = choice.map { MediaChoices.shared.name(.image($0)) } ?? artist.configuration.provider.rawValue
            onActivity?("Generating \(name) with \(modelName)…")
            let source = reference
            let generation = Task<Data, Error> { [artist] in try await artist.draw(prompt, transparent: transparent, reference: source, operation: operation) }
            imageTask = generation
            defer { imageTask = nil }
            let png: Data
            do {
                png = try await withTaskCancellationHandler { try await generation.value } onCancel: { generation.cancel() }
            } catch {
                if let choice, !(error is CancellationError) { MediaChoices.shared.recordFailure(.image(choice), operation) }
                throw error
            }
            if let choice { MediaChoices.shared.recordSuccess(.image(choice), operation) }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            guard try !assetExists(name) else { throw ArtworkError("That layer already exists. Generate a new version with a different filename.") }
            try Self.writeAssets([name: png], to: root)
            onActivity?("Saved scene layer \(name)")
            return .text("Saved public/scenes/\(name). Background: \(transparent ? "transparent alpha" : "opaque"). Use <Img src={staticFile('scenes/\(name)')} />. The layer is already imported and preserved for preview, revisions and export.")
        } catch { return .error(error.localizedDescription) }
    }

    /// Maps an agent path ("video.tsx", "src/parts/Title.tsx") into src/, refusing escapes and app-owned files.
    private func resolve(_ raw: String, writing: Bool) throws -> URL {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix(root.path + "/") { path.removeFirst(root.path.count + 1) }
        while path.hasPrefix("./") { path.removeFirst(2) }
        if path.hasPrefix("src/") { path.removeFirst(4) }
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
            throw PipelineError.invalid("Use a path inside src/, e.g. \"video.tsx\" or \"parts/Title.tsx\".")
        }
        let url = src.appendingPathComponent(path).standardizedFileURL
        guard url.path.hasPrefix(src.standardizedFileURL.path + "/") else { throw PipelineError.invalid("Paths must stay inside src/.") }
        if writing {
            guard !Self.reserved.contains(path), locked[path] == nil else { throw PipelineError.invalid("src/\(path) is managed by the app and is read-only.") }
            guard Self.extensions.contains(url.pathExtension.lowercased()) else {
                throw PipelineError.invalid("Only .tsx, .ts, .jsx, .js and .css files are allowed.")
            }
        }
        return url
    }

    /// Contact sheets of the last successful check.
    private(set) var sheets: [URL] = []

    /// Compiles the project, then renders a frame inside the first sung line and every requested moment; nil means it passed.
    func check() async -> String? {
        guard !closed else { return "The video workspace is closed." }
        guard !isRendering else { return "Wait for the current render to finish." }
        checks += 1
        isRendering = true
        defer {
            engine.close(projectURL: root)
            isRendering = false
        }
        do {
            if let lyricRefreshFailure { return "Retry refresh_video_lyrics to finish the lyric update. \(lyricRefreshFailure)" }
            if isConvertingScene { return "Wait for the shot conversion to finish." }
            if let failure = conversionFailures.first { return "Shot \(failure.key): \(failure.value)" }
            for (id, medium) in expectedMedia where convertedMedia[id] != medium {
                return "Call set_scene_medium for shot \(id) with medium \(medium.rawValue) before finishing."
            }
            if !convertedMedia.isEmpty {
                let scenes = PreviewScenePlan(files()["storyboard.ts"])?.scenes ?? []
                for (id, medium) in convertedMedia where !scenes.contains(where: { $0.id == id && $0.medium == medium }) {
                    return "Shot \(id) must use the requested \(medium.label) medium."
                }
            }
            let project = try await prepareVideo()
            let main = try project.composition()
            try await engine.renderStill(project: project, frame: min(probeFrame, main.durationInFrames - 1),
                                         to: root.appendingPathComponent("probe.png"))
            if locked["kit.tsx"] != nil, !files().contains(where: { $0.key != "kit.tsx" && $0.value.contains("<Stage") }) {
                return "Render <Stage t={t}/> from './kit' in src/video.tsx. It draws the approved storyboard behind the lyrics."
            }
            if !moments.isEmpty {
                sheets = try await engine.renderSheets(project: project, frames: moments.map(\.frame), labels: moments.map(\.label), to: root)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func prepareVideo() async throws -> MotionVideoPreparedProject {
        try restoreLocked()
        guard FileManager.default.fileExists(atPath: src.appendingPathComponent("video.tsx").path) else {
            throw MotionVideoError.compilation("src/video.tsx does not exist. Create it and export the root component: export const Video = () => …")
        }
        return try await engine.prepare(projectURL: root, entryPoint: "src/index.tsx")
    }

    private func reviewScene(_ arguments: JSONValue) async throws -> [JSONValue] {
        guard !closed else { throw CancellationError() }
        guard !isRendering, !isConvertingScene else {
            throw MotionVideoError.rendering("Wait for the current render or scene conversion to finish.")
        }
        guard let input = arguments.objectValue, input.keys.allSatisfy({ $0 == "shot_id" || $0 == "timestamps" }),
              input.count <= 1 else {
            throw MotionVideoError.rendering("Provide either shot_id or timestamps, or omit both to review the default frame.")
        }
        isRendering = true
        defer {
            engine.close(projectURL: root)
            isRendering = false
            screenshotTask = nil
        }
        onActivity?("Rendering scene screenshots…")
        let project = try await prepareVideo()
        let main = try project.composition()
        let last = main.durationInFrames - 1
        guard last >= 0, main.fps.isFinite, main.fps > 0 else {
            throw MotionVideoError.rendering("The video has no frames to review.")
        }

        let frames: [Int]
        let label: String
        if let shotID = input["shot_id"] {
            let source = try? String(contentsOf: src.appendingPathComponent("storyboard.ts"), encoding: .utf8)
            guard let id = shotID.stringValue, let shot = PreviewScenePlan(source)?.scenes.first(where: { $0.id == id }) else {
                throw MotionVideoError.rendering("Use a shot_id from storyboard.ts, or pass absolute timestamps in seconds.")
            }
            func boundaryFrame(_ time: Double) -> Int {
                Int(min(max(0, ceil(time * main.fps)), Double(main.durationInFrames)))
            }
            let first = boundaryFrame(shot.start), end = boundaryFrame(shot.end)
            guard first < end else { throw MotionVideoError.rendering("This shot has no frames in the current video.") }
            frames = [first, first + (end - first) / 2, end - 1]
            label = "\(shot.title) (\(shot.id))"
        } else if let timestamps = input["timestamps"] {
            guard let values = timestamps.arrayValue, (1...3).contains(values.count) else {
                throw MotionVideoError.rendering("Provide one to three timestamps in seconds.")
            }
            frames = try values.map { value in
                guard let time = value.numberValue, time.isFinite, time >= 0, time < main.duration else {
                    throw MotionVideoError.rendering("Each timestamp must be within the current video's \(String(format: "%.3f", main.duration))s duration.")
                }
                return min(last, Int(floor(time * main.fps)))
            }
            label = "Current video"
        } else {
            frames = [min(max(0, probeFrame), last)]
            label = "Current video"
        }
        let sorted = Set(frames).sorted()
        let render = Task { try await engine.renderReviewFrames(project: project, frames: sorted) }
        screenshotTask = render
        let screenshots = try await withTaskCancellationHandler { try await render.value } onCancel: { render.cancel() }
        guard !closed else { throw CancellationError() }
        return zip(sorted, screenshots).flatMap { frame, screenshot -> [JSONValue] in
            let time = String(format: "%.3f", Double(frame) / main.fps)
            return [
                ["type": "text", "text": .string("\(label) at \(time)s (frame \(frame))")],
                ["type": "image", "mimeType": "image/jpeg", "data": .string(screenshot.base64EncodedString())]
            ]
        }
    }

    var tools: [AnyAgentTool] {
        let path: JSONValue = ["type": "string", "description": "Path inside src/, e.g. \"video.tsx\" or \"parts/Title.tsx\"."]
        var all: [AnyAgentTool] = [
            .dynamic(name: "list_files",
                     description: "List the files in the video project's src/ folder with their sizes. song.json and index.tsx are app-owned and read-only.",
                     inputSchema: ["type": "object", "properties": [:]],
                     annotations: .readOnly) { [self] _, _ in
                await self.list()
            },
            .dynamic(name: "read_file",
                     description: "Read a file from src/ with line numbers. Long files come back in pages; pass offset (1-based line) to continue. song.json returns a short sample because its shape and all lyrics are already in your brief.",
                     inputSchema: ["type": "object", "properties": [
                        "path": path,
                        "offset": ["type": "integer", "description": "First line to return (1-based). Defaults to 1."]
                     ], "required": ["path"]],
                     annotations: .readOnly) { [self] arguments, _ in
                await self.read(arguments["path"]?.stringValue ?? "", offset: arguments["offset"]?.intValue ?? 1)
            },
            .dynamic(name: "write_file",
                     description: "Create or replace a file in src/ with the full content. Use it to create files; prefer edit_file for changes to existing files.",
                     inputSchema: ["type": "object", "properties": [
                        "path": path,
                        "content": ["type": "string", "description": "The complete file content."]
                     ], "required": ["path", "content"]]) { [self] arguments, _ in
                await self.writeTool(arguments["path"]?.stringValue ?? "", arguments["content"]?.stringValue ?? "")
            },
            .dynamic(name: "edit_file",
                     description: "Replace exact text in a file in src/. old_string must match the file exactly (including indentation) and be unique unless replace_all is true.",
                     inputSchema: ["type": "object", "properties": [
                        "path": path,
                        "old_string": ["type": "string", "description": "Exact text to replace."],
                        "new_string": ["type": "string", "description": "Replacement text."],
                        "replace_all": ["type": "boolean", "description": "Replace every occurrence. Defaults to false."]
                     ], "required": ["path", "old_string", "new_string"]]) { [self] arguments, _ in
                await self.edit(arguments["path"]?.stringValue ?? "", old: arguments["old_string"]?.stringValue ?? "",
                                new: arguments["new_string"]?.stringValue ?? "", all: arguments["replace_all"]?.boolValue ?? false)
            },
            .dynamic(name: "delete_file",
                     description: "Delete a file you created in src/.",
                     inputSchema: ["type": "object", "properties": ["path": path], "required": ["path"]],
                     annotations: .destructive) { [self] arguments, _ in
                await self.delete(arguments["path"]?.stringValue ?? "")
            },
            .dynamic(name: "generate_image",
                     description: "Generate a raster scene layer using the user's configured Codex or API image provider. Works from Claude Code and other directors. Saves a PNG directly to public/scenes/; no import_image call needed. Transparency defaults to true for cutouts. Set transparent=false for full backgrounds. Generate one layer at a time.",
                     inputSchema: ["type": "object", "properties": [
                        "prompt": ["type": "string", "description": "Detailed art direction for this single layer."],
                        "name": ["type": "string", "description": "New .png filename, e.g. scene-01-character.png."],
                        "transparent": ["type": "boolean", "description": "Default true. Use false for full-bleed background plates."],
                        "reference_name": ["type": "string", "description": "Optional existing scene image or refinement reference filename. Model must support image inputs."]
                     ], "required": ["prompt", "name"]]) { [self] arguments, _ in
                await self.generateImage(arguments)
            },
            .dynamic(name: "import_image",
                     description: "Copy a generated raster layer into public/scenes/ for durable preview and export. For images generated outside generate_image, pass the saved local path. Never send base64. Use transparent PNG for characters and foreground objects.",
                     inputSchema: ["type": "object", "properties": [
                        "source_path": ["type": "string", "description": "Local path returned by native image generation."],
                        "name": ["type": "string", "description": "Unique scene-layer filename, e.g. scene-01-character.png."]
                     ], "required": ["source_path", "name"]]) { [self] arguments, _ in
                await self.importImage(source: arguments["source_path"]?.stringValue ?? "", name: arguments["name"]?.stringValue ?? "")
            },
            .dynamic(name: "check_video",
                     description: "Compile the project and test-render it. Returns OK or the compiler/runtime error. Call it after your edits and keep fixing until it returns OK.",
                     inputSchema: ["type": "object", "properties": [:]],
                     annotations: .readOnly) { [self] _, _ in
                await self.checkTool()
            },
        ]
        if previewLyrics != nil {
            all.append(.dynamic(name: "read_latest_lyrics",
                description: "Read original lyrics and translations from the open song document, including untimed lines. Returns up to 25 lines in document order.",
                inputSchema: ["type": "object", "properties": [
                    "start_line": ["type": "integer", "minimum": 1, "description": "First document line (1-based). Defaults to 1."]
                ]], annotations: .readOnly) { [self] args, _ in
                    await self.readLatestLyrics(startLine: args["start_line"]?.intValue ?? 1)
                })
            all.append(.dynamic(name: "refresh_video_lyrics",
                description: "Refresh the video's song.json from the open document using the video's lyric mode and current karaoke timings. After syncing, update any hard-coded lettering in the composition and run check_video.",
                inputSchema: ["type": "object", "properties": [:]]) { [self] _, _ in
                    await self.refreshVideoLyrics()
                })
        }
        if characterBoard != nil {
            all += CharacterDesignTools.tools(read: { [weak self] in self?.characterBoard }, save: { [weak self] edit in
                guard let self else { throw ArtworkError("The video is closed.") }
                try stageCharacterDesign(edit)
            })
        }
        if let sceneMedia {
            let videoChoice = sceneMedia.videoChoice
            all.append(.dynamic(name: "set_scene_medium",
                description: "Switch a staged shot to Image or Video using the selected clip model. To regenerate an existing video shot, pass medium video and the requested movement. Pass the exact shot ID from storyboard.ts. If the app queues a local conversion, finish your other edits and reply. The app will wait for the clip and check the video.",
                inputSchema: ["type": "object", "properties": [
                    "id": ["type": "string"], "medium": ["type": "string", "enum": ["image", "video"]],
                    "movement": ["type": "string", "description": "Requested on-screen motion when generating a clip."]
                ], "required": ["id", "medium"]]) { [self] args, _ in
                    guard let id = args["id"]?.stringValue, let medium = args["medium"]?.stringValue.flatMap(StoryboardMedium.init(rawValue:)) else {
                        return .error("Provide a shot ID and image or video.")
                    }
                    do {
                        let movement = args["movement"]?.stringValue ?? ""
                        if case .local? = videoChoice {
                            try await self.enqueueSceneConversion(id, to: medium, movement: movement)
                            return .text("Queued shot \(id) for conversion to \(medium.label). Finish any other edits and reply. The app will wait for the conversion and check the video. Leave this shot's media fields to the app.")
                        }
                        try await self.convertScene(id, to: medium, movement: movement)
                        return .text("Shot \(id) now uses \(medium.label).")
                    } catch { return .error(error.localizedDescription) }
                })
        }
        return drawsArtwork ? all : all.filter { !["generate_image", "import_image"].contains($0.name) }
    }

    private func readLatestLyrics(startLine: Int) -> AgentToolResult {
        guard !closed, let previewLyrics else { return .error("The preview workspace is closed.") }
        let lines = previewLyrics.document().lines
        guard startLine > 0, startLine <= max(1, lines.count) else { return .error("The document has \(lines.count) lyric lines. Use a valid start_line.") }
        onActivity?("Reading current lyrics and translations")
        let page = lines.dropFirst(startLine - 1).prefix(25)
        let rows = page.indices.map { index -> [String: Any] in
            ["line": index + 1, "original": lines[index].original, "translation": lines[index].translated]
        }
        var result: [String: Any] = ["total": lines.count, "lines": rows]
        if page.endIndex < lines.endIndex { result["next_start_line"] = page.endIndex + 1 }
        do {
            let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            return .text(String(decoding: data, as: UTF8.self))
        } catch { return .error(error.localizedDescription) }
    }

    private func refreshVideoLyrics() -> AgentToolResult {
        guard !closed, let source = previewLyrics else { return .error("The preview workspace is closed.") }
        onActivity?("Refreshing video lyrics and translations")
        do {
            let song = source.document()
            let current = source.preview
            let refreshed = try LyricVideoView.songData(song: song, mode: source.mode, duration: current.duration,
                                                       title: current.json["title"] as? String ?? "", appleMusic: current.appleMusic, fps: current.fps)
            try refreshed.atFrameRate(source.checkFPS).writeJSON(to: src)
            previewLyrics?.preview = refreshed
            let probe = min(refreshed.firstLyric + 0.5, refreshed.duration - 0.1, 20)
            probeFrame = max(0, Int(probe * Double(source.checkFPS)))
            lyricRefreshFailure = nil
            let count = (refreshed.json["lines"] as? [[String: Any]])?.count ?? 0
            return .text("Refreshed src/song.json for \(source.mode.label). It contains \(count) timed captions from \(song.lines.count) document lines.")
        } catch {
            lyricRefreshFailure = error.localizedDescription
            return .error(error.localizedDescription)
        }
    }

    private func list() -> AgentToolResult {
        onActivity?("Listing files")
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: src.path))?.sorted() ?? []
        let rows = names.compactMap { name -> String? in
            let url = src.appendingPathComponent(name)
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else { return nil }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return "src/\(name) · \(size) bytes\(Self.reserved.contains(name) || locked[name] != nil ? " · read-only" : "")"
        }
        let media = ((try? assets()) ?? [:]).keys.sorted().map { "public/scenes/\($0) · \($0.hasSuffix(".mp4") ? "video" : "image")" }
        return .text((rows + media).isEmpty ? "Project is empty." : (rows + media).joined(separator: "\n"))
    }

    /// Characters per read_file page. Claude Code rejects tool results over ~25k tokens and the agent then
    /// stalls trying to work around it, so every result stays well under that.
    private static let readPageSize = 40_000

    private func read(_ raw: String, offset: Int) -> AgentToolResult {
        do {
            let url = try resolve(raw, writing: false)
            onActivity?("Reading \(url.lastPathComponent)")
            let text = try String(contentsOf: url, encoding: .utf8)
            if relative(url) == "song.json" { return .text(Self.songSample(text)) }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let start = max(1, offset)
            guard start <= max(1, lines.count) else { return .error("src/\(relative(url)) has only \(lines.count) lines.") }
            var page = "", line = start
            while line <= lines.count {
                let row = "\(line)\t\(lines[line - 1].prefix(2_000))\n"
                if !page.isEmpty && page.count + row.count > Self.readPageSize { break }
                page += row; line += 1
            }
            if line <= lines.count { page += "… \(lines.count - line + 1) more lines. Call read_file with offset \(line) to continue." }
            return .text(page)
        } catch { return .error("Cannot read \(raw): \(error.localizedDescription)") }
    }

    /// Top-level fields plus the first two lines of song.json (the full file is ~60 KB on one line).
    private static func songSample(_ text: String) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return "song.json follows the DATA CONTRACT in your brief."
        }
        let lines = json["lines"] as? [[String: Any]] ?? []
        var sample = json
        sample["lines"] = Array(lines.prefix(2))
        let body = (try? JSONSerialization.data(withJSONObject: sample, options: [.prettyPrinted, .sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return """
        song.json is large (\(text.utf8.count / 1000) KB, \(lines.count) lines), so this is a sample: every top-level field and the first \(min(2, lines.count)) lines. \
        The rest follows the same DATA CONTRACT, and every lyric with its start time is in your brief. Import it; do not try to read it in full.
        \(body)
        """
    }

    private func writeTool(_ raw: String, _ content: String) -> AgentToolResult {
        do {
            let url = try resolve(raw, writing: true)
            guard content.utf8.count <= Self.maxFileSize else { return .error("Files are limited to \(Self.maxFileSize / 1000) KB; split it up.") }
            if !FileManager.default.fileExists(atPath: url.path), files().count >= Self.maxFiles {
                return .error("The project is limited to \(Self.maxFiles) files.")
            }
            onActivity?("Writing \(url.lastPathComponent)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return .text("Wrote src/\(relative(url)) (\(content.split(separator: "\n", omittingEmptySubsequences: false).count) lines).")
        } catch { return .error(error.localizedDescription) }
    }

    private func edit(_ raw: String, old: String, new: String, all: Bool) -> AgentToolResult {
        do {
            let url = try resolve(raw, writing: true)
            let text = try String(contentsOf: url, encoding: .utf8)
            guard !old.isEmpty else { return .error("old_string is empty; use write_file to create a file.") }
            let count = text.components(separatedBy: old).count - 1
            guard count > 0 else { return .error("old_string was not found in src/\(relative(url)). Read the file and copy the text exactly.") }
            guard count == 1 || all else { return .error("old_string appears \(count) times; add surrounding context or set replace_all.") }
            onActivity?("Editing \(url.lastPathComponent)")
            let updated = all ? text.replacingOccurrences(of: old, with: new) : text.replacingCharacters(in: text.range(of: old)!, with: new)
            guard updated.utf8.count <= Self.maxFileSize else { return .error("The edit would make the file too large.") }
            try updated.write(to: url, atomically: true, encoding: .utf8)
            return .text("Edited src/\(relative(url)) (\(all ? count : 1) replacement\(all && count > 1 ? "s" : "")).")
        } catch { return .error(error.localizedDescription) }
    }

    private func delete(_ raw: String) -> AgentToolResult {
        do {
            let url = try resolve(raw, writing: true)
            onActivity?("Deleting \(url.lastPathComponent)")
            try FileManager.default.removeItem(at: url)
            return .text("Deleted src/\(relative(url)).")
        } catch { return .error(error.localizedDescription) }
    }

    private func checkTool() async -> AgentToolResult {
        if conversionQueue != nil {
            return .text("Check deferred while local scene conversions are in progress. Finish your edits and reply. The app will check the rendered video once the clips are ready.")
        }
        onActivity?("Test-rendering the video")
        if let failure = await check() { return .error("check_video failed:\n\(failure)") }
        guard !sheets.isEmpty else { return .text("OK — the video compiles and renders. Use review_scene to see screenshots.") }
        return .text("OK — the video compiles and every shot and cut renders. Use review_scene for full screenshots. Contact sheets are in \(sheets.map(\.path).joined(separator: ", ")).")
    }

    private func relative(_ url: URL) -> String {
        String(url.standardizedFileURL.path.dropFirst(src.standardizedFileURL.path.count + 1))
    }
}

extension VideoWorkspace {
    /// The SDK's workspace tools return text. Serve screenshots as MCP image blocks via the same loopback transport.
    func startSceneReview(useStdio: Bool) async throws -> MCPServerSpec {
        let name = Self.reviewServerName
        let path = reviewPath
        try await reviewServer.start(portRange: 19947...20046) { [weak self] request in
            guard request.path == path, let self else { return .notFound }
            guard request.method == "POST" else { return .init(status: 405) }
            return await self.handleSceneReview(request.bodyString)
        }
        guard let port = await reviewServer.port, let endpoint = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw MotionVideoError.resource("Could not start the scene review tool.")
        }
        if useStdio, let bridge = LocalToolServerHandle(name: name, httpURL: endpoint).withACPStdioBridge.stdioBridge {
            return .stdio(name: name, command: bridge.command, args: bridge.args)
        }
        return .http(name: name, url: endpoint)
    }

    private func handleSceneReview(_ body: String) async -> LoopbackHTTPServer.Response {
        let request = JSONValue(jsonString: body)
        let id = request?["id"] ?? .null
        func response(_ key: String, _ value: JSONValue) -> LoopbackHTTPServer.Response {
            let envelope: JSONValue = ["jsonrpc": "2.0", "id": id, key: value]
            return .json(string: envelope.jsonString)
        }
        guard let request, let method = request["method"]?.stringValue else {
            return response("error", ["code": -32600, "message": "Invalid request"])
        }
        guard !id.isNull else { return .noContent }
        switch method {
        case "initialize":
            return response("result", [
                "protocolVersion": .string(request["params"]?["protocolVersion"]?.stringValue == "2024-11-05" ? "2024-11-05" : "2025-06-18"),
                "capabilities": ["tools": [:]], "serverInfo": ["name": .string(Self.reviewServerName), "version": "1.0.0"]
            ])
        case "ping":
            return response("result", [:])
        case "tools/list":
            return response("result", ["tools": [[
                "name": .string(Self.reviewToolName),
                "description": "Render and see fresh screenshots of the current video draft, including its layers, clips, effects and lyrics. Call after editing to verify the result.",
                "annotations": ["readOnlyHint": true],
                "inputSchema": ["type": "object", "additionalProperties": false, "properties": [
                    "shot_id": ["type": "string", "description": "Shot ID from storyboard.ts. Samples its first, middle and last frames."],
                    "timestamps": ["type": "array", "minItems": 1, "maxItems": 3, "items": ["type": "number", "minimum": 0],
                                   "description": "Absolute song times in seconds. Use instead of shot_id. With neither, show the default review frame."]
                ]]
            ]]])
        case "tools/call":
            guard request["params"]?["name"]?.stringValue == Self.reviewToolName else {
                return response("error", ["code": -32602, "message": "Unknown tool"])
            }
            do {
                let content = try await reviewScene(request["params"]?["arguments"] ?? [:])
                return response("result", ["content": .array(content), "isError": false])
            } catch {
                return response("result", ["content": [["type": "text", "text": .string(error.localizedDescription)]], "isError": true])
            }
        default:
            return response("error", ["code": -32601, "message": "Method not found"])
        }
    }
}

/// Allows the workspace tools, and native file tools only inside the project folder; never shell commands.
struct VideoToolPermissions: PermissionResolving {
    let root: String

    func resolve(_ request: PermissionRequest) async -> PermissionDecision {
        if VideoWorkspace.toolNames.contains(MCPToolName.bare(request.toolName)) { return .allow }
        // Only the native image tool, never a shell or arbitrary external image service.
        if ["imagegen", "image_gen", "image_generation"].contains(MCPToolName.bare(request.toolName)) { return .allow }
        guard request.toolName != "Bash", request.toolInput["command"] == nil,
              let data = try? JSONEncoder().encode(request.toolInput),
              let text = String(data: data, encoding: .utf8) else { return .deny }
        // Codex routes MCP tool approval through a generic request that names this app's tool server.
        if text.contains(LocalToolServer.serverName) || text.contains(VideoWorkspace.reviewServerName) ||
            VideoWorkspace.toolNames.contains(where: { text.contains($0) }) { return .allow }
        // Codex asks before applying a patch with only item ids (no paths). Its workspace-write sandbox already confines
        // writes to the project folder, which is its working directory, so allow those unless it asks to widen the root.
        if request.toolInput["itemId"] != nil, request.toolInput["serverName"] == nil,
           request.toolInput["grantRoot"]?.stringValue == nil { return .allow }
        let paths = ["file_path", "path", "notebook_path"].compactMap { request.toolInput[$0]?.stringValue }
        let inside = !paths.isEmpty && paths.allSatisfy { path in
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            if request.toolName == "Read", resolved.hasPrefix(root + "/check-"), resolved.hasSuffix(".jpg") { return true }
            return resolved.hasPrefix(root + "/src/") && !["index.tsx", "song.json", "kit.tsx"].contains { resolved == root + "/src/" + $0 }
        }
        return inside ? .allow : .deny
    }
}
