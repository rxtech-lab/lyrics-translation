import SwiftUI
import UniformTypeIdentifiers
import NaturalLanguage

/// One sung word (or CJK character) with the time it starts and stops, in seconds into the recording.
struct TimedWord: Codable, Hashable, Sendable {
    /// How a saved word endpoint was produced. Optional on `TimedWord` so older documents decode as unknown (`nil`).
    enum EndpointSource: String, Codable, Hashable, Sendable {
        case measured
        case manual
        case interpolated
        case gapClosed
    }

    var text: String
    /// Whether a space follows the word when the line is written out.
    var space = false
    var start: Double?
    var end: Double?
    /// Explicit editor track, saved only when the user groups words onto a track.
    var timingTrack: Int?
    /// Provenance of `start`; `nil` for legacy timings with unknown origin.
    var startSource: EndpointSource? = nil
    /// Provenance of `end`; `nil` for legacy timings with unknown origin.
    var endSource: EndpointSource? = nil
}

/// Apple Music catalog song linked to the document.
struct AppleMusicTrack: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var artist: String
    var album: String?
    var artworkURL: URL?
    var duration: Double?
    var url: URL?
}

/// Which text of each line is timed and shown as the karaoke subtitle.
enum KaraokeTrack: String, CaseIterable, Identifiable {
    case original = "Original", translation = "Translation"
    var id: Self { self }
    var other: KaraokeTrack { self == .original ? .translation : .original }

    func romanizationLanguage(translationTarget: String) -> NLLanguage? {
        let target = translationTarget.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return self == .translation && ["japanese", "ja", "ja-jp", "日本語"].contains(target) ? .japanese : nil
    }

