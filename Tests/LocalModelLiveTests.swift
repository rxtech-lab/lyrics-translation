import AVFoundation
import Foundation
import SwiftUI
import XCTest
@testable import LyricStudio

/// Talks to the Hugging Face Hub. Run with TEST_RUNNER_LOCAL_MODELS_VERIFY_LIVE=1.
@MainActor
final class LocalModelLiveTests: XCTestCase {
    private func requireLive() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["LOCAL_MODELS_VERIFY_LIVE"] == "1" || env["LYRIC_LIVE_MODEL_TESTS"] == "1")
    }

    private func requireMLXLive() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["MLX_VERIFY_LIVE"] == "1" || env["LYRIC_LIVE_MODEL_TESTS"] == "1")
    }

    /// Verifies an installed external MLX package (e.g. MiniMax H3 Video · MLX 4-bit) offline.
    /// Run with TEST_RUNNER_EXTERNAL_MLX_VERIFY_INSTALLED=1 (or TEST_RUNNER_MLX_VERIFY_LIVE=1).
    func testInstalledExternalMLXPackageOfflineCheck() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["EXTERNAL_MLX_VERIFY_INSTALLED"] == "1" || env["MLX_VERIFY_LIVE"] == "1" || env["LYRIC_LIVE_MODEL_TESTS"] == "1")
        let library = LocalModelLibrary.shared
        let record = try XCTUnwrap(
            library.records.first { $0.installed && $0.ref.externalMLXPackage != nil },
            "Install an external MLX package before running EXTERNAL_MLX_VERIFY_INSTALLED"
        )
        let previous = record.externalMLXCheck?.checked
        library.checkExternalMLX(record.id)
        let deadline = ContinuousClock.now + .seconds(120)
        while library.activity[record.id] != nil || library.record(record.ref)?.externalMLXCheck?.checked == previous {
            guard ContinuousClock.now < deadline else {
                library.cancel(record.id)
                return XCTFail("Timed out checking installed external MLX package")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let checked = try XCTUnwrap(library.record(record.ref))
        let result = try XCTUnwrap(library.externalMLXCheck(checked))
        guard result.state == .passed else { return XCTFail(result.reason ?? "External MLX check failed") }
        XCTAssertTrue(library.isExternalMLXVerified(checked))
        XCTAssertGreaterThan(result.shardCount, 0)
        XCTAssertGreaterThan(result.tensorCount, 0)
        print("External MLX check passed (\(record.title)): \(result.tensorCount) tensors across \(result.shardCount) shards, quant=\(result.quantizationSummary ?? "none"), runtime=\(result.runtime?.name ?? "?") installed=\(result.runtime?.installed ?? false), elapsed=\(String(format: "%.2f", result.seconds ?? 0))s")
    }

    /// Uses the same model resolution and start-frame generation as the storyboard and clip editor.
    /// Run with TEST_RUNNER_MINIMAX_MLX_VERIFY_GENERATION=1 after checking the installed package in Models.
    func testInstalledMiniMaxMLXGeneratesStoryboardClip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MINIMAX_MLX_VERIFY_GENERATION"] == "1")
        let library = LocalModelLibrary.shared
        let model = try XCTUnwrap(library.records.first { $0.installed && $0.ref.externalMLXPackage?.supportsStudioVideo == true })
        let choice = MediaChoice.video(.local(model.ref))
        let requirement = MediaRequirement.video(startsFromFrame: true)
        XCTAssertEqual(MediaChoices.shared.resolve(.specific(choice), requirement).choice, choice)
        XCTAssertEqual(model.videoFrameRate, 24)

        let start = try LocalFrames.syntheticFrame(layout: 0, width: 256, height: 160)
        var finalProgress = 0
        let output = try await LocalGeneration.video(
            model.ref, prompt: "The red ball rolls slowly across a white table.", width: 256, height: 160, frames: 22,
            startFrame: start, checking: true
        ) { finalProgress = $0.clipPercent }
        let clip = try await EngineVideo.inspect(output.mp4)
        XCTAssertEqual(clip.frames, 22)
        XCTAssertEqual(clip.fps, 24, accuracy: 0.1)
        XCTAssertTrue(clip.hasAudio)
        XCTAssertEqual(finalProgress, 99)
    }

    /// Run with TEST_RUNNER_MINIMAX_MLX_VERIFY_SCENE=1 to generate both shots on the installed model.
    func testInstalledMiniMaxMLXGeneratesEightSecondScene() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MINIMAX_MLX_VERIFY_SCENE"] == "1")
        let model = try XCTUnwrap(LocalModelLibrary.shared.records.first {
            $0.installed && $0.ref.externalMLXPackage?.supportsStudioVideo == true
        })
        let start = try LocalFrames.syntheticFrame(layout: 0, width: 256, height: 160)
        var previousLabel: String?
        let output = try await LocalGeneration.sceneVideo(
            model.ref, prompt: "A red ball rolls across a white table. The camera tracks it moving steadily from left to right.",
            duration: 8, width: 256, height: 160, startFrame: start, showPreview: false
        ) { progress in
            if previousLabel != progress.label {
                print(progress.label)
                previousLabel = progress.label
            }
        }
        let clip = try await EngineVideo.inspect(output.mp4)
        XCTAssertEqual(clip.frames, 192)
        XCTAssertTrue(clip.hasAudio)
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try output.mp4.write(to: file)
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let duration = try await track.load(.timeRange).duration
        XCTAssertEqual(duration.seconds, 8, accuracy: 0.001)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        _ = try await generator.image(at: CMTime(value: 96, timescale: 24))
        _ = try await generator.image(at: CMTime(value: 191, timescale: 24))
    }

    /// Requires the downloaded GGUF package and engine. Run with TEST_RUNNER_MINIMAX_VERIFY_INSTALLED=1.
    func testInstalledMiniMaxReadinessAndFirstFrameGeneration() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MINIMAX_VERIFY_INSTALLED"] == "1")
        let library = LocalModelLibrary.shared
        let record = try XCTUnwrap(library.miniMaxH3Package)
        XCTAssertTrue(record.installed)
        library.check(record.id, [.video])
        // check schedules its work on the main actor. Wait for this run's result even if a prior check passed.
        let previous = record.readiness[.video]?.checked
        let deadline = ContinuousClock.now + .seconds(900)
        while library.record(record.ref)?.readiness[.video]?.checked == previous {
            guard ContinuousClock.now < deadline else {
                library.cancel(record.id)
                return XCTFail("Timed out checking the installed MiniMax package")
            }
            try await Task.sleep(for: .seconds(1))
        }
        let checked = try XCTUnwrap(library.record(record.ref))
        let result = try XCTUnwrap(library.readiness(checked, .video))
        guard result.state == .ready else { return XCTFail(result.reason ?? "Video check failed") }
        let start = try LocalFrames.syntheticFrame(layout: 0, width: 256, height: 128)
        let output = try await LocalGeneration.video(record.ref, prompt: "The red ball rolls across the table.",
                                                     width: 256, height: 128, frames: 5, seed: Int.random(in: 1...999_999), startFrame: start)
        let clip = try await EngineVideo.inspect(output.mp4)
        XCTAssertEqual(clip.frames, 5)
        XCTAssertTrue(clip.hasAudio)
    }

    func testInstalledMiniMaxReportsPreviewAndWrittenFrames() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MINIMAX_VERIFY_INSTALLED"] == "1")
        let model = try XCTUnwrap(LocalModelLibrary.shared.miniMaxH3Package)
        var sawSamplingPreview = false
        var saved: [Int] = []
        // H3 rounds the requested 12 frames to 22. Bypass the cache to exercise live progress.
        let clip = try await LocalGeneration.video(model.ref, prompt: "A ball rolls across a table.",
                                                   width: 128, height: 96, frames: 12, checking: true, showPreview: true) { update in
            XCTAssertEqual(update.frames, 22)
            switch update.phase {
            case let .sampling(done, total):
                if update.picture != nil { sawSamplingPreview = true }
                if done == total / 2, update.picture != nil { self.attachPreview(update, name: "Denoising") }
            case .saving(let count):
                XCTAssertNotNil(update.picture)
                saved.append(count)
                if count == update.frames / 2 { self.attachPreview(update, name: "Saving frames") }
            default: break
            }
        }
        let inspection = try await EngineVideo.inspect(clip.mp4)
        XCTAssertEqual(inspection.frames, 22)
        XCTAssertTrue(sawSamplingPreview)
        XCTAssertEqual(saved, Array(1...inspection.frames))
    }

    private func attachPreview(_ update: LocalClipProgress, name: String) {
        let renderer = ImageRenderer(content: LocalClipProgressOverlay(progress: update).frame(width: 320, height: 180))
        guard let image = renderer.nsImage else { return XCTFail("Could not render the clip progress overlay") }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testSearchAndPinnedRepositories() async throws {
        try requireLive()
        let results = try await HuggingFaceHub.search("FLUX.1-schnell", task: "text-to-image", limit: 10)
        XCTAssertTrue(results.contains { $0.id == "black-forest-labs/FLUX.1-schnell" })

        let flux = try await HuggingFaceHub.repository("black-forest-labs/FLUX.1-schnell")
        XCTAssertEqual(flux.revision.count, 40, "Revisions are pinned to a commit")
        XCTAssertTrue(flux.gated)
        XCTAssertNotNil(flux.card)
        let fluxPlan = try XCTUnwrap(LocalModelPlanner.variants(of: flux).first)
        XCTAssertNotNil(fluxPlan.mapping)
        print("FLUX.1-schnell @\(flux.revision): \(fluxPlan.name), \(LocalModelLibrary.size(fluxPlan.bytes)), \(fluxPlan.files.count) files")

        let fluxMLX = try await HuggingFaceHub.repository(MLXCatalog.flux1SchnellRepo, revision: MLXCatalog.flux1SchnellRevision)
        XCTAssertEqual(fluxMLX.revision, MLXCatalog.flux1SchnellRevision)
        let fluxMLXPlan = try XCTUnwrap(LocalModelPlanner.variants(of: fluxMLX).first { $0.mapping?.engine == .mlx })
        XCTAssertEqual(fluxMLXPlan.name, MLXCatalog.flux1SchnellVariant)
        XCTAssertEqual(fluxMLXPlan.mapping?.mlx?.recipe.architecture, .flux1Schnell)

        let ltx = try await HuggingFaceHub.repository(MLXCatalog.ltxVideoRepo, revision: MLXCatalog.ltxVideoRevision)
        XCTAssertEqual(ltx.revision, MLXCatalog.ltxVideoRevision)
        let ltxPlan = try XCTUnwrap(LocalModelPlanner.variants(of: ltx).first { $0.mapping?.engine == .mlx })
        XCTAssertEqual(ltxPlan.name, MLXCatalog.ltxVideoDistilledVariant)
        XCTAssertEqual(ltxPlan.mapping?.mlx?.recipe.architecture, .ltxVideoDistilled)

        let wan = try await HuggingFaceHub.repository("Wan-AI/Wan2.1-T2V-1.3B")
        XCTAssertFalse(wan.gated)
        let wanPlan = try XCTUnwrap(LocalModelPlanner.variants(of: wan).first)
        XCTAssertEqual(wanPlan.mapping?.operations, [.video])
        XCTAssertFalse(wanPlan.files.contains { $0.size == nil })
        print("Wan2.1-T2V-1.3B @\(wan.revision): \(wanPlan.name), \(LocalModelLibrary.size(wanPlan.bytes))")

        let linked = try XCTUnwrap(HuggingFaceHub.reference(from: "https://huggingface.co/Wan-AI/Wan2.1-T2V-1.3B/tree/\(wan.revision)"))
        let pinned = try await HuggingFaceHub.repository(linked.repo, revision: linked.revision)
        XCTAssertEqual(pinned.revision, wan.revision)
        XCTAssertEqual(pinned.files.map(\.path), wan.files.map(\.path))
    }

    func testDownloadCancelResumeVerifyAndRemove() async throws {
        try requireLive()
        let wan = try await HuggingFaceHub.repository("Wan-AI/Wan2.1-T2V-1.3B")
        let vae = try XCTUnwrap(wan.files.first { $0.path == "Wan2.1_VAE.pth" })
        let root = FileManager.default.temporaryDirectory.appending(path: "live-models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LocalModelLibrary(root: root)
        let file = LocalModelFile(path: vae.path, size: vae.size, sha256: vae.sha256, origin: "\(wan.id)@\(wan.revision)")
        let record = library.add(wan, plan: LocalModelPlan(name: "VAE only", files: [file]), group: .video)

        // Cancel once some bytes have arrived.
        var received: Int64 = 0
        for _ in 0..<600 {
            if case .downloading(_, let bytes, let total, _) = library.activity[record.id] {
                received = bytes
                XCTAssertEqual(total, vae.size)
                if bytes > 20_000_000 { break }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(received, 0, "Progress reports bytes")
        library.cancel(record.id)
        for _ in 0..<200 where library.activity[record.id] != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(library.record(id: record.id)?.downloadProblem?.hasPrefix("Download cancelled"), true)
        let partial = library.blobURL(file).appendingPathExtension("part")
        let kept = (try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(kept, 0, "Cancelled downloads keep their bytes")
        XCTAssertEqual(library.remainingBytes([file]), (vae.size ?? 0) - kept, "Resumable bytes are not counted again")

        // Retry resumes and verifies the published checksum.
        let started = Date()
        library.download(record.id)
        for _ in 0..<2400 where library.activity[record.id] != nil || library.record(id: record.id)?.installed != true {
            if library.record(id: record.id)?.downloadProblem != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let installed = try XCTUnwrap(library.record(id: record.id))
        XCTAssertNil(installed.downloadProblem)
        XCTAssertTrue(installed.installed)
        XCTAssertEqual(library.remainingBytes([file]), 0)
        print("Resumed from \(LocalModelLibrary.size(kept)); finished in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")

        XCTAssertGreaterThan(library.reclaimableBytes(installed), 0)
        try library.remove(record.id)
        XCTAssertNil(library.record(id: record.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.blobURL(file).path))
    }

    private static func medianDuration(_ samples: [Duration]) -> Duration {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else { return .zero }
        return sorted[sorted.count / 2]
    }

    /// Opt-in live Apple MLX verification for pinned `AITRADER/FLUX1-schnell-mlx-4bit@5c764b9383f2d2d1e9162419d210b8cc056d4e6c`.
    /// Exercises `LocalReadinessCheck.run` across `.textToImage`, `.referenceImage`, and `.refineFrame`,
    /// verifies native MLX execution without `sd-cli`, and measures matched cold vs. warm `.textToImage` timings,
    /// peak memory, and component load counts.
    /// Run with `TEST_RUNNER_MLX_VERIFY_LIVE=1` (or `TEST_RUNNER_LYRIC_LIVE_MODEL_TESTS=1`).
    func testInstalledMLXFluxSchnellLiveVerificationAndBenchmark() async throws {
        try requireMLXLive()
        let library = LocalModelLibrary.shared
        let ref = LocalModelRef(repo: MLXCatalog.flux1SchnellRepo, revision: MLXCatalog.flux1SchnellRevision,
                                variant: MLXCatalog.flux1SchnellVariant)
        let record = try XCTUnwrap(
            library.record(ref) ?? library.records.first { $0.installed && $0.mapping?.mlx?.recipe.architecture == .flux1Schnell },
            "Install \(MLXCatalog.flux1SchnellRepo)@\(MLXCatalog.flux1SchnellRevision) before running MLX_VERIFY_LIVE"
        )
        XCTAssertTrue(record.installed)
        XCTAssertEqual(record.ref.revision, MLXCatalog.flux1SchnellRevision)
        XCTAssertEqual(record.mapping?.engine, .mlx, "FLUX.1 schnell MLX must run natively without sd-cli")
        XCTAssertNil(record.mapping?.problem(installed: Set(record.files.map(\.path))))

        // 1. Offline readiness checks for all three image operations through the exact app path.
        await MLXMediaRuntime.shared.unload()
        await MLXMediaRuntime.shared.resetInstrumentation()
        let readyT2IPeak = try await LocalReadinessCheck.run(.textToImage, record: record) { _ in }
        let readyRefPeak = try await LocalReadinessCheck.run(.referenceImage, record: record) { _ in }
        let readyRefinePeak = try await LocalReadinessCheck.run(.refineFrame, record: record) { _ in }
        XCTAssertGreaterThan(readyT2IPeak, 0)
        XCTAssertGreaterThan(readyRefPeak, 0)
        XCTAssertGreaterThan(readyRefinePeak, 0)

        // 2. Matched cold vs. warm `.textToImage` benchmark (same resolution/operation, distinct seeds).
        await MLXMediaRuntime.shared.unload()
        await MLXMediaRuntime.shared.resetInstrumentation()
        let coldStart = ContinuousClock.now
        let cold = try await LocalGeneration.image(
            record.ref, operation: .textToImage,
            prompt: "A red paper lantern glowing in rain at night, cinematic photography",
            width: 512, height: 512, seed: 101, checking: true
        )
        let coldDuration = coldStart.duration(to: .now)
        try LocalFrames.checkImage(cold.png, width: 512, height: 512)
        let coldLoads = await MLXMediaRuntime.shared.componentLoadCount(modelID: record.id, role: "transformer")
        XCTAssertEqual(coldLoads, 1)

        var warmDurations: [Duration] = []
        var warmPeak: UInt64 = 0
        for seed in [202, 303, 404] {
            let start = ContinuousClock.now
            let warm = try await LocalGeneration.image(
                record.ref, operation: .textToImage,
                prompt: "A blue glass teacup on a wooden table at dawn, sunlit studio",
                width: 512, height: 512, seed: seed, checking: true
            )
            warmDurations.append(start.duration(to: .now))
            warmPeak = max(warmPeak, warm.peakMemory)
            try LocalFrames.checkImage(warm.png, width: 512, height: 512)
        }
        let warmLoads = await MLXMediaRuntime.shared.componentLoadCount(modelID: record.id, role: "transformer")
        if !MLXMemorySafety.shouldStageComponents() {
            XCTAssertEqual(warmLoads, coldLoads, "Warm resident runs must not reload transformer weights")
        }

        let medianWarm = Self.medianDuration(warmDurations)
        print("MLX FLUX.1 schnell live benchmark (\(record.ref.id)): cold=\(coldDuration) peak=\(cold.peakMemory) loads=\(coldLoads), warmMedian=\(medianWarm) peak=\(warmPeak) loads=\(warmLoads), readinessPeaks=(t2i:\(readyT2IPeak), ref:\(readyRefPeak), refine:\(readyRefinePeak))")
    }

    /// Opt-in live Apple MLX verification for pinned `Lightricks/LTX-Video@8984fa25007f376c1a299016d0957a37a2f797bb`.
    /// Exercises `LocalReadinessCheck.run(.video)` (T2V + `.startFrame` I2V), asserts `LocalClipProgress`
    /// `.sampling` previews & `.saving` for every frame with zero AVI intermediates, verifies frame-0
    /// `.startFrame` similarity, and benchmarks matched cold T2V vs. warm T2V (distinct seeds) + warm I2V.
    func testInstalledMLXLTXVideoLiveVerificationAndBenchmark() async throws {
        try requireMLXLive()
        let library = LocalModelLibrary.shared
        let ref = LocalModelRef(repo: MLXCatalog.ltxVideoRepo, revision: MLXCatalog.ltxVideoRevision,
                                variant: MLXCatalog.ltxVideoDistilledVariant)
        let record = try XCTUnwrap(
            library.record(ref) ?? library.records.first { $0.installed && $0.mapping?.mlx?.recipe.architecture == .ltxVideoDistilled },
            "Install \(MLXCatalog.ltxVideoRepo)@\(MLXCatalog.ltxVideoRevision) before running MLX_VERIFY_LIVE"
        )
        XCTAssertTrue(record.installed)
        XCTAssertEqual(record.ref.revision, MLXCatalog.ltxVideoRevision)
        XCTAssertEqual(record.mapping?.engine, .mlx, "LTX-Video MLX must run natively without sd-cli")
        XCTAssertNil(record.mapping?.problem(installed: Set(record.files.map(\.path))))

        // 1. Offline readiness check (covers both T2V subject/motion check and `.startFrame` frame-0 similarity > 0.35).
        await MLXMediaRuntime.shared.unload()
        await MLXMediaRuntime.shared.resetInstrumentation()
        let readyPeak = try await LocalReadinessCheck.run(.video, record: record) { _ in }
        XCTAssertGreaterThan(readyPeak, 0)

        // 2. Matched cold T2V vs. warm T2V benchmark + progress/preview/zero-AVI assertions.
        await MLXMediaRuntime.shared.unload()
        await MLXMediaRuntime.shared.resetInstrumentation()
        let tempDir = FileManager.default.temporaryDirectory
        let aviBefore = Set(((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []).filter { $0.hasSuffix(".avi") })

        final class ProgressTracker: @unchecked Sendable {
            private let lock = NSLock()
            var samplingPreviewCount = 0
            var savedFrames: Set<Int> = []
            func record(_ p: LocalClipProgress) {
                lock.withLock {
                    switch p.phase {
                    case .sampling:
                        if let pic = p.picture, !pic.isEmpty { samplingPreviewCount += 1 }
                    case let .saving(done):
                        savedFrames.insert(done)
                    default: break
                    }
                }
            }
            var snapshot: (previews: Int, saved: Set<Int>) { lock.withLock { (samplingPreviewCount, savedFrames) } }
        }
        let tracker = ProgressTracker()

        let coldStart = ContinuousClock.now
        let coldT2V = try await LocalGeneration.video(
            record.ref, prompt: "A glowing red paper lantern swaying gently in evening breeze",
            width: 512, height: 320, frames: 25, seed: 101, startFrame: nil, checking: true, showPreview: true
        ) { tracker.record($0) }
        let coldDuration = coldStart.duration(to: .now)
        let coldInfo = try await EngineVideo.inspect(coldT2V.mp4)
        XCTAssertNil(EngineVideo.problem(coldInfo, width: 512, height: 320, frames: 25, fps: 24))
        let snap = tracker.snapshot
        XCTAssertGreaterThan(snap.previews, 0, "showPreview=true must emit live .sampling preview images")
        XCTAssertEqual(snap.saved, Set(1 ... 25), "Streaming MP4 writer must emit .saving progress for every frame")
        let aviAfter = Set(((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []).filter { $0.hasSuffix(".avi") })
        XCTAssertEqual(aviAfter.subtracting(aviBefore), [], "Native MLX video streaming must not create AVI files")
        let coldLoads = await MLXMediaRuntime.shared.componentLoadCount(modelID: record.id, role: "transformer")
        XCTAssertEqual(coldLoads, 1)

        // Matched warm T2V runs (same operation/size/frames, distinct seeds) for median timing.
        var warmT2VDurations: [Duration] = []
        var warmT2VPeak: UInt64 = 0
        for seed in [202, 303, 404] {
            let start = ContinuousClock.now
            let warmT2V = try await LocalGeneration.video(
                record.ref, prompt: "Soft snow drifting across a brightly lit studio scene",
                width: 512, height: 320, frames: 25, seed: seed, startFrame: nil, checking: true
            )
            warmT2VDurations.append(start.duration(to: .now))
            warmT2VPeak = max(warmT2VPeak, warmT2V.peakMemory)
            let info = try await EngineVideo.inspect(warmT2V.mp4)
            XCTAssertNil(EngineVideo.problem(info, width: 512, height: 320, frames: 25, fps: 24))
        }
        let warmLoads = await MLXMediaRuntime.shared.componentLoadCount(modelID: record.id, role: "transformer")
        if !MLXMemorySafety.shouldStageComponents() {
            XCTAssertEqual(warmLoads, coldLoads, "Warm resident T2V runs must not reload transformer weights")
        }

        // 3. Warm `.startFrame` I2V run verifying frame-0 adherence to the supplied start frame.
        let startFrame = try LocalFrames.syntheticFrame(layout: 0, width: 512, height: 320)
        let startSamples = try LocalFrames.Samples(png: startFrame)
        let i2vStart = ContinuousClock.now
        let i2v = try await LocalGeneration.video(
            record.ref, prompt: "The red ball rolls smoothly to the right across the table",
            width: 512, height: 320, frames: 25, seed: 505, startFrame: startFrame, checking: true
        )
        let i2vDuration = i2vStart.duration(to: .now)
        let i2vInfo = try await EngineVideo.inspect(i2v.mp4)
        XCTAssertNil(EngineVideo.problem(i2vInfo, width: 512, height: 320, frames: 25, fps: 24))
        let frame0Similarity = i2vInfo.first.similarity(to: startSamples)
        XCTAssertGreaterThan(frame0Similarity, 0.35, "LTX-Video .startFrame must adhere to frame 0 (similarity \(frame0Similarity))")

        let medianWarmT2V = Self.medianDuration(warmT2VDurations)
        print("MLX LTX-Video 2B live benchmark (\(record.ref.id)): coldT2V=\(coldDuration) peak=\(coldT2V.peakMemory) loads=\(coldLoads), warmT2VMedian=\(medianWarmT2V) peak=\(warmT2VPeak) loads=\(warmLoads), warmI2V=\(i2vDuration) peak=\(i2v.peakMemory) frame0Sim=\(String(format: "%.2f", frame0Similarity)), readinessPeak=\(readyPeak)")
    }
}
