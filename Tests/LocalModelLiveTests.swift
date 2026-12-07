import Foundation
import XCTest
@testable import LyricStudio

/// Talks to the Hugging Face Hub. Run with TEST_RUNNER_LOCAL_MODELS_VERIFY_LIVE=1.
@MainActor
final class LocalModelLiveTests: XCTestCase {
    private func requireLive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LOCAL_MODELS_VERIFY_LIVE"] == "1")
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
