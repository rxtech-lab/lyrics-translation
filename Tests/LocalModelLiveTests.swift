import Foundation
import SwiftUI
import XCTest
@testable import LyricStudio

/// Talks to the Hugging Face Hub. Run with TEST_RUNNER_LOCAL_MODELS_VERIFY_LIVE=1.
@MainActor
final class LocalModelLiveTests: XCTestCase {
    private func requireLive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LOCAL_MODELS_VERIFY_LIVE"] == "1")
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
}
