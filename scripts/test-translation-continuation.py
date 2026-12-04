"""Exercise the production translation loop with deterministic agent responses."""
from pathlib import Path
import subprocess
import tempfile

lyrics = Path(__file__).resolve().parents[1] / "Lyrics"
source = (lyrics / "Pipeline.swift").read_text()
karaoke = (lyrics / "Karaoke.swift").read_text()
readings = (karaoke[karaoke.index("struct TimedWord:"):karaoke.index("struct KaraokeReadingPicker:")]
            + karaoke[karaoke.index("extension TimedWord {"):karaoke.index("extension LyricLine {")])
models = source[source.index("struct FormattedLyrics:"):source.index("@MainActor @Observable")]
document = (lyrics / "Document.swift").read_text()
job_model = document[document.index("struct TranslationJob:"):document.index("struct AgentSetting:")]
jobs = source[source.index("    func resolve("):source.index("    private var task:")]
start = source[source.index("    func start(song:"):source.index("\n}\n\n\n/// Conservative Mandarin")]
checker = source[source.index("enum MandarinRhyme {"):]
harness = r'''
import Foundation
import NaturalLanguage
struct Rhyme: Codable { var words: String; var sound: String; var relatedLines: [Int] }
struct AgentSetting { let id: String; var provider = "Codex" }
struct FlowcyError: Error {}
@MainActor enum AppNotifications {
    static var prepared = 0
    static var titles: [String] = []
    static func prepare() { prepared += 1 }
    static func post(title: String, body: String) { titles.append(title) }
}
typealias LyricLine = Line
@MainActor final class Box<T> { var value: T; init(_ value: T) { self.value = value } }
@MainActor struct Binding<T> {
    let box: Box<T>
    var wrappedValue: T { get { box.value } nonmutating set { box.value = newValue } }
}
struct Line {
    var id = UUID()
    var original = "Original"
    var label = ""
    var translated = "Previous"
    var review = "Previous review"
    var approved = false
    var translationTiming: Int?
    var syllables = 0
    var moraCount: Int?
    var stress = ""
    var comment = ""
}
struct Song {
    var lines = [Line(), Line(), Line()]
    var jobs: [TranslationJob] = []
    var direction = "Direction"
    var target = "English"
    var agents = (0...4).map { AgentSetting(id: String($0)) }
    mutating func checkpoint(_ title: String) {}
    mutating func setRhymes(_ rhymes: [Rhyme], at index: Int, editableLineIDs: Set<UUID>? = nil) {}
    mutating func replaceAnalysisRhymes(_ rhymes: [Int: [Rhyme]]) {}
}
@MainActor final class Pipeline {
    var notifiesOnCompletion = false
    var running = false
    var status = ""
    var error: String?
    var transcript = ""
    var canRetryTranslation = false
    var pendingTranslationIDs: Set<UUID> = []
    var activeInstruction = ""
    var jobID: UUID?
    var jobSong: Binding<Song>?
    var task: Task<Void, Never>?
    var active: Int?
    var turn: UUID?
    var failRhyme = true
    var interruptSecondLine = true
    var cancelAtLastCheck = false
    var planReply = #"{"groups":[],"conflicts":[]}"#
    var rhythmReply: ((String) -> String?)?
    var providers: [String] = []
    var calls: [String] = []
    var prompts: [String] = []
    func beginUsage(_ title: String, song: Binding<Song>) {}
    func endUsage() {}
    func ask(_ setting: AgentSetting, _ prompt: String, step: String) async throws -> String {
        try Task.checkCancellation()
        providers.append(setting.provider)
        calls.append(step); prompts.append(prompt)
        if step == "Direction" { return "Direction" }
        if step == "Rhyme plan" { return planReply }
        if step.hasSuffix("Rhythm") {
            if let reply = rhythmReply?(step) { return reply }
            if step.hasPrefix("Line 2"), interruptSecondLine {
                interruptSecondLine = false
                throw PipelineError.invalid("Simulated transport failure")
            }
            return #"{"syllables":8,"stress":"01010101","moraCount":12,"rhymes":[]}"#
        }
        if step.hasSuffix("Rhyme check") {
            if step.hasPrefix("Line 1"), failRhyme {
                if cancelAtLastCheck, calls.filter({ $0 == step }).count == 3 { task?.cancel() }
                return #"{"passes":false,"corrections":"Unresolved embedded voice rhyme","checks":[]}"#
            }
            return #"{"passes":true,"corrections":"Verified","checks":[]}"#
        }
        return "Checked translation"
    }
    func wait() async { await task?.value }
'''
tests = r'''
}
@main struct Checks {
    @MainActor static func main() async throws {
        // Reproduce the incompatible fixed endings in the saved 69-line job.
        let originals = (1...69).map { Line(original: "Original \($0)", translated: "Saved \($0)", approved: true, translationTiming: 1) }
        for (reopen, instruction) in [([20, 38], ""), ([38], ""), ([], "Use an internal rhyme for the echo")] {
            let song = Binding(box: Box(Song(lines: originals)))
            let task = Pipeline()
            task.failRhyme = false
            let ids = originals.map(\.id)
            // Include an already-completed partner in the original job and one outside it.
            task.start(song: song, lines: [ids[19], ids[56], ids[57]], useFlowcy: true)
            await task.wait()
            let id = song.wrappedValue.jobs[0].id
            let pending = Set([ids[56], ids[57]])
            task.planReply = #"{"groups":[],"conflicts":[{"lines":[20,38,57,58],"reason":"Incompatible fixed endings"}]}"#
            task.start(song: song, retryIDs: pending, jobID: id)
            await task.wait()
            let blocked = try JSONDecoder().decode(TranslationJob.self, from: JSONEncoder().encode(song.wrappedValue.jobs[0]))
            assert(blocked.needsRhymeResolution)
            assert(blocked.rhymePartners(in: originals.reversed()).map(\.id) == [ids[37], ids[19]])
            // Previously saved documents contain only the error text and line numbers.
            var old = blocked
            old.rhymeConflictIDs = nil
            old.error = "Cannot satisfy rhymes within the selected lines. Lines 20, 38, 57, 58: 第57、58行; example 49. Select the affected partner lines together and translate again, or revise the rhyme instructions."
            let legacy = try JSONDecoder().decode(TranslationJob.self, from: JSONEncoder().encode(old))
            assert(legacy.needsRhymeResolution && legacy.rhymePartners(in: originals).map(\.id) == [ids[19], ids[37]])
            if reopen == [38] { song.wrappedValue.jobs[0] = legacy }
            task.resolve(id, reopening: [ids[0]], instruction: "", song: song)
            assert(!task.running && song.wrappedValue.jobs[0].state == .failed)
            task.planReply = #"{"groups":[],"conflicts":[]}"#
            task.calls = []; task.prompts = []
            let reopened = Set(reopen.map { ids[$0 - 1] })
            task.resolve(id, reopening: reopened, instruction: instruction, song: song)
            await task.wait()
            let finished = song.wrappedValue.jobs[0]
            assert(finished.id == id && finished.state == .completed && finished.pendingIDs.isEmpty)
            assert(finished.instruction == instruction && finished.rhymeConflictIDs == nil)
            assert(Set(finished.lineIDs) == Set(blocked.lineIDs).union(reopened))
            assert(task.providers.allSatisfy { $0 == "Flowcy" })
            let expected = (reopen + [57, 58]).sorted()
            assert(task.prompts.contains { $0.contains("Editable line numbers: \(expected).") && $0.contains(instruction.isEmpty ? "Direction" : instruction) })
            assert(task.calls.filter { $0.hasSuffix("Rhyme check") } == expected.map { "Line \($0) · Rhyme check" })
            assert(song.wrappedValue.lines[0].approved && song.wrappedValue.lines[0].translationTiming == 1)
            if !reopen.contains(38) { assert(song.wrappedValue.lines[37].translated == "Saved 38") }
        }
        print("Rhyme resolution preserved selected anchors, resumed the same job and read legacy diagnostics")
        let japaneseContext = "でもそれでいい。きょうはどこに行こうか。"
        let readings = [
            ("でもそれでいい", ["で", "も", "そ", "れ", "で", "い", "い"]),
            ("「キャット」、ｽｰﾊﾟｰ！", ["きゃ", "っ", "と", "す", "ー", "ぱ", "ー"]),
            ("しんぶん・です", ["し", "ん", "ぶ", "ん", "で", "す"]),
            ("繰り返し", ["く", "り", "か", "え", "し"]),
            ("本屋", ["ほ", "ん", "や"])
        ]
        for (line, expected) in readings {
            let actual = JapaneseMeter.morae(for: line, trackText: japaneseContext)
            precondition(actual == expected, "\(line): expected \(expected), got \(String(describing: actual))")
        }
        for line in ["Hello", "안녕하세요", "也可以。", "、・", "いいね baby"] {
            precondition(JapaneseMeter.morae(for: line, trackText: line) == nil, line)
        }
        let binding = Binding(box: Box(Song()))
        let pipeline = Pipeline()
        let ids = Set(binding.wrappedValue.lines.map(\.id))
        let analysisBinding = Binding(box: Box(Song(lines: [
            Line(original: "West", syllables: 9), Line(original: "Rest", syllables: 7)
        ])))
        let analyzer = Pipeline()
        let analysisIDs = Set(analysisBinding.wrappedValue.lines.map(\.id))
        analyzer.interruptSecondLine = false
        let incompleteReplies = [
            "{}",
            #"{"syllables":1,"stress":"1","rhymes":[{"words":"west / rest","sound":"est"}]}"#,
            #"{"syllables":1,"stress":"1","rhymes":[{"words":"west / rest","sound":"est","relatedLines":1e99}]}"#
        ]
        for reply in incompleteReplies {
            analyzer.rhythmReply = { $0 == "Line 2 · Rhythm" ? reply : nil }
            analyzer.analyze(song: analysisBinding, lines: analysisIDs)
            await analyzer.wait()
            assert(analyzer.error != nil && analysisBinding.wrappedValue.lines.map(\.syllables) == [9, 7])
        }
        analyzer.rhythmReply = { step in
            if step == "Line 2 · Rhythm" { analyzer.task?.cancel() }
            return nil
        }
        analyzer.analyze(song: analysisBinding, lines: analysisIDs)
        await analyzer.wait()
        assert(!analyzer.running && analysisBinding.wrappedValue.lines.map(\.syllables) == [9, 7])
        analyzer.rhythmReply = { step in
            if step == "Line 2 · Rhythm" { analysisBinding.wrappedValue.lines.reverse() }
            return nil
        }
        analyzer.analyze(song: analysisBinding, lines: analysisIDs)
        await analyzer.wait()
        assert(analysisBinding.wrappedValue.lines.map(\.syllables) == [7, 9])
        assert(analyzer.error != nil && analysisBinding.wrappedValue.jobs.isEmpty)
        print("Standalone analysis preserved prior results on malformed output, cancellation and reordered source")
        // Existing translations must survive a failed verification.
        pipeline.notifiesOnCompletion = true
        pipeline.start(song: binding, lines: [])
        assert(AppNotifications.prepared == 0 && AppNotifications.titles.isEmpty)
        pipeline.start(song: binding, retryIDs: ids)
        await pipeline.wait()
        assert(!pipeline.running)
        assert(binding.wrappedValue.lines[0].translated == "Previous")
        assert(binding.wrappedValue.lines[0].review == "Previous review")
        assert(binding.wrappedValue.lines[1].translated == "Checked translation")
        assert(binding.wrappedValue.lines[2].translated == "Checked translation")
        assert(pipeline.calls.filter { $0 == "Line 1 · Rhyme check" }.count == 3,
               "Transport retries must not repeat an exhausted rhyme failure")
        let job = binding.wrappedValue.jobs[0]
        assert(job.state == .failed && job.pendingIDs == [binding.wrappedValue.lines[0].id])
        assert(job.error?.contains("Line 1 needs rhyme review") == true)
        assert(pipeline.canRetryTranslation)
        assert(AppNotifications.prepared == 1 && AppNotifications.titles == ["Translation needs attention"])
        // Resume retries only unresolved lines and receives the prior failure evidence.
        pipeline.failRhyme = false
        pipeline.calls = []; pipeline.prompts = []
        pipeline.start(song: binding, instruction: job.instruction,
                       retryIDs: Set(job.pendingIDs), jobID: job.id)
        await pipeline.wait()
        assert(binding.wrappedValue.jobs.count == 1)
        assert(binding.wrappedValue.jobs[0].state == .completed)
        assert(binding.wrappedValue.jobs[0].pendingIDs.isEmpty)
        assert(binding.wrappedValue.jobs[0].error == nil)
        assert(!pipeline.calls.contains { $0.hasPrefix("Line 2") || $0.hasPrefix("Line 3") })
        assert(pipeline.prompts.contains { $0.contains("Unresolved embedded voice rhyme") })
        assert(AppNotifications.prepared == 2 && AppNotifications.titles == ["Translation needs attention", "Translation complete"])
        let selected = Binding(box: Box(Song()))
        let flowcy = Pipeline()
        flowcy.failRhyme = false
        let chosen = Set(selected.wrappedValue.lines.prefix(2).map(\.id))
        flowcy.start(song: selected, lines: chosen, instruction: "Use simple language", useFlowcy: true)
        await flowcy.wait()
        assert(flowcy.canRetryTranslation && selected.wrappedValue.jobs[0].state == .failed)
        assert(selected.wrappedValue.lines.map(\.translated) == ["Checked translation", "Previous", "Previous"])
        let paused = selected.wrappedValue.jobs[0]
        flowcy.start(song: selected, instruction: paused.instruction, retryIDs: Set(paused.pendingIDs), jobID: paused.id)
        await flowcy.wait()
        assert(flowcy.providers.allSatisfy { $0 == "Flowcy" })
        assert(flowcy.calls.contains("Line 2 · Rhythm") && flowcy.calls.contains("Line 2 · Rhyme check"))
        assert(flowcy.prompts.contains { $0.contains("Use simple language") })
        assert(selected.wrappedValue.lines.map(\.translated) == ["Checked translation", "Checked translation", "Previous"])
        assert(!flowcy.calls.contains { $0.hasPrefix("Line 3") })
        assert(selected.wrappedValue.jobs[0].state == .completed)
        let reordered = Binding(box: Box(Song()))
        let changed = Pipeline()
        changed.rhythmReply = { _ in
            reordered.wrappedValue.lines.reverse()
            return #"{"syllables":1,"stress":"1","rhymes":[]}"#
        }
        changed.start(song: reordered, lines: [reordered.wrappedValue.lines[0].id], useFlowcy: true)
        await changed.wait()
        assert(reordered.wrappedValue.jobs[0].state == .failed)
        assert(reordered.wrappedValue.lines.allSatisfy { $0.translated == "Previous" && $0.syllables == 0 })
        print("Flowcy selected-line scope, lyric checks, retained instructions and interrupted-job resume passed")
        // Cancellation at the failed check must stop before processing the next line.
        let stoppedBinding = Binding(box: Box(Song()))
        let stopped = Pipeline()
        stopped.notifiesOnCompletion = true
        stopped.cancelAtLastCheck = true
        stopped.start(song: stoppedBinding, retryIDs: Set(stoppedBinding.wrappedValue.lines.map(\.id)))
        await stopped.wait()
        assert(!stopped.running)
        assert(stoppedBinding.wrappedValue.jobs[0].state == .stopped)
        assert(stoppedBinding.wrappedValue.jobs[0].pendingIDs.count == 3)
        assert(!stopped.calls.contains { $0.hasPrefix("Line 2") })
        assert(AppNotifications.prepared == 3 && AppNotifications.titles == ["Translation needs attention", "Translation complete"])
        print("Translation notifications matched terminal outcomes across retry, resume, no-op and cancellation")
        // Use the local Japanese reading when available and the model's mora estimate for mixed lyrics.
        let meterSong = Song(lines: [
            Line(original: "ああいつものように", translated: "如往常", syllables: 3, stress: "010"),
            Line(original: "Hello いいね"),
            Line(original: "A line in English", moraCount: 3)
        ])
        let meterBinding = Binding(box: Box(meterSong))
        let meterPipeline = Pipeline()
        meterPipeline.failRhyme = false
        meterPipeline.interruptSecondLine = false
        meterPipeline.rhythmReply = { step in
            switch step {
            case "Line 1 · Rhythm": return #"{"moraBeats":"10 100 1010","rhymes":[]}"#
            case "Line 2 · Rhythm": return #"{"moraCount":6,"moraBeats":"100101","rhymes":[]}"#
            default: return nil
            }
        }
        meterPipeline.start(song: meterBinding)
        await meterPipeline.wait()
        assert(meterBinding.wrappedValue.jobs[0].state == .completed)
        let analyzed = meterBinding.wrappedValue.lines
        assert(analyzed.map(\.moraCount) == [9, 6, nil])
        assert(analyzed.map(\.syllables) == [0, 0, 8])
        assert(analyzed.map(\.stress) == ["101001010", "100101", "01010101"])
        let prompts = Dictionary(uniqueKeysWithValues: zip(meterPipeline.calls, meterPipeline.prompts))
        assert(prompts["Line 1 · Rhythm"]!.contains("9 morae in this order: あ · あ · い · つ · も · の · よ · う · に"))
        assert(prompts["Line 1 · Rhythm"]!.contains("one digit per mora"))
        assert(prompts["Line 2 · Rhythm"]!.contains(#""moraCount":"#))
        assert(prompts["Line 3 · Rhythm"]!.contains("per syllable"))
        for stage in ["Draft", "Review", "Revise"] {
            let local = prompts["Line 1 · \(stage)"]!
            assert(local.contains("9 morae") && local.contains("Estimated beats: 101001010"))
            assert(prompts["Line 2 · \(stage)"]!.contains("6 morae"))
            assert(prompts["Line 3 · \(stage)"]!.contains("01010101"))
        }
        let selectedLine = analyzed[0].id
        let analysisOnly = Pipeline()
        for reply in [#"{"rhymes":[]}"#, #"{"moraBeats":"10","rhymes":[]}"#,
                      #"{"moraBeats":"10?001010","rhymes":[]}"#] {
            analysisOnly.rhythmReply = { _ in reply }
            analysisOnly.analyze(song: meterBinding, lines: [selectedLine])
            await analysisOnly.wait()
            assert(analysisOnly.error?.contains("one beat estimate per mora") == true)
            assert(meterBinding.wrappedValue.lines[0].stress == "101001010")
        }
        analysisOnly.rhythmReply = { _ in #"{"moraBeats":"100010010","rhymes":[]}"# }
        analysisOnly.analyze(song: meterBinding, lines: [selectedLine])
        await analysisOnly.wait()
        assert(analysisOnly.error == nil && meterBinding.wrappedValue.lines[0].stress == "100010010")
        print("Japanese beats, reanalysis, mixed-language meter and English stress checks passed")
        print("Translation continuation, transport retry, resume and cancellation checks passed")
    }
}
'''
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "checks.swift"
    prelude, pipeline = harness.split("@MainActor final class Pipeline", 1)
    path.write_text(prelude + job_model + readings + models + "@MainActor final class Pipeline" + pipeline + jobs + start + tests + checker)
    binary = Path(folder) / "checks"
    subprocess.run(["swiftc", "-parse-as-library", "-enable-bare-slash-regex", "-module-cache-path",
                    "/tmp/lyric-translation-test-cache", str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
