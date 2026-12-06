import AVFoundation
import Foundation
import MLX
import XCTest
@testable import LyricStudio

/// Compares the MLX port of MuseTalk v1.5 with tensors written by the PyTorch reference
/// (`make_vectors.py`: transformers WhisperModel, diffusers AutoencoderKL and UNet2DConditionModel).
/// Skipped unless the reference tensors and the original weights are in `LIPSYNC_REFERENCE` (default /tmp/musetalk-ref).
final class LipSyncNetworkTests: XCTestCase {
    private var reference: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIPSYNC_REFERENCE"] ?? "/tmp/musetalk-ref") }

    private func vectors() throws -> [String: MLXArray] {
        let file = reference.appending(path: "vectors.safetensors")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "No reference tensors")
        return try loadArrays(url: file)
    }

    /// Installs the reference weights the way the app does, converting the PyTorch checkpoint once.
    private func models() throws -> LipSyncModels {
        let weights = reference.appending(path: "weights"), installed = reference.appending(path: "installed")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: weights.appending(path: "unet.pth").path), "No reference weights")
        if !LipSyncModelStore.installed(in: installed) {
            try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
            let sources: [LipSyncModelFile: String] = [.unet: "unet.pth", .vae: "vae.safetensors", .whisper: "whisper.safetensors", .features: "preprocessor_config.json"]
            for (file, name) in sources {
                let source = weights.appending(path: name), destination = installed.appending(path: file.filename)
                XCTAssertEqual(try LipSyncModelStore.sha256(of: source), file.digest, name)
                try? FileManager.default.removeItem(at: destination)
                if file == .unet { try LipSyncModelStore.convertCheckpoint(source, to: destination) }
                else { try FileManager.default.copyItem(at: source, to: destination) }
                try file.digest.write(to: installed.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
            }
        }
        return try LipSyncModels.load(from: installed)
    }

    private func assertClose(_ actual: MLXArray, _ expected: MLXArray, tolerance: Float, _ label: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.shape, expected.shape, label, file: file, line: line)
        guard actual.shape == expected.shape else { return }
        let difference = abs(actual.asType(.float32) - expected.asType(.float32))
        let scale = abs(expected.asType(.float32)).mean().item(Float.self)
        let mean = difference.mean().item(Float.self), worst = difference.max().item(Float.self)
        print("\(label): mean |Δ| \(mean), max |Δ| \(worst), mean |x| \(scale)")
        XCTAssertLessThan(mean / max(scale, 1e-6), tolerance, label, file: file, line: line)
    }

    func testMelSpectrogramMatchesWhisperFeatureExtractor() throws {
        let v = try vectors()
        let models = try models()
        let samples = v["audio"]!.asArray(Float.self)
        let mel = LipSyncAudioFeatures.mel(samples, filters: models.melFilters)
        assertClose(mel, v["mel"]!.transposed(), tolerance: 1e-3, "mel")
    }

    func testWhisperHiddenStatesAndFrameWindows() throws {
        let v = try vectors()
        let models = try models()
        let states = try models.whisper.hiddenStates(v["mel"]!.transposed())
        assertClose(states, v["whisper"]!, tolerance: 2e-3, "whisper")
        let windows = LipSyncAudioFeatures.frameFeatures(v["whisper"]!, sampleCount: 48_000, frames: 72, fps: 24)
        assertClose(windows, v["chunks24"]! + LipSyncAudioFeatures.positionalEncoding, tolerance: 1e-5, "windows")
        assertClose(windows[0 ..< 2], v["prompts"]!, tolerance: 1e-5, "prompts")
    }

    /// Runs the whole engine on MuseTalk's sample portrait with its English speech sample, and keeps the result for inspection.
    func testEngineSyncsSampleClip() async throws {
        let clip = reference.appending(path: "sample_clip.mp4"), speech = reference.appending(path: "repo/data/audio/eng.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: clip.path) && FileManager.default.fileExists(atPath: speech.path), "No sample clip")
        _ = try models()
        let started = Date()
        let job = LipSyncJob(clip: try Data(contentsOf: clip), audio: speech, start: 0, sung: [0.5 ... 3.5])
        let synced = try await LipSyncEngine.run(job, models: reference.appending(path: "installed")) { _, _ in }
        print("engine: \(Date().timeIntervalSince(started)) s for 100 frames")
        let output = reference.appending(path: "synced.mp4")
        try synced.write(to: output)
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.1)
        let size = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 576, height: 768))
    }

    func testVAEAndUNetMatchDiffusers() throws {
        let v = try vectors()
        let models = try models()
        let crop = v["crop"]!.asType(.float32)[.newAxis] / 255
        let rows = MLXArray(0 ..< Int32(256))[0..., .newAxis, .newAxis] .< 128
        let masked = crop * rows.asType(.float32)
        let latents = concatenated([try models.vae.encode(masked * 2 - 1), try models.vae.encode(crop * 2 - 1)], axis: 3)
        assertClose(latents, v["latents"]!.transposed(0, 2, 3, 1), tolerance: 2e-2, "latents")

        let reference = v["latents"]!.transposed(0, 2, 3, 1)
        let predicted = try models.unet(concatenated([reference, reference], axis: 0), audio: v["prompts"]!)
        assertClose(predicted, v["pred"]!.transposed(0, 2, 3, 1), tolerance: 3e-2, "unet")

        let decoded = try models.vae.decode(v["pred"]!.transposed(0, 2, 3, 1)[0 ..< 1])
        assertClose((decoded[0] * 255).round(), v["decoded"]!.asType(.float32), tolerance: 3e-2, "decoded")
    }
}
