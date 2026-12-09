import CryptoKit
import Darwin
import Foundation
import MLX
import RxAgentSDK

/// stable-diffusion.cpp's `sd-cli`: one native Metal engine for local image and video models.
/// It is a separate download, pinned to one release and verified by its SHA-256. It is never shipped in the app.
enum StableDiffusionBuild {
    static let version = "master-1203-da1c031"
    static let title = "stable-diffusion.cpp"
    static let archiveURL = URL(string: "https://github.com/leejet/stable-diffusion.cpp/releases/download/master-1203-da1c031/sd-master-da1c031-bin-Darwin-macOS-26.7.2-arm64.zip")!
    static let archiveDigest = "994f41af5a98e65dd6229b866ee16a12e11e38e3e5c31cf8deed858b823a9a5d"
    static let archiveBytes: Int64 = 48_012_805
    static let license = URL(string: "https://github.com/leejet/stable-diffusion.cpp/blob/master/LICENSE")!
}

@MainActor @Observable final class LocalEngine {
    static let stableDiffusion = LocalEngine()

    nonisolated var version: String { StableDiffusionBuild.version }
    nonisolated var title: String { StableDiffusionBuild.title }
    nonisolated var archiveURL: URL { StableDiffusionBuild.archiveURL }
    nonisolated var archiveDigest: String { StableDiffusionBuild.archiveDigest }
    nonisolated var archiveBytes: Int64 { StableDiffusionBuild.archiveBytes }
    nonisolated static let root = URL.applicationSupportDirectory.appending(path: "LyricStudio/Engines/sd.cpp")

    enum Phase: Equatable { case idle, downloading(Int64), installing, failed(String) }
    private(set) var phase = Phase.idle
    private(set) var installed = false
    @ObservationIgnored private var task: Task<Void, Never>?

    private init() { installed = Self.cli() != nil }

    nonisolated var directory: URL { Self.root.appending(path: StableDiffusionBuild.version) }

    /// The verified `sd-cli` of the pinned version, or nil when it is not installed.
    nonisolated static func cli() -> URL? {
        let folder = root.appending(path: StableDiffusionBuild.version)
        guard (try? String(contentsOf: folder.appending(path: ".verified"), encoding: .utf8)) == StableDiffusionBuild.archiveDigest else { return nil }
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == "sd-cli", FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    func install() {
        guard task == nil else { return }
        phase = .downloading(0)
        task = Task {
            defer { task = nil; installed = Self.cli() != nil }
            do {
                let folder = directory
                let archive = Self.root.appending(path: version + ".zip")
                try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
                let (temporary, response) = try await URLSession.shared.download(from: archiveURL)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LocalModelError("The engine download failed. Check your connection and retry.") }
                try? FileManager.default.removeItem(at: archive)
                try FileManager.default.moveItem(at: temporary, to: archive)
                defer { try? FileManager.default.removeItem(at: archive) }
                phase = .installing
                let digest = archiveDigest
                try await Task.detached(priority: .utility) {
                    guard try LipSyncModelStore.sha256(of: archive) == digest else {
                        throw LocalModelError("The downloaded engine did not match its published checksum. Retry the download.")
                    }
                    try? FileManager.default.removeItem(at: folder)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let ditto = Process()
                    ditto.executableURL = URL(filePath: "/usr/bin/ditto")
                    ditto.arguments = ["-x", "-k", archive.path, folder.path]
                    try ditto.run()
                    ditto.waitUntilExit()
                    guard ditto.terminationStatus == 0 else { throw LocalModelError("The engine archive could not be extracted.") }
                    try digest.write(to: folder.appending(path: ".verified"), atomically: true, encoding: .utf8)
                }.value
                guard Self.cli() != nil else { throw LocalModelError("The engine archive did not contain sd-cli.") }
                // Earlier versions are removed; a version change makes every operation check run again.
                for old in (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? [] where old != version {
                    try? FileManager.default.removeItem(at: Self.root.appending(path: old))
                }
                phase = .idle
            } catch {
                phase = Task.isCancelled ? .idle : .failed(error.localizedDescription)
            }
        }
    }

    func cancel() { task?.cancel() }

    func remove() throws {
        guard !LocalGeneration.isRunning else { throw LocalModelError("A local generation is running. Remove the engine after it finishes.") }
        try? FileManager.default.removeItem(at: Self.root)
        installed = false
    }
}

// MARK: Mapping

/// How one installed model runs in the engine: which files go to which engine option, the settings it needs,
/// and the inputs it accepts. Built in for known models, or proposed by the selected agent and validated here.
struct EngineMapping: Codable, Hashable, Sendable {
    enum Engine: String, Codable, Sendable {
        case stableDiffusion = "stable-diffusion.cpp"
        case mlx = "mlx"

        var title: String {
            switch self {
            case .stableDiffusion: StableDiffusionBuild.title
            case .mlx: MLXEngineBuild.title
            }
        }

        var shortBadge: String {
            switch self {
            case .stableDiffusion: "sd.cpp"
            case .mlx: "Apple MLX"
            }
        }
    }

    /// Engine options that take a model file.
    enum Flag: String, Codable, CaseIterable, Sendable {
        case model, diffusionModel = "diffusion-model", highNoiseDiffusionModel = "high-noise-diffusion-model"
        case vae, clipL = "clip_l", clipG = "clip_g", t5xxl, llm, clipVision = "clip_vision"
        case audioVAE = "audio-vae"
    }

    struct Component: Codable, Hashable, Sendable {
        var flag: Flag
        /// A file of the verified installation, or the output of a preparation step.
        var file: String
        var prepared = false
    }

    enum PreparationKind: String, Codable, CaseIterable, Sendable {
        /// Joins sharded safetensors into the single file the engine opens.
        case mergeSafetensors
        /// Rewrites a PyTorch state dict as safetensors without changing values.
        case torchToSafetensors
        /// The same, renaming Wan's original UMT5 encoder to the Hugging Face layout.
        case wanT5ToSafetensors
    }

    struct Preparation: Codable, Hashable, Sendable {
        var kind: PreparationKind
        var inputs: [String]
        var output: String

        var title: String {
            switch kind {
            case .mergeSafetensors: "Joining \(inputs.count) parts into \(output)…"
            case .torchToSafetensors, .wanT5ToSafetensors: "Converting \((inputs.first ?? "") as NSString).lastPathComponent)…"
            }
        }

        var fingerprint: String { ([kind.rawValue] + inputs).joined(separator: "|") }

        func run(sources: [String: URL], into folder: URL) throws {
            let urls = try inputs.map { path -> URL in
                guard let url = sources[path] else { throw LocalModelError("\(path) is not part of the verified installation.") }
                return url
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appending(path: output)
            if IntegrityMarker.matches(destination, key: fingerprint) { return }
            let staging = destination.appendingPathExtension("preparing")
            defer { try? FileManager.default.removeItem(at: staging) }
            switch kind {
            case .mergeSafetensors: try SafetensorsFile.merge(urls, to: staging)
            case .torchToSafetensors: try SafetensorsFile.convert(urls[0], to: staging, rename: { $0 })
            case .wanT5ToSafetensors: try SafetensorsFile.convert(urls[0], to: staging, rename: SafetensorsFile.wanT5Name)
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: staging, to: destination)
            try IntegrityMarker.write(destination, key: fingerprint)
        }
    }

