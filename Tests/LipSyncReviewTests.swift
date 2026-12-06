import AppKit
import SwiftUI
import XCTest
@testable import LyricStudio

/// Shows the lip sync sheet and a synced scene in windows for visual review, after a real on-device run.
/// Runs only when /tmp/lipsync-demo/capture exists and the models are installed.
final class LipSyncReviewTests: XCTestCase {
    private final class DocumentBox { var song = Song() }

    @MainActor func testShowLipSyncForReview() async throws {
        let demo = URL(fileURLWithPath: "/tmp/lipsync-demo")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: demo.appending(path: "capture").path), "Visual review only")
        try XCTSkipUnless(LipSyncModelStore.installed(), "Models not installed")
        let clip = try Data(contentsOf: URL(fileURLWithPath: "/tmp/musetalk-ref/sample_clip.mp4"))
        let speech = URL(fileURLWithPath: "/tmp/musetalk-ref/repo/data/audio/eng.wav")

        let box = DocumentBox()
        var line = LyricLine(original: "Look around, look around at how lucky we are")
        line.originalTiming = [TimedWord(text: "Look", space: true, start: 0.6, end: 1.4), TimedWord(text: "around", start: 1.5, end: 3.6)]
        box.song.lines = [line]
        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .realistic))
        board.title = "The Schuyler Sisters"
        var shot = VideoStoryboard.Shot(id: "angelica", start: 0, end: 4, title: "Angelica sings")
        shot.picture = "Angelica on a red stage"
        shot.movement = "She sings to the camera"
        shot.action = "Angelica sings the opening line."
        shot.userMedium = .video
        board.shots = [shot]
        board.receive(try Data(contentsOf: demo.appending(path: "frame.png")), medium: .image, at: 0)
        board.receive(clip, medium: .video, at: 0, sourceTake: board.shots[0].frameTakeID)
        box.song.storyboards = [board]
        let studio = StoryboardStudio(board: board, song: Binding(get: { box.song }, set: { box.song = $0 }), title: "Demo",
                                      lines: [], duration: 30)
        XCTAssertEqual(studio.sungRanges(from: 0, to: 4), [0.6 ... 3.6])

        func show<V: View>(_ title: String, _ view: V, size: NSSize) -> NSWindow {
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = title
            window.setContentSize(size)
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            return window
        }
        let appleMusic = show("Lip Sync Review · Apple Music", LipSyncSheet(studio: studio, shotID: shot.id, musicFile: nil, musicName: nil, importMusic: { _ in }),
                              size: NSSize(width: 620, height: 820))
        let local = show("Lip Sync Review · Local", LipSyncSheet(studio: studio, shotID: shot.id, musicFile: speech, musicName: "The Schuyler Sisters.m4a", importMusic: { _ in }),
                         size: NSSize(width: 620, height: 820))
        defer { appleMusic.close(); local.close() }

        let source = try XCTUnwrap(studio.lipSyncSource(for: shot.id))
        let synced = try await LipSyncEngine.run(LipSyncJob(clip: clip, audio: speech, start: 0, sung: studio.sungRanges(from: 0, to: 4))) { _, _ in }
        try studio.useLipSync(synced, shotID: shot.id, source: source.id)
        XCTAssertEqual(studio.board.currentTake(of: studio.board.shots[0])?.lipSyncedFrom, source.id)
        XCTAssertTrue(studio.board.hasCurrentClip(studio.board.shots[0]))
        XCTAssertEqual(box.song.storyboards.first?.shots.first?.clip, synced, "The document keeps the synced clip.")
        try synced.write(to: demo.appending(path: "synced-in-app.mp4"))

        let storyboard = show("Lip Sync Review · Storyboard",
                              StoryboardView(studio: studio, director: .constant(AgentSetting(id: "Video director")), musicFile: speech,
                                             musicName: "The Schuyler Sisters.m4a", openStoryboardSettings: {}),
                              size: NSSize(width: 1100, height: 700))
        defer { storyboard.close() }
        let comparison = show("Review Lip Sync", NavigationStack {
            LipSyncReview(original: source.data, synced: synced, soundtrack: speech, start: shot.start,
                          end: shot.end, discard: {}, apply: {})
        }, size: NSSize(width: 840, height: 640))
        let settings = show("Lip Sync Models", LipSyncModelSettings(models: .shared), size: NSSize(width: 500, height: 480))
        defer { comparison.close(); settings.close() }
        print("Lip sync review windows: comparison=\(comparison.windowNumber) settings=\(settings.windowNumber)")
        try await Task.sleep(for: .seconds(Double(ProcessInfo.processInfo.environment["LIPSYNC_REVIEW_SECONDS"] ?? "75") ?? 75))
    }
}
