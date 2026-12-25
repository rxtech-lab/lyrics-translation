import CryptoKit
import Foundation

/// The kinds of work a model is listed under in Settings → Models.
enum LocalModelGroup: String, Codable, CaseIterable, Identifiable, Sendable {
    case image, video, lipSync, upscaling
    var id: Self { self }
    var title: String {
        switch self {
        case .image: "Image Generation"
        case .video: "Video Generation"
        case .lipSync: "Lip Sync"
        case .upscaling: "Upscaling"
        }
    }
    var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .lipSync: "mouth"
        case .upscaling: "arrow.up.left.and.arrow.down.right"
        }
    }

    /// Hugging Face pipeline tags that belong to each group.
    static func from(pipelineTag: String?, tags: [String] = []) -> LocalModelGroup? {
        switch pipelineTag {
        case "text-to-image", "image-to-image": .image
        case "text-to-video", "image-to-video": .video
        default:
            if tags.contains("text-to-video") || tags.contains("image-to-video") { .video }
            else if tags.contains("text-to-image") || tags.contains("image-to-image") { .image }
            else { nil }
        }
    }
}

/// Generation operations whose readiness is tracked separately.
enum MediaOperation: String, Codable, CaseIterable, Identifiable, Sendable {
    case textToImage, referenceImage, refineFrame, video
    var id: Self { self }
    var title: String {
        switch self {
        case .textToImage: "Text to image"
        case .referenceImage: "Reference-guided image"
        case .refineFrame: "Frame refinement"
        case .video: "Video generation"
        }
    }
    /// The short reason shown when a model cannot run this operation.
    var inability: String {
        switch self {
        case .textToImage: "Cannot generate images"
        case .referenceImage: "Cannot use reference pictures"
        case .refineFrame: "Cannot refine frames"
        case .video: "Cannot generate video"
        }
    }
    var group: LocalModelGroup { self == .video ? .video : .image }
}

/// Inputs a job sends to its model, beyond the text prompt.
enum MediaInput: String, Codable, CaseIterable, Sendable {
    /// One or more pictures that guide a new image.
    case referenceImage
    /// The picture a clip must start from.
    case startFrame
}

/// A model on this Mac: a repository at a fixed commit and the files of one variant.
struct LocalModelRef: Codable, Hashable, Sendable {
    var repo: String
    var revision: String
    var variant: String

    var id: String { "\(repo)@\(revision)#\(variant)" }
    var shortRevision: String { String(revision.prefix(7)) }
    var digest: String { SHA256.hash(data: Data(id.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined() }

    var externalMLXPackage: ExternalMLXPackage? {
        guard let package = ExternalMLXPackage.match(repo: repo, revision: revision), package.title == variant else { return nil }
        return package
    }
}

/// Where a model's files are on disk. Files are stored once by content, so two models that share one use one copy.
struct LocalModelFile: Codable, Hashable, Sendable {
    var path: String
    var size: Int64?
    var sha256: String?
    /// `repo@revision` identifies the download source and keys files without an LFS digest.
    var origin = ""

    func downloadSource(fallback ref: LocalModelRef) -> (repo: String, revision: String) {
        let parts = origin.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return (ref.repo, ref.revision) }
        return (String(parts[0]), String(parts[1]))
    }
    /// The stored file's name: the LFS digest, or the repository revision and path for small Git files.
    /// The checksum, or the size when the Hub publishes none.
    var integrityKey: String { sha256 ?? "size:\(size ?? -1)" }

    var blob: String {
        if let sha256 { return sha256 }
        return "git-" + SHA256.hash(data: Data((origin + "/" + path).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Deduplicates files that point to the same content-addressed blob so shared LFS digests are counted once.
    static func uniqueByBlob(_ files: [LocalModelFile]) -> [LocalModelFile] {
        var seen: [String: Int] = [:]
        var result: [LocalModelFile] = []
        for file in files {
            if let index = seen[file.blob] {
                if result[index].size == nil, file.size != nil { result[index] = file }
            } else {
                seen[file.blob] = result.count
                result.append(file)
            }
        }
        return result
    }
}

/// The result of the last offline check of one operation.
struct OperationReadiness: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case ready, failed, cancelled }
    var state: State
    /// Model revision, engine version and mapping the check ran with. A change makes the result stale.
    var key: String
    var reason: String?
    var checked = Date()
    var seconds: Double?
    var peakMemory: UInt64?
    var macOS = ProcessInfo.processInfo.operatingSystemVersionString
}

/// The result of the last offline verification check of an external MLX package.
struct ExternalMLXCheckResult: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case passed, failed, cancelled }

    struct RuntimeStatus: Codable, Equatable, Sendable {
        var name: String
        var installed: Bool
        var location: String?
    }

    struct SampleResult: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable { case passed, failed, skipped }
        enum Kind: String, Codable, Sendable { case video, image }

        var state: State
        var kind: Kind
        var outputPath: String?
        var width: Int?
        var height: Int?
        var frameCount: Int?
        var fps: Double?
        var hasAudio: Bool?
        var seconds: Double?
        var reason: String?
    }

    var state: State
    /// Model revision, checker version, variant and verified file identities. A change makes the result stale.
    var key: String
    var reason: String?
    var checked = Date()
    var seconds: Double?
    var fileCount: Int = 0
    var shardCount: Int = 0
    var tensorCount: Int = 0
    var quantizedTensorCount: Int = 0
    var quantizationSummary: String?
    var configFiles: [String] = []
    var runtime: RuntimeStatus?
    var sample: SampleResult? = nil
    var macOS = ProcessInfo.processInfo.operatingSystemVersionString
}

struct LocalModelRecord: Codable, Identifiable, Equatable, Sendable {
    var ref: LocalModelRef
    var group: LocalModelGroup
    var title: String
    var pipelineTag: String?
    var gated: Bool
    var files: [LocalModelFile]
    var hasCard: Bool
    var added = Date()
    var installed: Bool = false
    var mapping: EngineMapping?
    var readiness: [MediaOperation: OperationReadiness] = [:]
    /// Why the last download stopped, kept so Models can show it with Retry.
    var downloadProblem: String?
    /// Set when files that were verified changed or disappeared. Readiness is cleared until the files are repaired and checked again.
    var integrityProblem: String?
    /// Why the agent could not find a mapping, shown until it is mapped again.
    var mappingBlocker: String?
    var hubLibraryName: String? = nil
    var externalMLXCheck: ExternalMLXCheckResult? = nil

    var id: String { ref.id }
    var source: URL { HuggingFaceHub.base.appending(path: "\(ref.repo)/tree/\(ref.revision)") }
    var downloadBytes: Int64 { LocalModelFile.uniqueByBlob(files).reduce(0) { $0 + ($1.size ?? 0) } }
    var hasUnknownSizes: Bool { files.contains { $0.size == nil } }
    /// Display name, e.g. "FLUX.1-schnell".
    var name: String { title }

    var acceptsVideoStartFrame: Bool {
        if let package = ref.externalMLXPackage { return package.supportsStudioVideo && package.acceptsImageInput }
        return mapping?.inputs.contains(.startFrame) == true
    }

    var videoFrameRate: Int {
        ref.externalMLXPackage?.supportsStudioVideo == true ? 24 : (mapping?.settings.fps ?? 16)
    }
}

/// A variant of a repository: the files one engine configuration needs.
struct LocalModelPlan: Identifiable, Hashable, Sendable {
    var name: String
    var files: [LocalModelFile]
    var mapping: EngineMapping?
    var note: String?
    var id: String { name }
    var bytes: Int64 { LocalModelFile.uniqueByBlob(files).reduce(0) { $0 + ($1.size ?? 0) } }
}

/// Pinned MLX weights that the library can manage for another generation runtime.
struct ExternalMLXPackage: Identifiable, Hashable, Sendable {
    struct RuntimeInstallSpec: Hashable, Sendable {
        enum Method: Hashable, Sendable {
            /// Downloads a GitHub repository archive, creates an isolated Python virtual environment,
            /// installs its requirements, and writes an executable CLI wrapper.
            case githubPythonRepo(
                archiveURL: URL,
                requirementsFile: String,
                entrypointScript: String,
                wrapperName: String,
                additionalRequirements: [String],
                verifyScript: String
            )
            /// Creates an isolated Python virtual environment and installs a package from PyPI.
            case pythonPackage(
                packageName: String,
                executableNames: [String],
                verifyImport: String
            )
            /// Downloads a pinned macOS `.app` release archive, verifies its SHA-256, and extracts it.
            case macOSAppArchive(
                archiveURL: URL,
                version: String,
                sha256: String,
                archiveBytes: Int64,
                appName: String
            )

            var label: String {
                switch self {
                case .githubPythonRepo: "Isolated Python environment (GitHub + MLX)"
                case .pythonPackage: "Isolated Python package (PyPI)"
                case .macOSAppArchive(_, let version, _, let bytes, _):
                    "macOS app archive (\(version) · \(LocalModelLibrary.size(bytes)) · SHA-256 verified)"
                }
            }
        }

        let id: String
        let displayName: String
        let sourceURL: URL
        let sourceLabel: String
        let licenseName: String
        let licenseURL: URL
        let summary: String
        let method: Method
    }

    let repo: String
    let revision: String
    let title: String
    let group: LocalModelGroup
    let runtime: String
    var directory: String? = nil
    var additionalFiles: String? = nil
    var acceptsImageInput = true
    struct Checkpoint: Hashable, Sendable {
        let directory: String
        let files: [LocalModelFile]

