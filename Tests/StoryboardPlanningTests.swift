import Foundation
import SwiftUI
import XCTest
import RxAgentSDK
@testable import LyricStudio

final class StoryboardPlanningTests: XCTestCase {
    @MainActor func testVideoWindowStaysWithItsDocument() async throws {
        final class DocumentBox { var song = Song() }
        let first = DocumentBox()
        let song = Binding(get: { first.song }, set: { first.song = $0 })
        let initialVideoUsers = LocalCacheActivity.shared.videoUsers
        let editor = LyricVideoWindow()
        let otherEditor = LyricVideoWindow()
        defer {
            editor.window?.close()
            otherEditor.window?.close()
        }

        editor.open(song: song, title: "", recoveringBoards: .constant([:]))
        let window = try XCTUnwrap(editor.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.isSheet)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.tabbingMode, .disallowed)
        let host = try XCTUnwrap(window.contentViewController as? NSHostingController<LyricVideoView>)
        editor.updateTitle("First Song")
        XCTAssertEqual(window.title, "Lyric Video — First Song")
        XCTAssertEqual(host.rootView.title, "First Song")
        host.rootView.song.lines = [LyricLine(original: "Window edit")]
        XCTAssertEqual(first.song.lines.first?.original, "Window edit")

        otherEditor.open(song: .constant(Song()), title: "Second Song", recoveringBoards: .constant([:]))
        XCTAssertFalse(otherEditor.window === window)
        await Task.yield()
        XCTAssertEqual(LocalCacheActivity.shared.videoUsers, initialVideoUsers + 2)
        editor.open(song: song, title: "First Song", recoveringBoards: .constant([:]))
        XCTAssertTrue(editor.window === window)
        host.rootView.onBusyChange(true)
        window.performClose(nil)
        XCTAssertTrue(editor.window === window)
        host.rootView.onBusyChange(false)
        window.performClose(nil)
        XCTAssertNil(editor.window)
        await Task.yield()
        XCTAssertEqual(LocalCacheActivity.shared.videoUsers, initialVideoUsers + 1)
        XCTAssertEqual(otherEditor.window?.isVisible, true)

