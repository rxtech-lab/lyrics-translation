import Foundation
import NaturalLanguage

/// UTF-16 range inside a line's original text.
struct TextRange: Codable, Hashable, Sendable {
    var location: Int
    var length: Int

    var upperBound: Int { location + length }

    func substring(in text: String) -> String {
        let utf16 = text.utf16
        guard location >= 0, length >= 0, location + length <= utf16.count else { return "" }
        let start = utf16.index(utf16.startIndex, offsetBy: location)
        let end = utf16.index(start, offsetBy: length)
        return String(text[start..<end])
    }
}

/// Strength of timing evidence for a phrase or line.
enum TimingEvidenceStrength: String, Codable, Hashable, Sendable, Comparable {
    case unreliable
    case weak
    case moderate
    case strong

    private var rank: Int {
        switch self {
        case .unreliable: 0
        case .weak: 1
        case .moderate: 2
        case .strong: 3
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

    var label: String {
        switch self {
        case .strong: "Strong"
        case .moderate: "Moderate"
        case .weak: "Weak"
        case .unreliable: "Unreliable"
        }
    }
}

/// Delivery pace of a sung phrase relative to the singer's local baseline in the same section.
enum PhrasePace: String, Codable, Hashable, Sendable {
    case fast
    case normal
    case slow
    case unknown

    var label: String {
        switch self {
        case .fast: "Fast"
        case .normal: "Normal"
        case .slow: "Slow"
        case .unknown: "Uncertain"
        }
    }
}

/// Specific timing quality issue found during subtitle analysis.
enum TimingAnomaly: String, Codable, Hashable, Sendable {
    case missingEndpoint
    case reversedTiming
    case ambiguousOverlap
    case gapClosed
    case legacyZeroGap
    case interpolated
    case missingOriginalWords
    case unalignedText
    case lowSampleCount
    case unreliableReading
}

/// Recommended sung-unit capacity for one phrase segment.
struct PhraseCapacity: Codable, Hashable, Sendable {
    var min: Int
    var target: Int
    var max: Int
}

/// One aligned word from the saved karaoke timing mapped back to the original lyric text.
struct AlignedTimedWord: Codable, Hashable, Sendable {
    var wordIndex: Int
    var text: String
    var originalRange: TextRange?
    var start: Double?
    var end: Double?
    var startSource: TimedWord.EndpointSource?
    var endSource: TimedWord.EndpointSource?
    var timingTrack: Int?
    var pronunciationUnits: Int?
    var missingOriginalBefore: Bool
    var anomalies: [TimingAnomaly]

    var hasValidInterval: Bool {
        guard let start, let end, start.isFinite, end.isFinite, start >= 0, end >= start else { return false }
        return !anomalies.contains(.reversedTiming) && !anomalies.contains(.missingEndpoint)
    }

    var duration: Double? {
        guard hasValidInterval, let start, let end else { return nil }
        return end - start
    }
}

/// One numbered sung phrase inferred from word-level timings.
struct TimingPhrase: Codable, Hashable, Identifiable, Sendable {
    var id: Int { index }
    /// 1-based phrase number in original lyric order.
    var index: Int
    var originalText: String
    var originalRange: TextRange
    var wordIndices: [Int]
    var startTime: Double?
    var endTime: Double?
    /// Verified pause duration (seconds) after this phrase before the next phrase, if reliable.
    var pauseAfter: Double?
    var sourceUnits: Int?
    var pace: PhrasePace
    var possibleElongatedTail: Bool
    var recommendedCapacity: PhraseCapacity?
    var evidenceStrength: TimingEvidenceStrength
    var anomalies: [TimingAnomaly]
    /// True only when timing, source reading, and capacity bounds are reliable enough to report exact syllable overflow.
    var canCheckHardCapacity: Bool

    var duration: Double? {
        guard let startTime, let endTime, endTime >= startTime else { return nil }
        return endTime - startTime
    }

    var timeWindowLabel: String? {
        guard let startTime, let endTime else { return nil }
        return "\(KaraokeClock.display(startTime))–\(KaraokeClock.display(endTime))"
    }
}

/// Snapshot of every input that participated in a line's timing analysis, used for write-back staleness checks and invalidation.
struct TimingInputSnapshot: Codable, Hashable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        var lineID: UUID
        var original: String
        var originalTiming: [TimedWord]?
        var speaker: String?
        var section: String?
        var orderIndex: Int
    }

    var targetLineID: UUID
    var entries: [Entry]
    /// Immediate previous and next line IDs in the song at analysis time to detect adjacency changes.
    var previousLineID: UUID?
    var nextLineID: UUID?
    /// Optional non-participating nearby lines whose unattributed timing overlapped this line at analysis time.
    var overlapEntries: [Entry]? = nil

    static func capture(
        targetIndex: Int,
        participatingIndices: [Int],
        overlapIndices: [Int] = [],
        in lines: [LyricLine]
    ) -> TimingInputSnapshot {
        let unique = Array(Set(participatingIndices)).sorted()
        let participatingSet = Set(unique)
        let extraOverlap = Array(Set(overlapIndices).subtracting(participatingSet)).sorted()

        func makeEntry(_ idx: Int) -> Entry? {
            guard lines.indices.contains(idx) else { return nil }
            let line = lines[idx]
            return Entry(
                lineID: line.id,
                original: line.original,
                originalTiming: line.originalTiming,
                speaker: line.speaker,
                section: line.section,
                orderIndex: idx
            )
        }

        let entries = unique.compactMap(makeEntry)
        let overlap = extraOverlap.compactMap(makeEntry)
        return TimingInputSnapshot(
            targetLineID: lines[targetIndex].id,
            entries: entries,
            previousLineID: targetIndex > 0 ? lines[targetIndex - 1].id : nil,
            nextLineID: targetIndex + 1 < lines.count ? lines[targetIndex + 1].id : nil,
            overlapEntries: overlap.isEmpty ? nil : overlap
        )
    }

    /// Verifies by line ID that the exact participating neighbor set, their text/timing/speaker/section,
    /// immediate adjacency, and any unattributed cross-line overlap neighbors remain unchanged.
    func matchesCurrent(lines: [LyricLine]) -> Bool {
        var indexByID: [UUID: Int] = [:]
        for (idx, line) in lines.enumerated() { indexByID[line.id] = idx }
        guard let currentTargetIndex = indexByID[targetLineID] else { return false }
        let currentPrev = currentTargetIndex > 0 ? lines[currentTargetIndex - 1].id : nil
        let currentNext = currentTargetIndex + 1 < lines.count ? lines[currentTargetIndex + 1].id : nil
        guard currentPrev == previousLineID, currentNext == nextLineID else { return false }

        // Require the current participating neighbor set (same section & same speaker within ±neighborWindow)
        // to match the captured set in exact order so newly joining/leaving lines invalidate the snapshot.
        let currentParticipatingIndices = TimingRhythmAnalyzer.participatingNeighborIndices(for: currentTargetIndex, in: lines)
        let currentParticipatingIDs = currentParticipatingIndices.map { lines[$0].id }
        guard currentParticipatingIDs == entries.map(\.lineID) else { return false }

        for (idx, entry) in zip(currentParticipatingIndices, entries) {
            let line = lines[idx]
            guard line.original == entry.original,
                  line.originalTiming == entry.originalTiming,
                  line.speaker == entry.speaker,
                  line.section == entry.section else {
                return false
            }
        }

        // Also check whether unattributed cross-line overlap neighbors outside the participating set changed.
        let currentOverlapIndices = TimingRhythmAnalyzer.unattributedOverlapNeighborIndices(
            for: currentTargetIndex,
            excluding: Set(currentParticipatingIndices),
            in: lines
        )
        let expectedOverlap = overlapEntries ?? []
        guard currentOverlapIndices.map({ lines[$0].id }) == expectedOverlap.map(\.lineID) else { return false }
        for (idx, entry) in zip(currentOverlapIndices, expectedOverlap) {
            let line = lines[idx]
            guard line.original == entry.original,
                  line.originalTiming == entry.originalTiming,
                  line.speaker == entry.speaker,
                  line.section == entry.section else {
                return false
            }
        }

        return true
    }

    var participatingLineIDs: Set<UUID> {
        Set(entries.map(\.lineID)).union((overlapEntries ?? []).map(\.lineID))
    }
}

/// Complete timing-derived rhythm analysis attached to one original lyric line.
struct LineRhythmAnalysis: Codable, Hashable, Sendable {
    var lineID: UUID
    /// 1-based line number in the song.
    var lineNumber: Int
    var original: String
    var originalTiming: [TimedWord]?
    var speaker: String?
    var section: String?
    var alignedWords: [AlignedTimedWord]
    var phrases: [TimingPhrase]
    var continuesFromPreviousLine: Bool
    var continuesToNextLine: Bool
    var localMedianGap: Double?
    var localMedianSecondsPerUnit: Double?
    var gapSampleCount: Int
    var rateSampleCount: Int
    var evidenceStrength: TimingEvidenceStrength
    var anomalies: [TimingAnomaly]
    var basis: TimingInputSnapshot

