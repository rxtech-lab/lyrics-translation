import AppKit
import Foundation
import RxAgentSDK
import SwiftUI
import XCTest
@testable import LyricStudio

final class StoryboardVersionTests: XCTestCase {
    private final class DocumentBox { var song = Song() }

    /// Two clips and a picture saved by a build that had no footage list.
    private func legacyBoard() -> VideoStoryboard {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .realistic))
        board.title = "Concert"
        board.shots = (0..<3).map { index in
            var shot = VideoStoryboard.Shot(id: "shot-\(index)", start: Double(index * 4), end: Double(index * 4 + 4), title: "Shot \(index)")
            shot.picture = "Picture \(index)"
            shot.movement = "Movement \(index)"
            shot.userMedium = index < 2 ? .video : .image
            return shot
        }
        for index in board.shots.indices {
            let data = Data(repeating: UInt8(index + 1), count: 4096)
            if index < 2 {
                board.shots[index].clip = data
                board.shots[index].clipKey = board.clipKey(board.shots[index])
                board.shots[index].clipRequestID = UUID()
            } else {
                board.shots[index].frame = data
                board.shots[index].frameKey = board.frameKey(board.shots[index])
            }
        }
        return board
    }

    @MainActor func testPreviewQueuesShotsFromThePlayingVersion() throws {
        let plan = try XCTUnwrap(PreviewScenePlan(legacyBoard().source([:])))
        let scenes = plan.scenes
        XCTAssertEqual(PreviewShotStrip.current(at: 3.99, in: scenes)?.id, "shot-0")
        XCTAssertEqual(PreviewShotStrip.current(at: 4, in: scenes)?.id, "shot-1")
        let chat = PreviewRefinementChat()
        XCTAssertFalse(chat.canSend)
        chat.queue(ShotRefinement(scene: scenes[1], medium: .video))
        XCTAssertTrue(chat.canSend, "A single shot can be sent without extra notes")
        chat.queue(ShotRefinement(scene: scenes[1], medium: .image))
        XCTAssertTrue(chat.canSend)
        chat.queue(ShotRefinement(scene: scenes[0], medium: .video, note: "Move closer"))
        chat.queue(ShotRefinement(scene: scenes[1], medium: .image, note: "Hold this frame"))
        XCTAssertEqual(chat.shots.map(\.id), ["shot-1", "shot-0"])
        chat.draft = "Keep the timing"
        for part in ["shot-1", "Switch from Video to Image", "Hold this frame", "shot-0", "Move closer", "Keep the timing"] {
            XCTAssertTrue(chat.instruction.contains(part))
        }

        chat.removeShot(id: "shot-1")
        XCTAssertEqual(chat.shots.map(\.id), ["shot-0"])
        XCTAssertFalse(chat.instruction.contains("Hold this frame"))
        XCTAssertTrue(chat.instruction.contains("Keep the timing"))
    }

    @MainActor func testPreviewRefinementKeepsImageReferencesWithTheirDraftOrShot() throws {
        let scenes = try XCTUnwrap(PreviewScenePlan(legacyBoard().source([:]))).scenes
        let chat = PreviewRefinementChat()
        let draftData = try picture(width: 20, height: 10)
        let draftImage = AgentAttachment(kind: .image(draftData, mimeType: "image/png"))
        chat.images = [draftImage]
        XCTAssertTrue(chat.canSend)
        XCTAssertTrue(chat.instruction.contains("attached image references"))

        let shotData = try picture(width: 10, height: 20)
        let shotImage = AgentAttachment(kind: .image(shotData, mimeType: "image/png"))
        chat.queue(ShotRefinement(scene: scenes[1], medium: .video, note: "Match the reference", images: [shotImage]))
        XCTAssertEqual(chat.references.map(\.image.id), [shotImage.id, draftImage.id])
        XCTAssertEqual(chat.references.map(\.scope), ["shot “Shot 1” (shot-1)", "the overall refinement"])
        XCTAssertEqual(chat.references.map(\.data), [shotData, draftData])
        XCTAssertEqual(Set(chat.references.map(\.filename)).count, 2)
        XCTAssertTrue(chat.references.allSatisfy { $0.filename.hasSuffix(".png") })

        chat.removeShot(id: "shot-1")
        XCTAssertEqual(chat.references.map(\.image.id), [draftImage.id])

        chat.queue(ShotRefinement(scene: scenes[0], medium: .video))
        chat.draft = "Keep the timing"
        chat.beginRefinement()
        let submission = try XCTUnwrap(chat.messages.last)
        XCTAssertEqual(chat.activeMessageID, submission.content.id)
        XCTAssertEqual(submission.content.plainText, "Keep the timing")
        XCTAssertEqual(submission.shots.map(\.id), ["shot-0"])
        XCTAssertEqual(submission.content.attachments.map(\.id), [draftImage.id])
        XCTAssertTrue(submission.context.contains("Refine shot"))

        chat.beginDirectorReply()
        chat.appendDirectorReply("Working")
        let liveReply = try XCTUnwrap(chat.liveReply)
        XCTAssertTrue(liveReply.isStreaming)
        XCTAssertEqual(liveReply.plainText, "Working")
        chat.finishDirectorReply()
        XCTAssertEqual(chat.liveReply?.isStreaming, false)
        chat.endRefinement(reply: "Refinement cancelled.")
        XCTAssertNil(chat.activeMessageID)
        XCTAssertNil(chat.liveReply)
        XCTAssertEqual(chat.messages.last?.content.id, liveReply.id)
        XCTAssertTrue(chat.canSend, "A cancelled refinement preserves the draft for another attempt")
        chat.beginRefinement()
        chat.endRefinement(reply: "Saved the revised video.", succeeded: true)
        XCTAssertNil(chat.activeMessageID)
        XCTAssertEqual(chat.messages.last?.content.plainText, "Saved the revised video.")
        XCTAssertFalse(chat.canSend)
        XCTAssertTrue(chat.references.isEmpty)
    }

    func testMarkedFootageStartsAVersionAndKeepsTheRest() throws {
        var board = legacyBoard()
        let id = board.id, original = board.shots, firstRequest = try XCTUnwrap(original[0].clipRequestID)
        board.adoptFootage()
        board.adoptFootage()
        XCTAssertEqual(board.footage?.count, 3)
        board.annotate(try XCTUnwrap(board.currentTake(of: board.shots[0])).id, mark: .regenerate, note: "")
        board.annotate(try XCTUnwrap(board.currentTake(of: board.shots[2])).id, mark: .refine, note: " Warmer light ")
        XCTAssertEqual(board.applyMarks(), ["shot-0", "shot-2"])

        XCTAssertEqual(board.id, id)
        XCTAssertEqual(board.version, 2)
        XCTAssertEqual(board.versionNote, "Regenerated 1 shot, refined 1 shot")
        XCTAssertNil(board.shots[0].clip)
        XCTAssertEqual(board.shots[0].movement, original[0].movement)
        XCTAssertEqual(board.shots[1].clip, original[1].clip)
        XCTAssertNil(board.shots[2].frame)
        XCTAssertEqual(board.shots[2].picture, "Picture 2\nWarmer light")
        XCTAssertEqual(board.refinementRequest(board.shots[2])?.reference, original[2].frame)
        // The finished request of the thrown-away clip must not deliver it again.
        XCTAssertTrue(board.isSettled(firstRequest, shotID: "shot-0"))
        let first = try XCTUnwrap(board.snapshot(nil))
        XCTAssertEqual(first.shots.map(\.clip), original.map(\.clip))
        XCTAssertEqual(first.shots[2].frame, original[2].frame)

        let replacement = Data(repeating: 9, count: 4096)
        board.receive(replacement, medium: .video, at: 0, requestID: UUID())
        XCTAssertEqual(board.takes(for: "shot-0").count, 2)
        XCTAssertEqual(board.shots[0].clip, replacement)
        XCTAssertTrue(board.markedShots.isEmpty)

        // The first take can be used again.
        let old = try XCTUnwrap(board.takes(for: "shot-0").first { $0.data == original[0].clip })
        board.use(old.id, at: 0)
        XCTAssertEqual(board.shots[0].clip, original[0].clip)
        XCTAssertEqual(board.shots[0].clipKey, board.clipKey(board.shots[0]))
        XCTAssertTrue(board.markedShots.isEmpty)
        board.deleteTake(old.id)
        XCTAssertNotNil(board.take(old.id), "Footage in use cannot be deleted")

        board.restore(first)
        XCTAssertEqual(board.version, 3)
        XCTAssertEqual(board.pastVersions.map(\.version), [2, 1])
        XCTAssertEqual(board.shots[2].picture, "Picture 2")
        XCTAssertEqual(board.shots[2].frame, original[2].frame)
        XCTAssertEqual(board.footage?.count, 4)
        XCTAssertTrue(board.markedShots.isEmpty)
    }

    func testClipStartsFromTheStoryboardPicture() throws {
        var board = legacyBoard()
        board.adoptFootage()
        // A finished clip made from text alone stays valid when its scene gets a picture.
        board.receive(try picture(width: 300, height: 200), medium: .image, at: 0)
        XCTAssertTrue(board.hasCurrentClip(board.shots[0]))

        // A scene switched to video without a movement plays out its action.
        board.shots[0].movement = ""
        board.shots[0].action = "She limps home."
        XCTAssertEqual(board.clipPrompt(board.shots[0]), "She limps home.")
        XCTAssertFalse(board.problems.contains { $0.contains("movement") })

        let request = try FlowcyMediaRequest.video(board: board, shot: board.shots[0], model: "veo-3.1", account: "test", startsFromFrame: true)
        let frame = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(request.frame)))
        XCTAssertEqual(Double(frame.pixelsWide) / Double(frame.pixelsHigh), 16.0 / 9.0, accuracy: 0.02)
        XCTAssertEqual(request.frameTakeID, board.shots[0].frameTakeID)
        var uploaded = request
        uploaded.uploadedFrame = "ai-media/video-inputs/test/frame"
        let options = try XCTUnwrap(JSONSerialization.jsonObject(with: uploaded.submission()) as? [String: Any])
        XCTAssertEqual((options["first_frame"] as? [String: String])?["object_key"], "ai-media/video-inputs/test/frame")
        XCTAssertEqual(options["person_generation"] as? String, "allow_adult")
        XCTAssertEqual(try uploaded.submission(), try uploaded.submission())

        board.receive(Data([1]), medium: .video, at: 0, requestID: request.id, sourceTake: request.frameTakeID)
        let first = try XCTUnwrap(board.currentTake(of: board.shots[0]))
        XCTAssertTrue(board.hasCurrentClip(board.shots[0]))
        // Another picture makes the clip outdated, and using the old clip brings its picture back.
        board.receive(try picture(width: 320, height: 180), medium: .image, at: 0)
        XCTAssertFalse(board.hasCurrentClip(board.shots[0]))
        board.use(first.id, at: 0)
        XCTAssertTrue(board.hasCurrentClip(board.shots[0]))
        XCTAssertEqual(board.shots[0].frameTakeID, request.frameTakeID)
    }

    private func picture(width: Int, height: Int) throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    @MainActor func testEditingAfterAVideoContinuesInANewVersion() throws {
        let box = DocumentBox(), board = legacyBoard()
        box.song.storyboards = [board]
        let studio = StoryboardStudio(board: board, song: Binding(get: { box.song }, set: { box.song = $0 }), title: "Concert", lines: [], duration: 12)
        studio.setPrompt("Before the video", for: "shot-1", medium: .video)
        XCTAssertEqual(studio.board.version, 1)
        XCTAssertFalse(studio.hasVideo)
        box.song.videoHistory = [LyricVideoScript(track: "Original", files: [:], style: "First", agent: "Director", storyboardID: board.id)]
        XCTAssertTrue(studio.hasVideo)
        // Annotating footage leaves the plan alone.
        studio.annotate(try XCTUnwrap(studio.board.currentTake(of: studio.board.shots[0])).id, mark: .regenerate)
        XCTAssertEqual(studio.board.version, 1)
        studio.setPrompt("After the video", for: "shot-1", medium: .video)
        studio.setPrompt("Once more", for: "shot-1", medium: .video)
        XCTAssertEqual(studio.board.version, 2)
        XCTAssertFalse(studio.hasVideo, "A saved video of the earlier version must not count as the new version’s preview")
        XCTAssertEqual(box.song.storyboards.count, 1)
        XCTAssertEqual(box.song.storyboards[0].snapshot(nil)?.shots[1].movement, "Before the video")
        box.song.videoHistory.insert(LyricVideoScript(track: studio.board.track, files: [:], style: "Second", agent: "Director",
                                                     storyboardID: board.id, storyboardVersionID: studio.board.versionID), at: 0)
        XCTAssertTrue(studio.hasVideo)
    }

    func testRefinedVideosAreOneVideo() {
        var song = Song()
        let storyboard = UUID()
        var first = LyricVideoScript(track: "Original", files: ["video.tsx": "a"], style: "First", agent: "Director", storyboardID: storyboard)
        var refined = LyricVideoScript(track: "Original", files: ["video.tsx": "b"], style: "First", agent: "Director")
        refined.follow(first, note: "Bigger words")
        let plain = LyricVideoScript(track: "Original", files: [:], style: "Plain", agent: "Director")
        var plainRefined = LyricVideoScript(track: "Original", files: [:], style: "Plain", agent: "Director")
        plainRefined.follow(plain, note: "Slower")
        song.videoHistory = [plainRefined, refined, plain, first]
        XCTAssertEqual(song.videoFamilies.map { $0.map(\.id) }, [[plainRefined.id, plain.id], [refined.id, first.id]])
        // Versions do not push other videos out of the library.
        first.note = nil
        song.videoHistory = (0..<20).map { _ in
            var next = LyricVideoScript(track: "Original", files: [:], style: "First", agent: "Director")
            next.follow(first, note: "Again")
            return next
        } + [plain]
        XCTAssertEqual(song.videoHistory.count, 21)
    }

    @MainActor func testLetteringIsReusedOnlyForTheSameStaging() throws {
        let version = legacyBoard()
        var staged = version
        staged.shots[1].effects = ["lyric-shake"]
        let video = LyricVideoScript(track: "Original", files: ["video.tsx": "lettering", "kit.tsx": "kit", "storyboard.ts": try staged.source([:])],
                                     style: "First", agent: "Director", storyboardID: version.id)
        var plan = version
        plan.shots[0].clip = Data([1])
        XCTAssertEqual(LyricVideoView.lettering(from: video, madeFrom: version, for: &plan), ["video.tsx": "lettering"])
        XCTAssertEqual(plan.shots[1].effects, ["lyric-shake"])
        plan.shots[1].start += 1
        XCTAssertNil(LyricVideoView.lettering(from: video, madeFrom: version, for: &plan))
    }

    func testDocumentStoresSharedMediaOnce() throws {
        var board = legacyBoard()
        let clip = try XCTUnwrap(board.shots[1].clip)
        board.startVersion("Second")
        board.startVersion("Third")
        var song = Song()
        song.storyboards = [board]
        song.videoHistory = [LyricVideoScript(track: "Original", files: [:], assets: ["shot-2-clip.mp4": clip], style: "First", agent: "Director")]
        let saved = try MediaArchive.encode(song)
        XCTAssertEqual(String(decoding: saved, as: UTF8.self).components(separatedBy: clip.base64EncodedString().replacingOccurrences(of: "/", with: "\\/")).count, 2)
        let reopened = try MediaArchive.decode(Song.self, from: saved)
        XCTAssertEqual(reopened.storyboards[0].pastVersions.map { $0.shots[1].clip }, [clip, clip])
        XCTAssertEqual(reopened.storyboards[0].footage, board.footage)
        XCTAssertEqual(reopened.videoHistory[0].assets?["shot-2-clip.mp4"], clip)
        // Documents from earlier builds hold their media in place.
        let legacy = try MediaArchive.decode(Song.self, from: JSONEncoder().encode(song))
        XCTAssertEqual(legacy.storyboards[0].shots[1].clip, clip)
    }
}
