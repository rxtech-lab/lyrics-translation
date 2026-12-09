import CryptoKit
import Foundation

/// Built-in Apple MLX runtime metadata. Compiled into Lyric Studio with zero external downloads.
enum MLXEngineBuild {
    static let title = "Apple MLX"
    static let mlxSwiftVersion = "0.32.3"
    /// Pinned engine + pipeline implementation version. Bumping this invalidates MLX readiness and caches.
    static let version = "mlx-0.32.3-r2"
}

/// Versioned manifest describing how a local MLX diffusion model's verified files map to Swift runtime components.
struct MLXManifest: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    enum Architecture: String, Codable, CaseIterable, Sendable {
        case flux1Schnell = "flux1-schnell"
        case ltxVideoDistilled = "ltx-video-distilled"
        case flux1Dev = "flux1-dev"
        case ltxVideo = "ltx-video"
        case wan21 = "wan2.1"

        var isWave1Supported: Bool {
            switch self {
            case .flux1Schnell, .ltxVideoDistilled: true
            case .flux1Dev, .ltxVideo, .wan21: false
            }
        }

        var isVideo: Bool {
            switch self {
            case .flux1Schnell, .flux1Dev: false
            case .ltxVideoDistilled, .ltxVideo, .wan21: true
            }
        }

        var requiredComponentRoles: Set<ComponentRole> {
            switch self {
            case .flux1Schnell, .flux1Dev: [.transformer, .vae, .clipL, .t5xxl]
            case .ltxVideoDistilled, .ltxVideo, .wan21: [.transformer, .vae, .t5xxl]
            }
        }

        var requiredTokenizerRoles: Set<TokenizerRole> {
            switch self {
            case .flux1Schnell, .flux1Dev: [.clipL, .t5xxl]
            case .ltxVideoDistilled, .ltxVideo, .wan21: [.t5xxl]
            }
        }

        var supportedOperations: Set<MediaOperation> {
            isVideo ? [.video] : [.textToImage, .referenceImage, .refineFrame]
        }

        var supportedInputs: Set<MediaInput> {
            isVideo ? [.startFrame] : [.referenceImage]
        }

