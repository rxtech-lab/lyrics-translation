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

    @MainActor func testPlayerEditBranchesFromPlayingVersionAndPatchesOnlyItsClip() throws {
        var family = legacyBoard()
        family.adoptFootage()
        var assets = [String: Data]()
        try family.addClips(to: &assets)
        let first = VideoStoryboard.clipFilename(index: 0)
        let second = VideoStoryboard.clipFilename(index: 1)
        let source = try family.source([:]).replacingOccurrences(of: second, with: first)
        let files = ["storyboard.ts": source, "video.tsx": "custom lettering", "kit.tsx": "custom kit"]
        let playing = LyricVideoScript(track: family.track, files: files, assets: assets, style: "Old cut",
                                      agent: "Director", storyboardID: family.id)
        family.startVersion("Later plan")
        family.shots[1].title = "Newer scene title"
        let laterID = family.versionID
        var song = Song()
        song.storyboards = [family]
        song.videoHistory = [playing]

        let edit = try PlayerSceneEdit(video: playing, family: family, sceneID: "shot-1", action: .lipSync, song: song, title: "", duration: 12)
        XCTAssertEqual(edit.studio.board.shots[1].title, "Shot 1")
        XCTAssertFalse(edit.changed)
        let take = try XCTUnwrap(edit.studio.lipSyncSource(for: "shot-1"))
        XCTAssertEqual(take.data, assets[first], "Edit the footage actually used in the playing script.")
        let synced = Data([9, 8, 7])
        try edit.studio.useLipSync(synced, shotID: "shot-1", source: take.id)
        XCTAssertEqual(song.storyboards[0].versionID, laterID)
        let revised = try edit.saveBoard(in: &song)
        let video = try XCTUnwrap(edit.videoWithSyncedClip(for: revised))
        XCTAssertEqual(revised.snapshot(laterID)?.shots[1].title, "Newer scene title")
        XCTAssertEqual(revised.snapshot(nil)?.shots[1].title, "Shot 1")
        XCTAssertEqual(video.storyboardVersionID, revised.versionID)
        XCTAssertNotEqual(video.id, playing.id)
        XCTAssertEqual(video.files?["video.tsx"], files["video.tsx"])
        let plan = try XCTUnwrap(PreviewScenePlan(video.files?["storyboard.ts"]))
        XCTAssertEqual(plan.shots[0]["clip"]?.stringValue, first)
        let patched = try XCTUnwrap(plan.shots[1]["clip"]?.stringValue)
        XCTAssertNotEqual(patched, first)
        XCTAssertEqual(video.assets?[patched], synced)
        XCTAssertEqual(video.assets?[first], assets[first])
        XCTAssertEqual(song.videoHistory[0].files, playing.files)
    }

    @MainActor func testPlayerSplitAndSceneBoundaries() throws {
        let board = legacyBoard()
        let scenes = board.shots.map(PreviewScene.init)
        XCTAssertEqual(PreviewScene.atPlayhead(3.99, in: scenes)?.id, scenes[0].id)
        XCTAssertEqual(PreviewScene.atPlayhead(4, in: scenes)?.id, scenes[1].id)
        XCTAssertNil(PreviewScene.atPlayhead(4, in: [scenes[0], scenes[2]]))
        XCTAssertNil(PreviewScene.atPlayhead(12, in: scenes))
        let playing = LyricVideoScript(track: board.track, files: [:], style: "", agent: "", storyboardID: board.id)
        var song = Song()
        song.videoHistory = [playing]
        song.storyboards = [board]
        let edit = try PlayerSceneEdit(video: playing, family: board, sceneID: scenes[1].id, action: .split, song: song, title: "", duration: 12)
        edit.studio.split(edit.studio.board.shots[1])
        XCTAssertEqual(song.storyboards[0].shots.count, 3)
        let revised = try edit.saveBoard(in: &song)
        XCTAssertEqual(revised.shots.map(\.start), [0, 4, 6, 8])
        XCTAssertEqual(revised.snapshot(nil)?.shots.map(\.start), [0, 4, 8])
        XCTAssertNil(try edit.videoWithSyncedClip(for: revised))
    }

    @MainActor func testPreviewQueuesShotsFromThePlayingVersion() throws {
        let plan = try XCTUnwrap(PreviewScenePlan(legacyBoard().source([:])))
        let scenes = plan.scenes
        XCTAssertEqual(PreviewScene.current(at: 3.99, in: scenes)?.id, "shot-0")
        XCTAssertEqual(PreviewScene.current(at: 4, in: scenes)?.id, "shot-1")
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
        chat.apply(.textDelta("Working"))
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

    @MainActor func testClearVideoEditorHistoryPersistsWithoutDiscardingTheDraft() throws {
        let scene = try XCTUnwrap(PreviewScenePlan(legacyBoard().source([:]))?.scenes.first)
        let attachment = AgentAttachment(kind: .image(try picture(width: 20, height: 10), mimeType: "image/png"))
        let chat = PreviewRefinementChat()
        chat.draft = "Previous instruction"
        chat.beginRefinement()
        chat.endRefinement(reply: "Previous reply", succeeded: true)
        chat.draft = "Keep the framing"
        chat.images = [attachment]
        let shot = ShotRefinement(scene: scene, medium: .image, note: "Hold the pose")
        chat.queue(shot)
        chat.beginRefinement()
        XCTAssertFalse(chat.clearHistory())
        XCTAssertEqual(chat.saved.messages.count, 2)
        chat.endRefinement(reply: "Refinement cancelled.")

        var persisted: PreviewRefinementChat.Saved?
        chat.onSave = { persisted = $0 }
        XCTAssertTrue(chat.clearHistory())
        XCTAssertFalse(chat.canClearHistory)
        let decoded = try JSONDecoder().decode(PreviewRefinementChat.Saved.self, from: JSONEncoder().encode(XCTUnwrap(persisted)))
        let reopened = PreviewRefinementChat(saved: decoded)
        XCTAssertTrue(reopened.messages.isEmpty)
        XCTAssertEqual(reopened.draft, "Keep the framing")
        XCTAssertEqual(reopened.images, [attachment])
        XCTAssertEqual(reopened.shots, [shot])
    }

    @MainActor func testRefinementShowsEditingAndEnhancingAsToolCallsWithProgress() throws {
        let scenes = try XCTUnwrap(PreviewScenePlan(legacyBoard().source([:]))).scenes
        let chat = PreviewRefinementChat()
        let medium: StoryboardMedium = scenes[0].medium == .image ? .video : .image
        chat.queue(ShotRefinement(scene: scenes[0], medium: medium))
        chat.beginRefinement(scenes: scenes)
        XCTAssertEqual(chat.progress, 0)

        func calls() -> [AgentToolCall] { chat.liveReply?.toolCalls ?? [] }
        chat.beginDirectorReply()
        chat.apply(.textDelta("Inspecting the shot."))
        chat.apply(.toolCallStarted(id: "1", name: "mcp__edit_file"))
        XCTAssertTrue(chat.isRunningTool)
        chat.apply(.toolCallInput(id: "1", input: ["path": "video.tsx", "old_string": "a", "new_string": .string(String(repeating: "b", count: 50_000))]))
        chat.apply(.toolCallResult(id: "1", content: "Edited", isError: false))
        XCTAssertFalse(chat.isRunningTool)
        XCTAssertEqual(calls().first?.name, "Edit")
        XCTAssertEqual(calls().first?.input["file_path"]?.stringValue, "video.tsx")
        XCTAssertEqual(calls().first?.input["new_string"]?.stringValue?.count, 4_000, "The document keeps only the start of a large edit")

        chat.apply(.toolCallStarted(id: "2", name: "mcp__lyrics__set_scene_medium"))
        let edited = chat.progress
        XCTAssertGreaterThan(edited, 0)
        // The local engine can report progress before the agent's tool input event reaches the UI.
        let localProgress = LocalClipProgress(phase: .sampling(done: 5, total: 8), frames: 81)
        chat.updateConversion(of: scenes[0].id, percent: localProgress.clipPercent)
        chat.apply(.toolCallInput(id: "2", input: ["id": .string(scenes[0].id), "medium": .string(medium.rawValue)]))
        XCTAssertEqual(calls().last?.name, "Convert “\(scenes[0].title)” to \(medium.label.lowercased()) · 50%")
        XCTAssertGreaterThan(chat.progress, edited)
        chat.apply(.toolCallResult(id: "2", content: "Done", isError: false))
        chat.apply(.textDelta("Converted the shot."))
        chat.finishDirectorReply()

        chat.updateStep("check", name: "Final check")
        chat.finishSteps(result: "Broken import", isError: true)
        XCTAssertEqual(calls().last?.isError, true)
        let checked = chat.progress

        // A second turn can reuse the first turn's tool-call IDs.
        chat.beginDirectorReply()
        chat.apply(.toolCallStarted(id: "1", name: "check_video"))
        XCTAssertEqual(calls().last?.name, "Test render")
        XCTAssertEqual(calls().count, 4)
        chat.apply(.toolCallResult(id: "1", content: "OK", isError: false))
        XCTAssertGreaterThanOrEqual(chat.progress, checked, "Fixing a failed check does not move the bar back")
        chat.finishDirectorReply()

        chat.updateStep("enhance-a.mp4", name: "Enhance “A”", percent: 40)
        chat.advance(.enhancing, 0.2)
        XCTAssertEqual(calls().last?.name, "Enhance “A” · 40%")
        XCTAssertEqual(chat.progress, 0.76, accuracy: 0.001)
        chat.updateStep("enhance-b.mp4", name: "Enhance “B”")
        XCTAssertEqual(calls().filter { !$0.isComplete }.map(\.name), ["Enhance “B”"])

        chat.endRefinement(reply: "Converted the shot.", succeeded: true)
        let saved = try JSONDecoder().decode(PreviewRefinementChat.Saved.self, from: JSONEncoder().encode(chat.saved))
        let message = try XCTUnwrap(PreviewRefinementChat(saved: saved).messages.last?.content)
        XCTAssertEqual(message.toolCalls.map(\.name).suffix(3), ["Test render", "Enhance “A”", "Enhance “B”"])
        XCTAssertTrue(message.toolCalls.allSatisfy(\.isComplete))
        XCTAssertEqual(message.plainText, "Inspecting the shot.\n\nConverted the shot.")

        chat.draft = "Again"
        chat.beginRefinement()
        chat.updateStep("enhance-a.mp4", name: "Enhance “A”", percent: 10)
        chat.endRefinement(reply: "Refinement cancelled.")
        XCTAssertEqual(chat.messages.last?.content.toolCalls.map(\.isError), [true])
        XCTAssertEqual(chat.messages.last?.content.plainText, "Refinement cancelled.")
    }

    @MainActor func testRefinedPreviewAndChatReopenWithTheirStoryboardVersion() throws {
        let board = legacyBoard()
        let scenes = try XCTUnwrap(PreviewScenePlan(board.source([:]))).scenes
        let picture = try picture(width: 20, height: 10)
        let attachment = AgentAttachment(kind: .image(picture, mimeType: "image/png"))
        let chat = PreviewRefinementChat()
        chat.queue(ShotRefinement(scene: scenes[1], medium: .image, note: "Hold the pose", images: [attachment]))
        chat.draft = "Use warmer light"
        chat.beginRefinement()
        let interrupted = PreviewRefinementChat(saved: chat.saved)
        XCTAssertNil(interrupted.activeMessageID)
        XCTAssertTrue(interrupted.messages.isEmpty)
        XCTAssertEqual(interrupted.instruction, chat.instruction)

        chat.endRefinement(reply: "Updated the shot.", succeeded: true)
        chat.draft = "Soften the lighting"
        chat.images = [attachment]

        let original = LyricVideoScript(track: board.track, files: ["video.tsx": "original"], style: "Concert", agent: "Director",
                                        storyboardID: board.id, storyboardVersionID: board.versionID)
        var refined = LyricVideoScript(track: board.track, files: ["video.tsx": "refined"], assets: ["shot.jpg": picture],
                                       style: "Concert", agent: "Director")
        refined.follow(original, note: "Use warmer light")
        refined.refinementChat = chat.saved
        var laterBoard = board
        laterBoard.startVersion("Another storyboard version")
        let later = LyricVideoScript(track: board.track, files: ["video.tsx": "later"], style: "Concert", agent: "Director",
                                     storyboardID: laterBoard.id, storyboardVersionID: laterBoard.versionID)

        var song = Song()
        song.storyboards = [laterBoard]
        song.videoHistory = [later, refined, original]
        let box = DocumentBox()
        box.song = try MediaArchive.decode(Song.self, from: MediaArchive.encode(song))
        let binding = Binding(get: { box.song }, set: { box.song = $0 })
        let studio = StoryboardStudio(board: board, song: binding, title: "Concert", lines: [], duration: 12)

        let reopened = try XCTUnwrap(studio.savedVideo)
        XCTAssertEqual(reopened.id, refined.id)
        XCTAssertEqual(reopened.files, refined.files)
        XCTAssertEqual(reopened.assets, refined.assets)
        XCTAssertEqual(reopened.refinementChat, chat.saved)
        let reopenedChat = PreviewRefinementChat(saved: reopened.refinementChat)
        XCTAssertEqual(reopenedChat.draft, "Soften the lighting")
        XCTAssertEqual(reopenedChat.messages.map(\.content.plainText), ["Use warmer light", "Updated the shot."])
        XCTAssertEqual(reopenedChat.messages.first?.shots.first?.images, [attachment])
        XCTAssertNil(box.song.videoHistory.last?.refinementChat)
    }

    @MainActor func testVideoWorkspaceChangeMarksTheOwningDocument() {
        let document = NSDocument()
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let controller = NSWindowController(window: window)
        document.addWindowController(controller)
        defer {
            document.updateChangeCount(.changeCleared)
            document.removeWindowController(controller)
        }

        let workspace = LyricVideoWindow()
        workspace.documentWindow = window
        let box = DocumentBox()
        let binding = workspace.trackingDocumentChanges(to: Binding(get: { box.song }, set: { box.song = $0 }))
        let video = LyricVideoScript(track: "Original", files: ["video.tsx": "refined"], style: "Concert", agent: "Director")
        XCTAssertFalse(document.isDocumentEdited)
        binding.wrappedValue.videoHistory.insert(video, at: 0)

        XCTAssertEqual(box.song.videoHistory.first?.id, video.id)
        XCTAssertTrue(document.isDocumentEdited)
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

        let request = try FlowcyMediaRequest.video(board: board, shot: board.shots[0], model: "veo-3.1", provider: "google", account: "test", startsFromFrame: true)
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

    @MainActor func testPlayerRefinementSavesBothMediaChangesAndPreservesEarlierVersions() throws {
        let base = legacyBoard()
        var assets: [String: Data] = [:]
        try base.addClips(to: &assets)
        let original = LyricVideoScript(track: base.track, files: ["storyboard.ts": try base.source([:])],
                                        assets: assets, style: "Concert", agent: "Director", storyboardID: base.id)
        var latest = base
        latest.startVersion("Changed title")
        latest.shots[1].title = "Later edit"
        var song = Song()
        song.storyboards = [latest]
        song.videoHistory = [original]

        var plan = try XCTUnwrap(PreviewScenePlan(original.files?["storyboard.ts"]))
        var still = plan.shots[0]
        still.removeValue(forKey: "clip")
        still["layers"] = [["src": "still.jpg"]]
        plan = try XCTUnwrap(PreviewScenePlan(plan.replacing(0, with: still)))
        var motion = plan.shots[2]
        motion["clip"] = "converted.mp4"
        motion["movement"] = "Move toward the singer"
        assets["still.jpg"] = Data([21])
        assets["converted.mp4"] = Data([42])
        var refined = LyricVideoScript(track: base.track, files: ["storyboard.ts": try plan.replacing(2, with: motion)],
                                       assets: assets, style: "Concert", agent: "Director")
        try song.recordRefinement(&refined, of: original, note: "Swap two shots")

        let reopened = try MediaArchive.decode(Song.self, from: MediaArchive.encode(song))
        let board = try XCTUnwrap(reopened.storyboards.first)
        XCTAssertEqual(board.version, 3)
        XCTAssertEqual(board.versionID, refined.storyboardVersionID)
        XCTAssertEqual(board.versionNote, refined.note)
        XCTAssertEqual(board.shots.map(\.medium), [.image, .video, .video])
        XCTAssertEqual(board.currentTake(of: board.shots[0])?.data, assets["still.jpg"])
        XCTAssertEqual(board.currentTake(of: board.shots[2])?.data, assets["converted.mp4"])
        XCTAssertEqual(board.shots[2].movement, "Move toward the singer")
        XCTAssertTrue(board.hasCurrentClip(board.shots[2]))
        XCTAssertEqual(board.shots[1].title, base.shots[1].title)
        XCTAssertEqual(board.snapshot(latest.versionID)?.shots[1].title, "Later edit")
        XCTAssertEqual(board.snapshot(original.storyboardVersionID)?.shots.map(\.medium), [.video, .video, .image])
        XCTAssertEqual(reopened.videoFamilies.first?.map(\.id), [refined.id, original.id])
        XCTAssertEqual(reopened.videoHistory.last?.assets, original.assets)
    }

    @MainActor func testIdenticalRefinementStillCreatesVersionsAndMissingClipCommitsNeither() throws {
        let base = legacyBoard()
        var assets: [String: Data] = [:]
        try base.addClips(to: &assets)
        let original = LyricVideoScript(track: base.track, files: ["storyboard.ts": try base.source([:])],
                                        assets: assets, style: "Concert", agent: "Director", storyboardID: base.id)
        var song = Song()
        song.storyboards = [base]
        song.videoHistory = [original]
        var next = LyricVideoScript(track: base.track, files: original.files!, style: original.style, agent: original.agent)
        XCTAssertThrowsError(try song.recordRefinement(&next, of: original, note: "Missing media"))
        XCTAssertEqual(song.storyboards[0].version, 1)
        XCTAssertEqual(song.videoHistory.count, 1)
        next.assets = assets
        try song.recordRefinement(&next, of: original, note: "Refine")
        XCTAssertEqual(song.storyboards[0].version, 2)
        XCTAssertEqual(song.videoHistory.map(\.id), [next.id, original.id])
        XCTAssertNotEqual(next.storyboardVersionID, original.storyboardVersionID)

        let plain = LyricVideoScript(track: base.track, files: [:], style: "Plain", agent: "Director")
        var revised = LyricVideoScript(track: base.track, files: [:], style: "Plain", agent: "Director")
        song.videoHistory.append(plain)
        try song.recordRefinement(&revised, of: plain, note: "Refine lettering")
        XCTAssertEqual(song.videoFamilies.first?.map(\.id), [revised.id, plain.id])
        XCTAssertEqual(song.storyboards[0].version, 2)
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

    @MainActor func testRevisedStoryboardOffersToUpdateItsPreviousVideo() {
        let first = legacyBoard()
        var song = Song()
        song.storyboards = [first]
        XCTAssertNil(LyricVideoView.updatableVideo(for: first, in: song), "Without a video there is nothing to update")
        let video = LyricVideoScript(track: first.track, files: ["video.tsx": "lettering"], style: "First", agent: "Director",
                                     storyboardID: first.id, storyboardVersionID: first.versionID)
        song.videoHistory = [video]
        XCTAssertNil(LyricVideoView.updatableVideo(for: first, in: song), "The same version opens its own video")

        var revised = first
        revised.startVersion("Moved a cut")
        revised.shots[1].start += 1
        XCTAssertEqual(LyricVideoView.updatableVideo(for: revised, in: song)?.id, video.id)

        var pictureOnly = revised
        pictureOnly.track = VideoLyricMode.none.rawValue
        XCTAssertNil(LyricVideoView.updatableVideo(for: pictureOnly, in: song), "A video without lyrics has no lettering to keep")
        song.videoHistory = [LyricVideoScript(track: first.track, files: [:], style: "Empty", agent: "Director", storyboardID: first.id)]
        XCTAssertNil(LyricVideoView.updatableVideo(for: revised, in: song), "A video without lettering files cannot be updated")
    }

    @MainActor func testStoryboardUpdateCarriesForwardTheLatestPlayerEdit() throws {
        var base = legacyBoard()
        base.shots[2].layers = [.init(role: "background", prompt: "Stage")]
        let original = LyricVideoScript(track: base.track, files: ["video.tsx": "original"], style: "Concert",
                                        agent: "Director", storyboardID: base.id)
        var assets: [String: Data] = [
            "closeup.jpg": Data([1]),
            "caption.png": Data([2]),
            "mouth.jpg": Data([3])
        ]
        try base.addClips(to: &assets)
        let source = try base.source(["shot-2": [.init(file: "closeup.jpg", aspect: 16.0 / 9.0, edges: "")]])
        let staged = try XCTUnwrap(PreviewScenePlan(source))
        var still = staged.shots[2]
        still["layers"] = [["src": "closeup.jpg", "motion": "float"]]
        still["mouths"] = ["files": ["mouth.jpg"], "fps": 25, "start": 8, "track": "0"]
        var refined = LyricVideoScript(track: base.track, files: ["storyboard.ts": try staged.replacing(2, with: still),
                                                                "kit.tsx": "kit", "video.tsx": "player lettering"],
                                       assets: assets, style: "Concert", agent: "Director")
        var song = Song()
        song.storyboards = [base]
        song.videoHistory = [original]
        try song.recordRefinement(&refined, of: original, note: "Refine the close-up and lettering")

        let savedBoard = try XCTUnwrap(song.storyboards.first)
        var board = savedBoard
        board.startVersion("Rename a scene and replace a clip")
        board.shots[2].title = "New scene title"
        let replacementClip = Data([4])
        board.receive(replacementClip, medium: .video, at: 0)
        let latest = try XCTUnwrap(LyricVideoView.updatableVideo(for: board, in: song))
        XCTAssertEqual(latest.id, refined.id)
        XCTAssertEqual(LyricVideoView.lettering(from: latest, madeFrom: savedBoard, for: &board)?["video.tsx"], "player lettering")

        let previous = try XCTUnwrap(PreviewScenePlan(latest.files?["storyboard.ts"]))
        var mergedAssets = try XCTUnwrap(latest.assets)
        let retained = previous.reusableImages(from: savedBoard, in: board, assets: mergedAssets)
        XCTAssertEqual(retained, ["shot-2"])
        var generatedAssets: [String: Data] = [:]
        try board.addClips(to: &generatedAssets)
        let generated = try XCTUnwrap(PreviewScenePlan(board.source([:])))
        let updated = try XCTUnwrap(PreviewScenePlan(generated.retainingImages(retained, from: previous, assets: &mergedAssets,
                                                                              adding: generatedAssets)))
        XCTAssertEqual(updated.shots[2]["title"]?.stringValue, "New scene title")
        XCTAssertEqual(updated.shots[2]["layers"], still["layers"])
        XCTAssertEqual(updated.shots[2]["mouths"], still["mouths"])
        XCTAssertEqual(mergedAssets["closeup.jpg"], assets["closeup.jpg"])
        XCTAssertEqual(mergedAssets["caption.png"], assets["caption.png"])
        XCTAssertEqual(mergedAssets["mouth.jpg"], assets["mouth.jpg"])
        let clip = try XCTUnwrap(updated.shots[0]["clip"]?.stringValue)
        XCTAssertEqual(mergedAssets[clip], replacementClip)
        XCTAssertEqual(mergedAssets[VideoStoryboard.clipFilename(index: 0)], assets[VideoStoryboard.clipFilename(index: 0)])

        board.shots[2].picture = "A different shot"
        XCTAssertTrue(previous.reusableImages(from: savedBoard, in: board, assets: mergedAssets).isEmpty)
    }

    @MainActor func testPlayerRefinementCarriesSceneOrderAndMembershipBackToStoryboard() throws {
        let base = legacyBoard()
        let original = LyricVideoScript(track: base.track, files: [:], style: "Concert", agent: "Director", storyboardID: base.id)
        var staged = base
        staged.shots = [base.shots[1], .init(id: "new", start: 4, end: 8, title: "New shot"), base.shots[2]]
        staged.shots[0].end = 4
        staged.shots[0].start = 0
        staged.shots[0].clipKey = staged.clipKey(staged.shots[0])
        var assets: [String: Data] = [:]
        try staged.addClips(to: &assets)
        var refined = LyricVideoScript(track: base.track, files: ["storyboard.ts": try staged.source([:])],
                                       assets: assets, style: "Concert", agent: "Director")
        var song = Song()
        song.storyboards = [base]
        song.videoHistory = [original]
        try song.recordRefinement(&refined, of: original, note: "Reorder and replace a scene")
        let saved = try XCTUnwrap(song.storyboards.first)
        XCTAssertEqual(saved.shots.map(\.id), ["shot-1", "new", "shot-2"])
        XCTAssertEqual(saved.shots.map(\.start), [0, 4, 8])
        XCTAssertTrue(saved.hasCurrentClip(saved.shots[0]))
        XCTAssertEqual(saved.snapshot(original.storyboardVersionID)?.shots.map(\.id), base.shots.map(\.id))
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
