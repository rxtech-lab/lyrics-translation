import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension UTType { static let lyricDocument = UTType(exportedAs: "app.rxlab.lyric-document", conformingTo: .data) }
struct Rhyme: Codable, Hashable {
    var words: String
    var sound: String
    var relatedLines: [Int]

    /// Keep internal rhymes, but discard a cross-line rhyme when its last partner disappears.
    fileprivate func remappingPartners(_ number: (Int) -> Int?) -> Rhyme? {
        guard !relatedLines.isEmpty else { return self }
        let partners = Set(relatedLines.compactMap(number)).sorted()
        guard !partners.isEmpty else { return nil }
        return Rhyme(words: words, sound: sound, relatedLines: partners)
    }
}
struct LyricLine: Codable, Identifiable, Hashable {
    var id = UUID()
    var original: String
    var speaker: String? = nil
    var section: String? = nil
    var translated = ""
    var syllables = 0
    /// Japanese source meter, including agent estimates for lines with an ambiguous reading.
    var moraCount: Int?
    /// Binary prominence pattern, per mora for Japanese analysis and per syllable otherwise.
    var stress = ""
    var rhymes: [Rhyme] = []
    var review = ""
    var comment = ""
    var approved = false
    /// Word-level karaoke timing of the original text. Optional so older documents still open.
    var originalTiming: [TimedWord]?
    /// Word-level karaoke timing of the translated text.
    var translationTiming: [TimedWord]?
    /// Timing-assisted rhythm verification report from the latest translation. Optional so older documents still open.
    var timingReview: TimingReviewReport? = nil
    /// Display tag such as "Chorus · Hamilton".
    var tag: String? { let parts = [section, speaker].compactMap { $0 }; return parts.isEmpty ? nil : parts.joined(separator: " · ") }
    /// Prompt prefix such as "[Chorus] Hamilton: ".
    var label: String { (section.map { "[\($0)] " } ?? "") + (speaker.map { "\($0): " } ?? "") }

    /// Returns the saved timing review only while the translation and its analyzed timing inputs still match.
    func activeTimingReview(in lines: [LyricLine]) -> TimingReviewReport? {
        guard let timingReview, timingReview.isValid(for: self, in: lines) else { return nil }
        return timingReview
    }

    /// Resolve from the current original so older documents can discard stale syllable estimates.
    func japaneseMeter(trackText: String) -> (count: Int?, morae: [String], beats: String?)? {
        let morae = JapaneseMeter.morae(for: original, trackText: trackText)
        guard morae != nil || JapaneseMeter.isJapanese(original, trackText: trackText) else { return nil }
        let count = morae?.count ?? moraCount
        let hasBeats = count == moraCount && count == stress.count && syllables == 0 &&
            !stress.isEmpty && stress.allSatisfy { $0 == "0" || $0 == "1" }
        return (count, morae ?? [], hasBeats ? stress : nil)
    }
}
/// One translation run over a set of lines, kept so it can be resumed.
struct TranslationJob: Codable, Identifiable, Hashable {
    enum State: String, Codable { case running, stopped, failed, completed }
    var id = UUID()
    var created = Date()
    var updated = Date()
    var title: String
    var instruction = ""
    var useFlowcy: Bool?
    /// Every line in the job, in song order.
    var lineIDs: [UUID]
    /// Lines not translated yet.
    var pendingIDs: [UUID] = []
    var state = State.running
    var status = "Starting"
    var error: String?

    /// Stable identities captured when the planner or verifier reports a rhyme problem.
    var rhymeConflictIDs: [UUID]?

    var needsRhymeResolution: Bool {
        state == .failed && (rhymeConflictIDs != nil ||
            status == "Translation blocked · rhyme constraints need changes" || status.hasSuffix("need rhyme review"))
    }

