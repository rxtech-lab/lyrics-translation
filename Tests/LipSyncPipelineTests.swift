@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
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
        board.receiveLipSync(Data([3]), at: 0, from: source)
        let shot = board.shots[0]
        let synced = try XCTUnwrap(board.take(shot.clipTakeID))
        XCTAssertEqual(shot.clip, Data([3]))
        XCTAssertEqual(synced.lipSyncedFrom, source.id)
        XCTAssertEqual(synced.sourceTake, source.sourceTake)
        XCTAssertEqual(synced.prompt, source.prompt)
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
        let store = LipSyncModelStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in LipSyncModelFile.allCases {
            try Data([1]).write(to: directory.appending(path: file.filename))
            store.refresh()
            XCTAssertEqual(store.phase, .missing)
            XCTAssertGreaterThan(store.diskBytes, 0)
            try file.digest.write(to: directory.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
        }
        store.refresh()
        XCTAssertEqual(store.phase, .ready)
        store.activeRuns = 1
        XCTAssertThrowsError(try store.remove())
        store.activeRuns = 0
        try store.remove()
        XCTAssertEqual(store.phase, .missing)
        XCTAssertEqual(store.diskBytes, 0)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appending(path: "unet.download"))
        store.refresh()
        XCTAssertEqual(store.diskBytes, 1)
        try store.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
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
}