    /// Whether this line has usable timing cues for segmented translation.
    var hasUsableTimingCues: Bool {
        !phrases.isEmpty && phrases.contains { $0.startTime != nil && $0.endTime != nil && $0.evidenceStrength != .unreliable }
    }
}

/// One translated phrase returned by the model in segmented mode.
struct TranslatedSegment: Codable, Hashable, Sendable {
    var id: Int
    var text: String
    var joiner: String?

    enum CodingKeys: String, CodingKey { case id, text, joiner }

    init(id: Int, text: String, joiner: String? = nil) {
        self.id = id
        self.text = text
        self.joiner = joiner
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let parsedID = LenientJSON.int(c, .id) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Missing segment id"))
        }
        id = parsedID
        text = try c.decode(String.self, forKey: .text)
        joiner = try c.decodeIfPresent(String.self, forKey: .joiner)
    }
}

struct SegmentedTranslationResponse: Decodable, Sendable {
    var segments: [TranslatedSegment]
}

/// A single actionable rhythm or audition hint shown in the line review card.
struct RhythmHint: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case syllableOverflow
        case fastCrowded
        case danglingFunctionWord
        case weakWordOnElongatedTail
        case squeezedElongatedTail
        case lowConfidenceAudition
        case timingUnverified
    }

    var id = UUID()
    var phraseIndex: Int?
    var kind: Kind
    var excerpt: String
    var startTime: Double?
    var endTime: Double?
    var overflowCount: Int?
    var message: String

    var isHardOverflow: Bool { kind == .syllableOverflow && (overflowCount ?? 0) > 0 }

    var timeWindowLabel: String? {
        guard let startTime, let endTime else { return nil }
        return "\(KaraokeClock.display(startTime))–\(KaraokeClock.display(endTime))"
    }
}

/// Final rhythm verification report saved alongside a line's translation.
struct TimingReviewReport: Codable, Hashable, Sendable {
    enum Status: String, Codable, Hashable, Sendable {
        case verified
        case auditionRecommended
        case unverified

        var title: String {
            switch self {
            case .verified: "Timing verified"
            case .auditionRecommended: "Audition recommended"
            case .unverified: "Timing unverified"
            }
        }
    }

    struct PhraseResult: Codable, Hashable, Identifiable, Sendable {
        var id: Int { index }
        var index: Int
        var originalText: String
        var translatedText: String
        var startTime: Double?
        var endTime: Double?
        var pauseAfter: Double?
        var pace: PhrasePace
        var possibleElongatedTail: Bool
        var recommendedCapacity: PhraseCapacity?
        var actualUnits: Int?
        var evidenceStrength: TimingEvidenceStrength

        var timeWindowLabel: String? {
            guard let startTime, let endTime else { return nil }
            return "\(KaraokeClock.display(startTime))–\(KaraokeClock.display(endTime))"
        }
    }

    var status: Status
    var phrases: [PhraseResult]
    var hints: [RhythmHint]
    var summary: String
    /// Exact translated text this report was computed from; any mismatch invalidates the report.
    var translatedSnapshot: String
    /// Timing/source/neighbor inputs used to produce this report; any change invalidates the report.
    var basis: TimingInputSnapshot

    var hasHardOverflow: Bool { hints.contains(where: \.isHardOverflow) }

    func isValid(for line: LyricLine, in lines: [LyricLine]) -> Bool {
        guard line.translated == translatedSnapshot, !line.translated.isEmpty else { return false }
        return basis.matchesCurrent(lines: lines)
    }
}

// MARK: - Pronunciation Units

enum PronunciationUnits {
    static func isJapanese(text: String, languageHint: String = "", trackText: String = "") -> Bool {
        let hint = languageHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !hint.isEmpty {
            if ["japanese", "ja", "ja-jp", "日本語", "日文", "日语", "日語"].contains(hint) {
                return true
            }
            // Respect explicit non-Japanese language hints so a Japanese source track never overrides
            // Mandarin, English, Korean, or other target-language verification.
            return false
        }
        return JapaneseMeter.isJapanese(text, trackText: trackText)
    }

    static func isMandarin(languageHint: String) -> Bool {
        MandarinRhyme.isMandarin(languageHint)
    }

    /// Deterministic pronunciation-unit count:
    /// - Japanese: morae via `JapaneseMeter.morae` (long vowels `ー` count as their own mora).
    /// - Mandarin / Han: 1 sung syllable per Han character (nil if unreadable digits/symbols appear).
    /// - Korean: 1 syllable per Hangul block.
    /// - English / Latin spaced scripts: estimated spoken syllables per word (nil for vowelless tokens,
    ///   ambiguous all-caps acronyms like `TV`/`VIP`, or unsupported non-Latin alphabetic scripts).
    static func count(for text: String, languageHint: String = "", trackText: String = "") -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        // Digits have ambiguous spoken syllable counts across languages.
        if trimmed.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) {
            return nil
        }
        let cleaned = stripNonSpokenPunctuation(trimmed)
        guard !cleaned.isEmpty else { return 0 }

        if isJapanese(text: cleaned, languageHint: languageHint, trackText: trackText) {
            if let morae = JapaneseMeter.morae(for: cleaned, trackText: trackText.isEmpty ? cleaned : trackText) {
                return morae.count
            }
            return nil
        }

        var total = 0
        var latinBuffer = ""
        func flushLatin() -> Bool {
            guard !latinBuffer.isEmpty else { return true }
            guard let syllables = englishWordSyllables(latinBuffer) else { return false }
            total += syllables
            latinBuffer = ""
            return true
        }

        for scalar in cleaned.unicodeScalars {
            if isHan(scalar) || isHangul(scalar) {
                guard flushLatin() else { return nil }
                total += 1
            } else if isLatinLetter(scalar) || scalar == "'" || scalar == "\u{2019}" {
                latinBuffer.unicodeScalars.append(scalar)
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) {
                guard flushLatin() else { return nil }
            } else {
                // Non-Latin alphabetic scripts without a dedicated counter (e.g. Cyrillic, Greek, Arabic, Kana
                // inside non-Japanese targets) or symbols make the pronunciation count unreliable.
                return nil
            }
        }
        guard flushLatin() else { return nil }
        return total > 0 ? total : nil
    }

    /// Estimates English/Latin spoken syllables for a single word token.
    /// Returns `nil` for ambiguous all-caps acronyms (e.g. `TV`, `VIP`), vowelless tokens, or non-Latin text.
    static func englishWordSyllables(_ raw: String) -> Int? {
        let rawLetters = raw.filter { $0.isLetter }
        guard !rawLetters.isEmpty else { return 0 }
        guard rawLetters.unicodeScalars.allSatisfy(isLatinLetter) else { return nil }

        // Ambiguous all-caps acronyms (e.g. "TV", "VIP", "USA") may be spelled out letter by letter.
        if rawLetters.count >= 2 && rawLetters.allSatisfy(\.isUppercase) {
            return nil
        }

        let word = rawLetters.lowercased()
        let vowels: Set<Character> = Set("aeiouyàáâãäåèéêëìíîïòóôõöùúûü")
        let chars = Array(word)
        var groups = 0
        var inVowel = false
        for ch in chars {
            let isV = vowels.contains(ch)
            if isV && !inVowel { groups += 1 }
            inVowel = isV
        }

        // Vowelless tokens (e.g. "tv", "dj", "hmm", "psst") have ambiguous sung syllable counts.
        guard groups > 0 else { return nil }
        if word.count <= 2 { return 1 }

        // Silent trailing 'e' unless consonant + 'le' (e.g. "little", "unbelievable").
        if word.hasSuffix("e"), groups > 1 {
            let isConsonantLE: Bool = {
                guard chars.count >= 3, chars[chars.count - 2] == "l" else { return false }
                return !vowels.contains(chars[chars.count - 3])
            }()
            if !isConsonantLE && !word.hasSuffix("ee") && !word.hasSuffix("ye") && !word.hasSuffix("oe") {
                groups -= 1
            }
        }

        // Silent '-ed' unless preceded by 't' or 'd' (or consonant + 'l' as in "battled").
        if word.hasSuffix("ed"), chars.count >= 4, groups > 1 {
            let before = chars[chars.count - 3]
            if before != "t" && before != "d" && before != "l" {
                groups -= 1
            }
        }

        // Split common hiatus patterns like "ia", "io", "eo", "iu", "ua", "uo", "ie" in multisyllabic words
        // (e.g. "celebration" = 4 via -tion, "radio" = 3, "quiet" = 2).
        for i in 0..<(chars.count - 1) {
            let pair = String([chars[i], chars[i + 1]])
            if ["ia", "io", "eo", "iu", "ua", "uo", "ie"].contains(pair) {
                let prev = i > 0 ? chars[i - 1] : Character(" ")
                if pair == "ie" {
                    if i + 2 < chars.count && chars[i + 2] == "t" { groups += 1 } // quiet, diet
                } else if pair == "ia" && ["t", "c", "s"].contains(prev) {
                    continue
                } else if pair == "io" {
                    // Exclude -tion, -sion, -cion, -cious, -tious, -gion, -shion, -llion.
                    let isShion = prev == "h" && i >= 2 && chars[i - 2] == "s"
                    let isLlion = prev == "l" && i >= 2 && chars[i - 2] == "l"
                    if ["t", "s", "c", "g"].contains(prev) || isShion || isLlion {
                        continue
                    }
                    groups += 1
                } else if pair == "ua" && prev == "q" {
                    continue
                } else {
                    groups += 1
                }
            }
        }

        return max(1, groups)
    }

    private static func stripNonSpokenPunctuation(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static func isLatinLetter(_ scalar: UnicodeScalar) -> Bool {
        guard CharacterSet.letters.contains(scalar) else { return false }
        switch scalar.value {
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0x1E00...0x1EFF:
            return true
        default:
            return false
        }
    }

    fileprivate static func isHan(_ scalar: UnicodeScalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value)
            || (0xF900...0xFAFF).contains(scalar.value)
            || (0x20000...0x2FFFF).contains(scalar.value)
    }

    fileprivate static func isHangul(_ scalar: UnicodeScalar) -> Bool {
        (0xAC00...0xD7AF).contains(scalar.value)
    }
}