    struct Settings: Codable, Hashable, Sendable {
        var steps: Int
        var cfgScale: Double
        var sampler: String?
        var flowShift: Double?
        var negativePrompt: String?
        /// How far img2img may move from a reference or a frame being refined (0–1).
        var referenceStrength: Double = 0.75
        var refineStrength: Double = 0.6
        var fps: Int?
        /// Frame counts the model accepts are 4n + 1 for Wan, 8n + 1 for LTX-Video.
        var frameStep: Int?
        var clipOnCPU = false
        var offloadToCPU = false
    }

    enum Origin: Codable, Hashable, Sendable { case builtIn(String), agent(String, Date) }
    enum ImageFormat: String, Codable, Sendable { case miniMaxH3 }
    enum VideoFormat: String, Codable, Sendable { case miniMaxH3 }

    var engine = Engine.stableDiffusion
    var components: [Component]
    var preparations: [Preparation] = []
    var settings: Settings
    var operations: Set<MediaOperation>
    var inputs: Set<MediaInput>
    var origin: Origin
    var imageFormat: ImageFormat?
    var videoFormat: VideoFormat?
    /// Native Apple MLX component and tokenizer manifest; omitted for `stable-diffusion.cpp` mappings.
    var mlx: MLXManifest? = nil

    enum CodingKeys: String, CodingKey {
        case engine, components, preparations, settings, operations, inputs, origin, imageFormat, videoFormat, mlx
    }

    init(engine: Engine = .stableDiffusion, components: [Component], preparations: [Preparation] = [],
         settings: Settings, operations: Set<MediaOperation>, inputs: Set<MediaInput>, origin: Origin,
         imageFormat: ImageFormat? = nil, videoFormat: VideoFormat? = nil, mlx: MLXManifest? = nil) {
        self.engine = engine
        self.components = components
        self.preparations = preparations
        self.settings = settings
        self.operations = operations
        self.inputs = inputs
        self.origin = origin
        self.imageFormat = imageFormat
        self.videoFormat = videoFormat
        self.mlx = mlx
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        engine = try c.decodeIfPresent(Engine.self, forKey: .engine) ?? .stableDiffusion
        components = try c.decodeIfPresent([Component].self, forKey: .components) ?? []
        preparations = try c.decodeIfPresent([Preparation].self, forKey: .preparations) ?? []
        settings = try c.decode(Settings.self, forKey: .settings)
        operations = try c.decode(Set<MediaOperation>.self, forKey: .operations)
        inputs = try c.decode(Set<MediaInput>.self, forKey: .inputs)
        origin = try c.decode(Origin.self, forKey: .origin)
        imageFormat = try c.decodeIfPresent(ImageFormat.self, forKey: .imageFormat)
        videoFormat = try c.decodeIfPresent(VideoFormat.self, forKey: .videoFormat)
        mlx = try c.decodeIfPresent(MLXManifest.self, forKey: .mlx)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(engine, forKey: .engine)
        try c.encode(components, forKey: .components)
        try c.encode(preparations, forKey: .preparations)
        try c.encode(settings, forKey: .settings)
        try c.encode(operations, forKey: .operations)
        try c.encode(inputs, forKey: .inputs)
        try c.encode(origin, forKey: .origin)
        try c.encodeIfPresent(imageFormat, forKey: .imageFormat)
        try c.encodeIfPresent(videoFormat, forKey: .videoFormat)
        try c.encodeIfPresent(mlx, forKey: .mlx)
    }

    var isVideo: Bool { operations.contains(.video) }
    var requiresCLI: Bool { engine == .stableDiffusion }
    var engineVersion: String { engine == .mlx ? MLXEngineBuild.version : StableDiffusionBuild.version }

    func videoParameters(width: Int, height: Int, frames: Int, fps: Int?) -> (width: Int, height: Int, frames: Int, fps: Int) {
        if videoFormat == .miniMaxH3 {
            return Self.miniMaxVideoParameters(width: width, height: height, frames: frames)
        }
        if engine == .mlx, let manifest = mlx {
            let grid = max(16, manifest.recipe.spatialGrid)
            let alignedW = grid >= 32 ? max(64, (width + grid - 1) / grid * grid) : max(64, width / grid * grid)
            let alignedH = grid >= 32 ? max(64, (height + grid - 1) / grid * grid) : max(64, height / grid * grid)
            let step = manifest.recipe.temporalStep ?? settings.frameStep ?? 1
            return (alignedW, alignedH, LocalGeneration.frameCount(frames, step: step), fps ?? settings.fps ?? 24)
        }
        return (max(64, width / 16 * 16), max(64, height / 16 * 16),
                LocalGeneration.frameCount(frames, step: settings.frameStep ?? 1), fps ?? settings.fps ?? 16)
    }

    static func miniMaxVideoParameters(width: Int, height: Int, frames: Int) -> (width: Int, height: Int, frames: Int, fps: Int) {
        // H3 generates on a 32-pixel grid at 24 fps with 17n + 5 frames.
        (max(64, (width + 31) / 32 * 32), max(64, (height + 31) / 32 * 32),
         (max(0, frames - 5) + 16) / 17 * 17 + 5, 24)
    }

    /// Legacy-compatible fingerprint for `stable-diffusion.cpp`. Because `mlx` is omitted when nil,
    /// existing `stable-diffusion.cpp` readiness and cache keys remain byte-for-byte identical.
    var fingerprint: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var copy = self
        copy.origin = .builtIn("")
        var data = (try? encoder.encode(copy)) ?? Data()
        // Keep new image recipes stable across launches so their offline checks stay valid.
        if imageFormat != nil, var fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            fields["operations"] = operations.map(\.rawValue).sorted()
            fields["inputs"] = inputs.map(\.rawValue).sorted()
            data = (try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)) ?? data
        }
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Order-independent canonical identity for Apple MLX readiness and cache keys.
    func mlxIdentity(files: [LocalModelFile]) -> String {
        guard let mlx else { return fingerprint }
        return mlx.deterministicFingerprint(files: files, settings: settings, operations: operations, inputs: inputs)
    }

    var originDescription: String {
        switch origin {
        case .builtIn(let name): "Built-in mapping · \(name)"
        case .agent(let agent, let date): "Mapped by \(agent) on \(date.formatted(date: .abbreviated, time: .shortened))"
        }
    }

    static let samplers: Set<String> = ["euler", "euler_a", "heun", "dpm2", "dpm++2s_a", "dpm++2m", "dpm++2mv2", "ipndm", "ipndm_v", "lcm", "ddim_trailing", "tcd"]

    /// Paths an installation must contain for this mapping, before preparation.
    var requiredPaths: [String] {
        if engine == .mlx {
            return mlx?.requiredPaths ?? []
        }
        let prepared = Set(preparations.map(\.output))
        return Array(Set(components.filter { !$0.prepared || !prepared.contains($0.file) }.map(\.file) + preparations.flatMap(\.inputs))).sorted()
    }

