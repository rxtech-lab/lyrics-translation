import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import LyricStudio

final class LipSyncStillTests: XCTestCase {
    // MARK: Singers

    func testSpeakerTagsNameTheirSingers() {
        XCTAssertEqual(LipSyncSingers.parts(of: "Hamilton & Washington"), ["Hamilton", "Washington"])
        XCTAssertEqual(LipSyncSingers.parts(of: "Angelica and Eliza, Peggy"), ["Angelica", "Eliza", "Peggy"])
        XCTAssertTrue(LipSyncSingers.speaker("Hamilton", names: "Alexander Hamilton"))
        XCTAssertTrue(LipSyncSingers.speaker("Hamilton & Washington", names: "Washington"))
        XCTAssertTrue(LipSyncSingers.speaker("ELIZA", names: "Eliza"))
        XCTAssertTrue(LipSyncSingers.speaker("Alexander Hamilton", names: "Hamilton"))
        XCTAssertFalse(LipSyncSingers.speaker("Burr", names: "Alexander Hamilton"))
        XCTAssertFalse(LipSyncSingers.speaker(LipSyncSingers.unnamed, names: "Hamilton"))
    }

    func testDefaultsFollowTheCastAndFallBackToEveryone() {
        let speakers = ["Burr", "Hamilton & Washington", LipSyncSingers.unnamed]
        XCTAssertEqual(LipSyncSingers.defaults(speakers: speakers, cast: ["Hamilton"]), ["Hamilton & Washington"])
        XCTAssertEqual(LipSyncSingers.defaults(speakers: speakers, cast: ["The crowd"]), speakers, "Without a match every line moves the mouth.")
    }