    func rhymePartners(in lines: [LyricLine]) -> [LyricLine] {
        let affected: Set<UUID>
        if let rhymeConflictIDs {
            affected = Set(rhymeConflictIDs)
        } else {
            // Older jobs only saved the planner's diagnostic. Read its formatted headers,
            // never unrelated numbers from the model's free-form explanation.
            let headers = (error ?? "").matches(of: #/(?:Cannot satisfy rhymes within the selected lines\. |; )Lines (\d+(?:, \d+)*):/#)
            let numbers = Set(headers.flatMap { $0.1.components(separatedBy: ", ").compactMap(Int.init) })
            affected = Set(lines.enumerated().compactMap { numbers.contains($0.offset + 1) ? $0.element.id : nil })
        }
        let partners = affected.subtracting(pendingIDs)
        return lines.filter { partners.contains($0.id) && !$0.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    init(title: String, instruction: String, lineIDs: [UUID]) {
        self.title = title
        self.instruction = instruction
        self.lineIDs = lineIDs
        self.pendingIDs = lineIDs
    }
}
struct AgentSetting: Codable, Identifiable {
    var id: String
    var provider = "Codex"
    var model = ""
    var acpClientID: String?
    var executable = ""
    var arguments = ""
}
/// Remotion-compatible project rendered by MotionSwift. It reads timings from song.json at render time.
struct LyricVideoScript: Codable, Identifiable {
    var id = UUID()
    var track: String
    /// Single-file script from earlier versions; `files` supersedes it.
    var source = ""
    /// Agent-owned files under src/, keyed by relative path, e.g. "video.tsx".
    var files: [String: String]?
    /// Generated raster layers, keyed by filename under public/scenes/.
    var assets: [String: Data]?
    var style: String
    var agent: String
    var created = Date()
    /// Storyboard this video was made from, when it had one.
    var storyboardID: UUID?
    /// The storyboard version it was made from; nil is the first version.
    var storyboardVersionID: UUID?
    /// First version of a video without a storyboard that was refined.
    var rootID: UUID?
    /// What changed from the version before.
    var note: String?
    var refinementChat: PreviewRefinementChat.Saved?
    /// Versions of one video share this id.
    var familyID: UUID { storyboardID ?? rootID ?? id }

    init(track: String, files: [String: String], assets: [String: Data]? = nil, style: String, agent: String,
         storyboardID: UUID? = nil, storyboardVersionID: UUID? = nil) {
        self.track = track; self.files = files; self.assets = assets; self.style = style; self.agent = agent
        self.storyboardID = storyboardID; self.storyboardVersionID = storyboardVersionID
    }
    /// Saves this as the next version of `previous`.
    mutating func follow(_ previous: LyricVideoScript, note: String) {
        storyboardID = previous.storyboardID
        storyboardVersionID = previous.storyboardVersionID
        rootID = previous.storyboardID == nil ? previous.familyID : nil
        self.note = note
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        track = try c.decode(String.self, forKey: .track)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        files = try c.decodeIfPresent([String: String].self, forKey: .files)
        assets = try c.decodeIfPresent([String: Data].self, forKey: .assets)
        style = try c.decodeIfPresent(String.self, forKey: .style) ?? "Director’s cut"
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? ""
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        storyboardID = try c.decodeIfPresent(UUID.self, forKey: .storyboardID)
        storyboardVersionID = try c.decodeIfPresent(UUID.self, forKey: .storyboardVersionID)
        rootID = try c.decodeIfPresent(UUID.self, forKey: .rootID)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        refinementChat = try c.decodeIfPresent(PreviewRefinementChat.Saved.self, forKey: .refinementChat)
    }
}
struct Revision: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var label: String
    var lines: [LyricLine]
    var direction: String
    var speakerNames: [String]?
}
/// Tokens used by one agent call. Prices are not stored; they are applied live from Vercel AI Gateway.
struct UsageRecord: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var date = Date()
    var agent: String
    var provider: String
    /// Model the agent reported or was configured with; empty when the provider default was not reported.
    var model: String
    var step: String
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// Cost reported by the client itself (Claude Code), kept for reference.
    var reportedCostUSD: Double?
}
/// One formatting or translation run and every agent call it made.
struct UsageSession: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var date = Date()
    var title: String
    var records: [UsageRecord] = []
}
/// Cost of one agent call, computed in the background and saved so statistics open instantly.
struct PricedUsage: Codable, Hashable, Sendable {
    var cost: Double?
    /// AI Gateway model id the call was priced as.
    var gatewayModel: String?
}
/// Saved usage statistics: per-call prices and the price list they were computed with.
struct UsageStatsCache: Codable, Hashable, Sendable {
    var priceSignature = 0
    var pricedAt: Date?
    var records: [UUID: PricedUsage] = [:]
}
struct Song: Codable {
    var publicationID: UUID?
    /// Stable id for the locally saved chat-agent conversation. Optional so older documents still open.
    var conversationID: UUID?
    var target = "English"
    var direction = ""
    var lines: [LyricLine] = []
    /// Includes speakers with no assigned lines. Older files get their initial names from their lyrics.
    var speakerNames: [String]?
    var versions: [Revision] = []
    var agents = ["Direction", "Rhythm and rhyme", "Translator", "Reviewer", "Reviser"].map { AgentSetting(id: $0) }
    /// Agent used to clean up pasted lyrics. Optional so older documents still open.
    var formatter: AgentSetting?
    /// Token usage per run. Optional so older documents still open.
    var usageLog: [UsageSession]?
    /// Cached usage statistics. Optional so older documents still open.
    var usageStats: UsageStatsCache?
    /// Apple Music recording used for playback and karaoke timing.
    var appleMusic: AppleMusicTrack?
    /// Identifies the storyboard soundtrack in this Mac's settings.
    var storyboardMusicID: UUID?
    /// Seconds added to every Space press to compensate for reaction time.
    var timingOffset: Double?
    /// Translation runs, newest first, so stopped or interrupted ones can be resumed. Optional so older documents still open.
    var translationJobs: [TranslationJob]?
    /// Single saved lyric video from an earlier build; read once into `videoHistory`.
    var lyricVideo: LyricVideoScript?
    /// Agent-written lyric videos, newest first. Optional so older documents still open.
    var videoScripts: [LyricVideoScript]?
    var videoHistory: [LyricVideoScript] {
        get { videoScripts ?? lyricVideo.map { [$0] } ?? [] }
        set {
            // Keep the 12 newest videos with all their versions.
            let kept = Set(newValue.map(\.familyID).reduce(into: [UUID]()) { if !$0.contains($1) { $0.append($1) } }.prefix(12))
            videoScripts = newValue.filter { kept.contains($0.familyID) }
            lyricVideo = nil
        }
    }
    /// Each video once, as its versions with the newest first.
    var videoFamilies: [[LyricVideoScript]] {
        videoHistory.reduce(into: [[LyricVideoScript]]()) { families, video in
            if let index = families.firstIndex(where: { $0[0].familyID == video.familyID }) { families[index].append(video) }
            else { families.append([video]) }
        }
    }
    /// Music video plans, newest first. Optional so older documents still open.
    var videoStoryboards: [VideoStoryboard]?
    var storyboards: [VideoStoryboard] {
        get { videoStoryboards ?? [] }
        set { videoStoryboards = newValue.isEmpty ? nil : newValue }
    }
    mutating func deleteStoryboardVersion(_ version: VideoStoryboard, of id: UUID) {
        guard let index = storyboards.firstIndex(where: { $0.id == id }) else { return }
        storyboards[index].history?.removeAll { $0.versionID == version.versionID }
    }
    /// Lyric video director agent. Optional so older documents still open.
    var videoDirector: AgentSetting?
    var jobs: [TranslationJob] {
        get { translationJobs ?? [] }
        set { translationJobs = newValue }
    }
    var usage: [UsageSession] {
        get { usageLog ?? [] }
        set { usageLog = newValue }
    }
    /// Formatting agent, falling back to the direction agent's client and model until the user picks one.
    var formatting: AgentSetting {
        get { formatter ?? { var base = agents.first ?? AgentSetting(id: ""); base.id = "Formatting agent"; return base }() }
        set { formatter = newValue }
    }
    /// Lyrics as editable text, with speaker and section tags restored where they change.
    var sourceText: String {
        var output: [String] = [], speaker: String?, section: String?
        for line in lines {
            if let next = line.section, next != section { if !output.isEmpty { output.append("") }; output.append("[\(next)]") }
            if let next = line.speaker, next != speaker { output.append("[\(next.uppercased())]") }
            speaker = line.speaker; section = line.section
            output.append(line.original)
        }
        return output.joined(separator: "\n")
    }
    mutating func checkpoint(_ label: String) {
        versions.append(Revision(label: label, lines: lines, direction: direction, speakerNames: speakerNames))
    }

