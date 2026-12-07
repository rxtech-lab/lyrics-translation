import Foundation
import SwiftUI
import XCTest
@testable import LyricStudio

final class StoryboardMusicTests: XCTestCase {
    @MainActor func testAutoTimingRecordingBecomesSavedVideoSoundtrack() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "StoryboardMusicTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? manager.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.appending(path: "Library")
        let store = StoryboardMusicStore(directory: directory, defaults: defaults)
        let first = root.appending(path: "My recording.wav")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: first)
        var song = Song()
        let timing = AutoTimingSheet(lines: [], trackName: "Original", sampleText: "", appleMusicDuration: 180,
                                    playback: .shared, musicID: Binding(get: { song.storyboardMusicID }, set: { song.storyboardMusicID = $0 }),
                                    musicStore: store) { _ in XCTFail("Choosing music should not apply timings") }
        timing.choose(first)
        let songID = try XCTUnwrap(song.storyboardMusicID)
        try manager.removeItem(at: first)

        let reopenedSong = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(song))
        let reopened = StoryboardMusicStore(directory: directory, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let restored = try XCTUnwrap(reopened.load(for: reopenedSong.storyboardMusicID))
        XCTAssertEqual(restored.name, "My recording.wav")
        XCTAssertTrue(restored.usesLocal)
        XCTAssertEqual(try Data(contentsOf: reopened.file(for: restored)), bytes)
        XCTAssertNil(reopened.load(for: Song().storyboardMusicID))
        XCTAssertNil(reopened.load(for: UUID()))

        try reopened.setUsesLocal(false, for: songID)
        XCTAssertEqual(store.load(for: songID)?.usesLocal, false)
        XCTAssertThrowsError(try store.importRecording(first, for: &song.storyboardMusicID))
        XCTAssertEqual(try Data(contentsOf: store.file(for: restored)), bytes)
        XCTAssertEqual(store.load(for: songID)?.name, restored.name)

        let second = root.appending(path: "New take.m4a")
        try bytes.write(to: second)
        let replacement = try store.importRecording(second, for: &song.storyboardMusicID)
        XCTAssertEqual(song.storyboardMusicID, songID)
        XCTAssertEqual(reopened.load(for: songID)?.name, second.lastPathComponent)
        XCTAssertEqual(reopened.load(for: songID)?.usesLocal, true)
        XCTAssertFalse(manager.fileExists(atPath: store.file(for: restored).path))
        try manager.removeItem(at: store.file(for: replacement))
        XCTAssertNil(reopened.load(for: songID))
    }
}