// MARK: - Analyzer

/// Standalone analyzer that aligns saved word timings back to the original lyric text,
/// detects phrase breaks, local pacing, possible elongated tails, capacity ranges, and evidence strength.
enum TimingRhythmAnalyzer {
    private static let phrasePunctuation = CharacterSet(charactersIn: ",，、;；:：.。!！?？—…/／")
    private static let terminalPunctuation = CharacterSet(charactersIn: ".。!！?？")
    private static let neighborWindow = 8

    /// Summary used by the line-selection UI and pipeline to report how many selected lines have usable timing cues.
    struct SelectionSummary: Hashable, Sendable {
        var selectedCount: Int
        var usableTimingCount: Int
        var usableLineIDs: Set<UUID>
    }

    static func selectionSummary(for selectedIDs: Set<UUID>, in lines: [LyricLine], targetLanguage: String = "") -> SelectionSummary {
        let analyses = analyze(lines: lines, targetLanguage: targetLanguage)
        var usable: Set<UUID> = []
        var selected = 0
        for analysis in analyses where selectedIDs.contains(analysis.lineID) {
            selected += 1
            if analysis.hasUsableTimingCues { usable.insert(analysis.lineID) }
        }
        return SelectionSummary(selectedCount: selected, usableTimingCount: usable.count, usableLineIDs: usable)
    }

    /// Analyze every line in a song using each line's same-section, same-speaker neighborhood.
    static func analyze(lines: [LyricLine], targetLanguage: String = "") -> [LineRhythmAnalysis] {
        let trackText = lines.map(\.original).joined(separator: "\n")
        var prealigned = lines.indices.map { idx in
            prealign(line: lines[idx], trackText: trackText)
        }
        let overlapNeighbors = detectCrossLineOverlaps(lines: lines, prealigned: &prealigned, indices: Array(lines.indices))
        return lines.indices.map { idx in
            buildLineAnalysis(
                at: idx,
                lines: lines,
                prealigned: prealigned,
                overlapNeighbors: overlapNeighbors[idx] ?? [],
                trackText: trackText,
                targetLanguage: targetLanguage
            )
        }
    }

    /// Analyze a single line in context of the song's lines (or a subset containing its neighbors).
    static func analyzeLine(at index: Int, in lines: [LyricLine], targetLanguage: String = "") -> LineRhythmAnalysis {
        let trackText = lines.map(\.original).joined(separator: "\n")
        let low = max(0, index - neighborWindow)
        let high = min(lines.count - 1, index + neighborWindow)
        let windowIndices = low <= high ? Array(low...high) : []
        var prealigned = lines.indices.map { _ in
            PrealignedLine(words: [], origNorm: [], alignedCoverage: 0, allLegacyZeroGaps: false, lineAnomalies: [])
        }
        for idx in windowIndices {
            prealigned[idx] = prealign(line: lines[idx], trackText: trackText)
        }
        let overlapNeighbors = detectCrossLineOverlaps(lines: lines, prealigned: &prealigned, indices: windowIndices)
        return buildLineAnalysis(
            at: index,
            lines: lines,
            prealigned: prealigned,
            overlapNeighbors: overlapNeighbors[index] ?? [],
            trackText: trackText,
            targetLanguage: targetLanguage
        )
    }

    // MARK: Prealignment & Timing Inspection

    private struct NormalizedChar {
        let value: Character
        let utf16Location: Int
        let utf16Length: Int
    }

    private struct PrealignedLine {
        var words: [AlignedTimedWord]
        var origNorm: [NormalizedChar]
        var alignedCoverage: Double
        var allLegacyZeroGaps: Bool
        var lineAnomalies: [TimingAnomaly]
    }

    private static func normalizedChars(in text: String) -> [NormalizedChar] {
        var result: [NormalizedChar] = []
        var utf16Offset = 0
        for ch in text {
            let len = ch.utf16.count
            let compat = String(ch).precomposedStringWithCompatibilityMapping.lowercased()
            let scalars = compat.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            if !scalars.isEmpty {
                for s in scalars {
                    result.append(NormalizedChar(value: Character(s), utf16Location: utf16Offset, utf16Length: len))
                }
            }
            utf16Offset += len
        }
        return result
    }