        var title: String {
            switch self {
            case .flux1Schnell: "FLUX.1 schnell"
            case .ltxVideoDistilled: "LTX-Video 2B Distilled"
            case .flux1Dev: "FLUX.1 dev"
            case .ltxVideo: "LTX-Video"
            case .wan21: "Wan 2.1"
            }
        }
    }

    enum ComponentRole: String, Codable, CaseIterable, Sendable {
        case transformer
        case vae
        case clipL = "clip_l"
        case t5xxl
    }

    enum TokenizerRole: String, Codable, CaseIterable, Sendable {
        case clipL = "clip_l"
        case t5xxl
    }

    /// Explicit convolution kernel tensor layout stored in safetensors weights.
    /// - `oihw`: PyTorch/Diffusers/Lightricks layout (`[outC, inC, kH, kW]` for 2D, `[outC, inC, kT, kH, kW]` for 3D).
    /// - `ohwi`: MLX/mflux channels-last layout (`[outC, kH, kW, inC]` for 2D, `[outC, kT, kH, kW, inC]` for 3D).
    enum ConvLayout: String, Codable, Hashable, Sendable {
        case oihw
        case ohwi
    }

    struct Quantization: Codable, Hashable, Sendable {
        var bits: Int
        var groupSize: Int
    }

    struct WeightComponent: Codable, Hashable, Sendable {
        var role: ComponentRole
        /// Optional repository-relative config JSON (e.g. `transformer/config.json`).
        var configFile: String?
        /// Optional safetensors shard index JSON (e.g. `transformer/model.safetensors.index.json`).
        var shardIndex: String?
        /// One weight file or the exact ordered shard files.
        var weightFiles: [String]
        /// Human-readable precision tag, e.g. `"4bit"`, `"8bit"`, `"bf16"`, `"fp16"`.
        var precision: String
        /// Affine MLX quantization parameters when weights are stored in quantized uint32 + scales/biases format.
        var quantization: Quantization?
        /// Optional tensor key prefix inside a combined checkpoint file (e.g. `"model.diffusion_model."` or `"vae."`).
        var keyPrefix: String?
        /// Explicit Conv2D/Conv3D kernel axis ordering (`oihw` for PyTorch/Diffusers, `ohwi` for MLX/mflux).
        var convLayout: ConvLayout? = nil
    }

    struct TokenizerComponent: Codable, Hashable, Sendable {
        var role: TokenizerRole
        /// Repository-relative directory mounted for offline `swift-transformers` loading.
        var directory: String
        /// Exact verified repository-relative file paths belonging to this tokenizer.
        var files: [String]
    }

    struct Recipe: Codable, Hashable, Sendable {
        var architecture: Architecture
        var scheduler: String
        /// Optional explicit sigma schedule (e.g. LTX-Video 0.9.8 distilled schedule).
        var sigmas: [Double]?
        /// Required spatial pixel grid multiple (16 for FLUX, 32 for LTX-Video).
        var spatialGrid: Int = 16
        /// Frame step `kn + 1` (8 for LTX-Video, 4 for Wan 2.1).
        var temporalStep: Int?
    }

    var schemaVersion: Int = currentSchemaVersion
    var recipe: Recipe
    var components: [WeightComponent]
    var tokenizers: [TokenizerComponent]

    static let supportedSchedulers: Set<String> = [
        "rectified-flow-euler",
        "ltx-distilled-euler",
        "ltx-euler",
        "wan-flow-euler",
    ]

    /// All verified repository-relative paths needed by this manifest, deduplicated and sorted.
    var requiredPaths: [String] {
        var paths = Set<String>()
        for component in components {
            if let config = component.configFile { paths.insert(config) }
            if let index = component.shardIndex { paths.insert(index) }
            for file in component.weightFiles { paths.insert(file) }
        }
        for tokenizer in tokenizers {
            for file in tokenizer.files { paths.insert(file) }
        }
        return paths.sorted()
    }

    /// Concise precision label for UI detail sheets.
    var precisionLabel: String {
        if let transformer = components.first(where: { $0.role == .transformer }) {
            if let q = transformer.quantization {
                return "\(q.bits)-bit MLX"
            }
            let base = transformer.precision.uppercased()
            if let t5 = components.first(where: { $0.role == .t5xxl }), let tq = t5.quantization {
                return "\(base) · \(tq.bits)-bit T5 MLX"
            }
            return "\(base) MLX"
        }
        return "MLX"
    }

    func component(_ role: ComponentRole) -> WeightComponent? {
        components.first { $0.role == role }
    }

    func tokenizer(_ role: TokenizerRole) -> TokenizerComponent? {
        tokenizers.first { $0.role == role }
    }

    /// Order-independent canonical fingerprint covering schema, recipe, sorted components, quantization,
    /// conv layout, verified file identities (origin + integrityKey), settings, operations, and inputs.
    func deterministicFingerprint(files: [LocalModelFile], settings: EngineMapping.Settings,
                                  operations: Set<MediaOperation>, inputs: Set<MediaInput>) -> String {
        let fileMap = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        func fileIdentity(_ path: String) -> String {
            guard let file = fileMap[path] else { return "\(path)|missing" }
            return "\(path)|\(file.origin)|\(file.integrityKey)"
        }

        let sortedComponents = components.sorted { $0.role.rawValue < $1.role.rawValue }.map { c -> [String: Any] in
            var dict: [String: Any] = [
                "role": c.role.rawValue,
                "precision": c.precision,
                "weightFiles": c.weightFiles.sorted().map(fileIdentity),
            ]
            if let config = c.configFile { dict["configFile"] = fileIdentity(config) }
            if let index = c.shardIndex { dict["shardIndex"] = fileIdentity(index) }
            if let q = c.quantization { dict["quantization"] = ["bits": q.bits, "groupSize": q.groupSize] }
            if let prefix = c.keyPrefix { dict["keyPrefix"] = prefix }
            if let layout = c.convLayout { dict["convLayout"] = layout.rawValue }
            return dict
        }

        let sortedTokenizers = tokenizers.sorted { $0.role.rawValue < $1.role.rawValue }.map { t -> [String: Any] in
            [
                "role": t.role.rawValue,
                "directory": t.directory,
                "files": t.files.sorted().map(fileIdentity),
            ]
        }

        var recipeDict: [String: Any] = [
            "architecture": recipe.architecture.rawValue,
            "scheduler": recipe.scheduler,
            "spatialGrid": recipe.spatialGrid,
        ]
        if let sigmas = recipe.sigmas { recipeDict["sigmas"] = sigmas }
        if let temporalStep = recipe.temporalStep { recipeDict["temporalStep"] = temporalStep }

        var settingsDict: [String: Any] = [
            "steps": settings.steps,
            "cfgScale": settings.cfgScale,
            "referenceStrength": settings.referenceStrength,
            "refineStrength": settings.refineStrength,
        ]
        if let sampler = settings.sampler { settingsDict["sampler"] = sampler }
        if let shift = settings.flowShift { settingsDict["flowShift"] = shift }
        if let neg = settings.negativePrompt { settingsDict["negativePrompt"] = neg }
        if let fps = settings.fps { settingsDict["fps"] = fps }
        if let step = settings.frameStep { settingsDict["frameStep"] = step }

        let payload: [String: Any] = [
            "schemaVersion": schemaVersion,
            "recipe": recipeDict,
            "components": sortedComponents,
            "tokenizers": sortedTokenizers,
            "settings": settingsDict,
            "operations": operations.map(\.rawValue).sorted(),
            "inputs": inputs.map(\.rawValue).sorted(),
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: Validation

enum MLXManifestValidator {
    static let supportedDTypes: Set<String> = ["F32", "F16", "BF16", "U32", "U16", "U8", "I32", "I64", "BOOL"]
    static let supportedQuantBits: Set<Int> = [4, 8]
    static let supportedGroupSizes: Set<Int> = [32, 64, 128]

    /// Rejects absolute paths, path traversal (`..`), empty segments, backslashes, and control characters.
    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." { return false }
        }
        return true
    }

    /// Structural validation that runs offline against the installed file path set before any files are opened.
    static func structuralProblem(_ manifest: MLXManifest, installed files: Set<String>,
                                  operations: Set<MediaOperation>, inputs: Set<MediaInput>,
                                  settings: EngineMapping.Settings) -> String? {
        guard manifest.schemaVersion == MLXManifest.currentSchemaVersion else {
            return "Unsupported MLX manifest schema version \(manifest.schemaVersion)."
        }
        let arch = manifest.recipe.architecture
        guard arch.isWave1Supported else {
            return "The MLX architecture \(arch.rawValue) is not yet implemented in this build."
        }
        guard MLXManifest.supportedSchedulers.contains(manifest.recipe.scheduler) else {
            return "Unrecognized MLX scheduler “\(manifest.recipe.scheduler)”."
        }
        guard manifest.recipe.spatialGrid >= 8, manifest.recipe.spatialGrid % 8 == 0 else {
            return "Spatial grid must be a multiple of 8."
        }
        if let temporal = manifest.recipe.temporalStep, !(1...16).contains(temporal) {
            return "Temporal step must be between 1 and 16."
        }
        if let sigmas = manifest.recipe.sigmas {
            guard !sigmas.isEmpty, sigmas.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1.001 }) else {
                return "MLX sigma schedule must contain finite values between 0 and 1."
            }
        }

        // Validate operations and inputs match the architecture.
        guard !operations.isEmpty else { return "The mapping supports no operation." }
        if !operations.isSubset(of: arch.supportedOperations) {
            return "\(arch.title) does not support the selected operations."
        }
        if !inputs.isSubset(of: arch.supportedInputs) {
            return "\(arch.title) does not support the selected inputs."
        }
        if operations.contains(.referenceImage) || operations.contains(.refineFrame), !inputs.contains(.referenceImage) {
            return "Reference-guided generation and refinement need the reference image input."
        }

        // Validate components: unique roles, required roles present, safe paths, all files verified.
        let roles = manifest.components.map(\.role)
        guard Set(roles).count == roles.count else {
            return "The MLX manifest defines a component role twice."
        }
        let missingRoles = arch.requiredComponentRoles.subtracting(roles)
        if let missing = missingRoles.sorted(by: { $0.rawValue < $1.rawValue }).first {
            return "The MLX manifest is missing the required \(missing.rawValue) component."
        }

        for component in manifest.components {
            guard !component.weightFiles.isEmpty else {
                return "Component \(component.role.rawValue) lists no weight files."
            }
            guard Set(component.weightFiles).count == component.weightFiles.count else {
                return "Component \(component.role.rawValue) lists a weight file twice."
            }
            if let config = component.configFile {
                guard isSafeRelativePath(config) else { return "Unsafe path in MLX manifest: \(config)." }
                guard files.contains(config) else { return "\(config) is not a file of the verified installation." }
            }
            if let index = component.shardIndex {
                guard isSafeRelativePath(index) else { return "Unsafe path in MLX manifest: \(index)." }
                guard files.contains(index) else { return "\(index) is not a file of the verified installation." }
            }
            for weight in component.weightFiles {
                guard isSafeRelativePath(weight) else { return "Unsafe path in MLX manifest: \(weight)." }
                guard weight.lowercased().hasSuffix(".safetensors") else {
                    return "MLX weight file \(weight) must be a .safetensors file."
                }
                guard files.contains(weight) else { return "\(weight) is not a file of the verified installation." }
            }
            if let q = component.quantization {
                guard supportedQuantBits.contains(q.bits) else {
                    return "Component \(component.role.rawValue) uses unsupported \(q.bits)-bit quantization."
                }
                guard supportedGroupSizes.contains(q.groupSize) else {
                    return "Component \(component.role.rawValue) uses unsupported quantization group size \(q.groupSize)."
                }
            }
        }

        // Validate tokenizers: unique roles, required roles present, safe paths under directory.
        let tokRoles = manifest.tokenizers.map(\.role)
        guard Set(tokRoles).count == tokRoles.count else {
            return "The MLX manifest defines a tokenizer role twice."
        }
        let missingTok = arch.requiredTokenizerRoles.subtracting(tokRoles)
        if let missing = missingTok.sorted(by: { $0.rawValue < $1.rawValue }).first {
            return "The MLX manifest is missing the required \(missing.rawValue) tokenizer."
        }

        var mountedDirs = Set<String>()
        for tokenizer in manifest.tokenizers {
            guard isSafeRelativePath(tokenizer.directory) else {
                return "Unsafe tokenizer directory in MLX manifest: \(tokenizer.directory)."
            }
            guard mountedDirs.insert(tokenizer.directory).inserted else {
                return "Two tokenizers share the same directory “\(tokenizer.directory)”."
            }
            guard !tokenizer.files.isEmpty else {
                return "Tokenizer \(tokenizer.role.rawValue) lists no files."
            }
            let prefix = tokenizer.directory + "/"
            var basenames = Set<String>()
            for file in tokenizer.files {
                guard isSafeRelativePath(file) else { return "Unsafe path in MLX manifest: \(file)." }
                guard file.hasPrefix(prefix) else {
                    return "Tokenizer file \(file) must reside inside \(tokenizer.directory)/."
                }
                guard files.contains(file) else { return "\(file) is not a file of the verified installation." }
                let relative = String(file.dropFirst(prefix.count))
                guard !relative.contains("/") else {
                    return "Tokenizer file \(file) must be directly inside \(tokenizer.directory)/."
                }
                basenames.insert(relative)
            }
            guard basenames.contains("tokenizer_config.json") else {
                return "Tokenizer \(tokenizer.role.rawValue) is missing tokenizer_config.json."
            }
            guard basenames.contains("tokenizer.json") || basenames.contains("vocab.json") || basenames.contains("spiece.model") else {
                return "Tokenizer \(tokenizer.role.rawValue) needs tokenizer.json, vocab.json, or spiece.model."
            }
        }

        // Validate general settings ranges.
        guard (1...150).contains(settings.steps) else { return "Steps must be between 1 and 150." }
        guard (0...30).contains(settings.cfgScale) else { return "CFG scale must be between 0 and 30." }
        guard (0...1).contains(settings.referenceStrength), (0...1).contains(settings.refineStrength) else {
            return "Strengths must be between 0 and 1."
        }
        if let fps = settings.fps, !(1...60).contains(fps) { return "Frames per second must be between 1 and 60." }
        if let step = settings.frameStep, !(1...16).contains(step) { return "The frame step must be between 1 and 16." }
        if (settings.negativePrompt?.count ?? 0) > 4000 { return "The negative prompt is too long." }

        return nil
    }

    struct ValidatedComponent: Sendable {
        var component: MLXManifest.WeightComponent
        /// Mapped tensor name (after optional keyPrefix stripping) -> safetensors header entry.
        var tensors: [String: SafetensorsFile.Entry]
    }

    /// Deep pre-load validation against verified blob URLs on disk: inspects safetensors headers, shard indexes,
    /// duplicate tensor names, unsupported dtypes, and quantization scale/bias consistency before allocating Metal memory.
    static func validateOnDisk(_ manifest: MLXManifest, sources: [String: URL]) throws -> [MLXManifest.ComponentRole: ValidatedComponent] {
        var result: [MLXManifest.ComponentRole: ValidatedComponent] = [:]
        let fm = FileManager.default

        // Verify tokenizer files exist on disk.
        for tokenizer in manifest.tokenizers {
            for path in tokenizer.files {
                guard let url = sources[path], fm.fileExists(atPath: url.path) else {
                    throw LocalModelError("Missing verified tokenizer file \(path).")
                }
            }
        }

        for component in manifest.components {
            if let config = component.configFile {
                guard let url = sources[config], fm.fileExists(atPath: url.path) else {
                    throw LocalModelError("Missing verified config file \(config).")
                }
            }

            // Parse headers of each weight shard, keyed by full repo-relative path so identically named shards
            // in different subdirectories (`a/0.safetensors` vs `b/0.safetensors`) never collide.
            var entriesByShardPath: [String: [String: SafetensorsFile.Entry]] = [:]
            var allTensors: [String: SafetensorsFile.Entry] = [:]
            var allRawTensors: [String: String] = [:] // raw tensor name -> shard repo-relative path

            for weightPath in component.weightFiles {
                guard let url = sources[weightPath], fm.fileExists(atPath: url.path) else {
                    throw LocalModelError("Missing verified weight shard \(weightPath).")
                }
                let entries: [SafetensorsFile.Entry]
                do {
                    entries = try SafetensorsFile.entries(url)
                } catch {
                    throw LocalModelError("Weight shard \(weightPath) has an invalid safetensors header: \(error.localizedDescription)")
                }
                guard !entries.isEmpty else {
                    throw LocalModelError("Weight shard \(weightPath) contains no tensors.")
                }

                var shardMap: [String: SafetensorsFile.Entry] = [:]
                for entry in entries {
                    guard supportedDTypes.contains(entry.dtype) else {
                        throw LocalModelError("Tensor \(entry.name) in \(weightPath) uses unsupported dtype \(entry.dtype).")
                    }
                    if let existingShard = allRawTensors[entry.name] {
                        throw LocalModelError("Duplicate tensor \(entry.name) found in both \(existingShard) and \(weightPath).")
                    }
                    allRawTensors[entry.name] = weightPath
                    shardMap[entry.name] = entry

                    if let prefix = component.keyPrefix {
                        if entry.name.hasPrefix(prefix) {
                            let stripped = String(entry.name.dropFirst(prefix.count))
                            allTensors[stripped] = entry
                        }
                    } else {
                        allTensors[entry.name] = entry
                    }
                }
                entriesByShardPath[weightPath] = shardMap
            }

            // Validate shard index if provided, resolving every entry to its full repo-relative path.
            if let indexPath = component.shardIndex {
                guard let indexURL = sources[indexPath], fm.fileExists(atPath: indexURL.path) else {
                    throw LocalModelError("Missing shard index \(indexPath).")
                }
                let data = try Data(contentsOf: indexURL)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let weightMap = json["weight_map"] as? [String: String], !weightMap.isEmpty else {
                    throw LocalModelError("Shard index \(indexPath) has an invalid weight_map.")
                }

                let indexDir = (indexPath as NSString).deletingLastPathComponent
                let expectedShardPaths = Set(component.weightFiles)
                var referencedShardPaths = Set<String>()

                for (tensorName, shardFilename) in weightMap {
                    guard isSafeRelativePath(shardFilename) else {
                        throw LocalModelError("Shard index \(indexPath) contains an unsafe shard path “\(shardFilename)” for tensor \(tensorName).")
                    }
                    let fullShardPath = indexDir.isEmpty ? shardFilename : "\(indexDir)/\(shardFilename)"
                    guard expectedShardPaths.contains(fullShardPath),
                          let shardTensors = entriesByShardPath[fullShardPath] else {
                        throw LocalModelError("Shard index \(indexPath) references missing shard \(fullShardPath) for tensor \(tensorName).")
                    }
                    referencedShardPaths.insert(fullShardPath)
                    guard shardTensors[tensorName] != nil else {
                        throw LocalModelError("Shard index \(indexPath) maps tensor \(tensorName) to \(fullShardPath), but that shard does not contain it.")
                    }
                }

                for shardPath in component.weightFiles where !referencedShardPaths.contains(shardPath) {
                    throw LocalModelError("Weight shard \(shardPath) is not referenced by shard index \(indexPath).")
                }
            }

            guard !allTensors.isEmpty else {
                let prefixNote = component.keyPrefix.map { " with prefix “\($0)”" } ?? ""
                throw LocalModelError("Component \(component.role.rawValue) has no matching tensors\(prefixNote).")
            }

            // Validate quantized weight metadata consistency.
            if let quant = component.quantization {
                let packFactor = 32 / quant.bits
                for (name, entry) in allTensors where name.hasSuffix(".weight") && entry.dtype == "U32" {
                    let base = String(name.dropLast(".weight".count))
                    guard let scales = allTensors[base + ".scales"], let biases = allTensors[base + ".biases"] else {
                        throw LocalModelError("Quantized tensor \(name) in \(component.role.rawValue) is missing matching .scales or .biases.")
                    }
                    guard entry.shape.count == 2, scales.shape.count == 2, biases.shape == scales.shape,
                          entry.shape[0] == scales.shape[0],
                          entry.shape[1] * packFactor == scales.shape[1] * quant.groupSize else {
                        throw LocalModelError("Quantized tensor \(name) in \(component.role.rawValue) has incompatible shape \(entry.shape) for \(quant.bits)-bit groupSize \(quant.groupSize).")
                    }
                }
            } else {
                // Unquantized component should not contain packed U32 MLX weights without quantization metadata.
                if let unexpected = allTensors.first(where: { $0.key.hasSuffix(".weight") && $0.value.dtype == "U32" }) {
                    throw LocalModelError("Tensor \(unexpected.key) in \(component.role.rawValue) is packed U32 but no quantization layout was declared.")
                }
            }

            result[component.role] = ValidatedComponent(component: component, tensors: allTensors)
        }

        return result
    }
}