    /// Why a mapping cannot be used with `files`, or nil when every reference is recognized and inside the installation.
    func problem(installed files: Set<String>) -> String? {
        if engine == .mlx {
            guard let manifest = mlx else { return "The Apple MLX mapping is missing its manifest." }
            guard components.isEmpty, preparations.isEmpty else {
                return "Apple MLX mappings use an MLX manifest instead of sd-cli components or preparations."
            }
            return MLXManifestValidator.structuralProblem(manifest, installed: files, operations: operations,
                                                          inputs: inputs, settings: settings)
        }
        let outputs = Set(preparations.map(\.output))
        guard !components.isEmpty else { return "The mapping names no model files." }
        guard components.contains(where: { $0.flag == .diffusionModel || $0.flag == .model }) else { return "The mapping has no diffusion model file." }
        guard Set(components.map(\.flag)).count == components.count else { return "The mapping uses an engine option twice." }
        for component in components {
            if component.prepared {
                guard outputs.contains(component.file) else { return "\(component.file) is not produced by a preparation step." }
            } else if !files.contains(component.file) {
                return "\(component.file) is not a file of the verified installation."
            }
        }
        for step in preparations {
            for input in step.inputs where !files.contains(input) { return "\(input) is not a file of the verified installation." }
            guard step.output.wholeMatch(of: #/[A-Za-z0-9._-]+\.safetensors/#) != nil else { return "Preparation outputs must be plain .safetensors file names." }
            if step.kind == .mergeSafetensors, step.inputs.count < 2 { return "Merging needs at least two parts." }
            if step.kind != .mergeSafetensors, step.inputs.count != 1 { return "A conversion takes exactly one file." }
        }
        guard !operations.isEmpty else { return "The mapping supports no operation." }
        if operations.contains(.video), operations.count > 1 { return "A video mapping cannot also generate images." }
        if inputs.contains(.startFrame), !operations.contains(.video) { return "Only video models take a start frame." }
        if operations.contains(.referenceImage) || operations.contains(.refineFrame), !inputs.contains(.referenceImage) {
            return "Reference-guided generation and refinement need the reference image input."
        }
        guard (1...150).contains(settings.steps) else { return "Steps must be between 1 and 150." }
        guard (0...30).contains(settings.cfgScale) else { return "CFG scale must be between 0 and 30." }
        if let sampler = settings.sampler, !Self.samplers.contains(sampler) { return "\(sampler) is not a sampler the engine provides." }
        if let shift = settings.flowShift, !(0...30).contains(shift) { return "Flow shift must be between 0 and 30." }
        guard (0...1).contains(settings.referenceStrength), (0...1).contains(settings.refineStrength) else { return "Strengths must be between 0 and 1." }
        if let fps = settings.fps, !(1...60).contains(fps) { return "Frames per second must be between 1 and 60." }
        if let step = settings.frameStep, !(1...16).contains(step) { return "The frame step must be between 1 and 16." }
        if (settings.negativePrompt?.count ?? 0) > 4000 { return "The negative prompt is too long." }
        return nil
    }

    // MARK: Known models

    struct Known { var variantName: String; var requiredPaths: [String]; var mapping: EngineMapping; var note: String? }

    static func miniMaxH3Image(repo: String, paths: Set<String>) -> Known? {
        guard repo.caseInsensitiveCompare("Comfy-Org/MiniMax-H3-Image") == .orderedSame else { return nil }
        let encoder = "text_encoders/qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
        let vae = "vae/minimax_h3_image_vae_fp16.safetensors"
        guard paths.contains(encoder), paths.contains(vae),
              let diffusion = ["int8_convrot", "bf16"].first(where: {
                  paths.contains("diffusion_models/minimax_h3_image_pruned_\($0).safetensors")
              }) else { return nil }
        // The pinned Metal engine crashes in this encoder. Keep diffusion on Metal.
        let mapping = EngineMapping(
            components: [.init(flag: .diffusionModel, file: "diffusion_models/minimax_h3_image_pruned_\(diffusion).safetensors"),
                         .init(flag: .llm, file: encoder), .init(flag: .vae, file: vae)],
            settings: .init(steps: 6, cfgScale: 1, sampler: "euler", clipOnCPU: true, offloadToCPU: true),
            operations: [.textToImage, .referenceImage, .refineFrame], inputs: [.referenceImage],
            origin: .builtIn("MiniMax H3 Image"), imageFormat: .miniMaxH3)
        let precision = diffusion == "bf16" ? "BF16" : "INT8"
        return Known(variantName: "MiniMax H3 Image · \(precision)", requiredPaths: mapping.requiredPaths, mapping: mapping,
                     note: "Includes the diffusion model, text encoder and image VAE for generation and reference editing.")
    }

    static let wanNegative = "色调艳丽，过曝，静态，细节模糊不清，字幕，风格，作品，画作，画面，静止，整体发灰，最差质量，低质量，JPEG压缩残留，丑陋的，残缺的，多余的手指，画得不好的手部，画得不好的脸部，畸形的，毁容的，形态畸形的肢体，手指融合，静止不动的画面，杂乱的背景，三条腿，背景人很多，倒着走"

    /// Mappings that work without an agent, matched by the exact files a repository publishes.
    static func builtIn(for repository: HubRepository) -> [Known] {
        let paths = Set(repository.files.map(\.path))
        var result: [Known] = []
        if let h3 = miniMaxH3Image(repo: repository.id, paths: paths) { result.append(h3) }
        for (single, name, steps) in [("flux1-schnell.safetensors", "FLUX.1 schnell", 4), ("flux1-dev.safetensors", "FLUX.1 dev", 28)] where paths.contains(single) {
            let shards = paths.filter { $0.hasPrefix("text_encoder_2/") && $0.hasSuffix(".safetensors") }.sorted()
            guard paths.contains("ae.safetensors"), paths.contains("text_encoder/model.safetensors"), !shards.isEmpty else { continue }
            let t5 = shards.count == 1 ? Component(flag: .t5xxl, file: shards[0]) : Component(flag: .t5xxl, file: "t5xxl.safetensors", prepared: true)
            let mapping = EngineMapping(
                components: [.init(flag: .diffusionModel, file: single), .init(flag: .vae, file: "ae.safetensors"),
                             .init(flag: .clipL, file: "text_encoder/model.safetensors"), t5],
                preparations: shards.count > 1 ? [.init(kind: .mergeSafetensors, inputs: shards, output: "t5xxl.safetensors")] : [],
                settings: .init(steps: steps, cfgScale: 1, sampler: "euler", referenceStrength: 0.8, refineStrength: 0.65, clipOnCPU: true),
                operations: [.textToImage, .referenceImage, .refineFrame], inputs: [.referenceImage], origin: .builtIn(name))
            result.append(Known(variantName: "\(name) · single-file weights", requiredPaths: mapping.requiredPaths, mapping: mapping,
                                note: "The single-file transformer with the VAE and both text encoders. The diffusers transformer shards are not needed."))
        }
        let wanT5 = "models_t5_umt5-xxl-enc-bf16.pth"
        if paths.contains("diffusion_pytorch_model.safetensors"), paths.contains("Wan2.1_VAE.pth"), paths.contains(wanT5),
           repository.id.lowercased().contains("t2v") {
            let mapping = EngineMapping(
                components: [.init(flag: .diffusionModel, file: "diffusion_pytorch_model.safetensors"),
                             .init(flag: .vae, file: "wan_2.1_vae.safetensors", prepared: true),
                             .init(flag: .t5xxl, file: "umt5_xxl.safetensors", prepared: true)],
                preparations: [.init(kind: .torchToSafetensors, inputs: ["Wan2.1_VAE.pth"], output: "wan_2.1_vae.safetensors"),
                               .init(kind: .wanT5ToSafetensors, inputs: [wanT5], output: "umt5_xxl.safetensors")],
                settings: .init(steps: 30, cfgScale: 6, sampler: "euler", flowShift: 3, negativePrompt: wanNegative, fps: 16, frameStep: 4),
                operations: [.video], inputs: [], origin: .builtIn("Wan2.1 text to video"))
            result.append(Known(variantName: "Wan2.1 · original weights", requiredPaths: mapping.requiredPaths, mapping: mapping,
                                note: "Text to video. The VAE and UMT5 encoder are converted to safetensors once after download."))
        }
        return result
    }
}

// MARK: Safetensors

enum SafetensorsFile {
    struct Entry: Sendable { var name: String; var dtype: String; var shape: [Int]; var source: URL; var offset: UInt64; var length: UInt64 }