    private static func normalizedString(_ text: String) -> [Character] {
        let compat = text.precomposedStringWithCompatibilityMapping.lowercased()
        return compat.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init)
    }

    private static func prealign(line: LyricLine, trackText: String) -> PrealignedLine {
        let origNorm = normalizedChars(in: line.original)
        guard let saved = line.originalTiming, !saved.isEmpty else {
            return PrealignedLine(words: [], origNorm: origNorm, alignedCoverage: 0, allLegacyZeroGaps: false, lineAnomalies: [])
        }
        guard !origNorm.isEmpty else {
            return PrealignedLine(words: [], origNorm: origNorm, alignedCoverage: 0, allLegacyZeroGaps: false, lineAnomalies: [.unalignedText])
        }

        // Sequential alignment allowing punctuation, spacing, and tokenization differences.
        var cursor = 0
        var matchedCharCount = 0
        var alignedWords: [AlignedTimedWord] = []
        var lineAnomalies: Set<TimingAnomaly> = []

        // Precompute word-level readings for Japanese kanji lines so single-character tokens get context-aware readings.
        let isJapaneseLine = JapaneseMeter.isJapanese(line.original, trackText: trackText)
        let japaneseLineReadings: [String?]? = isJapaneseLine
            ? TimedWord.pronunciations(for: [saved], style: .hiragana, languageHint: .japanese, trackText: trackText).first
            : nil

        for (wIdx, word) in saved.enumerated() {
            let tokenChars = normalizedString(word.text)
            var matchedRange: TextRange?
            var missingBefore = false
            var anomalies: Set<TimingAnomaly> = []

            if !tokenChars.isEmpty && cursor < origNorm.count {
                // Search from cursor forward for exact subsequence match of tokenChars.
                let maxSearch = min(origNorm.count - tokenChars.count, cursor + max(16, tokenChars.count * 4))
                var foundAt: Int?
                if cursor <= maxSearch {
                    for pos in cursor...maxSearch {
                        var ok = true
                        for offset in 0..<tokenChars.count {
                            if origNorm[pos + offset].value != tokenChars[offset] { ok = false; break }
                        }
                        if ok { foundAt = pos; break }
                    }
                }
                if let pos = foundAt {
                    if pos > cursor {
                        missingBefore = true
                        anomalies.insert(.missingOriginalWords)
                        lineAnomalies.insert(.missingOriginalWords)
                    }
                    let first = origNorm[pos]
                    let last = origNorm[pos + tokenChars.count - 1]
                    matchedRange = TextRange(location: first.utf16Location, length: (last.utf16Location + last.utf16Length) - first.utf16Location)
                    cursor = pos + tokenChars.count
                    matchedCharCount += tokenChars.count
                } else {
                    anomalies.insert(.unalignedText)
                    lineAnomalies.insert(.unalignedText)
                }
            } else if tokenChars.isEmpty {
                // Pure punctuation timed word; ignore for text alignment.
                continue
            } else {
                anomalies.insert(.unalignedText)
                lineAnomalies.insert(.unalignedText)
            }

            // Validate start/end timestamps.
            let validStart = word.start.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let validEnd = word.end.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            if (word.start != nil && validStart == nil) || (word.end != nil && validEnd == nil) {
                anomalies.insert(.reversedTiming)
                lineAnomalies.insert(.reversedTiming)
            }
            if let s = validStart, let e = validEnd {
                if e < s {
                    anomalies.insert(.reversedTiming)
                    lineAnomalies.insert(.reversedTiming)
                }
            } else {
                anomalies.insert(.missingEndpoint)
                if validStart != nil || validEnd != nil {
                    lineAnomalies.insert(.missingEndpoint)
                }
            }

            if word.startSource == .interpolated || word.endSource == .interpolated {
                anomalies.insert(.interpolated)
                lineAnomalies.insert(.interpolated)
            }
            if word.endSource == .gapClosed {
                anomalies.insert(.gapClosed)
                lineAnomalies.insert(.gapClosed)
            }

            let units: Int?
            if isJapaneseLine, let readings = japaneseLineReadings, readings.indices.contains(wIdx),
               let reading = readings[wIdx], !reading.isEmpty {
                units = PronunciationUnits.count(for: reading, languageHint: "Japanese", trackText: trackText)
            } else {
                units = PronunciationUnits.count(for: word.text, trackText: trackText)
            }
            if units == nil {
                anomalies.insert(.unreliableReading)
            }

            alignedWords.append(AlignedTimedWord(
                wordIndex: wIdx,
                text: word.text,
                originalRange: matchedRange,
                start: validStart,
                end: validEnd,
                startSource: word.startSource,
                endSource: word.endSource,
                timingTrack: word.timingTrack,
                pronunciationUnits: units,
                missingOriginalBefore: missingBefore,
                anomalies: Array(anomalies).sorted { $0.rawValue < $1.rawValue }
            ))
        }

        // Check trailing omitted original text.
        if cursor < origNorm.count && matchedCharCount > 0 {
            lineAnomalies.insert(.missingOriginalWords)
        }

        // Detect ALL intra-line overlaps (adjacent AND non-adjacent, including across omitted/unaligned words).
        if alignedWords.count >= 2 {
            for i in 0..<(alignedWords.count - 1) {
                let first = alignedWords[i]
                guard first.start != nil || first.end != nil else { continue }
                for j in (i + 1)..<alignedWords.count {
                    let later = alignedWords[j]
                    guard later.start != nil || later.end != nil else { continue }

                    var overlap = false
                    if let s1 = first.start, let s2 = later.start, s2 < s1 - 0.005 {
                        overlap = true
                    }
                    if let e1 = first.end, let s2 = later.start, e1 > s2 + 0.02 {
                        overlap = true
                    }
                    if let s1 = first.start, let e1 = first.end, let s2 = later.start, let e2 = later.end,
                       e1 >= s1, e2 >= s2, min(e1, e2) - max(s1, s2) > 0.02 {
                        overlap = true
                    }
                    if overlap {
                        appendAnomaly(.ambiguousOverlap, to: &alignedWords[i])
                        appendAnomaly(.ambiguousOverlap, to: &alignedWords[j])
                        lineAnomalies.insert(.ambiguousOverlap)
                    }
                }
            }
        }

        // Detect adjacent legacy unknown zero-gaps (only when no overlap or omitted words separate them).
        var totalLegacyBoundaries = 0
        var legacyZeroBoundaries = 0
        if alignedWords.count >= 2 {
            for i in 0..<(alignedWords.count - 1) {
                let prev = alignedWords[i]
                let curr = alignedWords[i + 1]
                guard prev.originalRange != nil, curr.originalRange != nil,
                      !curr.missingOriginalBefore,
                      !prev.anomalies.contains(.ambiguousOverlap),
                      !curr.anomalies.contains(.ambiguousOverlap),
                      let pe = prev.end, let cs = curr.start,
                      prev.hasValidInterval, curr.hasValidInterval else { continue }
                let gap = cs - pe
                if prev.endSource == nil && curr.startSource == nil {
                    totalLegacyBoundaries += 1
                    if abs(gap) <= 0.015 {
                        legacyZeroBoundaries += 1
                        appendAnomaly(.legacyZeroGap, to: &alignedWords[i])
                        lineAnomalies.insert(.legacyZeroGap)
                    }
                }
            }
        }

        let allLegacyZeroGaps = totalLegacyBoundaries >= 2 && legacyZeroBoundaries == totalLegacyBoundaries
        let coverage = Double(matchedCharCount) / Double(origNorm.count)
        return PrealignedLine(
            words: alignedWords,
            origNorm: origNorm,
            alignedCoverage: coverage,
            allLegacyZeroGaps: allLegacyZeroGaps,
            lineAnomalies: Array(lineAnomalies).sorted { $0.rawValue < $1.rawValue }
        )
    }

    private static func appendAnomaly(_ anomaly: TimingAnomaly, to word: inout AlignedTimedWord) {
        if !word.anomalies.contains(anomaly) {
            word.anomalies.append(anomaly)
            word.anomalies.sort { $0.rawValue < $1.rawValue }
        }
    }

    private static func hasDistinctSpeakerAttribution(_ a: LyricLine, _ b: LyricLine) -> Bool {
        let sa = normalizedTag(a.speaker)
        let sb = normalizedTag(b.speaker)
        return !sa.isEmpty && !sb.isEmpty && sa != sb
    }

    /// Detects unattributed cross-line overlaps among nearby lines (when two lines do NOT have distinct non-empty
    /// speaker labels), degrading only the overlapping words/phrases while leaving reliable words intact.
    private static func detectCrossLineOverlaps(
        lines: [LyricLine],
        prealigned: inout [PrealignedLine],
        indices: [Int]
    ) -> [Int: [Int]] {
        var overlapNeighbors: [Int: Set<Int>] = [:]
        guard indices.count >= 2 else { return [:] }
        for aPos in 0..<(indices.count - 1) {
            let a = indices[aPos]
            guard !prealigned[a].words.isEmpty else { continue }
            for bPos in (aPos + 1)..<indices.count {
                let b = indices[bPos]
                guard b - a <= neighborWindow else { break }
                guard !prealigned[b].words.isEmpty else { continue }
                guard !hasDistinctSpeakerAttribution(lines[a], lines[b]) else { continue }

                var linePairOverlapped = false
                for waIdx in prealigned[a].words.indices {
                    let wa = prealigned[a].words[waIdx]
                    guard let sa = wa.start, let ea = wa.end, ea >= sa else { continue }
                    for wbIdx in prealigned[b].words.indices {
                        let wb = prealigned[b].words[wbIdx]
                        guard let sb = wb.start, let eb = wb.end, eb >= sb else { continue }
                        if min(ea, eb) - max(sa, sb) > 0.02 {
                            appendAnomaly(.ambiguousOverlap, to: &prealigned[a].words[waIdx])
                            appendAnomaly(.ambiguousOverlap, to: &prealigned[b].words[wbIdx])
                            if !prealigned[a].lineAnomalies.contains(.ambiguousOverlap) {
                                prealigned[a].lineAnomalies.append(.ambiguousOverlap)
                            }
                            if !prealigned[b].lineAnomalies.contains(.ambiguousOverlap) {
                                prealigned[b].lineAnomalies.append(.ambiguousOverlap)
                            }
                            linePairOverlapped = true
                        }
                    }
                }
                if linePairOverlapped {
                    overlapNeighbors[a, default: []].insert(b)
                    overlapNeighbors[b, default: []].insert(a)
                }
            }
        }
        return overlapNeighbors.mapValues { Array($0).sorted() }
    }

    /// Lightweight helper used by `TimingInputSnapshot.matchesCurrent` to detect non-participating nearby lines
    /// whose raw timed intervals overlap `targetIndex` without distinct speaker attribution.
    static func unattributedOverlapNeighborIndices(
        for targetIndex: Int,
        excluding excluded: Set<Int>,
        in lines: [LyricLine]
    ) -> [Int] {
        guard lines.indices.contains(targetIndex),
              let targetWords = lines[targetIndex].originalTiming, !targetWords.isEmpty else { return [] }
        let targetSpans = targetWords.compactMap { w -> (Double, Double)? in
            guard let s = w.start, let e = w.end, s.isFinite, e.isFinite, s >= 0, e >= s else { return nil }
            return (s, e)
        }
        guard !targetSpans.isEmpty else { return [] }

        let low = max(0, targetIndex - neighborWindow)
        let high = min(lines.count - 1, targetIndex + neighborWindow)
        var result: [Int] = []
        for idx in low...high where idx != targetIndex && !excluded.contains(idx) {
            guard !hasDistinctSpeakerAttribution(lines[targetIndex], lines[idx]),
                  let otherWords = lines[idx].originalTiming, !otherWords.isEmpty else { continue }
            var overlaps = false
            outer: for ow in otherWords {
                guard let sb = ow.start, let eb = ow.end, sb.isFinite, eb.isFinite, sb >= 0, eb >= sb else { continue }
                for (sa, ea) in targetSpans {
                    if min(ea, eb) - max(sa, sb) > 0.02 {
                        overlaps = true
                        break outer
                    }
                }
            }
            if overlaps { result.append(idx) }
        }
        return result
    }

    // MARK: Neighbor Scope & Local Medians

    private static func normalizedTag(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func participatingNeighborIndices(for index: Int, in lines: [LyricLine]) -> [Int] {
        guard lines.indices.contains(index) else { return [] }
        let targetSection = normalizedTag(lines[index].section)
        let targetSpeaker = normalizedTag(lines[index].speaker)
        let low = max(0, index - neighborWindow)
        let high = min(lines.count - 1, index + neighborWindow)
        var result: [Int] = []
        for idx in low...high {
            if idx == index {
                result.append(idx)
                continue
            }
            let sameSection = normalizedTag(lines[idx].section) == targetSection
            let sameSpeaker = normalizedTag(lines[idx].speaker) == targetSpeaker
            let hasTiming = !(lines[idx].originalTiming?.isEmpty ?? true)
            if sameSection && sameSpeaker && hasTiming {
                result.append(idx)
            }
        }
        return result
    }

    private static func isReliableBoundary(prev: AlignedTimedWord, next: AlignedTimedWord) -> Bool {
        guard prev.originalRange != nil, next.originalRange != nil,
              !next.missingOriginalBefore,
              prev.hasValidInterval, next.hasValidInterval,
              prev.end != nil, next.start != nil else { return false }
        let disqualifying: Set<TimingAnomaly> = [.missingEndpoint, .reversedTiming, .ambiguousOverlap, .gapClosed, .interpolated, .legacyZeroGap]
        if prev.anomalies.contains(where: { disqualifying.contains($0) }) { return false }
        if next.anomalies.contains(.ambiguousOverlap) || next.anomalies.contains(.reversedTiming) || next.anomalies.contains(.missingEndpoint) || next.anomalies.contains(.interpolated) {
            return false
        }
        return true
    }

    /// True ONLY when both boundary endpoints (`prev.end` and `next.start`) are individually valid,
    /// non-interpolated, non-gapClosed, non-reversed, and not involved in ambiguous overlap or legacy zero-gap.
    private static func hasReliablePauseEndpoints(prev: AlignedTimedWord, next: AlignedTimedWord) -> Bool {
        guard prev.originalRange != nil, next.originalRange != nil,
              !next.missingOriginalBefore,
              let pe = prev.end, let cs = next.start,
              pe.isFinite, cs.isFinite, pe >= 0, cs >= pe else { return false }
        if let ps = prev.start, pe < ps { return false }
        if let ne = next.end, ne < cs { return false }
        if prev.endSource == .interpolated || prev.endSource == .gapClosed { return false }
        if next.startSource == .interpolated { return false }
        let prevBad: Set<TimingAnomaly> = [.reversedTiming, .ambiguousOverlap, .gapClosed, .legacyZeroGap]
        let nextBad: Set<TimingAnomaly> = [.reversedTiming, .ambiguousOverlap]
        if prev.anomalies.contains(where: { prevBad.contains($0) }) { return false }
        if next.anomalies.contains(where: { nextBad.contains($0) }) { return false }
        return true
    }

    private static func isReliableRateWord(_ word: AlignedTimedWord, allLegacyZeroGaps: Bool) -> Bool {
        guard !allLegacyZeroGaps,
              word.originalRange != nil,
              word.hasValidInterval,
              let duration = word.duration, duration > 0.02,
              let units = word.pronunciationUnits, units > 0 else { return false }
        let disqualifying: Set<TimingAnomaly> = [.missingEndpoint, .reversedTiming, .ambiguousOverlap, .gapClosed, .interpolated, .legacyZeroGap, .unreliableReading]
        return !word.anomalies.contains(where: { disqualifying.contains($0) })
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2.0
    }

    // MARK: Line Analysis & Phrase Segmentation

    private static func buildLineAnalysis(
        at index: Int,
        lines: [LyricLine],
        prealigned: [PrealignedLine],
        overlapNeighbors: [Int],
        trackText: String,
        targetLanguage: String
    ) -> LineRhythmAnalysis {
        let line = lines[index]
        let pre = prealigned[index]
        let participating = participatingNeighborIndices(for: index, in: lines)
        let snapshot = TimingInputSnapshot.capture(
            targetIndex: index,
            participatingIndices: participating,
            overlapIndices: overlapNeighbors,
            in: lines
        )

        let alignedTimedCount = pre.words.filter { $0.originalRange != nil && ($0.start != nil || $0.end != nil) }.count
        guard !pre.words.isEmpty, alignedTimedCount > 0, (pre.alignedCoverage >= 0.4 || alignedTimedCount >= 2) else {
            return LineRhythmAnalysis(
                lineID: line.id,
                lineNumber: index + 1,
                original: line.original,
                originalTiming: line.originalTiming,
                speaker: line.speaker,
                section: line.section,
                alignedWords: pre.words,
                phrases: [],
                continuesFromPreviousLine: false,
                continuesToNextLine: false,
                localMedianGap: nil,
                localMedianSecondsPerUnit: nil,
                gapSampleCount: 0,
                rateSampleCount: 0,
                evidenceStrength: .unreliable,
                anomalies: pre.lineAnomalies,
                basis: snapshot
            )
        }

        // Collect local gap & rate medians from participating same-section, same-speaker lines.
        var validGaps: [Double] = []
        var validRates: [Double] = []
        for idx in participating {
            let p = prealigned[idx]
            for i in p.words.indices {
                let w = p.words[i]
                if isReliableRateWord(w, allLegacyZeroGaps: p.allLegacyZeroGaps),
                   let duration = w.duration, let units = w.pronunciationUnits {
                    validRates.append(duration / Double(units))
                }
                if i + 1 < p.words.count {
                    let next = p.words[i + 1]
                    if isReliableBoundary(prev: w, next: next), let pe = w.end, let cs = next.start, cs >= pe {
                        validGaps.append(cs - pe)
                    }
                }
            }
        }

        let localMedianGap = median(validGaps)
        let localMedianRate = median(validRates)
        let effectiveMedianGap = localMedianGap ?? 0.06
        let effectiveMedianRate = localMedianRate ?? 0.26
        let lowGapSamples = validGaps.count < 3
        let lowRateSamples = validRates.count < 3

        let alignedOnly = pre.words.filter { $0.originalRange != nil }
        guard !alignedOnly.isEmpty else {
            return LineRhythmAnalysis(
                lineID: line.id,
                lineNumber: index + 1,
                original: line.original,
                originalTiming: line.originalTiming,
                speaker: line.speaker,
                section: line.section,
                alignedWords: pre.words,
                phrases: [],
                continuesFromPreviousLine: false,
                continuesToNextLine: false,
                localMedianGap: localMedianGap,
                localMedianSecondsPerUnit: localMedianRate,
                gapSampleCount: validGaps.count,
                rateSampleCount: validRates.count,
                evidenceStrength: .unreliable,
                anomalies: pre.lineAnomalies,
                basis: snapshot
            )
        }

        // Decide phrase break indices between aligned words.
        let pauseThreshold = min(0.45, max(0.18, effectiveMedianGap * 2.4))
        let punctPauseThreshold = min(0.30, max(0.11, effectiveMedianGap * 1.5))

        struct BreakInfo {
            let afterAlignedOffset: Int
            let pauseDuration: Double?
        }

        var breaks: [BreakInfo] = []
        for i in 0..<(alignedOnly.count - 1) {
            let prev = alignedOnly[i]
            let next = alignedOnly[i + 1]
            let betweenText = textBetween(prev: prev, next: next, in: line.original)
            let hasPunct = containsPhrasePunctuation(prev.text) || containsPhrasePunctuation(betweenText)

            if isReliableBoundary(prev: prev, next: next), let pe = prev.end, let cs = next.start {
                let gap = cs - pe
                if gap >= pauseThreshold || (hasPunct && gap >= punctPauseThreshold) {
                    breaks.append(BreakInfo(afterAlignedOffset: i, pauseDuration: gap))
                    continue
                }
            } else {
                // Anomalous boundary (missing endpoint, overlap, gapClosed, interpolated, legacyZeroGap, or skipped words).
                // Allow a structural split to isolate anomalous regions from reliable phrases, but ONLY report a numeric
                // pauseDuration when both boundary endpoints are individually reliable.
                let reliablePause = hasReliablePauseEndpoints(prev: prev, next: next)
                let prevClean = !hasBoundaryDisqualifyingAnomaly(prev)
                let nextClean = !hasBoundaryDisqualifyingAnomaly(next)
                if hasPunct {
                    let verifiedPause: Double? = {
                        guard reliablePause, let pe = prev.end, let cs = next.start, cs - pe >= punctPauseThreshold else { return nil }
                        return cs - pe
                    }()
                    breaks.append(BreakInfo(afterAlignedOffset: i, pauseDuration: verifiedPause))
                    continue
                }
                if prevClean != nextClean,
                   !next.missingOriginalBefore,
                   prev.endSource != .gapClosed,
                   let pe = prev.end, let cs = next.start,
                   (prev.start.map { cs >= $0 - 0.005 } ?? true),
                   cs - pe >= pauseThreshold {
                    breaks.append(BreakInfo(afterAlignedOffset: i, pauseDuration: reliablePause ? (cs - pe) : nil))
                    continue
                }
            }
        }

        // Partition alignedOnly into phrase groups, preserving contiguous full coverage of `line.original`.
        var rawGroups: [(range: Range<Int>, pauseAfter: Double?)] = []
        var groupStart = 0
        for brk in breaks {
            rawGroups.append((groupStart..<(brk.afterAlignedOffset + 1), brk.pauseDuration))
            groupStart = brk.afterAlignedOffset + 1
        }
        rawGroups.append((groupStart..<alignedOnly.count, nil))

        let totalUTF16 = line.original.utf16.count
        var phrases: [TimingPhrase] = []
        var previousSliceEnd = 0

        for (pOffset, group) in rawGroups.enumerated() {
            let groupWords = Array(alignedOnly[group.range])
            let lastRange = groupWords.last!.originalRange!

            // Contiguous slices across 0..<totalUTF16 guarantee omitted original words (leading, mid-line after
            // punctuation, or trailing) are NEVER dropped from numbered phrases.
            let sliceStart = pOffset == 0 ? 0 : previousSliceEnd
            let sliceEnd: Int
            if pOffset == rawGroups.count - 1 {
                sliceEnd = totalUTF16
            } else {
                let nextFirst = alignedOnly[rawGroups[pOffset + 1].range.lowerBound].originalRange!.location
                sliceEnd = max(sliceStart, splitBoundaryOffset(from: lastRange.upperBound, to: nextFirst, in: line.original))
            }
            previousSliceEnd = sliceEnd

            let textRange = TextRange(location: sliceStart, length: max(0, sliceEnd - sliceStart))
            let phraseOriginal = textRange.substring(in: line.original).trimmingCharacters(in: .whitespacesAndNewlines)

            // Check precisely whether THIS phrase's text slice contains any original word not covered by its timed words.
            let coveredRanges = groupWords.compactMap(\.originalRange)
            let phraseHasOmittedOriginal = pre.origNorm.contains { ch in
                let chStart = ch.utf16Location
                let chEnd = ch.utf16Location + ch.utf16Length
                guard chStart >= sliceStart && chEnd <= sliceEnd else { return false }
                return !coveredRanges.contains { chStart >= $0.location && chEnd <= $0.upperBound }
            }

            var anomalies = Set(groupWords.flatMap(\.anomalies)).subtracting([.missingOriginalWords])
            if phraseHasOmittedOriginal { anomalies.insert(.missingOriginalWords) }
            if pre.allLegacyZeroGaps { anomalies.insert(.legacyZeroGap) }
            if lowGapSamples || lowRateSamples { anomalies.insert(.lowSampleCount) }

            // Compute start/end window from reliable endpoints inside this phrase.
            let allIntervalsValid = groupWords.allSatisfy(\.hasValidInterval)
            let hasOverlap = anomalies.contains(.ambiguousOverlap)
            let hasMissingOrReversed = anomalies.contains(.missingEndpoint) || anomalies.contains(.reversedTiming) || anomalies.contains(.missingOriginalWords)
            let hasGapClosedOrLegacyZero = anomalies.contains(.gapClosed) || anomalies.contains(.legacyZeroGap)
            let hasInterpolated = anomalies.contains(.interpolated)

            let startTime = groupWords.compactMap(\.start).min()
            let endTime = groupWords.compactMap(\.end).max()
            let phraseDuration: Double? = (allIntervalsValid && !hasOverlap && !hasMissingOrReversed)
                ? startTime.flatMap { s in endTime.map { max(0, $0 - s) } }
                : nil

            // Source pronunciation units for the phrase:
            // If any original words inside this phrase were omitted from timing, count the FULL phrase text
            // rather than summing only the timed sub-words.
            let wordUnits = groupWords.map(\.pronunciationUnits)
            let sourceUnits: Int?
            if phraseHasOmittedOriginal {
                sourceUnits = PronunciationUnits.count(for: phraseOriginal, trackText: trackText)
            } else if wordUnits.allSatisfy({ $0 != nil }) {
                sourceUnits = wordUnits.compactMap { $0 }.reduce(0, +)
            } else {
                sourceUnits = PronunciationUnits.count(for: phraseOriginal, trackText: trackText)
            }
            if sourceUnits == nil { anomalies.insert(.unreliableReading) }

            // Determine evidence strength for this phrase independently of anomalies in other phrases.
            let strength: TimingEvidenceStrength
            if startTime == nil || endTime == nil || hasOverlap || hasMissingOrReversed || !allIntervalsValid {
                strength = (startTime != nil && endTime != nil) ? .weak : .unreliable
            } else if hasGapClosedOrLegacyZero || hasInterpolated {
                strength = .weak
            } else if sourceUnits == nil {
                strength = .weak
            } else if lowRateSamples && groupWords.count < 2 {
                strength = .moderate
            } else if lowGapSamples && lowRateSamples {
                strength = .moderate
            } else {
                strength = .strong
            }

            // Determine delivery pace using duration per pronunciation unit vs local median.
            let pace: PhrasePace
            if let duration = phraseDuration, duration > 0.02, let units = sourceUnits, units > 0, !hasGapClosedOrLegacyZero {
                let secPerUnit = duration / Double(units)
                if secPerUnit <= effectiveMedianRate * 0.72 || secPerUnit <= 0.19 {
                    pace = .fast
                } else if secPerUnit >= effectiveMedianRate * 1.35 || secPerUnit >= 0.45 {
                    pace = .slow
                } else {
                    pace = .normal
                }
            } else {
                pace = .unknown
            }

            // Detect possible elongated tail on the final word of the phrase (normalized by its pronunciation units!).
            var elongatedTail = false
            if !phraseHasOmittedOriginal,
               let lastWord = groupWords.last,
               isReliableRateWord(lastWord, allLegacyZeroGaps: pre.allLegacyZeroGaps),
               let lastDur = lastWord.duration,
               let lastUnits = lastWord.pronunciationUnits, lastUnits > 0 {
                let lastSecPerUnit = lastDur / Double(lastUnits)
                // Only flag as a possible elongated tail if per-unit duration is clearly longer than local median.
                let threshold = max(effectiveMedianRate * 1.65, 0.50)
                if lastSecPerUnit >= threshold && lastDur >= 0.45 {
                    elongatedTail = true
                }
            }

            // Compute recommended capacity range when duration and source reading are reliable.
            let canCheckHard = (strength == .strong || strength == .moderate)
                && phraseDuration != nil
                && sourceUnits != nil
                && !hasOverlap
                && !hasMissingOrReversed
                && !hasGapClosedOrLegacyZero
                && !hasInterpolated

            let capacity: PhraseCapacity?
            if let units = sourceUnits, units > 0, let duration = phraseDuration, !hasOverlap && !hasMissingOrReversed {
                let minCap = max(1, units - 1)
                let maxCap: Int
                if pace == .fast || elongatedTail {
                    maxCap = units
                } else if pace == .normal {
                    let room = duration / max(0.16, effectiveMedianRate)
                    maxCap = room >= Double(units) + 0.85 ? units + 1 : units
                } else if pace == .slow {
                    let room = duration / max(0.18, effectiveMedianRate)
                    maxCap = min(units + 2, max(units, Int(floor(room))))
                } else {
                    maxCap = units
                }
                capacity = PhraseCapacity(min: minCap, target: units, max: maxCap)
            } else {
                capacity = nil
            }

            phrases.append(TimingPhrase(
                index: pOffset + 1,
                originalText: phraseOriginal.isEmpty ? groupWords.map(\.text).joined() : phraseOriginal,
                originalRange: textRange,
                wordIndices: groupWords.map(\.wordIndex),
                startTime: startTime,
                endTime: endTime,
                pauseAfter: group.pauseAfter,
                sourceUnits: sourceUnits,
                pace: pace,
                possibleElongatedTail: elongatedTail,
                recommendedCapacity: capacity,
                evidenceStrength: strength,
                anomalies: Array(anomalies).sorted { $0.rawValue < $1.rawValue },
                canCheckHardCapacity: canCheckHard
            ))
        }

        // Cross-line continuity checks (same speaker & same section).
        let continuesFromPrev = checkCrossLineContinuity(
            previousIndex: index - 1,
            nextIndex: index,
            lines: lines,
            prealigned: prealigned,
            pauseThreshold: pauseThreshold
        )
        let continuesToNext = checkCrossLineContinuity(
            previousIndex: index,
            nextIndex: index + 1,
            lines: lines,
            prealigned: prealigned,
            pauseThreshold: pauseThreshold
        )

        let lineStrength = phrases.map(\.evidenceStrength).max() ?? .unreliable
        var allAnomalies = Set(pre.lineAnomalies)
        if lowGapSamples || lowRateSamples { allAnomalies.insert(.lowSampleCount) }

        return LineRhythmAnalysis(
            lineID: line.id,
            lineNumber: index + 1,
            original: line.original,
            originalTiming: line.originalTiming,
            speaker: line.speaker,
            section: line.section,
            alignedWords: pre.words,
            phrases: phrases,
            continuesFromPreviousLine: continuesFromPrev,
            continuesToNextLine: continuesToNext,
            localMedianGap: localMedianGap,
            localMedianSecondsPerUnit: localMedianRate,
            gapSampleCount: validGaps.count,
            rateSampleCount: validRates.count,
            evidenceStrength: lineStrength,
            anomalies: Array(allAnomalies).sorted { $0.rawValue < $1.rawValue },
            basis: snapshot
        )
    }

    private static func checkCrossLineContinuity(
        previousIndex: Int,
        nextIndex: Int,
        lines: [LyricLine],
        prealigned: [PrealignedLine],
        pauseThreshold: Double
    ) -> Bool {
        guard lines.indices.contains(previousIndex), lines.indices.contains(nextIndex) else { return false }
        let prevLine = lines[previousIndex]
        let nextLine = lines[nextIndex]
        guard normalizedTag(prevLine.section) == normalizedTag(nextLine.section),
              normalizedTag(prevLine.speaker) == normalizedTag(nextLine.speaker) else { return false }
        if containsTerminalPunctuation(prevLine.original) { return false }
        guard let lastWord = prealigned[previousIndex].words.last(where: { $0.originalRange != nil }),
              let firstWord = prealigned[nextIndex].words.first(where: { $0.originalRange != nil }),
              isReliableBoundary(prev: lastWord, next: firstWord),
              let prevEnd = lastWord.end, let nextStart = firstWord.start else { return false }
        let gap = nextStart - prevEnd
        return gap >= -0.02 && gap < pauseThreshold
    }

    private static func hasBoundaryDisqualifyingAnomaly(_ word: AlignedTimedWord) -> Bool {
        let bad: Set<TimingAnomaly> = [.missingEndpoint, .reversedTiming, .ambiguousOverlap, .gapClosed, .interpolated]
        return word.anomalies.contains(where: { bad.contains($0) })
    }

    private static func textBetween(prev: AlignedTimedWord, next: AlignedTimedWord, in original: String) -> String {
        guard let p = prev.originalRange, let n = next.originalRange, n.location >= p.upperBound else { return "" }
        return TextRange(location: p.upperBound, length: n.location - p.upperBound).substring(in: original)
    }

    private static func splitBoundaryOffset(from prevEnd: Int, to nextStart: Int, in original: String) -> Int {
        guard nextStart > prevEnd else { return prevEnd }
        let between = TextRange(location: prevEnd, length: nextStart - prevEnd).substring(in: original)
        var consumed = 0
        for ch in between {
            if ch.isWhitespace { break }
            if ch.unicodeScalars.allSatisfy({ phrasePunctuation.contains($0) || CharacterSet.punctuationCharacters.contains($0) }) {
                consumed += ch.utf16.count
            } else {
                break
            }
        }
        return prevEnd + consumed
    }

    private static func containsPhrasePunctuation(_ text: String) -> Bool {
        text.unicodeScalars.contains { phrasePunctuation.contains($0) }
    }

    private static func containsTerminalPunctuation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.unicodeScalars.last else { return false }
        return terminalPunctuation.contains(last)
    }
}