    var speakers: [String] {
        Set((speakerNames ?? []) + lines.compactMap(\.speaker)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func canNameSpeaker(_ name: String, replacing old: String? = nil) -> Bool {
        !name.isEmpty && name != old && !speakers.contains { $0 != old && $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    @discardableResult mutating func addSpeaker(_ name: String) -> Bool {
        guard canNameSpeaker(name) else { return false }
        checkpoint("Before adding speaker")
        speakerNames = speakers + [name]
        return true
    }

    /// A rename follows every current line assigned to that speaker. Removal unassigns those lines.
    /// Drops saved timing reviews whose translated text or participating timing inputs no longer match.
    mutating func invalidateStaleTimingReviews() {
        let snapshot = lines
        for index in lines.indices {
            if let report = lines[index].timingReview, !report.isValid(for: snapshot[index], in: snapshot) {
                lines[index].timingReview = nil
            }
        }
    }

    @discardableResult mutating func replaceSpeaker(_ old: String, with name: String?) -> Bool {
        guard speakers.contains(old), name.map({ canNameSpeaker($0, replacing: old) }) ?? true else { return false }
        checkpoint(name == nil ? "Before removing speaker" : "Before renaming speaker")
        speakerNames = speakers.filter { $0 != old } + [name].compactMap { $0 }
        for index in lines.indices where lines[index].speaker == old { lines[index].speaker = name }
        invalidateStaleTimingReviews()
        return true
    }

    @discardableResult mutating func assignSpeaker(_ speaker: String?, to id: UUID) -> Bool {
        guard let index = lines.firstIndex(where: { $0.id == id }), speaker.map(speakers.contains) ?? true else { return false }
        guard lines[index].speaker != speaker else { return true }
        checkpoint("Before changing speaker on line \(index + 1)")
        speakerNames = speakers
        lines[index].speaker = speaker
        invalidateStaleTimingReviews()
        return true
    }

    mutating func insertLine(_ original: String, translation: String, speaker: String?, relativeTo id: UUID, after: Bool) -> UUID? {
        guard let index = lines.firstIndex(where: { $0.id == id }), !original.isEmpty,
              speaker.map(speakers.contains) ?? true else { return nil }
        let previousIDs = lines.map(\.id)
        let line = LyricLine(original: original, speaker: speaker, section: lines[index].section, translated: translation)
        checkpoint("Before inserting line")
        lines.insert(line, at: after ? index + 1 : index)
        remapRhymePartners(from: previousIDs)
        invalidateStaleTimingReviews()
        return line.id
    }

    mutating func deleteLines(_ ids: Set<UUID>) {
        let previousIDs = lines.map(\.id)
        lines.removeAll { ids.contains($0.id) }
        remapRhymePartners(from: previousIDs)
        invalidateStaleTimingReviews()
    }

    /// Rhyme links are saved as one-based positions. Follow surviving lines by identity after an edit.
    private mutating func remapRhymePartners(from previousIDs: [UUID], excluding changedIDs: Set<UUID> = []) {
        var positions: [UUID: Int] = [:]
        for (index, line) in lines.enumerated() where !changedIDs.contains(line.id) {
            positions[line.id] = index + 1
        }
        let newNumbers = previousIDs.map { positions[$0] }
        for index in lines.indices {
            lines[index].rhymes = lines[index].rhymes.compactMap { rhyme in
                rhyme.remappingPartners { old in
                    guard old > 0, old <= newNumbers.count else { return nil }
                    return newNumbers[old - 1]
                }
            }
        }
    }
    /// Joins the given lines, in song order, into one line at the first one's position. Returns the merged line's id.
    @discardableResult mutating func merge(_ ids: Set<UUID>) -> UUID? {
        let indices = lines.indices.filter { ids.contains(lines[$0].id) }
        guard let first = indices.first, indices.count > 1 else { return nil }
        let parts = indices.map { lines[$0] }
        func join(_ texts: [String]) -> String {
            texts.filter { !$0.isEmpty }.reduce("") { result, next in
                guard let last = result.last, let head = next.first else { return result + next }
                // No space between CJK characters; a space everywhere else.
                return result + (last.isCJK && head.isCJK ? "" : " ") + next
            }
        }
        var merged = parts[0]
        merged.original = join(parts.map(\.original))
        merged.translated = parts.allSatisfy { !$0.translated.isEmpty } ? join(parts.map(\.translated)) : ""
        merged.review = ""
        merged.comment = parts.map(\.comment).filter { !$0.isEmpty }.joined(separator: "\n")
        merged.approved = false
        merged.syllables = 0; merged.moraCount = nil; merged.stress = ""; merged.rhymes = []
        merged.originalTiming = parts.allSatisfy { $0.originalTiming != nil } ? parts.flatMap { $0.originalTiming ?? [] } : nil
        merged.translationTiming = !merged.translated.isEmpty && parts.allSatisfy { $0.translationTiming != nil } ? parts.flatMap { $0.translationTiming ?? [] } : nil
        merged.timingReview = nil
        let previousIDs = lines.map(\.id)
        for index in indices.reversed() { lines.remove(at: index) }
        lines.insert(merged, at: first)
        remapRhymePartners(from: previousIDs, excluding: [merged.id])
        invalidateStaleTimingReviews()
        return merged.id
    }
    /// Replaces one line with several. Translations are kept only when there is one per new line.
    @discardableResult mutating func split(_ id: UUID, originals: [String], translations: [String]) -> [UUID] {
        guard let index = lines.firstIndex(where: { $0.id == id }), originals.count > 1 else { return [] }
        let source = lines[index]
        let keep = translations.count == originals.count
        let pieces = originals.enumerated().map { offset, text in
            LyricLine(original: text, speaker: source.speaker, section: source.section, translated: keep ? translations[offset] : "", comment: source.comment)
        }
        let previousIDs = lines.map(\.id)
        lines.replaceSubrange(index...index, with: pieces)
        remapRhymePartners(from: previousIDs)
        invalidateStaleTimingReviews()
        return pieces.map(\.id)
    }

    /// Replace all selected lines together so an old backlink cannot revive a removed rhyme.
    /// Keys are zero-based indices and stored partner numbers are one-based.
    mutating func replaceAnalysisRhymes(_ results: [Int: [Rhyme]]) {
        guard !results.isEmpty else { return }
        let count = lines.count
        for index in lines.indices {
            if let fresh = results[index] {
                lines[index].rhymes = fresh.compactMap { rhyme in
                    rhyme.remappingPartners { number in
                        number > 0 && number <= count && number != index + 1 ? number : nil
                    }
                }
            } else {
                lines[index].rhymes = lines[index].rhymes.compactMap { rhyme in
                    rhyme.remappingPartners { number in
                        number > 0 && number <= count && results[number - 1] == nil ? number : nil
                    }
                }
            }
        }
        // A relationship reported by either endpoint should appear in both lines' details.
        for index in results.keys.sorted() where lines.indices.contains(index) {
            for rhyme in lines[index].rhymes {
                for number in rhyme.relatedLines {
                    let partner = number - 1
                    if !lines[partner].rhymes.contains(where: { $0.sound == rhyme.sound && $0.relatedLines.contains(index + 1) }) {
                        lines[partner].rhymes.append(Rhyme(words: rhyme.words, sound: rhyme.sound, relatedLines: [index + 1]))
                    }
                }
            }
        }
    }
    /// Stores a fresh rhyme analysis, including incoming links from fixed partners.
    /// Only editable partners receive reciprocal links during a scoped translation.
    /// `relatedLines` are 1-based; self-references (an internal rhyme) are dropped.
    mutating func setRhymes(_ rhymes: [Rhyme], at index: Int, editableLineIDs: Set<UUID>? = nil) {
        let number = index + 1
        var own = rhymes.map { r in
            var r = r
            r.relatedLines = Set(r.relatedLines).filter { $0 > 0 && $0 <= lines.count && $0 != number }.sorted()
            return r
        }
        // Partners that already link to this line.
        for (k, other) in lines.enumerated() where k != index {
            for r in other.rhymes where r.relatedLines.contains(number) && !own.contains(where: { $0.relatedLines.contains(k + 1) }) {
                own.append(Rhyme(words: r.words, sound: r.sound, relatedLines: [k + 1]))
            }
        }
        lines[index].rhymes = own
        // Make this line's partners link back.
        for r in own {
            for partner in r.relatedLines {
                let p = partner - 1
                guard p != index, lines.indices.contains(p) else { continue }
                if let editableLineIDs, !editableLineIDs.contains(lines[p].id) { continue }
                if let i = lines[p].rhymes.firstIndex(where: { $0.sound == r.sound || $0.relatedLines.contains(number) }) {
                    if !lines[p].rhymes[i].relatedLines.contains(number) { lines[p].rhymes[i].relatedLines.append(number); lines[p].rhymes[i].relatedLines.sort() }
                } else {
                    lines[p].rhymes.append(Rhyme(words: r.words, sound: r.sound, relatedLines: [number]))
                }
            }
        }
    }
}
struct LyricDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.lyricDocument] }
    var song = Song()
    init() {}
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        song = try MediaArchive.decode(Song.self, from: data)
        for board in song.storyboards {
            try? FlowcyMediaJournal(boardID: board.id).pruneSavedResults(in: board)
        }
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try MediaArchive.encode(song))
    }
}
@main struct LyricStudioApp: App {
    @StateObject private var updates = AppUpdates()
    init() {
        NSWindow.allowsAutomaticWindowTabbing = true
        AppNotifications.configure()
    }

    var body: some Scene { DocumentGroup(newDocument: LyricDocument()) { file in
        StudioView(document: file.$document, title: file.fileURL?.deletingPathExtension().lastPathComponent ?? "")
    }
        .commands { CommandGroup(after: .appInfo) { Button("Check for Updates…") { updates.check() }.disabled(!updates.available) } }
        DocumentGroup(viewing: CharacterDesignDocument.self) { document in
            CharacterDesignPreview(file: document.document.file)
                .frame(minWidth: 360, minHeight: 320)
        }
        .defaultSize(width: 760, height: 640)
        Settings { AppSettingsView() }
    }
}

/// Configure the document window before display so AppKit supplies its native tab bar.
struct DocumentWindowTabs: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> TabConfigurationView {
        let view = TabConfigurationView()
        view.onWindow = onWindow
        return view
    }
    func updateNSView(_ nsView: TabConfigurationView, context: Context) {}

    final class TabConfigurationView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.tabbingIdentifier = "app.rxlab.LyricStudio.documents"
            window.tabbingMode = .preferred
            onWindow?(window)
        }
    }
}

private extension Character {
    /// Han, kana and hangul, which are written without spaces between words.
    var isCJK: Bool {
        unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }
}