        editor.open(song: song, title: "First Song", recoveringBoards: .constant([:]))
        XCTAssertNotNil(editor.window)
        XCTAssertFalse(editor.window === window)
    }

    @MainActor func testWorkspaceToolbarsAndCreateSheet() async throws {
        let video = LyricVideoWindow()
        let karaoke = KaraokeWindow()
        defer { video.window?.close(); karaoke.window?.close() }
        video.open(song: .constant(Song()), title: "Library Test", recoveringBoards: .constant([:]))
        let library = try XCTUnwrap(video.window)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(library.attachedSheet)
        let create = try XCTUnwrap(library.toolbar?.items.first { $0.label == "Create" }?.view)
        try click(create, in: library)
        try await Task.sleep(for: .milliseconds(500))
        let sheet = try XCTUnwrap(library.attachedSheet)
        XCTAssertTrue(sheet.isSheet)
        library.endSheet(sheet)
        karaoke.open(song: .constant(Song()), title: "Timing Test")
        let timing = try XCTUnwrap(karaoke.window)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(timing.isSheet)
        XCTAssertEqual(timing.titleVisibility, .hidden)
        XCTAssertTrue(timing.styleMask.contains(.resizable))
        XCTAssertNotNil(timing.toolbar)
        karaoke.open(song: .constant(Song()), title: "Timing Test")
        XCTAssertTrue(karaoke.window === timing)
        timing.performClose(nil)
        XCTAssertNil(karaoke.window)
        XCTAssertTrue(library.isVisible)
    }

    @MainActor func testLibraryRefreshesWhenLastItemIsDeletedWithoutAudio() async throws {
        struct DocumentHost: View {
            @State var song: Song
            let open: (Binding<Song>) -> Void
            var body: some View { Color.clear.onAppear { open($song) } }
        }
        var song = Song()
        song.lyricVideo = LyricVideoScript(track: "Original", files: [:], style: "Legacy", agent: "")
        let video = LyricVideoWindow()
        let owner = NSWindow(contentViewController: NSHostingController(rootView: DocumentHost(song: song) { binding in
            video.open(song: binding, title: "Delete Test", recoveringBoards: .constant([:]))
        }))
        owner.isReleasedWhenClosed = false
        owner.makeKeyAndOrderFront(nil)
        defer { video.window?.close(); owner.close() }

        let hasAudioButton = { video.window?.toolbar?.items.contains { $0.label == "Choose Audio…" } == true }
        for _ in 0..<30 where !hasAudioButton() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(hasAudioButton())
        let host = try XCTUnwrap(video.window?.contentViewController as? NSHostingController<LyricVideoView>)
        host.rootView.$song.wrappedValue.videoHistory.removeAll()
        for _ in 0..<30 where hasAudioButton() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(hasAudioButton(), "The library should show the empty state immediately after deletion.")
        XCTAssertNil(host.rootView.song.lyricVideo)
    }

    /// Deliver a click to this window without moving the system pointer.
    @MainActor private func click(_ view: NSView, at point: NSPoint? = nil, in window: NSWindow) throws {
        let location = view.convert(point ?? NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }

    @MainActor func testClickingASceneSeeksWithoutOpeningRefinement() async throws {
        let first = PreviewScene(VideoStoryboard.Shot(id: "a", start: 0, end: 8, title: "First scene"))
        let second = PreviewScene(VideoStoryboard.Shot(id: "b", start: 8, end: 16, title: "Second scene"))
        var selection: PreviewScene?
        var seek: Double?
        let root = PreviewShotStrip(session: MotionVideoPreviewSession(), scenes: [first, second],
                                    chat: PreviewRefinementChat(), selected: Binding(get: { selection }, set: { selection = $0 }), seek: { seek = $0 }) { _ in EmptyView() }
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 400, height: 52))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        let view = host.view
        try click(view, at: NSPoint(x: 150, y: view.bounds.midY), in: window)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(seek, second.start)
        XCTAssertNil(selection)
    }

    @MainActor func testRightClickOnAnotherPlayerSceneTargetsThatChip() async throws {
        let scenes = [
            PreviewScene(VideoStoryboard.Shot(id: "a", start: 0, end: 8, title: "First scene")),
            PreviewScene(VideoStoryboard.Shot(id: "b", start: 8, end: 16, title: "Second scene", userMedium: .video))
        ]
        var target: String?
        let root = PreviewShotStrip(session: MotionVideoPreviewSession(), scenes: scenes, chat: PreviewRefinementChat(),
                                    selected: .constant(nil), seek: { _ in XCTFail("Right-click should not seek.") }) { scene in
            StoryboardSceneMenu(scene: scene, scenes: scenes, canChange: true, canSplit: true, canLipSync: true) { action in
                if case .lipSync = action { target = scene.id }
            }
        }
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 400, height: 52))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        let menu = try contextualMenu(at: NSPoint(x: 150, y: host.view.bounds.midY), in: host.view, window: window)
        menu.update()
        let titles = Set(menu.items.map(\.title))
        for command in ["Scene Details…", "Copy “Scene 2”", "Lip Sync…", "Split Scene…", "Move…", "Change Duration…",
                        "Add Scene Before…", "Add Scene After…", "Remove Scene…"] {
            XCTAssertTrue(titles.contains(command), command)
        }
        let lipSync = menu.indexOfItem(withTitle: "Lip Sync…")
        if lipSync >= 0 { menu.performActionForItem(at: lipSync) }
        XCTAssertEqual(target, "b")
    }

    @MainActor private func contextualMenu(at point: NSPoint, in hostView: NSView, window: NSWindow) throws -> NSMenu {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: hostView.convert(point, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var responder = hostView.hitTest(point)
        var context: NSMenu?
        while let view = responder, context == nil {
            context = view.menu(for: event)
            responder = view.superview
        }
        return try XCTUnwrap(context)
    }

    @MainActor func testRightClickOnVideoCanvasUsesSceneAtPlayhead() async throws {
        let scene = PreviewScene(VideoStoryboard.Shot(id: "intro", start: 0, end: 4, title: "Opening"))
        var action: StoryboardStudio.SceneChange?
        let canvas = PlayerSceneCanvas(session: MotionVideoPreviewSession(), scenes: [scene], select: { _ in }) { target in
            StoryboardSceneMenu(scene: target, scenes: [scene], canChange: true, canSplit: true, canLipSync: false) { selected in
                if case .change(let change) = selected { action = change }
            }
        }
        let host = NSHostingController(rootView: canvas)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 640, height: 360))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let menu = try contextualMenu(at: NSPoint(x: host.view.bounds.midX, y: host.view.bounds.midY), in: host.view, window: window)
        menu.update()
        XCTAssertNil(menu.item(withTitle: "Lip Sync…"))
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Move…")).isEnabled)
        let retime = menu.indexOfItem(withTitle: "Change Duration…")
        XCTAssertGreaterThanOrEqual(retime, 0)
        if retime >= 0 { menu.performActionForItem(at: retime) }
        XCTAssertEqual(action, .duration("intro", seconds: 4))
    }

    @MainActor func testLyricSelectionInStoryboardAndVideo() throws {
        var song = Song()
        var line = LyricLine(original: "Home", translated: "Maison")
        line.originalTiming = [TimedWord(text: "Home", start: 1, end: 3)]
        song.lines = [line]
        let both = try XCTUnwrap(LyricVideoView.storyboardLines(song: song, mode: .both, duration: 4).first)
        XCTAssertEqual(both.text, "Home")
        XCTAssertEqual(both.subtitle, "Maison")
        for (mode, expected) in [(VideoLyricMode.original, "Home"), (.translation, "Maison")] {
            let row = try XCTUnwrap(LyricVideoView.timedLines(song: song, mode: mode, duration: 4).first)
            XCTAssertEqual(row["text"] as? String, expected)
            XCTAssertEqual(row["subtitle"] as? String, "")
            XCTAssertEqual(row["start"] as? Double, 1)
            let words = try XCTUnwrap(row["words"] as? [[String: Any]])
            XCTAssertEqual(words.first?["text"] as? String, expected)
        }
        song.lines[0].translationTiming = [TimedWord(text: "Maison", start: 1.5, end: 3.5)]
        let translated = try XCTUnwrap(LyricVideoView.storyboardLines(song: song, mode: .both, duration: 4).first)
        XCTAssertEqual(translated.text, "Maison")
        XCTAssertEqual(translated.subtitle, "Home")
        XCTAssertEqual(translated.start, 1.5)
        XCTAssertTrue(try LyricVideoView.timedLines(song: song, mode: .none, duration: 4).isEmpty)
        XCTAssertTrue(try LyricVideoView.storyboardLines(song: Song(), mode: .none, duration: 4).isEmpty)
    }

    @MainActor func testPreviewToolsRefreshLyricsFromTheLiveDocument() async throws {
        final class Document { var song = Song() }
        let document = Document()
        document.song.lines = [LyricLine(original: "Home", translated: "Maison",
                                         originalTiming: [TimedWord(text: "Home", start: 1, end: 3)])]
        let original = try LyricVideoView.songData(song: document.song, mode: .both, duration: 4, title: "Test", appleMusic: true, fps: 60)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = VideoWorkspace(root: folder, probeFrame: 0)
        defer {
            workspace.close()
            try? FileManager.default.removeItem(at: folder)
        }
        try workspace.restoreLocked()
        XCTAssertFalse(workspace.tools.contains { $0.name == "refresh_video_lyrics" || $0.name == "read_latest_lyrics" })
        workspace.previewLyrics = .init(document: { document.song }, mode: .both, checkFPS: 30, preview: original)
        let context = AgentToolContext(threadID: .init(), workingDirectory: folder)
        let read = try XCTUnwrap(workspace.tools.first { $0.name == "read_latest_lyrics" })
        let refresh = try XCTUnwrap(workspace.tools.first { $0.name == "refresh_video_lyrics" })

        document.song.lines[0] = LyricLine(original: "Here", translated: "Ici",
                                           originalTiming: [TimedWord(text: "Here", start: 2, end: 3)])
        document.song.lines += Array(repeating: LyricLine(original: "Untimed", translated: "Sans minutage"), count: 25)
        let page = await read.call(["start_line": 26], context: context)
        XCTAssertFalse(page.isError)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(page.content.utf8)) as? [String: Any])
        XCTAssertEqual(payload["total"] as? Int, 26)
        XCTAssertEqual((payload["lines"] as? [[String: Any]])?.first?["translation"] as? String, "Sans minutage")

        let sync = await refresh.call([:], context: context)
        XCTAssertFalse(sync.isError, sync.content)
        let file = workspace.src.appendingPathComponent("song.json")
        let checked = try Data(contentsOf: file)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: checked) as? [String: Any])
        let line = try XCTUnwrap((json["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(line["text"] as? String, "Here")
        XCTAssertEqual(line["subtitle"] as? String, "Ici")
        XCTAssertEqual(line["start"] as? Double, 2)
        XCTAssertEqual(json["frames"] as? Int, 120)
        let preview = try XCTUnwrap(workspace.previewLyrics?.preview)
        XCTAssertEqual(preview.json["frames"] as? Int, 240)
        XCTAssertEqual(preview.firstLyric, 2)
        XCTAssertEqual((preview.json["lines"] as? NSArray), json["lines"] as? NSArray)

        document.song.lines = []
        let failed = await refresh.call([:], context: context)
        XCTAssertTrue(failed.isError)
        XCTAssertEqual(try Data(contentsOf: file), checked)
        XCTAssertEqual(workspace.previewLyrics?.preview.firstLyric, 2)
        let checkFailure = await workspace.check()
        XCTAssertTrue(checkFailure?.contains("refresh_video_lyrics") == true)
    }

    private func edit(_ json: String) throws -> VideoStoryboard.Edit {
        try JSONDecoder().decode(VideoStoryboard.Edit.self, from: Data(json.utf8))
    }

    @MainActor func testDesignReviewGatesShotsAndSurvivesReopening() throws {
        final class DocumentBox { var song = Song() }
        let box = DocumentBox()
        func open(_ board: VideoStoryboard) -> StoryboardStudio {
            StoryboardStudio(board: board, song: Binding(get: { box.song }, set: { box.song = $0 }),
                             title: "Last Train", lines: [], duration: 8)
        }
        let draft: JSONValue = [
            "title": "Last Train", "concept": "A traveler returns home.",
            "palette": ["#000000", "#cc8800", "#ffffff"],
            "cast": [["name": "Ari", "look": "Silver hair, red scarf"]],
            "scenes": [["name": "Platform", "look": "Amber lamps over wet tile"]]
        ]
        let shots: JSONValue = ["shots": [["id": "arrival", "start": 0, "title": "Arrival", "action": "Ari steps down.",
            "picture": "A traveler stands beneath the station clock.", "cast": ["Ari"], "setting": "Platform"]]]
        let studio = open(VideoStoryboard(track: "Original", look: VideoLook(style: .typography)))
        studio.confirmDesigns()
        XCTAssertTrue(studio.apply(shots, replacing: true).isError)
        XCTAssertFalse(studio.proposeDesigns(draft).isError)
        XCTAssertTrue(studio.proposeDesigns(["scenes": []]).isError)
        XCTAssertTrue(studio.apply(shots, replacing: false).isError)
        let saved = try JSONEncoder().encode(XCTUnwrap(box.song.storyboards.first))
        let reopened = open(try JSONDecoder().decode(VideoStoryboard.self, from: saved))
        XCTAssertTrue(reopened.board.needsDesignReview)
        XCTAssertTrue(reopened.board.shots.isEmpty)
        XCTAssertTrue(reopened.board.report.contains("Amber lamps over wet tile"))

        let revised: JSONValue = [
            "title": "Last Train", "concept": "A traveler returns home.", "palette": ["#000000", "#cc8800", "#ffffff"],
            "cast": [["name": "Ari", "look": "Silver hair, blue scarf"]],
            "scenes": [["name": "Platform", "look": "Cool light on wet tile"]]
        ]
        XCTAssertFalse(studio.proposeDesigns(revised).isError)
        reopened.confirmDesigns()
        XCTAssertTrue(reopened.board.needsDesignReview, "A stale review must show the revised designs before confirming.")
        reopened.confirmDesigns()
        let confirmed = open(try XCTUnwrap(box.song.storyboards.first))
        XCTAssertFalse(confirmed.board.needsDesignReview)
        XCTAssertTrue(confirmed.board.shots.isEmpty)
        XCTAssertTrue(confirmed.proposeDesigns(draft).isError)
        XCTAssertTrue(confirmed.apply(["cast": [], "shots": shots["shots"]!], replacing: true).isError)
        XCTAssertFalse(confirmed.apply(shots, replacing: true).isError)
        XCTAssertTrue(confirmed.apply(["shots": [["id": "arrival", "setting": "Beach"]]], replacing: false).isError)
        let board = try XCTUnwrap(box.song.storyboards.first)
        let shot = try XCTUnwrap(board.shots.first)
        XCTAssertEqual(shot.setting, "Platform")
        for prompt in [board.framePrompt(shot), board.clipGenerationPrompt(shot)] {
            XCTAssertTrue(prompt.contains("blue scarf"))
            XCTAssertTrue(prompt.contains("Cool light on wet tile"))
        }
    }

    @MainActor func testEditingADesignAfterPlanningStartsANewVersion() throws {
        final class DocumentBox { var song = Song() }
        let box = DocumentBox()
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .typography))
        board.title = "Last Train"
        board.cast = [.init(name: "Ari", look: "Silver hair, red scarf"), .init(name: "Bo", look: "Green coat")]
        board.sceneDesigns = [.init(name: "Platform", look: "Amber lamps over wet tile")]
        board.designsConfirmed = true
        var shot = VideoStoryboard.Shot(id: "arrival", start: 0, end: 8, title: "Arrival")
        shot.picture = "A traveler stands beneath the station clock."
        shot.cast = ["Ari"]
        shot.setting = "Platform"
        board.shots = [shot]
        let studio = StoryboardStudio(board: board, song: Binding(get: { box.song }, set: { box.song = $0 }),
                                      title: "Last Train", lines: [], duration: 8)

        XCTAssertEqual(board.shots(using: .character, named: "Ari").map(\.id), ["arrival"])
        XCTAssertNil(studio.reviseDesign(.character, named: "Ari", name: "Bo", look: "Anything"))
        XCTAssertNotNil(studio.error, "Names stay distinct")
        studio.error = nil
        XCTAssertNil(studio.reviseDesign(.character, named: "Ari", name: "Ari", look: "  "))
        studio.error = nil
        XCTAssertNil(studio.reviseDesign(.character, named: "Ari", name: "Ari", look: "Silver hair, red scarf"), "No change, no version")
        XCTAssertEqual(studio.board.version, 1)

        XCTAssertEqual(studio.reviseDesign(.character, named: "Ari", name: "Aria", look: "Silver hair, blue scarf"), 2)
        XCTAssertEqual(studio.board.shots.first?.cast, ["Aria"])
        XCTAssertTrue(studio.board.framePrompt(studio.board.shots[0]).contains("blue scarf"))
        XCTAssertEqual(studio.board.pastVersions.first?.cast.first?.look, "Silver hair, red scarf")

        XCTAssertEqual(studio.reviseDesign(.scene, named: "Platform", name: "Night Platform", look: "Cool light on wet tile"), 3)
        XCTAssertEqual(studio.board.shots.first?.setting, "Night Platform")
        XCTAssertTrue(studio.board.framePrompt(studio.board.shots[0]).contains("Cool light on wet tile"))
        XCTAssertEqual(box.song.storyboards.first?.version, 3)
        XCTAssertEqual(box.song.storyboards.first?.pastVersions.map(\.version), [2, 1])
    }

    func testExportedCharactersKeepTheirSheetsInAnotherSong() throws {
        var first = VideoStoryboard(track: "Original", look: VideoLook(style: .anime))
        first.palette = ["#000000", "#cc8800", "#ffffff"]
        first.cast = [.init(name: "Ari", look: "Silver hair, red scarf")]
        first.cast[0].portrait = Data([1, 2, 3])
        first.cast[0].portraitKey = first.portraitKey(first.cast[0])
        first.cast[0].detailSheet = Data([4, 5])
        first.cast[0].detailSheetKey = first.portraitKey(first.cast[0], details: true)

        let file = try CharacterDesignFile(data: CharacterDesignFile(first.cast, from: first).encoded())
        XCTAssertEqual(file.characters.first?.style, "anime")
        XCTAssertThrowsError(try CharacterDesignFile(data: Data(#"{"characters":[]}"#.utf8)))

        // A different song with a different palette and story still uses the same drawings.
        var next = VideoStoryboard(track: "Original", look: VideoLook(theme: .kpop, style: .anime), direction: "A rooftop at dawn")
        next.cast = CharacterDesignFile.merge(file.cast, into: [.init(name: "ari", look: "Old")])
        XCTAssertEqual(next.cast.count, 1, "A same-named character is replaced")
        let proposal = try JSONDecoder().decode(VideoStoryboard.DesignProposal.self, from: Data("""
        {"title":"Dawn","concept":"Two friends meet again.","palette":["#112233","#445566","#778899"],
         "cast":[{"name":"Ari","look":"Short black hair"},{"name":"Mio","look":"Green coat"}],
         "scenes":[{"name":"Rooftop","look":"Pink sky"}]}
        """.utf8))
        try next.reviseDesigns(proposal)
        XCTAssertEqual(next.cast.map(\.name), ["Ari", "Mio"])
        XCTAssertEqual(next.cast[0].look, "Silver hair, red scarf", "The director cannot redesign an imported character")
        XCTAssertEqual(next.currentPortrait(next.cast[0]), Data([1, 2, 3]))
        XCTAssertEqual(next.currentDetails(next.cast[0]), Data([4, 5]))
        var shot = VideoStoryboard.Shot(id: "a", start: 0, end: 4, title: "A")
        shot.cast = ["Ari"]
        XCTAssertEqual(next.characterReferences(for: shot), [Data([1, 2, 3]), Data([4, 5])])

        var realistic = next
        realistic.look = VideoLook(style: .realistic)
        XCTAssertNil(realistic.currentPortrait(realistic.cast[0]), "Sheets in another style are redrawn")
        try next.reviseDesign(.character, named: "Ari", name: "Ari", look: "Silver hair, blue scarf")
        XCTAssertNil(next.currentPortrait(next.cast[0]), "A changed description needs new sheets")
    }

    @MainActor func testCharacterSheetsAndTextOnlyClipFollowTheSelectedLook() throws {
        var board = VideoStoryboard(track: "Original", look: VideoLook(theme: .jpop, style: .anime), direction: "Cold blue light")
        board.imageModel = StoryboardImageModel(provider: .codex)
        board.cast = [.init(name: "Rei", look: "Two silver hairpins")]
        var shot = VideoStoryboard.Shot(id: "intro", start: 0, end: 4, action: "Rei turns.", cast: ["Rei"])
        shot.picture = "Rei stands beneath a lamp."
        let details = StoryboardStudio.DesignReference.character("Rei", details: true)
        XCTAssertNil(details.request(in: board))
        let turnaround = try XCTUnwrap(StoryboardStudio.DesignReference.character("Rei", details: false).request(in: board))
        XCTAssertTrue(turnaround.prompt.contains("front, three-quarter, side and back"))
        XCTAssertTrue(turnaround.prompt.contains("3D character model"))
        board.cast[0].portrait = Data([1, 2])
        board.cast[0].portraitKey = turnaround.key
        let detail = try XCTUnwrap(details.request(in: board))
        XCTAssertTrue(detail.prompt.contains("Expression and detail sheet"))
        XCTAssertEqual(detail.reference, board.cast[0].portrait)
        XCTAssertNotEqual(detail.key, turnaround.key)
        let request = try FlowcyMediaRequest.video(board: board, shot: shot, model: "veo-3", provider: "google", account: "fixture")
        XCTAssertNil(request.frame)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let prompt = try XCTUnwrap(json["prompt"] as? String)
        for instruction in [VideoStyle.anime.medium, "J-pop", "Cold blue light", "Two silver hairpins", shot.picture, shot.action] {
            XCTAssertTrue(prompt.contains(instruction))
        }
        board.look.style = .painted
        XCTAssertNil(details.request(in: board))
        XCTAssertTrue(board.characterReferences(for: shot).isEmpty)
        XCTAssertTrue(board.clipGenerationPrompt(shot).contains(VideoStyle.painted.medium))
    }

    @MainActor func testRefinementUsesTheSelectedCharacterSheet() throws {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .anime))
        board.imageModel = StoryboardImageModel(provider: .codex)
        board.cast = [.init(name: "Rei", look: "Two silver hairpins")]
        let turnaround = StoryboardStudio.DesignReference.character("Rei", details: false)
        let details = StoryboardStudio.DesignReference.character("Rei", details: true)
        let shot = VideoStoryboard.Shot(id: "intro", start: 0, end: 4, cast: ["Rei"])

        let initial = try XCTUnwrap(turnaround.request(in: board, instructions: "  Use a navy jacket.\n"))
        XCTAssertNil(initial.reference)
        XCTAssertEqual(initial.instructions, "Use a navy jacket.")
        XCTAssertTrue(initial.prompt.contains("Use a navy jacket."))
        XCTAssertNil(details.request(in: board, instructions: "Emphasize the eyes."))
        XCTAssertNil(turnaround.request(in: board, instructions: " \n "))

        board.cast[0].portrait = Data([1])
        board.cast[0].portraitKey = board.portraitKey(board.cast[0])
        let originalFrameKey = board.frameKey(shot)
        XCTAssertEqual(turnaround.request(in: board, instructions: initial.instructions)?.reference, Data([1]))
        board.cast[0].turnaroundInstructions = initial.instructions
        board.cast[0].portraitKey = initial.key
        XCTAssertNotEqual(originalFrameKey, board.frameKey(shot))

        let firstDetail = try XCTUnwrap(details.request(in: board, instructions: "Emphasize the eyes."))
        XCTAssertEqual(firstDetail.reference, Data([1]))
        board.cast[0].detailInstructions = firstDetail.instructions
        board.cast[0].detailSheet = Data([2])
        board.cast[0].detailSheetKey = firstDetail.key
        let reopened = try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(board))
        let revisedDetail = try XCTUnwrap(details.request(in: reopened, instructions: "Add a singing expression."))
        XCTAssertEqual(revisedDetail.reference, Data([2]))
        XCTAssertTrue(revisedDetail.prompt.contains("Add a singing expression."))
        XCTAssertNotEqual(revisedDetail.key, firstDetail.key)
        XCTAssertEqual(reopened.currentDetails(reopened.cast[0]), Data([2]))
        XCTAssertEqual(turnaround.request(in: reopened)?.key, initial.key)
    }

    @MainActor func testRefineSceneReplacesOnlyItsReferenceAfterSuccess() async throws {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .anime))
        board.imageModel = StoryboardImageModel(provider: .codex)
        var bridge = VideoStoryboard.SceneDesign(name: "Bridge", look: "Morning light", reference: Data([1]))
        bridge.referenceKey = board.sceneDesignKey(bridge)
        var platform = VideoStoryboard.SceneDesign(name: "Platform", look: "Wet tiles", reference: Data([2]))
        platform.referenceKey = board.sceneDesignKey(platform)
        board.sceneDesigns = [bridge, platform]
        let shot = VideoStoryboard.Shot(id: "intro", start: 0, setting: bridge.name)
        let target = StoryboardStudio.DesignReference.scene(bridge.name)
        XCTAssertNil(target.request(in: board, instructions: "  \n"))

        var song = Song()
        song.storyboards = [board]
        let studio = StoryboardStudio(board: board, song: Binding(get: { song }, set: { song = $0 }),
                                      title: "Journey", lines: [], duration: 8)
        studio.generateReference(target, instructions: "Add fog") { _ in throw ArtworkError("Try again") }
        await studio.waitForMedia()
        XCTAssertEqual(studio.board.sceneDesigns, [bridge, platform])
        studio.error = nil
        studio.generateReference(target, instructions: " Add fog ") { request in
            XCTAssertEqual(request.name, bridge.name)
            XCTAssertEqual(request.reference, bridge.reference)
            XCTAssertTrue(request.prompt.contains("Morning light"))
            XCTAssertTrue(request.prompt.contains("Add fog"))
            XCTAssertEqual(studio.board.sceneDesigns, [bridge, platform])
            return Data([3])
        }
        await studio.waitForMedia()
        XCTAssertNil(studio.error)
        let saved = try XCTUnwrap(song.storyboards.first)
        let reopened = try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(saved))
        let result = try XCTUnwrap(reopened.sceneDesigns?.first)
        XCTAssertEqual(result.referenceInstructions, "Add fog")
        XCTAssertEqual(reopened.currentSceneReference(result), Data([3]))
        XCTAssertEqual(reopened.sceneDesigns?.last, platform)
        XCTAssertNotEqual(reopened.frameKey(shot), board.frameKey(shot))
        XCTAssertTrue(studio.missingReferenceGroups.isEmpty)
    }

    @MainActor func testGenerateAllReferencesPreservesCurrentArtAndRetriesFailedDesigns() async throws {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .anime))
        board.imageGeneration = .init(parallelWorkers: 2)
        board.cast = [.init(name: "Rei", look: "Hairpins"), .init(name: "Ari", look: "Scarf")]
        board.cast[1].portraitKey = board.portraitKey(board.cast[1])
        board.cast[1].portrait = Data([42])
        board.sceneDesigns = [.init(name: "Station", look: "Wet tile", reference: Data([0]), referenceKey: "outdated")]
        var song = Song()
        song.storyboards = [board]
        let studio = StoryboardStudio(board: board, song: Binding(get: { song }, set: { song = $0 }),
                                      title: "Journey", lines: [], duration: 8)
        var calls = [String]()
        var active = 0
        studio.generateAllReferences { request in
            calls.append(request.name)
            active += 1
            defer { active -= 1 }
            XCTAssertLessThanOrEqual(active, 2)
            try await Task.sleep(for: .milliseconds(5))
            switch request.name {
            case "Rei": throw ArtworkError("Turnaround failed")
            case "Ari": XCTAssertEqual(request.reference, Data([42]))
            default: XCTAssertEqual(request.name, "Station")
            }
            return Data([1])
        }
        await studio.waitForMedia()
        XCTAssertEqual(calls.sorted(), ["Ari", "Rei", "Station"])
        XCTAssertTrue(studio.error?.contains("Rei") == true)
        XCTAssertEqual(song.storyboards.first?.sceneDesigns?.first?.reference, Data([1]))
        XCTAssertEqual(studio.board.cast[1].portrait, Data([42]))
        XCTAssertEqual(studio.missingReferenceGroups, [[.character("Rei", details: false), .character("Rei", details: true)]])

        var inputs = [Data?]()
        studio.generateAllReferences { request in
            inputs.append(request.reference)
            return Data([UInt8(inputs.count)])
        }
        await studio.waitForMedia()
        XCTAssertEqual(inputs, [nil, Data([1])])
        XCTAssertTrue(studio.missingReferenceGroups.isEmpty)
        XCTAssertEqual(song.storyboards.first?.cast.first?.detailSheet, Data([2]))
        studio.generateAllReferences { _ in XCTFail("All references are current"); return Data() }
        XCTAssertFalse(studio.isDrawing)
    }

    @MainActor func testStoppingReferenceBatchKeepsCompletedImages() async {
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .anime))
        board.imageGeneration = .init(parallelWorkers: 1)
        board.sceneDesigns = ["Dawn", "Noon", "Dusk"].map { .init(name: $0, look: "Lake") }
        var song = Song()
        song.storyboards = [board]
        let studio = StoryboardStudio(board: board, song: Binding(get: { song }, set: { song = $0 }),
                                      title: "Day", lines: [], duration: 8)
        var calls = [String]()
        studio.generateAllReferences { request in
            calls.append(request.name)
            if request.name == "Noon" { studio.stopDrawing() }
            return Data([1])
        }
        await studio.waitForMedia()
        XCTAssertEqual(calls, ["Dawn", "Noon"])
        XCTAssertEqual(studio.missingReferenceGroups, [[.scene("Noon")], [.scene("Dusk")]])
        XCTAssertNil(studio.error)
        XCTAssertNil(studio.referenceProgress)
    }

    func testDesignProposalCanDescribeAnUninhabitedScene() throws {
        var board = VideoStoryboard(track: "Original", look: VideoLook())
        var proposal = VideoStoryboard.DesignProposal(title: "Dawn", concept: "Light reaches the valley.",
            palette: ["#000000", "#887777", "#ffffff"], cast: [], scenes: [.init(name: "Valley", look: "Misty slopes")])
        try board.reviseDesigns(proposal)
        XCTAssertTrue(board.cast.isEmpty)
        proposal.scenes.append(.init(name: " valley ", look: "Another location"))
        XCTAssertThrowsError(try board.reviseDesigns(proposal))
        proposal.scenes.removeAll()
        XCTAssertThrowsError(try board.reviseDesigns(proposal))
        XCTAssertEqual(board.sceneDesigns?.map(\.name), ["Valley"])
    }

    @MainActor func testReviewAndPlannerEditsPersistWithoutGeneration() throws {
        let planJSON = #"""
            {"title":"Concert","concept":"The singer arrives.","palette":["#111111","#cccccc","#ffffff"],
             "shots":[
             {"id":"intro","start":0,"title":"Backstage","action":"The singer waits.","picture":"An amber light falls on the singer backstage.","camera":"push-in","medium":"image"},
             {"id":"chorus","start":4,"title":"Chorus","action":"The curtain lifts.","picture":"A portrait of the singer under a violet spotlight.","camera":"pan-right","medium":"video","movement":"The singer walks to the microphone."}]}
            """#
        let plan = try edit(planJSON)
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .typography))
        board = try board.applying(plan, replacingShots: true, duration: 10)
        XCTAssertTrue(board.imageShots.count == 2 && board.clipCount == 0)
        board.planningMode = .suggestVideo
        board = try board.applying(plan, replacingShots: true, duration: 10)
        XCTAssertTrue(board.imageShots.count == 1 && board.clipCount == 1)
        let originalFrame = Data([1, 2, 3])
        board.shots[1].frame = originalFrame
        let movement = board.shots[1].movement
        let timingJSON = #"{"shots":[{"id":"chorus","start":5,"medium":"video","camera":"wrong","layers":[]}]}"#
        let timing = try edit(timingJSON)
        final class DocumentBox { var song = Song() }
        let box = DocumentBox()
        let studio = StoryboardStudio(board: board, song: Binding(get: { box.song }, set: { box.song = $0 }), title: "Concert", lines: [], duration: 10)
        studio.chooseMedium(.image, for: "chorus")
        let incremental = studio.apply(try JSONDecoder().decode(JSONValue.self, from: Data(timingJSON.utf8)), replacing: false)
        XCTAssertFalse(incremental.isError, incremental.content)
        XCTAssertEqual(studio.board.shots[1].start, 5)
        XCTAssertEqual(studio.board.shots[1].medium, .image)
        XCTAssertEqual(studio.board.shots[1].camera, "pan-right")
        let rewritten = studio.apply(try JSONDecoder().decode(JSONValue.self, from: Data(planJSON.utf8)), replacing: true)
        XCTAssertFalse(rewritten.isError, rewritten.content)
        board = try XCTUnwrap(box.song.storyboards.first)
        XCTAssertTrue(board.shots[1].start == 4 && board.shots[1].medium == .image && board.shots[1].mediumLocked)
        XCTAssertTrue(board.imageShots.count == 2 && board.clipCount == 0 && board.problems.isEmpty)
        XCTAssertTrue(rewritten.content.contains(board.report))
        XCTAssertFalse(studio.isDrawing)
        XCTAssertTrue(try FlowcyMediaJournal(boardID: board.id).records().isEmpty)
        let report = String(board.report.split(separator: "\n")[1])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any])
        let shot = try XCTUnwrap((json["shots"] as? [[String: Any]])?.last)
        XCTAssertTrue(shot["id"] as? String == "chorus" && shot["medium"] as? String == "image" && shot["mediumLocked"] as? Bool == true)
        XCTAssertEqual(shot["scene"] as? Int, board.shots.count)
        XCTAssertEqual(board.sceneNumber(of: "chorus"), board.shots.count)
        XCTAssertEqual(studio.summary(of: .duration("chorus", seconds: 6)), "Make Scene \(board.shots.count) “\(board.shots[board.shots.count - 1].title)” last 6.0 s")
        XCTAssertEqual(studio.summary(of: .move(board.shots[0].id, to: "chorus")), "Move Scene 1 “\(board.shots[0].title)” after Scene \(board.shots.count) “\(board.shots[board.shots.count - 1].title)”")
        XCTAssertEqual(studio.summary(of: .remove("chorus")), "Remove Scene \(board.shots.count) “\(board.shots[board.shots.count - 1].title)”")
        let saved = try JSONEncoder().encode(board)
        board = try JSONDecoder().decode(VideoStoryboard.self, from: saved)
        XCTAssertTrue(board.shots[1].mediumLocked && board.shots[1].frame == originalFrame)
        board.shots[1].userMedium = .video
        XCTAssertTrue(board.shots[1].movement == movement && board.clipCount == 1 && board.problems.isEmpty)
        let revision = board.mediaRevision(board.shots[1])
        board.shots[1].start += 1
        XCTAssertTrue(board.mediaRevision(board.shots[1]) != revision)
        board.shots[1].camera = "unused"
        XCTAssertTrue(!board.problems.contains { $0.contains("camera") })
        board.shots[1].userMedium = .image
        XCTAssertTrue(board.problems.contains { $0.contains("camera") })

        // Full rewrites for video often omit layers. A conflicting proposal must retain
        // the actual still staging so the compatible edit can still be saved.
        var artwork = try JSONDecoder().decode(VideoStoryboard.self, from: saved)
        artwork.look = VideoLook(style: .realistic)
        for i in artwork.shots.indices {
            artwork.shots[i].effects = ["dust"]
            artwork.shots[i].layers = ["background", "subject", "foreground"].map {
                .init(role: $0, prompt: "A carefully drawn \($0) in scene \(i)")
            }
        }
        XCTAssertTrue(artwork.problems.isEmpty)
        artwork = try artwork.applying(timing, replacingShots: false, duration: 10)
        XCTAssertTrue(artwork.shots[1].layers.count == 3 && artwork.shots[1].start == 5)
        artwork.shots[1].userMedium = nil
        artwork = try artwork.applying(timing, replacingShots: false, duration: 10)
        XCTAssertTrue(artwork.shots[1].medium == .video && artwork.shots[1].layers.isEmpty && artwork.problems.isEmpty)
        artwork.shots[1].userMedium = .image
        XCTAssertTrue(artwork.problems.contains { $0.contains("background layer") })

        var legacy = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
        legacy.removeValue(forKey: "planningMode")
        var legacyShots = legacy["shots"] as! [[String: Any]]
        for i in legacyShots.indices {
            for field in ["proposedMedium", "userMedium", "movementPrompt"] {
                legacyShots[i].removeValue(forKey: field)
            }
        }
        legacy["shots"] = legacyShots
        let old = try JSONDecoder().decode(VideoStoryboard.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(old.planningMode == .imagesOnly && old.imageShots.count == 2 && old.shots[1].frame == originalFrame)
    }
}