// MARK: - Verification & Prompt Formatting

enum TimingRhythmChecker {
    private static let mandarinDanglingChars: Set<Character> = Set("的地得着著在对對把被将將向从從往与與和跟替为為")
    private static let mandarinWeakTailChars: Set<Character> = Set("的地得着著了过過呢吗嗎吧啊呀")
    private static let mandarinDanglingExceptions: Set<String> = [
        "存在", "自在", "同在", "健在", "还在", "還在", "都在",
        "绝对", "絕對", "不对", "不對", "面对", "面對", "相对", "相對", "反对", "反對", "配对", "配對",
        "温和", "溫和", "平和", "柔和", "唱和", "附和",
        "执着", "執著", "沉着", "沉著", "显著", "顯著",
        "目的"
    ]
    private static let englishDanglingWords: Set<String> = [
        "the", "a", "an", "of", "in", "on", "to", "for", "with", "at", "by", "from", "into", "onto", "that", "which"
    ]
    private static let englishWeakTailWords: Set<String> = [
        "the", "a", "an", "of", "to", "in", "for", "with", "at", "by"
    ]

    struct ValidationOutcome: Hashable, Sendable {
        var isStructureValid: Bool
        var assembledLine: String
        var report: TimingReviewReport
        var failureReason: String?
    }