// MARK: Pinned MLX Catalog & Layout Discovery

enum MLXCatalog {
    static let flux1SchnellRepo = "AITRADER/FLUX1-schnell-mlx-4bit"
    static let flux1SchnellRevision = "5c764b9383f2d2d1e9162419d210b8cc056d4e6c"
    static let flux1SchnellVariant = "FLUX.1 schnell · MLX 4-bit"

    static let ltxVideoRepo = "Lightricks/LTX-Video"
    static let ltxVideoRevision = "8984fa25007f376c1a299016d0957a37a2f797bb"
    static let ltxVideoDistilledVariant = "LTX-Video 2B Distilled · MLX"

    /// Exact LTX-Video 0.9.8 2B distilled sigma schedule from checkpoint `__metadata__`.
    static let ltx098DistilledSigmas: [Double] = [1.0, 0.9937, 0.9875, 0.9812, 0.975, 0.9094, 0.725, 0.4219]

    /// Pinned 4-bit T5-XXL encoder + tokenizer files from `AITRADER/FLUX1-schnell-mlx-4bit`,
    /// shared on disk via content-addressed blobs between FLUX.1 schnell and LTX-Video 2B Distilled.
    static let sharedT5MLX4BitFiles: [LocalModelFile] = [
        .init(path: "text_encoder_2/0.safetensors", size: 2_145_878_331,
              sha256: "099b172d66fa0e044efe32c0b603367b5afb41f8f96bba9e1176774d9120e2c5",
              origin: "\(flux1SchnellRepo)@\(flux1SchnellRevision)"),
        .init(path: "text_encoder_2/1.safetensors", size: 533_312_162,
              sha256: "76a18ae5c9fe52a224f5ac3c4208e4ddb57ae94094e72da0dcbc523c1048fe47",
              origin: "\(flux1SchnellRepo)@\(flux1SchnellRevision)"),
        .init(path: "text_encoder_2/model.safetensors.index.json", size: 44_072, sha256: nil,
              origin: "\(flux1SchnellRepo)@\(flux1SchnellRevision)"),
        .init(path: "tokenizer_2/tokenizer.json", size: 2_107_290, sha256: nil,
              origin: "\(flux1SchnellRepo)@\(flux1SchnellRevision)"),
        .init(path: "tokenizer_2/tokenizer_config.json", size: 2_437, sha256: nil,
              origin: "\(flux1SchnellRepo)@\(flux1SchnellRevision)"),
    ]