        // The upstream FL2VA data files used alongside PipeNetwork’s quantized transformer.
        static let miniMaxH3: Self = {
            let origin = "MiniMaxAI/MiniMax-H3@12253298adb81e36757eabebb81d2ba1c0cc70cc"
            func file(_ path: String, _ size: Int64, _ sha256: String? = nil) -> LocalModelFile {
                .init(path: "FL2VA/" + path, size: size, sha256: sha256, origin: origin)
            }
            return Self(directory: "FL2VA", files: [
                file("audio_vae/config.json", 1_973),
                file("audio_vae/config.yaml", 91),
                file("audio_vae/metadata.json", 440),
                file("audio_vae/model.safetensors", 605_429_308,
                     "37dddc2f3e6d5d5139d823d5ea283bbf304dadcb885b1ccda818aa13dade5ea2"),
                file("model_index.json", 719),
                file("processor/chat_template.json", 5_499),
                file("processor/merges.txt", 1_671_839),
                file("processor/preprocessor_config.json", 390),
                file("processor/tokenizer.json", 7_032_403),
                file("processor/tokenizer_config.json", 11_003),
                file("processor/video_preprocessor_config.json", 385),
                file("processor/vocab.json", 2_776_833),
                file("text_encoder/chat_template.json", 5_499),
                file("text_encoder/config.json", 1_474),
                file("text_encoder/merges.txt", 1_671_839),
                file("text_encoder/model-00001-of-00014.safetensors", 4_932_328_944,
                     "6b9dfbc930e505402ae9d7e5091a9d7d656cda5f34614f01cfe70bfb0cca27cb"),
                file("text_encoder/model-00002-of-00014.safetensors", 4_875_990_528,
                     "d8bb44b4ff303fe76fe9e894022fb3dc71b15a2e716592790fe0e3c3e60478fa"),
                file("text_encoder/model-00003-of-00014.safetensors", 4_875_990_552,
                     "54f22e8b3168f8dc962fac0d313607ebf52a12b433d4cf3098a0d82d9f042940"),
                file("text_encoder/model-00004-of-00014.safetensors", 4_875_990_584,
                     "ad09c74d3c13ee29b5d0d84548fd8a3424a651564eaccd519946c296e59c557f"),
                file("text_encoder/model-00005-of-00014.safetensors", 4_875_990_584,
                     "fc993c8a0e2a5b0570f383e1a95dc3a1281d1b224b6f3ee908f4827941e1dfc2"),
                file("text_encoder/model-00006-of-00014.safetensors", 4_875_990_584,
                     "82f05620d1f718a90c362b221d6a184ff1a0f53301d706882d3df49695fa1974"),
                file("text_encoder/model-00007-of-00014.safetensors", 4_875_990_584,
                     "fb91da8cb01ff4de3eef0eab1c3e769a734b3a1aafc61734068638a0d6c86934"),
                file("text_encoder/model-00008-of-00014.safetensors", 4_875_990_584,
                     "431ca56535c8781944ce3801f5eb61c45531e853ecc5846d936ebaf4761b764f"),
                file("text_encoder/model-00009-of-00014.safetensors", 4_875_990_584,
                     "3825e3f4302f4d2f7d76aa7430d2ce0864fde6b9e540a5806bf0d8e38e4d9f47"),
                file("text_encoder/model-00010-of-00014.safetensors", 4_875_990_584,
                     "aded5a4d1d5e22dbd8b6f79266b6eb88c840411b09527c53917a1419ace22e2f"),
                file("text_encoder/model-00011-of-00014.safetensors", 4_875_990_584,
                     "3820ffe8d8d6477f6fe8d614ef3c87abb264ee39accebf43a1507b970d80946f"),
                file("text_encoder/model-00012-of-00014.safetensors", 4_875_990_584,
                     "05ad2d08ce71963121c9b03f1d9ec5d7641052f4b23c6c12b80d71065eb8e98e"),
                file("text_encoder/model-00013-of-00014.safetensors", 4_875_990_584,
                     "b64f2289871261fdd1abbd3b78bcd66011b341de3dc8eeb2ed1a473ee7c8d95c"),
                file("text_encoder/model-00014-of-00014.safetensors", 3_270_697_008,
                     "e45b6c9998c77ee5a6577f9f47bc76416c1d4d387169e50c4c9d3134ea51b13b"),
                file("text_encoder/model.safetensors.index.json", 97_831),
                file("text_encoder/preprocessor_config.json", 390),
                file("text_encoder/tokenizer.json", 7_032_403),
                file("text_encoder/tokenizer_config.json", 11_003),
                file("text_encoder/video_preprocessor_config.json", 385),
                file("text_encoder/vocab.json", 2_776_833),
                file("tokenizer/merges.txt", 1_671_839),
                file("tokenizer/tokenizer.json", 7_032_403),
                file("tokenizer/tokenizer_config.json", 11_003),
                file("tokenizer/vocab.json", 2_776_833),
                file("video_vae/config.json", 1_807),
                file("video_vae/source/config.json", 1_164),
                file("video_vae/source/model.safetensors", 10_415_548_320,
                     "5f0c2e161d895a9fee7645ca32d4a7e3a22b90cacfcbeba62ec999cdbbefe0d3"),
            ])
        }()
    }

    var runtimeBinaries: [String] = []
    var runtimeAppName: String? = nil
    var runtimeInstall: RuntimeInstallSpec? = nil
    var checkpoint: Checkpoint? = nil

    var sampleKind: ExternalMLXCheckResult.SampleResult.Kind {
        group == .video ? .video : .image
    }

    var supportsStudioVideo: Bool { runtime == "minimax-h3-mlx" && checkpoint != nil }

    var id: String { "\(repo)@\(revision)" }