    /// Formats the timing analysis into a compact, actionable brief for the translation/review prompts.
    static func promptBrief(for analysis: LineRhythmAnalysis, targetLanguage: String) -> String {
        guard analysis.hasUsableTimingCues else { return "" }
        var lines: [String] = []
        lines.append("Word-level original timing cues (follow numbered phrase order 1...\(analysis.phrases.count); keep every phrase numbered so full meaning is preserved):")
        for phrase in analysis.phrases {
            var parts: [String] = []
            parts.append("[\(phrase.index)] \"\(phrase.originalText)\"")
            if let window = phrase.timeWindowLabel {
                parts.append("time \(window)")
            } else {
                parts.append("time unavailable")
            }
            parts.append("pace: \(phrase.pace.rawValue)")
            if let pause = phrase.pauseAfter {
                parts.append(String(format: "pause after: %.2fs", pause))
            }
            if phrase.canCheckHardCapacity, let cap = phrase.recommendedCapacity {
                parts.append("recommended target units: \(cap.min)–\(cap.max) (target \(cap.target))")
            } else {
                parts.append("capacity: soft cue only (evidence \(phrase.evidenceStrength.rawValue))")
            }
            if phrase.possibleElongatedTail {
                parts.append("possible elongated tail — choose a singable final vowel, avoid ending on a weak function word")
            }
            lines.append("  " + parts.joined(separator: " | "))
        }
        if analysis.continuesFromPreviousLine {
            lines.append("  Note: continues smoothly from previous line without a long pause.")
        }
        if analysis.continuesToNextLine {
            lines.append("  Note: continues smoothly into next line without a long pause.")
        }
        lines.append("Local phrasing rules: Use short, easy-to-articulate wording in fast segments. Keep function words (e.g. 在/对/的/着 or articles/prepositions) in the same phrase as the words they attach to; do not leave a dangling function word right before a pause or on an elongated tail. If a phrase crowds or splits awkwardly, rewrite the whole phrase while preserving meaning and mandatory rhymes.")
        return lines.joined(separator: "\n")
    }