    /// Matches a repository against registered MLX Wave 1 layouts and returns ready-to-download plans.
    static func plans(for repository: HubRepository) -> [LocalModelPlan] {
        let origin = "\(repository.id)@\(repository.revision)"
        func local(_ entry: HubFile) -> LocalModelFile {
            LocalModelFile(path: entry.path, size: entry.size, sha256: entry.sha256, origin: origin)
        }
        let byPath = Dictionary(repository.files.map { ($0.path, local($0)) }, uniquingKeysWith: { first, _ in first })
        let paths = Set(byPath.keys)
        var plans: [LocalModelPlan] = []

        // 1. FLUX.1 schnell MLX 4-bit / 8-bit layout (mflux sharded layout like AITRADER/FLUX1-schnell-mlx-4bit)
        if let plan = fluxSchnellMLXPlan(repo: repository.id, byPath: byPath, paths: paths) {
            plans.append(plan)
        }

        // 2. LTX-Video 2B Distilled (Lightricks/LTX-Video single-file bf16 checkpoint + shared 4-bit T5-XXL)
        if let plan = ltxVideoDistilledPlan(repo: repository.id, byPath: byPath, paths: paths) {
            plans.append(plan)
        }

        return plans
    }

    private static func fluxSchnellMLXPlan(repo: String, byPath: [String: LocalModelFile], paths: Set<String>) -> LocalModelPlan? {
        // Bind built-in MLX metadata strictly to the verified pinned checkpoint rather than guessing
        // quantization or conv layout from arbitrary repository name substrings. Unpinned repos fall
        // through to ModelMappingAgent, which inspects the actual model card and files.
        guard repo.caseInsensitiveCompare(flux1SchnellRepo) == .orderedSame else { return nil }

        let transformerShards = paths.filter { $0.hasPrefix("transformer/") && $0.hasSuffix(".safetensors") }.sorted()
        let vaeShards = paths.filter { $0.hasPrefix("vae/") && $0.hasSuffix(".safetensors") }.sorted()
        let clipShards = paths.filter { $0.hasPrefix("text_encoder/") && $0.hasSuffix(".safetensors") }.sorted()
        let t5Shards = paths.filter { $0.hasPrefix("text_encoder_2/") && $0.hasSuffix(".safetensors") }.sorted()
        guard !transformerShards.isEmpty, !vaeShards.isEmpty, !clipShards.isEmpty, !t5Shards.isEmpty else { return nil }

        let clipTokenizerFiles = tokenizerFiles(in: "tokenizer", paths: paths)
        let t5TokenizerFiles = tokenizerFiles(in: "tokenizer_2", paths: paths)
        guard !clipTokenizerFiles.isEmpty, !t5TokenizerFiles.isEmpty else { return nil }

        // Verified against AITRADER/FLUX1-schnell-mlx-4bit@5c764b9383f2d2d1e9162419d210b8cc056d4e6c
        // safetensors headers (`mflux_version: 0.16.3`, `quantization_level: 4`, group_size=64):
        // - transformer: 4-bit affine U32+scales+biases linear layers (`time_text_embed.timestep_embedder`,
        //   `ff.linear1/linear2`, bias-free `norm_out.linear`)
        // - vae: MLX-native OHWI BF16 conv2d kernels (`conv_in.conv2d`, `conv_out.conv2d`, `conv_norm_out.norm`)
        //   with 4-bit quantized mid_block attention linear projections (group_size=64)
        // - text_encoder (CLIP-L) & text_encoder_2 (T5-XXL): 4-bit quantized embeddings & linear layers
        let verified4Bit = MLXManifest.Quantization(bits: 4, groupSize: 64)
        let manifest = MLXManifest(
            recipe: .init(architecture: .flux1Schnell, scheduler: "rectified-flow-euler", spatialGrid: 16),
            components: [
                .init(role: .transformer,
                      configFile: paths.contains("transformer/config.json") ? "transformer/config.json" : nil,
                      shardIndex: paths.contains("transformer/model.safetensors.index.json") ? "transformer/model.safetensors.index.json" : nil,
                      weightFiles: transformerShards, precision: "4bit", quantization: verified4Bit),
                .init(role: .vae,
                      configFile: paths.contains("vae/config.json") ? "vae/config.json" : nil,
                      shardIndex: paths.contains("vae/model.safetensors.index.json") ? "vae/model.safetensors.index.json" : nil,
                      weightFiles: vaeShards, precision: "bf16+4bit", quantization: verified4Bit, convLayout: .ohwi),
                .init(role: .clipL,
                      configFile: paths.contains("text_encoder/config.json") ? "text_encoder/config.json" : nil,
                      shardIndex: paths.contains("text_encoder/model.safetensors.index.json") ? "text_encoder/model.safetensors.index.json" : nil,
                      weightFiles: clipShards, precision: "4bit", quantization: verified4Bit),
                .init(role: .t5xxl,
                      configFile: paths.contains("text_encoder_2/config.json") ? "text_encoder_2/config.json" : nil,
                      shardIndex: paths.contains("text_encoder_2/model.safetensors.index.json") ? "text_encoder_2/model.safetensors.index.json" : nil,
                      weightFiles: t5Shards, precision: "4bit", quantization: verified4Bit),
            ],
            tokenizers: [
                .init(role: .clipL, directory: "tokenizer", files: clipTokenizerFiles),
                .init(role: .t5xxl, directory: "tokenizer_2", files: t5TokenizerFiles),
            ]
        )

        let mapping = EngineMapping(
            engine: .mlx,
            components: [],
            preparations: [],
            settings: .init(steps: 4, cfgScale: 1.0, sampler: "euler", referenceStrength: 0.75, refineStrength: 0.65),
            operations: [.textToImage, .referenceImage, .refineFrame],
            inputs: [.referenceImage],
            origin: .builtIn("FLUX.1 schnell MLX 4-bit"),
            mlx: manifest
        )

        let required = manifest.requiredPaths
        let files = required.compactMap { byPath[$0] }
        guard files.count == required.count, mapping.problem(installed: Set(files.map(\.path))) == nil else { return nil }
        return LocalModelPlan(
            name: flux1SchnellVariant,
            files: files,
            mapping: mapping,
            note: "Pre-quantized 4-bit Apple MLX weights. Runs natively on Apple Silicon with zero extra engine downloads."
        )
    }

