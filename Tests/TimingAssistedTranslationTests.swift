import Foundation
import RxAuthSwift
import SwiftUI
import XCTest
@testable import LyricStudio

private final class TimingFlowcyFixture: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((String) -> String)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var headers = ["Content-Type": "application/json"]
        var body = ""
        switch url.path {
        case "/api/oauth/userinfo":
            body = #"{"sub":"timing-account","name":"Timing Tester","email":"t@example.test"}"#
        case "/api/v1/models":
            body = #"{"models":[{"id":"text","provider":"gateway","displayName":"Text","capability":"work"}]}"#
        case "/api/v1/agent/chat":
            var bytes = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
            }
            let json = try! JSONSerialization.jsonObject(with: bytes) as! [String: Any]
            let messages = json["messages"] as! [[String: String]]
            let prompt = messages[0]["content"] ?? ""
            let reply = Self.handler?(prompt) ?? ""
            let delta = try! JSONEncoder().encode(["type": "text", "text": reply])
            headers["Content-Type"] = "application/x-ndjson"
            body = String(decoding: delta, as: UTF8.self) + "\n" + #"{"type":"finish"}"# + "\n"
        default:
            preconditionFailure("Unexpected route \(url.path)")
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(body.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

final class TimingAssistedTranslationTests: XCTestCase {

    // MARK: - Helpers

    private func timed(
        _ text: String,
        _ start: Double?,
        _ end: Double?,
        space: Bool = true,
        startSource: TimedWord.EndpointSource? = .measured,
        endSource: TimedWord.EndpointSource? = .measured
    ) -> TimedWord {
        TimedWord(text: text, space: space, start: start, end: end, startSource: startSource, endSource: endSource)
    }

    /// Reference neighbor line in the same section/speaker to establish a ~0.26s/unit, ~0.04s gap baseline.
    private func baselineNeighbor(offset: Double = 0, section: String? = "Verse 1", speaker: String? = "Lead") -> LyricLine {
        let words = [
            timed("Walk", offset + 0.00, offset + 0.25),
            timed("through", offset + 0.29, offset + 0.55),
            timed("the", offset + 0.59, offset + 0.85),
            timed("cold", offset + 0.89, offset + 1.15),
            timed("dark", offset + 1.19, offset + 1.45),
            timed("night", offset + 1.49, offset + 1.75, space: false)
        ]
        return LyricLine(original: "Walk through the cold dark night", speaker: speaker, section: section, originalTiming: words)
    }

    @MainActor private func wait(for pipeline: Pipeline) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while pipeline.running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(pipeline.running, "Pipeline did not finish in time")
    }

    // MARK: - 1. Endpoint Provenance & Legacy Compatibility

    func testTimedWordLegacyDecodeAndProvenanceWriters() throws {
        // Legacy JSON without startSource / endSource decodes with nil (unknown origin).
        let legacyJSON = #"{"text":"hello","space":true,"start":1.0,"end":1.4}"#
        let decoded = try JSONDecoder().decode(TimedWord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.text, "hello")
        XCTAssertNil(decoded.startSource)
        XCTAssertNil(decoded.endSource)

        // closingGaps marks only extended ends as .gapClosed.
        let words = [
            timed("one", 0.0, 0.3, startSource: .measured, endSource: .measured),
            timed("two", 0.5, 0.8, startSource: .measured, endSource: .measured),
            timed("three", 0.8, 1.1, space: false, startSource: .measured, endSource: .measured)
        ]
        let closed = TimedWord.closingGaps(words)
        XCTAssertEqual(closed[0].end, 0.5)
        XCTAssertEqual(closed[0].endSource, .gapClosed)
        XCTAssertEqual(closed[0].startSource, .measured)
        XCTAssertEqual(closed[1].endSource, .measured) // Already touching; untouched.
        XCTAssertEqual(closed[2].endSource, .measured)

        // AutoTiming.align marks matched words as .measured and filled gaps as .interpolated.
        let split = [TimedWord.split("hold the light")]
        let recognized = [
            RecognizedWord(text: "hold", start: 1.0, end: 1.3),
            RecognizedWord(text: "light", start: 1.7, end: 2.1)
        ]
        let aligned = AutoTiming.align(lines: split, recognized: recognized, keepExisting: false, offset: 0)
        XCTAssertEqual(aligned.lines[0][0].startSource, .measured)
        XCTAssertEqual(aligned.lines[0][0].endSource, .measured)
        XCTAssertEqual(aligned.lines[0][1].startSource, .interpolated)
        XCTAssertEqual(aligned.lines[0][1].endSource, .interpolated)
        XCTAssertEqual(aligned.lines[0][2].startSource, .measured)
        XCTAssertEqual(aligned.lines[0][2].endSource, .measured)
    }

    // MARK: - 2. Acceptance Criterion 1: Phrase Breaks, Pacing, Multisyllabic Words & Degradation

    func testPhraseBreaksFastSegmentElongatedTailAndMultisyllabicWord() {
        let neighbor = baselineNeighbor(offset: 0)
        // Phrase 1: fast 3-syllable delivery (0.14s/syllable) followed by 0.42s pause.
        // Phrase 2: includes 5-syllable word "unbelievable" lasting 1.25s (0.25s/syllable -> NOT elongated!)
        //           and final 1-syllable word "light" lasting 0.90s (0.90s/syllable -> elongated tail!).
        let targetWords = [
            timed("Run", 3.00, 3.13),
            timed("so", 3.16, 3.28),
            timed("fast", 3.31, 3.45),
            // 0.42s pause
            timed("unbelievable", 3.87, 5.12),
            timed("light", 5.16, 6.06, space: false)
        ]
        let line = LyricLine(
            original: "Run so fast, unbelievable light!",
            speaker: "Lead",
            section: "Verse 1",
            originalTiming: targetWords
        )

        let analyses = TimingRhythmAnalyzer.analyze(lines: [neighbor, line], targetLanguage: "Chinese")
        let analysis = analyses[1]

        XCTAssertEqual(analysis.lineNumber, 2)
        XCTAssertEqual(analysis.original, line.original)
        XCTAssertEqual(analysis.originalTiming, targetWords)
        XCTAssertTrue(analysis.hasUsableTimingCues)
        XCTAssertEqual(analysis.phrases.count, 2)

        let p1 = analysis.phrases[0]
        XCTAssertEqual(p1.index, 1)
        XCTAssertEqual(p1.pace, .fast)
        XCTAssertEqual(p1.pauseAfter ?? 0, 0.42, accuracy: 0.01)
        XCTAssertFalse(p1.possibleElongatedTail)
        XCTAssertEqual(p1.evidenceStrength, .strong)
        XCTAssertTrue(p1.canCheckHardCapacity)

        let p2 = analysis.phrases[1]
        XCTAssertEqual(p2.index, 2)
        XCTAssertTrue(p2.possibleElongatedTail)
        XCTAssertEqual(p2.evidenceStrength, .strong)

        // Now verify a line ending on a long multisyllabic word ("celebration" = 4 syllables over 1.05s = 0.26s/syllable)
        // is NOT falsely flagged as an elongated tail solely because its total word duration exceeds 1 second.
        let multiSyllableEndWords = [
            timed("We", 7.00, 7.24),
            timed("join", 7.28, 7.52),
            timed("the", 7.56, 7.78),
            timed("celebration", 7.82, 8.87, space: false)
        ]
        let multiLine = LyricLine(
            original: "We join the celebration",
            speaker: "Lead",
            section: "Verse 1",
            originalTiming: multiSyllableEndWords
        )
        let multiAnalysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, multiLine], targetLanguage: "Chinese")
        XCTAssertEqual(multiAnalysis.phrases.count, 1)
        XCTAssertFalse(multiAnalysis.phrases[0].possibleElongatedTail, "4-syllable word at normal per-syllable rate must not be marked elongated")

        // Japanese mora check: long vowel ー counts as its own mora (カー = 2, ありがとう = 5).
        XCTAssertEqual(PronunciationUnits.count(for: "カー", languageHint: "Japanese"), 2)
        XCTAssertEqual(PronunciationUnits.count(for: "ありがとう", languageHint: "Japanese"), 5)
    }

    func testDegradationForMissingEndpointOverlapAndLegacyClosedGapsPreservesReliableSides() {
        let neighbor = baselineNeighbor(offset: 0)

        // Case A: Delete one endpoint (end = nil) on a middle word between two reliable phrases.
        let missingMidWords = [
            timed("Hold", 3.00, 3.24),
            timed("on", 3.28, 3.52),
            // 0.38s pause
            timed("right", 3.90, nil),
            timed("now", 4.20, 4.46),
            // 0.38s pause
            timed("keep", 4.84, 5.08),
            timed("going", 5.12, 5.60, space: false)
        ]
        let missingLine = LyricLine(original: "Hold on right now keep going", speaker: "Lead", section: "Verse 1", originalTiming: missingMidWords)
        let missingAnalysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, missingLine], targetLanguage: "Chinese")
        XCTAssertEqual(missingAnalysis.phrases.count, 3)
        XCTAssertEqual(missingAnalysis.phrases[0].evidenceStrength, .strong)
        XCTAssertTrue(missingAnalysis.phrases[0].canCheckHardCapacity)
        XCTAssertLessThan(missingAnalysis.phrases[1].evidenceStrength, .strong)
        XCTAssertFalse(missingAnalysis.phrases[1].canCheckHardCapacity)
        XCTAssertEqual(missingAnalysis.phrases[2].evidenceStrength, .strong)
        XCTAssertTrue(missingAnalysis.phrases[2].canCheckHardCapacity)

        // Case B: Unattributed multi-singer overlap in the middle degrades only the overlapping phrase.
        let overlapWords = [
            timed("Hold", 3.00, 3.24),
            timed("on", 3.28, 3.52),
            // 0.38s pause
            timed("we", 3.90, 4.45),
            timed("rise", 4.10, 4.55), // Overlaps "we"
            // 0.38s pause
            timed("keep", 4.93, 5.17),
            timed("going", 5.21, 5.69, space: false)
        ]
        let overlapLine = LyricLine(original: "Hold on we rise keep going", speaker: "Lead", section: "Verse 1", originalTiming: overlapWords)
        let overlapAnalysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, overlapLine], targetLanguage: "Chinese")
        XCTAssertEqual(overlapAnalysis.phrases.count, 3)
        XCTAssertTrue(overlapAnalysis.phrases[0].canCheckHardCapacity)
        XCTAssertFalse(overlapAnalysis.phrases[1].canCheckHardCapacity)
        XCTAssertTrue(overlapAnalysis.phrases[1].anomalies.contains(.ambiguousOverlap))
        XCTAssertTrue(overlapAnalysis.phrases[2].canCheckHardCapacity)

        // Case C: Legacy closed-gap subtitle (unknown source nil + zero gap) degrades near the closed gap while keeping reliable sides checkable.
        let legacyClosedMidWords = [
            timed("Hold", 3.00, 3.24, startSource: .measured, endSource: .measured),
            timed("on", 3.28, 3.52, startSource: .measured, endSource: .measured),
            // 0.38s pause
            timed("wait", 3.90, 4.60, startSource: nil, endSource: nil),
            timed("here", 4.60, 4.86, startSource: nil, endSource: nil), // Legacy zero gap!
            // 0.38s pause
            timed("keep", 5.24, 5.48, startSource: .measured, endSource: .measured),
            timed("going", 5.52, 6.00, space: false, startSource: .measured, endSource: .measured)
        ]
        let legacyLine = LyricLine(original: "Hold on wait here keep going", speaker: "Lead", section: "Verse 1", originalTiming: legacyClosedMidWords)
        let legacyAnalysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, legacyLine], targetLanguage: "Chinese")
        XCTAssertEqual(legacyAnalysis.phrases.count, 3)
        XCTAssertTrue(legacyAnalysis.phrases[0].canCheckHardCapacity)
        XCTAssertFalse(legacyAnalysis.phrases[1].canCheckHardCapacity)
        XCTAssertTrue(legacyAnalysis.phrases[1].anomalies.contains(.legacyZeroGap))
        XCTAssertTrue(legacyAnalysis.phrases[2].canCheckHardCapacity)
    }

    // MARK: - 3. Acceptance Criterion 2: Same Syllable Count, Different Slot Capacities + Structural Errors + Rhyme Repair Re-Check

    func testSameTotalSyllablesDifferentSlotCapacitiesAndStructuralErrors() {
        let neighbor = baselineNeighbor(offset: 0)
        // Phrase 1: 3 syllables (fast/tight -> max 3), pause 0.40s, Phrase 2: 5 syllables (max 5).
        let words = [
            timed("Brave", 3.00, 3.16),
            timed("the", 3.19, 3.33),
            timed("storm", 3.36, 3.54),
            // 0.40s pause
            timed("keep", 3.94, 4.18),
            timed("chasing", 4.22, 4.70),
            timed("the", 4.74, 4.96),
            timed("light", 5.00, 5.26, space: false)
        ]
        let line = LyricLine(original: "Brave the storm, keep chasing the light", speaker: "Lead", section: "Verse 1", originalTiming: words)
        let analysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, line], targetLanguage: "Chinese")

        XCTAssertEqual(analysis.phrases.count, 2)
        XCTAssertEqual(analysis.phrases[0].recommendedCapacity?.max, 3)
        XCTAssertEqual(analysis.phrases[1].recommendedCapacity?.max, 5)

        // 3 + 5 passes cleanly.
        let passOutcome = TimingRhythmChecker.verify(
            segments: [
                TranslatedSegment(id: 1, text: "迎风雨", joiner: " "),
                TranslatedSegment(id: 2, text: "仍追向微光", joiner: "")
            ],
            analysis: analysis,
            targetLanguage: "Chinese"
        )
        XCTAssertTrue(passOutcome.isStructureValid)
        XCTAssertEqual(passOutcome.report.status, .verified)
        XCTAssertTrue(passOutcome.report.hints.isEmpty)

        // 5 + 3 fails on phrase 1 with +2 syllables overflow, exact excerpt, and original-song time window.
        let failOutcome = TimingRhythmChecker.verify(
            segments: [
                TranslatedSegment(id: 1, text: "顶着狂风雨", joiner: " "),
                TranslatedSegment(id: 2, text: "追微光", joiner: "")
            ],
            analysis: analysis,
            targetLanguage: "Chinese"
        )
        XCTAssertTrue(failOutcome.isStructureValid)
        XCTAssertEqual(failOutcome.report.status, .auditionRecommended)
        let overflowHint = failOutcome.report.hints.first { $0.isHardOverflow }
        XCTAssertNotNil(overflowHint)
        XCTAssertEqual(overflowHint?.phraseIndex, 1)
        XCTAssertEqual(overflowHint?.overflowCount, 2)
        XCTAssertEqual(overflowHint?.excerpt, "顶着狂风雨")
        XCTAssertEqual(overflowHint?.timeWindowLabel, "0:03.0–0:03.5")

        // Missing segment, duplicate ID, and out-of-order IDs report ONLY timing unverified.
        let structuralCases: [[TranslatedSegment]] = [
            [TranslatedSegment(id: 1, text: "迎风雨")],
            [TranslatedSegment(id: 1, text: "迎风雨"), TranslatedSegment(id: 1, text: "仍追向微光")],
            [TranslatedSegment(id: 2, text: "仍追向微光"), TranslatedSegment(id: 1, text: "迎风雨")]
        ]
        for badSegments in structuralCases {
            let outcome = TimingRhythmChecker.verify(segments: badSegments, analysis: analysis, targetLanguage: "Chinese")
            XCTAssertFalse(outcome.isStructureValid)
            XCTAssertEqual(outcome.report.status, .unverified)
            XCTAssertFalse(outcome.report.hasHardOverflow)
            XCTAssertEqual(outcome.report.hints.map(\.kind), [.timingUnverified])
        }
    }

    @MainActor func testRhymeRepairRechecksFinalSegmentCapacityAndMandarinFinal() async throws {
        let neighbor = baselineNeighbor(offset: 0)
        // Phrase 1: max 3, Phrase 2: max 4 (with elongated final word "light").
        let words = [
            timed("Brave", 3.00, 3.16),
            timed("the", 3.19, 3.33),
            timed("storm", 3.36, 3.54),
            timed("still", 3.94, 4.18),
            timed("chase", 4.22, 4.46),
            timed("the", 4.50, 4.72),
            timed("light", 4.76, 5.56, space: false)
        ]
        var song = Song()
        song.target = "Chinese"
        song.lines = [
            neighbor,
            LyricLine(original: "Brave the storm, still chase the light", speaker: "Lead", section: "Verse 1", originalTiming: words),
            LyricLine(original: "Into the bright day", speaker: "Lead", section: "Verse 1", translated: "奔向远方", approved: true)
        ]

        var repairCalled = false
        let pipeline = Pipeline { _, prompt, step in
            if step == "Direction" { return "Emotional Mandarin adaptation." }
            if step == "Rhyme plan" {
                return #"{"groups":[{"id":1,"lines":[2,3],"sound":"ang","kind":"end","anchor":"光"}],"conflicts":[]}"#
            }
            if step.contains("Rhythm") && !step.contains("Rhythm revise") {
                return #"{"syllables":7,"stress":"1011101","rhymes":[{"words":"light / day","sound":"ang","relatedLines":[3]}]}"#
            }
            if step.contains("Draft") || step.contains("Revise") {
                // Initially ends with "明" (ing) instead of "ang" -> fails local Mandarin rhyme check!
                return #"{"segments":[{"id":1,"text":"迎风雨","joiner":" "},{"id":2,"text":"仍追黎明","joiner":""}]}"#
            }
            if step.contains("Review") {
                return "Good rhythm, check end rhyme."
            }
            if step.contains("Rhyme repair") {
                repairCalled = true
                // Repairs final segment to end on "光" (ang), intentionally 5 syllables (overflows max 4 by 1)
                // so we verify BOTH rhyme acceptance AND re-verified final-segment capacity!
                return #"{"segments":[{"id":1,"text":"迎风雨","joiner":" "},{"id":2,"text":"仍追向微光","joiner":""}]}"#
            }
            if step.contains("Rhyme check") {
                if prompt.contains("仍追向微光") {
                    return #"{"passes":true,"corrections":"Verified ang final","checks":[{"group":1,"candidateWords":"光","pronunciation":"ang","partnerEvidence":"Line 3 方 (ang)","matches":true}]}"#
                }
                return #"{"passes":false,"corrections":"明 (ing) does not rhyme with 方 (ang)","checks":[{"group":1,"candidateWords":"明","pronunciation":"ing","partnerEvidence":"Line 3 方 (ang)","matches":false}]}"#
            }
            return "迎风雨 仍追向微光"
        }

        let binding = Binding(get: { song }, set: { song = $0 })
        pipeline.start(song: binding, only: song.lines[1].id, useFlowcy: false)
        try await wait(for: pipeline)

        XCTAssertTrue(repairCalled)
        XCTAssertNil(pipeline.error)
        XCTAssertEqual(song.lines[1].translated, "迎风雨 仍追向微光")
        XCTAssertEqual(MandarinRhyme.final(in: song.lines[1].translated), "ang")
        let report = try XCTUnwrap(song.lines[1].activeTimingReview(in: song.lines))
        // Still overflowing after passing rhyme check -> saved and marked auditionRecommended!
        XCTAssertEqual(report.status, .auditionRecommended)
        XCTAssertEqual(report.translatedSnapshot, "迎风雨 仍追向微光")
        let finalSegOverflow = report.hints.first { $0.isHardOverflow && $0.phraseIndex == 2 }
        XCTAssertEqual(finalSegOverflow?.overflowCount, 1)
        XCTAssertEqual(finalSegOverflow?.excerpt, "仍追向微光")
    }

    // MARK: - 4. Acceptance Criterion 3: Both Entry Points, Selection Stats, Mid-Run Neighbor Edit, Resume & Invalidation

    @MainActor func testBothEntryPointsSelectionStatsNeighborMutationResumeAndInvalidation() async throws {
        // Build a batch with:
        // Line 1 (Intro, Solo): Full timed line
        // Line 2 (Verse 1, Lead): Partial timed line (usable first phrase + missing endpoint second phrase)
        // Line 3 (Verse 1, Lead): Neighbor timed line participating in Line 2's baseline
        // Line 4 (Verse 2, Other): Untimed line
        let line1Words = [
            timed("Wait", 0.00, 0.24),
            timed("for", 0.28, 0.50),
            timed("me", 0.54, 0.80, space: false)
        ]
        let line2Words = [
            timed("Brave", 4.00, 4.16),
            timed("the", 4.19, 4.33),
            timed("storm", 4.36, 4.54),
            timed("keep", 4.94, nil),
            timed("on", 5.20, 5.45, space: false)
        ]
        let line3Words = [
            timed("Walk", 6.00, 6.26),
            timed("through", 6.30, 6.56),
            timed("the", 6.60, 6.86),
            timed("night", 6.90, 7.16, space: false)
        ]
        func makeSong() -> Song {
            var s = Song()
            s.target = "Chinese"
            s.lines = [
                LyricLine(original: "Wait for me", speaker: "Solo", section: "Intro", originalTiming: line1Words),
                LyricLine(original: "Brave the storm keep on", speaker: "Lead", section: "Verse 1", originalTiming: line2Words),
                LyricLine(original: "Walk through the night", speaker: "Lead", section: "Verse 1", originalTiming: line3Words),
                LyricLine(original: "No timing here", speaker: "Other", section: "Verse 2", originalTiming: nil)
            ]
            return s
        }

        // Verify selection summary matches analyzer (3 of 4 lines have usable timing cues).
        let template = makeSong()
        let allIDs = Set(template.lines.map(\.id))
        let summary = TimingRhythmAnalyzer.selectionSummary(for: allIDs, in: template.lines, targetLanguage: "Chinese")
        XCTAssertEqual(summary.selectedCount, 4)
        XCTAssertEqual(summary.usableTimingCount, 3)
        XCTAssertFalse(summary.usableLineIDs.contains(template.lines[3].id))

        // Shared deterministic mock responder for both Flowcy and Translation Team entry points.
        let respond: (String) -> String = { prompt in
            if prompt.contains("Determine emotions") { return "Warm and singable." }
            if prompt.contains("Plan the original song's") { return #"{"groups":[],"conflicts":[]}"# }
            if prompt.contains("Find every rhyme between line") {
                return #"{"syllables":4,"stress":"1010","rhymes":[]}"#
            }
            if prompt.contains("Independently verify this candidate") {
                return #"{"passes":true,"corrections":"No required rhyme groups","checks":[]}"#
            }
            if prompt.contains("Review this draft") {
                return "Fits local timing."
            }
            if prompt.contains("Current line 1:") {
                return #"{"segments":[{"id":1,"text":"等我回来","joiner":""}]}"# // 4 units > max 3 -> overflow hint!
            }
            if prompt.contains("Current line 2:") {
                return #"{"segments":[{"id":1,"text":"迎风雨","joiner":" "},{"id":2,"text":"前行","joiner":""}]}"#
            }
            if prompt.contains("Current line 3:") {
                return #"{"segments":[{"id":1,"text":"穿过黑夜","joiner":""}]}"#
            }
            return "无时间行"
        }

        // Entry Point A: Flowcy
        let storage = InMemoryTokenStorage()
        try storage.saveAccessToken("fixture")
        try storage.saveExpiresAt(.distantFuture)
        let suite = "test.timing.flowcy." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("text", forKey: FlowcyCapability.translation.key)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimingFlowcyFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        TimingFlowcyFixture.handler = respond
        let client = FlowcyClient(session: session, storage: storage, defaults: defaults)

        var flowcySong = makeSong()
        let flowcyBinding = Binding(get: { flowcySong }, set: { flowcySong = $0 })
        let flowcyPipeline = Pipeline(flowcy: client)
        flowcyPipeline.start(song: flowcyBinding, lines: Set(flowcySong.lines.map(\.id)), useFlowcy: true)
        try await wait(for: flowcyPipeline)

        // Entry Point B: Translation Team
        var teamSong = makeSong()
        let teamBinding = Binding(get: { teamSong }, set: { teamSong = $0 })
        let teamPipeline = Pipeline { _, prompt, _ in respond(prompt) }
        teamPipeline.start(song: teamBinding, lines: Set(teamSong.lines.map(\.id)), useFlowcy: false)
        try await wait(for: teamPipeline)

        XCTAssertNil(flowcyPipeline.error)
        XCTAssertNil(teamPipeline.error)
        XCTAssertEqual(flowcySong.lines.map(\.translated), teamSong.lines.map(\.translated))
        XCTAssertEqual(flowcySong.lines[0].activeTimingReview(in: flowcySong.lines)?.status, .auditionRecommended)
        XCTAssertEqual(teamSong.lines[0].activeTimingReview(in: teamSong.lines)?.status, .auditionRecommended)
        XCTAssertEqual(flowcySong.lines[1].activeTimingReview(in: flowcySong.lines)?.status, .verified)
        XCTAssertEqual(teamSong.lines[1].activeTimingReview(in: teamSong.lines)?.status, .verified)
        XCTAssertNil(flowcySong.lines[3].timingReview)
        XCTAssertNil(teamSong.lines[3].timingReview)

        // Manual edit invalidation: editing a translated line with rhythm hints immediately invalidates its old timing review.
        XCTAssertNotNil(teamSong.lines[0].activeTimingReview(in: teamSong.lines))
        teamSong.lines[0].translated = "快等我"
        XCTAssertNil(teamSong.lines[0].activeTimingReview(in: teamSong.lines))
        teamSong.invalidateStaleTimingReviews()
        XCTAssertNil(teamSong.lines[0].timingReview)

        // Mid-run neighbor timing edit & resume:
        // Translate lines 1, 2, 4. While line 2 is being translated, mutate line 3's originalTiming (line 2's participating neighbor).
        // Line 1 & Line 4 must finish; Line 2 must stay pending. Resuming recomputes Line 2 using current data while preserving Line 1.
        var resumeSong = makeSong()
        var mutatedNeighbor = false
        var line1TranslatedSnapshot = ""
        let resumeBinding = Binding(get: { resumeSong }, set: { resumeSong = $0 })
        let resumePipeline = Pipeline { _, prompt, step in
            if !mutatedNeighbor && step == "Line 2 · Draft" {
                mutatedNeighbor = true
                // Mutate participating neighbor (Line 3) timing mid-run!
                resumeSong.lines[2].originalTiming?[0].start = 6.10
                resumeSong.lines[2].originalTiming?[0].startSource = .manual
            }
            if step == "Line 1 · Revise" {
                line1TranslatedSnapshot = "等我吧"
                return #"{"segments":[{"id":1,"text":"等我吧","joiner":""}]}"#
            }
            return respond(prompt)
        }
        let targetBatch: Set<UUID> = [resumeSong.lines[0].id, resumeSong.lines[1].id, resumeSong.lines[3].id]
        resumePipeline.start(song: resumeBinding, lines: targetBatch, useFlowcy: false)
        try await wait(for: resumePipeline)

        XCTAssertTrue(mutatedNeighbor)
        XCTAssertEqual(resumeSong.lines[0].translated, "等我吧") // Completed!
        XCTAssertEqual(resumeSong.lines[1].translated, "") // Kept pending because neighbor timing changed!
        XCTAssertEqual(resumeSong.lines[3].translated, "无时间行") // Unaffected line continued and completed!
        let pausedJob = try XCTUnwrap(resumeSong.jobs.first)
        XCTAssertEqual(pausedJob.state, .failed)
        XCTAssertEqual(pausedJob.pendingIDs, [resumeSong.lines[1].id])
        XCTAssertFalse(pausedJob.needsRhymeResolution)
        XCTAssertTrue(resumePipeline.canRetryTranslation)

        // Resume job: recomputes only pending Line 2 from current timing data, leaving completed Line 1 untouched.
        resumePipeline.resume(pausedJob, song: resumeBinding)
        try await wait(for: resumePipeline)
        XCTAssertNil(resumePipeline.error)
        XCTAssertEqual(resumeSong.lines[0].translated, line1TranslatedSnapshot)
        XCTAssertEqual(resumeSong.lines[1].translated, "迎风雨 前行")
        XCTAssertNotNil(resumeSong.lines[1].activeTimingReview(in: resumeSong.lines))
        XCTAssertEqual(resumeSong.jobs.first?.state, .completed)
        XCTAssertTrue(resumeSong.jobs.first?.pendingIDs.isEmpty == true)
    }

    // MARK: - 5. Acceptance Criterion 4: Original-Speed A/B & Dangling Function Word Contrast

    func testOriginalSpeedABAndDanglingFunctionWordContrast() {
        let neighbor = baselineNeighbor(offset: 0)
        // Pre-pause capacity 3 (fast), post-pause capacity 4 with elongated final syllable.
        let words = [
            timed("Brave", 3.00, 3.16),
            timed("the", 3.19, 3.33),
            timed("storm", 3.36, 3.54),
            // 0.42s pause
            timed("still", 3.96, 4.20),
            timed("chase", 4.24, 4.48),
            timed("the", 4.52, 4.74),
            timed("light", 4.78, 5.62, space: false)
        ]
        let line = LyricLine(original: "Brave the storm, still chase the light", speaker: "Lead", section: "Verse 1", originalTiming: words)
        let analysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, line], targetLanguage: "Chinese")

        XCTAssertEqual(analysis.phrases.count, 2)
        XCTAssertEqual(analysis.phrases[0].recommendedCapacity?.max, 3)
        XCTAssertEqual(analysis.phrases[1].recommendedCapacity?.max, 4)
        XCTAssertTrue(analysis.phrases[1].possibleElongatedTail)

        // Version A: 「在风雨中／仍追着微光」 (4 + 5, rhymes on ang) -> flagged for overflow + squeezed tail.
        let versionA = TimingRhythmChecker.verify(
            segments: [
                TranslatedSegment(id: 1, text: "在风雨中", joiner: " "),
                TranslatedSegment(id: 2, text: "仍追着微光", joiner: "")
            ],
            analysis: analysis,
            targetLanguage: "Chinese"
        )
        XCTAssertEqual(MandarinRhyme.final(in: versionA.assembledLine), "ang")
        XCTAssertEqual(versionA.report.status, .auditionRecommended)
        XCTAssertTrue(versionA.report.hasHardOverflow)
        XCTAssertEqual(versionA.report.hints.first { $0.phraseIndex == 1 && $0.isHardOverflow }?.overflowCount, 1)
        XCTAssertEqual(versionA.report.hints.first { $0.phraseIndex == 2 && $0.isHardOverflow }?.overflowCount, 1)
        XCTAssertTrue(versionA.report.hints.contains { $0.kind == .squeezedElongatedTail })

        // Version B: 「迎风雨／仍追微光」 (3 + 4, rhymes on ang) -> passes cleanly!
        let versionB = TimingRhythmChecker.verify(
            segments: [
                TranslatedSegment(id: 1, text: "迎风雨", joiner: " "),
                TranslatedSegment(id: 2, text: "仍追微光", joiner: "")
            ],
            analysis: analysis,
            targetLanguage: "Chinese"
        )
        XCTAssertEqual(MandarinRhyme.final(in: versionB.assembledLine), "ang")
        XCTAssertEqual(versionB.report.status, .verified)
        XCTAssertTrue(versionB.report.hints.isEmpty)

        // Equal-length contrast: 「雨里的／微光仍亮」 (3 + 4) fits syllable counts exactly,
        // yet STILL flags the dangling 「的」 right before the pause for audition!
        let danglingContrast = TimingRhythmChecker.verify(
            segments: [
                TranslatedSegment(id: 1, text: "雨里的", joiner: " "),
                TranslatedSegment(id: 2, text: "微光仍亮", joiner: "")
            ],
            analysis: analysis,
            targetLanguage: "Chinese"
        )
        XCTAssertFalse(danglingContrast.report.hasHardOverflow)
        XCTAssertEqual(danglingContrast.report.status, .auditionRecommended)
        let danglingHint = danglingContrast.report.hints.first { $0.kind == .danglingFunctionWord }
        XCTAssertNotNil(danglingHint)
        XCTAssertEqual(danglingHint?.phraseIndex, 1)
        XCTAssertEqual(danglingHint?.excerpt, "雨里的")
        XCTAssertTrue(danglingHint?.message.contains("的") == true)

        // Ample-capacity line where a needed function word stays inside the same phrase as the words it connects to:
        // 4 + 4 capacity with 「在风雨中／仍追微光」 passes cleanly!
        let roomyWords = [
            timed("Through", 3.00, 3.24),
            timed("wind", 3.28, 3.52),
            timed("and", 3.56, 3.80),
            timed("rain", 3.84, 4.10),
            // 0.42s pause
            timed("still", 4.52, 4.76),
            timed("chase", 4.80, 5.04),
            timed("the", 5.08, 5.32),
            timed("light", 5.36, 5.62, space: false)
        ]
        let roomyLine = LyricLine(original: "Through wind and rain, still chase the light", speaker: "Lead", section: "Verse 1", originalTiming: roomyWords)
        let roomyAnalysis = TimingRhythmAnalyzer.analyzeLine(at: 1, in: [neighbor, roomyLine], targetLanguage: "Chinese")
        let keptFunctionWord = TimingRhythmChecker.verify(
            segments: [
                TranslatedSegment(id: 1, text: "在风雨中", joiner: " "),
                TranslatedSegment(id: 2, text: "仍追微光", joiner: "")
            ],
            analysis: roomyAnalysis,
            targetLanguage: "Chinese"
        )
        XCTAssertEqual(keptFunctionWord.report.status, .verified)
        XCTAssertTrue(keptFunctionWord.report.hints.isEmpty)
    }

    // MARK: - 6. Targeted Rhythm Revision, Unparseable Fallback, Mandatory Rhyme Failure & Cross-Line Continuity

    @MainActor func testTargetedRhythmRevisionAndUnparseableFallbackAndRhymeFailurePending() async throws {
        let neighbor = baselineNeighbor(offset: 0)
        let timedWords = [
            timed("Brave", 3.00, 3.16),
            timed("the", 3.19, 3.33),
            timed("storm", 3.36, 3.54),
            timed("still", 3.96, 4.20),
            timed("chase", 4.24, 4.48),
            timed("the", 4.52, 4.74),
            timed("light", 4.78, 5.62, space: false)
        ]

        // 1) Targeted rhythm revision fixes overflow in 1 pass -> final report becomes .verified.
        var song1 = Song()
        song1.target = "Chinese"
        song1.lines = [
            neighbor,
            LyricLine(original: "Brave the storm, still chase the light", speaker: "Lead", section: "Verse 1", originalTiming: timedWords)
        ]
        var rhythmReviseCount = 0
        let p1 = Pipeline { _, _, step in
            if step == "Direction" { return "Crisp singable Mandarin." }
            if step == "Rhyme plan" { return #"{"groups":[],"conflicts":[]}"# }
            if step.contains("Rhythm") && !step.contains("Rhythm revise") { return #"{"syllables":7,"stress":"1011101","rhymes":[]}"# }
            if step.contains("Draft") || step.contains("Revise") {
                return #"{"segments":[{"id":1,"text":"在风雨中","joiner":" "},{"id":2,"text":"仍追微光","joiner":""}]}"# // 4 > max 3!
            }
            if step.contains("Rhythm revise") {
                rhythmReviseCount += 1
                return #"{"segments":[{"id":1,"text":"迎风雨","joiner":" "},{"id":2,"text":"仍追微光","joiner":""}]}"# // Fixed to 3 + 4!
            }
            if step.contains("Review") { return "Trim phrase 1." }
            if step.contains("Rhyme check") { return #"{"passes":true,"corrections":"OK","checks":[]}"# }
            return "迎风雨 仍追微光"
        }
        let b1 = Binding(get: { song1 }, set: { song1 = $0 })
        p1.start(song: b1, only: song1.lines[1].id, useFlowcy: false)
        try await wait(for: p1)
        XCTAssertEqual(rhythmReviseCount, 1)
        XCTAssertEqual(song1.lines[1].translated, "迎风雨 仍追微光")
        XCTAssertEqual(song1.lines[1].activeTimingReview(in: song1.lines)?.status, .verified)

        // 2) Unparseable segmented response falls back to whole-line translation + rhyme verification and marks .unverified.
        var song2 = Song()
        song2.target = "Chinese"
        song2.lines = [
            neighbor,
            LyricLine(original: "Brave the storm, still chase the light", speaker: "Lead", section: "Verse 1", originalTiming: timedWords)
        ]
        let p2 = Pipeline { _, _, step in
            if step == "Direction" { return "Crisp singable Mandarin." }
            if step == "Rhyme plan" { return #"{"groups":[],"conflicts":[]}"# }
            if step.contains("Rhythm") { return #"{"syllables":7,"stress":"1011101","rhymes":[]}"# }
            if step == "Line 2 · Draft" { return "{broken json" }
            if step == "Line 2 · Draft fallback" { return "迎风雨仍追微光" }
            if step.contains("Review") { return "Looks natural." }
            if step.contains("Revise") { return "迎风雨仍追微光" }
            if step.contains("Rhyme check") { return #"{"passes":true,"corrections":"OK","checks":[]}"# }
            return "迎风雨仍追微光"
        }
        let b2 = Binding(get: { song2 }, set: { song2 = $0 })
        p2.start(song: b2, only: song2.lines[1].id, useFlowcy: false)
        try await wait(for: p2)
        XCTAssertNil(p2.error)
        XCTAssertEqual(song2.lines[1].translated, "迎风雨仍追微光")
        let fallbackReport = try XCTUnwrap(song2.lines[1].activeTimingReview(in: song2.lines))
        XCTAssertEqual(fallbackReport.status, .unverified)
        XCTAssertEqual(fallbackReport.hints.map(\.kind), [.timingUnverified])

        // 3) Mandatory rhyme still failing after 2 repairs keeps timed line pending and preserves previous translation.
        var song3 = Song()
        song3.target = "Chinese"
        song3.lines = [
            neighbor,
            LyricLine(original: "Brave the storm, still chase the light", speaker: "Lead", section: "Verse 1", translated: "旧译词", originalTiming: timedWords),
            LyricLine(original: "Far away", speaker: "Lead", section: "Verse 1", translated: "在远方", approved: true)
        ]
        let p3 = Pipeline { _, _, step in
            if step == "Direction" { return "Mandarin." }
            if step == "Rhyme plan" {
                return #"{"groups":[{"id":1,"lines":[2,3],"sound":"ang","kind":"end","anchor":"光"}],"conflicts":[]}"#
            }
            if step.contains("Rhythm") { return #"{"syllables":7,"stress":"1011101","rhymes":[{"words":"light / away","sound":"ang","relatedLines":[3]}]}"# }
            if step.contains("Draft") || step.contains("Revise") || step.contains("Rhyme repair") {
                return #"{"segments":[{"id":1,"text":"迎风雨","joiner":" "},{"id":2,"text":"追向黎明","joiner":""}]}"# // Always ends on ing!
            }
            if step.contains("Review") { return "Rhyme mismatch." }
            if step.contains("Rhyme check") {
                return #"{"passes":false,"corrections":"ing != ang","checks":[{"group":1,"candidateWords":"明","pronunciation":"ing","partnerEvidence":"Line 3 方 (ang)","matches":false}]}"#
            }
            return ""
        }
        let b3 = Binding(get: { song3 }, set: { song3 = $0 })
        p3.start(song: b3, only: song3.lines[1].id, useFlowcy: false)
        try await wait(for: p3)
        XCTAssertEqual(song3.lines[1].translated, "旧译词")
        XCTAssertEqual(song3.jobs.first?.pendingIDs, [song3.lines[1].id])
        XCTAssertEqual(song3.jobs.first?.state, .failed)
    }

    func testTokenizationDifferenceAlignmentAndCrossLineContinuity() {
        // Grouped Chinese subtitle tokens aligned back to original text with punctuation differences,
        // plus smooth cross-line continuity between adjacent lines of the same singer and section.
        let line1Words = [
            timed("迎着", 1.00, 1.44, space: false),
            timed("风雨", 1.48, 1.92, space: false)
        ]
        let line2Words = [
            timed("仍追", 2.00, 2.44, space: false), // Only 0.08s after line 1 -> continuous!
            timed("微光", 2.48, 2.94, space: false)
        ]
        let lines = [
            LyricLine(original: "迎着、风雨", speaker: "Lead", section: "Chorus", originalTiming: line1Words),
            LyricLine(original: "仍追微光！", speaker: "Lead", section: "Chorus", originalTiming: line2Words)
        ]
        let analyses = TimingRhythmAnalyzer.analyze(lines: lines, targetLanguage: "English")
        XCTAssertTrue(analyses[0].hasUsableTimingCues)
        XCTAssertTrue(analyses[1].hasUsableTimingCues)
        XCTAssertEqual(analyses[0].alignedWords.count, 2)
        XCTAssertEqual(analyses[0].alignedWords[0].originalRange?.substring(in: lines[0].original), "迎着")
        XCTAssertEqual(analyses[0].alignedWords[1].originalRange?.substring(in: lines[0].original), "风雨")
        XCTAssertTrue(analyses[0].continuesToNextLine)
        XCTAssertTrue(analyses[1].continuesFromPreviousLine)
    }
}