    /// JSON response instruction for segmented drafting/revising/rhyme-repair.
    static func segmentedOutputInstruction(phraseCount: Int) -> String {
        #"Return JSON only with exact numbered segments 1..\#(phraseCount) in ascending order (every segment must have non-empty sung text; optional "joiner" may contain only whitespace or punctuation linking this segment to the next): {"segments":[{"id":1,"text":"...","joiner":" "}]}"#
    }

    /// Parses and validates a segmented JSON response against the line's phrase structure.
    static func parseAndVerify(
        rawResponse: String,
        analysis: LineRhythmAnalysis,
        targetLanguage: String,
        trackText: String = ""
    ) -> ValidationOutcome? {
        guard let decoded = try? LenientJSON.decode(SegmentedTranslationResponse.self, from: rawResponse, agent: "Segmented translator") else {
            return nil
        }
        return verify(segments: decoded.segments, analysis: analysis, targetLanguage: targetLanguage, trackText: trackText)
    }

    /// Verifies segment completeness, uniqueness, ordering, non-empty text, punctuation/whitespace-only joiners,
    /// hard capacity overflow, dangling function words before pauses, elongated tail suitability, and evidence certainty.
    static func verify(
        segments: [TranslatedSegment],
        analysis: LineRhythmAnalysis,
        targetLanguage: String,
        trackText: String = ""
    ) -> ValidationOutcome {
        let expectedIDs = analysis.phrases.map(\.index)
        let receivedIDs = segments.map(\.id)
        let assembledFallback = assemble(segments)

        // 1. Structural check: exact count, unique IDs, exact ascending order 1...N, non-empty sung text,
        // and joiners restricted strictly to whitespace/punctuation (no smuggled sung words).
        var structuralFailure: String?
        if Set(receivedIDs).count != receivedIDs.count {
            structuralFailure = "Duplicate segment IDs in segmented translation."
        } else if receivedIDs.count != expectedIDs.count {
            structuralFailure = "Missing or extra segments (expected \(expectedIDs.count), got \(receivedIDs.count))."
        } else if receivedIDs != expectedIDs {
            structuralFailure = "Segment IDs out of order."
        } else if segments.contains(where: { !hasSungContent($0.text) }) {
            structuralFailure = "One or more segments have no sung text."
        } else if segments.contains(where: { seg in
            guard let joiner = seg.joiner, !joiner.isEmpty else { return false }
            return !isValidJoiner(joiner)
        }) {
            structuralFailure = "Segment joiner contains non-punctuation sung characters."
        }

        if let structuralFailure {
            let unverifiedReport = makeUnverifiedReport(
                translated: assembledFallback,
                analysis: analysis,
                reason: structuralFailure
            )
            return ValidationOutcome(
                isStructureValid: false,
                assembledLine: assembledFallback,
                report: unverifiedReport,
                failureReason: structuralFailure
            )
        }

        let assembled = assemble(segments)
        let effectiveTrackText = trackText.isEmpty ? assembled : trackText
        var phraseResults: [TimingReviewReport.PhraseResult] = []
        var hints: [RhythmHint] = []

        for (phrase, segment) in zip(analysis.phrases, segments) {
            let segText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let actualUnits = PronunciationUnits.count(for: segText, languageHint: targetLanguage, trackText: effectiveTrackText)
            var phraseHasHardOverflow = false

            // Programmatic hard overflow check: ONLY when phrase timing, target reading, and capacity bound are all reliable.
            if phrase.canCheckHardCapacity, let cap = phrase.recommendedCapacity, let actual = actualUnits, actual > cap.max {
                let overflow = actual - cap.max
                phraseHasHardOverflow = true
                let positionNote = phrase.pauseAfter != nil ? "before pause" : "in phrase \(phrase.index)"
                let timeNote = phrase.timeWindowLabel.map { " (\($0))" } ?? ""
                let msg = "Phrase \(phrase.index) (\(positionNote)) has +\(overflow) extra \(unitWord(for: targetLanguage, count: overflow)) (\(actual)/\(cap.max)): “\(segText)”\(timeNote). Audition at original speed."
                hints.append(RhythmHint(
                    phraseIndex: phrase.index,
                    kind: .syllableOverflow,
                    excerpt: segText,
                    startTime: phrase.startTime,
                    endTime: phrase.endTime,
                    overflowCount: overflow,
                    message: msg
                ))
            }

            // Dangling function word right before a phrase pause/break (checked even when syllable count fits!).
            let followedByBreak = phrase.index < analysis.phrases.count
            if followedByBreak, let dangling = trailingDanglingFunctionWord(in: segText, targetLanguage: targetLanguage) {
                let timeNote = phrase.timeWindowLabel.map { " (\($0))" } ?? ""
                let msg = "Phrase \(phrase.index) ends with “\(dangling)” right before a pause in “\(segText)”\(timeNote) — phrase may split awkwardly; audition at original speed."
                hints.append(RhythmHint(
                    phraseIndex: phrase.index,
                    kind: .danglingFunctionWord,
                    excerpt: segText,
                    startTime: phrase.startTime,
                    endTime: phrase.endTime,
                    overflowCount: nil,
                    message: msg
                ))
            }

            // Weak function word on a suspected elongated tail.
            if phrase.possibleElongatedTail, let weakTail = trailingWeakTailWord(in: segText, targetLanguage: targetLanguage) {
                let timeNote = phrase.timeWindowLabel.map { " (\($0))" } ?? ""
                let msg = "Phrase \(phrase.index) places weak word “\(weakTail)” on a suspected elongated tail in “\(segText)”\(timeNote); audition whether it holds naturally."
                hints.append(RhythmHint(
                    phraseIndex: phrase.index,
                    kind: .weakWordOnElongatedTail,
                    excerpt: segText,
                    startTime: phrase.startTime,
                    endTime: phrase.endTime,
                    overflowCount: nil,
                    message: msg
                ))
            } else if phrase.possibleElongatedTail && phraseHasHardOverflow {
                let timeNote = phrase.timeWindowLabel.map { " (\($0))" } ?? ""
                let msg = "Phrase \(phrase.index) has a suspected elongated tail that may feel squeezed in “\(segText)”\(timeNote); audition tail sustain."
                hints.append(RhythmHint(
                    phraseIndex: phrase.index,
                    kind: .squeezedElongatedTail,
                    excerpt: segText,
                    startTime: phrase.startTime,
                    endTime: phrase.endTime,
                    overflowCount: nil,
                    message: msg
                ))
            }

            // Whenever timing evidence cannot support hard capacity verification OR the target reading count is
            // uncertain (e.g. digits, acronyms, unsupported scripts), never mark the line as fully verified:
            // emit a soft audition cue without fabricating a numeric overflow count.
            if !phrase.canCheckHardCapacity || actualUnits == nil {
                if !hints.contains(where: { $0.phraseIndex == phrase.index }) {
                    let timeNote = phrase.timeWindowLabel.map { " (\($0))" } ?? ""
                    let reason: String
                    if actualUnits == nil {
                        reason = "uncertain target pronunciation count"
                    } else if phrase.possibleElongatedTail {
                        reason = "suspected elongated tail with limited timing certainty"
                    } else if phrase.pace == .fast {
                        reason = "fast delivery with limited timing certainty"
                    } else {
                        reason = "limited timing certainty"
                    }
                    let msg = "Phrase \(phrase.index) (“\(segText)”\(timeNote)) has \(reason); audition at original speed."
                    hints.append(RhythmHint(
                        phraseIndex: phrase.index,
                        kind: .lowConfidenceAudition,
                        excerpt: segText,
                        startTime: phrase.startTime,
                        endTime: phrase.endTime,
                        overflowCount: nil,
                        message: msg
                    ))
                }
            }

            phraseResults.append(TimingReviewReport.PhraseResult(
                index: phrase.index,
                originalText: phrase.originalText,
                translatedText: segText,
                startTime: phrase.startTime,
                endTime: phrase.endTime,
                pauseAfter: phrase.pauseAfter,
                pace: phrase.pace,
                possibleElongatedTail: phrase.possibleElongatedTail,
                recommendedCapacity: phrase.recommendedCapacity,
                actualUnits: actualUnits,
                evidenceStrength: phrase.evidenceStrength
            ))
        }

        let status: TimingReviewReport.Status = hints.isEmpty ? .verified : .auditionRecommended
        let summary: String
        if hints.isEmpty {
            summary = "All \(phraseResults.count) timed phrases fit local pacing and phrasing."
        } else {
            let overflowCount = hints.filter(\.isHardOverflow).count
            if overflowCount > 0 {
                summary = "\(overflowCount) phrase\(overflowCount == 1 ? "" : "s") exceed local capacity — audition recommended."
            } else {
                summary = "\(hints.count) phrasing/audition note\(hints.count == 1 ? "" : "s") to check against the original recording."
            }
        }

        let report = TimingReviewReport(
            status: status,
            phrases: phraseResults,
            hints: hints,
            summary: summary,
            translatedSnapshot: assembled,
            basis: analysis.basis
        )
        return ValidationOutcome(
            isStructureValid: true,
            assembledLine: assembled,
            report: report,
            failureReason: nil
        )
    }

