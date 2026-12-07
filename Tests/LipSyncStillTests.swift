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

    func testTrackSnapsToTheNearestMouthAndDoesNotFlicker() {
        // Lip gaps: closed 0, half 0.3, open 0.6.
        let scores: [Double?] = [nil, 0.05, 0.3, 0.6, 0.65, 0.1, 0.6, 0.6, nil, 0.55]
        // Shapes 0 0 1 2 2 0 2 2 0 2: the single closed frames between open ones are dropped.
        XCTAssertEqual(LipSyncStillEngine.track(scores, closed: 0, half: 0.3, open: 0.6), "0012222222")
    }

    func testLouderSingingOpensTheMouthWider() {
        let rate = LipSyncAudioFeatures.sampleRate
        // One second each: silence, a quiet note, a loud note, silence.
        var samples = [Float](repeating: 0, count: rate * 4)
        for index in rate ..< 2 * rate { samples[index] = 0.05 * sin(Float(index) * 0.2) }
        for index in 2 * rate ..< 3 * rate { samples[index] = 0.5 * sin(Float(index) * 0.2) }
        let levels = LipSyncStillEngine.levels(samples, frames: 60, sung: nil, start: 0)
        let track = LipSyncStillEngine.track(levels, closed: 0, half: 0.5, open: 1)
        XCTAssertEqual(track, String(repeating: "0", count: 30) + String(repeating: "2", count: 15) + String(repeating: "0", count: 15),
                       "A note a tenth as loud as the loudest stays closed.")
        // Only the chosen singer's words count: the loud note is someone else's.
        let chosen = LipSyncStillEngine.levels(samples, frames: 60, sung: [1.0 ... 1.9], start: 0)
        XCTAssertNil(chosen[40])
        XCTAssertEqual(LipSyncStillEngine.track(chosen, closed: 0, half: 0.5, open: 1).dropFirst(16).prefix(12), "222222222222")
    }

    func testSimilarityRecoversAMoveScaleAndTurn() throws {
        let points = [CGPoint(x: 10, y: 20), CGPoint(x: 80, y: 25), CGPoint(x: 45, y: 90), CGPoint(x: 30, y: 60)]
        let move = CGAffineTransform(rotationAngle: 0.1).scaledBy(x: 1.3, y: 1.3).concatenating(CGAffineTransform(translationX: 40, y: -12))
        let fit = try XCTUnwrap(LipSyncStillEngine.similarity(from: points, to: points.map { $0.applying(move) }))
        for point in points {
            XCTAssertEqual(point.applying(fit).x, point.applying(move).x, accuracy: 0.001)
            XCTAssertEqual(point.applying(fit).y, point.applying(move).y, accuracy: 0.001)
        }
    }

    func testPromptChangesOnlyTheSingersMouth() {
        let prompt = LipSyncStillEngine.prompt(.open, singer: "Angelica, the person on the left of the picture (face 1 of 2 from the left)")
        XCTAssertTrue(prompt.contains("only one change: the mouth of Angelica, the person on the left"))
        XCTAssertTrue(prompt.contains("open wide"))
        XCTAssertTrue(prompt.contains("Do not crop, zoom, move"))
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

    // MARK: Fitting drawn mouths

    /// Models redraw at their own size and framing. A drawing reframed to 3:2, scaled and shifted, with a green mouth,
    /// must land with its mouth on the original's mouth, and leave the rest of the picture alone.
    func testDrawnMouthIsFittedOntoTheOriginal() throws {
        let file = URL(fileURLWithPath: "/tmp/lipsync-demo/frame.png")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "Demo frame not available")
        let original = try LipSyncStillEngine.picture(try Data(contentsOf: file))
        let size = CGSize(width: original.width, height: original.height)
        let face = try XCTUnwrap(LipSyncStillEngine.faces(in: try Data(contentsOf: file)).boxes.first)
        let mouth = CGPoint(x: face.midX, y: face.minY + face.height * 0.74)

        // The "model output": the original with a green mouth, scaled 1.12 and shifted on a wider canvas.
        let canvas = CGSize(width: 1536, height: 1024), scale = canvas.height / size.height * 1.12
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 0.3, alpha: 1)
        context.fill(CGRect(origin: .zero, size: canvas))
        let placed = CGRect(x: 380, y: canvas.height - size.height * scale + 40, width: size.width * scale, height: size.height * scale)
        context.draw(original, in: placed)
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        let radius = face.width * 0.09 * scale
        let centre = CGPoint(x: placed.minX + mouth.x * scale, y: placed.maxY - mouth.y * scale)
        context.fillEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
        let drawn = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(drawn, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let faces = try LipSyncEngine.faces(in: try XCTUnwrap(pixelBuffer(original)))
        let composed = try LipSyncStillEngine.compose(drawn as Data, onto: original, face: try XCTUnwrap(faces.first))
        try? composed.write(to: URL(fileURLWithPath: "/tmp/lipsync-demo/fitted-mouth.jpg"))
        let result = try LipSyncStillEngine.picture(composed)
        XCTAssertEqual(result.width, original.width)
        XCTAssertEqual(result.height, original.height)
        let at = try rgb(result, mouth), before = try rgb(original, mouth)
        XCTAssertGreaterThan(at.1, 170, "The green mouth lands on the original mouth: \(at)")
        XCTAssertLessThan(at.0, 110)
        // Above the nose and far from the face the picture is untouched.
        for point in [CGPoint(x: face.midX, y: face.minY + 4), CGPoint(x: 20, y: 20), CGPoint(x: size.width - 20, y: size.height - 20)] {
            let a = try rgb(result, point), b = try rgb(original, point)
            XCTAssertEqual(Double(a.0), Double(b.0), accuracy: 12, "\(point)")
            XCTAssertEqual(Double(a.1), Double(b.1), accuracy: 12, "\(point)")
        }
        XCTAssertNotEqual(at.1, before.1)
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
        let sync = VideoStoryboard.MouthSync(frameTakeID: UUID(), mouths: (0 ..< 12).map { Data([UInt8($0)]) }, fps: 1, start: 0, track: "09ab", singers: [])
        XCTAssertEqual((0 ..< 4).map { sync.mouth(at: Double($0)) }, [0, 9, 10, 11])
    }

    /// Two faces with their own mouths: each frame shows the mix of both, every mouth closed first, and each face's
    /// mouth comes only from its own drawing.
    func testTwoFacesMixTheirMouths() throws {
        let size = CGSize(width: 400, height: 200)
        func flat(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            return try XCTUnwrap(context.makeImage())
        }
        let original = try flat(0.5, 0.5, 0.5)
        let left = try XCTUnwrap(LipSyncStillEngine.marked(CGRect(x: 40, y: 40, width: 100, height: 120), in: size))
        let right = try XCTUnwrap(LipSyncStillEngine.marked(CGRect(x: 260, y: 40, width: 100, height: 120), in: size))
        // Closed, half and open: grey, dark and bright for the left face; grey, red and blue for the right.
        let parts = [(face: left, mouths: [original, try flat(0.1, 0.1, 0.1), try flat(0.95, 0.95, 0.95)], shapes: [0, 2, 2, 0, 1]),
                     (face: right, mouths: [original, try flat(0.9, 0.1, 0.1), try flat(0.1, 0.1, 0.9)], shapes: [0, 0, 1, 2, 1])]
        let mixed = try LipSyncStillEngine.mix(parts, onto: original, frames: 5)
        XCTAssertEqual(mixed.track, "01234")
        XCTAssertEqual(mixed.mouths.count, 5)
        func mouths(_ index: Int) throws -> (left: (Int, Int, Int), right: (Int, Int, Int)) {
            let image = try LipSyncStillEngine.picture(mixed.mouths[index])
            return (try rgb(image, CGPoint(x: left.box.midX, y: left.box.minY + left.box.height * 0.75)),
                    try rgb(image, CGPoint(x: right.box.midX, y: right.box.minY + right.box.height * 0.75)))
        }
        let closed = try mouths(0), leftOpen = try mouths(1), both = try mouths(2)
        XCTAssertEqual(Double(closed.left.0), 128, accuracy: 8)
        XCTAssertEqual(Double(closed.right.0), 128, accuracy: 8)
        XCTAssertGreaterThan(leftOpen.left.0, 200, "The left face opens: \(leftOpen)")
        XCTAssertEqual(Double(leftOpen.right.0), 128, accuracy: 8, "The right face rests while the left sings")
        XCTAssertGreaterThan(both.left.0, 200)
        XCTAssertGreaterThan(both.right.0, both.right.2 + 100, "The right face shows its own half-open mouth: \(both)")
        // One face keeps its three shapes in order.
        let one = try LipSyncStillEngine.mix([parts[0]], onto: original, frames: 5)
        XCTAssertEqual(one.track, "02201")
        XCTAssertEqual(one.mouths.count, 3)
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

    /// A marked face takes the drawn mouth in the lower half of its box and nothing above or around it.
    func testMarkedFaceBlendsOnlyItsLowerHalf() throws {
        let size = CGSize(width: 640, height: 360)
        func flat(_ colour: CGColor) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(colour)
            context.fill(CGRect(origin: .zero, size: size))
            return try XCTUnwrap(context.makeImage())
        }
        let original = try flat(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        let drawn = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(drawn, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try flat(CGColor(srgbRed: 0.2, green: 0.9, blue: 0.2, alpha: 1)), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let box = CGRect(x: 200, y: 80, width: 120, height: 160)
        let face = try XCTUnwrap(LipSyncStillEngine.marked(box, in: size))
        let result = try LipSyncStillEngine.picture(try LipSyncStillEngine.compose(drawn as Data, onto: original, face: face))
        let mouth = try rgb(result, CGPoint(x: box.midX, y: box.minY + box.height * 0.75))
        XCTAssertGreaterThan(mouth.1, mouth.0 + 60, "The mouth area takes the drawing: \(mouth)")
        for point in [CGPoint(x: box.midX, y: box.minY + box.height * 0.3), CGPoint(x: box.minX - 30, y: box.maxY - 10), CGPoint(x: 20, y: 20)] {
            let colour = try rgb(result, point)
            XCTAssertEqual(Double(colour.1), Double(colour.0), accuracy: 6, "Untouched at \(point): \(colour)")
        }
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

    /// Three flat "mouths" in red, green and blue: the kit shows the one the track names at each moment.
    @MainActor func testKitSwapsMouthsWithTheTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
        var assets = ["frame.jpg": try plate((0.5, 0.5, 0.5))]
        for (index, color) in colors.enumerated() { assets["mouth-\(index).jpg"] = try plate(color) }
        try VideoWorkspace.writeAssets(assets, to: root)
        let shot: [String: Any] = [
            "id": "s", "start": 0, "end": 4, "title": "", "camera": "drift", "transition": "cut", "energy": 0.5, "effects": [String](), "lyrics": "bottom",
            "layers": [["src": "frame.jpg", "role": "background", "motion": "still", "x": 0.5, "y": 0.5, "height": 0.85, "aspect": 1.778, "edges": ""]],
            "mouths": ["files": ["mouth-0.jpg", "mouth-1.jpg", "mouth-2.jpg"], "fps": 2, "start": 0.5, "track": "120"]]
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
        // t = frame / 4. Track starts at 0.5 s at 2 fps: 0.5–1 → 1 (green), 1–1.5 → 2 (blue), 1.5–2 → 0 (red); outside → closed (red).
        var observed: [String] = []
        for frame in [0, 3, 5, 7, 12] { observed.append(dominant(try await centre(frame))) }
        XCTAssertEqual(observed, ["red", "green", "blue", "red", "red"])
    }

    private func plate(_ color: (CGFloat, CGFloat, CGFloat)) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