    func supportsReadings(for text: String, translationTarget: String, trackText: @autoclosure () -> String) -> Bool {
        let source = text.precomposedStringWithCompatibilityMapping
        if JapaneseReading.hasKana(source) || source.contains(#/\p{Hangul}/#) { return true }
        guard source.contains(#/\p{Han}/#) else { return false }
        return romanizationLanguage(translationTarget: translationTarget) == .japanese ||
            JapaneseMeter.isJapanese(source, trackText: trackText())
    }
}

/// Which lyrics the karaoke stage shows.
enum LyricDisplay: String, CaseIterable, Identifiable {
    case both, original, translation
    var id: Self { self }
    var title: String {
        switch self {
        case .both: "Original + Translation"
        case .original: "Original"
        case .translation: "Translation"
        }
    }
    /// The only track shown, or nil when both are.
    var single: KaraokeTrack? {
        switch self {
        case .both: nil
        case .original: .original
        case .translation: .translation
        }
    }
}

enum KaraokeReadingStyle: String, CaseIterable, Identifiable {
    case off, romaji, hiragana, katakana
    var id: Self { self }
    var title: String {
        switch self {
        case .off: "Off"
        case .romaji: "Rōmaji"
        case .hiragana: "Hiragana"
        case .katakana: "Katakana"
        }
    }
}

struct KaraokeReadingPicker: View {
    @Binding var style: KaraokeReadingStyle

    var body: some View {
        Picker("Readings", selection: $style) {
            ForEach(KaraokeReadingStyle.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu).fixedSize().help("Show pronunciation above the lyrics")
    }
}

extension TimedWord {
    /// Splits text into timeable words. Spaced scripts split on whitespace; Chinese and Japanese split per character,
    /// keeping punctuation attached to the character before it.
    static func split(_ text: String) -> [TimedWord] {
        var words: [TimedWord] = []
        for chunk in text.split(whereSeparator: \.isWhitespace) {
            var pieces: [String] = [], buffer = ""
            for character in chunk {
                if character.isCJK {
                    if buffer.contains(where: { $0.isLetter || $0.isNumber }) { pieces.append(buffer); buffer = "" }
                    pieces.append(buffer + String(character)); buffer = ""
                } else if buffer.isEmpty, character.isPunctuation, !"「『（(“‘《〈[{".contains(character), let last = pieces.last, last.last?.isCJK == true || last.last?.isPunctuation == true {
                    pieces[pieces.count - 1].append(character)
                } else {
                    buffer.append(character)
                }
            }
            if !buffer.isEmpty {
                if !buffer.contains(where: { $0.isLetter || $0.isNumber }), !pieces.isEmpty { pieces[pieces.count - 1] += buffer } else { pieces.append(buffer) }
            }
            words += pieces.enumerated().map { TimedWord(text: $0.element, space: $0.offset == pieces.count - 1) }
        }
        if !words.isEmpty { words[words.count - 1].space = false }
        return words
    }

    /// Readings for the editor's timing cells, using neighboring Japanese lines to interpret kanji-only lyrics.
    static func romanizations(for lines: [[TimedWord]], languageHint: NLLanguage? = nil,
                              trackText: @autoclosure () -> String? = nil) -> [[String?]] {
        let text = lines.map { $0.map { $0.text + ($0.space ? " " : "") }.joined() }
        let context = languageHint == nil ? trackText() ?? text.joined(separator: "\n") : ""
        let trackIsJapanese = JapaneseReading.hasKana(context) && NLLanguageRecognizer.dominantLanguage(for: context) == .japanese
        return zip(lines, text).map { words, line in
            let isJapanese = languageHint.map { $0 == .japanese } ??
                JapaneseReading.isJapaneseHanLine(line, trackIsJapanese: trackIsJapanese)
            return romanizations(words, languageHint: isJapanese ? .japanese : nil)
        }
    }

    static func romanizations(_ words: [TimedWord], languageHint: NLLanguage? = nil) -> [String?] {
        let text = words.map { $0.text.precomposedStringWithCompatibilityMapping }
        var readings = text.map(KoreanReading.romanize)
        guard text.contains(where: JapaneseReading.hasKana) ||
                (languageHint == .japanese && !readings.contains(where: { $0 != nil }) &&
                 text.contains { $0.contains(#/\p{Han}/#) }) else {
            return readings
        }
        JapaneseReading.assign(to: &readings, words: text, spaces: words.map(\.space))
        return readings
    }

    /// Display readings, indexed by the same lines and timing cells as the lyrics.
    static func pronunciations(for lines: [[TimedWord]], style: KaraokeReadingStyle,
                               languageHint: NLLanguage? = nil, trackText: @autoclosure () -> String? = nil) -> [[String?]] {
        guard style != .off else { return lines.map { Array(repeating: nil, count: $0.count) } }
        let readings = romanizations(for: lines, languageHint: languageHint, trackText: trackText())
        return zip(lines, readings).map { words, readings in
            words.indices.map { index in
                let source = words[index].text.precomposedStringWithCompatibilityMapping
                let reading = readings[index]
                if style == .romaji {
                    return source.contains(#/[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}ー]/#) ? reading : nil
                }
                let next = !words[index].space && words.indices.contains(index + 1) ? readings[index + 1] : nil
                return JapaneseReading.kana(source, reading: reading, next: next, style: style)
            }
        }
    }

    /// Extend completed words to the next adjacent word's start without moving onsets,
    /// crossing untimed words, shortening overlaps, or changing the final word.
    static func closingGaps(_ words: [TimedWord]) -> [TimedWord] {
        var result = words
        for index in words.indices.dropLast() {
            guard let start = words[index].start, let end = words[index].end,
                  let next = words[index + 1].start,
                  start <= end, end < next else { continue }
            result[index].end = next
            result[index].endSource = .gapClosed
        }
        return result
    }

    /// Whether the word has any recorded time.
    var isTimed: Bool { start != nil || end != nil }

    /// Start and end of each word. A missing end is filled with the next word's start; a missing start
    /// (a word saved with only an end) begins where the previous word stopped.
    static func resolve(_ words: [TimedWord]) -> [ClosedRange<Double>?] {
        var ranges: [ClosedRange<Double>?] = []
        var previousEnd: Double?
        for index in words.indices {
            let word = words[index]
            guard word.isTimed else { ranges.append(nil); previousEnd = nil; continue }
            var start = word.start ?? previousEnd ?? max(0, (word.end ?? 0) - 0.4)
            if let end = word.end, word.start == nil { start = min(start, end) }
            // If the next word only has an end, it shares this word's span: split it halfway.
            let next = words[(index + 1)...].lazy.compactMap { $0.start ?? $0.end.map { (start + $0) / 2 } }.first
            let end = word.end ?? next.map { min($0, start + 1.5) } ?? start + 0.5
            let range = start...max(start, end)
            ranges.append(range)
            previousEnd = range.upperBound
        }
        return ranges
    }
}

enum JapaneseMeter {
    static func isJapanese(_ text: String, trackText: String) -> Bool {
        if JapaneseReading.hasKana(text) { return true }
        guard text.contains(#/\p{Han}/#) else { return false }
        let japaneseTrack = JapaneseReading.hasKana(trackText) &&
            NLLanguageRecognizer.dominantLanguage(for: trackText) == .japanese
        return JapaneseReading.isJapaneseHanLine(text, trackIsJapanese: japaneseTrack)
    }

    /// Count the units in the full line's pronunciation, keeping written boundaries between phrases.
    static func morae(for text: String, trackText: String) -> [String]? {
        let source = text.precomposedStringWithCompatibilityMapping
        guard isJapanese(source, trackText: trackText) else { return nil }
        guard let reading = JapaneseReading.phoneticLine(source) else { return nil }
        var units: [String] = []
        var canCombine = false
        for kana in reading {
            if !kana.isLetter && !kana.isNumber {
                canCombine = false
                continue
            }
            // An unread kanji, foreign word or number makes a partial line count misleading.
            guard kana == "ー" || String(kana).contains(#/\p{sc=Hiragana}/#) else { return nil }
            let small = "ゃゅょぁぃぅぇぉゎ".contains(kana)
            if small && canCombine {
                units[units.count - 1].append(kana)
            } else {
                units.append(String(kana))
            }
            canCombine = !small && !"っんー".contains(kana)
        }
        return units.isEmpty ? nil : units
    }
}

private enum JapaneseReading {
    private static let particlesAndGreetings = [
        "は": "wa", "へ": "e", "を": "o", "こんにちは": "konnichiwa", "こんばんは": "konbanwa"
    ]
    private static let longVowels: [Character: String] = ["ā": "aa", "ē": "ee", "ī": "ii", "ō": "oo", "ū": "uu"]

    static func hasKana(_ text: String) -> Bool {
        text.contains(#/\p{sc=Hiragana}|\p{sc=Katakana}/#)
    }

    static func kana(_ source: String, reading: String?, next: String?, style: KaraokeReadingStyle) -> String? {
        let writtenKana = source.matches(of: #/[\p{Hiragana}\p{Katakana}ー]+/#).map { String($0.output) }.joined()
        let hiragana: String?
        switch (writtenKana, reading) {
        case ("は", "wa"): hiragana = "わ"
        case ("へ", "e"): hiragana = "え"
        case ("を", "o"): hiragana = "お"
        case (let kana, _) where !kana.isEmpty:
            hiragana = kana.applyingTransform(.hiraganaToKatakana, reverse: true)
        case (_, let reading?) where source.contains(#/\p{Han}/#):
            hiragana = kanjiAsHiragana(reading, next: next)
        default: hiragana = nil
        }
        guard let hiragana else { return nil }
        return style == .katakana ? hiragana.applyingTransform(.hiraganaToKatakana, reverse: false) : hiragana
    }

    private static func kanjiAsHiragana(_ reading: String, next: String?) -> String? {
        // The final consonant can be the small っ shared with the following cell, as in 学校 (gak + kou).
        let doubled = next.flatMap(doubledConsonant)
        let geminate = reading.last.map { String($0) == doubled } == true
        let latin = geminate ? String(reading.dropLast()) : reading
        guard let kana = latin.applyingTransform(StringTransform("Latin-Hiragana"), reverse: false),
              kana.wholeMatch(of: #/[\p{Hiragana}ー]*/#) != nil else { return nil }
        return geminate ? kana + "っ" : kana
    }

    static func isJapaneseHanLine(_ text: String, trackIsJapanese: Bool) -> Bool {
        guard text.contains(#/\p{Han}/#), !hasKana(text), !text.contains(#/\p{Hangul}/#) else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if recognizer.dominantLanguage == .japanese { return true }
        guard trackIsJapanese else { return false }
        if (recognizer.dominantLanguage == .simplifiedChinese || recognizer.dominantLanguage == .traditionalChinese),
           text.matches(of: #/\p{Han}/#).count >= 4 {
            return recognizer.languageHypotheses(withMaximum: 8)[.japanese, default: 0] >= 0.05
        }
        return true
    }

    // Japanese context keeps the system tokenizer on its Japanese dictionary for kanji-only lines.
    private static let context = "日本語です。"

    private static func tokenizer(for line: String) -> CFStringTokenizer? {
        // 鳴呼 is the interjection ああ. Equal UTF-16 lengths preserve offsets into the original line.
        let analysis = line.replacingOccurrences(of: "鳴呼", with: "ああ")
        return CFStringTokenizerCreate(nil, analysis as CFString, CFRange(location: 0, length: line.utf16.count),
                                       kCFStringTokenizerUnitWord | kCFStringTokenizerAttributeLatinTranscription,
                                       Locale(identifier: "ja") as CFLocale)
    }

    /// Read each kanji compound as a whole. Keep the written kana and phrase boundaries elsewhere.
    static func phoneticLine(_ text: String) -> String? {
        let line = context + text
        guard let tokenizer = tokenizer(for: line) else { return nil }
        let source = line as NSString
        var position = context.utf16.count
        var result = ""
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let current = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard current.location >= position else { continue }
            let range = NSRange(location: current.location, length: current.length)
            result += source.substring(with: NSRange(location: position, length: range.location - position))
            let token = source.substring(with: range)
            position = NSMaxRange(range)
            if token.contains(#/\p{Han}/#) {
                guard token.allSatisfy({ ch in
                    String(ch).contains(#/[\p{Han}\p{sc=Hiragana}\p{sc=Katakana}ー]/#)
                }), let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
                      let kana = latin.applyingTransform(StringTransform("Latin-Hiragana"), reverse: false),
                      !kana.isEmpty else { return nil }
                result += kana
            } else {
                let latin = particlesAndGreetings[token]?.replacingOccurrences(of: "nn", with: "n'n")
                result += latin?.applyingTransform(StringTransform("Latin-Hiragana"), reverse: false) ?? token
            }
        }
        result += source.substring(from: position)
        // Converting a whole katakana word with ICU expands its ー into a vowel. Keep that written mora.
        return result.map { character in
            let text = String(character)
            guard text.contains(#/\p{sc=Katakana}/#) else { return text }
            return text.applyingTransform(.hiraganaToKatakana, reverse: true) ?? text
        }.joined()
    }

    static func assign(to readings: inout [String?], words: [String], spaces: [Bool]) {
        let contextLength = context.utf16.count
        var line = context
        let ranges = zip(words, spaces).map { word, followsWithSpace in
            let range = NSRange(location: line.utf16.count, length: word.utf16.count)
            line += word + (followsWithSpace ? " " : "")
            return range
        }
        let source = line as NSString
        let attribute = kCFStringTokenizerAttributeLatinTranscription
        guard let tokenizer = tokenizer(for: line) else { return }
        var word = 0
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let current = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard current.location >= contextLength else { continue }
            let range = NSRange(location: current.location, length: current.length)
            while word < ranges.count, NSMaxRange(ranges[word]) <= range.location { word += 1 }
            var end = word
            while end < ranges.count, ranges[end].location < NSMaxRange(range) { end += 1 }
            guard word < end else { continue }

            let token = source.substring(with: range)
            guard hasKana(token) || token.contains(#/\p{Han}/#),
                  var remaining = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, attribute) as? String,
                  !remaining.isEmpty else { continue }
            remaining = particlesAndGreetings[token] ?? remaining.precomposedStringWithCanonicalMapping.lowercased()
            remaining = remaining.map { longVowels[$0] ?? String($0) }.joined()
                .filter { $0.isLetter || $0 == "'" || $0 == "~" }
            guard !remaining.isEmpty, remaining.allSatisfy(\.isASCII) else { continue }
            var following: String?
            if remaining.hasSuffix("~tsu"), NSMaxRange(range) < source.length {
                let next = source.substring(with: source.rangeOfComposedCharacterSequence(at: NSMaxRange(range)))
                if hasKana(next), let latin = next.applyingTransform(.toLatin, reverse: false),
                   let onset = doubledConsonant(before: latin) {
                    following = latin
                    remaining = remaining.dropLast("~tsu".count) + onset
                }
            }

            // Match written kana first, then divide the contextual reading among the remaining cells.
            var tokenReadings: [Int: String] = [:]
            var cursor = end - 1
            while cursor > word {
                let piece = source.substring(with: NSIntersectionRange(range, ranges[cursor]))
                guard let suffix = kanaSuffix(piece, of: remaining, next: tokenReadings[cursor + 1] ?? following),
                      remaining.hasSuffix(suffix), remaining.count > suffix.count else { break }
                tokenReadings[cursor] = suffix
                remaining.removeLast(suffix.count)
                if remaining.last == "'" { remaining.removeLast() }
                cursor -= 1
            }
            var first = word
            while first < cursor {
                let piece = source.substring(with: NSIntersectionRange(range, ranges[first]))
                guard let prefix = literalKanaReading(piece), remaining.hasPrefix(prefix),
                      remaining.count > prefix.count else { break }
                tokenReadings[first] = prefix
                remaining.removeFirst(prefix.count)
                first += 1
            }
            let parts = divide(remaining.replacingOccurrences(of: "~", with: ""), among: cursor - first + 1)
            for (index, part) in zip(first...cursor, parts) { tokenReadings[index] = part }
            for (index, reading) in tokenReadings {
                readings[index] = (readings[index] ?? "") + reading
            }
        }
    }

    private static func divide(_ reading: String, among cells: Int) -> [String] {
        guard !reading.isEmpty else { return [] }
        guard cells > 1 else { return [reading] }
        // Keep onset and vowel together where possible. Geminate consonants and syllabic n can fill their own cell.
        let vowels = "aeiou"
        var remaining = reading.matches(of: #/n'|n(?=[^aeiouy]|$)|([bcdfghjklmpqrstvwxyz])(?=\1)|[a-z]*?[aeiou]|[a-z']+/#)
            .map { String($0.output.0) }[...]
        if remaining.count < cells { remaining = reading.map(String.init)[...] }
        var result: [String] = []
        while result.count < cells - 1, remaining.count > 1 {
            let cellsLeft = cells - result.count
            var count = (remaining.count + cellsLeft - 1) / cellsLeft
            let next = remaining[remaining.index(remaining.startIndex, offsetBy: count)]
            // Prefer beginning a cell with a new syllable over breaking off a final vowel or n.
            if count > 1, next == "n" || next == "n'" || next.first.map(vowels.contains) == true { count -= 1 }
            result.append(remaining.prefix(count).joined())
            remaining = remaining.dropFirst(count)
        }
        if !remaining.isEmpty { result.append(remaining.joined()) }
        return result
    }

    private static func doubledConsonant(before reading: String) -> String? {
        if reading.hasPrefix("ch") { return "t" }
        guard let first = reading.first, "bcdfghjklmpqrstvwxyz".contains(first) else { return nil }
        return String(first)
    }

    private static func kanaSuffix(_ text: String, of reading: String, next: String?) -> String? {
        switch text {
        case "は" where reading.hasSuffix("wa"): return "wa"
        case "へ" where reading.hasSuffix("e") && !reading.hasSuffix("he"): return "e"
        case "を" where reading.hasSuffix("o") && !reading.hasSuffix("wo"): return "o"
        case "っ", "ッ": return next.flatMap(doubledConsonant)
        case "ー":
            guard let last = reading.last, "aeiou".contains(last), reading.dropLast().last == last else { return nil }
            return String(last)
        default:
            return literalKanaReading(text)
        }
    }

    private static func literalKanaReading(_ text: String) -> String? {
        guard hasKana(text), let latin = text.applyingTransform(.toLatin, reverse: false) else { return nil }
        let reading = latin.drop(while: { $0 == "~" })
        guard !reading.isEmpty, reading.allSatisfy(\.isASCII) else { return nil }
        return String(reading)
    }
}

private enum KoreanReading {
    // The consonant and vowel tables follow Unicode's order for modern Hangul syllables.
    // Romanization follows the National Institute of Korean Language's pronunciation-based rules.
    private static let onsets = ["g", "kk", "n", "d", "tt", "r", "m", "b", "pp", "s", "ss", "", "j", "jj", "ch", "k", "t", "p", "h"]
    private static let vowels = ["a", "ae", "ya", "yae", "eo", "e", "yeo", "ye", "o", "wa", "wae", "oe", "yo", "u", "wo", "we", "wi", "yu", "eu", "ui", "i"]
    private static let codas = ["", "k", "k", "k", "n", "n", "n", "t", "l", "k", "m", "p", "l", "l", "p", "l", "m", "p", "p", "t", "t", "ng", "t", "t", "k", "t", "p", "t"]
    /// For a vowel-initial next syllable, the coda splits into the part it keeps and the next onset.
    private static let liaison: [(kept: Int, carried: Int)] = [
        (0, 11), (0, 0), (0, 1), (1, 9), (0, 2), (4, 12), (4, 11), (0, 3), (0, 5), (8, 0),
        (8, 6), (8, 7), (8, 9), (8, 16), (8, 17), (0, 5), (0, 6), (0, 7), (17, 9), (0, 9),
        (0, 10), (21, 11), (0, 12), (0, 14), (0, 15), (0, 16), (0, 17), (0, 11)
    ]
    private static let nasalCoda = ["k": 21, "t": 4, "p": 16]
    private static let aspiratedOnset = [0: 15, 3: 16, 7: 17, 12: 14]

    private struct Syllable {
        var onset: Int
        let vowel: Int
        var coda: Int

        init?(_ scalar: Unicode.Scalar) {
            guard (0xAC00...0xD7A3).contains(scalar.value) else { return nil }
            let offset = Int(scalar.value - 0xAC00)
            onset = offset / (21 * 28)
            vowel = offset / 28 % 21
            coda = offset % 28
        }
    }

    static func romanize(_ text: String) -> String? {
        let readings = text.matches(of: #/\p{Hangul}+/#).compactMap { match -> String? in
            let text = match.output
            var syllables = text.unicodeScalars.compactMap(Syllable.init)
            guard syllables.count == text.unicodeScalars.count else {
                let latin = String(text).applyingTransform(StringTransform("Hangul-Latin"), reverse: false)
                return latin?.contains(#/\p{Hangul}/#) == false ? latin : nil
            }
            for index in syllables.indices.dropLast() {
                let next = index + 1
                let coda = syllables[index].coda
                let onset = syllables[next].onset
                if onset == 11, coda != 0 {
                    let (kept, carried) = liaison[coda]
                    syllables[index].coda = kept
                    if syllables[next].vowel == 20, coda == 7 || coda == 25 {
                        syllables[next].onset = coda == 7 ? 12 : 14
                    } else {
                        syllables[next].onset = carried
                    }
                } else if coda == 27 || coda == 6 || coda == 15, let aspirated = aspiratedOnset[onset] {
                    syllables[index].coda = liaison[coda].kept
                    syllables[next].onset = aspirated
                } else if codas[coda] == "l", onset == 2 || onset == 5 {
                    syllables[next].onset = 5
                } else if coda == 4, onset == 5 {
                    syllables[index].coda = 8
                } else if onset == 2 || onset == 6 || onset == 5 {
                    if let nasal = nasalCoda[codas[coda]] { syllables[index].coda = nasal }
                    if onset == 5, coda != 0 { syllables[next].onset = 2 }
                }
            }
            return syllables.indices.map { index in
                let syllable = syllables[index]
                let liquid = index > 0 && syllable.onset == 5 && codas[syllables[index - 1].coda] == "l"
                return (liquid ? "l" : onsets[syllable.onset]) + vowels[syllable.vowel] + codas[syllable.coda]
            }.joined()
        }
        return readings.isEmpty ? nil : readings.joined(separator: " ")
    }
}

private extension Character {
    var isCJK: Bool {
        unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FFFF: true
            default: false
            }
        }
    }
}

extension LyricLine {
    func text(_ track: KaraokeTrack) -> String { track == .original ? original : translated }

    /// Words of the track's current text, keeping saved times only while the text is unchanged.
    func words(_ track: KaraokeTrack) -> [TimedWord] {
        let fresh = TimedWord.split(text(track))
        let saved = (track == .original ? originalTiming : translationTiming) ?? []
        return saved.map(\.text) == fresh.map(\.text) ? saved : fresh
    }

    mutating func setWords(_ words: [TimedWord], _ track: KaraokeTrack) {
        let value = words.contains(where: \.isTimed) ? words : nil
        if track == .original {
            if originalTiming != value { timingReview = nil }
            originalTiming = value
        } else {
            translationTiming = value
        }
    }

    /// When the line starts and stops, if any of its words are timed.
    func span(_ track: KaraokeTrack) -> ClosedRange<Double>? {
        let ranges = TimedWord.resolve(words(track)).compactMap { $0 }
        guard let start = ranges.map(\.lowerBound).min(), let end = ranges.map(\.upperBound).max() else { return nil }
        return start...end
    }
}

extension Song {
    func timedCount(_ track: KaraokeTrack) -> (timed: Int, total: Int) {
        let words = lines.flatMap { $0.words(track) }
        return (words.filter(\.isTimed).count, words.count)
    }
}

enum KaraokeClock {
    /// 1:05.3 for on-screen display.
    static func display(_ seconds: Double) -> String {
        let value = max(0, seconds)
        return String(format: "%d:%04.1f", Int(value) / 60, value.truncatingRemainder(dividingBy: 60))
    }
    /// 1:05.32 for the precise timing ruler.
    static func precise(_ seconds: Double) -> String {
        let centi = Int((max(0, seconds) * 100).rounded())
        return String(format: "%d:%02d.%02d", centi / 6000, centi / 100 % 60, centi % 100)
    }
    /// 01:05.32 for LRC.
    static func lrc(_ seconds: Double) -> String {
        let centi = Int((max(0, seconds) * 100).rounded())
        return String(format: "%02d:%02d.%02d", centi / 6000, centi / 100 % 60, centi % 100)
    }
    /// 00:01:05.320 for TTML.
    static func ttml(_ seconds: Double) -> String {
        let milli = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", milli / 3_600_000, milli / 60_000 % 60, milli / 1000 % 60, milli % 1000)
    }
}

// MARK: Export

extension UTType {
    static let lrc = UTType(filenameExtension: "lrc", conformingTo: .plainText) ?? .plainText
    static let ttml = UTType(filenameExtension: "ttml", conformingTo: .xml) ?? .xml
}

enum SubtitleFormat: String, CaseIterable, Identifiable {
    case lrc, ttml
    var id: Self { self }
    var title: String { self == .lrc ? "Enhanced LRC (.lrc)" : "Word-timed TTML (.ttml)" }
    var type: UTType { self == .lrc ? .lrc : .ttml }

    func render(_ song: Song, track: KaraokeTrack) -> String {
        self == .lrc ? Self.renderLRC(song, track: track) : Self.renderTTML(song, track: track)
    }

    /// Enhanced LRC with a `<mm:ss.xx>` stamp before each word and after the last one.
    private static func renderLRC(_ song: Song, track: KaraokeTrack) -> String {
        var output: [String] = []
        if let music = song.appleMusic { output += ["[ti:\(music.title)]", "[ar:\(music.artist)]"]; if let album = music.album { output.append("[al:\(album)]") } }
        output.append("[re:Lyric Studio]")
        for line in song.lines {
            let words = line.words(track)
            guard let span = line.span(track) else { continue }
            let ranges = TimedWord.resolve(words)
            var text = "[\(KaraokeClock.lrc(span.lowerBound))]"
            for (word, range) in zip(words, ranges) {
                if let range { text += "<\(KaraokeClock.lrc(range.lowerBound))>" }
                text += word.text + (word.space ? " " : "")
            }
            text += "<\(KaraokeClock.lrc(span.upperBound))>"
            output.append(text)
        }
        return output.joined(separator: "\n") + "\n"
    }

    /// TTML in the word-timed layout Apple Music uses, with the other track as an `x-translation` span.
    private static func renderTTML(_ song: Song, track: KaraokeTrack) -> String {
        let timed = song.lines.enumerated().compactMap { index, line in line.span(track).map { (index, line, $0) } }
        let end = timed.map(\.2.upperBound).max() ?? 0
        var body: [String] = []
        var section: String?? = .none
        for (index, line, span) in timed {
            if section != .some(line.section) {
                if section != nil { body.append("    </div>") }
                section = .some(line.section)
                let part = line.section.map { " itunes:song-part=\"\(escape($0))\"" } ?? ""
                body.append("    <div\(part)>")
            }
            let ranges = TimedWord.resolve(line.words(track))
            var spans = ""
            for (word, range) in zip(line.words(track), ranges) {
                if let range { spans += "<span begin=\"\(KaraokeClock.ttml(range.lowerBound))\" end=\"\(KaraokeClock.ttml(range.upperBound))\">\(escape(word.text))</span>" }
                else { spans += escape(word.text) }
                if word.space { spans += " " }
            }
            let companion = line.text(track.other)
            if !companion.isEmpty { spans += "<span ttm:role=\"x-translation\">\(escape(companion))</span>" }
            let agent = line.speaker.map { " ttm:agent=\"\(escape($0))\"" } ?? ""
            body.append("      <p begin=\"\(KaraokeClock.ttml(span.lowerBound))\" end=\"\(KaraokeClock.ttml(span.upperBound))\" itunes:key=\"L\(index + 1)\"\(agent)>\(spans)</p>")
        }
        if section != nil { body.append("    </div>") }
        let title = song.appleMusic.map { "\n    <metadata><ttm:title>\(escape($0.title))</ttm:title></metadata>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" itunes:timing="Word">
          <head>\(title)
          </head>
          <body dur="\(KaraokeClock.ttml(end))">
        \(body.joined(separator: "\n"))
          </body>
        </tt>

        """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Plain text file handed to `fileExporter`.
struct SubtitleFile: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    static var writableContentTypes: [UTType] { [.lrc, .ttml, .plainText] }
    var text = ""
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}

// MARK: Layout

/// Wraps words onto rows like text, so each word can be its own view.
struct FlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 0
    var lineSpacing: CGFloat = 6

    // Word labels use their intrinsic size for every width proposal and for placement.
    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func rows(_ sizes: [CGSize], width: CGFloat) -> [(items: [(Int, CGSize)], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [(Int, CGSize)], width: CGFloat, height: CGFloat)] = [([], 0, 0)]
        for (index, size) in sizes.enumerated() {
            let needed = rows[rows.count - 1].items.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].items.isEmpty { rows.append(([], 0, 0)) }
            let row = rows.count - 1
            rows[row].width += (rows[row].items.isEmpty ? 0 : spacing) + size.width
            rows[row].height = max(rows[row].height, size.height)
            rows[row].items.append((index, size))
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let rows = rows(cache, width: proposal.width ?? .infinity)
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        var y = bounds.minY
        for row in rows(cache, width: bounds.width) {
            var x = switch alignment {
            case .center: bounds.minX + (bounds.width - row.width) / 2
            case .trailing: bounds.maxX - row.width
            default: bounds.minX
            }
            for (index, size) in row.items {
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }
}
