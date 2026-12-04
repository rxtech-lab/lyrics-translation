"""Exercise batch rhyme replacement and lyric edits on the production document model."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[1] / "Lyrics/Document.swift").read_text()
model = source[source.index("struct Rhyme:"):source.index("struct LyricDocument:")]
character = source[source.index("private extension Character {"):]
stubs = """
import Foundation
struct TimedWord: Hashable, Codable {}
struct AppleMusicTrack: Codable {}
struct VideoStoryboard: Codable {
    var id = UUID()
    var versionID: UUID?
    var history: [VideoStoryboard]?
}
enum JapaneseMeter {
    static func morae(for text: String, trackText: String) -> [String]? { nil }
    static func isJapanese(_ text: String, trackText: String) -> Bool { false }
}
"""
checks = """
let inside = Rhyme(words: "day / way", sound: "ei", relatedLines: [])
var scoped = Song()
scoped.lines = ["one", "two", "three", "four"].map { LyricLine(original: $0) }
scoped.lines[3].rhymes = [Rhyme(words: "four / one", sound: "a", relatedLines: [1])]
let fixed = Array(scoped.lines.suffix(2))
let fresh = Rhyme(words: "one / two / three", sound: "u", relatedLines: [2, 3])
scoped.setRhymes([fresh], at: 0, editableLineIDs: Set(scoped.lines.prefix(2).map { $0.id }))
assert(scoped.lines[0].rhymes == [fresh, Rhyme(words: "four / one", sound: "a", relatedLines: [4])])
assert(scoped.lines[1].rhymes.first?.relatedLines == [1])
assert(Array(scoped.lines.suffix(2)) == fixed)
scoped.setRhymes([fresh], at: 0)
assert(scoped.lines[2].rhymes.first?.relatedLines == [1])

var song = Song()
song.lines = ["night", "light", "sight", "day / way"].map { LyricLine(original: $0) }
song.replaceAnalysisRhymes([
    0: [Rhyme(words: "night / light", sound: "ait", relatedLines: [2])],
    1: [], 2: [], 3: [inside]
])
assert(song.lines[1].rhymes.first?.relatedLines == [1])
song.replaceAnalysisRhymes([0: [], 2: [Rhyme(words: "sight / night", sound: "ait", relatedLines: [1, 1, 0, 3, 5, Int.min])]])
assert(song.lines[0].rhymes.first?.relatedLines == [3])
assert(song.lines[1].rhymes.isEmpty)
assert(song.lines[2].rhymes.first?.relatedLines == [1])
assert(song.lines[3].rhymes == [inside])
let encoded = try JSONEncoder().encode(song)
let restored = try JSONDecoder().decode(Song.self, from: encoded)
assert(restored.lines == song.lines)

var refreshed = song
refreshed.replaceAnalysisRhymes([0: []])
assert(refreshed.lines[0].rhymes.isEmpty && refreshed.lines[2].rhymes.isEmpty)
assert(refreshed.lines[3].rhymes == [inside])

var deleted = song
deleted.deleteLines([deleted.lines[1].id])
assert(deleted.lines[0].rhymes.first?.relatedLines == [2])
assert(deleted.lines[1].rhymes.first?.relatedLines == [1])
deleted.deleteLines([deleted.lines[0].id])
assert(deleted.lines[0].rhymes.isEmpty && deleted.lines[1].rhymes == [inside])

var split = song
_ = split.split(split.lines[1].id, originals: ["a", "b"], translations: [])
assert(split.lines[0].rhymes.first?.relatedLines == [4])
_ = split.split(split.lines[0].id, originals: ["c", "d"], translations: [])
assert(split.lines[4].rhymes.isEmpty && split.lines[5].rhymes == [inside])

var merged = song
_ = merged.merge([merged.lines[0].id, merged.lines[1].id])
assert(merged.lines[0].rhymes.isEmpty && merged.lines[1].rhymes.isEmpty)
assert(merged.lines[2].rhymes == [inside])
print("Rhyme refresh, persistence and edit checks passed")
"""
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "checks.swift"
    path.write_text(stubs + model + character + checks)
    subprocess.run(["swift", "-module-cache-path", "/tmp/lyric-rhyme-test-cache", str(path)], check=True)