    private static func ltxVideoDistilledPlan(repo: String, byPath: [String: LocalModelFile], paths: Set<String>) -> LocalModelPlan? {
        guard repo.caseInsensitiveCompare(ltxVideoRepo) == .orderedSame else { return nil }
        let checkpointName = "ltxv-2b-0.9.8-distilled.safetensors"
        guard let checkpoint = byPath[checkpointName] else { return nil }

        let manifest = MLXManifest(
            recipe: .init(
                architecture: .ltxVideoDistilled,
                scheduler: "ltx-distilled-euler",
                sigmas: ltx098DistilledSigmas,
                spatialGrid: 32,
                temporalStep: 8
            ),
            components: [
                .init(role: .transformer, configFile: nil, shardIndex: nil,
                      weightFiles: [checkpointName], precision: "bf16", quantization: nil,
                      keyPrefix: "model.diffusion_model."),
                .init(role: .vae, configFile: nil, shardIndex: nil,
                      weightFiles: [checkpointName], precision: "bf16", quantization: nil,
                      keyPrefix: "vae.", convLayout: .oihw),
                .init(role: .t5xxl, configFile: nil,
                      shardIndex: "text_encoder_2/model.safetensors.index.json",
                      weightFiles: ["text_encoder_2/0.safetensors", "text_encoder_2/1.safetensors"],
                      precision: "4bit", quantization: .init(bits: 4, groupSize: 64)),
            ],
            tokenizers: [
                .init(role: .t5xxl, directory: "tokenizer_2",
                      files: ["tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json"]),
            ]
        )

        let mapping = EngineMapping(
            engine: .mlx,
            components: [],
            preparations: [],
            settings: .init(steps: ltx098DistilledSigmas.count, cfgScale: 1.0, sampler: "euler", fps: 24, frameStep: 8),
            operations: [.video],
            inputs: [.startFrame],
            origin: .builtIn("LTX-Video 2B Distilled MLX"),
            mlx: manifest
        )

        let files = [checkpoint] + sharedT5MLX4BitFiles
        guard mapping.problem(installed: Set(files.map(\.path))) == nil else { return nil }
        return LocalModelPlan(
            name: ltxVideoDistilledVariant,
            files: files,
            mapping: mapping,
            note: "Text or first frame to silent MP4 video on Apple MLX. Shares the 4-bit T5-XXL text encoder with FLUX.1 schnell."
        )
    }

    private static let allowedTokenizerBasenames: Set<String> = [
        "tokenizer.json", "tokenizer_config.json", "vocab.json", "merges.txt",
        "spiece.model", "added_tokens.json", "special_tokens_map.json",
    ]

    private static func tokenizerFiles(in directory: String, paths: Set<String>) -> [String] {
        let prefix = directory + "/"
        let found = paths.filter { path in
            guard path.hasPrefix(prefix) else { return false }
            let name = String(path.dropFirst(prefix.count))
            return !name.contains("/") && allowedTokenizerBasenames.contains(name)
        }.sorted()
        let basenames = Set(found.map { ($0 as NSString).lastPathComponent })
        guard basenames.contains("tokenizer_config.json"),
              basenames.contains("tokenizer.json") || basenames.contains("vocab.json") || basenames.contains("spiece.model") else {
            return []
        }
        return found
    }
}