    @MainActor func testOnlyTheChosenSingersMoveTheMouth() {
        final class Box { var song = Song() }
        let box = Box()
        var hamilton = LyricLine(original: "I am not throwing away my shot", speaker: "Hamilton")
        hamilton.originalTiming = [TimedWord(text: "I", space: true, start: 1, end: 1.4), TimedWord(text: "am", start: 1.5, end: 2)]
        var burr = LyricLine(original: "Talk less", speaker: "Burr")
        burr.originalTiming = [TimedWord(text: "Talk", space: true, start: 3, end: 3.5), TimedWord(text: "less", start: 3.6, end: 4)]
        box.song.lines = [hamilton, burr]
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .realistic))
        var shot = VideoStoryboard.Shot(id: "duel", start: 0, end: 6, title: "Duel")
        shot.cast = ["Alexander Hamilton"]
        board.shots = [shot]
        let studio = StoryboardStudio(board: board, song: Binding(get: { box.song }, set: { box.song = $0 }), title: "", lines: [], duration: 10)

        XCTAssertEqual(studio.singers(in: shot), ["Hamilton", "Burr"])
        XCTAssertEqual(studio.lipSyncSingers(for: shot), ["Hamilton"])
        XCTAssertEqual(studio.sungRanges(from: 0, to: 6, singers: ["Hamilton"]), [1 ... 2])
        XCTAssertEqual(studio.sungRanges(from: 0, to: 6), [1 ... 2, 3 ... 4])
        XCTAssertEqual(studio.sungRanges(from: 0, to: 6, singers: ["Eliza"]), [], "Timed, but no one chosen sings: the mouth rests throughout.")

        studio.setLipSyncSingers(["Burr"], for: "duel")
        XCTAssertEqual(studio.lipSyncSingers(for: studio.board.shots[0]), ["Burr"])
        XCTAssertEqual(box.song.storyboards.first?.shots.first?.lipSyncSingers, ["Burr"], "The choice is saved with the scene.")
        XCTAssertNil(box.song.storyboards.first?.versionNumber, "Choosing singers does not start a version.")
    }

    @MainActor func testCorrectedClipLinksSurviveReopeningAndResyncUsesCleanFootage() throws {
        final class Box { var song = Song() }
        let box = Box()
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .realistic))
        var shot = VideoStoryboard.Shot(id: "strides", start: 0, end: 4, title: "Three strides")
        shot.userMedium = .video
        board.shots = [shot]
        board.receive(Data([1]), medium: .video, at: 0)
        let binding = Binding(get: { box.song }, set: { box.song = $0 })
        func open(_ board: VideoStoryboard) -> StoryboardStudio {
            StoryboardStudio(board: board, song: binding, title: "", lines: [], duration: 4)
        }
        let studio = open(board)
        let source = try XCTUnwrap(studio.lipSyncSource(for: shot.id))
        let correction = ["Peggy": CGRect(x: 60, y: 20, width: 50, height: 65)]
        studio.setSingingFaces(correction, for: shot.id, frameTakeID: source.id)
        try studio.useLipSync(Data([2]), shotID: shot.id, source: source.id)
        let saved = try XCTUnwrap(box.song.storyboards.first)
        let reopened = open(try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(saved)))
        XCTAssertEqual(reopened.singingFaces(for: reopened.board.shots[0]), correction)
        XCTAssertEqual(reopened.lipSyncSource(for: shot.id)?.data, Data([1]))
        let selected = try XCTUnwrap(reopened.board.shots[0].clipTakeID)
        try reopened.useLipSync(Data([3]), shotID: shot.id, source: source.id, selectedTake: selected)
        XCTAssertThrowsError(try reopened.useLipSync(Data([4]), shotID: shot.id, source: source.id, selectedTake: selected))
        var replaced = reopened.board
        replaced.receive(Data([5]), medium: .video, at: 0)
        XCTAssertNil(open(replaced).singingFaces(for: replaced.shots[0]))
    }

    // MARK: Mouth track

    func testHigherImageCountAddsIntermediatePosesAndPreservesSilence() {
        let scores: [Double?] = [nil, 0.16, 0.32, 0.5, 0.69, 0.85, 1, 1, nil, 1]
        let basic = LipSyncStillEngine.framePlan([scores], imageCount: 3)
        let smooth = LipSyncStillEngine.framePlan([scores], imageCount: 9)
        XCTAssertEqual(smooth.openings.map { $0[0] }, [0, 13, 25, 38, 50, 63, 75, 88, 100])
        XCTAssertGreaterThan(Set(smooth.track).count, Set(basic.track).count)
        XCTAssertEqual(Array(smooth.track)[8], "0", "The gap between voiced frames stays closed.")
    }

    func testLouderSingingOpensTheMouthWider() {
        let rate = LipSyncAudioFeatures.sampleRate
        // One second each: silence, a quiet note, a loud note, silence.
        var samples = [Float](repeating: 0, count: rate * 4)
        for index in rate ..< 2 * rate { samples[index] = 0.05 * sin(Float(index) * 0.2) }
        for index in 2 * rate ..< 3 * rate { samples[index] = 0.5 * sin(Float(index) * 0.2) }
        let levels = LipSyncStillEngine.levels(samples, frames: 60, sung: nil, start: 0)
        let plan = LipSyncStillEngine.framePlan([levels], imageCount: 9)
        XCTAssertEqual(Array(plan.track)[7], "0")
        XCTAssertEqual(Array(plan.track)[22], "1", "A quiet note uses a small opening.")
        XCTAssertEqual(Array(plan.track)[37], "8")
        XCTAssertEqual(Array(plan.track)[52], "0")
        // Only the chosen singer's words count: the loud note is someone else's.
        let chosen = LipSyncStillEngine.levels(samples, frames: 60, sung: [1.0 ... 1.9], start: 0)
        XCTAssertNil(chosen[40])
        XCTAssertEqual(Array(LipSyncStillEngine.framePlan([chosen], imageCount: 9).track)[22], "8")
    }

    func testFramePromptKeepsTheSceneAndSpecifiesEachSinger() {
        let prompt = LipSyncStillEngine.prompt([("Angelica on the left", 100), ("Eliza on the right", 0), ("Peggy in the middle", 33)])
        XCTAssertTrue(prompt.contains("entire reference composition, including all characters and the background"))
        XCTAssertTrue(prompt.contains("Angelica on the left: mouth open wide"))
        XCTAssertTrue(prompt.contains("Eliza on the right: lips gently closed"))
        XCTAssertTrue(prompt.contains("Peggy in the middle: part the lips to about 33%"))
        XCTAssertTrue(prompt.contains("Lock the camera"))
    }

    func testVoicedFramesFollowTheSungWords() {
        let sung = [10.0 ... 10.5]
        let voiced = (0 ..< 30).filter { LipSyncStillEngine.isVoiced($0, sung: sung, start: 10) }
        // 15 frames a second from 10 s: the word covers frames 0–7, and the mouth closes 0.12 s after it (frame 8's middle is 10.57 s).
        XCTAssertEqual(voiced.first, 0)
        XCTAssertEqual(voiced.last, 8)
        XCTAssertTrue(LipSyncStillEngine.isVoiced(25, sung: nil, start: 10))
    }

    func testMouthAtSongTime() {
        let sync = VideoStoryboard.MouthSync(frameTakeID: UUID(), mouths: [Data([0]), Data([1]), Data([2])], fps: 2, start: 10, track: "0129", singers: [])
        XCTAssertEqual(sync.mouth(at: 9), 0)
        XCTAssertEqual(sync.mouth(at: 10.6), 1)
        XCTAssertEqual(sync.mouth(at: 11.2), 2)
        XCTAssertEqual(sync.mouth(at: 11.7), 2, "A digit past the last mouth shows the widest one.")
        XCTAssertEqual(sync.mouth(at: 12.1), 0)
    }

    // MARK: Storyboard

    private func board() -> VideoStoryboard {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .realistic))
        board.title = "T"; board.concept = "C"; board.palette = ["#111111", "#222222", "#333333"]
        var shot = VideoStoryboard.Shot(id: "verse", start: 0, end: 6, title: "Verse")
        shot.picture = "The singer at a window, lit by dawn"
        shot.layers = [.init(role: "background", prompt: "A window at dawn, empty room")]
        board.shots = [shot]
        board.receive(Data([1]), medium: .image, at: 0)
        return board
    }

    func testSingingStillStagesItsFrameAndMouths() throws {
        var board = board()
        let frame = try XCTUnwrap(board.shots[0].frameTakeID)
        board.receiveMouthSync(.init(frameTakeID: frame, mouths: [Data([2]), Data([3]), Data([4])], fps: 15, start: 0, track: "012", singers: ["Eliza"]), at: 0)
        XCTAssertTrue(board.hasCurrentMouthSync(board.shots[0]))
        XCTAssertEqual(board.shots[0].lipSyncSingers, ["Eliza"])

        let still = try XCTUnwrap(board.singingStill(board.shots[0], index: 0))
        XCTAssertEqual(still.assets["shot-1-frame.jpg"], Data([1]))
        XCTAssertEqual(still.assets["shot-1-mouth-3.jpg"], Data([4]))
        XCTAssertTrue(still.placed.isCompleteFrame)
        let source = try board.source([board.shots[0].id: [still.placed]])
        XCTAssertTrue(source.contains(#""track" : "012""#), source)
        XCTAssertTrue(source.contains("shot-1-mouth-1.jpg"))

        // Another picture: the mouths would sit in the wrong place, so they go.
        board.receive(Data([9]), medium: .image, at: 0)
        XCTAssertNil(board.shots[0].mouthSync)
        XCTAssertNil(board.singingStill(board.shots[0], index: 0))
        XCTAssertFalse(try board.source([:]).contains("mouths"))
    }

    func testMouthsForAnotherPictureAreIgnored() {
        var board = board()
        board.receiveMouthSync(.init(frameTakeID: UUID(), mouths: [Data([2])], fps: 15, start: 0, track: "0", singers: []), at: 0)
        XCTAssertNil(board.shots[0].mouthSync)
    }

    func testSingersAndMouthsSurviveSaving() throws {
        var board = board()
        let frame = try XCTUnwrap(board.shots[0].frameTakeID)
        board.receiveMouthSync(.init(frameTakeID: frame, mouths: [Data([2])], fps: 15, start: 0, track: "0", singers: ["A"]), at: 0)
        let decoded = try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(board))
        XCTAssertEqual(decoded.shots[0].mouthSync, board.shots[0].mouthSync)
        XCTAssertTrue(decoded.hasCurrentMouthSync(decoded.shots[0]))
    }

    // MARK: Generated frames

    func testStillSyncUsesTheCompleteGeneratedImagesAndReusesThemWhenRetimed() async throws {
        let audio = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: audio) }
        try writeTone(to: audio)
        let original = try plate((0.5, 0.5, 0.5))
        let open = try plate((0, 1, 0), width: 320, height: 240)
        let resting = try plate((1, 0, 0), width: 320, height: 240)
        var job = LipSyncStillJob(image: original, audio: audio, start: 0, end: 2,
                                singers: [.init(face: CGRect(x: 70, y: 40, width: 80, height: 90), sung: [0.1...0.8], description: "Angelica")],
                                artwork: ArtworkConfiguration(), imageCount: 5)
        let result = try await LipSyncStillEngine.run(job, draw: { instruction, reference in
            XCTAssertEqual(reference, original)
            return instruction.contains("open wide") ? open : resting
        }, progress: { _, _ in })
        XCTAssertEqual(result.frames.count, 5)
        XCTAssertEqual(result.drawings.count, 5)
        XCTAssertEqual(result.track.count, 30)
        let sync = VideoStoryboard.MouthSync(frameTakeID: UUID(), mouths: result.frames, fps: result.fps, start: result.start,
                                            track: result.track, singers: ["Angelica"])
        XCTAssertEqual(sync.mouth(at: 0.4), 4)
        XCTAssertEqual(sync.mouth(at: 1.4), 0)
        let openFrame = try LipSyncStillEngine.picture(result.frames[4])
        let restingFrame = try LipSyncStillEngine.picture(result.frames[0])
        XCTAssertEqual(openFrame.width, 320)
        XCTAssertEqual(openFrame.height, 180)
        XCTAssertGreaterThan(try rgb(openFrame, CGPoint(x: 300, y: 20)).1, 220,
                             "The image model's pixels outside the singer's face appear in the final frame.")
        XCTAssertGreaterThan(try rgb(restingFrame, CGPoint(x: 300, y: 20)).0, 220)

        job.cachedFrames = result.drawings
        job.singers[0].sung = [1.1...1.8]
        let retimed = try await LipSyncStillEngine.run(job, draw: { _, _ in
            throw ArtworkError("A frame was unexpectedly requested again.")
        }, progress: { _, _ in })
        XCTAssertEqual(retimed.frames, result.frames)
        XCTAssertNotEqual(retimed.track, result.track)
    }

    private func writeTone(to url: URL) throws {
        let rate = Double(LipSyncAudioFeatures.sampleRate)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let count = AVAudioFrameCount(rate * 2)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(count) {
            let timeInSecond = Double(index % Int(rate)) / rate
            samples[index] = (0.2..<0.6).contains(timeInSecond) ? 0.5 * sin(Float(index) * 0.2) : 0
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    // MARK: Several singing faces

    func testEachFaceFollowsItsOwnSingersAndDuets() {
        let peggy = CGRect(x: 100, y: 100, width: 80, height: 90), eliza = CGRect(x: 400, y: 100, width: 80, height: 90)
        let available = ["Peggy", "Eliza", "Peggy & Eliza", "Angelica", LipSyncSingers.unnamed]
        var faces = ["Peggy": peggy, "Eliza": eliza]
        XCTAssertEqual(LipSyncSingers.speakers(of: peggy, among: available, assignment: faces), ["Peggy", "Peggy & Eliza"])
        XCTAssertEqual(LipSyncSingers.speakers(of: eliza, among: available, assignment: faces), ["Eliza", "Peggy & Eliza"])
        // A duet given its own face sings only there.
        faces["Peggy & Eliza"] = eliza
        XCTAssertEqual(LipSyncSingers.speakers(of: peggy, among: available, assignment: faces), ["Peggy"])
        XCTAssertEqual(LipSyncSingers.singingFaces(faces), [peggy, eliza])
    }

    func testMouthTracksUseBase36() {
        let sync = VideoStoryboard.MouthSync(frameTakeID: UUID(), mouths: (0 ..< 36).map { Data([UInt8($0)]) }, fps: 1, start: 0, track: "09abz", singers: [])
        XCTAssertEqual((0 ..< 5).map { sync.mouth(at: Double($0)) }, [0, 9, 10, 11, 35])
        let plan = LipSyncStillEngine.framePlan([[1, 1, 1]], imageCount: 36)
        XCTAssertEqual(plan.openings.count, 36)
        XCTAssertEqual(plan.track, "zzz")
    }

    func testTwoSingersShareOnlyTheFullFramePosesTheyNeed() {
        let plan = LipSyncStillEngine.framePlan([[nil, 1, 1, nil, nil], [nil, nil, 1, 1, nil]], imageCount: 12)
        XCTAssertEqual(plan.track, "01230")
        XCTAssertEqual(plan.openings, [[0, 0], [82, 0], [82, 82], [0, 82]])
    }

    func testFrameBudgetPreservesWhichSingersAreResting() throws {
        let scores: [[Double?]] = [
            [nil, 0.3, 0.5, nil, 0.7, 0.8, 1, 1, nil],
            [nil, nil, nil, 0.5, 0.4, 0.7, nil, 0.5, nil]
        ]
        let plan = LipSyncStillEngine.framePlan(scores, imageCount: 4)
        XCTAssertEqual(plan.openings.count, 4)
        XCTAssertEqual(plan.openings[0], [0, 0])
        for (frame, digit) in plan.track.enumerated() {
            let index = try XCTUnwrap(Int(String(digit), radix: 36))
            XCTAssertEqual(plan.openings[index].map { $0 == 0 }, scores.map { $0[frame] == nil })
        }
    }

    func testSingingFacesBelongToTheirPicture() throws {
        var board = board()
        let frame = try XCTUnwrap(board.shots[0].frameTakeID)
        board.shots[0].singingFaces = .init(frameTakeID: frame, faces: ["Peggy": .init(CGRect(x: 1, y: 2, width: 30, height: 40))])
        let decoded = try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(board))
        XCTAssertEqual(decoded.shots[0].singingFaces?.faces["Peggy"]?.rect, CGRect(x: 1, y: 2, width: 30, height: 40))
    }

    /// A drawn scene where Vision's default detector finds no face; the thorough pass finds both girls.
    func testThoroughDetectionFindsDrawnFaces() throws {
        let file = URL(fileURLWithPath: "/tmp/lipsync-demo/cartoon-two-faces.png")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "Cartoon frame not available")
        let image = try LipSyncStillEngine.picture(try Data(contentsOf: file))
        let buffer = try XCTUnwrap(pixelBuffer(image))
        XCTAssertEqual(try LipSyncStillEngine.faces(in: try Data(contentsOf: file)).boxes.count, 2)
        XCTAssertLessThanOrEqual(try LipSyncEngine.faces(in: buffer).count, try LipSyncEngine.faces(in: buffer, thorough: true).count)
    }

    func testChoosingAFaceByItsBox() throws {
        let size = CGSize(width: 1000, height: 600)
        let small = LipSyncFace(box: CGRect(x: 100, y: 100, width: 80, height: 90), jaw: [])
        let big = LipSyncFace(box: CGRect(x: 600, y: 100, width: 160, height: 180), jaw: [])
        XCTAssertEqual(try LipSyncStillEngine.choose(nil, among: [small, big], size: size).face, big)
        XCTAssertEqual(try LipSyncStillEngine.choose(small.box, among: [small, big], size: size).face, small)
        // A box near a detected face is that face.
        XCTAssertEqual(try LipSyncStillEngine.choose(small.box.offsetBy(dx: 6, dy: -4), among: [small, big], size: size).face, small)

        // A marked face no detector found joins the faces in left-to-right order.
        let mark = CGRect(x: 330, y: 120, width: 100, height: 120)
        let (face, faces) = try LipSyncStillEngine.choose(mark, among: [small, big], size: size)
        XCTAssertEqual(face.box, mark)
        XCTAssertEqual(faces.map(\.box), [small.box, mark, big.box])
        XCTAssertTrue(LipSyncStillEngine.singerDescription("Peggy", face: face, of: faces, width: size.width).contains("face 2 of 3"))

        XCTAssertThrowsError(try LipSyncStillEngine.choose(nil, among: [], size: size))
        XCTAssertNoThrow(try LipSyncStillEngine.choose(mark, among: [], size: size))
        XCTAssertThrowsError(try LipSyncStillEngine.choose(CGRect(x: 10, y: 10, width: 8, height: 8), among: [], size: size))
    }

    private func pixelBuffer(_ image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        try? LipSyncEngine.withContext(buffer) { $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) }
        return buffer
    }

    /// The colour at a top-left pixel.
    private func rgb(_ image: CGImage, _ point: CGPoint) throws -> (Int, Int, Int) {
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes {
            let context = CGContext(data: $0.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image, in: CGRect(x: -point.x, y: point.y - CGFloat(image.height) + 1, width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    // MARK: Motion kit

    /// Red, green and blue frames mark indices 0, 10 and 35 so the renderer exercises the full base-36 track.
    @MainActor func testKitSwapsMouthsWithTheTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
        var assets = ["frame.jpg": try plate((0.5, 0.5, 0.5))]
        for (index, color) in colors.enumerated() { assets["mouth-\(index).jpg"] = try plate(color) }
        try VideoWorkspace.writeAssets(assets, to: root)
        var files = Array(repeating: "mouth-0.jpg", count: 36)
        files[10] = "mouth-1.jpg"
        files[35] = "mouth-2.jpg"
        let shot: [String: Any] = [
            "id": "s", "start": 0, "end": 4, "title": "", "camera": "drift", "transition": "cut", "energy": 0.5, "effects": [String](), "lyrics": "bottom",
            "layers": [["src": "frame.jpg", "role": "background", "motion": "still", "x": 0.5, "y": 0.5, "height": 0.85, "aspect": 1.778, "edges": ""]],
            "mouths": ["files": files, "fps": 2, "start": 0.5, "track": "az0"]]
        let board = try JSONSerialization.data(withJSONObject: ["title": "", "palette": ["#111111", "#222222", "#333333"], "shots": [shot]])
        try "export const storyboard = \(String(decoding: board, as: UTF8.self));".write(to: src.appendingPathComponent("storyboard.ts"), atomically: true, encoding: .utf8)
        try VideoKit.source.write(to: src.appendingPathComponent("kit.tsx"), atomically: true, encoding: .utf8)
        try #"{"fps":4,"audio":"","lines":[]}"#.write(to: src.appendingPathComponent("song.json"), atomically: true, encoding: .utf8)
        try """
        import React from 'react';
        import {registerRoot, Composition, useCurrentFrame} from 'remotion';
        import {Stage} from './kit';
        const Video = () => <Stage t={useCurrentFrame() / 4} scrim={false}/>;
        registerRoot(() => <Composition id="Main" component={Video} width={1920} height={1080} fps={4} durationInFrames={16}/>);
        """.write(to: src.appendingPathComponent("index.tsx"), atomically: true, encoding: .utf8)
        let engine = MotionVideoEngine()
        defer { engine.closeAll() }
        let project = try await engine.prepare(projectURL: root, entryPoint: "src/index.tsx")
        func centre(_ frame: Int) async throws -> (Int, Int, Int) {
            let url = root.appendingPathComponent("\(frame).png")
            try await engine.renderStill(project: project, frame: frame, to: url)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            var pixel = [UInt8](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes {
                let context = CGContext(data: $0.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: -CGFloat(image.width) / 2, y: -CGFloat(image.height) / 2, width: CGFloat(image.width), height: CGFloat(image.height)))
            }
            return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        }
        func dominant(_ rgb: (Int, Int, Int)) -> String {
            if rgb.0 > 160, rgb.1 < 90, rgb.2 < 90 { return "red" }
            if rgb.1 > 160, rgb.0 < 90, rgb.2 < 90 { return "green" }
            if rgb.2 > 160, rgb.0 < 90, rgb.1 < 90 { return "blue" }
            return "other"
        }
        // At 0.5 s the track starts with green, then blue half a second later, and red after that.
        var observed: [String] = []
        for frame in [0, 3, 5, 7, 12] { observed.append(dominant(try await centre(frame))) }
        XCTAssertEqual(observed, ["red", "green", "blue", "red", "red"])
    }

    private func plate(_ color: (CGFloat, CGFloat, CGFloat), width: Int = 320, height: Int = 180) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
