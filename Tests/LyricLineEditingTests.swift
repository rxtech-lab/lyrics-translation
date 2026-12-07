import XCTest
@testable import LyricStudio

final class LyricLineEditingTests: XCTestCase {
    func testInsertBeforeFirstAndAfterLastPreservesLinksAndTiming() throws {
        let timing = [TimedWord(text: "First", start: 1, end: 2)]
        let first = LyricLine(original: "First", speaker: "Singer", section: "Verse",
                              rhymes: [Rhyme(words: "first / last", sound: "st", relatedLines: [2])],
                              originalTiming: timing, translationTiming: timing)
        let last = LyricLine(original: "Last")
        var song = Song(lines: [first, last])
        let before = try XCTUnwrap(song.insertLine("Intro", translation: "Opening", speaker: "Singer", relativeTo: first.id, after: false))
        let after = try XCTUnwrap(song.insertLine("Outro", translation: "", speaker: nil, relativeTo: last.id, after: true))
        XCTAssertEqual(song.lines.map(\.id), [before, first.id, last.id, after])
        XCTAssertEqual(song.lines[0].section, "Verse")
        XCTAssertEqual(song.lines[0].translated, "Opening")
        XCTAssertNil(song.lines[0].originalTiming)
        XCTAssertNil(song.lines[0].translationTiming)
        XCTAssertEqual(song.lines[1].rhymes.first?.relatedLines, [3])
        XCTAssertEqual(song.lines[1].originalTiming, timing)
        XCTAssertEqual(song.lines[1].translationTiming, timing)
        XCTAssertEqual(song.versions.first?.lines, [first, last])
        XCTAssertNil(song.insertLine("Missing", translation: "", speaker: nil, relativeTo: UUID(), after: true))
        XCTAssertEqual(song.versions.count, 2)
    }

    func testImportedSpeakersCanBeReassignedRenamedRemovedAndReopened() throws {
        let first = LyricLine(original: "First", speaker: "Washington")
        let second = LyricLine(original: "Second", speaker: "Washington & Company")
        var song = try MediaArchive.decode(Song.self, from: MediaArchive.encode(Song(lines: [first, second])))
        XCTAssertNil(song.speakerNames)
        XCTAssertEqual(Set(song.speakers), ["Washington", "Washington & Company"])
        XCTAssertTrue(song.addSpeaker("Burr"))
        XCTAssertFalse(song.addSpeaker("burr"))
        XCTAssertFalse(song.replaceSpeaker("Washington", with: "Burr"))
        XCTAssertTrue(song.assignSpeaker("Washington", to: second.id))
        XCTAssertTrue(song.replaceSpeaker("Washington", with: "George"))
        XCTAssertEqual(song.lines.map(\.speaker), ["George", "George"])
        XCTAssertTrue(song.assignSpeaker(nil, to: first.id))
        song = try MediaArchive.decode(Song.self, from: MediaArchive.encode(song))
        XCTAssertEqual(Set(song.speakers), ["George", "Burr", "Washington & Company"])
        XCTAssertTrue(song.replaceSpeaker("George", with: nil))
        XCTAssertEqual(song.lines.map(\.speaker), [nil, nil])
        XCTAssertFalse(song.assignSpeaker("George", to: first.id))
        let reopened = try MediaArchive.decode(Song.self, from: MediaArchive.encode(song))
        XCTAssertEqual(Set(reopened.speakers), ["Burr", "Washington & Company"])
        XCTAssertEqual(reopened.lines.map(\.id), [first.id, second.id])
        XCTAssertEqual(reopened.versions.last?.lines.last?.speaker, "George")
    }
}
