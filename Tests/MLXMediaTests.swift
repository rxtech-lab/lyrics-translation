import CoreGraphics
import Foundation
import MLX
import MLXRandom
import Tokenizers
import XCTest
@testable import LyricStudio

final class MLXMediaTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory.appending(path: "mlx-media-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Helpers

    private func writeSafetensors(to url: URL, tensors: [String: (dtype: String, shape: [Int], data: Data)]) throws {
        var header: [String: Any] = [:]
        var body = Data()
        for name in tensors.keys.sorted() {
            let entry = tensors[name]!
            let start = body.count
            body.append(entry.data)
            let end = body.count
            header[name] = [
                "dtype": entry.dtype,
                "shape": entry.shape,
                "data_offsets": [start, end],
            ]
        }
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var length = UInt64(headerData.count).littleEndian
        var fileData = Data(bytes: &length, count: 8)
        fileData.append(headerData)
        fileData.append(body)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileData.write(to: url)
    }

    private func writeSafetensors(to url: URL, arrays: [String: MLXArray]) throws {
        var raw: [String: (dtype: String, shape: [Int], data: Data)] = [:]
        for (k, arr) in arrays {
            let f32 = arr.asType(.float32)
            eval(f32)
            raw[k] = ("F32", f32.shape, float32Data(f32.asArray(Float.self)))
        }
        try writeSafetensors(to: url, tensors: raw)
    }

    private func float32Data(_ values: [Float]) -> Data {
        values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func writeJSON(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url)
    }

    /// Writes a minimal valid offline Hugging Face BPE CLIP tokenizer (`tokenizer.json` + `tokenizer_config.json`)
    /// into arbitrary blob paths so `swift-transformers` `AutoTokenizer.from(modelFolder:)` loads strictly offline.
    private func writeOfflineCLIPTokenizerBlobs(tokURL: URL, cfgURL: URL) throws {
        let config: [String: Any] = [
            "tokenizer_class": "CLIPTokenizer",
            "bos_token": "<|startoftext|>",
            "eos_token": "<|endoftext|>",
            "unk_token": "<|endoftext|>",
            "pad_token": "<|endoftext|>",
            "model_max_length": 77,
        ]
        let tokenizer: [String: Any] = [
            "version": "1.0",
            "truncation": NSNull(),
            "padding": NSNull(),
            "added_tokens": [
                ["id": 0, "content": "<|startoftext|>", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true],
                ["id": 1, "content": "<|endoftext|>", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true],
            ],
            "normalizer": ["type": "Lowercase"],
            "pre_tokenizer": ["type": "WhitespaceSplit"],
            "post_processor": [
                "type": "TemplateProcessing",
                "single": [
                    ["SpecialToken": ["id": "<|startoftext|>", "type_id": 0]],
                    ["Sequence": ["id": "A", "type_id": 0]],
                    ["SpecialToken": ["id": "<|endoftext|>", "type_id": 0]],
                ],
                "pair": [],
                "special_tokens": [
                    "<|startoftext|>": ["id": "<|startoftext|>", "ids": [0], "tokens": ["<|startoftext|>"]],
                    "<|endoftext|>": ["id": "<|endoftext|>", "ids": [1], "tokens": ["<|endoftext|>"]],
                ],
            ],
            "decoder": NSNull(),
            "model": [
                "type": "BPE",
                "unk_token": "<|endoftext|>",
                "vocab": [
                    "<|startoftext|>": 0,
                    "<|endoftext|>": 1,
                    "s": 2, "u": 3, "n": 4, "su": 5, "sun": 6,
                    "r": 7, "a": 8, "i": 9, "ra": 10, "rai": 11, "rain": 12,
                    "c": 13, "l": 14, "o": 15,
                ],
                "merges": ["s u", "su n", "r a", "ra i", "rai n"],
            ],
        ]
        try writeJSON(config, to: cfgURL)
        try writeJSON(tokenizer, to: tokURL)
    }

    /// Writes a minimal valid offline Hugging Face Unigram T5 tokenizer (`tokenizer.json` + `tokenizer_config.json`)
    /// into arbitrary blob paths so `swift-transformers` loads strictly offline.
    private func writeOfflineT5TokenizerBlobs(tokURL: URL, cfgURL: URL) throws {
        let config: [String: Any] = [
            "tokenizer_class": "T5Tokenizer",
            "eos_token": "</s>",
            "unk_token": "<unk>",
            "pad_token": "<pad>",
            "model_max_length": 256,
        ]
        let tokenizer: [String: Any] = [
            "version": "1.0",
            "truncation": NSNull(),
            "padding": NSNull(),
            "added_tokens": [
                ["id": 0, "content": "<pad>", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true],
                ["id": 1, "content": "</s>", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true],
                ["id": 2, "content": "<unk>", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true],
            ],
            "normalizer": NSNull(),
            "pre_tokenizer": ["type": "Metaspace", "replacement": "\u{2581}", "add_prefix_space": true],
            "post_processor": [
                "type": "TemplateProcessing",
                "single": [
                    ["Sequence": ["id": "A", "type_id": 0]],
                    ["SpecialToken": ["id": "</s>", "type_id": 0]],
                ],
                "pair": [],
                "special_tokens": [
                    "</s>": ["id": "</s>", "ids": [1], "tokens": ["</s>"]],
                ],
            ],
            "decoder": ["type": "Metaspace", "replacement": "\u{2581}", "add_prefix_space": true],
            "model": [
                "type": "Unigram",
                "unk_id": 2,
                "vocab": [
                    ["<pad>", 0.0],
                    ["</s>", 0.0],
                    ["<unk>", 0.0],
                    ["\u{2581}sun", -1.0],
                    ["\u{2581}rain", -1.0],
                    ["\u{2581}", -5.0],
                    ["s", -6.0], ["u", -6.0], ["n", -6.0],
                    ["r", -6.0], ["a", -6.0], ["i", -6.0],
                    ["c", -6.0], ["l", -6.0], ["o", -6.0], ["d", -6.0],
                ],
            ],
        ]
        try writeJSON(config, to: cfgURL)
        try writeJSON(tokenizer, to: tokURL)
    }

    private func makeTestFLUXManifest(bits: Int = 4, groupSize: Int = 64, scheduler: String = "rectified-flow-euler") -> MLXManifest {
        let q = MLXManifest.Quantization(bits: bits, groupSize: groupSize)
        return MLXManifest(
            schemaVersion: 1,
            recipe: .init(architecture: .flux1Schnell, scheduler: scheduler, sigmas: nil, spatialGrid: 16, temporalStep: nil),
            components: [
                .init(role: .transformer, configFile: "transformer/config.json",
                      shardIndex: "transformer/model.safetensors.index.json",
                      weightFiles: ["transformer/0.safetensors", "transformer/1.safetensors"],
                      precision: "\(bits)bit", quantization: q, keyPrefix: nil),
                .init(role: .vae, configFile: "vae/config.json", shardIndex: nil,
                      weightFiles: ["vae/0.safetensors"], precision: "bf16", quantization: nil, keyPrefix: nil),
                .init(role: .clipL, configFile: nil, shardIndex: nil,
                      weightFiles: ["text_encoder/0.safetensors"], precision: "\(bits)bit", quantization: q, keyPrefix: nil),
                .init(role: .t5xxl, configFile: nil, shardIndex: nil,
                      weightFiles: ["text_encoder_2/0.safetensors"], precision: "\(bits)bit", quantization: q, keyPrefix: nil),
            ],
            tokenizers: [
                .init(role: .clipL, directory: "tokenizer", files: [
                    "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json", "tokenizer/merges.txt",
                ]),
                .init(role: .t5xxl, directory: "tokenizer_2", files: [
                    "tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json",
                ]),
            ]
        )
    }

    private func detArray(_ shape: [Int], seed: Int, scale: Float = 0.05) -> MLXArray {
        let count = shape.reduce(1, *)
        var values = [Float](repeating: 0, count: count)
        var state = UInt64(bitPattern: Int64(seed &* 2654435761)) ^ 0x9E3779B97F4A7C15
        for i in 0 ..< count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float((state >> 33) & 0xFFFF) / Float(0xFFFF)
            values[i] = (u * 2.0 - 1.0) * scale
        }
        return MLXArray(values, shape)
    }

    private func maxAbsDiff(_ a: MLXArray, _ b: MLXArray) -> Float {
        let diff = abs(a.asType(.float32) - b.asType(.float32)).max()
        eval(diff)
        return diff.item(Float.self)
    }

    // MARK: - 1. Legacy library.json compatibility

    @MainActor
    func testLegacyLibraryJSONDecodesAndPreservesReadinessWithoutReChecking() throws {
        // Fixture written by pre-MLX Lyric Studio: no "engine" field and no "mlx" field.
        let blobData = Data(repeating: 7, count: 64)
        let sha = VideoStoryboard.hash(blobData)
        let file = LocalModelFile(path: "flux1-schnell.safetensors", size: Int64(blobData.count), sha256: sha,
                                  origin: "black-forest-labs/FLUX.1-schnell@169573f54945f633efbe126a40a5676b4228363c")
        let blobsDir = tempRoot.appending(path: "blobs")
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        let blobURL = blobsDir.appending(path: file.blob)
        try blobData.write(to: blobURL)
        try IntegrityMarker.write(blobURL, key: file.integrityKey)

        let expectedMapping = EngineMapping(
            components: [.init(flag: .diffusionModel, file: "flux1-schnell.safetensors")],
            settings: .init(steps: 4, cfgScale: 1),
            operations: [.textToImage],
            inputs: [],
            origin: .builtIn("FLUX.1 schnell")
        )
        let legacyRef = LocalModelRef(repo: "black-forest-labs/FLUX.1-schnell",
                                      revision: "169573f54945f633efbe126a40a5676b4228363c",
                                      variant: "FLUX.1 schnell · single-file weights")
        let expectedKey = ["textToImage", legacyRef.revision, StableDiffusionBuild.version, expectedMapping.fingerprint].joined(separator: "|")

        let legacyJSON = """
        [
          {
            "ref": {
              "repo": "\(legacyRef.repo)",
              "revision": "\(legacyRef.revision)",
              "variant": "\(legacyRef.variant)"
            },
            "group": "image",
            "title": "FLUX.1 schnell",
            "gated": false,
            "files": [
              {
                "path": "\(file.path)",
                "size": \(blobData.count),
                "sha256": "\(sha)",
                "origin": "\(file.origin)"
              }
            ],
            "hasCard": false,
            "added": 760000000,
            "installed": true,
            "mapping": {
              "components": [
                { "flag": "diffusion-model", "file": "flux1-schnell.safetensors", "prepared": false }
              ],
              "preparations": [],
              "settings": {
                "steps": 4,
                "cfgScale": 1,
                "referenceStrength": 0.75,
                "refineStrength": 0.6,
                "clipOnCPU": false,
                "offloadToCPU": false
              },
              "operations": ["textToImage"],
              "inputs": [],
              "origin": { "builtIn": { "_0": "FLUX.1 schnell" } }
            },
            "readiness": [
              "textToImage",
              {
                "state": "ready",
                "key": "\(expectedKey)",
                "checked": 760000000,
                "seconds": 3.5,
                "macOS": "26.0"
              }
            ]
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: tempRoot.appending(path: "library.json"))

        let library = LocalModelLibrary(root: tempRoot)
        let record = try XCTUnwrap(library.record(legacyRef))
        let mapping = try XCTUnwrap(record.mapping)
        XCTAssertEqual(mapping.engine, .stableDiffusion)
        XCTAssertNil(mapping.mlx)
        XCTAssertEqual(library.readinessKey(record, .textToImage), expectedKey,
                       "Legacy stable-diffusion.cpp readiness key must remain byte-for-byte identical")
        XCTAssertTrue(library.isReady(record, .textToImage),
                      "Legacy Ready record must stay Ready after upgrade without re-checking")

        // Re-encoding a stableDiffusion mapping must omit "mlx".
        let encoded = try JSONEncoder().encode(mapping)
        let dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(dict["mlx"])
    }

    // MARK: - 2. Manifest, sharded safetensors, & tokenizer mounting

    func testShardedManifestAndSameBasenameTokenizersValidateAndMountCleanly() throws {
        let manifest = makeTestFLUXManifest()
        let requiredPaths = Set(manifest.requiredPaths)
        XCTAssertNil(
            MLXManifestValidator.structuralProblem(
                manifest,
                installed: requiredPaths,
                operations: [.textToImage, .referenceImage, .refineFrame],
                inputs: [.referenceImage],
                settings: .init(steps: 4, cfgScale: 1)
            )
        )

        // Build verified blobs on disk with 2-shard transformer + index + quantized scales/biases + 2 same-basename tokenizers.
        var sources: [String: URL] = [:]
        func blobURL(_ name: String) -> URL { tempRoot.appending(path: "blobs/\(name)") }

        let s0 = blobURL("t_shard0.safetensors")
        try writeSafetensors(to: s0, tensors: [
            "x_embedder.weight": ("U32", [16, 8], Data(repeating: 1, count: 16 * 8 * 4)),
            "x_embedder.scales": ("F16", [16, 1], Data(repeating: 0, count: 16 * 2)),
            "x_embedder.biases": ("F16", [16, 1], Data(repeating: 0, count: 16 * 2)),
        ])
        let s1 = blobURL("t_shard1.safetensors")
        try writeSafetensors(to: s1, tensors: [
            "proj_out.weight": ("U32", [16, 8], Data(repeating: 2, count: 16 * 8 * 4)),
            "proj_out.scales": ("F16", [16, 1], Data(repeating: 0, count: 16 * 2)),
            "proj_out.biases": ("F16", [16, 1], Data(repeating: 0, count: 16 * 2)),
        ])
        let indexURL = blobURL("t_index.json")
        let indexObj: [String: Any] = [
            "weight_map": [
                "x_embedder.weight": "0.safetensors",
                "x_embedder.scales": "0.safetensors",
                "x_embedder.biases": "0.safetensors",
                "proj_out.weight": "1.safetensors",
                "proj_out.scales": "1.safetensors",
                "proj_out.biases": "1.safetensors",
            ]
        ]
        try JSONSerialization.data(withJSONObject: indexObj).write(to: indexURL)

        let vaeURL = blobURL("vae.safetensors")
        try writeSafetensors(to: vaeURL, tensors: [
            "decoder.conv_in.weight": ("F32", [4, 4, 1, 1], float32Data([Float](repeating: 0.1, count: 16))),
        ])
        let clipURL = blobURL("clip.safetensors")
        try writeSafetensors(to: clipURL, tensors: [
            "text_model.final_layer_norm.weight": ("F32", [16], float32Data([Float](repeating: 1, count: 16))),
        ])
        let t5URL = blobURL("t5.safetensors")
        try writeSafetensors(to: t5URL, tensors: [
            "final_layer_norm.weight": ("F32", [16], float32Data([Float](repeating: 1, count: 16))),
        ])

        let tCfg = blobURL("t_cfg.json"); try Data("{}".utf8).write(to: tCfg)
        let vCfg = blobURL("v_cfg.json"); try Data("{}".utf8).write(to: vCfg)
        let tok1 = blobURL("tok1_json"); try Data("{\"name\":\"clip\"}".utf8).write(to: tok1)
        let tok1Cfg = blobURL("tok1_cfg"); try Data("{\"tokenizer_class\":\"CLIPTokenizer\"}".utf8).write(to: tok1Cfg)
        let tok1Merges = blobURL("tok1_merges"); try Data("#version: 0.2\n".utf8).write(to: tok1Merges)
        let tok2 = blobURL("tok2_json"); try Data("{\"name\":\"t5\"}".utf8).write(to: tok2)
        let tok2Cfg = blobURL("tok2_cfg"); try Data("{\"tokenizer_class\":\"T5Tokenizer\"}".utf8).write(to: tok2Cfg)

        sources = [
            "transformer/config.json": tCfg,
            "transformer/model.safetensors.index.json": indexURL,
            "transformer/0.safetensors": s0,
            "transformer/1.safetensors": s1,
            "vae/config.json": vCfg,
            "vae/0.safetensors": vaeURL,
            "text_encoder/0.safetensors": clipURL,
            "text_encoder_2/0.safetensors": t5URL,
            "tokenizer/tokenizer.json": tok1,
            "tokenizer/tokenizer_config.json": tok1Cfg,
            "tokenizer/merges.txt": tok1Merges,
            "tokenizer_2/tokenizer.json": tok2,
            "tokenizer_2/tokenizer_config.json": tok2Cfg,
        ]

        let validated = try MLXManifestValidator.validateOnDisk(manifest, sources: sources)
        XCTAssertEqual(validated.count, 4)
        XCTAssertNotNil(validated[.transformer]?.tensors["x_embedder.weight"])
        XCTAssertNotNil(validated[.transformer]?.tensors["proj_out.weight"])

        // Mount both same-basename tokenizers simultaneously without collision.
        let mountDir: URL
        do {
            let mount = try MLXTokenizerMount(tokenizers: manifest.tokenizers, sources: sources)
            let clipFolder = try mount.folder(for: .clipL)
            let t5Folder = try mount.folder(for: .t5xxl)
            XCTAssertNotEqual(clipFolder, t5Folder)
            let clipText = try String(contentsOf: clipFolder.appending(path: "tokenizer.json"), encoding: .utf8)
            let t5Text = try String(contentsOf: t5Folder.appending(path: "tokenizer.json"), encoding: .utf8)
            XCTAssertTrue(clipText.contains("\"clip\""))
            XCTAssertTrue(t5Text.contains("\"t5\""))
            XCTAssertTrue(FileManager.default.fileExists(atPath: clipFolder.appending(path: "merges.txt").path))
            mountDir = clipFolder.deletingLastPathComponent()
        }
        // Temp directory is cleaned up when mount goes out of scope.
        XCTAssertFalse(FileManager.default.fileExists(atPath: mountDir.path))

        // Removing shard 1 fails with an error naming the offending shard.
        var missingShard = sources
        missingShard.removeValue(forKey: "transformer/1.safetensors")
        XCTAssertThrowsError(try MLXManifestValidator.validateOnDisk(manifest, sources: missingShard)) { error in
            XCTAssertTrue(error.localizedDescription.contains("transformer/1.safetensors"), "Unexpected error: \(error)")
        }

        // Swapping shard 1 with shard 0 causes duplicate tensor error naming shard 1.
        var swappedShard = sources
        swappedShard["transformer/1.safetensors"] = s0
        XCTAssertThrowsError(try MLXManifestValidator.validateOnDisk(manifest, sources: swappedShard)) { error in
            XCTAssertTrue(error.localizedDescription.contains("transformer/1.safetensors") || error.localizedDescription.contains("Duplicate"),
                          "Unexpected error: \(error)")
        }

        // Unsupported dtype (F64) is rejected.
        let badDTypeURL = blobURL("bad_dtype.safetensors")
        try writeSafetensors(to: badDTypeURL, tensors: [
            "decoder.conv_in.weight": ("F64", [2], Data(repeating: 0, count: 16)),
        ])
        var badDTypeSources = sources
        badDTypeSources["vae/0.safetensors"] = badDTypeURL
        XCTAssertThrowsError(try MLXManifestValidator.validateOnDisk(manifest, sources: badDTypeSources)) { error in
            XCTAssertTrue(error.localizedDescription.contains("F64"), "Unexpected error: \(error)")
        }

        // Missing quantization scales/biases for a quantized uint32 weight is rejected.
        let badQuantURL = blobURL("bad_quant.safetensors")
        try writeSafetensors(to: badQuantURL, tensors: [
            "text_model.encoder.weight": ("U32", [8, 2], Data(repeating: 1, count: 8 * 2 * 4)),
        ])
        var badQuantSources = sources
        badQuantSources["text_encoder/0.safetensors"] = badQuantURL
        XCTAssertThrowsError(try MLXManifestValidator.validateOnDisk(manifest, sources: badQuantSources)) { error in
            XCTAssertTrue(error.localizedDescription.contains("scales") || error.localizedDescription.contains("biases"),
                          "Unexpected error: \(error)")
        }
    }

    func testManifestRejectsPathTraversalAndUnsupportedWave2Architecture() {
        XCTAssertFalse(MLXManifestValidator.isSafeRelativePath("../secret.safetensors"))
        XCTAssertFalse(MLXManifestValidator.isSafeRelativePath("/etc/passwd"))
        XCTAssertFalse(MLXManifestValidator.isSafeRelativePath("a//b.safetensors"))
        XCTAssertTrue(MLXManifestValidator.isSafeRelativePath("transformer/0.safetensors"))

        var traversal = makeTestFLUXManifest()
        traversal.components[0].weightFiles = ["../escape.safetensors"]
        let problem = MLXManifestValidator.structuralProblem(
            traversal,
            installed: Set(traversal.requiredPaths),
            operations: [.textToImage],
            inputs: [],
            settings: .init(steps: 4, cfgScale: 1)
        )
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem!.lowercased().contains("unsafe path"))

        var wave2 = makeTestFLUXManifest()
        wave2.recipe.architecture = .flux1Dev
        let wave2Problem = MLXManifestValidator.structuralProblem(
            wave2,
            installed: Set(wave2.requiredPaths),
            operations: [.textToImage],
            inputs: [],
            settings: .init(steps: 20, cfgScale: 1)
        )
        XCTAssertNotNil(wave2Problem)
        XCTAssertTrue(wave2Problem!.contains("not yet implemented"))
    }

    // MARK: - 3. Key determinism, invalidation, & CLI-free MLX readiness

    @MainActor
    func testMLXReadinessKeyIsOrderIndependentAndInvalidatesOnEveryRelevantChange() throws {
        let base = makeTestFLUXManifest(bits: 4, groupSize: 64, scheduler: "rectified-flow-euler")
        let files = base.requiredPaths.map { path in
            let bytes = Data(path.utf8)
            return LocalModelFile(path: path, size: Int64(bytes.count), sha256: VideoStoryboard.hash(bytes), origin: "repo@rev1")
        }
        let settings = EngineMapping.Settings(steps: 4, cfgScale: 1)

        // Reordering components, tokenizers, and weightFiles must NOT change the fingerprint or readinessKey.
        var reordered = base
        reordered.components.reverse()
        reordered.components[reordered.components.firstIndex(where: { $0.role == .transformer })!].weightFiles.reverse()
        reordered.tokenizers.reverse()
        reordered.tokenizers[0].files.reverse()

        let fpBase = base.deterministicFingerprint(files: files, settings: settings, operations: [.textToImage], inputs: [.referenceImage])
        let fpReordered = reordered.deterministicFingerprint(files: files, settings: settings, operations: [.textToImage], inputs: [.referenceImage])
        XCTAssertEqual(fpBase, fpReordered)

        // Changing quantization bits, groupSize, scheduler, or one shard digest MUST invalidate the key.
        let fp8Bit = makeTestFLUXManifest(bits: 8, groupSize: 64).deterministicFingerprint(files: files, settings: settings, operations: [.textToImage], inputs: [.referenceImage])
        let fpG128 = makeTestFLUXManifest(bits: 4, groupSize: 128).deterministicFingerprint(files: files, settings: settings, operations: [.textToImage], inputs: [.referenceImage])
        let fpSched = makeTestFLUXManifest(bits: 4, groupSize: 64, scheduler: "ltx-distilled-euler").deterministicFingerprint(files: files, settings: settings, operations: [.textToImage], inputs: [.referenceImage])
        XCTAssertNotEqual(fpBase, fp8Bit)
        XCTAssertNotEqual(fpBase, fpG128)
        XCTAssertNotEqual(fpBase, fpSched)

        var mutatedFiles = files
        mutatedFiles[0] = LocalModelFile(path: files[0].path, size: 100, sha256: "deadbeef", origin: "repo@rev1")
        let fpMutated = base.deterministicFingerprint(files: mutatedFiles, settings: settings, operations: [.textToImage], inputs: [.referenceImage])
        XCTAssertNotEqual(fpBase, fpMutated)

        // MLX model marked Ready passes MediaChoices.problem without requiring sd-cli.
        let blobsDir = tempRoot.appending(path: "blobs")
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        for f in files {
            let url = blobsDir.appending(path: f.blob)
            try Data(f.path.utf8).write(to: url)
            try IntegrityMarker.write(url, key: f.integrityKey)
        }
        let mapping = EngineMapping(
            engine: .mlx,
            components: [],
            settings: settings,
            operations: [.textToImage, .referenceImage, .refineFrame],
            inputs: [.referenceImage],
            origin: .builtIn("FLUX.1 schnell · Apple MLX"),
            mlx: base
        )
        XCTAssertFalse(mapping.requiresCLI)

        var record = LocalModelRecord(
            ref: LocalModelRef(repo: MLXCatalog.flux1SchnellRepo, revision: MLXCatalog.flux1SchnellRevision, variant: MLXCatalog.flux1SchnellVariant),
            group: .image,
            title: "FLUX.1 schnell · MLX 4-bit",
            pipelineTag: "text-to-image",
            gated: false,
            files: files,
            hasCard: false,
            installed: true,
            mapping: mapping
        )
        let library = LocalModelLibrary(root: tempRoot)
        let key = library.readinessKey(record, .textToImage)
        XCTAssertTrue(key.hasPrefix("mlx|textToImage|\(MLXCatalog.flux1SchnellRevision)|\(MLXEngineBuild.version)|"))
        record.readiness[.textToImage] = OperationReadiness(state: .ready, key: key, seconds: 1.0, peakMemory: 1_000_000)
        try JSONEncoder().encode([record]).write(to: tempRoot.appending(path: "library.json"))

        let reloaded = LocalModelLibrary(root: tempRoot)
        let loadedRecord = try XCTUnwrap(reloaded.record(record.ref))
        XCTAssertTrue(reloaded.isReady(loadedRecord, .textToImage))

        let suite = "mlx-choices-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let choices = MediaChoices(defaults: UserDefaults(suiteName: suite)!, library: reloaded)
        let choice = MediaChoice.image(StoryboardImageModel(provider: .local, model: nil, localModel: record.ref))
        XCTAssertNil(choices.problem(choice, .textToImage), "Ready MLX model must never be blocked by missing sd-cli")
    }

    // MARK: - 4. Golden numerical parity: CLIP-L & T5-XXL

    func testCLIPTextEncoderCausalMaskQuickGELUAndPooledEOSParity() throws {
        let cfg = MLXCLIPConfig(vocabSize: 32, hiddenSize: 16, intermediateSize: 32, numLayers: 1, numHeads: 4, maxPositionEmbeddings: 8)
        var t: [String: MLXArray] = [
            "text_model.embeddings.token_embedding.weight": detArray([cfg.vocabSize, cfg.hiddenSize], seed: 1, scale: 0.2),
            "text_model.embeddings.position_embedding.weight": detArray([cfg.maxPositionEmbeddings, cfg.hiddenSize], seed: 2, scale: 0.1),
            "text_model.encoder.layers.0.layer_norm1.weight": MLXArray.ones([cfg.hiddenSize]),
            "text_model.encoder.layers.0.layer_norm1.bias": MLXArray.zeros([cfg.hiddenSize]),
            "text_model.encoder.layers.0.self_attn.q_proj.weight": detArray([cfg.hiddenSize, cfg.hiddenSize], seed: 3),
            "text_model.encoder.layers.0.self_attn.q_proj.bias": detArray([cfg.hiddenSize], seed: 4, scale: 0.01),
            "text_model.encoder.layers.0.self_attn.k_proj.weight": detArray([cfg.hiddenSize, cfg.hiddenSize], seed: 5),
            "text_model.encoder.layers.0.self_attn.k_proj.bias": detArray([cfg.hiddenSize], seed: 6, scale: 0.01),
            "text_model.encoder.layers.0.self_attn.v_proj.weight": detArray([cfg.hiddenSize, cfg.hiddenSize], seed: 7),
            "text_model.encoder.layers.0.self_attn.v_proj.bias": detArray([cfg.hiddenSize], seed: 8, scale: 0.01),
            "text_model.encoder.layers.0.self_attn.out_proj.weight": detArray([cfg.hiddenSize, cfg.hiddenSize], seed: 9),
            "text_model.encoder.layers.0.self_attn.out_proj.bias": detArray([cfg.hiddenSize], seed: 10, scale: 0.01),
            "text_model.encoder.layers.0.layer_norm2.weight": MLXArray.ones([cfg.hiddenSize]),
            "text_model.encoder.layers.0.layer_norm2.bias": MLXArray.zeros([cfg.hiddenSize]),
            "text_model.encoder.layers.0.mlp.fc1.weight": detArray([cfg.intermediateSize, cfg.hiddenSize], seed: 11),
            "text_model.encoder.layers.0.mlp.fc1.bias": detArray([cfg.intermediateSize], seed: 12, scale: 0.01),
            "text_model.encoder.layers.0.mlp.fc2.weight": detArray([cfg.hiddenSize, cfg.intermediateSize], seed: 13),
            "text_model.encoder.layers.0.mlp.fc2.bias": detArray([cfg.hiddenSize], seed: 14, scale: 0.01),
            "text_model.final_layer_norm.weight": MLXArray.ones([cfg.hiddenSize]),
            "text_model.final_layer_norm.bias": MLXArray.zeros([cfg.hiddenSize]),
        ]
        let encoder = MLXCLIPTextEncoder(weights: MLXWeightStore(tensors: t, computeDType: .float32), config: cfg)

        let idsA = MLXArray([Int32(1), 5, 9, 2, 0], [1, 5])
        let idsB = MLXArray([Int32(1), 5, 9, 20, 25], [1, 5])
        let (hA, pA) = try encoder.forward(inputIDs: idsA, eosIndices: [3])
        let (hB, _) = try encoder.forward(inputIDs: idsB, eosIndices: [3])
        eval(hA, pA, hB)

        // Causal invariant: tokens 0..2 must be IDENTICAL regardless of changes at tokens 3..4.
        XCTAssertLessThan(maxAbsDiff(hA[0..., 0 ..< 3, 0...], hB[0..., 0 ..< 3, 0...]), 1e-5)
        // Token 3 changed, so hidden state at index 3 must differ.
        XCTAssertGreaterThan(maxAbsDiff(hA[0..., 3 ..< 4, 0...], hB[0..., 3 ..< 4, 0...]), 1e-4)
        // Pooled output must equal hidden state at eosIndex = 3.
        XCTAssertLessThan(maxAbsDiff(pA[0], hA[0, 3, 0...]), 1e-6)
        // QuickGELU formula check.
        let sample = MLXArray([Float(-2.0), -0.5, 0.0, 0.5, 2.0])
        let expectedQG = sample * (1.0 / (1.0 + exp(-1.702 * sample)))
        XCTAssertLessThan(maxAbsDiff(MLXOps.quickGelu(sample), expectedQG), 1e-6)
        t.removeAll()
    }

    func testT5RelativeBucketsMfluxVsHFParityAndQuantized4BitParity() throws {
        // Verify exact HF T5 bidirectional relative position buckets.
        let buckets = MLXT5Encoder.relativePositionBuckets(queryLength: 4, keyLength: 4, numBuckets: 32, maxDistance: 128)
        eval(buckets)
        let flat = buckets.asArray(Int32.self)
        XCTAssertEqual(flat[0 * 4 + 0], 0)
        XCTAssertEqual(flat[0 * 4 + 1], 17)
        XCTAssertEqual(flat[0 * 4 + 2], 18)
        XCTAssertEqual(flat[2 * 4 + 0], 2)
        XCTAssertEqual(flat[3 * 4 + 0], 3)

        let cfg = MLXT5Config(vocabSize: 32, dModel: 64, dKV: 16, dFF: 128, numLayers: 1, numHeads: 4,
                              relativeAttentionNumBuckets: 32, relativeAttentionMaxDistance: 128)
        let shared = detArray([cfg.vocabSize, cfg.dModel], seed: 21, scale: 0.2)
        let relBias = detArray([cfg.relativeAttentionNumBuckets, cfg.numHeads], seed: 22, scale: 0.1)
        let ln0 = MLXArray.ones([cfg.dModel])
        let wQ = detArray([cfg.dModel, cfg.dModel], seed: 23)
        let wK = detArray([cfg.dModel, cfg.dModel], seed: 24)
        let wV = detArray([cfg.dModel, cfg.dModel], seed: 25)
        let wO = detArray([cfg.dModel, cfg.dModel], seed: 26)
        let ln1 = MLXArray.ones([cfg.dModel])
        let wi0 = detArray([cfg.dFF, cfg.dModel], seed: 27)
        let wi1 = detArray([cfg.dFF, cfg.dModel], seed: 28)
        let wo = detArray([cfg.dModel, cfg.dFF], seed: 29)
        let finalLN = MLXArray.ones([cfg.dModel])

        let mfluxWeights: [String: MLXArray] = [
            "shared.weight": shared,
            "t5_blocks.0.attention.SelfAttention.relative_attention_bias.weight": relBias,
            "t5_blocks.0.attention.layer_norm.weight": ln0,
            "t5_blocks.0.attention.SelfAttention.q.weight": wQ,
            "t5_blocks.0.attention.SelfAttention.k.weight": wK,
            "t5_blocks.0.attention.SelfAttention.v.weight": wV,
            "t5_blocks.0.attention.SelfAttention.o.weight": wO,
            "t5_blocks.0.ff.layer_norm.weight": ln1,
            "t5_blocks.0.ff.DenseReluDense.wi_0.weight": wi0,
            "t5_blocks.0.ff.DenseReluDense.wi_1.weight": wi1,
            "t5_blocks.0.ff.DenseReluDense.wo.weight": wo,
            "final_layer_norm.weight": finalLN,
        ]
        let hfWeights: [String: MLXArray] = [
            "shared.weight": shared,
            "encoder.block.0.layer.0.SelfAttention.relative_attention_bias.weight": relBias,
            "encoder.block.0.layer.0.layer_norm.weight": ln0,
            "encoder.block.0.layer.0.SelfAttention.q.weight": wQ,
            "encoder.block.0.layer.0.SelfAttention.k.weight": wK,
            "encoder.block.0.layer.0.SelfAttention.v.weight": wV,
            "encoder.block.0.layer.0.SelfAttention.o.weight": wO,
            "encoder.block.0.layer.1.layer_norm.weight": ln1,
            "encoder.block.0.layer.1.DenseReluDense.wi_0.weight": wi0,
            "encoder.block.0.layer.1.DenseReluDense.wi_1.weight": wi1,
            "encoder.block.0.layer.1.DenseReluDense.wo.weight": wo,
            "encoder.final_layer_norm.weight": finalLN,
        ]

        let ids = MLXArray([Int32(3), 7, 11, 0], [1, 4])
        let mask = MLXArray([Int32(1), 1, 1, 0], [1, 4])
        let outMflux = try MLXT5Encoder(weights: MLXWeightStore(tensors: mfluxWeights, computeDType: .float32), config: cfg)
            .forward(inputIDs: ids, attentionMask: mask)
        let outHF = try MLXT5Encoder(weights: MLXWeightStore(tensors: hfWeights, computeDType: .float32), config: cfg)
            .forward(inputIDs: ids, attentionMask: mask)
        eval(outMflux, outHF)
        XCTAssertLessThan(maxAbsDiff(outMflux, outHF), 1e-5, "mflux and HF T5 layouts must produce identical outputs")

        // Quantize linear projections to 4-bit (groupSize 64) and verify quantized forward matches float forward closely.
        var quantWeights = mfluxWeights
        for key in ["t5_blocks.0.attention.SelfAttention.q", "t5_blocks.0.attention.SelfAttention.k",
                    "t5_blocks.0.attention.SelfAttention.v", "t5_blocks.0.attention.SelfAttention.o",
                    "t5_blocks.0.ff.DenseReluDense.wi_0", "t5_blocks.0.ff.DenseReluDense.wi_1",
                    "t5_blocks.0.ff.DenseReluDense.wo"] {
            let (qw, scales, biases) = MLX.quantized(mfluxWeights[key + ".weight"]!, groupSize: 64, bits: 4)
            quantWeights[key + ".weight"] = qw
            quantWeights[key + ".scales"] = scales
            quantWeights[key + ".biases"] = biases
        }
        let qStore = MLXWeightStore(tensors: quantWeights, quantization: .init(bits: 4, groupSize: 64), computeDType: .float32)
        let outQuant = try MLXT5Encoder(weights: qStore, config: cfg).forward(inputIDs: ids, attentionMask: mask)
        eval(outQuant)
        XCTAssertLessThan(maxAbsDiff(outMflux, outQuant), 0.15, "4-bit quantized T5 forward should track float32 reference")
    }

    // MARK: - 5. Golden parity: FLUX.1 schnell transformer, VAE tiling, & rectified-flow sampler

    func testFluxPackUnpackRoPEForwardVAETilingAndSampler() throws {
        // Pack/unpack exact roundtrip.
        let latents = detArray([1, 4, 6, 16], seed: 30, scale: 1.0)
        let packed = MLXFluxTransformer.packLatents(latents)
        XCTAssertEqual(packed.shape, [1, 6, 64])
        let unpacked = MLXFluxTransformer.unpackLatents(packed, latentHeight: 4, latentWidth: 6)
        XCTAssertEqual(unpacked.shape, latents.shape)
        XCTAssertLessThan(maxAbsDiff(latents, unpacked), 1e-6)

        // 3D RoPE norm preservation.
        let ids = MLXFluxTransformer.positionIDs(textLength: 3, patchHeight: 2, patchWidth: 2)
        let (cosR, sinR) = MLXFluxTransformer.rotaryEmbeddings(ids: ids, axesDims: [4, 4, 8])
        let q = detArray([1, 2, 7, 16], seed: 31, scale: 1.0)
        let qRot = MLXFluxTransformer.applyRoPE(q, cos: cosR, sin: sinR)
        let normBefore = sqrt(sum(q * q, axis: -1))
        let normAfter = sqrt(sum(qRot * qRot, axis: -1))
        XCTAssertLessThan(maxAbsDiff(normBefore, normAfter), 1e-5, "3D RoPE must be an orthogonal rotation")

        // Tiny FLUX transformer (1 double block + 1 single block) end-to-end forward + rectified-flow sampler.
        let cfg = MLXFluxConfig(
            inChannels: 64, hiddenSize: 32, numHeads: 2, headDim: 16,
            jointAttentionDim: 24, pooledProjectionDim: 16,
            numDoubleBlocks: 1, numSingleBlocks: 1,
            axesDimsRope: [4, 4, 8], ropeTheta: 10_000, mlpRatio: 2, guidanceEmbeds: false
        )
        let d = cfg.hiddenSize
        let mlpDim = d * cfg.mlpRatio
        let w: [String: MLXArray] = [
            "x_embedder.weight": detArray([d, cfg.inChannels], seed: 40),
            "context_embedder.weight": detArray([d, cfg.jointAttentionDim], seed: 41),
            "time_text_embed.timestep_embedder.linear_1.weight": detArray([d, 256], seed: 42),
            "time_text_embed.timestep_embedder.linear_2.weight": detArray([d, d], seed: 43),
            "time_text_embed.text_embedder.linear_1.weight": detArray([d, cfg.pooledProjectionDim], seed: 44),
            "time_text_embed.text_embedder.linear_2.weight": detArray([d, d], seed: 45),
            // Double block 0
            "transformer_blocks.0.norm1.linear.weight": detArray([6 * d, d], seed: 46),
            "transformer_blocks.0.norm1_context.linear.weight": detArray([6 * d, d], seed: 47),
            "transformer_blocks.0.attn.to_q.weight": detArray([d, d], seed: 48),
            "transformer_blocks.0.attn.to_k.weight": detArray([d, d], seed: 49),
            "transformer_blocks.0.attn.to_v.weight": detArray([d, d], seed: 50),
            "transformer_blocks.0.attn.norm_q.weight": MLXArray.ones([cfg.headDim]),
            "transformer_blocks.0.attn.norm_k.weight": MLXArray.ones([cfg.headDim]),
            "transformer_blocks.0.attn.add_q_proj.weight": detArray([d, d], seed: 51),
            "transformer_blocks.0.attn.add_k_proj.weight": detArray([d, d], seed: 52),
            "transformer_blocks.0.attn.add_v_proj.weight": detArray([d, d], seed: 53),
            "transformer_blocks.0.attn.norm_added_q.weight": MLXArray.ones([cfg.headDim]),
            "transformer_blocks.0.attn.norm_added_k.weight": MLXArray.ones([cfg.headDim]),
            "transformer_blocks.0.attn.to_out.0.weight": detArray([d, d], seed: 54),
            "transformer_blocks.0.attn.to_add_out.weight": detArray([d, d], seed: 55),
            "transformer_blocks.0.ff.linear1.weight": detArray([mlpDim, d], seed: 56),
            "transformer_blocks.0.ff.linear2.weight": detArray([d, mlpDim], seed: 57),
            "transformer_blocks.0.ff_context.linear1.weight": detArray([mlpDim, d], seed: 58),
            "transformer_blocks.0.ff_context.linear2.weight": detArray([d, mlpDim], seed: 59),
            // Single block 0
            "single_transformer_blocks.0.norm.linear.weight": detArray([3 * d, d], seed: 60),
            "single_transformer_blocks.0.proj_mlp.weight": detArray([mlpDim, d], seed: 61),
            "single_transformer_blocks.0.attn.to_q.weight": detArray([d, d], seed: 62),
            "single_transformer_blocks.0.attn.to_k.weight": detArray([d, d], seed: 63),
            "single_transformer_blocks.0.attn.to_v.weight": detArray([d, d], seed: 64),
            "single_transformer_blocks.0.attn.norm_q.weight": MLXArray.ones([cfg.headDim]),
            "single_transformer_blocks.0.attn.norm_k.weight": MLXArray.ones([cfg.headDim]),
            "single_transformer_blocks.0.proj_out.weight": detArray([d, d + mlpDim], seed: 65),
            // Final norm + proj_out
            "norm_out.linear.weight": detArray([2 * d, d], seed: 66),
            "proj_out.weight": detArray([cfg.inChannels, d], seed: 67),
        ]
        let flux = MLXFluxTransformer(weights: MLXWeightStore(tensors: w, computeDType: .float32), config: cfg)
        let enc = detArray([1, 3, cfg.jointAttentionDim], seed: 68)
        let pooled = detArray([1, cfg.pooledProjectionDim], seed: 69)

        // Exact rectified-flow mixing check.
        let z0 = detArray([1, 4, 4, 16], seed: 70, scale: 1.0)
        let noise = detArray([1, 4, 4, 16], seed: 71, scale: 1.0)
        let mixed = MLXFluxSampler.mixRectifiedFlow(cleanLatents: z0, noise: noise, sigmaStart: 0.75)
        XCTAssertLessThan(maxAbsDiff(mixed, 0.25 * z0 + 0.75 * noise), 1e-6)

        // Sample img2img (referenceImage) deterministically.
        final class CounterBox: @unchecked Sendable { var count = 0 }
        let box = CounterBox()
        let sampled = try MLXFluxSampler.sample(
            transformer: flux, t5Embeddings: enc, clipPooled: pooled,
            latentHeight: 4, latentWidth: 4, steps: 2, seed: 42,
            cleanLatents: z0, strength: 0.75
        ) { done, total in
            box.count += 1
            XCTAssertEqual(total, 2)
            XCTAssertGreaterThanOrEqual(done, 1)
        }
        eval(sampled)
        XCTAssertEqual(sampled.shape, [1, 4, 4, 16])
        XCTAssertEqual(box.count, 2)
        try MLXMemorySafety.assertFinite(sampled, label: "FLUX tiny sample")

        // Tiny FLUX VAE tiled vs untiled decode parity (OHWI layout matching mflux VAE).
        let vaeCfg = MLXFluxVAEConfig(inChannels: 3, outChannels: 3, latentChannels: 4,
                                      blockOutChannels: [8], layersPerBlock: 0, normNumGroups: 4)
        var vw: [String: MLXArray] = [
            "decoder.conv_in.weight": detArray([8, 3, 3, 4], seed: 80, scale: 0.05),
            "decoder.conv_in.bias": MLXArray.zeros([8]),
            "decoder.conv_norm_out.weight": MLXArray.ones([8]),
            "decoder.conv_norm_out.bias": MLXArray.zeros([8]),
            "decoder.conv_out.weight": detArray([3, 3, 3, 8], seed: 81, scale: 0.05),
            "decoder.conv_out.bias": MLXArray.zeros([3]),
        ]
        func addResnet(_ prefix: String, seed: Int) {
            vw["\(prefix).norm1.weight"] = MLXArray.ones([8])
            vw["\(prefix).norm1.bias"] = MLXArray.zeros([8])
            vw["\(prefix).conv1.weight"] = detArray([8, 3, 3, 8], seed: seed, scale: 0.02)
            vw["\(prefix).conv1.bias"] = MLXArray.zeros([8])
            vw["\(prefix).norm2.weight"] = MLXArray.ones([8])
            vw["\(prefix).norm2.bias"] = MLXArray.zeros([8])
            vw["\(prefix).conv2.weight"] = detArray([8, 3, 3, 8], seed: seed + 1, scale: 0.02)
            vw["\(prefix).conv2.bias"] = MLXArray.zeros([8])
        }
        addResnet("decoder.mid_block.resnets.0", seed: 82)
        addResnet("decoder.mid_block.resnets.1", seed: 84)
        addResnet("decoder.up_blocks.0.resnets.0", seed: 86)
        vw["decoder.mid_block.attentions.0.group_norm.weight"] = MLXArray.ones([8])
        vw["decoder.mid_block.attentions.0.group_norm.bias"] = MLXArray.zeros([8])
        vw["decoder.mid_block.attentions.0.to_q.weight"] = detArray([8, 8], seed: 88, scale: 0.02)
        vw["decoder.mid_block.attentions.0.to_k.weight"] = detArray([8, 8], seed: 89, scale: 0.02)
        vw["decoder.mid_block.attentions.0.to_v.weight"] = detArray([8, 8], seed: 90, scale: 0.02)
        vw["decoder.mid_block.attentions.0.to_out.0.weight"] = detArray([8, 8], seed: 91, scale: 0.02)

        let vae = MLXFluxVAE(weights: MLXWeightStore(tensors: vw, convLayout: .ohwi, computeDType: .float32), config: vaeCfg)
        // Center-tap-only 3x3 convs (no border zero-padding mismatch) verify exact tile coordinate & feather math (< 1e-5).
        var vwCenter = vw
        for (k, v) in vw where v.ndim == 4 {
            var maskArr = [Float](repeating: 0, count: 9)
            maskArr[4] = 1.0
            let centerMask = MLXArray(maskArr, [1, 3, 3, 1])
            vwCenter[k] = v * centerMask
        }
        let vaeCenter = MLXFluxVAE(weights: MLXWeightStore(tensors: vwCenter, convLayout: .ohwi, computeDType: .float32), config: vaeCfg)
        let uniformLat = MLXArray.full([1, 8, 8, 4], values: MLXArray(Float(0.25)))
        let untiledUniform = try vaeCenter.decode(uniformLat, tiled: false)
        let tiledUniform = try vaeCenter.decode(uniformLat, tiled: true, tileLatentSize: 5, tileOverlap: 2)
        eval(untiledUniform, tiledUniform)
        XCTAssertEqual(untiledUniform.shape, tiledUniform.shape)
        XCTAssertLessThan(maxAbsDiff(untiledUniform, tiledUniform), 1e-5, "Tiled VAE feather blending must be exact (< 1e-5)")

        let smallLat = detArray([1, 8, 8, 4], seed: 92, scale: 0.2)
        let untiled = try vae.decode(smallLat, tiled: false)
        let tiled = try vae.decode(smallLat, tiled: true, tileLatentSize: 5, tileOverlap: 2)
        eval(untiled, tiled)
        XCTAssertEqual(untiled.shape, tiled.shape)
        XCTAssertLessThan(maxAbsDiff(untiled, tiled), 0.2, "Tiled VAE decode must track untiled decode on random latents")
    }

    // MARK: - 6. Golden parity: LTX-Video 2B Distilled transformer, .startFrame mask, & streaming causal VAE

    func testLTXVideoTransformerStartFrameLockAndStreamingCausalVAE() throws {
        let cfg = MLXLTXTransformerConfig(
            inChannels: 8, outChannels: 8, numHeads: 2, headDim: 16, numLayers: 1, captionChannels: 16
        )
        let d = cfg.hiddenSize
        let w: [String: MLXArray] = [
            "patchify_proj.weight": detArray([d, cfg.inChannels], seed: 100),
            "adaln_single.emb.timestep_embedder.linear_1.weight": detArray([d, 256], seed: 101),
            "adaln_single.emb.timestep_embedder.linear_2.weight": detArray([d, d], seed: 102),
            "adaln_single.linear.weight": detArray([6 * d, d], seed: 103),
            "caption_projection.linear_1.weight": detArray([d, cfg.captionChannels], seed: 104),
            "caption_projection.linear_2.weight": detArray([d, d], seed: 105),
            "transformer_blocks.0.scale_shift_table": detArray([6, d], seed: 106, scale: 0.01),
            "transformer_blocks.0.attn1.to_q.weight": detArray([d, d], seed: 107),
            "transformer_blocks.0.attn1.to_k.weight": detArray([d, d], seed: 108),
            "transformer_blocks.0.attn1.to_v.weight": detArray([d, d], seed: 109),
            "transformer_blocks.0.attn1.q_norm.weight": MLXArray.ones([d]),
            "transformer_blocks.0.attn1.k_norm.weight": MLXArray.ones([d]),
            "transformer_blocks.0.attn1.to_out.0.weight": detArray([d, d], seed: 110),
            "transformer_blocks.0.attn2.to_q.weight": detArray([d, d], seed: 111),
            "transformer_blocks.0.attn2.to_k.weight": detArray([d, d], seed: 112),
            "transformer_blocks.0.attn2.to_v.weight": detArray([d, d], seed: 113),
            "transformer_blocks.0.attn2.q_norm.weight": MLXArray.ones([d]),
            "transformer_blocks.0.attn2.k_norm.weight": MLXArray.ones([d]),
            "transformer_blocks.0.attn2.to_out.0.weight": detArray([d, d], seed: 114),
            "transformer_blocks.0.ff.net.0.proj.weight": detArray([d * 2, d], seed: 115),
            "transformer_blocks.0.ff.net.2.weight": detArray([d, d * 2], seed: 116),
            "scale_shift_table": detArray([2, d], seed: 117, scale: 0.01),
            "proj_out.weight": detArray([cfg.outChannels, d], seed: 118),
        ]
        let ltx = MLXLTXTransformer(config: cfg, store: MLXWeightStore(tensors: w, computeDType: .float32))

        // Verify 3D RoPE norm preservation with causal temporal coordinates.
        let freqs = ltx.rotaryEmbeddings(numFrames: 2, height: 2, width: 2, temporalCompression: 8, fps: 24.0, spatialScale: 32.0)
        let qVec = detArray([1, 8, d], seed: 119, scale: 1.0)
        let qRot = MLXLTXTransformer.applyRotary(qVec, freqs: freqs)
        XCTAssertLessThan(maxAbsDiff(sqrt(sum(qVec * qVec, axis: -1)), sqrt(sum(qRot * qRot, axis: -1))), 1e-5)

        // Verify .startFrame conditioning locks frame-0 latent tokens EXACTLY across all distilled sampling steps.
        // numFrames = 17 with temporalCompression = 8 -> latentT = 3; height = 64, width = 64 with spatialCompression = 32 -> 2x2.
        let startLatent = detArray([1, 1, 2, 2, cfg.inChannels], seed: 120, scale: 0.8)
        let enc = detArray([1, 4, cfg.captionChannels], seed: 121)
        let encMask = MLXArray([Int32(1), 1, 1, 0], [1, 4])
        var sawPreview = false
        let sampled = try MLXLTXSampler.sample(
            transformer: ltx,
            t5Embeddings: enc,
            t5AttentionMask: encMask,
            numFrames: 17, height: 64, width: 64,
            fps: 24,
            sigmas: [1.0, 0.7, 0.3],
            seed: 7,
            startFrameLatent: startLatent,
            spatialCompression: 32,
            temporalCompression: 8,
            computeDType: .float32,
            showPreview: true
        ) { _, _, preview in
            if preview != nil { sawPreview = true }
        }
        eval(sampled)
        XCTAssertEqual(sampled.shape, [1, 3, 2, 2, cfg.inChannels])
        XCTAssertTrue(sawPreview, "Distilled sampler should emit a midpoint preview when requested")
        XCTAssertLessThan(maxAbsDiff(sampled[0..., 0 ..< 1, 0..., 0..., 0...], startLatent), 1e-5,
                          "Frame 0 latents must stay locked to startFrameLatent throughout sampling")

        // Tiny LTX causal 3D Video VAE: 1 upsample stage (2,2,2), patchSize 2 -> temporalCompression=2, spatialCompression=4.
        let vaeCfg = MLXLTXVAEConfig(
            latentChannels: 4, patchSize: 2, patchSizeT: 1,
            spatialCompression: 4, temporalCompression: 2,
            encoderCausal: true, decoderCausal: true,
            decoderTimestepConditioning: false,
            encoderBlocks: [],
            decoderBlocks: [
                .res(layers: 1, channels: 8),
                .upsample(stride: (2, 2, 2), inChannels: 8, upscaleFactor: 2, residual: true),
                .res(layers: 1, channels: 4),
            ]
        )
        let vaeWeights: [String: MLXArray] = [
            "per_channel_statistics.mean-of-means": MLXArray.zeros([4]),
            "per_channel_statistics.std-of-means": MLXArray.ones([4]),
            "decoder.conv_in.conv.weight": detArray([8, 1, 1, 1, 4], seed: 130, scale: 0.1),
            "decoder.conv_in.conv.bias": MLXArray.zeros([8]),
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.weight": detArray([8, 1, 1, 1, 8], seed: 131, scale: 0.05),
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.bias": MLXArray.zeros([8]),
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.weight": detArray([8, 1, 1, 1, 8], seed: 132, scale: 0.05),
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.bias": MLXArray.zeros([8]),
            "decoder.up_blocks.1.conv.conv.weight": detArray([32, 1, 1, 1, 8], seed: 133, scale: 0.05),
            "decoder.up_blocks.1.conv.conv.bias": MLXArray.zeros([32]),
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.weight": detArray([4, 1, 1, 1, 4], seed: 134, scale: 0.05),
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.bias": MLXArray.zeros([4]),
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.weight": detArray([4, 1, 1, 1, 4], seed: 135, scale: 0.05),
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.bias": MLXArray.zeros([4]),
            "decoder.conv_out.conv.weight": detArray([12, 1, 1, 1, 4], seed: 136, scale: 0.05),
            "decoder.conv_out.conv.bias": MLXArray.zeros([12]),
        ]
        let videoVAE = MLXLTXVideoVAE(config: vaeCfg, store: MLXWeightStore(tensors: vaeWeights, convLayout: .ohwi, computeDType: .float32))
        let zVideo = detArray([1, 5, 2, 2, 4], seed: 137, scale: 0.3)
        let full = try videoVAE.decode(zVideo)
        eval(full)
        // Expected frames: 1 + (5 - 1) * 2 = 9, spatial: 2 * 4 = 8x8.
        XCTAssertEqual(full.shape, [1, 9, 8, 8, 3])

        var streamedChunks: [MLXArray] = []
        try videoVAE.decodeStreaming(zVideo, temporalChunkLatents: 3, spatialTileLatents: nil) { chunk in
            XCTAssertEqual(chunk.dim(0), 1)
            XCTAssertEqual(chunk.dim(2), 8)
            XCTAssertEqual(chunk.dim(3), 8)
            XCTAssertEqual(chunk.dim(4), 3)
            streamedChunks.append(chunk)
        }
        let streamedFull = concatenated(streamedChunks, axis: 1)
        eval(streamedFull)
        XCTAssertEqual(streamedFull.shape, [1, 9, 8, 8, 3])
        XCTAssertLessThan(maxAbsDiff(full, streamedFull), 1e-4,
                          "Streaming temporal chunk decode must match full decode on causal 1x1x1 VAE")
    }

    // MARK: - 7. MLXGPUGate mutual exclusion, eviction, & cancellation

    func testGPUGateSerializesEvictsAndCancelsCleanly() async throws {
        let gate = MLXGPUGate()
        actor Counter {
            var active = 0
            var maxActive = 0
            var evictions = 0
            func enter() { active += 1; maxActive = max(maxActive, active) }
            func leave() { active -= 1 }
            func evict() { evictions += 1 }
        }
        let counter = Counter()
        await gate.setDiffusionEvictor { await counter.evict() }

        let t1 = Task {
            try await gate.withLock(evictingDiffusion: false) {
                await counter.enter()
                try await Task.sleep(for: .milliseconds(80))
                await counter.leave()
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(15))

        // Task 2 will be cancelled while waiting in the queue.
        let t2 = Task {
            try await gate.withLock(evictingDiffusion: false) {
                await counter.enter()
                await counter.leave()
                return 2
            }
        }
        // Task 3 requests diffusion eviction after task 1 completes.
        let t3 = Task {
            try await gate.withLock(evictingDiffusion: true) {
                await counter.enter()
                try await Task.sleep(for: .milliseconds(20))
                await counter.leave()
                return 3
            }
        }
        try await Task.sleep(for: .milliseconds(15))
        t2.cancel()

        let r1 = try await t1.value
        let r3 = try await t3.value
        XCTAssertEqual(r1, 1)
        XCTAssertEqual(r3, 3)
        do {
            _ = try await t2.value
            XCTFail("Cancelled waiter should throw CancellationError")
        } catch is CancellationError {
            // Expected
        }
        let maxActive = await counter.maxActive
        let evictions = await counter.evictions
        let stillLocked = await gate.isLocked
        XCTAssertEqual(maxActive, 1, "MLXGPUGate must allow at most 1 active GPU pass")
        XCTAssertEqual(evictions, 1, "evictingDiffusion: true must invoke registered diffusion evictor")
        XCTAssertFalse(stillLocked, "Gate must unlock cleanly after completion and waiter cancellation")
    }

    // MARK: - 8. Streaming EngineVideo.write MP4 writer

    func testStreamingMP4WriterCreatesValidMovingVideoDirectlyWithoutAVI() async throws {
        let mp4 = tempRoot.appending(path: "streamed.mp4")
        let width = 128, height = 96, frameCount = 9, fps = 24
        final class ProgressBox: @unchecked Sendable {
            var counts: [Int] = []
            var sawPreview = false
        }
        let box = ProgressBox()

        try EngineVideo.write(
            width: width, height: height, frameCount: frameCount, fps: Double(fps), to: mp4,
            includePreviewData: true,
            nextFrame: { index in
                var rgba = [UInt8](repeating: 255, count: width * height * 4)
                let shift = index * 10
                for y in 0 ..< height {
                    for x in 0 ..< width {
                        let o = (y * width + x) * 4
                        let inBox = abs((x - (20 + shift) % width)) < 18 && abs(y - height / 2) < 18
                        rgba[o + 0] = inBox ? 240 : UInt8((x * 2 + shift * 3) % 256)
                        rgba[o + 1] = inBox ? 40 : UInt8((y * 2 + 40) % 256)
                        rgba[o + 2] = inBox ? 220 : UInt8(((x + y + shift) * 2) % 256)
                    }
                }
                guard let provider = CGDataProvider(data: Data(rgba) as CFData),
                      let image = CGImage(
                        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                      ) else {
                    throw LocalModelError("Could not build synthetic CGImage")
                }
                return image
            },
            progress: { written, total, jpeg in
                XCTAssertEqual(total, frameCount)
                box.counts.append(written)
                if !jpeg.isEmpty { box.sawPreview = true }
            }
        )

        XCTAssertEqual(box.counts, Array(1 ... frameCount))
        XCTAssertTrue(box.sawPreview)
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertEqual(contents, ["streamed.mp4"], "Streaming writer must produce MP4 directly with zero AVI temp file")

        let mp4Data = try Data(contentsOf: mp4)
        let inspection = try await EngineVideo.inspect(mp4Data)
        XCTAssertEqual(inspection.width, width)
        XCTAssertEqual(inspection.height, height)
        XCTAssertEqual(inspection.frames, frameCount)
        XCTAssertNil(EngineVideo.problem(inspection, width: width, height: height, frames: frameCount, fps: fps))
    }

    // MARK: - 9. Agent mapping & planner tests

    @MainActor
    func testAgentParsesValidMLXMappingAndRejectsUnknownKeys() throws {
        let reply = """
        {
          "engine": "mlx",
          "mlx": {
            "schemaVersion": 1,
            "recipe": {
              "architecture": "flux1-schnell",
              "scheduler": "rectified-flow-euler",
              "spatialGrid": 16
            },
            "components": [
              { "role": "transformer", "weightFiles": ["transformer/0.safetensors"], "precision": "4bit", "quantization": { "bits": 4, "groupSize": 64 } },
              { "role": "vae", "weightFiles": ["vae/0.safetensors"], "precision": "bf16" },
              { "role": "clip_l", "weightFiles": ["text_encoder/0.safetensors"], "precision": "4bit", "quantization": { "bits": 4, "groupSize": 64 } },
              { "role": "t5xxl", "weightFiles": ["text_encoder_2/0.safetensors"], "precision": "4bit", "quantization": { "bits": 4, "groupSize": 64 } }
            ],
            "tokenizers": [
              { "role": "clip_l", "directory": "tokenizer", "files": ["tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"] },
              { "role": "t5xxl", "directory": "tokenizer_2", "files": ["tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json"] }
            ]
          },
          "settings": { "steps": 4, "cfgScale": 1 },
          "operations": ["textToImage", "referenceImage"],
          "inputs": ["referenceImage"]
        }
        """
        let mapping = try ModelMappingAgent.parse(reply)
        XCTAssertEqual(mapping.engine, .mlx)
        let manifest = try XCTUnwrap(mapping.mlx)
        XCTAssertEqual(manifest.recipe.architecture, .flux1Schnell)
        XCTAssertNil(mapping.problem(installed: Set(manifest.requiredPaths)))

        // Unknown key inside MLX manifest is rejected.
        let badReply = reply.replacingOccurrences(of: "\"spatialGrid\": 16", with: "\"spatialGrid\": 16, \"bogus\": true")
        XCTAssertThrowsError(try ModelMappingAgent.parse(badReply))
    }

    func testPlannerBuildsMLXPlansPreservesMergesAndExcludesRootShards() throws {
        // 1. Pinned AITRADER FLUX.1 schnell MLX 4-bit layout
        let fluxRepo = HubRepository(
            id: MLXCatalog.flux1SchnellRepo,
            revision: MLXCatalog.flux1SchnellRevision,
            pipelineTag: "text-to-image",
            gated: false,
            libraryName: "mlx",
            tags: [],
            files: [
                .init(path: "transformer/0.safetensors", size: 1000, sha256: "a"),
                .init(path: "transformer/1.safetensors", size: 1000, sha256: "b"),
                .init(path: "transformer/model.safetensors.index.json", size: 50, sha256: nil),
                .init(path: "transformer/config.json", size: 50, sha256: nil),
                .init(path: "vae/0.safetensors", size: 500, sha256: "c"),
                .init(path: "vae/config.json", size: 50, sha256: nil),
                .init(path: "text_encoder/0.safetensors", size: 200, sha256: "d"),
                .init(path: "text_encoder_2/0.safetensors", size: 200, sha256: "e"),
                .init(path: "text_encoder_2/1.safetensors", size: 200, sha256: "f"),
                .init(path: "text_encoder_2/model.safetensors.index.json", size: 50, sha256: nil),
                .init(path: "tokenizer/tokenizer.json", size: 100, sha256: nil),
                .init(path: "tokenizer/tokenizer_config.json", size: 50, sha256: nil),
                .init(path: "tokenizer/merges.txt", size: 50, sha256: nil),
                .init(path: "tokenizer_2/tokenizer.json", size: 100, sha256: nil),
                .init(path: "tokenizer_2/tokenizer_config.json", size: 50, sha256: nil),
            ],
            card: nil, configuration: nil
        )
        let fluxPlans = LocalModelPlanner.variants(of: fluxRepo)
        let fluxPlan = try XCTUnwrap(fluxPlans.first)
        XCTAssertEqual(fluxPlan.name, MLXCatalog.flux1SchnellVariant)
        XCTAssertEqual(fluxPlan.mapping?.engine, .mlx)
        XCTAssertEqual(fluxPlan.mapping?.mlx?.component(.vae)?.convLayout, .ohwi)
        XCTAssertTrue(fluxPlan.files.contains { $0.path == "tokenizer/merges.txt" })
        XCTAssertNil(fluxPlan.mapping?.problem(installed: Set(fluxPlan.files.map(\.path))))

        // 2. Pinned Lightricks/LTX-Video distilled checkpoint attaches shared 4-bit T5-XXL blobs
        let ltxRepo = HubRepository(
            id: MLXCatalog.ltxVideoRepo,
            revision: MLXCatalog.ltxVideoRevision,
            pipelineTag: "image-to-video",
            gated: false,
            libraryName: nil,
            tags: [],
            files: [
                .init(path: "ltxv-2b-0.9.8-distilled.safetensors", size: 5_260_000_000, sha256: "ltx"),
            ],
            card: nil, configuration: nil
        )
        let ltxPlans = LocalModelPlanner.variants(of: ltxRepo)
        let ltxPlan = try XCTUnwrap(ltxPlans.first)
        XCTAssertEqual(ltxPlan.name, MLXCatalog.ltxVideoDistilledVariant)
        XCTAssertEqual(ltxPlan.mapping?.engine, .mlx)
        XCTAssertEqual(ltxPlan.mapping?.mlx?.component(.vae)?.convLayout, .oihw)
        XCTAssertEqual(ltxPlan.mapping?.inputs, [.startFrame])
        XCTAssertTrue(ltxPlan.files.contains { $0.path == "text_encoder_2/0.safetensors" })
        XCTAssertNil(ltxPlan.mapping?.problem(installed: Set(ltxPlan.files.map(\.path))))

        // 3. Root shard members are excluded from standalone variants & merges.txt is preserved in Full repository.
        let shardedRepo = HubRepository(
            id: "someone/sharded-model",
            revision: "rev",
            pipelineTag: "text-to-image",
            gated: false,
            libraryName: nil,
            tags: [],
            files: [
                .init(path: "model-00001-of-00002.safetensors", size: 1000, sha256: "s1"),
                .init(path: "model-00002-of-00002.safetensors", size: 1000, sha256: "s2"),
                .init(path: "model.safetensors.index.json", size: 50, sha256: nil),
                .init(path: "merges.txt", size: 50, sha256: nil),
                .init(path: "tokenizer.json", size: 50, sha256: nil),
            ],
            card: nil, configuration: nil
        )
        let shardedPlans = LocalModelPlanner.variants(of: shardedRepo)
        XCTAssertEqual(shardedPlans.map(\.name), ["Full repository"], "Root shards must not become standalone single-file variants")
        XCTAssertTrue(shardedPlans[0].files.contains { $0.path == "merges.txt" })
    }

    // MARK: - 10. Independent NumPy Golden Reference Numerical Parity Fixtures (< 1e-4)

    func testGoldenReferenceNumericalParityCLIPAndT5() throws {
        // Independent NumPy-computed golden vectors (exact PyTorch/HF math).
        let expectedClipHidden: [Float] = [
            -0.8102479, -1.5572621, 0.3257582, 0.4609008, 0.5114204, 0.8912349, -1.3300875, 1.4862819,
            0.0972690, -2.0273290, 0.8559933, 0.2153430, -0.6074426, 1.3632714, 0.6597359, -0.5700183,
            -0.1662267, -1.4533966, 1.6589646, 0.7976122, -0.2908034, -0.7151866, -0.8890451, 1.2499762,
            1.1169631, -1.9693286, 0.9773541, 0.3104950, -1.0850177, 0.8114459, -0.2795487, 0.1994527,
        ]
        let expectedClipPooled: [Float] = [
            1.1169631, -1.9693286, 0.9773541, 0.3104950, -1.0850177, 0.8114459, -0.2795487, 0.1994527,
        ]

        let clipCfg = MLXCLIPConfig(vocabSize: 16, hiddenSize: 8, intermediateSize: 16, numLayers: 1, numHeads: 2, maxPositionEmbeddings: 8)
        let d = clipCfg.hiddenSize
        let clipWeights: [String: MLXArray] = [
            "text_model.embeddings.token_embedding.weight": detArray([16, d], seed: 201, scale: 0.2),
            "text_model.embeddings.position_embedding.weight": detArray([8, d], seed: 202, scale: 0.2),
            "text_model.encoder.layers.0.layer_norm1.weight": MLXArray.ones([d]) + detArray([d], seed: 203, scale: 0.1),
            "text_model.encoder.layers.0.layer_norm1.bias": detArray([d], seed: 204, scale: 0.05),
            "text_model.encoder.layers.0.self_attn.q_proj.weight": detArray([d, d], seed: 205, scale: 0.2),
            "text_model.encoder.layers.0.self_attn.q_proj.bias": detArray([d], seed: 206, scale: 0.05),
            "text_model.encoder.layers.0.self_attn.k_proj.weight": detArray([d, d], seed: 207, scale: 0.2),
            "text_model.encoder.layers.0.self_attn.k_proj.bias": detArray([d], seed: 208, scale: 0.05),
            "text_model.encoder.layers.0.self_attn.v_proj.weight": detArray([d, d], seed: 209, scale: 0.2),
            "text_model.encoder.layers.0.self_attn.v_proj.bias": detArray([d], seed: 210, scale: 0.05),
            "text_model.encoder.layers.0.self_attn.out_proj.weight": detArray([d, d], seed: 211, scale: 0.2),
            "text_model.encoder.layers.0.self_attn.out_proj.bias": detArray([d], seed: 212, scale: 0.05),
            "text_model.encoder.layers.0.layer_norm2.weight": MLXArray.ones([d]) + detArray([d], seed: 213, scale: 0.1),
            "text_model.encoder.layers.0.layer_norm2.bias": detArray([d], seed: 214, scale: 0.05),
            "text_model.encoder.layers.0.mlp.fc1.weight": detArray([16, d], seed: 215, scale: 0.2),
            "text_model.encoder.layers.0.mlp.fc1.bias": detArray([16], seed: 216, scale: 0.05),
            "text_model.encoder.layers.0.mlp.fc2.weight": detArray([d, 16], seed: 217, scale: 0.2),
            "text_model.encoder.layers.0.mlp.fc2.bias": detArray([d], seed: 218, scale: 0.05),
            "text_model.final_layer_norm.weight": MLXArray.ones([d]) + detArray([d], seed: 219, scale: 0.1),
            "text_model.final_layer_norm.bias": detArray([d], seed: 220, scale: 0.05),
        ]
        let clipEnc = MLXCLIPTextEncoder(weights: MLXWeightStore(tensors: clipWeights, computeDType: .float32), config: clipCfg)
        let (clipH, clipP) = try clipEnc.forward(inputIDs: MLXArray([Int32(1), 5, 9, 2], [1, 4]), eosIndices: [3])
        eval(clipH, clipP)
        XCTAssertLessThan(maxAbsDiff(clipH.reshaped(-1), MLXArray(expectedClipHidden)), 1e-4, "CLIP hidden states must match independent NumPy golden reference")
        XCTAssertLessThan(maxAbsDiff(clipP.reshaped(-1), MLXArray(expectedClipPooled)), 1e-4, "CLIP pooled output must match independent NumPy golden reference")

        let expectedT5: [Float] = [
            -0.0747390, -1.2635076, 1.3140490, 1.3999391, -0.8424538, -0.1703261, -1.4080694, 0.2270327,
            -1.1925972, -1.4292850, -1.0607249, 0.1880831, -1.2049772, 0.5013475, -0.6612160, -0.9750017,
            -1.4712768, -1.5895293, -0.2240801, -0.4551323, 1.3472228, 0.7698564, -0.1666364, -0.6170010,
            1.4479320, 0.1363350, -0.3932813, -0.2482186, -1.2355325, 1.1371229, 0.5728384, -1.5869372,
        ]
        let t5Cfg = MLXT5Config(vocabSize: 16, dModel: 8, dKV: 4, dFF: 16, numLayers: 1, numHeads: 2,
                                relativeAttentionNumBuckets: 8, relativeAttentionMaxDistance: 16)
        let t5Weights: [String: MLXArray] = [
            "shared.weight": detArray([16, 8], seed: 230, scale: 0.2),
            "t5_blocks.0.attention.SelfAttention.relative_attention_bias.weight": detArray([8, 2], seed: 231, scale: 0.2),
            "t5_blocks.0.attention.layer_norm.weight": MLXArray.ones([8]) + detArray([8], seed: 232, scale: 0.1),
            "t5_blocks.0.attention.SelfAttention.q.weight": detArray([8, 8], seed: 233, scale: 0.2),
            "t5_blocks.0.attention.SelfAttention.k.weight": detArray([8, 8], seed: 234, scale: 0.2),
            "t5_blocks.0.attention.SelfAttention.v.weight": detArray([8, 8], seed: 235, scale: 0.2),
            "t5_blocks.0.attention.SelfAttention.o.weight": detArray([8, 8], seed: 236, scale: 0.2),
            "t5_blocks.0.ff.layer_norm.weight": MLXArray.ones([8]) + detArray([8], seed: 237, scale: 0.1),
            "t5_blocks.0.ff.DenseReluDense.wi_0.weight": detArray([16, 8], seed: 238, scale: 0.2),
            "t5_blocks.0.ff.DenseReluDense.wi_1.weight": detArray([16, 8], seed: 239, scale: 0.2),
            "t5_blocks.0.ff.DenseReluDense.wo.weight": detArray([8, 16], seed: 240, scale: 0.2),
            "final_layer_norm.weight": MLXArray.ones([8]) + detArray([8], seed: 241, scale: 0.1),
        ]
        let t5Enc = MLXT5Encoder(weights: MLXWeightStore(tensors: t5Weights, computeDType: .float32), config: t5Cfg)
        let t5Out = try t5Enc.forward(
            inputIDs: MLXArray([Int32(3), 7, 1, 0], [1, 4]),
            attentionMask: MLXArray([Int32(1), 1, 1, 0], [1, 4])
        )
        eval(t5Out)
        XCTAssertLessThan(maxAbsDiff(t5Out.reshaped(-1), MLXArray(expectedT5)), 1e-4, "T5 encoder output must match independent NumPy golden reference")
    }

    func testGoldenReferenceNumericalParityFluxTransformerAndVAEExplicitConvLayout() throws {
        // 1. FLUX Transformer golden forward parity
        let expectedFlux: [Float] = [
            0.3668591, -0.1199608, -0.0145882, 0.2591772, 0.0014266, 0.6585839, 0.8205994, 0.4780580,
            -0.0421591, -0.5948187, 0.6526383, -0.3546842, 0.2741248, -0.5491536, 0.0868265, 0.1024557,
            -0.5668909, 0.3896427, -0.2847382, -0.7886209, 0.1366231, -0.1986178, -0.7615200, -0.6072668,
            0.6145741, -0.0305220, 0.0517458, -0.0018536, 0.3314158, 0.1365350, -0.0472262, -0.1551960,
            0.1268443, 0.3492138, -0.9429518, -0.4191507, -0.3025592, -0.6936421, 0.0310637, -0.3755866,
            0.0498074, 0.4841266, -0.2503193, 0.7163939, 0.0874733, 0.2150506, 0.4907481, 0.1414055,
            0.3904484, -0.0533015, -0.8798950, 0.2104623, -0.3192287, -0.0684301, -0.2665653, 0.3280309,
            0.1666899, -0.1773600, -0.5810450, 0.0127176, -0.5662695, -0.0994795, 0.2179257, 0.2559711,
        ]
        let cfg = MLXFluxConfig(
            inChannels: 16, hiddenSize: 16, numHeads: 2, headDim: 8,
            jointAttentionDim: 8, pooledProjectionDim: 8,
            numDoubleBlocks: 1, numSingleBlocks: 1,
            axesDimsRope: [2, 2, 4], ropeTheta: 10_000, mlpRatio: 2, guidanceEmbeds: false
        )
        let d = 16, hd = 8, mlpD = 32
        let fw: [String: MLXArray] = [
            "x_embedder.weight": detArray([d, 16], seed: 300, scale: 0.15),
            "context_embedder.weight": detArray([d, 8], seed: 301, scale: 0.15),
            "time_text_embed.timestep_embedder.linear_1.weight": detArray([d, 256], seed: 302, scale: 0.15),
            "time_text_embed.timestep_embedder.linear_2.weight": detArray([d, d], seed: 303, scale: 0.15),
            "time_text_embed.text_embedder.linear_1.weight": detArray([d, 8], seed: 304, scale: 0.15),
            "time_text_embed.text_embedder.linear_2.weight": detArray([d, d], seed: 305, scale: 0.15),
            "transformer_blocks.0.norm1.linear.weight": detArray([6 * d, d], seed: 306, scale: 0.15),
            "transformer_blocks.0.norm1_context.linear.weight": detArray([6 * d, d], seed: 307, scale: 0.15),
            "transformer_blocks.0.attn.to_q.weight": detArray([d, d], seed: 308, scale: 0.15),
            "transformer_blocks.0.attn.to_k.weight": detArray([d, d], seed: 309, scale: 0.15),
            "transformer_blocks.0.attn.to_v.weight": detArray([d, d], seed: 310, scale: 0.15),
            "transformer_blocks.0.attn.norm_q.weight": MLXArray.ones([hd]) + detArray([hd], seed: 311, scale: 0.1),
            "transformer_blocks.0.attn.norm_k.weight": MLXArray.ones([hd]) + detArray([hd], seed: 312, scale: 0.1),
            "transformer_blocks.0.attn.add_q_proj.weight": detArray([d, d], seed: 313, scale: 0.15),
            "transformer_blocks.0.attn.add_k_proj.weight": detArray([d, d], seed: 314, scale: 0.15),
            "transformer_blocks.0.attn.add_v_proj.weight": detArray([d, d], seed: 315, scale: 0.15),
            "transformer_blocks.0.attn.norm_added_q.weight": MLXArray.ones([hd]) + detArray([hd], seed: 316, scale: 0.1),
            "transformer_blocks.0.attn.norm_added_k.weight": MLXArray.ones([hd]) + detArray([hd], seed: 317, scale: 0.1),
            "transformer_blocks.0.attn.to_out.0.weight": detArray([d, d], seed: 318, scale: 0.15),
            "transformer_blocks.0.attn.to_add_out.weight": detArray([d, d], seed: 319, scale: 0.15),
            "transformer_blocks.0.ff.linear1.weight": detArray([mlpD, d], seed: 320, scale: 0.15),
            "transformer_blocks.0.ff.linear2.weight": detArray([d, mlpD], seed: 321, scale: 0.15),
            "transformer_blocks.0.ff_context.linear1.weight": detArray([mlpD, d], seed: 322, scale: 0.15),
            "transformer_blocks.0.ff_context.linear2.weight": detArray([d, mlpD], seed: 323, scale: 0.15),
            "single_transformer_blocks.0.norm.linear.weight": detArray([3 * d, d], seed: 324, scale: 0.15),
            "single_transformer_blocks.0.proj_mlp.weight": detArray([mlpD, d], seed: 325, scale: 0.15),
            "single_transformer_blocks.0.attn.to_q.weight": detArray([d, d], seed: 326, scale: 0.15),
            "single_transformer_blocks.0.attn.to_k.weight": detArray([d, d], seed: 327, scale: 0.15),
            "single_transformer_blocks.0.attn.to_v.weight": detArray([d, d], seed: 328, scale: 0.15),
            "single_transformer_blocks.0.attn.norm_q.weight": MLXArray.ones([hd]) + detArray([hd], seed: 329, scale: 0.1),
            "single_transformer_blocks.0.attn.norm_k.weight": MLXArray.ones([hd]) + detArray([hd], seed: 330, scale: 0.1),
            "single_transformer_blocks.0.proj_out.weight": detArray([d, d + mlpD], seed: 331, scale: 0.15),
            "norm_out.linear.weight": detArray([2 * d, d], seed: 332, scale: 0.15),
            "proj_out.weight": detArray([16, d], seed: 333, scale: 0.15),
        ]
        let flux = MLXFluxTransformer(weights: MLXWeightStore(tensors: fw, computeDType: .float32), config: cfg)
        let fluxOut = try flux.forward(
            packedLatents: detArray([1, 4, 16], seed: 334, scale: 0.4),
            encoderHiddenStates: detArray([1, 2, 8], seed: 335, scale: 0.4),
            pooledProjections: detArray([1, 8], seed: 336, scale: 0.4),
            timestep: 0.5, patchHeight: 2, patchWidth: 2
        )
        eval(fluxOut)
        XCTAssertLessThan(maxAbsDiff(fluxOut.reshaped(-1), MLXArray(expectedFlux)), 1e-4, "FLUX DiT must match independent NumPy golden reference")

        // 2. FLUX VAE golden parity for BOTH OIHW and OHWI conv layouts with inChannels == 3 == kH == kW!
        let expectedZ: [Float] = [
            -0.0240319, -0.0848543, -0.0101706, -0.1119661, -0.0151743, -0.0988184, 0.0206711, 0.0088771,
            -0.0764915, 0.0217290, -0.0547665, 0.0372387, 0.0020240, -0.0253771, -0.0142334, -0.0091585,
            -0.1149797, -0.1123507, 0.0094328, -0.0579140, -0.0689332, -0.0412111, 0.0580624, -0.0524630,
            0.0250008, -0.0187609, 0.0695675, -0.0843125, -0.0115864, -0.0866282, 0.0062963, -0.0899145,
            -0.0966218, -0.0947673, 0.0486343, -0.0997348, -0.0839812, -0.1265063, 0.1508042, -0.0526206,
            0.0210852, 0.0117029, -0.1318689, -0.1229668, -0.0208863, -0.1174921, -0.0790859, -0.0378415,
            -0.0423545, -0.0329456, -0.0132874, -0.0850650, -0.0447132, -0.0458756, 0.0629666, -0.0222043,
            -0.0813742, -0.0170354, -0.0855687, -0.1281256, -0.0827414, -0.0851661, 0.0166398, -0.0477156,
        ]
        let expectedRGB: [Float] = [
            0.5709426, 0.5211587, 0.5819145, 0.5928737, 0.4955601, 0.6099029, 0.4606420, 0.3574102,
            0.4593078, 0.5221316, 0.3854830, 0.5330598, 0.6290071, 0.4830377, 0.5122547, 0.3342251,
            0.3075534, 0.5248449, 0.4606355, 0.2945633, 0.5298392, 0.6059166, 0.4056307, 0.4579926,
            0.5944955, 0.5682805, 0.6573988, 0.4042987, 0.5082453, 0.5152692, 0.5595471, 0.5026581,
            0.8143327, 0.5143871, 0.5812764, 0.4588056, 0.4869590, 0.5075467, 0.4682286, 0.3773912,
            0.4110809, 0.5121774, 0.6453357, 0.2961786, 0.4793869, 0.3880481, 0.4969333, 0.5587939,
        ]
        let vaeCfg = MLXFluxVAEConfig(inChannels: 3, outChannels: 3, latentChannels: 4,
                                      blockOutChannels: [4], layersPerBlock: 0, normNumGroups: 2)
        var oihw: [String: MLXArray] = [
            "encoder.conv_in.weight": detArray([4, 3, 3, 3], seed: 401, scale: 0.15),
            "encoder.conv_in.bias": detArray([4], seed: 402, scale: 0.05),
            "encoder.conv_norm_out.weight": MLXArray.ones([4]) + detArray([4], seed: 440, scale: 0.05),
            "encoder.conv_norm_out.bias": detArray([4], seed: 441, scale: 0.05),
            "encoder.conv_out.weight": detArray([8, 4, 3, 3], seed: 442, scale: 0.1),
            "encoder.conv_out.bias": detArray([8], seed: 443, scale: 0.05),
            "decoder.conv_in.weight": detArray([4, 4, 3, 3], seed: 450, scale: 0.1),
            "decoder.conv_in.bias": detArray([4], seed: 451, scale: 0.05),
            "decoder.conv_norm_out.weight": MLXArray.ones([4]) + detArray([4], seed: 500, scale: 0.05),
            "decoder.conv_norm_out.bias": detArray([4], seed: 501, scale: 0.05),
            "decoder.conv_out.weight": detArray([3, 4, 3, 3], seed: 502, scale: 0.1),
            "decoder.conv_out.bias": detArray([3], seed: 503, scale: 0.05),
        ]
        func addRes(_ p: String, _ s: Int) {
            oihw["\(p).norm1.weight"] = MLXArray.ones([4]) + detArray([4], seed: s, scale: 0.05)
            oihw["\(p).norm1.bias"] = detArray([4], seed: s + 1, scale: 0.05)
            oihw["\(p).conv1.weight"] = detArray([4, 4, 3, 3], seed: s + 2, scale: 0.1)
            oihw["\(p).conv1.bias"] = detArray([4], seed: s + 3, scale: 0.05)
            oihw["\(p).norm2.weight"] = MLXArray.ones([4]) + detArray([4], seed: s + 4, scale: 0.05)
            oihw["\(p).norm2.bias"] = detArray([4], seed: s + 5, scale: 0.05)
            oihw["\(p).conv2.weight"] = detArray([4, 4, 3, 3], seed: s + 6, scale: 0.1)
            oihw["\(p).conv2.bias"] = detArray([4], seed: s + 7, scale: 0.05)
        }
        func addAttn(_ p: String, _ s: Int) {
            oihw["\(p).group_norm.weight"] = MLXArray.ones([4]) + detArray([4], seed: s, scale: 0.05)
            oihw["\(p).group_norm.bias"] = detArray([4], seed: s + 1, scale: 0.05)
            oihw["\(p).to_q.weight"] = detArray([4, 4], seed: s + 2, scale: 0.1)
            oihw["\(p).to_k.weight"] = detArray([4, 4], seed: s + 3, scale: 0.1)
            oihw["\(p).to_v.weight"] = detArray([4, 4], seed: s + 4, scale: 0.1)
            oihw["\(p).to_out.0.weight"] = detArray([4, 4], seed: s + 5, scale: 0.1)
        }
        addRes("encoder.mid_block.resnets.0", 410)
        addAttn("encoder.mid_block.attentions.0", 420)
        addRes("encoder.mid_block.resnets.1", 430)
        addRes("decoder.mid_block.resnets.0", 460)
        addAttn("decoder.mid_block.attentions.0", 470)
        addRes("decoder.mid_block.resnets.1", 480)
        addRes("decoder.up_blocks.0.resnets.0", 490)

        let pixels = detArray([1, 4, 4, 3], seed: 400, scale: 0.7)

        // OIHW layout (PyTorch / Diffusers) — encoder.conv_in has shape [4, 3, 3, 3]
        let vaeOIHW = MLXFluxVAE(weights: MLXWeightStore(tensors: oihw, convLayout: .oihw, computeDType: .float32), config: vaeCfg)
        let zOIHW = try vaeOIHW.encode(pixels)
        let rgbOIHW = try vaeOIHW.decode(zOIHW)
        eval(zOIHW, rgbOIHW)
        XCTAssertLessThan(maxAbsDiff(zOIHW.reshaped(-1), MLXArray(expectedZ)), 1e-4, "FLUX VAE OIHW encode must match NumPy reference even when inChannels == 3 == kH == kW")
        XCTAssertLessThan(maxAbsDiff(rgbOIHW.reshaped(-1), MLXArray(expectedRGB)), 1e-4, "FLUX VAE OIHW decode must match NumPy reference")

        // OHWI layout (mflux) — exact transposed kernels, including mflux `.conv2d` & `.norm` key names
        var ohwi: [String: MLXArray] = [:]
        for (k, v) in oihw {
            let mappedKey = k
                .replacingOccurrences(of: "encoder.conv_in.", with: "encoder.conv_in.conv2d.")
                .replacingOccurrences(of: "encoder.conv_out.", with: "encoder.conv_out.conv2d.")
                .replacingOccurrences(of: "encoder.conv_norm_out.", with: "encoder.conv_norm_out.norm.")
                .replacingOccurrences(of: "decoder.conv_in.", with: "decoder.conv_in.conv2d.")
                .replacingOccurrences(of: "decoder.conv_out.", with: "decoder.conv_out.conv2d.")
                .replacingOccurrences(of: "decoder.conv_norm_out.", with: "decoder.conv_norm_out.norm.")
            ohwi[mappedKey] = v.ndim == 4 ? v.transposed(0, 2, 3, 1) : v
        }
        let vaeOHWI = MLXFluxVAE(weights: MLXWeightStore(tensors: ohwi, convLayout: .ohwi, computeDType: .float32), config: vaeCfg)
        let zOHWI = try vaeOHWI.encode(pixels)
        let rgbOHWI = try vaeOHWI.decode(zOHWI)
        eval(zOHWI, rgbOHWI)
        XCTAssertLessThan(maxAbsDiff(zOHWI.reshaped(-1), MLXArray(expectedZ)), 1e-4, "FLUX VAE OHWI (mflux) encode must match NumPy reference")
        XCTAssertLessThan(maxAbsDiff(rgbOHWI.reshaped(-1), MLXArray(expectedRGB)), 1e-4, "FLUX VAE OHWI (mflux) decode must match NumPy reference")

        // Negative control: feeding OIHW [4, 3, 3, 3] encoder.conv_in with wrong .ohwi layout (while keeping other convs valid)
        // MUST diverge measurably because [4, 3, 3, 3] is shape-ambiguous between OIHW and OHWI.
        var wrongConvIn = ohwi
        wrongConvIn["encoder.conv_in.conv2d.weight"] = oihw["encoder.conv_in.weight"]!
        let vaeWrongLayout = MLXFluxVAE(weights: MLXWeightStore(tensors: wrongConvIn, convLayout: .ohwi, computeDType: .float32), config: vaeCfg)
        let zWrong = try vaeWrongLayout.encode(pixels)
        eval(zWrong)
        XCTAssertGreaterThan(maxAbsDiff(zWrong.reshaped(-1), MLXArray(expectedZ)), 1e-2,
                             "Ambiguous [4, 3, 3, 3] kernel must be layout-sensitive so explicit convLayout is proven effective")
    }

    func testGoldenReferenceNumericalParityLTXTransformerNormModesAndCausalRoPE() throws {
        let expectedRMS: [Float] = [
            0.3099824, 0.3069044, 0.5887436, -0.1296577, 0.0383480, -0.5410645, -0.0145727, 0.3722470,
            0.1640848, 0.1940839, 0.0870835, 0.0539216, 0.1853476, -0.4225836, 0.0264749, 0.3223339,
            0.0506367, 0.2624295, 0.3444959, -0.2195857, 0.4050266, 0.0087362, -0.0281729, 0.1506759,
            -0.0012437, -0.0367528, 0.0559793, -0.0479487, 0.1188581, 0.2869427, -0.2138199, -0.0206442,
            -0.2764842, 0.1514905, -0.0640344, -0.2751729, 0.2550834, 0.4993061, 0.1043064, -0.1243549,
            0.0927665, 0.4271860, 0.6060694, -0.2121456, 0.2249334, -0.0595933, 0.0338437, 0.1921225,
            -0.2916484, 0.0395155, -0.6528364, 0.1702865, 0.4785780, 0.1929454, 0.3035775, -0.0055379,
            0.1323310, 0.0468276, -0.1801344, 0.0557535, -0.0106555, -0.4016237, 0.0120090, 0.1774788,
            0.0443496, -0.0664637, -0.4002436, -0.4854704, -0.1489062, -0.2847715, -0.0687714, 0.1367061,
            0.1056715, -0.3720095, -0.5964431, 0.1766277, -0.2636307, -0.2542148, -0.1441656, -0.0379690,
            0.3477476, -0.2007220, 0.1720823, 0.2325021, 0.0922766, -0.1905118, -0.3142786, 0.3502644,
            -0.0134266, 0.4106672, 0.4161968, -0.2229967, 0.2813689, 0.0583811, 0.0267678, 0.3565504,
        ]
        let expectedLN: [Float] = [
            0.3096238, 0.3062707, 0.5885931, -0.1274810, 0.0385330, -0.5390216, -0.0165997, 0.3736923,
            0.1652780, 0.1939438, 0.0886733, 0.0550761, 0.1850402, -0.4230858, 0.0245713, 0.3237141,
            0.0520000, 0.2618017, 0.3458830, -0.2174430, 0.4042691, 0.0082838, -0.0305792, 0.1517296,
            -0.0014334, -0.0359126, 0.0562868, -0.0495105, 0.1186455, 0.2860368, -0.2129830, -0.0211436,
            -0.2761095, 0.1481324, -0.0683822, -0.2724222, 0.2590238, 0.5006068, 0.1064520, -0.1271910,
            0.0918172, 0.4263065, 0.6052918, -0.2112050, 0.2273280, -0.0567760, 0.0327908, 0.1933950,
            -0.2904905, 0.0438821, -0.6438872, 0.1704687, 0.4730806, 0.1923460, 0.3059238, -0.0081452,
            0.1313719, 0.0462313, -0.1808191, 0.0567293, -0.0094577, -0.3997099, 0.0113549, 0.1785612,
            0.0369935, -0.0655398, -0.4119012, -0.4916852, -0.1412663, -0.2800705, -0.0700408, 0.1431878,
            0.1046344, -0.3719676, -0.5978101, 0.1766038, -0.2626886, -0.2536959, -0.1439906, -0.0376433,
            0.3472032, -0.1981045, 0.1812200, 0.2316550, 0.0876281, -0.1852387, -0.3131396, 0.3425291,
            -0.0139124, 0.4092703, 0.4162198, -0.2206654, 0.2826779, 0.0616385, 0.0261786, 0.3565734,
        ]
        let d = 12
        let w: [String: MLXArray] = [
            "patchify_proj.weight": detArray([d, 8], seed: 600, scale: 0.15),
            "adaln_single.emb.timestep_embedder.linear_1.weight": detArray([d, 256], seed: 601, scale: 0.15),
            "adaln_single.emb.timestep_embedder.linear_2.weight": detArray([d, d], seed: 602, scale: 0.15),
            "adaln_single.linear.weight": detArray([6 * d, d], seed: 603, scale: 0.15),
            "caption_projection.linear_1.weight": detArray([d, 8], seed: 604, scale: 0.15),
            "caption_projection.linear_2.weight": detArray([d, d], seed: 605, scale: 0.15),
            "transformer_blocks.0.scale_shift_table": detArray([6, d], seed: 606, scale: 0.05),
            "transformer_blocks.0.attn1.to_q.weight": detArray([d, d], seed: 607, scale: 0.15),
            "transformer_blocks.0.attn1.to_k.weight": detArray([d, d], seed: 608, scale: 0.15),
            "transformer_blocks.0.attn1.to_v.weight": detArray([d, d], seed: 609, scale: 0.15),
            "transformer_blocks.0.attn1.q_norm.weight": MLXArray.ones([d]) + detArray([d], seed: 610, scale: 0.1),
            "transformer_blocks.0.attn1.k_norm.weight": MLXArray.ones([d]) + detArray([d], seed: 611, scale: 0.1),
            "transformer_blocks.0.attn1.to_out.0.weight": detArray([d, d], seed: 612, scale: 0.15),
            "transformer_blocks.0.attn2.to_q.weight": detArray([d, d], seed: 613, scale: 0.15),
            "transformer_blocks.0.attn2.to_k.weight": detArray([d, d], seed: 614, scale: 0.15),
            "transformer_blocks.0.attn2.to_v.weight": detArray([d, d], seed: 615, scale: 0.15),
            "transformer_blocks.0.attn2.q_norm.weight": MLXArray.ones([d]) + detArray([d], seed: 616, scale: 0.1),
            "transformer_blocks.0.attn2.k_norm.weight": MLXArray.ones([d]) + detArray([d], seed: 617, scale: 0.1),
            "transformer_blocks.0.attn2.to_out.0.weight": detArray([d, d], seed: 618, scale: 0.15),
            "transformer_blocks.0.ff.net.0.proj.weight": detArray([2 * d, d], seed: 619, scale: 0.15),
            "transformer_blocks.0.ff.net.2.weight": detArray([d, 2 * d], seed: 620, scale: 0.15),
            "scale_shift_table": detArray([2, d], seed: 621, scale: 0.05),
            "proj_out.weight": detArray([8, d], seed: 622, scale: 0.15),
        ]
        let store = MLXWeightStore(tensors: w, computeDType: .float32)
        let hs = detArray([1, 12, 8], seed: 623, scale: 0.4)
        let enc = detArray([1, 3, 8], seed: 624, scale: 0.4)
        let encMask = MLXArray([Int32(1), 1, 0], [1, 3])
        let ts = MLXArray([Float](repeating: 0.0, count: 4) + [Float](repeating: 0.7, count: 8), [1, 12])

        let cfgRMS = MLXLTXTransformerConfig(
            inChannels: 8, outChannels: 8, numHeads: 2, headDim: 6, numLayers: 1, captionChannels: 8,
            standardizationNorm: .rmsNorm, causalTemporalRope: true
        )
        let outRMS = try MLXLTXTransformer(config: cfgRMS, store: store).forward(
            hiddenStates: hs, encoderHiddenStates: enc, encoderAttentionMask: encMask,
            timesteps: ts, numFrames: 3, height: 2, width: 2, fps: 24.0,
            spatialCompression: 32, temporalCompression: 8
        )
        var cfgLN = cfgRMS
        cfgLN.standardizationNorm = .layerNorm
        let outLN = try MLXLTXTransformer(config: cfgLN, store: store).forward(
            hiddenStates: hs, encoderHiddenStates: enc, encoderAttentionMask: encMask,
            timesteps: ts, numFrames: 3, height: 2, width: 2, fps: 24.0,
            spatialCompression: 32, temporalCompression: 8
        )
        eval(outRMS, outLN)
        XCTAssertLessThan(maxAbsDiff(outRMS.reshaped(-1), MLXArray(expectedRMS)), 1e-4, "LTX-Video RMSNorm mode must match independent NumPy reference")
        XCTAssertLessThan(maxAbsDiff(outLN.reshaped(-1), MLXArray(expectedLN)), 1e-4, "LTX-Video LayerNorm mode must match independent NumPy reference")
        XCTAssertGreaterThan(maxAbsDiff(outRMS, outLN), 1e-2, "RMSNorm and LayerNorm modes must produce distinct outputs")

        // Verify causal temporal RoPE produces distinct frame-1 phase from non-causal RoPE (t=1 vs t=8).
        var cfgNonCausal = cfgRMS
        cfgNonCausal.causalTemporalRope = false
        let causalRope = MLXLTXTransformer(config: cfgRMS, store: store)
            .rotaryEmbeddings(numFrames: 3, height: 1, width: 1, temporalCompression: 8, fps: 24.0, spatialScale: 32.0)
        let nonCausalRope = MLXLTXTransformer(config: cfgNonCausal, store: store)
            .rotaryEmbeddings(numFrames: 3, height: 1, width: 1, temporalCompression: 8, fps: 24.0, spatialScale: 32.0)
        eval(causalRope.cos, nonCausalRope.cos)
        XCTAssertLessThan(maxAbsDiff(causalRope.cos[0, 0, 0...], nonCausalRope.cos[0, 0, 0...]), 1e-6, "Frame 0 must sit at t = 0 in both modes")
        XCTAssertGreaterThan(maxAbsDiff(causalRope.cos[0, 1, 0...], nonCausalRope.cos[0, 1, 0...]), 1e-3, "Frame 1 causal RoPE (t = 1) must differ from non-causal (t = 8)")
    }

    // MARK: - 11. Real kT = 3 Temporal LTX Video VAE Seam-Continuity Parity

    func testLTXVideoVAEStreamingParityWithNonzeroTemporalTaps() throws {
        // Every 3D conv uses kT = 3 with nonzero off-center temporal taps (t-1, t, t+1) in PyTorch OIHWD layout.
        let vaeCfg = MLXLTXVAEConfig(
            latentChannels: 4, patchSize: 2, patchSizeT: 1,
            spatialCompression: 4, temporalCompression: 2,
            encoderCausal: true, decoderCausal: false,
            decoderTimestepConditioning: false,
            encoderBlocks: [],
            decoderBlocks: [
                .res(layers: 1, channels: 8),
                .upsample(stride: (2, 2, 2), inChannels: 8, upscaleFactor: 2, residual: true),
                .res(layers: 1, channels: 4),
            ]
        )
        // OIHWD shapes: [Out, In, kT=3, kH=1, kW=1] with nonzero t-1, t, t+1 taps.
        let vaeWeights: [String: MLXArray] = [
            "per_channel_statistics.mean-of-means": MLXArray.zeros([4]),
            "per_channel_statistics.std-of-means": MLXArray.ones([4]),
            "decoder.conv_in.conv.weight": detArray([8, 4, 3, 1, 1], seed: 700, scale: 0.18),
            "decoder.conv_in.conv.bias": detArray([8], seed: 701, scale: 0.02),
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.weight": detArray([8, 8, 3, 1, 1], seed: 702, scale: 0.08),
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.bias": detArray([8], seed: 703, scale: 0.02),
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.weight": detArray([8, 8, 3, 1, 1], seed: 704, scale: 0.08),
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.bias": detArray([8], seed: 705, scale: 0.02),
            "decoder.up_blocks.1.conv.conv.weight": detArray([32, 8, 3, 1, 1], seed: 706, scale: 0.08),
            "decoder.up_blocks.1.conv.conv.bias": detArray([32], seed: 707, scale: 0.02),
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.weight": detArray([4, 4, 3, 1, 1], seed: 708, scale: 0.08),
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.bias": detArray([4], seed: 709, scale: 0.02),
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.weight": detArray([4, 4, 3, 1, 1], seed: 710, scale: 0.08),
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.bias": detArray([4], seed: 711, scale: 0.02),
            "decoder.conv_out.conv.weight": detArray([12, 4, 3, 1, 1], seed: 712, scale: 0.12),
            "decoder.conv_out.conv.bias": detArray([12], seed: 713, scale: 0.02),
        ]
        let vae = MLXLTXVideoVAE(config: vaeCfg, store: MLXWeightStore(tensors: vaeWeights, convLayout: .oihw, computeDType: .float32))
        // totalLatentT = 7 -> expected pixel frames = 1 + (7 - 1) * 2 = 13 across 4 chunks (chunk=2, halo=2).
        let z = detArray([1, 7, 2, 2, 4], seed: 714, scale: 0.6)
        let full = try vae.decode(z)
        eval(full)
        XCTAssertEqual(full.shape, [1, 13, 8, 8, 3])

        var chunksHalo: [MLXArray] = []
        try vae.decodeStreaming(z, temporalChunkLatents: 2, temporalHaloLatents: 2) { chunk in
            chunksHalo.append(chunk)
        }
        let streamedHalo = concatenated(chunksHalo, axis: 1)
        eval(streamedHalo)
        XCTAssertEqual(streamedHalo.shape, [1, 13, 8, 8, 3], "Halo-chunked streaming decode must preserve exact total frame count")
        try MLXMemorySafety.assertFinite(streamedHalo, label: "kT=3 streaming VAE")

        var chunksHalo1: [MLXArray] = []
        try vae.decodeStreaming(z, temporalChunkLatents: 2, temporalHaloLatents: 1) { chunk in
            chunksHalo1.append(chunk)
        }
        let streamedHalo1 = concatenated(chunksHalo1, axis: 1)
        eval(streamedHalo1)
        XCTAssertEqual(streamedHalo1.shape, [1, 13, 8, 8, 3])

        // Receptive field of 7 stacked kT=3 convs (4 in latent space + 3 in 2x pixel space) is 6 latents:
        // verify monotonic error reduction as halo grows (halo=1 > halo=2 > halo=4) and exact parity when halo covers RF (halo=6).
        let diffHalo1 = maxAbsDiff(full, streamedHalo1)
        let diffHalo2 = maxAbsDiff(full, streamedHalo)

        var chunksHalo4: [MLXArray] = []
        try vae.decodeStreaming(z, temporalChunkLatents: 2, temporalHaloLatents: 4) { chunk in
            chunksHalo4.append(chunk)
        }
        let streamedHalo4 = concatenated(chunksHalo4, axis: 1)
        eval(streamedHalo4)
        let diffHalo4 = maxAbsDiff(full, streamedHalo4)

        var chunksFullRF: [MLXArray] = []
        try vae.decodeStreaming(z, temporalChunkLatents: 2, temporalHaloLatents: 6) { chunk in
            chunksFullRF.append(chunk)
        }
        let streamedFullRF = concatenated(chunksFullRF, axis: 1)
        eval(streamedFullRF)
        XCTAssertEqual(streamedFullRF.shape, [1, 13, 8, 8, 3])
        let diffFullRF = maxAbsDiff(full, streamedFullRF)

        XCTAssertLessThan(diffHalo2, diffHalo1, "Halo=2 must reduce kT=3 seam error vs halo=1 (\(diffHalo2) vs \(diffHalo1))")
        XCTAssertLessThan(diffHalo4, diffHalo2, "Halo=4 must further reduce kT=3 seam error vs halo=2 (\(diffHalo4) vs \(diffHalo2))")
        XCTAssertLessThan(diffFullRF, 1e-4, "Full receptive-field halo must match untiled kT=3 decode exactly to < 1e-4 (got \(diffFullRF))")

        // Also test a 2-stage kT=3 non-center-tap VAE (exact latent RF = 2) with default halo = 2 across 4 chunks -> < 1e-4 exact match.
        var shallowWeights = vaeWeights
        for key in [
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.weight",
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.weight",
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.weight",
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.weight",
            "decoder.conv_out.conv.weight",
        ] {
            let w = shallowWeights[key]!
            // Slice center temporal tap [Out, In, 1, 1, 1] while keeping decoder.conv_in & upsampler as full kT=3!
            shallowWeights[key] = w[0..., 0..., 1 ..< 2, 0..., 0...]
        }
        let shallowVAE = MLXLTXVideoVAE(config: vaeCfg, store: MLXWeightStore(tensors: shallowWeights, convLayout: .oihw, computeDType: .float32))
        let shallowFull = try shallowVAE.decode(z)
        var shallowChunks: [MLXArray] = []
        try shallowVAE.decodeStreaming(z, temporalChunkLatents: 2, temporalHaloLatents: 2) { chunk in
            shallowChunks.append(chunk)
        }
        let shallowStreamed = concatenated(shallowChunks, axis: 1)
        eval(shallowFull, shallowStreamed)
        XCTAssertEqual(shallowStreamed.shape, [1, 13, 8, 8, 3])
        XCTAssertLessThan(maxAbsDiff(shallowFull, shallowStreamed), 1e-4,
                          "Default halo=2 must match untiled kT=3 decode to < 1e-4 when receptive field <= 2 latents")
    }

    // MARK: - 12. Real Offline swift-transformers CLIP & T5 Tokenizer Loading & Tokenization

    func testOfflineSwiftTransformersCLIPAndT5TokenizersLoadAndTokenize() async throws {
        let clipTokBlob = tempRoot.appending(path: "blobs/sha_clip_tok")
        let clipCfgBlob = tempRoot.appending(path: "blobs/sha_clip_cfg")
        let t5TokBlob = tempRoot.appending(path: "blobs/sha_t5_tok")
        let t5CfgBlob = tempRoot.appending(path: "blobs/sha_t5_cfg")
        try writeOfflineCLIPTokenizerBlobs(tokURL: clipTokBlob, cfgURL: clipCfgBlob)
        try writeOfflineT5TokenizerBlobs(tokURL: t5TokBlob, cfgURL: t5CfgBlob)

        let tokenizers: [MLXManifest.TokenizerComponent] = [
            .init(role: .clipL, directory: "tokenizer", files: ["tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"]),
            .init(role: .t5xxl, directory: "tokenizer_2", files: ["tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json"]),
        ]
        let sources: [String: URL] = [
            "tokenizer/tokenizer.json": clipTokBlob,
            "tokenizer/tokenizer_config.json": clipCfgBlob,
            "tokenizer_2/tokenizer.json": t5TokBlob,
            "tokenizer_2/tokenizer_config.json": t5CfgBlob,
        ]

        let mount = try MLXTokenizerMount(tokenizers: tokenizers, sources: sources)
        let clipTok = try await mount.loadTokenizer(for: .clipL)
        let t5Tok = try await mount.loadTokenizer(for: .t5xxl)

        // CLIP: "Sun rain" -> lowercased BPE merges -> BOS(0), "sun"(6), "rain"(12), EOS(1), padded with EOS(1) to 8.
        let (clipIDs, eosIdx) = MLXPromptTokenization.clipIDs(prompt: "Sun rain", tokenizer: clipTok, maxLength: 8)
        XCTAssertEqual(clipIDs, [0, 6, 12, 1, 1, 1, 1, 1])
        XCTAssertEqual(eosIdx, 3)

        // T5: "sun rain" -> Unigram metaspace -> "▁sun"(3), "▁rain"(4), "</s>"(1), padded with "<pad>"(0) to 8.
        let (t5IDs, t5Mask) = MLXPromptTokenization.t5IDs(prompt: "sun rain", tokenizer: t5Tok, maxLength: 8)
        XCTAssertEqual(t5IDs, [3, 4, 1, 0, 0, 0, 0, 0])
        XCTAssertEqual(t5Mask, [1, 1, 1, 0, 0, 0, 0, 0])
    }

    // MARK: - 13. Shard-Index Subdirectory Collision & Shared-Blob Byte Deduplication

    func testShardIndexValidationKeyedByFullPathDetectsSubdirectoryCollision() throws {
        func blob(_ name: String) -> URL { tempRoot.appending(path: "blobs/\(name)") }
        let aShard = blob("a0.safetensors")
        let bShard = blob("b0.safetensors")
        try writeSafetensors(to: aShard, tensors: ["a.weight": ("F32", [4], float32Data([1, 2, 3, 4]))])
        try writeSafetensors(to: bShard, tensors: ["b.weight": ("F32", [4], float32Data([5, 6, 7, 8]))])

        let aIdx = blob("a_idx.json")
        let bIdx = blob("b_idx.json")
        try writeJSON(["weight_map": ["a.weight": "0.safetensors"]], to: aIdx)
        try writeJSON(["weight_map": ["b.weight": "0.safetensors"]], to: bIdx)

        let manifest = MLXManifest(
            schemaVersion: 1,
            recipe: .init(architecture: .flux1Schnell, scheduler: "rectified-flow-euler", sigmas: nil, spatialGrid: 16, temporalStep: nil),
            components: [
                .init(role: .transformer, configFile: nil, shardIndex: "a/model.safetensors.index.json",
                      weightFiles: ["a/0.safetensors"], precision: "bf16", quantization: nil, keyPrefix: nil),
                .init(role: .vae, configFile: nil, shardIndex: "b/model.safetensors.index.json",
                      weightFiles: ["b/0.safetensors"], precision: "bf16", quantization: nil, keyPrefix: nil),
            ],
            tokenizers: []
        )
        let validSources: [String: URL] = [
            "a/model.safetensors.index.json": aIdx,
            "a/0.safetensors": aShard,
            "b/model.safetensors.index.json": bIdx,
            "b/0.safetensors": bShard,
        ]
        _ = try MLXManifestValidator.validateOnDisk(manifest, sources: validSources)

        // Corrupt b's index to map "a.weight" -> "0.safetensors": same basename exists in a/0.safetensors,
        // NOT b/0.safetensors, so full-path validation MUST reject it naming "b/0.safetensors".
        let badBIdx = blob("b_idx_bad.json")
        try writeJSON(["weight_map": ["a.weight": "0.safetensors"]], to: badBIdx)
        var badSources = validSources
        badSources["b/model.safetensors.index.json"] = badBIdx
        XCTAssertThrowsError(try MLXManifestValidator.validateOnDisk(manifest, sources: badSources)) { error in
            let msg = error.localizedDescription
            XCTAssertTrue(msg.contains("b/0.safetensors"), "Error should cite full shard path b/0.safetensors, got: \(msg)")
        }
    }

    @MainActor
    func testSharedBlobByteDeduplicationAcrossPlanRecordAndRemainingBytes() throws {
        let sharedSHA = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let uniqueSHA = "1111111111111111111111111111111111111111111111111111111111111111"
        let f1 = LocalModelFile(path: "text_encoder_2/0.safetensors", size: 4096, sha256: sharedSHA, origin: "repo@rev")
        let f2 = LocalModelFile(path: "alias_encoder_2/0.safetensors", size: 4096, sha256: sharedSHA, origin: "repo@rev")
        let f3 = LocalModelFile(path: "transformer/0.safetensors", size: 1024, sha256: uniqueSHA, origin: "repo@rev")

        let plan = LocalModelPlan(name: "Shared Blob Variant", files: [f1, f2, f3], mapping: nil)
        XCTAssertEqual(plan.bytes, 5120, "LocalModelPlan.bytes must deduplicate shared content-addressed blobs")

        let record = LocalModelRecord(
            ref: LocalModelRef(repo: "org/test", revision: "rev1", variant: "Shared Blob Variant"),
            group: .video, title: "Test", pipelineTag: nil, gated: false,
            files: [f1, f2, f3], hasCard: false, installed: false, mapping: nil
        )
        XCTAssertEqual(record.downloadBytes, 5120, "LocalModelRecord.downloadBytes must deduplicate shared blobs")

        // Write a 1000-byte .part file for the shared blob and verify remainingBytes deducts it once.
        let blobsDir = tempRoot.appending(path: "blobs")
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        let partURL = blobsDir.appending(path: f1.blob + ".part")
        try Data(repeating: 0, count: 1000).write(to: partURL)

        let library = LocalModelLibrary(root: tempRoot)
        XCTAssertEqual(library.remainingBytes(record.files), 4120,
                       "remainingBytes must deduplicate shared blobs and account for .part progress once")
    }

    // MARK: - 14. Config-Driven MLXMediaRuntime E2E, Warm Cache, Eviction, Mid-Gen Unload, & Cancellation

    private func buildTinyFLUXOnDisk(subdir: String) throws -> (manifest: MLXManifest, sources: [String: URL], fingerprint: String) {
        let dir = tempRoot.appending(path: subdir)
        func url(_ name: String) -> URL { dir.appending(path: name) }

        // Config JSONs (proving config-driven loading from component.configFile)
        try writeJSON([
            "vocab_size": 16, "hidden_size": 8, "intermediate_size": 16,
            "num_hidden_layers": 1, "num_attention_heads": 2, "max_position_embeddings": 16,
        ], to: url("clip_cfg.json"))
        try writeJSON([
            "vocab_size": 16, "d_model": 8, "d_kv": 4, "d_ff": 16,
            "num_layers": 1, "num_heads": 2, "relative_attention_num_buckets": 8, "relative_attention_max_distance": 16,
        ], to: url("t5_cfg.json"))
        try writeJSON([
            "in_channels": 16, "num_attention_heads": 2, "attention_head_dim": 8,
            "joint_attention_dim": 8, "pooled_projection_dim": 8,
            "num_layers": 1, "num_single_layers": 1, "axes_dims_rope": [2, 2, 4], "mlp_ratio": 2, "guidance_embeds": false,
        ], to: url("dit_cfg.json"))
        // block_out_channels = [4, 4] -> spatialScaleFactor = 2 (16x16 px <-> 8x8 latents -> 4x4 packed tokens)
        try writeJSON([
            "in_channels": 3, "out_channels": 3, "latent_channels": 4,
            "block_out_channels": [4, 4], "layers_per_block": 0, "norm_num_groups": 2,
        ], to: url("vae_cfg.json"))

        try writeOfflineCLIPTokenizerBlobs(tokURL: url("clip_tok.json"), cfgURL: url("clip_tok_cfg.json"))
        try writeOfflineT5TokenizerBlobs(tokURL: url("t5_tok.json"), cfgURL: url("t5_tok_cfg.json"))

        // Tiny CLIP weights
        try writeSafetensors(to: url("clip.safetensors"), arrays: [
            "text_model.embeddings.token_embedding.weight": detArray([16, 8], seed: 801, scale: 0.2),
            "text_model.embeddings.position_embedding.weight": detArray([16, 8], seed: 802, scale: 0.1),
            "text_model.encoder.layers.0.layer_norm1.weight": MLXArray.ones([8]),
            "text_model.encoder.layers.0.layer_norm1.bias": MLXArray.zeros([8]),
            "text_model.encoder.layers.0.self_attn.q_proj.weight": detArray([8, 8], seed: 803, scale: 0.15),
            "text_model.encoder.layers.0.self_attn.k_proj.weight": detArray([8, 8], seed: 804, scale: 0.15),
            "text_model.encoder.layers.0.self_attn.v_proj.weight": detArray([8, 8], seed: 805, scale: 0.15),
            "text_model.encoder.layers.0.self_attn.out_proj.weight": detArray([8, 8], seed: 806, scale: 0.15),
            "text_model.encoder.layers.0.layer_norm2.weight": MLXArray.ones([8]),
            "text_model.encoder.layers.0.layer_norm2.bias": MLXArray.zeros([8]),
            "text_model.encoder.layers.0.mlp.fc1.weight": detArray([16, 8], seed: 807, scale: 0.15),
            "text_model.encoder.layers.0.mlp.fc2.weight": detArray([8, 16], seed: 808, scale: 0.15),
            "text_model.final_layer_norm.weight": MLXArray.ones([8]),
            "text_model.final_layer_norm.bias": MLXArray.zeros([8]),
        ])

        // Tiny T5 weights
        try writeSafetensors(to: url("t5.safetensors"), arrays: [
            "shared.weight": detArray([16, 8], seed: 810, scale: 0.2),
            "t5_blocks.0.attention.SelfAttention.relative_attention_bias.weight": detArray([8, 2], seed: 811, scale: 0.1),
            "t5_blocks.0.attention.layer_norm.weight": MLXArray.ones([8]),
            "t5_blocks.0.attention.SelfAttention.q.weight": detArray([8, 8], seed: 812, scale: 0.15),
            "t5_blocks.0.attention.SelfAttention.k.weight": detArray([8, 8], seed: 813, scale: 0.15),
            "t5_blocks.0.attention.SelfAttention.v.weight": detArray([8, 8], seed: 814, scale: 0.15),
            "t5_blocks.0.attention.SelfAttention.o.weight": detArray([8, 8], seed: 815, scale: 0.15),
            "t5_blocks.0.ff.layer_norm.weight": MLXArray.ones([8]),
            "t5_blocks.0.ff.DenseReluDense.wi_0.weight": detArray([16, 8], seed: 816, scale: 0.15),
            "t5_blocks.0.ff.DenseReluDense.wi_1.weight": detArray([16, 8], seed: 817, scale: 0.15),
            "t5_blocks.0.ff.DenseReluDense.wo.weight": detArray([8, 16], seed: 818, scale: 0.15),
            "final_layer_norm.weight": MLXArray.ones([8]),
        ])

        // Tiny FLUX transformer weights
        let d = 16, hd = 8, mlpD = 32
        try writeSafetensors(to: url("dit.safetensors"), arrays: [
            "x_embedder.weight": detArray([d, 16], seed: 820, scale: 0.15),
            "context_embedder.weight": detArray([d, 8], seed: 821, scale: 0.15),
            "time_text_embed.timestep_embedder.linear_1.weight": detArray([d, 256], seed: 822, scale: 0.15),
            "time_text_embed.timestep_embedder.linear_2.weight": detArray([d, d], seed: 823, scale: 0.15),
            "time_text_embed.text_embedder.linear_1.weight": detArray([d, 8], seed: 824, scale: 0.15),
            "time_text_embed.text_embedder.linear_2.weight": detArray([d, d], seed: 825, scale: 0.15),
            "transformer_blocks.0.norm1.linear.weight": detArray([6 * d, d], seed: 826, scale: 0.15),
            "transformer_blocks.0.norm1_context.linear.weight": detArray([6 * d, d], seed: 827, scale: 0.15),
            "transformer_blocks.0.attn.to_q.weight": detArray([d, d], seed: 828, scale: 0.15),
            "transformer_blocks.0.attn.to_k.weight": detArray([d, d], seed: 829, scale: 0.15),
            "transformer_blocks.0.attn.to_v.weight": detArray([d, d], seed: 830, scale: 0.15),
            "transformer_blocks.0.attn.norm_q.weight": MLXArray.ones([hd]),
            "transformer_blocks.0.attn.norm_k.weight": MLXArray.ones([hd]),
            "transformer_blocks.0.attn.add_q_proj.weight": detArray([d, d], seed: 831, scale: 0.15),
            "transformer_blocks.0.attn.add_k_proj.weight": detArray([d, d], seed: 832, scale: 0.15),
            "transformer_blocks.0.attn.add_v_proj.weight": detArray([d, d], seed: 833, scale: 0.15),
            "transformer_blocks.0.attn.norm_added_q.weight": MLXArray.ones([hd]),
            "transformer_blocks.0.attn.norm_added_k.weight": MLXArray.ones([hd]),
            "transformer_blocks.0.attn.to_out.0.weight": detArray([d, d], seed: 834, scale: 0.15),
            "transformer_blocks.0.attn.to_add_out.weight": detArray([d, d], seed: 835, scale: 0.15),
            "transformer_blocks.0.ff.linear1.weight": detArray([mlpD, d], seed: 836, scale: 0.15),
            "transformer_blocks.0.ff.linear2.weight": detArray([d, mlpD], seed: 837, scale: 0.15),
            "transformer_blocks.0.ff_context.linear1.weight": detArray([mlpD, d], seed: 838, scale: 0.15),
            "transformer_blocks.0.ff_context.linear2.weight": detArray([d, mlpD], seed: 839, scale: 0.15),
            "single_transformer_blocks.0.norm.linear.weight": detArray([3 * d, d], seed: 840, scale: 0.15),
            "single_transformer_blocks.0.proj_mlp.weight": detArray([mlpD, d], seed: 841, scale: 0.15),
            "single_transformer_blocks.0.attn.to_q.weight": detArray([d, d], seed: 842, scale: 0.15),
            "single_transformer_blocks.0.attn.to_k.weight": detArray([d, d], seed: 843, scale: 0.15),
            "single_transformer_blocks.0.attn.to_v.weight": detArray([d, d], seed: 844, scale: 0.15),
            "single_transformer_blocks.0.attn.norm_q.weight": MLXArray.ones([hd]),
            "single_transformer_blocks.0.attn.norm_k.weight": MLXArray.ones([hd]),
            "single_transformer_blocks.0.proj_out.weight": detArray([d, d + mlpD], seed: 845, scale: 0.15),
            "norm_out.linear.weight": detArray([2 * d, d], seed: 846, scale: 0.15),
            "proj_out.weight": detArray([16, d], seed: 847, scale: 0.15),
        ])

        // Tiny FLUX VAE (OHWI layout, 2 blocks -> spatialScaleFactor = 2, high-contrast conv_out for LocalFrames.checkImage)
        var vw: [String: MLXArray] = [
            "encoder.conv_in.conv2d.weight": detArray([4, 3, 3, 3], seed: 850, scale: 0.2),
            "encoder.conv_in.conv2d.bias": MLXArray.zeros([4]),
            "encoder.down_blocks.0.downsamplers.0.conv.weight": detArray([4, 3, 3, 4], seed: 851, scale: 0.2),
            "encoder.down_blocks.0.downsamplers.0.conv.bias": MLXArray.zeros([4]),
            "encoder.conv_norm_out.norm.weight": MLXArray.ones([4]),
            "encoder.conv_norm_out.norm.bias": MLXArray.zeros([4]),
            "encoder.conv_out.conv2d.weight": detArray([8, 3, 3, 4], seed: 852, scale: 0.2),
            "encoder.conv_out.conv2d.bias": MLXArray.zeros([8]),
            "decoder.conv_in.conv2d.weight": detArray([4, 3, 3, 4], seed: 853, scale: 0.4),
            "decoder.conv_in.conv2d.bias": MLXArray.zeros([4]),
            "decoder.up_blocks.0.upsamplers.0.conv.weight": detArray([4, 3, 3, 4], seed: 854, scale: 0.4),
            "decoder.up_blocks.0.upsamplers.0.conv.bias": MLXArray.zeros([4]),
            "decoder.conv_norm_out.norm.weight": MLXArray.ones([4]),
            "decoder.conv_norm_out.norm.bias": MLXArray.zeros([4]),
            "decoder.conv_out.conv2d.weight": detArray([3, 3, 3, 4], seed: 855, scale: 0.8),
            "decoder.conv_out.conv2d.bias": MLXArray.zeros([3]),
        ]
        func addRes(_ p: String, _ s: Int) {
            vw["\(p).norm1.weight"] = MLXArray.ones([4])
            vw["\(p).norm1.bias"] = MLXArray.zeros([4])
            vw["\(p).conv1.weight"] = detArray([4, 3, 3, 4], seed: s, scale: 0.2)
            vw["\(p).conv1.bias"] = MLXArray.zeros([4])
            vw["\(p).norm2.weight"] = MLXArray.ones([4])
            vw["\(p).norm2.bias"] = MLXArray.zeros([4])
            vw["\(p).conv2.weight"] = detArray([4, 3, 3, 4], seed: s + 1, scale: 0.2)
            vw["\(p).conv2.bias"] = MLXArray.zeros([4])
        }
        func addAttn(_ p: String, _ s: Int) {
            vw["\(p).group_norm.weight"] = MLXArray.ones([4])
            vw["\(p).group_norm.bias"] = MLXArray.zeros([4])
            vw["\(p).to_q.weight"] = detArray([4, 4], seed: s, scale: 0.15)
            vw["\(p).to_k.weight"] = detArray([4, 4], seed: s + 1, scale: 0.15)
            vw["\(p).to_v.weight"] = detArray([4, 4], seed: s + 2, scale: 0.15)
            vw["\(p).to_out.0.weight"] = detArray([4, 4], seed: s + 3, scale: 0.15)
        }
        addRes("encoder.mid_block.resnets.0", 860)
        addAttn("encoder.mid_block.attentions.0", 862)
        addRes("encoder.mid_block.resnets.1", 866)
        addRes("decoder.mid_block.resnets.0", 868)
        addAttn("decoder.mid_block.attentions.0", 870)
        addRes("decoder.mid_block.resnets.1", 874)
        addRes("decoder.up_blocks.0.resnets.0", 876)
        addRes("decoder.up_blocks.1.resnets.0", 878)
        try writeSafetensors(to: url("vae.safetensors"), arrays: vw)

        let manifest = MLXManifest(
            schemaVersion: 1,
            recipe: .init(architecture: .flux1Schnell, scheduler: "rectified-flow-euler", sigmas: nil, spatialGrid: 4, temporalStep: nil),
            components: [
                .init(role: .transformer, configFile: "transformer/config.json", shardIndex: nil,
                      weightFiles: ["transformer/0.safetensors"], precision: "f32", quantization: nil, keyPrefix: nil),
                .init(role: .vae, configFile: "vae/config.json", shardIndex: nil,
                      weightFiles: ["vae/0.safetensors"], precision: "f32", quantization: nil, keyPrefix: nil, convLayout: .ohwi),
                .init(role: .clipL, configFile: "text_encoder/config.json", shardIndex: nil,
                      weightFiles: ["text_encoder/0.safetensors"], precision: "f32", quantization: nil, keyPrefix: nil),
                .init(role: .t5xxl, configFile: "text_encoder_2/config.json", shardIndex: nil,
                      weightFiles: ["text_encoder_2/0.safetensors"], precision: "f32", quantization: nil, keyPrefix: nil),
            ],
            tokenizers: [
                .init(role: .clipL, directory: "tokenizer", files: ["tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"]),
                .init(role: .t5xxl, directory: "tokenizer_2", files: ["tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json"]),
            ]
        )
        let sources: [String: URL] = [
            "transformer/config.json": url("dit_cfg.json"),
            "transformer/0.safetensors": url("dit.safetensors"),
            "vae/config.json": url("vae_cfg.json"),
            "vae/0.safetensors": url("vae.safetensors"),
            "text_encoder/config.json": url("clip_cfg.json"),
            "text_encoder/0.safetensors": url("clip.safetensors"),
            "text_encoder_2/config.json": url("t5_cfg.json"),
            "text_encoder_2/0.safetensors": url("t5.safetensors"),
            "tokenizer/tokenizer.json": url("clip_tok.json"),
            "tokenizer/tokenizer_config.json": url("clip_tok_cfg.json"),
            "tokenizer_2/tokenizer.json": url("t5_tok.json"),
            "tokenizer_2/tokenizer_config.json": url("t5_tok_cfg.json"),
        ]
        return (manifest, sources, "fp-flux-\(subdir)")
    }

    private func buildTinyLTXOnDisk(subdir: String) throws -> (manifest: MLXManifest, sources: [String: URL], fingerprint: String) {
        let dir = tempRoot.appending(path: subdir)
        func url(_ name: String) -> URL { dir.appending(path: name) }

        try writeJSON([
            "vocab_size": 16, "d_model": 8, "d_kv": 4, "d_ff": 16,
            "num_layers": 1, "num_heads": 2, "relative_attention_num_buckets": 8, "relative_attention_max_distance": 16,
        ], to: url("t5_cfg.json"))
        try writeJSON([
            "in_channels": 4, "out_channels": 4, "num_attention_heads": 2, "attention_head_dim": 6,
            "num_layers": 1, "caption_channels": 8, "standardization_norm": "rms_norm", "causal_temporal_rope": true,
        ], to: url("dit_cfg.json"))
        try writeJSON([
            "latent_channels": 4, "patch_size": 2, "patch_size_t": 1,
            "spatial_compression": 4, "temporal_compression": 2,
            "causal_encoder": true, "causal_decoder": false, "timestep_conditioning": false,
            "encoder_blocks_spec": [
                ["kind": "downsample", "stride": [1, 2, 2], "in_channels": 8, "out_channels": 8],
            ],
            "decoder_blocks_spec": [
                ["kind": "res", "layers": 1, "channels": 8],
                ["kind": "upsample", "stride": [2, 2, 2], "in_channels": 8, "upscale_factor": 2, "residual": true],
                ["kind": "res", "layers": 1, "channels": 4],
            ],
        ], to: url("vae_cfg.json"))

        try writeOfflineT5TokenizerBlobs(tokURL: url("t5_tok.json"), cfgURL: url("t5_tok_cfg.json"))
        try writeSafetensors(to: url("t5.safetensors"), arrays: [
            "shared.weight": detArray([16, 8], seed: 901, scale: 0.2),
            "t5_blocks.0.attention.SelfAttention.relative_attention_bias.weight": detArray([8, 2], seed: 902, scale: 0.1),
            "t5_blocks.0.attention.layer_norm.weight": MLXArray.ones([8]),
            "t5_blocks.0.attention.SelfAttention.q.weight": detArray([8, 8], seed: 903, scale: 0.15),
            "t5_blocks.0.attention.SelfAttention.k.weight": detArray([8, 8], seed: 904, scale: 0.15),
            "t5_blocks.0.attention.SelfAttention.v.weight": detArray([8, 8], seed: 905, scale: 0.15),
            "t5_blocks.0.attention.SelfAttention.o.weight": detArray([8, 8], seed: 906, scale: 0.15),
            "t5_blocks.0.ff.layer_norm.weight": MLXArray.ones([8]),
            "t5_blocks.0.ff.DenseReluDense.wi_0.weight": detArray([16, 8], seed: 907, scale: 0.15),
            "t5_blocks.0.ff.DenseReluDense.wi_1.weight": detArray([16, 8], seed: 908, scale: 0.15),
            "t5_blocks.0.ff.DenseReluDense.wo.weight": detArray([8, 16], seed: 909, scale: 0.15),
            "final_layer_norm.weight": MLXArray.ones([8]),
        ])

        // Combined checkpoint with `model.diffusion_model.` + `vae.` prefixes (matching real Lightricks single-file layout!)
        let d = 12
        let combined: [String: MLXArray] = [
            "model.diffusion_model.patchify_proj.weight": detArray([d, 4], seed: 910, scale: 0.15),
            "model.diffusion_model.adaln_single.emb.timestep_embedder.linear_1.weight": detArray([d, 256], seed: 911, scale: 0.15),
            "model.diffusion_model.adaln_single.emb.timestep_embedder.linear_2.weight": detArray([d, d], seed: 912, scale: 0.15),
            "model.diffusion_model.adaln_single.linear.weight": detArray([6 * d, d], seed: 913, scale: 0.15),
            "model.diffusion_model.caption_projection.linear_1.weight": detArray([d, 8], seed: 914, scale: 0.15),
            "model.diffusion_model.caption_projection.linear_2.weight": detArray([d, d], seed: 915, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.scale_shift_table": detArray([6, d], seed: 916, scale: 0.02),
            "model.diffusion_model.transformer_blocks.0.attn1.to_q.weight": detArray([d, d], seed: 917, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn1.to_k.weight": detArray([d, d], seed: 918, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn1.to_v.weight": detArray([d, d], seed: 919, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn1.q_norm.weight": MLXArray.ones([d]),
            "model.diffusion_model.transformer_blocks.0.attn1.k_norm.weight": MLXArray.ones([d]),
            "model.diffusion_model.transformer_blocks.0.attn1.to_out.0.weight": detArray([d, d], seed: 920, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn2.to_q.weight": detArray([d, d], seed: 921, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn2.to_k.weight": detArray([d, d], seed: 922, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn2.to_v.weight": detArray([d, d], seed: 923, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.attn2.q_norm.weight": MLXArray.ones([d]),
            "model.diffusion_model.transformer_blocks.0.attn2.k_norm.weight": MLXArray.ones([d]),
            "model.diffusion_model.transformer_blocks.0.attn2.to_out.0.weight": detArray([d, d], seed: 924, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.ff.net.0.proj.weight": detArray([2 * d, d], seed: 925, scale: 0.15),
            "model.diffusion_model.transformer_blocks.0.ff.net.2.weight": detArray([d, 2 * d], seed: 926, scale: 0.15),
            "model.diffusion_model.scale_shift_table": detArray([2, d], seed: 927, scale: 0.02),
            "model.diffusion_model.proj_out.weight": detArray([4, d], seed: 928, scale: 0.15),
            // VAE (PyTorch OIHWD layout with kT = 3 on decoder convs)
            "vae.per_channel_statistics.mean-of-means": MLXArray.zeros([4]),
            "vae.per_channel_statistics.std-of-means": MLXArray.ones([4]),
            "vae.encoder.conv_in.conv.weight": detArray([8, 12, 1, 1, 1], seed: 930, scale: 0.2),
            "vae.encoder.conv_in.conv.bias": MLXArray.zeros([8]),
            "vae.encoder.down_blocks.0.conv.conv.weight": detArray([2, 8, 1, 1, 1], seed: 931, scale: 0.2),
            "vae.encoder.down_blocks.0.conv.conv.bias": MLXArray.zeros([2]),
            "vae.encoder.conv_out.conv.weight": detArray([8, 8, 1, 1, 1], seed: 932, scale: 0.2),
            "vae.encoder.conv_out.conv.bias": MLXArray.zeros([8]),
            "vae.decoder.conv_in.conv.weight": detArray([8, 4, 3, 1, 1], seed: 933, scale: 0.4),
            "vae.decoder.conv_in.conv.bias": MLXArray.zeros([8]),
            "vae.decoder.up_blocks.0.res_blocks.0.conv1.conv.weight": detArray([8, 8, 3, 1, 1], seed: 934, scale: 0.2),
            "vae.decoder.up_blocks.0.res_blocks.0.conv1.conv.bias": MLXArray.zeros([8]),
            "vae.decoder.up_blocks.0.res_blocks.0.conv2.conv.weight": detArray([8, 8, 3, 1, 1], seed: 935, scale: 0.2),
            "vae.decoder.up_blocks.0.res_blocks.0.conv2.conv.bias": MLXArray.zeros([8]),
            "vae.decoder.up_blocks.1.conv.conv.weight": detArray([32, 8, 3, 1, 1], seed: 936, scale: 0.35),
            "vae.decoder.up_blocks.1.conv.conv.bias": MLXArray.zeros([32]),
            "vae.decoder.up_blocks.2.res_blocks.0.conv1.conv.weight": detArray([4, 4, 3, 1, 1], seed: 937, scale: 0.2),
            "vae.decoder.up_blocks.2.res_blocks.0.conv1.conv.bias": MLXArray.zeros([4]),
            "vae.decoder.up_blocks.2.res_blocks.0.conv2.conv.weight": detArray([4, 4, 3, 1, 1], seed: 938, scale: 0.2),
            "vae.decoder.up_blocks.2.res_blocks.0.conv2.conv.bias": MLXArray.zeros([4]),
            "vae.decoder.conv_out.conv.weight": detArray([12, 4, 3, 1, 1], seed: 939, scale: 0.8),
            "vae.decoder.conv_out.conv.bias": MLXArray.zeros([12]),
        ]
        try writeSafetensors(to: url("ltx.safetensors"), arrays: combined)

        let manifest = MLXManifest(
            schemaVersion: 1,
            recipe: .init(architecture: .ltxVideoDistilled, scheduler: "ltx-distilled-euler",
                          sigmas: [1.0, 0.5], spatialGrid: 4, temporalStep: 2),
            components: [
                .init(role: .transformer, configFile: "transformer/config.json", shardIndex: nil,
                      weightFiles: ["ltx.safetensors"], precision: "f32", quantization: nil,
                      keyPrefix: "model.diffusion_model."),
                .init(role: .vae, configFile: "vae/config.json", shardIndex: nil,
                      weightFiles: ["ltx.safetensors"], precision: "f32", quantization: nil,
                      keyPrefix: "vae.", convLayout: .oihw),
                .init(role: .t5xxl, configFile: "text_encoder_2/config.json", shardIndex: nil,
                      weightFiles: ["text_encoder_2/0.safetensors"], precision: "f32", quantization: nil, keyPrefix: nil),
            ],
            tokenizers: [
                .init(role: .t5xxl, directory: "tokenizer_2", files: ["tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json"]),
            ]
        )
        let sources: [String: URL] = [
            "transformer/config.json": url("dit_cfg.json"),
            "vae/config.json": url("vae_cfg.json"),
            "text_encoder_2/config.json": url("t5_cfg.json"),
            "ltx.safetensors": url("ltx.safetensors"),
            "text_encoder_2/0.safetensors": url("t5.safetensors"),
            "tokenizer_2/tokenizer.json": url("t5_tok.json"),
            "tokenizer_2/tokenizer_config.json": url("t5_tok_cfg.json"),
        ]
        return (manifest, sources, "fp-ltx-\(subdir)")
    }

    func testMLXMediaRuntimeImageAndVideoE2ECacheReuseEvictionAndMidGenerationUnload() async throws {
        let runtime = MLXMediaRuntime(idleTimeoutSeconds: 0.3)
        await runtime.setStagingOverride(false)

        let flux = try buildTinyFLUXOnDisk(subdir: "e2e_flux")
        let ltx = try buildTinyLTXOnDisk(subdir: "e2e_ltx")

        // 1. FLUX .textToImage cold load
        let img1 = try await runtime.generateImage(
            modelID: "flux-tiny", title: "Tiny FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 2, cfgScale: 1),
            operation: .textToImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 42, reference: nil, status: { _ in }
        )
        try LocalFrames.checkImage(img1.png, width: 16, height: 16)
        XCTAssertGreaterThan(img1.peakMemory, 0)
        let fluxLoadsAfter1 = await runtime.componentLoadCount(modelID: "flux-tiny", role: "transformer")
        XCTAssertEqual(fluxLoadsAfter1, 1)

        // 2. FLUX .referenceImage warm resident cache reuse (transformer & tokenizers must NOT reload)
        let img2 = try await runtime.generateImage(
            modelID: "flux-tiny", title: "Tiny FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 2, cfgScale: 1),
            operation: .referenceImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 43, reference: img1.png, status: { _ in }
        )
        try LocalFrames.checkImage(img2.png, width: 16, height: 16)
        let fluxLoadsAfter2 = await runtime.componentLoadCount(modelID: "flux-tiny", role: "transformer")
        let clipTokLoadsAfter2 = await runtime.componentLoadCount(modelID: "flux-tiny", role: "tokenizer.clip_l")
        XCTAssertEqual(fluxLoadsAfter2, 1, "Shot 2 on same model must reuse warm resident transformer")
        XCTAssertEqual(clipTokLoadsAfter2, 1, "Shot 2 on same model must reuse warm mounted tokenizer")

        // 3. Switch to LTX-Video T2V -> evicts FLUX cache, produces valid playable H.264 MP4
        let clip1 = try await runtime.generateVideo(
            modelID: "ltx-tiny", title: "Tiny LTX",
            manifest: ltx.manifest, fingerprint: ltx.fingerprint, sources: ltx.sources,
            settings: .init(steps: 2, cfgScale: 1),
            prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 7,
            startFrame: nil, showPreview: true, progress: { _ in }
        )
        let inspect1 = try await EngineVideo.inspect(clip1.mp4)
        XCTAssertNil(EngineVideo.problem(inspect1, width: 32, height: 32, frames: 5, fps: 24))
        let activeAfterSwitch = await runtime.loadedModelID()
        XCTAssertEqual(activeAfterSwitch, "ltx-tiny", "Switching models must evict the previous model from resident cache")

        // 4. LTX-Video .startFrame I2V -> warm cache hit + valid playable MP4
        let startPNG = try LocalFrames.syntheticFrame(layout: 0, width: 32, height: 32)
        let clip2 = try await runtime.generateVideo(
            modelID: "ltx-tiny", title: "Tiny LTX",
            manifest: ltx.manifest, fingerprint: ltx.fingerprint, sources: ltx.sources,
            settings: .init(steps: 2, cfgScale: 1),
            prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 8,
            startFrame: startPNG, showPreview: false, progress: { _ in }
        )
        let inspect2 = try await EngineVideo.inspect(clip2.mp4)
        XCTAssertNil(EngineVideo.problem(inspect2, width: 32, height: 32, frames: 5, fps: 24))
        let ltxLoadsAfter2 = await runtime.componentLoadCount(modelID: "ltx-tiny", role: "transformer")
        XCTAssertEqual(ltxLoadsAfter2, 1, "Second LTX shot must reuse warm resident transformer")

        // 5. Mid-generation unload() safety: invoke unload() while generation is active;
        //    the active run must finish cleanly AND cache must clear immediately afterward.
        final class Flag: @unchecked Sendable { var fired = false }
        let fired = Flag()
        let img3 = try await runtime.generateImage(
            modelID: "flux-tiny", title: "Tiny FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 2, cfgScale: 1),
            operation: .textToImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 99, reference: nil
        ) { msg in
            if msg.contains("Step 1") && !fired.fired {
                fired.fired = true
                runtime.evictSync(modelID: "flux-tiny")
            }
        }
        try LocalFrames.checkImage(img3.png, width: 16, height: 16)
        XCTAssertTrue(fired.fired)
        let loadedAfterDeferredEvict = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterDeferredEvict, "Deferred mid-generation eviction must clear cache as soon as the generation completes")

        // 6. Memory-pressure eviction clears resident cache cleanly.
        _ = try await runtime.generateImage(
            modelID: "flux-tiny", title: "Tiny FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 1, cfgScale: 1),
            operation: .textToImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 100, reference: nil, status: { _ in }
        )
        let loadedBeforePressure = await runtime.loadedModelID()
        XCTAssertEqual(loadedBeforePressure, "flux-tiny")
        await runtime.simulateMemoryPressure()
        let loadedAfterPressure = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterPressure, "Memory pressure must unload resident cache")

        // 7. Idle timeout clears resident cache automatically.
        _ = try await runtime.generateImage(
            modelID: "flux-tiny", title: "Tiny FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 1, cfgScale: 1),
            operation: .textToImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 101, reference: nil, status: { _ in }
        )
        try await Task.sleep(for: .milliseconds(450))
        let loadedAfterIdle = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterIdle, "Idle timeout must automatically unload resident cache")
    }

    func testMLXMediaRuntimeCancellationAndErrorCleanupRecoverCleanly() async throws {
        let runtime = MLXMediaRuntime(idleTimeoutSeconds: 30)
        await runtime.setStagingOverride(false)
        let flux = try buildTinyFLUXOnDisk(subdir: "e2e_cancel")

        // 1. Mid-step cancellation throws CancellationError and leaves runtime/Metal clean.
        let task = Task {
            try await runtime.generateImage(
                modelID: "flux-cancel", title: "Cancel FLUX",
                manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
                settings: .init(steps: 8, cfgScale: 1),
                operation: .textToImage, prompt: "Sun rain",
                width: 16, height: 16, seed: 5, reference: nil, status: { _ in }
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            // If it raced and finished before cancellation check, that's fine; otherwise must be CancellationError.
        } catch is CancellationError {
            // Expected
        }

        // 2. Failing forward pass (corrupted transformer missing required tensor) throws LocalModelError cleanly.
        let badDitURL = tempRoot.appending(path: "e2e_cancel/bad_dit.safetensors")
        try writeSafetensors(to: badDitURL, arrays: ["unrelated.weight": MLXArray.ones([4, 4])])
        var brokenSources = flux.sources
        brokenSources["transformer/0.safetensors"] = badDitURL
        do {
            _ = try await runtime.generateImage(
                modelID: "flux-broken", title: "Broken FLUX",
                manifest: flux.manifest, fingerprint: "fp-broken", sources: brokenSources,
                settings: .init(steps: 1, cfgScale: 1),
                operation: .textToImage, prompt: "Sun rain",
                width: 16, height: 16, seed: 6, reference: nil, status: { _ in }
            )
            XCTFail("Expected missing weight tensor error")
        } catch {
            XCTAssertTrue(error is LocalModelError, "Unexpected error type: \(error)")
        }
        let loadedAfterFailure = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterFailure, "Failed generation must evict partially populated cache entry")

        // 3. Subsequent valid generation succeeds immediately on Metal with zero leftover lock or corrupt state.
        let recovered = try await runtime.generateImage(
            modelID: "flux-cancel", title: "Cancel FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 2, cfgScale: 1),
            operation: .textToImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 7, reference: nil, status: { _ in }
        )
        try LocalFrames.checkImage(recovered.png, width: 16, height: 16)
        await runtime.unload()
    }

    // MARK: - 14. Turn 2 Review Gate: Settings recommendations, ModelMappingAgent convLayout, LTX VAE defaults, Staged E2E & Concurrency

    @MainActor
    func testSettingsRecommendationsSelectPinnedMLXDownloads() {
        let image = RecommendedModel.visiblePresets(for: .image, records: [])
        let video = RecommendedModel.visiblePresets(for: .video, records: [])
        XCTAssertEqual(image.first, .flux1SchnellMLX)
        XCTAssertEqual(video.first, .ltxVideoDistilledMLX)
        XCTAssertFalse(RecommendedModel.presets.contains(.miniMaxH3))
        for package in ExternalMLXPackage.catalog {
            let matches = RecommendedModel.visiblePresets(for: package.group, records: []).filter { $0.repo == package.repo }
            XCTAssertEqual(matches.map(\.variant), [package.title])
            XCTAssertEqual(matches.compactMap(\.revision), [package.revision])
        }
        XCTAssertEqual(RecommendedModel.flux1SchnellMLX.repo, MLXCatalog.flux1SchnellRepo)
        XCTAssertEqual(RecommendedModel.flux1SchnellMLX.revision, MLXCatalog.flux1SchnellRevision)
        XCTAssertEqual(RecommendedModel.ltxVideoDistilledMLX.repo, MLXCatalog.ltxVideoRepo)
        XCTAssertEqual(RecommendedModel.ltxVideoDistilledMLX.revision, MLXCatalog.ltxVideoRevision)
    }

    @MainActor
    func testModelBrowserMLXFilterCombinesCategorySearchAndFormat() throws {
        typealias Filter = ModelInstallSheet.Filter
        let textToVideo = Filter(category: .textToVideo, query: "", mlxOnly: true, retry: 0)
        let imageToVideo = Filter(category: .imageToVideo, query: "", mlxOnly: true, retry: 0)
        let imageSearch = Filter(category: .textToImage, query: "Qwen", mlxOnly: true, retry: 0)
        let allFormats = Filter(category: .textToVideo, query: "", mlxOnly: false, retry: 0)
        let wan = try XCTUnwrap(textToVideo.recommendations.first { $0.title.contains("Wan") })
        XCTAssertFalse(imageToVideo.recommendations.contains(wan))
        XCTAssertTrue(imageToVideo.recommendations.contains(.ltxVideoDistilledMLX))
        XCTAssertEqual(imageSearch.recommendations.map(\.title), ["Qwen Image 2.1 Turbo · MLX 8-bit"])

        let wanRecord = LocalModelRecord(ref: .init(repo: wan.repo, revision: try XCTUnwrap(wan.revision), variant: wan.variant),
                                         group: .video, title: wan.title, pipelineTag: nil, gated: false, files: [], hasCard: false)
        XCTAssertTrue(textToVideo.includes(wanRecord))
        XCTAssertFalse(imageToVideo.includes(wanRecord))
        let legacy = LocalModelRecord(ref: .init(repo: "example/legacy", revision: "abc", variant: "GGUF"),
                                      group: .video, title: "Legacy", pipelineTag: "text-to-video", gated: false, files: [], hasCard: false)
        XCTAssertFalse(textToVideo.includes(legacy))
        XCTAssertTrue(allFormats.includes(legacy))
        let unmappedMLX = LocalModelRecord(ref: .init(repo: "example/mlx", revision: "abc", variant: "Full repository"),
                                           group: .video, title: "MLX Video", pipelineTag: "text-to-video", gated: false,
                                           files: [], hasCard: false, hubLibraryName: "mlx")
        XCTAssertTrue(textToVideo.includes(unmappedMLX))
        XCTAssertFalse(imageToVideo.includes(unmappedMLX))

        let hubMLX = HubSearchResult(id: "example/mlx-video", pipelineTag: "text-to-video", downloads: 1, likes: 1,
                                     gated: false, libraryName: "mlx-video")
        let hubGGUF = HubSearchResult(id: "example/mixed-tags", pipelineTag: "text-to-video", downloads: 1, likes: 1,
                                      gated: false, libraryName: "gguf")
        XCTAssertTrue(textToVideo.includes(hubMLX))
        XCTAssertFalse(textToVideo.includes(hubGGUF))
        XCTAssertTrue(allFormats.includes(hubGGUF))
    }

    @MainActor
    func testModelMappingAgentConvLayoutAndPinnedCatalogEvidence() throws {
        // 1. Prompt documents convLayout so agent-mapped VAEs can declare OHWI vs OIHW explicitly.
        let dummyRecord = LocalModelRecord(
            ref: LocalModelRef(repo: "example/custom-flux", revision: "abc", variant: "Custom"),
            group: .image,
            title: "Custom FLUX",
            gated: false,
            files: [.init(path: "vae/0.safetensors", size: 100, sha256: nil)],
            hasCard: false,
            installed: true
        )
        let prompt = ModelMappingAgent.prompt(dummyRecord, card: nil, configuration: nil)
        XCTAssertTrue(prompt.contains("\"convLayout\""), "ModelMappingAgent prompt must document convLayout")

        // 2. Parse accepts valid convLayout ("ohwi" and "oihw") and rejects invalid values.
        func makeReply(convLayoutJSON: String) -> String {
            """
            {
              "engine": "mlx",
              "mlx": {
                "schemaVersion": 1,
                "recipe": { "architecture": "flux1-schnell", "scheduler": "rectified-flow-euler", "spatialGrid": 16 },
                "components": [
                  { "role": "transformer", "weightFiles": ["transformer/0.safetensors"], "precision": "4bit", "quantization": { "bits": 4, "groupSize": 64 } },
                  { "role": "vae", "weightFiles": ["vae/0.safetensors"], "precision": "bf16", "convLayout": \(convLayoutJSON) },
                  { "role": "clip_l", "weightFiles": ["text_encoder/0.safetensors"], "precision": "4bit", "quantization": { "bits": 4, "groupSize": 64 } },
                  { "role": "t5xxl", "weightFiles": ["text_encoder_2/0.safetensors"], "precision": "4bit", "quantization": { "bits": 4, "groupSize": 64 } }
                ],
                "tokenizers": [
                  { "role": "clip_l", "directory": "tokenizer", "files": ["tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"] },
                  { "role": "t5xxl", "directory": "tokenizer_2", "files": ["tokenizer_2/tokenizer.json", "tokenizer_2/tokenizer_config.json"] }
                ]
              },
              "settings": { "steps": 4, "cfgScale": 1 },
              "operations": ["textToImage"],
              "inputs": []
            }
            """
        }

        let ohwiMapping = try ModelMappingAgent.parse(makeReply(convLayoutJSON: "\"ohwi\""))
        XCTAssertEqual(ohwiMapping.mlx?.component(.vae)?.convLayout, .ohwi)

        let oihwMapping = try ModelMappingAgent.parse(makeReply(convLayoutJSON: "\"oihw\""))
        XCTAssertEqual(oihwMapping.mlx?.component(.vae)?.convLayout, .oihw)

        let nullLayoutMapping = try ModelMappingAgent.parse(makeReply(convLayoutJSON: "null"))
        XCTAssertNil(nullLayoutMapping.mlx?.component(.vae)?.convLayout)

        XCTAssertThrowsError(try ModelMappingAgent.parse(makeReply(convLayoutJSON: "\"nchw\"")),
                             "Unrecognized convLayout must be rejected")

        // 3. Unpinned arbitrary repo whose name happens to contain flux/schnell/4bit must NOT receive synthesized built-in quantization.
        let unpinnedRepo = HubRepository(
            id: "random-user/flux-schnell-4bit-unverified",
            revision: "deadbeef",
            pipelineTag: "text-to-image",
            gated: false,
            libraryName: "mlx",
            tags: [],
            files: [
                .init(path: "transformer/0.safetensors", size: 1000, sha256: "a"),
                .init(path: "vae/0.safetensors", size: 500, sha256: "b"),
                .init(path: "text_encoder/0.safetensors", size: 200, sha256: "c"),
                .init(path: "text_encoder_2/0.safetensors", size: 200, sha256: "d"),
                .init(path: "tokenizer/tokenizer.json", size: 50, sha256: nil),
                .init(path: "tokenizer/tokenizer_config.json", size: 50, sha256: nil),
                .init(path: "tokenizer_2/tokenizer.json", size: 50, sha256: nil),
                .init(path: "tokenizer_2/tokenizer_config.json", size: 50, sha256: nil),
            ],
            card: nil, configuration: nil
        )
        XCTAssertTrue(MLXCatalog.plans(for: unpinnedRepo).isEmpty,
                      "MLXCatalog must not synthesize unverified quantization plans from arbitrary repo names")
    }

    func testLTXVideoVAETimestepConditioningDownsampleSt2AndProductionDefaultStreamingParity() throws {
        // 1. Verify receptive field & bounded streaming halo/chunk derivation on production v0.9.8 config.
        XCTAssertEqual(MLXLTXVAEConfig.v098.temporalReceptiveFieldRadiusLatents, 22)
        XCTAssertEqual(MLXLTXVAEConfig.v098.recommendedTemporalHaloLatents, 1)
        let stagedCfg = MLXLTXVAEConfig.v098.recommendedTemporalChunkSettings(staged: true)
        let residentCfg = MLXLTXVAEConfig.v098.recommendedTemporalChunkSettings(staged: false)
        XCTAssertEqual(stagedCfg.chunkLatents, 2)
        XCTAssertEqual(stagedCfg.haloLatents, 1)
        XCTAssertEqual(residentCfg.chunkLatents, 3)
        XCTAssertEqual(residentCfg.haloLatents, 1)

        // 2. Build a multi-block LTX VAE exercising:
        //    - encoder temporal+spatial downsampling with st = 2 (`downsample3d` with st > 1)
        //    - decoder timestep conditioning (`decoderTimestepConditioning: true`, per-block `time_embedder`,
        //      per-resblock `scale_shift_table`, `last_time_embedder`, `last_scale_shift_table`, `timestep_scale_multiplier`)
        //    - production-default `makeChunkIterator(z)` streaming across 5 interior seams (`totalLatentT = 16`, `core = 3`).
        var cfg = MLXLTXVAEConfig()
        cfg.latentChannels = 4
        cfg.patchSize = 2
        cfg.spatialCompression = 4
        cfg.temporalCompression = 2
        cfg.encoderCausal = true
        cfg.decoderCausal = false
        cfg.decoderTimestepConditioning = true
        cfg.decoderTimestep = 0.05
        cfg.encoderBlocks = [
            .res(layers: 1),
            .downsample(stride: (2, 2, 2), inChannels: 8, outChannels: 8),
        ]
        cfg.decoderBlocks = [
            .res(layers: 1, channels: 8),
            .upsample(stride: (2, 2, 2), inChannels: 8, upscaleFactor: 2, residual: true),
            .res(layers: 1, channels: 4),
        ]
        XCTAssertEqual(cfg.temporalReceptiveFieldRadiusLatents, 6)
        XCTAssertEqual(cfg.recommendedTemporalHaloLatents, 1)

        let w: [String: MLXArray] = [
            "per_channel_statistics.mean-of-means": MLXArray.zeros([4]),
            "per_channel_statistics.std-of-means": MLXArray.ones([4]),
            // Encoder (in: patchified 3*2*2 = 12 -> 8 -> downsample (2,2,2) conv out 1 -> packed 8 -> conv_out 5)
            "encoder.conv_in.conv.weight": detArray([8, 12, 3, 1, 1], seed: 1101, scale: 0.15),
            "encoder.conv_in.conv.bias": MLXArray.zeros([8]),
            "encoder.down_blocks.0.res_blocks.0.conv1.conv.weight": detArray([8, 8, 3, 1, 1], seed: 1102, scale: 0.15),
            "encoder.down_blocks.0.res_blocks.0.conv1.conv.bias": MLXArray.zeros([8]),
            "encoder.down_blocks.0.res_blocks.0.conv2.conv.weight": detArray([8, 8, 3, 1, 1], seed: 1103, scale: 0.15),
            "encoder.down_blocks.0.res_blocks.0.conv2.conv.bias": MLXArray.zeros([8]),
            "encoder.down_blocks.1.conv.conv.weight": detArray([1, 8, 3, 1, 1], seed: 1104, scale: 0.15),
            "encoder.down_blocks.1.conv.conv.bias": MLXArray.zeros([1]),
            "encoder.conv_out.conv.weight": detArray([5, 8, 3, 1, 1], seed: 1105, scale: 0.15),
            "encoder.conv_out.conv.bias": MLXArray.zeros([5]),
            // Decoder with full timestep conditioning (matching real Lightricks checkpoint keys & shapes)
            "decoder.timestep_scale_multiplier": MLXArray(Float(1000.0)),
            "decoder.conv_in.conv.weight": detArray([8, 4, 3, 1, 1], seed: 1110, scale: 0.25),
            "decoder.conv_in.conv.bias": MLXArray.zeros([8]),
            "decoder.up_blocks.0.time_embedder.timestep_embedder.linear_1.weight": detArray([32, 256], seed: 1111, scale: 0.08),
            "decoder.up_blocks.0.time_embedder.timestep_embedder.linear_1.bias": MLXArray.zeros([32]),
            "decoder.up_blocks.0.time_embedder.timestep_embedder.linear_2.weight": detArray([32, 32], seed: 1112, scale: 0.08),
            "decoder.up_blocks.0.time_embedder.timestep_embedder.linear_2.bias": MLXArray.zeros([32]),
            "decoder.up_blocks.0.res_blocks.0.scale_shift_table": detArray([4, 8], seed: 1113, scale: 0.1),
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.weight": detArray([8, 8, 3, 1, 1], seed: 1114, scale: 0.2),
            "decoder.up_blocks.0.res_blocks.0.conv1.conv.bias": MLXArray.zeros([8]),
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.weight": detArray([8, 8, 3, 1, 1], seed: 1115, scale: 0.2),
            "decoder.up_blocks.0.res_blocks.0.conv2.conv.bias": MLXArray.zeros([8]),
            "decoder.up_blocks.1.conv.conv.weight": detArray([32, 8, 3, 1, 1], seed: 1116, scale: 0.2),
            "decoder.up_blocks.1.conv.conv.bias": MLXArray.zeros([32]),
            "decoder.up_blocks.2.time_embedder.timestep_embedder.linear_1.weight": detArray([16, 256], seed: 1117, scale: 0.08),
            "decoder.up_blocks.2.time_embedder.timestep_embedder.linear_1.bias": MLXArray.zeros([16]),
            "decoder.up_blocks.2.time_embedder.timestep_embedder.linear_2.weight": detArray([16, 16], seed: 1118, scale: 0.08),
            "decoder.up_blocks.2.time_embedder.timestep_embedder.linear_2.bias": MLXArray.zeros([16]),
            "decoder.up_blocks.2.res_blocks.0.scale_shift_table": detArray([4, 4], seed: 1119, scale: 0.1),
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.weight": detArray([4, 4, 3, 1, 1], seed: 1120, scale: 0.2),
            "decoder.up_blocks.2.res_blocks.0.conv1.conv.bias": MLXArray.zeros([4]),
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.weight": detArray([4, 4, 3, 1, 1], seed: 1121, scale: 0.2),
            "decoder.up_blocks.2.res_blocks.0.conv2.conv.bias": MLXArray.zeros([4]),
            "decoder.last_time_embedder.timestep_embedder.linear_1.weight": detArray([8, 256], seed: 1122, scale: 0.08),
            "decoder.last_time_embedder.timestep_embedder.linear_1.bias": MLXArray.zeros([8]),
            "decoder.last_time_embedder.timestep_embedder.linear_2.weight": detArray([8, 8], seed: 1123, scale: 0.08),
            "decoder.last_time_embedder.timestep_embedder.linear_2.bias": MLXArray.zeros([8]),
            "decoder.last_scale_shift_table": detArray([2, 4], seed: 1124, scale: 0.1),
            "decoder.conv_out.conv.weight": detArray([12, 4, 3, 1, 1], seed: 1125, scale: 0.3),
            "decoder.conv_out.conv.bias": MLXArray.zeros([12]),
        ]

        let vae = MLXLTXVideoVAE(config: cfg, store: MLXWeightStore(tensors: w, convLayout: .oihw, computeDType: .float32))

        // Verify encoder temporal downsampling (st = 2): 5 input frames -> duplicate frame 0 -> 6 -> /2 = 3 latent frames.
        let videoIn = detArray([1, 5, 8, 8, 3], seed: 1130, scale: 0.5)
        let encoded = try vae.encode(videoIn)
        eval(encoded)
        XCTAssertEqual(encoded.shape, [1, 3, 2, 2, 4], "st=2 encoder downsample must map 5 frames to 3 causal latent frames")
        try MLXMemorySafety.assertFinite(encoded, label: "LTX st=2 encode")

        // Verify decoderTimestepConditioning actively modulates output when decoderTimestep changes.
        let zShort = detArray([1, 3, 2, 2, 4], seed: 1131, scale: 0.5)
        let decT05 = try vae.decode(zShort)
        var cfgAlt = cfg
        cfgAlt.decoderTimestep = 0.50
        let vaeAlt = MLXLTXVideoVAE(config: cfgAlt, store: MLXWeightStore(tensors: w, convLayout: .oihw, computeDType: .float32))
        let decT50 = try vaeAlt.decode(zShort)
        eval(decT05, decT50)
        XCTAssertGreaterThan(max(abs(decT05 - decT50)).item(Float.self), 1e-3,
                             "Changing decoderTimestep with decoderTimestepConditioning=true must modulate decoded output")

        // Verify exact full-receptive-field halo gives < 1e-4 mathematical parity, AND production-default
        // bounded streaming (`core=3, halo=1`) strictly bounds window size while keeping low seam error.
        let zLong = detArray([1, 16, 2, 2, 4], seed: 1132, scale: 0.5)
        let full = try vae.decode(zLong)
        eval(full)

        let exactIter = try vae.makeChunkIterator(zLong, temporalChunkLatents: 3,
                                                  temporalHaloLatents: cfg.temporalReceptiveFieldRadiusLatents)
        var exactChunks: [MLXArray] = []
        while let chunk = try exactIter.nextChunk() { exactChunks.append(chunk) }
        let exactStreamed = concatenated(exactChunks, axis: 1)
        eval(exactStreamed)
        XCTAssertEqual(exactStreamed.shape, full.shape)
        let exactDiff = max(abs(exactStreamed - full)).item(Float.self)
        XCTAssertLessThan(exactDiff, 1e-4, "Full receptive-field halo must match full decode to < 1e-4 (got \(exactDiff))")

        let defaultIter = try vae.makeChunkIterator(zLong) // production default: core=3, halo=1
        var streamedChunks: [MLXArray] = []
        while let chunk = try defaultIter.nextChunk() {
            streamedChunks.append(chunk)
        }
        let streamed = concatenated(streamedChunks, axis: 1)
        eval(streamed)
        XCTAssertEqual(streamed.shape, full.shape, "Streaming decode must emit exact 1 + (16 - 1) * 2 = 31 frames")
        XCTAssertGreaterThanOrEqual(defaultIter.decodedChunkCount, 6, "16 latents with core=3 must decode >= 6 bounded chunks")
        XCTAssertLessThanOrEqual(defaultIter.maxDecodedWindowLatents, 6,
                                 "Production default streaming must never decode more than 6 latents at once")
        let meanDiff = mean(abs(streamed - full)).item(Float.self)
        XCTAssertLessThan(meanDiff, 0.05, "Bounded streaming decode must maintain tight parity with full decode (meanDiff=\(meanDiff))")
    }

    func testLTXVideoVAE81FrameStreamingBoundsWindowAndMatchesFullDecode() throws {
        // Production 81-frame LTX clip: `totalLatentT = 11`, `temporalCompression = 8` -> `1 + 10 * 8 = 81` pixel frames.
        // Build a 3-upsample (2x2x2 -> 2x2x2 -> 2x2x2 => scaleT = 8) LTX VAE with timestep conditioning enabled.
        var cfg = MLXLTXVAEConfig()
        cfg.latentChannels = 4
        cfg.patchSize = 2
        cfg.spatialCompression = 16
        cfg.temporalCompression = 8
        cfg.encoderCausal = true
        cfg.decoderCausal = false
        cfg.decoderTimestepConditioning = true
        cfg.decoderTimestep = 0.05
        cfg.decoderBlocks = [
            .res(layers: 1, channels: 4),
            .upsample(stride: (2, 2, 2), inChannels: 4, upscaleFactor: 1, residual: true),
            .res(layers: 1, channels: 4),
            .upsample(stride: (2, 2, 2), inChannels: 4, upscaleFactor: 1, residual: true),
            .res(layers: 1, channels: 4),
            .upsample(stride: (2, 2, 2), inChannels: 4, upscaleFactor: 1, residual: true),
            .res(layers: 1, channels: 4),
        ]

        var w: [String: MLXArray] = [
            "per_channel_statistics.mean-of-means": MLXArray.zeros([4]),
            "per_channel_statistics.std-of-means": MLXArray.ones([4]),
            "decoder.timestep_scale_multiplier": MLXArray(Float(1000.0)),
            "decoder.conv_in.conv.weight": detArray([4, 4, 3, 1, 1], seed: 1201, scale: 0.15),
            "decoder.conv_in.conv.bias": MLXArray.zeros([4]),
            "decoder.last_time_embedder.timestep_embedder.linear_1.weight": detArray([8, 256], seed: 1202, scale: 0.05),
            "decoder.last_time_embedder.timestep_embedder.linear_1.bias": MLXArray.zeros([8]),
            "decoder.last_time_embedder.timestep_embedder.linear_2.weight": detArray([8, 8], seed: 1203, scale: 0.05),
            "decoder.last_time_embedder.timestep_embedder.linear_2.bias": MLXArray.zeros([8]),
            "decoder.last_scale_shift_table": detArray([2, 4], seed: 1204, scale: 0.05),
            "decoder.conv_out.conv.weight": detArray([12, 4, 3, 1, 1], seed: 1205, scale: 0.15),
            "decoder.conv_out.conv.bias": MLXArray.zeros([12]),
        ]
        for b in [0, 2, 4, 6] {
            w["decoder.up_blocks.\(b).time_embedder.timestep_embedder.linear_1.weight"] = detArray([16, 256], seed: 1210 + b * 10, scale: 0.05)
            w["decoder.up_blocks.\(b).time_embedder.timestep_embedder.linear_1.bias"] = MLXArray.zeros([16])
            w["decoder.up_blocks.\(b).time_embedder.timestep_embedder.linear_2.weight"] = detArray([16, 16], seed: 1211 + b * 10, scale: 0.05)
            w["decoder.up_blocks.\(b).time_embedder.timestep_embedder.linear_2.bias"] = MLXArray.zeros([16])
            w["decoder.up_blocks.\(b).res_blocks.0.scale_shift_table"] = detArray([4, 4], seed: 1212 + b * 10, scale: 0.05)
            w["decoder.up_blocks.\(b).res_blocks.0.conv1.conv.weight"] = detArray([4, 4, 3, 1, 1], seed: 1213 + b * 10, scale: 0.12)
            w["decoder.up_blocks.\(b).res_blocks.0.conv1.conv.bias"] = MLXArray.zeros([4])
            w["decoder.up_blocks.\(b).res_blocks.0.conv2.conv.weight"] = detArray([4, 4, 3, 1, 1], seed: 1214 + b * 10, scale: 0.12)
            w["decoder.up_blocks.\(b).res_blocks.0.conv2.conv.bias"] = MLXArray.zeros([4])
        }
        for b in [1, 3, 5] {
            // stride (2,2,2), upscaleFactor = 1 -> convOut = 4 * 8 / 1 = 32
            w["decoder.up_blocks.\(b).conv.conv.weight"] = detArray([32, 4, 3, 1, 1], seed: 1260 + b, scale: 0.12)
            w["decoder.up_blocks.\(b).conv.conv.bias"] = MLXArray.zeros([32])
        }

        let vae = MLXLTXVideoVAE(config: cfg, store: MLXWeightStore(tensors: w, convLayout: .oihw, computeDType: .float32))
        let z81 = detArray([1, 11, 1, 1, 4], seed: 1299, scale: 0.5)
        let full81 = try vae.decode(z81)
        eval(full81)
        XCTAssertEqual(full81.shape, [1, 81, 16, 16, 3], "11 latents with scaleT=8 must decode to 81 frames")

        // 1. Staged mode (<= 24 GB Macs): core=2, halo=1 -> max window <= 5 latents (<= 33 pixel frames) across 6 chunks.
        let stagedCfg = cfg.recommendedTemporalChunkSettings(staged: true)
        let stagedIter = try vae.makeChunkIterator(z81, temporalChunkLatents: stagedCfg.chunkLatents,
                                                   temporalHaloLatents: stagedCfg.haloLatents)
        var stagedChunks: [MLXArray] = []
        while let chunk = try stagedIter.nextChunk() { stagedChunks.append(chunk) }
        let stagedOut = concatenated(stagedChunks, axis: 1)
        eval(stagedOut)
        XCTAssertEqual(stagedOut.shape, full81.shape)
        XCTAssertEqual(stagedIter.decodedChunkCount, 6)
        XCTAssertLessThanOrEqual(stagedIter.maxDecodedWindowLatents, 5,
                                 "Staged 81-frame decode must bound max window to <= 5 latents (got \(stagedIter.maxDecodedWindowLatents))")
        XCTAssertLessThanOrEqual(stagedIter.maxDecodedWindowFrames, 33,
                                 "Staged 81-frame decode must bound max materialized frames to <= 33 (got \(stagedIter.maxDecodedWindowFrames))")
        let stagedMeanDiff = mean(abs(stagedOut - full81)).item(Float.self)
        let stagedMaxDiff = max(abs(stagedOut - full81)).item(Float.self)
        XCTAssertLessThan(stagedMeanDiff, 0.02, "Staged 81-frame streaming mean error too high: \(stagedMeanDiff)")
        XCTAssertLessThan(stagedMaxDiff, 0.15, "Staged 81-frame streaming max seam error too high: \(stagedMaxDiff)")

        // 2. Resident mode (> 24 GB Macs): core=3, halo=1 -> max window <= 6 latents (<= 41 pixel frames) across 4 chunks.
        let residentCfg = cfg.recommendedTemporalChunkSettings(staged: false)
        let residentIter = try vae.makeChunkIterator(z81, temporalChunkLatents: residentCfg.chunkLatents,
                                                     temporalHaloLatents: residentCfg.haloLatents)
        var residentChunks: [MLXArray] = []
        while let chunk = try residentIter.nextChunk() { residentChunks.append(chunk) }
        let residentOut = concatenated(residentChunks, axis: 1)
        eval(residentOut)
        XCTAssertEqual(residentOut.shape, full81.shape)
        XCTAssertEqual(residentIter.decodedChunkCount, 4)
        XCTAssertLessThanOrEqual(residentIter.maxDecodedWindowLatents, 6,
                                 "Resident 81-frame decode must bound max window to <= 6 latents (got \(residentIter.maxDecodedWindowLatents))")
        XCTAssertLessThanOrEqual(residentIter.maxDecodedWindowFrames, 41,
                                 "Resident 81-frame decode must bound max materialized frames to <= 41 (got \(residentIter.maxDecodedWindowFrames))")
        let residentMeanDiff = mean(abs(residentOut - full81)).item(Float.self)
        let residentMaxDiff = max(abs(residentOut - full81)).item(Float.self)
        XCTAssertLessThan(residentMeanDiff, 0.02, "Resident 81-frame streaming mean error too high: \(residentMeanDiff)")
        XCTAssertLessThan(residentMaxDiff, 0.15, "Resident 81-frame streaming max seam error too high: \(residentMaxDiff)")
    }

    func testMLXMediaRuntimeStagedModeReloadsPerStageAndLeavesCacheEmpty() async throws {
        let runtime = MLXMediaRuntime(idleTimeoutSeconds: 30)
        await runtime.setStagingOverride(true)
        let flux = try buildTinyFLUXOnDisk(subdir: "staged_flux")
        let ltx = try buildTinyLTXOnDisk(subdir: "staged_ltx")

        // 1. FLUX .referenceImage in staged mode loads VAE twice (once for reference encode, once for decode) and leaves cache empty.
        let refPNG = try LocalFrames.syntheticFrame(layout: 0, width: 16, height: 16)
        let img1 = try await runtime.generateImage(
            modelID: "flux-staged", title: "Staged FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 1, cfgScale: 1),
            operation: .referenceImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 11, reference: refPNG, status: { _ in }
        )
        try LocalFrames.checkImage(img1.png, width: 16, height: 16)
        let loadedAfterImg1 = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterImg1, "Staged mode must never retain weights in resident cache")
        let vaeLoads1 = await runtime.componentLoadCount(modelID: "flux-staged", role: "vae")
        let ditLoads1 = await runtime.componentLoadCount(modelID: "flux-staged", role: "transformer")
        XCTAssertEqual(vaeLoads1, 2, "Staged .referenceImage must load & release VAE separately for encode and decode")
        XCTAssertEqual(ditLoads1, 1)

        // 2. Second FLUX call reloads transformer cleanly instead of reading cache.
        _ = try await runtime.generateImage(
            modelID: "flux-staged", title: "Staged FLUX",
            manifest: flux.manifest, fingerprint: flux.fingerprint, sources: flux.sources,
            settings: .init(steps: 1, cfgScale: 1),
            operation: .textToImage, prompt: "Sun rain",
            width: 16, height: 16, seed: 12, reference: nil, status: { _ in }
        )
        let ditLoads2 = await runtime.componentLoadCount(modelID: "flux-staged", role: "transformer")
        XCTAssertEqual(ditLoads2, 2, "Staged mode must reload transformer on subsequent run")

        // 3. LTX-Video in staged mode produces valid MP4 and leaves cache empty.
        let clip = try await runtime.generateVideo(
            modelID: "ltx-staged", title: "Staged LTX",
            manifest: ltx.manifest, fingerprint: ltx.fingerprint, sources: ltx.sources,
            settings: .init(steps: 2, cfgScale: 1),
            prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 13,
            startFrame: nil, showPreview: false, progress: { _ in }
        )
        let info = try await EngineVideo.inspect(clip.mp4)
        XCTAssertNil(EngineVideo.problem(info, width: 32, height: 32, frames: 5, fps: 24))
        let loadedAfterClip = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterClip, "Staged LTX-Video must leave resident cache empty")
    }

    func testMLXMediaRuntimeConcurrentUnloadDoesNotBlockActiveGeneration() async throws {
        let runtime = MLXMediaRuntime(idleTimeoutSeconds: 30)
        await runtime.setStagingOverride(false)
        let ltx = try buildTinyLTXOnDisk(subdir: "concurrent_unload_ltx")

        // Deterministically prove `await runtime.unload()` enters the actor and returns *before*
        // generation finishes by pausing the step-1 callback on workerQueue until `unload()` completes.
        // If generation blocked the MLXMediaRuntime actor, this would time out / deadlock.
        let unloadEnteredStep1 = DispatchSemaphore(value: 0)
        let unloadCompleted = DispatchSemaphore(value: 0)
        final class StateBox: @unchecked Sendable {
            private let lock = NSLock()
            var triggered = false
            var unloadFinishedBeforeGenerationDone = false
            var midGenOutcome: MLXMediaRuntime.UnloadOutcome?
            func markTriggered() -> Bool {
                lock.withLock {
                    if triggered { return false }
                    triggered = true
                    return true
                }
            }
            func markUnloadFinished(_ outcome: MLXMediaRuntime.UnloadOutcome) {
                lock.withLock {
                    unloadFinishedBeforeGenerationDone = true
                    midGenOutcome = outcome
                }
            }
            var didFinishBefore: Bool { lock.withLock { unloadFinishedBeforeGenerationDone } }
            var observedOutcome: MLXMediaRuntime.UnloadOutcome? { lock.withLock { midGenOutcome } }
        }
        let state = StateBox()

        let unloadTask = Task {
            // Wait until step 1 is actively inside the worker queue.
            let waited = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: unloadEnteredStep1.wait(timeout: .now() + 10) == .success)
                }
            }
            guard waited else { return }
            let outcome = await runtime.unload()
            state.markUnloadFinished(outcome)
            unloadCompleted.signal()
        }

        let clip = try await runtime.generateVideo(
            modelID: "ltx-unload", title: "Unload LTX",
            manifest: ltx.manifest, fingerprint: ltx.fingerprint, sources: ltx.sources,
            settings: .init(steps: 2, cfgScale: 1),
            prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 21,
            startFrame: nil, showPreview: false
        ) { prog in
            if case .sampling(1, _) = prog.phase, state.markTriggered() {
                unloadEnteredStep1.signal()
                _ = unloadCompleted.wait(timeout: .now() + 5)
            }
        }
        await unloadTask.value

        XCTAssertTrue(state.didFinishBefore,
                      "await runtime.unload() must return promptly while generation is active without blocking on the runtime actor")
        XCTAssertEqual(state.observedOutcome, .deferred,
                       "Mid-generation unload() must report .deferred so UI toast does not falsely claim weights were already freed")
        let info = try await EngineVideo.inspect(clip.mp4)
        XCTAssertNil(EngineVideo.problem(info, width: 32, height: 32, frames: 5, fps: 24),
                     "In-flight generation must complete uncorrupted despite concurrent unload()")
        let loadedAfter = await runtime.loadedModelID()
        XCTAssertNil(loadedAfter, "Deferred unload() must clear resident cache immediately when generation finishes")

        // Verify idle unload() outcomes: .alreadyEmpty when nothing loaded, .cleared when resident weights exist.
        let emptyOutcome = await runtime.unload()
        XCTAssertEqual(emptyOutcome, .alreadyEmpty)
        _ = try await runtime.generateVideo(
            modelID: "ltx-unload", title: "Unload LTX",
            manifest: ltx.manifest, fingerprint: ltx.fingerprint, sources: ltx.sources,
            settings: .init(steps: 1, cfgScale: 1),
            prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 22,
            startFrame: nil, showPreview: false, progress: { _ in }
        )
        let clearedOutcome = await runtime.unload()
        XCTAssertEqual(clearedOutcome, .cleared)
    }

    func testMLXMediaRuntimeVideoMidStepCancellationAndFailingStepRecovery() async throws {
        let runtime = MLXMediaRuntime(idleTimeoutSeconds: 30)
        await runtime.setStagingOverride(false)
        let ltx = try buildTinyLTXOnDisk(subdir: "cancel_fail_ltx")

        // Use an 8-step sigma schedule so cancelling inside step 1 deterministically interrupts before step 2.
        var multiStepManifest = ltx.manifest
        multiStepManifest.recipe.sigmas = [1.0, 0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3]

        final class CancelBox: @unchecked Sendable {
            private let lock = NSLock()
            var task: Task<LocalGeneration.Clip, Error>?
            var maxStep = 0
            func recordStep(_ step: Int) {
                let toCancel: Task<LocalGeneration.Clip, Error>? = lock.withLock {
                    maxStep = max(maxStep, step)
                    return step == 1 ? task : nil
                }
                toCancel?.cancel()
            }
            func setTask(_ t: Task<LocalGeneration.Clip, Error>) {
                lock.withLock { task = t }
            }
            var observedMaxStep: Int { lock.withLock { maxStep } }
        }
        let cancelBox = CancelBox()

        let videoTask = Task<LocalGeneration.Clip, Error> {
            try await runtime.generateVideo(
                modelID: "ltx-cancel", title: "Cancel LTX",
                manifest: multiStepManifest, fingerprint: "fp-ltx-cancel-8step", sources: ltx.sources,
                settings: .init(steps: 8, cfgScale: 1),
                prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 31,
                startFrame: nil, showPreview: false
            ) { prog in
                if case let .sampling(done, _) = prog.phase {
                    cancelBox.recordStep(done)
                }
            }
        }
        cancelBox.setTask(videoTask)

        do {
            _ = try await videoTask.value
            XCTFail("Mid-step cancelled generateVideo must throw CancellationError rather than completing")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertLessThan(cancelBox.observedMaxStep, 8, "Cancellation at step 1 must stop before completing all 8 steps")
        let loadedAfterCancel = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterCancel, "Cancelled video generation must evict partially populated cache entry")

        // 2. Failing LTX denoising step (NaN tensor injected into transformer proj_out) throws LocalModelError,
        //    clears partial cache, unlocks MLXGPUGate, and allows immediate recovery on the next GPU job.
        var nanArrays = try MLX.loadArrays(url: try XCTUnwrap(ltx.sources["ltx.safetensors"]))
        nanArrays["model.diffusion_model.proj_out.weight"] = MLXArray.full([4, 12], values: MLXArray(Float.nan))
        let nanURL = tempRoot.appending(path: "cancel_fail_ltx/ltx_nan.safetensors")
        try writeSafetensors(to: nanURL, arrays: nanArrays)
        var nanSources = ltx.sources
        nanSources["ltx.safetensors"] = nanURL

        do {
            _ = try await runtime.generateVideo(
                modelID: "ltx-nan", title: "NaN LTX",
                manifest: ltx.manifest, fingerprint: "fp-ltx-nan", sources: nanSources,
                settings: .init(steps: 2, cfgScale: 1),
                prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 32,
                startFrame: nil, showPreview: false, progress: { _ in }
            )
            XCTFail("Expected non-finite tensor failure during LTX denoising")
        } catch {
            XCTAssertTrue(error is LocalModelError, "Expected LocalModelError for NaN output, got \(error)")
        }
        let loadedAfterNaN = await runtime.loadedModelID()
        XCTAssertNil(loadedAfterNaN, "Failing LTX denoising step must evict partial cache entry")

        // Verify MLXGPUGate is unlocked immediately after failure.
        let gateAcquired = try await MLXGPUGate.shared.withLock(evictingDiffusion: false) { true }
        XCTAssertTrue(gateAcquired)

        // Verify subsequent valid LTX video job succeeds cleanly.
        let recoveredClip = try await runtime.generateVideo(
            modelID: "ltx-recover", title: "Recover LTX",
            manifest: ltx.manifest, fingerprint: ltx.fingerprint, sources: ltx.sources,
            settings: .init(steps: 2, cfgScale: 1),
            prompt: "sun rain", width: 32, height: 32, frames: 5, fps: 24, seed: 33,
            startFrame: nil, showPreview: false, progress: { _ in }
        )
        let recoveredInfo = try await EngineVideo.inspect(recoveredClip.mp4)
        XCTAssertNil(EngineVideo.problem(recoveredInfo, width: 32, height: 32, frames: 5, fps: 24))
        await runtime.unload()
    }
}