    static func entries(_ url: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let size = try handle.read(upToCount: 8), size.count == 8 else { throw LocalModelError("\(url.lastPathComponent) is not a safetensors file.") }
        let length = size.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard length < 100_000_000, let header = try handle.read(upToCount: Int(length)), header.count == Int(length),
              let object = try JSONSerialization.jsonObject(with: header) as? [String: Any] else {
            throw LocalModelError("\(url.lastPathComponent) has an unreadable safetensors header.")
        }
        return try object.compactMap { name, value -> Entry? in
            guard name != "__metadata__" else { return nil }
            guard let info = value as? [String: Any], let dtype = info["dtype"] as? String, let shape = info["shape"] as? [Int],
                  let offsets = info["data_offsets"] as? [NSNumber], offsets.count == 2 else { throw LocalModelError("\(name) has an invalid entry.") }
            let start = offsets[0].uint64Value, end = offsets[1].uint64Value
            guard end >= start else { throw LocalModelError("\(name) has invalid data offsets.") }
            return Entry(name: name, dtype: dtype, shape: shape, source: url, offset: 8 + length + start, length: end - start)
        }
    }

    /// Writes tensors from several sources into one file, copying in 64 MB chunks.
    static func write(_ items: [(name: String, dtype: String, shape: [Int], bytes: () throws -> Data?, entry: Entry?)], to destination: URL) throws {
        var header: [String: Any] = [:]
        var offset: UInt64 = 0
        for item in items {
            var length: UInt64 = 0
            if let entry = item.entry { length = entry.length } else if let data = try item.bytes() { length = UInt64(data.count) }
            header[item.name] = ["dtype": item.dtype, "shape": item.shape, "data_offsets": [offset, offset + length]]
            offset += length
        }
        var json = try JSONSerialization.data(withJSONObject: header, options: .sortedKeys)
        while json.count % 8 != 0 { json.append(0x20) }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var count = UInt64(json.count).littleEndian
        try output.write(contentsOf: Data(bytes: &count, count: 8))
        try output.write(contentsOf: json)
        var handles: [URL: FileHandle] = [:]
        defer { handles.values.forEach { try? $0.close() } }
        for item in items {
            try Task.checkCancellation()
            if let entry = item.entry {
                let input = try handles[entry.source] ?? FileHandle(forReadingFrom: entry.source)
                handles[entry.source] = input
                try input.seek(toOffset: entry.offset)
                var remaining = entry.length
                while remaining > 0 {
                    let chunk = try input.read(upToCount: Int(min(remaining, 64 << 20))) ?? Data()
                    guard !chunk.isEmpty else { throw LocalModelError("\(entry.source.lastPathComponent) is truncated.") }
                    try output.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                }
            } else if let data = try item.bytes() {
                try output.write(contentsOf: data)
            }
        }
    }

    static func merge(_ parts: [URL], to destination: URL) throws {
        var seen = Set<String>()
        let entries = try parts.flatMap(entries).sorted { $0.name < $1.name }
        for entry in entries where !seen.insert(entry.name).inserted { throw LocalModelError("\(entry.name) appears in two parts.") }
        try write(entries.map { entry in (entry.name, entry.dtype, entry.shape, { nil }, entry) }, to: destination)
    }

    static func convert(_ source: URL, to destination: URL, rename: (String) throws -> String) throws {
        let checkpoint = try TorchCheckpoint(url: source)
        let names = checkpoint.tensors.keys.sorted()
        var items: [(name: String, dtype: String, shape: [Int], bytes: () throws -> Data?, entry: Entry?)] = []
        for name in names {
            let tensor = try checkpoint.raw(name)
            let dtype: String
            switch tensor.dtype {
            case .float32: dtype = "F32"
            case .float16: dtype = "F16"
            case .bfloat16: dtype = "BF16"
            default: throw LocalModelError("\(name) uses an unsupported number format.")
            }
            items.append((try rename(name), dtype, tensor.shape, { tensor.bytes }, nil))
        }
        try write(items, to: destination)
    }

    /// Wan's original UMT5 encoder names, in the Hugging Face layout the engine reads.
    static func wanT5Name(_ name: String) throws -> String {
        if name == "token_embedding.weight" { return "shared.weight" }
        if name == "norm.weight" { return "encoder.final_layer_norm.weight" }
        guard let match = name.wholeMatch(of: #/blocks\.(\d+)\.(.+)/#) else { throw LocalModelError("Unknown UMT5 tensor \(name).") }
        let block = "encoder.block.\(match.1)."
        switch String(match.2) {
        case "norm1.weight": return block + "layer.0.layer_norm.weight"
        case "attn.q.weight": return block + "layer.0.SelfAttention.q.weight"
        case "attn.k.weight": return block + "layer.0.SelfAttention.k.weight"
        case "attn.v.weight": return block + "layer.0.SelfAttention.v.weight"
        case "attn.o.weight": return block + "layer.0.SelfAttention.o.weight"
        case "pos_embedding.embedding.weight": return block + "layer.0.SelfAttention.relative_attention_bias.weight"
        case "norm2.weight": return block + "layer.1.layer_norm.weight"
        case "ffn.gate.0.weight": return block + "layer.1.DenseReluDense.wi_0.weight"
        case "ffn.fc1.weight": return block + "layer.1.DenseReluDense.wi_1.weight"
        case "ffn.fc2.weight": return block + "layer.1.DenseReluDense.wo.weight"
        default: throw LocalModelError("Unknown UMT5 tensor \(name).")
        }
    }
}

// MARK: Running

/// Denoising advances the entire clip together. Frame counts become available during export.
struct LocalClipProgress: Sendable {
    enum Phase: Sendable {
        case preparing(steps: Int), sampling(done: Int, total: Int), decoding, encoding, saving(done: Int), finishing, joining
    }
    var phase: Phase
    var frames: Int
    var picture: Data?
    var shot = 1
    var shots = 1