    static func makeUnverifiedReport(translated: String, analysis: LineRhythmAnalysis, reason: String) -> TimingReviewReport {
        let phraseResults = analysis.phrases.map { phrase in
            TimingReviewReport.PhraseResult(
                index: phrase.index,
                originalText: phrase.originalText,
                translatedText: "",
                startTime: phrase.startTime,
                endTime: phrase.endTime,
                pauseAfter: phrase.pauseAfter,
                pace: phrase.pace,
                possibleElongatedTail: phrase.possibleElongatedTail,
                recommendedCapacity: phrase.recommendedCapacity,
                actualUnits: nil,
                evidenceStrength: phrase.evidenceStrength
            )
        }
        return TimingReviewReport(
            status: .unverified,
            phrases: phraseResults,
            hints: [RhythmHint(
                phraseIndex: nil,
                kind: .timingUnverified,
                excerpt: translated,
                startTime: analysis.phrases.compactMap(\.startTime).min(),
                endTime: analysis.phrases.compactMap(\.endTime).max(),
                overflowCount: nil,
                message: "Local timing not verified (\(reason)). Audition against the original recording."
            )],
            summary: "Timing unverified — fell back to whole-line translation.",
            translatedSnapshot: translated,
            basis: analysis.basis
        )
    }

    /// Assembles ordered segments using their explicit joiners (or natural script-aware spacing when omitted).
    static func assemble(_ segments: [TranslatedSegment]) -> String {
        var result = ""
        for (idx, seg) in segments.enumerated() {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !result.isEmpty {
                let previousJoiner = idx > 0 ? segments[idx - 1].joiner : nil
                if let joiner = previousJoiner {
                    result += joiner
                } else {
                    let prevLast = result.last
                    let nextFirst = text.first
                    let bothCJK = (prevLast.map(isCJKChar) ?? false) && (nextFirst.map(isCJKChar) ?? false)
                    let alreadyPunct = (prevLast?.isPunctuation ?? false) || (nextFirst?.isPunctuation ?? false)
                    result += (bothCJK || alreadyPunct) ? "" : " "
                }
            }
            result += text
        }
        return result
    }

    static func isValidJoiner(_ joiner: String) -> Bool {
        joiner.unicodeScalars.allSatisfy {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.punctuationCharacters.contains($0)
        }
    }

    static func trailingDanglingFunctionWord(in text: String, targetLanguage: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !trimmed.isEmpty else { return nil }
        if let last = trimmed.last, isCJKChar(last) {
            if PronunciationUnits.isJapanese(text: trimmed, languageHint: targetLanguage) {
                return last == "の" ? "の" : nil
            }
            guard mandarinDanglingChars.contains(last) else { return nil }
            let lastTwo = String(trimmed.suffix(2))
            if mandarinDanglingExceptions.contains(lastTwo) { return nil }
            return String(last)
        }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).map { $0.lowercased() }
        guard let lastWord = words.last, englishDanglingWords.contains(lastWord) else { return nil }
        return lastWord
    }

    static func trailingWeakTailWord(in text: String, targetLanguage: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !trimmed.isEmpty else { return nil }
        if let last = trimmed.last, isCJKChar(last) {
            guard mandarinWeakTailChars.contains(last) else { return nil }
            let lastTwo = String(trimmed.suffix(2))
            if mandarinDanglingExceptions.contains(lastTwo) { return nil }
            return String(last)
        }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).map { $0.lowercased() }
        guard let lastWord = words.last, englishWeakTailWords.contains(lastWord) else { return nil }
        return lastWord
    }

    private static func hasSungContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func unitWord(for targetLanguage: String, count: Int) -> String {
        if PronunciationUnits.isJapanese(text: "", languageHint: targetLanguage) {
            return count == 1 ? "mora" : "morae"
        }
        return count == 1 ? "syllable" : "syllables"
    }

    private static func isCJKChar(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains {
            PronunciationUnits.isHan($0) || PronunciationUnits.isHangul($0) || (0x3040...0x30FF).contains($0.value)
        }
    }
}
