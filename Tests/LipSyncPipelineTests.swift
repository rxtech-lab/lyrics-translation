import os
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import LyricStudio

final class LipSyncPipelineTests: XCTestCase {
    private func board() -> VideoStoryboard {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .realistic))
        var shot = VideoStoryboard.Shot(id: "chorus", start: 12, end: 18, title: "Chorus")
        shot.picture = "The singer on stage"
        shot.movement = "She sings toward the camera"
        shot.userMedium = .video
        board.shots = [shot]
        board.receive(Data([1]), medium: .image, at: 0)
        board.receive(Data([2]), medium: .video, at: 0, sourceTake: board.shots[0].frameTakeID)
        return board
    }

    func testLipSyncedClipReplacesTheClipAndStaysCurrent() throws {
        var board = board()
        let source = try XCTUnwrap(board.take(board.shots[0].clipTakeID))
        board.receiveLipSync(Data([3]), at: 0, from: source, model: .museTalk10)
        let shot = board.shots[0]
        let synced = try XCTUnwrap(board.take(shot.clipTakeID))
        XCTAssertEqual(shot.clip, Data([3]))
        XCTAssertEqual(synced.lipSyncedFrom, source.id)
        XCTAssertEqual(synced.sourceTake, source.sourceTake)
        XCTAssertEqual(synced.prompt, source.prompt)
        XCTAssertEqual(synced.provider, "MuseTalk 1.0 lip sync")
        XCTAssertTrue(board.hasCurrentClip(shot), "The synced clip starts from the same picture, so the scene needs no new clip.")
        // The original clip stays in the footage and can be put back.
        board.use(source.id, at: 0)
        XCTAssertEqual(board.shots[0].clip, Data([2]))
    }

    func testTakesSavedBeforeLipSyncStillDecode() throws {
        let json = #"{"id":"6F9A1B2C-0000-4000-8000-000000000001","shotID":"a","created":0,"medium":"video","data":"AQ==","prompt":"p","note":""}"#
        let take = try JSONDecoder().decode(VideoStoryboard.Take.self, from: Data(json.utf8))
        XCTAssertNil(take.lipSyncedFrom)
    }

    /// MuseTalk crops from the nose bridge mirrored above it down to the chin, plus a small margin.
    func testCropBoxFollowsMuseTalk() throws {
        let jaw = (0 ... 16).map { index -> CGPoint in
            let angle = Double.pi * Double(index) / 16
            return CGPoint(x: 400 - 100 * cos(angle), y: 300 + 120 * sin(angle))
        }
        let crest = [CGPoint(x: 400, y: 260), CGPoint(x: 400, y: 290), CGPoint(x: 400, y: 320)]
        let face = try XCTUnwrap(LipSyncEngine.museTalkFace(points: jaw + crest, jaw: jaw, noseCrest: crest, frame: CGSize(width: 1280, height: 720)))
        // Bridge 260 → tip 320, two thirds down is 300; the chin is 420, so the crop starts 120 above 300.
        XCTAssertEqual(face.box.minY, 180)
        XCTAssertEqual(face.box.maxY, 430)
        XCTAssertEqual(face.box.minX, 300)
        XCTAssertEqual(face.box.maxX, 500)
        XCTAssertNil(LipSyncEngine.museTalkFace(points: [CGPoint(x: 1, y: 1), CGPoint(x: 10, y: 10)], jaw: [], noseCrest: nil, frame: CGSize(width: 100, height: 100)))
    }

    func testGateSilencesAudioAwayFromSungWords() {
        var samples = [Float](repeating: 1, count: 16_000 * 3)
        // Clip starts at song time 10 s; a word is sung from 11 s to 11.5 s.
        LipSyncEngine.gate(&samples, sung: [11 ... 11.5], start: 10)
        XCTAssertEqual(samples[8_000], 0, "Half a second into the clip nothing is sung.")
        XCTAssertEqual(samples[16_000 + 4_000], 1, accuracy: 0.001, "The middle of the word passes through.")
        XCTAssertEqual(samples[16_000 * 2 + 8_000], 0, "Well after the word the mouth rests.")
    }

    func testSmoothingKeepsMissingFramesEmpty() {
        let face = LipSyncFace(box: CGRect(x: 100, y: 100, width: 80, height: 80), jaw: [CGPoint(x: 120, y: 150)])
        var moved = face
        moved.box.origin.x += 10
        let smoothed = LipSyncEngine.smoothed([face, moved, nil, face])
        XCTAssertNil(smoothed[2])
        XCTAssertEqual(smoothed[0]?.box.minX ?? 0, 105, accuracy: 1)
    }

    @MainActor func testModelSettingsRecognizeAndRemovePartialAndCompleteInstalls() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LipSyncModelStore(directory: directory, defaults: defaults)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in LipSyncModel.museTalk15.files {
            try Data([1]).write(to: directory.appending(path: file.filename))
            store.refresh()
            XCTAssertFalse(store.isReady)
            XCTAssertGreaterThan(store.diskBytes, 0)
            try file.digest.write(to: directory.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
        }
        store.refresh()
        XCTAssertTrue(store.isReady)
        XCTAssertEqual(store.selected, .museTalk15)
        store.select(.museTalk10)
        XCTAssertEqual(store.selected, .museTalk15)
        XCTAssertEqual(store.remainingBytes(for: .museTalk10), LipSyncModelFile.unetV1.bytes)
        XCTAssertFalse(store.hasDownload(for: .museTalk10))

        let checkpoint = LipSyncModelFile.unetV1
        try Data([2]).write(to: directory.appending(path: checkpoint.filename))
        try checkpoint.digest.write(to: directory.appending(path: checkpoint.filename + ".source"), atomically: true, encoding: .utf8)
        store.refresh()
        store.select(.museTalk10)
        let reopened = LipSyncModelStore(directory: directory, defaults: defaults)
        reopened.refresh()
        XCTAssertEqual(reopened.selected, .museTalk10)
        XCTAssertTrue(reopened.isReady)
        XCTAssertEqual(reopened.remainingBytes(for: .museTalk10), 0)
        store.beginRun(using: .museTalk10)
        XCTAssertTrue(store.canRemove(.museTalk15))
        XCTAssertThrowsError(try store.remove(.museTalk10))
        store.endRun(using: .museTalk10)
        try store.remove(.museTalk10)
        XCTAssertEqual(store.selected, .museTalk15)
        XCTAssertTrue(store.isReady)
        XCTAssertFalse(store.hasDownload(for: .museTalk10))
        try store.remove(.museTalk15)
        XCTAssertFalse(store.isReady)
        XCTAssertEqual(store.diskBytes, 0)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appending(path: "unet.download"))
        store.refresh()
        XCTAssertEqual(store.diskBytes, 1)
        try store.remove(.museTalk15)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    @MainActor func testLipSyncDownloadInterruptAndRetryPreservesPartialBytesAndProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = LipSyncModelStore(directory: directory, defaults: defaults)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Mark the smaller shared files as already installed so only .unet is downloaded.
        for file in [LipSyncModelFile.vae, .whisper, .features] {
            try Data([1]).write(to: directory.appending(path: file.filename))
            try file.digest.write(to: directory.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
        }
        store.refresh()

        let modelTotal = LipSyncModel.museTalk15.files.reduce(Int64(0)) { $0 + $1.bytes }
        let sharedTotal = LipSyncModelFile.vae.bytes + LipSyncModelFile.whisper.bytes + LipSyncModelFile.features.bytes
        let partialSize = 250_000
        let attempt = OSAllocatedUnfairLock(initialState: 0)

        store.fetcher = { _, _, staging, progress in
            let current = attempt.withLock { $0 += 1; return $0 }
            let manager = FileManager.default
            if !manager.fileExists(atPath: staging.path) { manager.createFile(atPath: staging.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: staging)
            defer { try? handle.close() }
            let existing = Int(try handle.seekToEnd())
            progress(Int64(existing))
            if current == 1 {
                try handle.write(contentsOf: Data(repeating: 0xAB, count: partialSize))
                progress(Int64(partialSize))
                throw LipSyncError.model("Connection interrupted")
            }
            XCTAssertEqual(existing, partialSize, "LipSync retry must resume from the preserved .download file")
            progress(Int64(existing + 100_000))
            try await Task.sleep(for: .milliseconds(30))
        }
        store.installer = { file, staging, storage in
            try Data([1]).write(to: storage.appending(path: file.filename))
            try file.digest.write(to: storage.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: staging)
        }

        store.download(.museTalk15)
        for _ in 0..<200 where store.downloading != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.phase, .failed("Connection interrupted"))
        XCTAssertEqual(store.partialBytes(for: .unet), Int64(partialSize))
        XCTAssertEqual(store.remainingBytes(for: .museTalk15), LipSyncModelFile.unet.bytes - Int64(partialSize))
        XCTAssertEqual(store.downloadedBytes(for: .museTalk15), sharedTotal + Int64(partialSize))

        var retryObserved: [(received: Int64, total: Int64)] = []
        store.download(.museTalk15)
        for _ in 0..<200 where store.downloading != nil {
            if case .downloading(_, let received, let total) = store.phase {
                retryObserved.append((received, total))
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(store.isInstalled(.museTalk15))
        XCTAssertFalse(retryObserved.isEmpty)
        for sample in retryObserved {
            XCTAssertEqual(sample.total, modelTotal)
            XCTAssertGreaterThanOrEqual(sample.received, sharedTotal + Int64(partialSize))
        }
    }

    /// Explicitly opt in to the 3.4 GB transfer. Seed the existing model in an isolated store and exercise
    /// the same download, conversion, selection and rendering paths as Settings and the storyboard sheet.
    @MainActor func testDownloadAndRenderAlternateModel() async throws {
        let env = ProcessInfo.processInfo.environment
        let checkpoint = env["LIPSYNC_V1_CHECKPOINT"]
        try XCTSkipUnless(checkpoint != nil || env["LIPSYNC_TEST_DOWNLOAD"] == "1", "Requires the original checkpoint or an opt-in live download")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LipSyncModelStore(directory: root, defaults: defaults)
        for file in LipSyncModel.museTalk15.files {
            for name in [file.filename, file.filename + ".source"] {
                try manager.copyItem(at: LipSyncModelStore.directory.appending(path: name), to: root.appending(path: name))
            }
        }
        store.refresh()
        let total = LipSyncModelFile.unetV1.bytes
        let modelTotal = LipSyncModel.museTalk10.files.reduce(Int64(0)) { $0 + $1.bytes }
        XCTAssertEqual(store.remainingBytes(for: .museTalk10), total)
        if let checkpoint {
            try await Task.detached {
                try LipSyncModelStore.install(.unetV1, from: URL(fileURLWithPath: checkpoint), in: root)
            }.value
            store.refresh()
        } else {
            let deadline = Date().addingTimeInterval(900)
            func awaitDownload() async throws {
                while store.downloading != nil {
                    guard Date() < deadline else { store.cancelDownload(); throw LipSyncError.model("Download timed out") }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            store.download(.museTalk10)
            while store.downloading != nil, Date() < deadline {
                if case .downloading(_, let bytes, let expected) = store.phase, bytes > 0 {
                    XCTAssertEqual(expected, modelTotal)
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            store.cancelDownload()
            try await awaitDownload()
            XCTAssertFalse(store.isInstalled(.museTalk10))
            XCTAssertTrue(store.isInstalled(.museTalk15))
            store.download(.museTalk10)
            try await awaitDownload()
        }
        XCTAssertTrue(store.isInstalled(.museTalk10), String(describing: store.phase))
        guard store.isInstalled(.museTalk10) else { return }

        let clip = try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(env["LIPSYNC_CLIP"])))
        let speech = URL(fileURLWithPath: try XCTUnwrap(env["LIPSYNC_AUDIO"]))
        let samples = try LipSyncEngine.audio(speech, start: 0, duration: 2)
        XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.03, "Use an audible vocal excerpt for the comparison.")
        let boxes = try LipSyncStillEngine.faces(in: try await LipSyncClipFrame.first(of: clip)).boxes
        let target = try XCTUnwrap(boxes.first)
        for model in LipSyncModel.allCases {
            store.select(model)
            let job = LipSyncJob(clip: clip, audio: speech, start: 0, singers: [.init(face: target)], model: store.selected)
            let result = try await LipSyncEngine.sync(job, models: root) { _, _ in }
            XCTAssertEqual(result.model, model)
            XCTAssertNotNil(result.focus)
            let url = root.appending(path: model.rawValue + ".mp4")
            try result.data.write(to: url)
            let attachment = XCTAttachment(contentsOfFile: url)
            attachment.name = model.rawValue + ".mp4"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let change = try await Self.mouthChange(original: root.appending(path: "museTalk10.mp4"), synced: root.appending(path: "museTalk15.mp4"),
                                           face: target, times: [0.3, 0.5])
        XCTAssertGreaterThan(change, 0)
        let window = NSWindow(contentViewController: NSHostingController(rootView: LipSyncModelSettings(models: store)))
        window.isReleasedWhenClosed = false
        window.title = "Lip Sync Models"
        window.setContentSize(NSSize(width: 500, height: 480))
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(400))
        let view = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
        screenshot.name = "Lip Sync Models.png"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        try store.remove(.museTalk10)
        XCTAssertTrue(store.isInstalled(.museTalk15))
        XCTAssertEqual(store.selected, .museTalk15)
    }

    @MainActor func testPreviewUsesSceneAudioAndComparesBothPicturesOnOneTimeline() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appending(path: "original.mp4")
        let synced = directory.appending(path: "synced.mp4")
        let music = directory.appending(path: "song.wav")
        let ffmpeg = try XCTUnwrap(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile(atPath:)))
        func generate(_ inputs: [String], to destination: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-loglevel", "error"] + inputs + [destination.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try generate(["-f", "lavfi", "-i", "color=red:s=160x90:r=24:d=2", "-f", "lavfi", "-i", "sine=duration=2", "-c:v", "libx264", "-c:a", "aac"], to: original)
        try generate(["-f", "lavfi", "-i", "color=blue:s=160x90:r=24:d=1", "-c:v", "libx264"], to: synced)
        try generate(["-f", "lavfi", "-i", "sine=frequency=800:duration=6"], to: music)

        for comparison in [false, true] {
            let item = try await LipSyncPreviewTimeline.item(original: original, synced: comparison ? synced : nil, soundtrack: music, start: 3.25, end: 4.75)
            let asset = try XCTUnwrap(item.asset as? AVComposition)
            let expectedDuration = comparison ? 1.0 : 1.5
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, expectedDuration, accuracy: 0.001)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertEqual(audio.count, 1)
            let segments = try await audio[0].load(.segments)
            let segment = try XCTUnwrap(segments.first as? AVCompositionTrackSegment)
            XCTAssertEqual(segment.sourceURL, music)
            XCTAssertEqual(segment.timeMapping.source.start.seconds, 3.25, accuracy: 0.001)
            XCTAssertEqual(segment.timeMapping.target.start.seconds, 0, accuracy: 0.001)
            XCTAssertEqual(segment.timeMapping.target.duration.seconds, expectedDuration, accuracy: 0.001)

            let generator = AVAssetImageGenerator(asset: asset)
            generator.videoComposition = item.videoComposition
            let (frame, _) = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
            let panels = comparison ? 2 : 1
            XCTAssertEqual(frame.width, panels * 960)
            for panel in 0 ..< panels {
                let sample = try XCTUnwrap(frame.cropping(to: CGRect(x: panel * 960 + 480, y: frame.height / 2, width: 1, height: 1)))
                let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                XCTAssertGreaterThan(pixels[panel == 0 ? 0 : 2], 200, "Expected the original red clip on the left and the blue result on the right.")
                XCTAssertLessThan(pixels[panel == 0 ? 2 : 0], 50)
            }
            let player = AVPlayer(playerItem: item)
            player.volume = 0
            let seekTime = CMTime(seconds: 0.25, preferredTimescale: 600)
            let didSeek = await player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(didSeek)
            player.play()
            let deadline = ContinuousClock.now + .seconds(5)
            while player.currentTime().seconds < 0.4, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            player.pause()
            XCTAssertGreaterThanOrEqual(player.currentTime().seconds, 0.4)

        }
    }

    // MARK: Following a face

    func testGapsAreBridgedAndHeldButLongAbsencesStayEmpty() {
        let a = LipSyncFace(box: CGRect(x: 100, y: 100, width: 60, height: 60), jaw: [CGPoint(x: 110, y: 150)])
        let b = LipSyncFace(box: CGRect(x: 140, y: 100, width: 60, height: 60), jaw: [CGPoint(x: 150, y: 150)])
        // 10 fps: gaps up to 10 frames are bridged, ends are held for 5.
        let faces: [LipSyncFace?] = Array(repeating: nil, count: 8) + [a, nil, nil, nil, b] + Array(repeating: nil, count: 20) + [a]
        let filled = LipSyncEngine.filled(faces, fps: 10)
        XCTAssertNil(filled[2], "More than half a second before the face appears stays unpainted.")
        XCTAssertEqual(filled[3]?.box, a.box)
        XCTAssertEqual(filled[10]?.box.minX, 120, "Halfway through the gap the face is halfway across.")
        XCTAssertEqual(filled[10]?.jaw.first?.x, 130)
        XCTAssertEqual(filled[13]?.box, b.box)
        XCTAssertNotNil(filled[17])
        XCTAssertNil(filled[20], "A gap longer than a second means the face is gone.")
    }

    func testAFaceAwayFromTheFollowedOneIsSomeoneElse() {
        let near = LipSyncFace(box: CGRect(x: 108, y: 102, width: 60, height: 60), jaw: [])
        let far = LipSyncFace(box: CGRect(x: 600, y: 100, width: 120, height: 120), jaw: [])
        XCTAssertEqual(LipSyncEngine.pick([near, far], near: CGRect(x: 100, y: 100, width: 60, height: 60)), near)
        XCTAssertNil(LipSyncEngine.pick([far], near: CGRect(x: 100, y: 100, width: 60, height: 60)))
        XCTAssertEqual(LipSyncEngine.pick([near, far], near: nil), far, "Without a choice the largest face sings.")
    }

    func testDesignMatchingRejectsUncertainAndConflictingFaces() {
        XCTAssertEqual(LipSyncDesignMatcher.matches(in: [[0.3, 0.6], [0.8, 0.2]]), [0: 0, 1: 1])
        XCTAssertEqual(LipSyncDesignMatcher.matches(in: [[0.3, 0.31], [0.8, 0.8]]), [:])
        XCTAssertEqual(LipSyncDesignMatcher.matches(in: [[0.3], [0.31]]), [:])
        XCTAssertEqual(LipSyncDesignMatcher.matches(in: [[1.3], [.infinity]]), [:])
    }

    func testCharacterDesignFileMatchesThreeStridesWithoutUsingCastOrder() throws {
        let folder = URL(fileURLWithPath: "/tmp/lipsync-video")
        let frame = folder.appending(path: "98ae1762c5.png"), cast = folder.appending(path: "characters.lyriccast.json")
        try XCTSkipUnless([frame, cast].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "Requires Three strides and its character file")
        let file = try CharacterDesignFile(data: Data(contentsOf: cast))
        let designs = file.characters.reversed().map { person in
            LipSyncDesignMatcher.Design(name: person.name, sheets: [person.turnaround, person.details].compactMap { $0 })
        }
        let image = try Data(contentsOf: frame)
        let boxes = try LipSyncStillEngine.faces(in: image).boxes
        XCTAssertEqual(boxes.count, 3)
        let links = try LipSyncDesignMatcher.links(image: image, faces: boxes.reversed(), designs: designs,
                                                   speakers: ["Peggy", "Burr", "Eliza", "Angelica", "Company"])
        XCTAssertEqual(["Angelica", "Eliza", "Peggy"].compactMap { links[$0] }, boxes)
        XCTAssertNil(links["Burr"])
        XCTAssertNil(links["Company"])
    }

    func testOnlyLinkedFacesArePaintedAtTheirOwnSongTimes() {
        let left = LipSyncFace(box: CGRect(x: 40, y: 20, width: 60, height: 90), jaw: [])
        let right = LipSyncFace(box: CGRect(x: 200, y: 20, width: 60, height: 90), jaw: [])
        let singers = [LipSyncJob.Singer(face: left.box, sung: [10 ... 11, 12 ... 13]),
                       LipSyncJob.Singer(face: right.box, sung: [11 ... 13])]
        func active(_ time: Double) -> [LipSyncFace] {
            LipSyncEngine.activeFaces([left, right], singers: singers, at: time)
        }
        XCTAssertEqual(active(9.9), [])
        XCTAssertEqual(active(10.5), [left])
        XCTAssertEqual(active(11), [right])
        XCTAssertEqual(active(12.5), [left, right])
        XCTAssertEqual(active(13), [])
        XCTAssertEqual(LipSyncEngine.activeFaces([nil, right], singers: singers, at: 10.5), [])
        XCTAssertEqual(LipSyncEngine.activeFaces([right, right], singers: singers, at: 10.5), [])
    }

    /// Freeze the first frame so that changing pixels in a silent mouth can only come from the lip-sync pass or compression.
    func testRenderedClipMovesOnlyTheLinkedSingersMouth() async throws {
        let fixture = URL(fileURLWithPath: "/tmp/lipsync-video/98ae1762c5.png")
        let speech = URL(fileURLWithPath: "/tmp/musetalk-ref/repo/data/audio/eng.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: fixture.path) && FileManager.default.fileExists(atPath: speech.path)
                          && LipSyncModelStore.installed(), "Requires the three-face fixture, speech and MuseTalk weights")
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "source.mp4"), result = folder.appending(path: "synced.mp4")
        let ffmpeg = try XCTUnwrap(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile(atPath:)))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-loglevel", "error", "-loop", "1", "-framerate", "10", "-i", fixture.path,
                             "-t", "2", "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let clip = try Data(contentsOf: source)
        let boxes = try LipSyncStillEngine.faces(in: try await LipSyncClipFrame.first(of: clip)).boxes
        guard boxes.count == 3 else { return XCTFail("Expected all three faces, found \(boxes.count)") }
        let singers = [LipSyncJob.Singer(face: boxes[0], sung: [0.3 ... 0.9]),
                       LipSyncJob.Singer(face: boxes[1], sung: [1.1 ... 1.8])]
        let job = LipSyncJob(clip: clip, audio: speech, start: 0, singers: singers, strength: LipSyncStrength.strong.value)
        let output = try await LipSyncEngine.run(job) { _, _ in }
        try output.write(to: result)
        let late = [1.2, 1.4, 1.6], early = [0.4, 0.6, 0.8]
        for (index, face) in boxes.enumerated() {
            let first = try await Self.mouthChange(original: source, synced: result, face: face, times: early)
            let second = try await Self.mouthChange(original: source, synced: result, face: face, times: late)
            switch index {
            case 0: XCTAssertGreaterThan(first, second + 1)
            case 1: XCTAssertGreaterThan(second, first + 1)
            default: XCTAssertLessThan(abs(first - second), 1)
            }
        }
    }

    func testReviewZoomsAroundTheFacesWithThePanelShape() throws {
        let size = CGSize(width: 1280, height: 720)
        let focus = CGRect(x: 0.5, y: 0.2, width: 0.03, height: 0.05)
        let region = try XCTUnwrap(LipSyncPreviewTimeline.region(focus, in: size, aspect: 16 / 9))
        XCTAssertEqual(region.width / region.height, 16 / 9, accuracy: 0.01)
        XCTAssertTrue(region.contains(CGRect(x: 640, y: 144, width: 38, height: 36)))
        XCTAssertNil(LipSyncPreviewTimeline.region(CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6), in: size, aspect: 16 / 9),
                     "A face filling most of the frame needs no zoom.")
    }

    /// A drawn clip of three small walking figures (`LIPSYNC_CLIP`, default /tmp/lipsync-video/98ae1762c5.mp4).
    func testFollowsADrawnFaceThroughAClip() async throws {
        let clip = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIPSYNC_CLIP"] ?? "/tmp/lipsync-video/98ae1762c5.mp4")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: clip.path), "No drawn clip")
        let frame = try await LipSyncClipFrame.first(of: try Data(contentsOf: clip))
        let found = try LipSyncStillEngine.faces(in: frame)
        print("first frame \(found.size): faces \(found.boxes)")
        XCTAssertFalse(found.boxes.isEmpty, "The thorough pass finds the drawn faces in the first frame.")
        let target = try XCTUnwrap(found.boxes.first)

        let asset = AVURLAsset(url: clip)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var follower = LipSyncFaceFollower(target: target)
        var faces: [LipSyncFace?] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            faces.append(try follower.next(pixels))
        }
        let followed = faces.compactMap { $0 }
        print("followed \(followed.count) of \(faces.count) frames; first \(followed.first?.box ?? .null), last \(followed.last?.box ?? .null)")
        XCTAssertGreaterThan(Double(followed.count), Double(faces.count) * 0.8)
        // The face walks, but it is never swapped for one of the others beside it.
        for (a, b) in zip(followed, followed.dropFirst()) {
            XCTAssertLessThan(hypot(a.box.midX - b.box.midX, a.box.midY - b.box.midY), max(a.box.width, a.box.height))
        }
    }

    /// Syncs the middle sister of the drawn clip at each strength and checks that stronger settings move the mouth more.
    /// Needs the installed models and the clip; writes the results beside the clip for viewing.
    func testStrongerSettingsMoveTheMouthMore() async throws {
        let clip = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIPSYNC_CLIP"] ?? "/tmp/lipsync-video/98ae1762c5.mp4")
        let speech = URL(fileURLWithPath: "/tmp/musetalk-ref/repo/data/audio/eng.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: clip.path) && FileManager.default.fileExists(atPath: speech.path), "No drawn clip")
        try XCTSkipUnless(LipSyncModelStore.installed(), "Lip sync models are not installed")
        let data = try Data(contentsOf: clip)
        let boxes = try LipSyncStillEngine.faces(in: try await LipSyncClipFrame.first(of: data)).boxes
        let face = try XCTUnwrap(boxes.count > 1 ? boxes[1] : boxes.first)
        var change: [Double] = []
        for strength in LipSyncStrength.allCases {
            let started = Date()
            let synced = try await LipSyncEngine.sync(LipSyncJob(clip: data, audio: speech, start: 0, sung: nil, face: face, strength: strength.value)) { _, _ in }
            let output = clip.deletingLastPathComponent().appending(path: "synced-\(strength.value).mp4")
            try synced.data.write(to: output)
            let focus = try XCTUnwrap(synced.focus)
            XCTAssertTrue(focus.insetBy(dx: -0.05, dy: -0.05).contains(CGPoint(x: face.midX / 1280, y: face.midY / 720)))
            change.append(try await Self.mouthChange(original: clip, synced: output, face: face))
            print("strength \(strength.value): \(Date().timeIntervalSince(started)) s, mean mouth change \(change.last!)")
        }
        // Re-encoding alone changes every painted pixel a little, so the mouth's extra movement shows as a steady rise.
        XCTAssertGreaterThan(change[1], change[0])
        XCTAssertGreaterThan(change[2], change[1])
    }

    /// Mean absolute difference between the clips in the lower half of the face box, over a few frames.
    private static func mouthChange(original: URL, synced: URL, face: CGRect, times: [Double] = Array(stride(from: 0.6, to: 3.6, by: 0.25))) async throws -> Double {
        func frames(_ url: URL) async throws -> [CGImage] {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var images: [CGImage] = []
            for second in times {
                images.append(try await generator.image(at: CMTime(seconds: second, preferredTimescale: 600)).image)
            }
            return images
        }
        let mouth = CGRect(x: face.minX, y: face.midY, width: face.width, height: face.height / 2).integral
        func pixels(_ image: CGImage) throws -> [UInt8] {
            let crop = try XCTUnwrap(image.cropping(to: mouth))
            var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: crop.width * 4,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return bytes
        }
        var total = 0.0, count = 0.0
        for (a, b) in zip(try await frames(original), try await frames(synced)) {
            for (x, y) in zip(try pixels(a), try pixels(b)) { total += abs(Double(x) - Double(y)); count += 1 }
        }
        return total / max(1, count)
    }
}