    var phaseFraction: Double? {
        switch phase {
        case let .sampling(done, total): Double(done) / Double(max(1, total))
        case let .saving(done): Double(done) / Double(max(1, frames))
        default: nil
        }
    }

    /// Denoising and writing frames report separate counters. Keep the clip's progress moving forward between them.
    var clipPercent: Int {
        let percent = switch phase {
        case .preparing: 0
        case .sampling: Int((phaseFraction ?? 0) * 80)
        case .decoding, .encoding: 80
        case .saving: 80 + Int((phaseFraction ?? 0) * 19)
        case .finishing, .joining: 99
        }
        return ((shot - 1) * 100 + percent) / shots
    }

    var label: String {
        let detail = switch phase {
        case let .preparing(steps): "Preparing \(frames) frames · 0/\(steps) steps"
        case let .sampling(done, total): "Denoising \(done * 100 / total)% · Step \(done)/\(total) · \(frames) frames"
        case .decoding: "Decoding \(frames) frames"
        case .encoding: "Preparing \(frames) frames for MP4"
        case let .saving(done): "Saving frame \(done)/\(frames)"
        case .finishing: "Finalizing \(frames)-frame clip"
        case .joining: "Joining \(shots) shots"
        }
        if case .joining = phase { return detail }
        return shots > 1 ? "Shot \(shot) of \(shots) · \(detail)" : detail
    }
}

/// Divide the timeline evenly, then round each generation request up to the model's frame grid.
struct MLXSceneVideoPlan {
    struct Shot {
        let frames: Int
        let generatedFrames: Int
    }

    let fps: Int
    let shots: [Shot]

    init(duration: Double, fps: Int, frameStep: Int, frameOffset: Int, frameReserve: Int = 0) throws {
        guard fps > 0, let frames = Int(exactly: (duration * Double(fps)).rounded(.up)), frames > 0 else {
            throw LocalModelError("The scene needs a positive video duration.")
        }
        self.fps = fps
        func aligned(_ requested: Int) -> Int {
            (requested - frameOffset + frameStep - 1) / frameStep * frameStep + frameOffset
        }
        // Keep each MLX request around five seconds at the model's own frame rate.
        let maximumFrames = aligned(5 * fps) - frameReserve
        let count = (frames - 1) / maximumFrames + 1
        shots = (0..<count).map { index in
            let kept = frames / count + (index < frames % count ? 1 : 0)
            return Shot(frames: kept, generatedFrames: aligned(max(9, kept + frameReserve)))
        }
    }
}

/// One `sd-cli` run. Progress lines become status text; peak memory is sampled while it runs.
enum EngineProcess {
    struct Step: Equatable, Sendable {
        let done: Int
        let total: Int
        let rate: String
    }
    struct Failure: LocalizedError {
        let status: Int32
        let wasSignaled: Bool
        let log: String
        var errorDescription: String? {
            let lower = log.lowercased()
            if lower.contains("out of memory") || lower.contains("failed to allocate") || lower.contains("insufficient memory") {
                return "The engine ran out of memory while generating. Close other apps or use a smaller size, then retry.\n\(log)"
            }
            if lower.contains("unknown tensor") || lower.contains("get tensor") || lower.contains("load tensors") {
                return "The engine could not load this model's files with the current mapping.\n\(log)"
            }
            let reason = wasSignaled ? "signal" : "status"
            return "\(StableDiffusionBuild.title) stopped with \(reason) \(status).\n\(log)"
        }
    }

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = ""
        private var lines: [String] = []
        private var peak: UInt64 = 0
        let status: @Sendable (Step) -> Void
        init(status: @escaping @Sendable (Step) -> Void) { self.status = status }
        var tail: String { lock.withLock { lines.suffix(12).joined(separator: "\n") } }
        var peakMemory: UInt64 { lock.withLock { peak } }
        func sample(_ bytes: UInt64) { lock.withLock { peak = max(peak, bytes) } }

        func consume(_ data: Data) {
            let updates: [Step] = lock.withLock {
                buffer += String(decoding: data, as: UTF8.self)
                // The CLI repaints the current row. ESC[K ends an update, often minutes before the next CR.
                buffer = buffer.replacingOccurrences(of: "\u{1b}[K", with: "\n")
                var parts = buffer.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
                buffer = parts.removeLast()
                var updates: [Step] = []
                for part in parts where !part.trimmingCharacters(in: .whitespaces).isEmpty {
                    lines.append(part)
                    if lines.count > 200 { lines.removeFirst(lines.count - 200) }
                    if let step = Self.step(part) { updates.append(step) }
                }
                return updates
            }
            updates.forEach(status)
        }

        static func step(_ line: String) -> Step? {
            guard let match = line.firstMatch(of: #/(\d+)/(\d+)\s*-\s*([0-9.]+)\s*(s/it|it/s)/#),
                  let done = Int(match.1), let total = Int(match.2), total > 0, done <= total else { return nil }
            return Step(done: done, total: total, rate: "\(match.3)\(match.4)")
        }
    }