    static let catalog: [Self] = [
        .init(repo: "nativ-community/MiniMax-H3-Image-4bit", revision: "d2e36369b1ea5cfeb90bde50592a509250052172",
              title: "MiniMax H3 Image · MLX 4-bit", group: .image, runtime: "mlx-vlm",
              runtimeBinaries: ["mlx_vlm", "mlx-vlm", "mlx_vlm.generate"],
              runtimeInstall: .init(
                id: "mlx-vlm",
                displayName: "mlx-vlm",
                sourceURL: URL(string: "https://github.com/Neywa-Labs/mlx-vlm")!,
                sourceLabel: "github.com/Neywa-Labs/mlx-vlm",
                licenseName: "MIT",
                licenseURL: URL(string: "https://github.com/Neywa-Labs/mlx-vlm/blob/main/LICENSE")!,
                summary: "Installs mlx-vlm inside an isolated Python virtual environment managed by LyricStudio without modifying your system Python.",
                method: .pythonPackage(
                    packageName: "mlx-vlm",
                    executableNames: ["mlx_vlm.generate", "mlx_vlm", "mlx-vlm"],
                    verifyImport: "mlx_vlm"
                )
              )),
        .init(repo: "moonbox-dev/Qwen-Image-2.1-Turbo-MLX", revision: "28a0024715d7b16f6fcf43a827e77e06a18ddbbe",
              title: "Qwen Image 2.1 Turbo · MLX 8-bit", group: .image, runtime: "mflux", directory: "8bit",
              runtimeBinaries: ["mflux-generate-qwen", "mflux-generate", "mflux"],
              runtimeInstall: .init(
                id: "mflux",
                displayName: "mflux",
                sourceURL: URL(string: "https://github.com/mflux-community/mflux")!,
                sourceLabel: "github.com/mflux-community/mflux",
                licenseName: "MIT",
                licenseURL: URL(string: "https://github.com/mflux-community/mflux/blob/main/LICENSE")!,
                summary: "Installs mflux inside an isolated Python virtual environment managed by LyricStudio without modifying your system Python.",
                method: .pythonPackage(
                    packageName: "mflux",
                    executableNames: ["mflux-generate-qwen", "mflux-generate", "mflux"],
                    verifyImport: "mflux"
                )
              )),
        .init(repo: "pipenetwork/MiniMax-H3-MLX-4bit", revision: "95a0e7d97f23f8b0029afea9411f13535262d935",
              title: "MiniMax H3 Video · MLX 4-bit", group: .video, runtime: "minimax-h3-mlx",
              additionalFiles: "Includes the FL2VA text encoder, tokenizer, processor, and both audio and video VAEs.",
              runtimeBinaries: ["minimax-h3-mlx"],
              runtimeInstall: .init(
                id: "minimax-h3-mlx",
                displayName: "minimax-h3-mlx",
                sourceURL: URL(string: "https://github.com/PipeNetwork/minimax-h3-mlx")!,
                sourceLabel: "github.com/PipeNetwork/minimax-h3-mlx",
                licenseName: "Apache-2.0",
                licenseURL: URL(string: "https://github.com/PipeNetwork/minimax-h3-mlx/blob/main/LICENSE")!,
                summary: "Downloads PipeNetwork/minimax-h3-mlx, creates an isolated Python virtual environment with MLX dependencies, and installs a local minimax-h3-mlx CLI launcher.",
                method: .githubPythonRepo(
                    archiveURL: URL(string: "https://github.com/PipeNetwork/minimax-h3-mlx/archive/refs/heads/main.zip")!,
                    requirementsFile: "requirements.txt",
                    entrypointScript: "scripts/generate.py",
                    wrapperName: "minimax-h3-mlx",
                    additionalRequirements: ["mlx-vlm==0.6.13", "torch>=2.6", "torchvision"],
                    verifyScript: #"""
                    from pathlib import Path
                    source = Path("minimax_h3_mlx/text_encoder.py")
                    original = source.read_text()
                    encoder = original

                    # Convert the vision projection from PyTorch's channels-first weight layout.
                    load_line = "                buckets[bucket][path] = tensor.astype(dtype)"
                    if 'path == "patch_embed.proj.weight"' not in encoder:
                        encoder = encoder.replace(load_line, (
                            '                if bucket == "vision" and path == "patch_embed.proj.weight" and tensor.shape[1] == 3:\n'
                            '                    tensor = tensor.transpose(0, 2, 3, 4, 1)\n' + load_line
                        ), 1)

                    # Place the compact vision embeddings at their actual token positions.
                    broadcast = "            inputs_embeds = mx.where(image_mask[..., None], hidden.astype(inputs_embeds.dtype)[None], inputs_embeds)"
                    encoder = encoder.replace(broadcast, (
                        "            positions = mx.array(np.flatnonzero(np.asarray(image_mask[0])).astype(np.int32))\n"
                        "            vision_rows = hidden.reshape(-1, inputs_embeds.shape[-1]).astype(inputs_embeds.dtype)\n"
                        "            inputs_embeds = inputs_embeds.at[0, positions].add(vision_rows - inputs_embeds[0, positions])"
                    ), 1)
                    if encoder != original:
                        compile(encoder, str(source), "exec")
                        updated = source.with_suffix(".patched")
                        updated.write_text(encoder)
                        updated.replace(source)

                    import mlx.core, minimax_h3_mlx
                    from mlx_vlm.models.qwen3_vl.config import ModelConfig, TextConfig, VisionConfig
                    from mlx_vlm.models.qwen3_vl.language import LanguageModel, Qwen3VLModel
                    from mlx_vlm.models.qwen3_vl.vision import VisionModel
                    from transformers import AutoProcessor, AutoTokenizer
                    import torch, torchvision
                    """#
                )
              ),
              checkpoint: .miniMaxH3),
        .init(repo: "SarthakRawool/Wan2.1-T2V-1.3B-MLX-8bit-LowMem", revision: "a3029232d32ac0ed6ac5f7b2c7bf7b30df0adbdc",
              title: "Wan 2.1 1.3B · MLX 8-bit", group: .video, runtime: "Shuttrr", acceptsImageInput: false,
              runtimeBinaries: ["shuttrr", "Shuttrr"], runtimeAppName: "Shuttrr.app",
              runtimeInstall: .init(
                id: "shuttrr",
                displayName: "Shuttrr",
                sourceURL: URL(string: "https://github.com/sarthakrawool/shuttrr/releases/tag/v0.4.3")!,
                sourceLabel: "github.com/sarthakrawool/shuttrr",
                licenseName: "MIT",
                licenseURL: URL(string: "https://github.com/sarthakrawool/shuttrr/blob/main/LICENSE")!,
                summary: "Downloads the pinned Shuttrr v0.4.3 macOS release, verifies its SHA-256 checksum, and installs Shuttrr.app into LyricStudio's managed runtimes folder.",
                method: .macOSAppArchive(
                    archiveURL: URL(string: "https://github.com/sarthakrawool/shuttrr/releases/download/v0.4.3/Shuttrr.zip")!,
                    version: "v0.4.3",
                    sha256: "29ef83dabf7b27de7493dfef1d8f8fb27acd184d1e53dfc0b32e9c6df5d70a35",
                    archiveBytes: 5_879_983,
                    appName: "Shuttrr.app"
                )
              )),
    ]

    static func match(repo: String, revision: String) -> Self? {
        catalog.first { $0.repo.caseInsensitiveCompare(repo) == .orderedSame && $0.revision == revision }
    }

    func plan(files: [LocalModelFile]) -> LocalModelPlan? {
        let selected = files.filter { file in
            guard file.path != ".gitattributes", MLXManifestValidator.isSafeRelativePath(file.path) else { return false }
            guard let directory else { return true }
            return file.path.hasPrefix(directory + "/") || !file.path.contains("/")
        }
        guard selected.contains(where: { $0.path.hasSuffix(".safetensors") }) else { return nil }
        return LocalModelPlan(name: title, files: selected + (checkpoint?.files ?? []))
    }
}

enum LocalModelPlanner {
    static let documentation: Set<String> = ["md", "txt", "png", "jpg", "jpeg", "gif", "webp", "mp4", "pdf", "ds_store"]
    static let weights: Set<String> = ["safetensors", "gguf", "pth", "ckpt", "bin", "pt"]
    static let miniMaxH3Repository = "MiniMaxAI/MiniMax-H3"
    static let miniMaxH3GGUFRepository = "leejet/MiniMax-H3-GGUF"
    static let miniMaxH3Variant = "MiniMax H3 FL2VA · Q4_K_M"

    // These companion files come from the pinned sd-cli release's MiniMax H3 setup guide.
    private static let miniMaxH3Companions: [(EngineMapping.Flag, LocalModelFile)] = [
        (.llm, .init(path: "text_encoders/p-h3-image_text_encoder_int8_convrot.safetensors", size: 5_120_870_504,
                     sha256: "fb42c9ff0597e61729475d0b48b69b591ffe06d0b442a79dde22b14fadbe1c0f",
                     origin: "PrunaAI/P-Image-OSS-Comfy@177745a635feb2f0adf3db3693297cb63fea3dda")),
        (.vae, .init(path: "vae/minimax_h3_sol_vae_int8_convrot.safetensors", size: 1_988_306_504,
                     sha256: "a742069ba173bc3aba64cf8d8289d073e0818f2753f2fc2768f0342645089682",
                     origin: "Comfy-Org/MiniMax-H3@4b53a35191437de05370da548e59aeabe2a5a09a")),
        (.audioVAE, .init(path: "vae/minimax_h3_audio_vae_fp32.safetensors", size: 605_254_808,
                          sha256: "8e505d95dd1561d47abd43d4238fd40d9bb1ae9e147ed0a4cba778d76ae4db48",
                          origin: "Comfy-Org/MiniMax-H3@4b53a35191437de05370da548e59aeabe2a5a09a")),
    ]

    /// The original Diffusers release is distinct from the standalone weights documented for sd-cli.
    static func isOriginalMiniMaxH3Checkpoint(repo: String, files: [LocalModelFile]) -> Bool {
        guard repo.caseInsensitiveCompare(miniMaxH3Repository) == .orderedSame else { return false }
        let transformerFolders = ["transformer/", "transformer_ref/", "FL2VA/transformer/", "Ref2VA/transformer/"]
        return files.contains { file in
            file.path.hasSuffix(".safetensors") && transformerFolders.contains { file.path.hasPrefix($0) }
        }
    }

    /// Variants a repository offers. Built-in mappings come first, then one per standalone weight file, then the whole repository.
    static func variants(of repository: HubRepository) -> [LocalModelPlan] {
        let origin = "\(repository.id)@\(repository.revision)"
        func local(_ entry: HubFile) -> LocalModelFile { LocalModelFile(path: entry.path, size: entry.size, sha256: entry.sha256, origin: origin) }
        func file(_ path: String) -> LocalModelFile? { repository.files.first { $0.path == path }.map(local) }
        if let package = ExternalMLXPackage.match(repo: repository.id, revision: repository.revision) {
            return package.plan(files: repository.files.map(local)).map { [$0] } ?? []
        }
        var plans: [LocalModelPlan] = MLXCatalog.plans(for: repository)
        if repository.id.caseInsensitiveCompare(miniMaxH3GGUFRepository) == .orderedSame,
           let transformer = file("minimax_h3_fl2va_pruned-Q4_K_M.gguf"), transformer.sha256 != nil {
            let components = [EngineMapping.Component(flag: .diffusionModel, file: transformer.path)]
                + miniMaxH3Companions.map { .init(flag: $0.0, file: $0.1.path) }
            // The bundled 4B encoder hits a Metal crash with the pinned engine. Run only the encoder on CPU.
            let mapping = EngineMapping(components: components,
                                        settings: .init(steps: 20, cfgScale: 1, fps: 24, clipOnCPU: true, offloadToCPU: true),
                                        operations: [.video], inputs: [.startFrame], origin: .builtIn("MiniMax H3 FL2VA"),
                                        videoFormat: .miniMaxH3)
            plans.append(LocalModelPlan(name: miniMaxH3Variant, files: [transformer] + miniMaxH3Companions.map { $0.1 },
                                        mapping: mapping, note: "Text or first frame to video with audio. Includes the text encoder and both VAEs."))
        }
        for known in EngineMapping.builtIn(for: repository) {
            let files = known.requiredPaths.compactMap(file)
            if files.count == known.requiredPaths.count {
                plans.append(LocalModelPlan(name: known.variantName, files: files, mapping: known.mapping, note: known.note))
            }
        }
        // MiniMax publishes two independent checkpoints. Each task family uses the root index and its own directory.
        if repository.id.caseInsensitiveCompare(miniMaxH3Repository) == .orderedSame, let index = file("model_index.json") {
            for family in ["FL2VA", "Ref2VA"] {
                let entries = repository.files.filter { $0.path.hasPrefix(family + "/") }
                if entries.contains(where: { $0.path == family + "/model_index.json" }),
                   entries.contains(where: { $0.path.hasSuffix(".safetensors") }) {
                    plans.append(LocalModelPlan(name: family, files: [index] + entries.map(local),
                                                note: "MiniMax H3 " + family + " checkpoint."))
                }
            }
        }
        let preservedTokenizerFiles: Set<String> = ["merges.txt", "vocab.txt"]
        let relevant = repository.files.filter { entry in
            let name = (entry.path as NSString).lastPathComponent.lowercased()
            let ext = (entry.path as NSString).pathExtension.lowercased()
            let keepTokenizer = preservedTokenizerFiles.contains(name)
            return (keepTokenizer || !documentation.contains(ext)) && !entry.path.hasPrefix(".") && !entry.path.contains("/.")
                && !name.hasPrefix(".")
        }
        let rootHasShardIndex = relevant.contains { !$0.path.contains("/") && $0.path.lowercased().hasSuffix(".index.json") }
        let standalone = relevant.filter { entry in
            guard !entry.path.contains("/") else { return false }
            let ext = (entry.path as NSString).pathExtension.lowercased()
            guard ["gguf", "safetensors"].contains(ext) else { return false }
            // Exclude sharded weights (`model-00001-of-00004.safetensors` or numbered shards next to an index) from standalone variants.
            if entry.path.wholeMatch(of: #/.+-\d+-of-\d+\.(?:safetensors|gguf)/#) != nil { return false }
            if rootHasShardIndex, entry.path.wholeMatch(of: #/\d+\.safetensors/#) != nil { return false }
            return true
        }
        // Several root weights usually mean quantizations of the same model.
        if standalone.count > 1 {
            let support = relevant.filter { !weights.contains(($0.path as NSString).pathExtension.lowercased()) }
            for weight in standalone where !plans.contains(where: { $0.name == weight.path }) {
                let files = ([weight] + support).map(local)
                plans.append(LocalModelPlan(name: weight.path, files: files))
            }
        }
        let all = relevant.map(local)
        if !all.isEmpty, !plans.contains(where: { Set($0.files) == Set(all) }) {
            plans.append(LocalModelPlan(name: "Full repository", files: all, note: "Every model file in the repository."))
        }
        return plans
    }
}

/// Samples newly transferred bytes, excluding the initial offset of a resumed file.
struct TransferRate {
    private var sample: (bytes: Int64, time: ContinuousClock.Instant)?
    private var previous: (bytes: Int64, time: ContinuousClock.Instant)?
    private(set) var bytesPerSecond: Int64?

    @discardableResult
    mutating func record(_ bytes: Int64, at time: ContinuousClock.Instant = .now) -> Bool {
        if let previous, time < previous.time { return false }
        defer { previous = (bytes, time) }
        guard let sample, let previous, bytes >= previous.bytes else {
            self.sample = (bytes, time)
            bytesPerSecond = nil
            return true
        }
        let elapsed = sample.time.duration(to: time)
        guard elapsed >= .milliseconds(500) else { return true }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        bytesPerSecond = Int64(Double(bytes - sample.bytes) / seconds)
        self.sample = (bytes, time)
        return true
    }
}

struct ModelFileVerification: Equatable, Sendable {
    var checked: Int64 = 0
    let total: Int64?

    init(total: Int64?) { self.total = total }

    init(_ url: URL) {
        total = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }
}

/// Models on this Mac: what is installed, what is downloading, and which operations are ready.
@MainActor @Observable final class LocalModelLibrary {
    static let shared = LocalModelLibrary()
    nonisolated static let root = SharedModelStorage.directory("LyricStudio", legacy: URL.applicationSupportDirectory.appending(path: "LyricStudio/Models"))

    enum Activity: Equatable {
        case downloading(file: String, received: Int64, total: Int64?, bytesPerSecond: Int64? = nil)
        case verifying(file: String, ModelFileVerification)
        case preparing(String)
        case checking(MediaOperation, String)
        case checkingPackage(String)
        case mapping(String)
    }

    private(set) var records: [LocalModelRecord] = []
    private(set) var activity: [String: Activity] = [:]
    /// Models whose removal waits for running jobs to release their files.
    private(set) var pendingRemoval: Set<String> = []
    private(set) var availableBytes: Int64?
    private(set) var blobBytes: [String: Int64] = [:]
    private(set) var partialBlobBytes: [String: Int64] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// One writer per shared file: models that need the same blob wait on the same transfer.
    private struct BlobWaiter {
        let continuation: CheckedContinuation<Void, Error>
        let path: String
        let base: Int64
        let total: Int64?
    }

    private struct BlobJob {
        var file: LocalModelFile
        var url: URL
        var repo: String
        var task: Task<Void, Never>?
        var waiters: [String: BlobWaiter] = [:]
        var generation = UUID()
        var cancelling = false
        var verification: ModelFileVerification?
        var rate = TransferRate()
    }
    @ObservationIgnored private var blobJobs: [String: BlobJob] = [:]
    /// Downloads one file to a partial path; replaced in tests.
    @ObservationIgnored var fetcher: @Sendable (URL, String, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void = { url, repo, destination, progress in
        try await HubDownload.fetch(url, repo: repo, to: destination, progress: progress)
    }
    /// Free space on the volume that holds the models; replaced in tests.
    @ObservationIgnored var spaceProvider: () -> Int64? = {
        (try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
    /// Detects whether an external MLX runtime is installed on this Mac; replaced in tests.
    @ObservationIgnored var runtimeDetector: @Sendable (ExternalMLXPackage) async -> ExternalMLXCheckResult.RuntimeStatus = { package in
        await ExternalMLXPackageCheck.detectRuntime(for: package)
    }
    /// Generates and verifies a sample video/image for an external MLX package; replaced in tests.
    @ObservationIgnored var sampleGenerator: ExternalMLXPackageCheck.SampleGenerator = { request, status in
        try await ExternalMLXPackageCheck.generateSample(request, status: status)
    }
    @ObservationIgnored private var users: [String: Int] = [:]
    @ObservationIgnored let storage: URL
    @ObservationIgnored private var lastCards: [String: String] = [:]

    init(root: URL = LocalModelLibrary.root) {
        storage = root
        load()
    }

    var blobs: URL { storage.appending(path: "blobs") }
    var prepared: URL { storage.appending(path: "prepared") }
    var samples: URL { storage.appending(path: "samples") }
    private var index: URL { storage.appending(path: "library.json") }
    private var cards: URL { storage.appending(path: "cards") }

    func record(_ ref: LocalModelRef) -> LocalModelRecord? { records.first { $0.ref == ref } }
    func record(id: String) -> LocalModelRecord? { records.first { $0.id == id } }

    /// Both prompt-only and first-frame jobs use this same quantized video package.
    var miniMaxH3Package: LocalModelRecord? {
        let matches = records.filter {
            $0.ref.repo.caseInsensitiveCompare(LocalModelPlanner.miniMaxH3GGUFRepository) == .orderedSame
                && $0.ref.variant == LocalModelPlanner.miniMaxH3Variant && !pendingRemoval.contains($0.id)
        }
        return matches.filter(\.installed).max { $0.added < $1.added } ?? matches.max { $0.added < $1.added }
    }
    func isBusy(_ id: String) -> Bool { activity[id] != nil }
    func isInUse(_ id: String) -> Bool { users[id, default: 0] > 0 }

    // MARK: Persistence

    private func load() {
        records = (try? Data(contentsOf: index)).flatMap { try? JSONDecoder().decode([LocalModelRecord].self, from: $0) } ?? []
        var migrated = false
        for i in records.indices {
            if let checkpoint = records[i].ref.externalMLXPackage?.checkpoint {
                let paths = Set(records[i].files.map(\.path))
                let missing = checkpoint.files.filter { !paths.contains($0.path) }
                if !missing.isEmpty {
                    records[i].files += missing
                    records[i].installed = false
                    records[i].externalMLXCheck = nil
                    records[i].readiness.removeAll()
                    migrated = true
                }
            }
            if records[i].mapping == nil, records[i].group == .image,
               let known = EngineMapping.miniMaxH3Image(repo: records[i].ref.repo, paths: Set(records[i].files.map(\.path))) {
                records[i].mapping = known.mapping
                records[i].mappingBlocker = nil
                records[i].readiness.removeAll()
                migrated = true
                continue
            }
            // Earlier built-in H3 video installations retained their Metal encoder setting.
            guard var mapping = records[i].mapping, mapping.videoFormat == .miniMaxH3,
                  case .builtIn = mapping.origin, !mapping.settings.clipOnCPU else { continue }
            mapping.settings.clipOnCPU = true
            records[i].mapping = mapping
            records[i].readiness.removeAll()
            migrated = true
        }
        refresh()
        if migrated { persist() }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: index, options: .atomic)
        } catch {}
    }

    /// Re-reads installed files and free space. A record is Installed only while every required file is verified.
    func refresh() {
        var sizes: [String: Int64] = [:]
        var partials: [String: Int64] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: blobs.path)) ?? [] where !name.hasSuffix(".ok") {
            let url = blobs.appending(path: name)
            if name.hasSuffix(".part") {
                let blob = String(name.dropLast(5))
                partials[blob] = fileSize(url)
            } else {
                sizes[name] = Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            }
        }
        blobBytes = sizes
        partialBlobBytes = partials
        var changed = false
        for index in records.indices {
            let record = records[index]
            let problem = integrityProblem(record)
            let installed = problem == nil
            if record.installed, !installed, blobJobs.isEmpty || !record.files.contains(where: { blobJobs[$0.blob] != nil }) {
                // Verified files changed since the last check: the old results no longer describe them.
                records[index].readiness = [:]
                records[index].externalMLXCheck = nil
                records[index].integrityProblem = problem
                changed = true
            } else if installed, record.integrityProblem != nil {
                records[index].integrityProblem = nil
                changed = true
            }
            records[index].installed = installed
        }
        if changed { persist() }
        availableBytes = spaceProvider()
    }

    /// Why a record's files are not usable as verified, or nil when every download and prepared output is intact.
    func integrityProblem(_ record: LocalModelRecord) -> String? {
        if let file = record.files.first(where: { !verified($0) }) {
            let exists = FileManager.default.fileExists(atPath: blobURL(file).path)
            return exists ? "\(file.path) changed on disk since it was verified." : "\(file.path) is missing."
        }
        if let step = record.mapping?.preparations.first(where: { !preparedIntact($0, record) }) {
            return "The prepared file \(step.output) is missing or changed."
        }
        return nil
    }

    func preparedURL(_ output: String, _ record: LocalModelRecord) -> URL { prepared.appending(path: record.ref.digest).appending(path: output) }

    func preparedIntact(_ step: EngineMapping.Preparation, _ record: LocalModelRecord) -> Bool {
        IntegrityMarker.matches(preparedURL(step.output, record), key: step.fingerprint)
    }

    nonisolated func blobURL(_ file: LocalModelFile) -> URL { storage.appending(path: "blobs/\(file.blob)") }

    /// The file is on disk with the size and modification date recorded when its checksum passed.
    func verified(_ file: LocalModelFile) -> Bool {
        IntegrityMarker.matches(blobURL(file), key: file.integrityKey, expectedSize: file.size)
    }

    /// Catalog views also observe blobs installed by another package.
    func hasDownloaded(_ file: LocalModelFile) -> Bool {
        blobBytes[file.blob] != nil && verified(file)
    }

    private func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Bytes a cancelled or interrupted download already wrote for `file`.
    func partialBytes(_ file: LocalModelFile) -> Int64 {
        _ = partialBlobBytes[file.blob]
        return fileSize(blobURL(file).appendingPathExtension("part"))
    }

    /// Bytes already on this Mac for `files`: verified blobs plus kept partial bytes.
    func downloadedBytes(_ files: [LocalModelFile]) -> Int64 {
        LocalModelFile.uniqueByBlob(files).reduce(0) { sum, file in
            if verified(file) {
                return sum + (file.size ?? fileSize(blobURL(file)))
            }
            let partial = partialBytes(file)
            return sum + (file.size.map { min($0, partial) } ?? partial)
        }
    }

    /// Bytes still to fetch for `files`: shared files already on this Mac and bytes a cancelled download kept count as done.
    func remainingBytes(_ files: [LocalModelFile]) -> Int64 {
        LocalModelFile.uniqueByBlob(files.filter { !verified($0) })
            .reduce(0) { $0 + max(0, ($1.size ?? 0) - partialBytes($1)) }
    }

    /// Space the preparation steps still need: each output is about as large as its inputs.
    func preparationBytes(_ record: LocalModelRecord) -> Int64 {
        guard let mapping = record.mapping else { return 0 }
        let sizes = Dictionary(record.files.map { ($0.path, $0.size ?? 0) }, uniquingKeysWith: { first, _ in first })
        return mapping.preparations.filter { !preparedIntact($0, record) }.reduce(0) { total, step in
            total + step.inputs.reduce(0) { $0 + (sizes[$1] ?? 0) }
        }
    }

    /// Space a download needs before it starts: what is left to fetch plus the prepared files.
    func requiredSpace(_ record: LocalModelRecord) -> Int64 { remainingBytes(record.files) + preparationBytes(record) }

    /// Disk space used by a record's files and the files prepared from them.
    func installedBytes(_ record: LocalModelRecord) -> Int64 {
        Set(record.files.map(\.blob)).reduce(0) { $0 + (blobBytes[$1] ?? 0) } + preparedBytes(record)
    }

    func preparedBytes(_ record: LocalModelRecord) -> Int64 {
        let folder = prepared.appending(path: record.ref.digest)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) }
    }

    /// Space a removal frees: files no other model uses, plus prepared copies.
    func reclaimableBytes(_ record: LocalModelRecord) -> Int64 {
        let shared = Set(records.filter { $0.id != record.id }.flatMap { $0.files.map(\.blob) })
        return Set(record.files.map(\.blob)).subtracting(shared).reduce(0) { $0 + (blobBytes[$1] ?? 0) } + preparedBytes(record)
    }

    /// Other models that keep some of this record's files.
    func sharingModels(_ record: LocalModelRecord) -> [LocalModelRecord] {
        let mine = Set(record.files.map(\.blob))
        return records.filter { $0.id != record.id && !mine.isDisjoint(with: $0.files.map(\.blob)) }
    }

    /// model_index.json or config.json at the record's revision.
    func configuration(for record: LocalModelRecord) -> String? {
        if let saved = try? String(contentsOf: cards.appending(path: record.ref.digest + ".config.json"), encoding: .utf8) { return saved }
        return record.files.first { $0.path == "model_index.json" || $0.path == "config.json" }
            .flatMap { try? String(contentsOf: blobURL($0), encoding: .utf8) }
    }

    func card(for record: LocalModelRecord) -> String? {
        if let cached = lastCards[record.id] { return cached }
        let text = try? String(contentsOf: cards.appending(path: record.ref.digest + ".md"), encoding: .utf8)
        if let text { lastCards[record.id] = text }
        return text
    }

    // MARK: Adding and downloading

    /// Adds a model to the library and starts its download. The README is saved for offline reading.
    @discardableResult
    func add(_ repository: HubRepository, plan: LocalModelPlan, group: LocalModelGroup) -> LocalModelRecord {
        let ref = LocalModelRef(repo: repository.id, revision: repository.revision, variant: plan.name)
        if let existing = record(ref) {
            download(existing.id)
            return existing
        }
        let title = repository.id.split(separator: "/").last.map(String.init) ?? repository.id
        let package = ref.externalMLXPackage
        let modelGroup = package?.group ?? plan.mapping.map { $0.isVideo ? .video : .image } ?? group
        let modelTitle = package?.title ?? (plan.name == "Full repository" || plan.mapping != nil ? title : "\(title) · \(plan.name)")
        let record = LocalModelRecord(ref: ref, group: modelGroup, title: modelTitle,
                                      pipelineTag: repository.pipelineTag, gated: repository.gated, files: plan.files,
                                      hasCard: repository.card != nil, mapping: plan.mapping, hubLibraryName: repository.libraryName)
        if let card = repository.card {
            try? FileManager.default.createDirectory(at: cards, withIntermediateDirectories: true)
            try? card.write(to: cards.appending(path: ref.digest + ".md"), atomically: true, encoding: .utf8)
            lastCards[record.id] = card
        }
        // The configuration at this revision is kept for mapping, even when the variant does not download it.
        if let configuration = repository.configuration {
            try? FileManager.default.createDirectory(at: cards, withIntermediateDirectories: true)
            try? configuration.write(to: cards.appending(path: ref.digest + ".config.json"), atomically: true, encoding: .utf8)
        }
        records.append(record)
        persist()
        download(record.id)
        return record
    }

    /// Restores the repository layout for external runtimes while sharing the verified blobs.
    func externalMLXFolder(for record: LocalModelRecord) throws -> URL {
        guard let package = record.ref.externalMLXPackage, record.installed, integrityProblem(record) == nil else {
            throw LocalModelError("Finish downloading and verifying this package first.")
        }
        let modelFolder = prepared.appending(path: record.ref.digest, directoryHint: .isDirectory)
        let folder = modelFolder.appending(path: "MLX Files", directoryHint: .isDirectory)
        if let checkpoint = package.checkpoint {
            let prefix = checkpoint.directory + "/"
            let primary = record.files.filter { !$0.path.hasPrefix(prefix) }
            try linkModelFiles(primary, to: folder)
            let companion = record.files.filter { $0.path.hasPrefix(prefix) }
            try linkModelFiles(companion, to: folder.appending(path: checkpoint.directory), stripping: prefix)
        } else {
            try linkModelFiles(record.files, to: folder)
        }
        return package.directory.map { folder.appending(path: $0, directoryHint: .isDirectory) } ?? folder
    }

    /// Publish each complete directory atomically, including when upgrading an existing transformer layout.
    private func linkModelFiles(_ files: [LocalModelFile], to folder: URL, stripping prefix: String = "") throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: folder.path) else { return }
        let staging = folder.deletingLastPathComponent().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        for file in files {
            let relativePath = String(file.path.dropFirst(prefix.count))
            guard MLXManifestValidator.isSafeRelativePath(relativePath) else {
                throw LocalModelError("Unsafe model file path: \(file.path)")
            }
            let link = staging.appending(path: relativePath)
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: link, withDestinationURL: blobURL(file))
        }
        try manager.moveItem(at: staging, to: folder)
    }

    func download(_ id: String) {
        guard tasks[id] == nil, let record = record(id: id) else { return }
        refresh()
        let uniqueFiles = LocalModelFile.uniqueByBlob(record.files)
        let missing = uniqueFiles.filter { !verified($0) }
        let missingHasUnknownSizes = missing.contains { $0.size == nil }
        let needed = requiredSpace(record)
        if !missingHasUnknownSizes, let available = availableBytes, needed > available {
            let preparation = preparationBytes(record)
            let detail = preparation > 0 ? " (\(Self.size(needed - preparation)) to download and \(Self.size(preparation)) to prepare)" : ""
            update(id) { $0.downloadProblem = "Not enough space: \(Self.size(needed)) needed\(detail), \(Self.size(available)) available. Free space on this Mac, then retry." }
            return
        }
        update(id) { $0.downloadProblem = nil }
        let total: Int64? = uniqueFiles.contains { $0.size == nil } ? nil : record.downloadBytes
        tasks[id] = Task {
            defer { tasks[id] = nil; activity[id] = nil; refresh(); persist() }
            do {
                try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
                for file in missing {
                    try Task.checkCancellation()
                    guard !verified(file) else { continue }
                    let base = downloadedBytes(uniqueFiles.filter { $0.blob != file.blob })
                    let source = file.downloadSource(fallback: record.ref)
                    try await fetchBlob(file, repo: source.repo, revision: source.revision, for: id, base: base, total: total)
                }
                refresh()
                if let current = self.record(id: id), let mapping = current.mapping, !mapping.preparations.isEmpty {
                    activity[id] = .preparing("Preparing files for \(mapping.engine.title)…")
                    try await prepare(id)
                }
                AppNotifications.post(title: "Model downloaded", body: record.title)
            } catch is CancellationError {
                update(id) { $0.downloadProblem = "Download cancelled. Downloaded files are kept; Retry continues where it stopped." }
            } catch {
                if Task.isCancelled { update(id) { $0.downloadProblem = "Download cancelled. Downloaded files are kept; Retry continues where it stopped." } }
                else { update(id) { $0.downloadProblem = error.localizedDescription } }
            }
        }
    }

    func cancel(_ id: String) { tasks[id]?.cancel() }

    /// Fetches one shared file. Models needing the same blob wait on one transfer; cancelling one model leaves the others' transfer running.
    private func fetchBlob(_ file: LocalModelFile, repo: String, revision: String, for id: String, base: Int64, total: Int64?) async throws {
        let blob = file.blob
        // A changed file whose checksum still matches only needs a new marker.
        if let sha = file.sha256, FileManager.default.fileExists(atPath: blobURL(file).path) {
            let url = blobURL(file)
            let verification = ModelFileVerification(url)
            activity[id] = .verifying(file: file.path, verification)
            let check = Task.detached(priority: .utility) {
                try LipSyncModelStore.sha256(of: url) { checked in
                    Task { @MainActor in self.reportVerification(id, path: file.path, checked: checked) }
                }
            }
            let actual = try? await withTaskCancellationHandler { try await check.value } onCancel: { check.cancel() }
            try Task.checkCancellation()
            if actual == sha {
                try IntegrityMarker.write(url, key: file.integrityKey)
                return
            }
        }
        let partial = file.size.map { min($0, partialBytes(file)) } ?? partialBytes(file)
        activity[id] = .downloading(file: file.path, received: base + partial, total: total)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if blobJobs[blob] == nil {
                    blobJobs[blob] = BlobJob(file: file, url: HuggingFaceHub.fileURL(repo, revision: revision, path: file.path), repo: repo)
                    startBlobJob(blob)
                }
                blobJobs[blob]?.waiters[id] = BlobWaiter(continuation: continuation, path: file.path, base: base, total: total)
                if blobJobs[blob]?.cancelling == false, let verification = blobJobs[blob]?.verification {
                    activity[id] = .verifying(file: file.path, verification)
                }
            }
        } onCancel: {
            Task { @MainActor in self.leaveBlob(blob, id) }
        }
    }

    private func startBlobJob(_ blob: String) {
        guard let job = blobJobs[blob] else { return }
        let file = job.file, url = job.url, repo = job.repo, fetcher = fetcher, generation = job.generation
        let destination = blobURL(file), partial = destination.appendingPathExtension("part")
        blobJobs[blob]?.task = Task {
            let result: Result<Void, Error>
            do {
                let manager = FileManager.default
                let existingPartial = (try? manager.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0
                if let expected = file.size, existingPartial > expected {
                    try? manager.removeItem(at: partial)
                }
                let hasCompletePartial = file.size.map { expected in
                    expected > 0 && manager.fileExists(atPath: partial.path) && existingPartial == expected
                } ?? false
                if !hasCompletePartial, file.sha256 != nil {
                    let check = ModelFileVerification(total: file.size)
                    blobJobs[blob]?.verification = check
                    for (id, waiter) in blobJobs[blob]?.waiters ?? [:] {
                        activity[id] = .verifying(file: waiter.path, check)
                    }
                    let reused = try await SharedModelStorage.reuse(sha256: file.sha256, size: file.size, at: destination) { checked in
                        Task { @MainActor in self.reportBlobVerification(blob, generation: generation, checked: checked) }
                    }
                    if reused {
                        try IntegrityMarker.write(destination, key: file.integrityKey)
                        try? manager.removeItem(at: partial)
                        finishBlobJob(blob, .success(()))
                        return
                    }
                    blobJobs[blob]?.verification = nil
                    for (id, waiter) in blobJobs[blob]?.waiters ?? [:] {
                        activity[id] = .downloading(file: waiter.path, received: waiter.base + existingPartial, total: waiter.total)
                    }
                }
                if !hasCompletePartial {
                    try await fetcher(url, repo, partial) { written in
                        let time = ContinuousClock.now
                        Task { @MainActor in self.reportBlobProgress(blob, generation: generation, written: written, at: time) }
                    }
                }
                try Task.checkCancellation()
                let verification = ModelFileVerification(partial)
                blobJobs[blob]?.verification = verification
                for (id, waiter) in blobJobs[blob]?.waiters ?? [:] { activity[id] = .verifying(file: waiter.path, verification) }
                let install = Task.detached(priority: .utility) {
                    try Self.install(file, from: partial, to: destination) { checked in
                        Task { @MainActor in self.reportBlobVerification(blob, generation: generation, checked: checked) }
                    }
                }
                try await withTaskCancellationHandler { try await install.value } onCancel: { install.cancel() }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            finishBlobJob(blob, result)
        }
    }

    private func reportBlobProgress(_ blob: String, generation: UUID, written: Int64, at time: ContinuousClock.Instant) {
        guard var job = blobJobs[blob], job.generation == generation, !job.cancelling, job.verification == nil,
              job.rate.record(written, at: time) else { return }
        blobJobs[blob] = job
        let fileWritten = job.file.size.map { min($0, written) } ?? written
        for (id, waiter) in job.waiters {
            activity[id] = .downloading(file: waiter.path, received: max(0, waiter.base + fileWritten),
                                        total: waiter.total, bytesPerSecond: job.rate.bytesPerSecond)
        }
    }

    private func reportBlobVerification(_ blob: String, generation: UUID, checked: Int64) {
        guard let job = blobJobs[blob], job.generation == generation, !job.cancelling, let verification = job.verification,
              checked > verification.checked else { return }
        blobJobs[blob]?.verification?.checked = checked
        for (id, waiter) in job.waiters { reportVerification(id, path: waiter.path, checked: checked) }
    }

    private func reportVerification(_ id: String, path: String, checked: Int64) {
        guard case .verifying(let current, var verification) = activity[id], current == path, checked > verification.checked else { return }
        verification.checked = checked
        activity[id] = .verifying(file: path, verification)
    }

    private func finishBlobJob(_ blob: String, _ result: Result<Void, Error>) {
        guard var job = blobJobs[blob] else { return }
        if case .failure(let error) = result,
           job.cancelling || error is CancellationError || (error as NSError).code == NSURLErrorCancelled,
           !job.waiters.isEmpty {
            // Every earlier waiter left, then another model (or retry) joined: continue the transfer for it.
            job.task = nil
            job.cancelling = false
            job.generation = UUID()
            job.rate = TransferRate()
            job.verification = nil
            blobJobs[blob] = job
            startBlobJob(blob)
            return
        }
        blobJobs[blob] = nil
        for waiter in job.waiters.values { waiter.continuation.resume(with: result) }
    }

    private func leaveBlob(_ blob: String, _ id: String) {
        guard let waiter = blobJobs[blob]?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if blobJobs[blob]?.waiters.isEmpty == true {
            blobJobs[blob]?.cancelling = true
            blobJobs[blob]?.task?.cancel()
        }
    }

    nonisolated static func install(_ file: LocalModelFile, from partial: URL, to destination: URL, verification: ((Int64) -> Void)? = nil) throws {
        let manager = FileManager.default
        if let expected = file.size {
            let actual = (try manager.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0
            if actual < expected {
                throw LocalModelError("\(file.path) stopped before finishing (\(Self.size(actual)) of \(Self.size(expected))). Retry to continue.")
            }
            if actual > expected {
                try? manager.removeItem(at: partial)
                throw LocalModelError("\(file.path) has an unexpected size. Retry the download.")
            }
        }
        if let sha = file.sha256 {
            guard try LipSyncModelStore.sha256(of: partial, progress: verification) == sha else {
                try? manager.removeItem(at: partial)
                throw LocalModelError("\(file.path) did not match its published checksum. Retry the download.")
            }
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: partial, to: destination)
        try IntegrityMarker.write(destination, key: file.integrityKey)
    }

    /// Runs the mapping's preparation steps (merging shards, converting checkpoints) into this model's prepared folder.
    func prepare(_ id: String, mapping proposed: EngineMapping? = nil) async throws {
        guard let record = record(id: id), let mapping = proposed ?? record.mapping else { return }
        let folder = prepared.appending(path: record.ref.digest)
        let sources = Dictionary(record.files.map { ($0.path, blobURL($0)) }, uniquingKeysWith: { first, _ in first })
        for step in mapping.preparations where !preparedIntact(step, record) {
            try Task.checkCancellation()
            activity[id] = .preparing(step.title)
            try await Task.detached(priority: .utility) { try step.run(sources: sources, into: folder) }.value
        }
    }

    // MARK: Readiness

    func update(_ id: String, _ change: (inout LocalModelRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        change(&records[index])
        persist()
    }

    func setActivity(_ id: String, _ value: Activity?) { activity[id] = value }

    /// Ready only when the last check passed for the current revision, engine version and mapping.
    func readiness(_ record: LocalModelRecord, _ operation: MediaOperation) -> OperationReadiness? {
        guard let result = record.readiness[operation], result.key == readinessKey(record, operation) else { return nil }
        return result
    }

    func isReady(_ record: LocalModelRecord, _ operation: MediaOperation) -> Bool {
        record.installed && !pendingRemoval.contains(record.id) && readiness(record, operation)?.state == .ready
    }

    func readinessKey(_ record: LocalModelRecord, _ operation: MediaOperation) -> String {
        if let mapping = record.mapping, mapping.engine == .mlx {
            return ["mlx", operation.rawValue, record.ref.revision, MLXEngineBuild.version,
                    mapping.mlxIdentity(files: record.files)].joined(separator: "|")
        }
        return [operation.rawValue, record.ref.revision, StableDiffusionBuild.version, record.mapping?.fingerprint ?? "none"].joined(separator: "|")
    }

    func check(_ id: String, _ operations: [MediaOperation]) {
        guard tasks[id] == nil else { return }
        tasks[id] = Task {
            defer { tasks[id] = nil; activity[id] = nil }
            for operation in operations {
                guard !Task.isCancelled, let record = record(id: id) else { break }
                let key = readinessKey(record, operation)
                let started = Date()
                do {
                    activity[id] = .checking(operation, "Running a small offline \(operation.title.lowercased()) job…")
                    let peak = try await LocalReadinessCheck.run(operation, record: record) { message in
                        Task { @MainActor in self.activity[id] = .checking(operation, message) }
                    }
                    update(id) { $0.readiness[operation] = OperationReadiness(state: .ready, key: key, seconds: Date().timeIntervalSince(started), peakMemory: peak) }
                } catch is CancellationError {
                    update(id) { $0.readiness[operation] = OperationReadiness(state: .cancelled, key: key, reason: "The check was cancelled.") }
                    break
                } catch {
                    let state: OperationReadiness.State = Task.isCancelled ? .cancelled : .failed
                    update(id) { $0.readiness[operation] = OperationReadiness(state: state, key: key, reason: error.localizedDescription) }
                }
            }
        }
    }

    /// Valid only when the last external MLX check ran for the current revision, checker version, and verified files.
    func externalMLXCheck(_ record: LocalModelRecord) -> ExternalMLXCheckResult? {
        guard let result = record.externalMLXCheck, result.key == externalMLXCheckKey(record) else { return nil }
        return result
    }

    func isExternalMLXVerified(_ record: LocalModelRecord) -> Bool {
        record.installed && !pendingRemoval.contains(record.id) && externalMLXCheck(record)?.state == .passed
    }

    func externalVideoProblem(_ record: LocalModelRecord, inputs: Set<MediaInput>) -> String? {
        guard let package = record.ref.externalMLXPackage, package.supportsStudioVideo else {
            return "Requires its external runtime app"
        }
        if inputs.contains(.startFrame), !record.acceptsVideoStartFrame { return "Cannot start from a picture" }
        guard record.installed, !pendingRemoval.contains(record.id) else { return "Not downloaded" }
        guard let check = externalMLXCheck(record), check.state == .passed else {
            return "Run the package check in Models"
        }
        guard let runtime = check.runtime, runtime.installed, let location = runtime.location else {
            return "Install or check \(package.runtime) in Models"
        }
        if let spec = package.runtimeInstall,
           ExternalMLXRuntimeInstaller.isManagedLocation(location, for: spec),
           ExternalMLXRuntimeInstaller.managedLocation(for: spec) == nil {
            return "Update \(package.runtime) in Models"
        }
        return nil
    }

    func externalMLXCheckKey(_ record: LocalModelRecord) -> String {
        let files = record.files.sorted { $0.path < $1.path }
            .map { "\($0.path)|\($0.origin)|\($0.integrityKey)" }
            .joined(separator: ",")
        let digest = SHA256.hash(data: Data(files.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return ["external-mlx", ExternalMLXPackageCheck.version, record.ref.revision, record.ref.variant, digest].joined(separator: "|")
    }

    func externalMLXSampleURL(for record: LocalModelRecord, kind: ExternalMLXCheckResult.SampleResult.Kind) -> URL {
        let ext = kind == .video ? "mp4" : "png"
        return samples.appending(path: "\(record.ref.digest).\(ext)")
    }

    func checkExternalMLX(_ id: String) {
        guard tasks[id] == nil, let record = record(id: id), let package = record.ref.externalMLXPackage else { return }
        let key = externalMLXCheckKey(record)
        let detector = runtimeDetector
        let generator = sampleGenerator
        let sampleDestination = externalMLXSampleURL(for: record, kind: package.sampleKind)
        tasks[id] = Task {
            defer { tasks[id] = nil; activity[id] = nil }
            let started = Date()
            do {
                activity[id] = .checkingPackage("Checking downloaded files…")
                refresh()
                guard let current = self.record(id: id), current.installed, integrityProblem(current) == nil else {
                    let reason = self.record(id: id).flatMap(integrityProblem) ?? "Finish downloading and verifying this package first."
                    throw LocalModelError(reason)
                }
                let layoutFolder = try externalMLXFolder(for: current)
                let layoutRoot = prepared.appending(path: current.ref.digest, directoryHint: .isDirectory)
                    .appending(path: "MLX Files", directoryHint: .isDirectory)
                let sources = Dictionary(current.files.map { ($0.path, blobURL($0)) }, uniquingKeysWith: { first, _ in first })
                let summary = try await ExternalMLXPackageCheck.run(
                    record: current,
                    package: package,
                    sources: sources,
                    layoutRoot: layoutRoot,
                    layoutFolder: layoutFolder,
                    sampleDestination: sampleDestination,
                    detectRuntime: detector,
                    sampleGenerator: generator
                ) { message in
                    Task { @MainActor in self.activity[id] = .checkingPackage(message) }
                }
                let elapsed = Date().timeIntervalSince(started)
                update(id) {
                    $0.externalMLXCheck = ExternalMLXCheckResult(
                        state: .passed,
                        key: key,
                        seconds: elapsed,
                        fileCount: summary.fileCount,
                        shardCount: summary.shardCount,
                        tensorCount: summary.tensorCount,
                        quantizedTensorCount: summary.quantizedTensorCount,
                        quantizationSummary: summary.quantizationSummary,
                        configFiles: summary.configFiles,
                        runtime: summary.runtime,
                        sample: summary.sample
                    )
                }
            } catch is CancellationError {
                update(id) { $0.externalMLXCheck = ExternalMLXCheckResult(state: .cancelled, key: key, reason: "The check was cancelled.") }
            } catch {
                let state: ExternalMLXCheckResult.State = Task.isCancelled ? .cancelled : .failed
                update(id) { $0.externalMLXCheck = ExternalMLXCheckResult(state: state, key: key, reason: error.localizedDescription) }
            }
        }
    }

    /// Runs only the sample video/image generation step when weights are already verified (or runs the full check otherwise).
    func generateExternalMLXSample(_ id: String) {
        guard tasks[id] == nil, let record = record(id: id), let package = record.ref.externalMLXPackage else { return }
        guard let existing = externalMLXCheck(record), existing.state == .passed else {
            checkExternalMLX(id)
            return
        }
        let key = externalMLXCheckKey(record)
        let detector = runtimeDetector
        let generator = sampleGenerator
        let sampleDestination = externalMLXSampleURL(for: record, kind: package.sampleKind)
        let kindLabel = package.sampleKind == .video ? "video" : "image"
        tasks[id] = Task {
            defer { tasks[id] = nil; activity[id] = nil }
            do {
                activity[id] = .checkingPackage("Checking \(package.runtime)…")
                let layoutFolder = try externalMLXFolder(for: record)
                let runtime = await detector(package)
                try Task.checkCancellation()
                let sample: ExternalMLXCheckResult.SampleResult
                if runtime.installed {
                    activity[id] = .checkingPackage("Generating sample \(kindLabel)…")
                    do {
                        sample = try await generator(
                            .init(
                                package: package,
                                layoutFolder: layoutFolder,
                                runtime: runtime,
                                destinationURL: sampleDestination
                            )
                        ) { message in
                            Task { @MainActor in self.activity[id] = .checkingPackage(message) }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        sample = .init(state: .failed, kind: package.sampleKind, reason: error.localizedDescription)
                    }
                } else {
                    sample = .init(
                        state: .skipped,
                        kind: package.sampleKind,
                        reason: "Install \(package.runtime) on this Mac to generate a sample \(kindLabel)."
                    )
                }
                update(id) { current in
                    if var check = current.externalMLXCheck, check.key == key {
                        check.runtime = runtime
                        check.sample = sample
                        current.externalMLXCheck = check
                    }
                }
            } catch is CancellationError {
                update(id) { current in
                    if var check = current.externalMLXCheck, check.key == key {
                        check.sample = .init(state: .failed, kind: package.sampleKind, reason: "Sample \(kindLabel) generation was cancelled.")
                        current.externalMLXCheck = check
                    }
                }
            } catch {
                update(id) { current in
                    if var check = current.externalMLXCheck, check.key == key {
                        check.sample = .init(state: .failed, kind: package.sampleKind, reason: error.localizedDescription)
                        current.externalMLXCheck = check
                    }
                }
            }
        }
    }

    /// Re-checks whether the external runtime for a downloaded MLX package is installed without re-scanning weights.
    func refreshExternalMLXRuntime(_ id: String) async -> ExternalMLXCheckResult.RuntimeStatus? {
        guard let record = record(id: id), let package = record.ref.externalMLXPackage else { return nil }
        let status = await runtimeDetector(package)
        let key = externalMLXCheckKey(record)
        update(id) { current in
            if var check = current.externalMLXCheck, check.key == key {
                check.runtime = status
                current.externalMLXCheck = check
            }
        }
        return status
    }

    // MARK: Jobs and removal

    /// Holds the files of a model for one job. A removal requested meanwhile runs when the last job releases it.
    func beginUse(_ id: String) { users[id, default: 0] += 1 }

    func endUse(_ id: String) {
        users[id, default: 0] -= 1
        if users[id, default: 0] <= 0 {
            users[id] = nil
            if pendingRemoval.contains(id) { try? remove(id) }
        }
    }

    /// Removes a model. Files another model uses stay. While a job runs, removal is deferred until it ends.
    func remove(_ id: String) throws {
        guard let record = record(id: id) else { return }
        tasks[id]?.cancel()
        if isInUse(id) {
            pendingRemoval.insert(id)
            return
        }
        pendingRemoval.remove(id)
        MLXMediaRuntime.shared.evictSync(modelID: id)
        let shared = Set(records.filter { $0.id != id }.flatMap { $0.files.map(\.blob) })
        let manager = FileManager.default
        for blob in Set(record.files.map(\.blob)).subtracting(shared) {
            for suffix in ["", ".ok", ".part"] {
                let url = blobs.appending(path: blob + suffix)
                if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            }
        }
        try? manager.removeItem(at: prepared.appending(path: record.ref.digest))
        try? manager.removeItem(at: cards.appending(path: record.ref.digest + ".md"))
        try? manager.removeItem(at: cards.appending(path: record.ref.digest + ".config.json"))
        try? manager.removeItem(at: samples.appending(path: record.ref.digest + ".mp4"))
        try? manager.removeItem(at: samples.appending(path: record.ref.digest + ".png"))
        records.removeAll { $0.id == id }
        persist()
        refresh()
    }

    nonisolated static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// The evidence a verified file still matches: the checksum key it passed, its size and modification date.
/// Truncating, replacing or touching the file breaks the match, so it is verified again before use.
enum IntegrityMarker {
    private struct Record: Codable { var key: String; var size: Int64; var modified: Double }

    static func markerURL(_ url: URL) -> URL { url.appendingPathExtension("ok") }

    private static func attributes(_ url: URL) -> (size: Int64, modified: Double)? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (values[.size] as? NSNumber)?.int64Value, let date = values[.modificationDate] as? Date else { return nil }
        return (size, date.timeIntervalSinceReferenceDate)
    }

    static func write(_ url: URL, key: String) throws {
        guard let current = attributes(url) else { throw LocalModelError("\(url.lastPathComponent) is missing.") }
        try JSONEncoder().encode(Record(key: key, size: current.size, modified: current.modified)).write(to: markerURL(url), options: .atomic)
    }

    static func matches(_ url: URL, key: String, expectedSize: Int64? = nil) -> Bool {
        guard let data = try? Data(contentsOf: markerURL(url)), let current = attributes(url) else { return false }
        if let expectedSize, current.size != expectedSize { return false }
        if let record = try? JSONDecoder().decode(Record.self, from: data) {
            return record.key == key && record.size == current.size && abs(record.modified - current.modified) < 0.001
        }
        // Markers written before sizes were recorded hold only the key; the size check above still applies.
        return String(decoding: data, as: UTF8.self) == key && expectedSize != nil
    }
}

struct LocalModelError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A Hub file written straight to disk. A partial file left by a cancelled or interrupted download is resumed with a range request.
final class HubDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum ContentRange: Equatable {
        case range(start: Int64, end: Int64, total: Int64?)
        case unsatisfied(total: Int64)
    }

    private struct RestartFromZero: Error {}

    private let destination: URL
    private let progress: @Sendable (Int64) -> Void
    private var handle: FileHandle?
    private let requestedOffset: Int64
    private var written: Int64
    private var expectedTotalBytes: Int64?
    private var alreadyComplete = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private let repo: String
    private let lock = NSLock()

    private init(destination: URL, offset: Int64, repo: String, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.requestedOffset = offset
        self.written = offset
        self.repo = repo
        self.progress = progress
    }

    static func parseContentRange(_ header: String?) -> ContentRange? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let rangePart = parts[0].trimmingCharacters(in: .whitespaces)
        let totalPart = parts[1].trimmingCharacters(in: .whitespaces)
        if rangePart == "*" {
            guard let total = Int64(totalPart), total >= 0 else { return nil }
            return .unsatisfied(total: total)
        }
        let bounds = rangePart.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start else { return nil }
        let total: Int64? = totalPart == "*" ? nil : Int64(totalPart)
        if totalPart != "*", total == nil { return nil }
        return .range(start: start, end: end, total: total)
    }

    static func fetch(_ url: URL, repo: String, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        do {
            try await attempt(url, repo: repo, to: destination, progress: progress)
        } catch is RestartFromZero {
            try? FileManager.default.removeItem(at: destination)
            try await attempt(url, repo: repo, to: destination, progress: progress)
        }
    }

    private static func attempt(_ url: URL, repo: String, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let manager = FileManager.default
        let offset = (try? manager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        if offset == 0 { manager.createFile(atPath: destination.path, contents: nil) }
        var request = try await HuggingFaceHub.authorized(url)
        request.timeoutInterval = 120
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let download = HubDownload(destination: destination, offset: offset, repo: repo, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        progress(offset)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.lock.withLock {
                    download.continuation = continuation
                    task.resume()
                    if Task.isCancelled { task.cancel() }
                }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        var redirected = HuggingFaceRedirectGuard.stripping(request, from: task.originalRequest)
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range"),
           redirected.value(forHTTPHeaderField: "Range") == nil {
            redirected.setValue(range, forHTTPHeaderField: "Range")
        }
        if redirected.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        return redirected
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else { return .cancel }
        do {
            if http.statusCode == 416, requestedOffset > 0,
               case .unsatisfied(let total)? = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")) {
                if total == requestedOffset {
                    lock.withLock { alreadyComplete = true }
                    return .cancel
                }
                if total < requestedOffset {
                    lock.withLock { failure = RestartFromZero() }
                    return .cancel
                }
            }
            try HuggingFaceHub.check(http, repo: repo, signedIn: dataTask.originalRequest?.value(forHTTPHeaderField: "Authorization") != nil)
            let handle = try FileHandle(forWritingTo: destination)
            if http.statusCode == 206 {
                let range = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range"))
                switch range {
                case .range(let start, let end, let total):
                    guard start <= requestedOffset else {
                        try? handle.close()
                        throw LocalModelError("Server returned an unexpected byte range. Retry the download.")
                    }
                    if start < requestedOffset {
                        try handle.truncate(atOffset: UInt64(start))
                    }
                    try handle.seek(toOffset: UInt64(start))
                    let expected = total ?? (end + 1)
                    lock.withLock {
                        self.written = start
                        self.expectedTotalBytes = expected
                        self.handle = handle
                    }
                    if start != requestedOffset { progress(start) }
                default:
                    try handle.seek(toOffset: UInt64(requestedOffset))
                    let expected = http.expectedContentLength > 0 ? requestedOffset + http.expectedContentLength : nil
                    lock.withLock {
                        self.expectedTotalBytes = expected
                        self.handle = handle
                    }
                }
            } else {
                try handle.truncate(atOffset: 0)
                let expected = http.expectedContentLength > 0 ? http.expectedContentLength : nil
                lock.withLock {
                    self.written = 0
                    self.expectedTotalBytes = expected
                    self.handle = handle
                }
                if requestedOffset > 0 { progress(0) }
            }
            return .allow
        } catch {
            lock.withLock { failure = error }
            return .cancel
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let total = lock.withLock { () -> Int64? in
            do {
                try handle?.write(contentsOf: data)
                written += Int64(data.count)
                return written
            } catch {
                failure = error
                dataTask.cancel()
                return nil
            }
        }
        if let total { progress(total) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?, Bool, Bool, Int64, Int64?) in
            try? handle?.close()
            handle = nil
            defer { self.continuation = nil }
            return (self.continuation, self.failure ?? error, self.failure != nil, self.alreadyComplete, self.written, self.expectedTotalBytes)
        }
        let (continuation, failure, hadExplicitFailure, alreadyComplete, written, expectedTotalBytes) = state
        if alreadyComplete {
            continuation?.resume()
        } else if let failure {
            if (failure as NSError).code == NSURLErrorCancelled, !hadExplicitFailure {
                continuation?.resume(throwing: CancellationError())
            } else {
                continuation?.resume(throwing: failure)
            }
        } else if let expected = expectedTotalBytes, written < expected {
            continuation?.resume(throwing: LocalModelError("Download interrupted before finishing (\(LocalModelLibrary.size(written)) of \(LocalModelLibrary.size(expected))). Retry to continue."))
        } else {
            continuation?.resume()
        }
    }
}