    /// Returns the peak physical memory of the engine process in bytes.
    @discardableResult
    static func run(_ cli: URL, arguments: [String], status: @escaping @Sendable (Step) -> Void) async throws -> UInt64 {
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        process.currentDirectoryURL = cli.deletingLastPathComponent()
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let log = Log(status: status)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { log.consume(data) }
        }
        try Task.checkCancellation()
        let sampler = Task.detached {
            while !Task.isCancelled {
                let pid = process.processIdentifier
                if pid > 0 {
                    var info = rusage_info_v4()
                    let result = withUnsafeMutablePointer(to: &info) {
                        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
                    }
                    if result == 0 { log.sample(info.ri_phys_footprint) }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { sampler.cancel() }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, Error>, Never>) in
                process.terminationHandler = { process in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    log.consume(pipe.fileHandleForReading.readDataToEndOfFile())
                    if process.terminationStatus == 0 {
                        continuation.resume(returning: .success(()))
                    } else {
                        continuation.resume(returning: .failure(Failure(status: process.terminationStatus,
                                                                        wasSignaled: process.terminationReason == .uncaughtSignal, log: log.tail)))
                    }
                }
                do {
                    try process.run()
                    if Task.isCancelled { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(returning: .failure(error))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        try result.get()
        return log.peakMemory
    }
}

/// Generation through an installed local model. Callers pass the model they captured when the job started.
@MainActor enum LocalGeneration {
    private(set) static var running = 0
    static var isRunning: Bool { running > 0 }
    static var cacheDirectory: URL { URL.cachesDirectory.appending(path: "LyricStudio/LocalGeneration") }

    struct Image: Sendable { var png: Data; var peakMemory: UInt64 }
    struct Clip: Sendable { var mp4: Data; var peakMemory: UInt64 }

    /// What a job needs before it can start: an installed engine (when required) and a model that is Ready for the operation.
    static func blocker(_ ref: LocalModelRef, _ operation: MediaOperation, inputs: Set<MediaInput> = [], checking: Bool = false) -> String? {
        let library = LocalModelLibrary.shared
        guard let record = library.record(ref) else { return "\(ref.repo) was deleted. Choose another model." }
        guard record.installed else { return "\(record.title) is not fully downloaded. Finish the download in Settings → Models." }
        guard !library.pendingRemoval.contains(record.id) else { return "\(record.title) is being removed." }
        if ref.externalMLXPackage != nil, operation == .video {
            return library.externalVideoProblem(record, inputs: inputs)
        }
        guard let mapping = record.mapping else {
            if LocalModelPlanner.isOriginalMiniMaxH3Checkpoint(repo: record.ref.repo, files: record.files) {
                return "Open Settings → Models and choose the compatible MiniMax H3 download."
            }
            return "\(record.title) has no engine settings yet. Map it with an agent in Settings → Models."
        }
        guard mapping.operations.contains(operation) else { return "\(record.title): \(operation.inability.lowercased())." }
        if let missing = inputs.subtracting(mapping.inputs).first {
            return missing == .startFrame ? "\(record.title) cannot start a clip from a picture." : "\(record.title) cannot use reference pictures."
        }
        if mapping.requiresCLI, LocalEngine.cli() == nil {
            return "Install the \(StableDiffusionBuild.title) engine in Settings → Models."
        }
        if !checking, !library.isReady(record, operation) {
            if let failed = library.readiness(record, operation), failed.state != .ready {
                return "\(record.title) failed its \(operation.title.lowercased()) check: \(failed.reason ?? "unknown error"). Retry it in Settings → Models."
            }
            return "Run the \(operation.title.lowercased()) check for \(record.title) in Settings → Models."
        }
        return nil
    }

    private static func paths(_ record: LocalModelRecord, _ mapping: EngineMapping) -> [String] {
        let library = LocalModelLibrary.shared
        let folder = library.prepared.appending(path: record.ref.digest)
        return mapping.components.flatMap { component -> [String] in
            let url = component.prepared ? folder.appending(path: component.file)
                : record.files.first { $0.path == component.file }.map(library.blobURL) ?? folder
            return ["--\(component.flag.rawValue)", url.path]
        }
    }

    static func cacheKey(_ fields: [String]) -> String {
        SHA256.hash(data: Data(fields.joined(separator: "\u{1F}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A PNG. `reference` is a reference picture or the frame being refined, depending on `operation`.
    static func image(_ ref: LocalModelRef, operation: MediaOperation, prompt: String, width: Int, height: Int, seed: Int = 42,
                      reference: Data? = nil, checking: Bool = false, status: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Image {
        if let problem = blocker(ref, operation, inputs: reference == nil ? [] : [.referenceImage], checking: checking) { throw LocalModelError(problem) }
        let library = LocalModelLibrary.shared
        guard let record = library.record(ref), let mapping = record.mapping else { throw LocalModelError("The model is unavailable.") }
        let strength = operation == .refineFrame ? mapping.settings.refineStrength : mapping.settings.referenceStrength

        if mapping.engine == .mlx {
            guard let manifest = mapping.mlx else { throw LocalModelError("The Apple MLX mapping is missing its manifest.") }
            let grid = max(16, manifest.recipe.spatialGrid)
            let alignedW = max(64, width / grid * grid)
            let alignedH = max(64, height / grid * grid)
            let identity = mapping.mlxIdentity(files: record.files)
            let key = cacheKey(["mlx", ref.id, MLXEngineBuild.version, identity, operation.rawValue, prompt,
                                "\(alignedW)x\(alignedH)", String(seed), reference.map { VideoStoryboard.hash($0) } ?? "", String(strength)])
            let cached = cacheDirectory.appending(path: key + ".png")
            if !checking, let data = try? Data(contentsOf: cached) { return Image(png: data, peakMemory: 0) }
            library.beginUse(record.id)
            running += 1
            defer { library.endUse(record.id); running -= 1 }
            let sources = Dictionary(record.files.map { ($0.path, library.blobURL($0)) }, uniquingKeysWith: { first, _ in first })
            let result = try await MLXMediaRuntime.shared.generateImage(
                modelID: record.id,
                title: record.title,
                manifest: manifest,
                fingerprint: identity,
                sources: sources,
                settings: mapping.settings,
                operation: operation,
                prompt: prompt,
                width: alignedW,
                height: alignedH,
                seed: seed,
                reference: reference,
                status: status
            )
            if !checking {
                try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                try? result.png.write(to: cached, options: .atomic)
            }
            return result
        }

        guard let cli = LocalEngine.cli() else { throw LocalModelError("The model is unavailable.") }
        let isMiniMaxH3 = mapping.imageFormat == .miniMaxH3
        let width = isMiniMaxH3 ? max(64, (width + 31) / 32 * 32) : max(64, width / 16 * 16)
        let height = isMiniMaxH3 ? max(64, (height + 31) / 32 * 32) : max(64, height / 16 * 16)
        // The model's identity and revision are part of the key, so another model never reuses this result.
        let key = cacheKey([ref.id, StableDiffusionBuild.version, mapping.fingerprint, operation.rawValue, prompt,
                            "\(width)x\(height)", String(seed), reference.map { VideoStoryboard.hash($0) } ?? "", String(strength)])
        let cached = cacheDirectory.appending(path: key + ".png")
        if !checking, let data = try? Data(contentsOf: cached) { return Image(png: data, peakMemory: 0) }
        library.beginUse(record.id)
        running += 1
        defer { library.endUse(record.id); running -= 1 }
        let work = FileManager.default.temporaryDirectory.appending(path: "LyricLocal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var arguments = ["-M", "img_gen"] + paths(record, mapping)
        let enginePrompt = isMiniMaxH3 && reference != nil && !prompt.contains("<Picture 1>") ? "Edit <Picture 1>. \(prompt)" : prompt
        arguments += ["-p", enginePrompt, "-W", String(width), "-H", String(height), "--steps", String(mapping.settings.steps),
                      "--cfg-scale", String(mapping.settings.cfgScale), "--seed", String(seed), "-o", work.appending(path: "out.png").path]
        if let sampler = mapping.settings.sampler { arguments += ["--sampling-method", sampler] }
        if let negative = mapping.settings.negativePrompt, !negative.isEmpty { arguments += ["-n", negative] }
        if let shift = mapping.settings.flowShift { arguments += ["--flow-shift", String(shift)] }
        if mapping.settings.clipOnCPU { arguments.append("--clip-on-cpu") }
        if mapping.settings.offloadToCPU { arguments.append("--offload-to-cpu") }
        if isMiniMaxH3 {
            arguments += ["--sigmas", "minimax-h3-image", "--rng", "cpu", "--flash-attn", "off,diffusion=on"]
        }
        if let reference {
            let source = work.appending(path: "reference.png")
            if isMiniMaxH3 {
                try ArtworkPNG.encode(reference, keyGreen: false, requireAlpha: false).write(to: source)
                arguments += ["--ref-image", source.path]
            } else {
                try LocalFrames.fitted(reference, width: width, height: height).write(to: source)
                arguments += ["--init-img", source.path, "--strength", String(strength)]
            }
        }
        if isMiniMaxH3 || width * height > 1024 * 1024 { arguments.append("--vae-tiling") }
        let peak = try await EngineProcess.run(cli, arguments: arguments) { step in
            status("Step \(step.done) of \(step.total) · \(step.rate)")
        }
        let png = try Data(contentsOf: work.appending(path: "out.png"))
        try LocalFrames.checkImage(png, width: width, height: height)
        if !checking {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? png.write(to: cached, options: .atomic)
        }
        return Image(png: png, peakMemory: peak)
    }

    /// The nearest frame count the model accepts (Wan takes 4n + 1, LTX-Video takes 8n + 1).
    nonisolated static func frameCount(_ frames: Int, step: Int) -> Int {
        let step = max(1, step)
        return max(1, (frames - 1 + step / 2) / step * step + 1)
    }

    static func sceneVideo(_ ref: LocalModelRef, prompt: String, duration: Double,
                           width: Int = 832, height: Int = 480, startFrame: Data?,
                           showPreview: Bool, progress: @escaping @MainActor (LocalClipProgress) -> Void) async throws -> Clip {
        let record = LocalModelLibrary.shared.record(ref)
        let fps = record?.videoFrameRate ?? 16
        let openingFrame = record?.acceptsVideoStartFrame == true ? startFrame : nil
        let mapping = record?.mapping
        let isMiniMaxMLX = ref.externalMLXPackage?.supportsStudioVideo == true
        guard isMiniMaxMLX || mapping?.engine == .mlx else {
            let frames = Int(min(81, max(9, duration * Double(fps))))
            return try await video(ref, prompt: prompt, width: width, height: height, frames: frames, fps: fps,
                                   startFrame: openingFrame, showPreview: showPreview, progress: progress)
        }
        let step = isMiniMaxMLX ? 17 : max(1, mapping?.mlx?.recipe.temporalStep ?? mapping?.settings.frameStep ?? 1)
        // The external MiniMax runtime can emit one fewer frame than its requested count.
        let plan = try MLXSceneVideoPlan(duration: duration, fps: fps, frameStep: step,
                                        frameOffset: isMiniMaxMLX ? 5 : 1, frameReserve: isMiniMaxMLX ? 1 : 0)
        let count = plan.shots.count
        var peakMemory: UInt64 = 0
        let mp4 = try await EngineVideo.assembleScene(plan, startFrame: openingFrame,
                                                      continueFromLastFrame: record?.acceptsVideoStartFrame == true,
                                                      willJoin: {
            if count > 1 { progress(.init(phase: .joining, frames: 0, shot: count, shots: count)) }
        }) { index, shot, frame in
            var shotPrompt = prompt
            if count > 1 {
                let direction = index == 0 ? "Begin the scene's action." : "Continue the action from the previous shot."
                shotPrompt = "Shot \(index + 1) of \(count). \(direction) Keep the same characters, setting, lighting, and visual style.\n\(prompt)"
            }
            let clip = try await video(ref, prompt: shotPrompt, width: width, height: height, frames: shot.generatedFrames, fps: fps,
                                       seed: 42 + index, startFrame: frame, showPreview: showPreview) { update in
                var update = update
                update.shot = index + 1
                update.shots = count
                if showPreview, update.picture == nil { update.picture = frame }
                progress(update)
            }
            peakMemory = max(peakMemory, clip.peakMemory)
            return clip.mp4
        }
        return Clip(mp4: mp4, peakMemory: peakMemory)
    }

    static func video(_ ref: LocalModelRef, prompt: String, width: Int, height: Int, frames: Int, fps: Int? = nil, seed: Int = 42,
                      startFrame: Data? = nil, checking: Bool = false, showPreview: Bool = false,
                      progress: @escaping @MainActor (LocalClipProgress) -> Void = { _ in }) async throws -> Clip {
        if let problem = blocker(ref, .video, inputs: startFrame == nil ? [] : [.startFrame], checking: checking) { throw LocalModelError(problem) }
        let library = LocalModelLibrary.shared
        guard let record = library.record(ref) else { throw LocalModelError("The model is unavailable.") }
        if let package = ref.externalMLXPackage, package.supportsStudioVideo {
            return try await externalMiniMaxVideo(record, package: package, prompt: prompt, width: width, height: height,
                                                  frames: frames, seed: seed, startFrame: startFrame, checking: checking,
                                                  showPreview: showPreview, progress: progress)
        }
        guard let mapping = record.mapping else { throw LocalModelError("The model is unavailable.") }
        let (width, height, frames, fps) = mapping.videoParameters(width: width, height: height, frames: frames, fps: fps)

        if mapping.engine == .mlx {
            guard let manifest = mapping.mlx else { throw LocalModelError("The Apple MLX mapping is missing its manifest.") }
            let identity = mapping.mlxIdentity(files: record.files)
            let key = cacheKey(["mlx", ref.id, MLXEngineBuild.version, identity, "video", prompt, "\(width)x\(height)",
                                String(frames), String(fps), String(seed), startFrame.map { VideoStoryboard.hash($0) } ?? ""])
            let cached = cacheDirectory.appending(path: key + ".mp4")
            if !checking, let data = try? Data(contentsOf: cached) { return Clip(mp4: data, peakMemory: 0) }
            library.beginUse(record.id)
            running += 1
            defer { library.endUse(record.id); running -= 1 }
            let sources = Dictionary(record.files.map { ($0.path, library.blobURL($0)) }, uniquingKeysWith: { first, _ in first })
            let (updates, channel) = AsyncStream<LocalClipProgress>.makeStream()
            let display = Task { @MainActor in
                var picture: Data?
                for await var update in updates {
                    if showPreview {
                        if let pic = update.picture { picture = pic }
                        update.picture = picture
                    }
                    if !Task.isCancelled { progress(update) }
                }
            }
            defer { channel.finish(); display.cancel() }
            let clip = try await MLXMediaRuntime.shared.generateVideo(
                modelID: record.id,
                title: record.title,
                manifest: manifest,
                fingerprint: identity,
                sources: sources,
                settings: mapping.settings,
                prompt: prompt,
                width: width,
                height: height,
                frames: frames,
                fps: fps,
                seed: seed,
                startFrame: startFrame,
                showPreview: showPreview
            ) { update in
                channel.yield(update)
            }
            channel.finish()
            await display.value
            try Task.checkCancellation()
            if !checking {
                try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                try? clip.mp4.write(to: cached, options: .atomic)
            }
            return clip
        }

        guard let cli = LocalEngine.cli() else { throw LocalModelError("The model is unavailable.") }
        let key = cacheKey([ref.id, StableDiffusionBuild.version, mapping.fingerprint, "video", prompt, "\(width)x\(height)",
                            String(frames), String(fps), String(seed), startFrame.map { VideoStoryboard.hash($0) } ?? ""])
        let cached = cacheDirectory.appending(path: key + ".mp4")
        if !checking, let data = try? Data(contentsOf: cached) { return Clip(mp4: data, peakMemory: 0) }
        library.beginUse(record.id)
        running += 1
        defer { library.endUse(record.id); running -= 1 }
        let work = FileManager.default.temporaryDirectory.appending(path: "LyricLocal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        progress(.init(phase: .preparing(steps: mapping.settings.steps), frames: frames))
        let avi = work.appending(path: "out.avi")
        var arguments = ["-M", "vid_gen"] + paths(record, mapping)
        arguments += ["-p", prompt, "-W", String(width), "-H", String(height), "--video-frames", String(frames), "--fps", String(fps),
                      "--steps", String(mapping.settings.steps), "--cfg-scale", String(mapping.settings.cfgScale), "--seed", String(seed), "-o", avi.path]
        if let sampler = mapping.settings.sampler { arguments += ["--sampling-method", sampler] }
        if let shift = mapping.settings.flowShift { arguments += ["--flow-shift", String(shift)] }
        if let negative = mapping.settings.negativePrompt, !negative.isEmpty { arguments += ["-n", negative] }
        if mapping.settings.clipOnCPU { arguments += ["--backend", "te=cpu"] }
        if mapping.settings.offloadToCPU { arguments.append("--offload-to-cpu") }
        if mapping.videoFormat == .miniMaxH3 { arguments += ["--rng", "cpu"] }
        if let startFrame {
            let source = work.appending(path: "start.png")
            try LocalFrames.fitted(startFrame, width: width, height: height).write(to: source)
            arguments += ["--init-img", source.path]
        }
        let preview = work.appending(path: "preview.avi")
        if showPreview {
            arguments += ["--preview", "proj", "--preview-path", preview.path]
        }
        let (updates, channel) = AsyncStream<LocalClipProgress>.makeStream()
        let display = Task { @MainActor in
            var picture: Data?
            for await var update in updates {
                if showPreview {
                    switch update.phase {
                    case .sampling: picture = await EngineVideo.previewFrame(at: preview, previous: picture)
                    case .decoding, .encoding: break
                    default: picture = update.picture
                    }
                    update.picture = picture
                }
                if !Task.isCancelled { progress(update) }
            }
        }
        defer { channel.finish(); display.cancel() }
        let peak = try await EngineProcess.run(cli, arguments: arguments) { step in
            channel.yield(.init(phase: .sampling(done: step.done, total: step.total), frames: frames))
            if step.done == step.total {
                channel.yield(.init(phase: .decoding, frames: frames))
            }
        }
        let mp4 = work.appending(path: "out.mp4")
        channel.yield(.init(phase: .encoding, frames: frames))
        try await EngineVideo.convert(avi: avi, to: mp4, fps: fps) { done, total, frame in
            channel.yield(.init(phase: .saving(done: done), frames: total, picture: showPreview ? frame : nil))
            if done == total { channel.yield(.init(phase: .finishing, frames: total, picture: showPreview ? frame : nil)) }
        }
        channel.finish()
        await display.value
        try Task.checkCancellation()
        let data = try Data(contentsOf: mp4)
        if !checking {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? data.write(to: cached, options: .atomic)
        }
        return Clip(mp4: data, peakMemory: peak)
    }

    private static func externalMiniMaxVideo(
        _ record: LocalModelRecord, package: ExternalMLXPackage, prompt: String, width: Int, height: Int, frames: Int,
        seed: Int, startFrame: Data?, checking: Bool, showPreview: Bool,
        progress: @escaping @MainActor (LocalClipProgress) -> Void
    ) async throws -> Clip {
        let library = LocalModelLibrary.shared
        let (width, height, frames, fps) = EngineMapping.miniMaxVideoParameters(width: width, height: height, frames: frames)
        let steps = 16
        let cacheKey = cacheKey(["external-minimax-h3", record.id, library.externalMLXCheckKey(record), prompt,
                                 "\(width)x\(height)", String(frames), String(steps), String(seed),
                                 startFrame.map { VideoStoryboard.hash($0) } ?? ""])
        let cached = cacheDirectory.appending(path: cacheKey + ".mp4")
        if !checking, let data = try? Data(contentsOf: cached) { return Clip(mp4: data, peakMemory: 0) }

        library.beginUse(record.id)
        running += 1
        defer { library.endUse(record.id); running -= 1 }
        progress(.init(phase: .preparing(steps: steps - 1), frames: frames, picture: showPreview ? startFrame : nil))
        let runtime = await library.runtimeDetector(package)
        guard runtime.installed, let launcher = runtime.location else {
            throw LocalModelError("Install or repair \(package.runtime) in Settings → Models.")
        }
        let layout = try library.externalMLXFolder(for: record)
        let work = FileManager.default.temporaryDirectory.appending(path: "LyricLocal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let start = try startFrame.map { data in
            let url = work.appending(path: "start.png")
            try LocalFrames.fitted(data, width: width, height: height).write(to: url)
            return url
        }
        let output = work.appending(path: "out.mp4")
        let arguments = try ExternalMLXPackageCheck.miniMaxArguments(
            package: package, layout: layout, output: output, prompt: prompt, width: width, height: height,
            duration: Double(frames) / Double(fps), steps: steps, seed: seed, startFrame: start
        )
        var environment = await ShellEnvironment.shared.environment()
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HUB_OFFLINE"] = "1"
        environment["TRANSFORMERS_OFFLINE"] = "1"
        let (updates, channel) = AsyncStream<LocalClipProgress>.makeStream()
        let display = Task { @MainActor in
            for await update in updates where !Task.isCancelled { progress(update) }
        }
        defer { channel.finish(); display.cancel() }
        let result = try await ExternalMLXRuntimeInstaller.defaultRunCommand(
            executable: launcher, arguments: arguments, environment: environment, workingDirectory: work
        ) { output in
            for line in output.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count >= 2, fields[0] == "step" else { continue }
                let counts = fields[1].split(separator: "/").compactMap { Int($0) }
                guard counts.count == 2, counts[0] > 0, counts[0] <= counts[1] else { continue }
                channel.yield(.init(phase: .sampling(done: counts[0], total: counts[1]), frames: frames,
                                    picture: showPreview ? startFrame : nil))
                if counts[0] == counts[1] {
                    channel.yield(.init(phase: .decoding, frames: frames, picture: showPreview ? startFrame : nil))
                }
            }
        }
        channel.finish()
        await display.value
        try Task.checkCancellation()
        guard result.exitCode == 0 else {
            let reason = ExternalMLXPackageCheck.lastOutputLine(result.output)
            throw LocalModelError("\(package.runtime) failed to generate a clip. \(reason)")
        }
        progress(.init(phase: .encoding, frames: frames))
        let (mp4, inspection) = try await ExternalMLXPackageCheck.videoOutput(at: output, runtime: package.runtime)
        try Task.checkCancellation()
        if !checking {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? mp4.write(to: cached, options: .atomic)
        }
        progress(.init(phase: .finishing, frames: inspection.frames))
        return Clip(mp4: mp4, peakMemory: 0)
    }
}
