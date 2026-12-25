import SwiftUI
import AppKit
import CoreText
import NaturalLanguage
import RxAgentSDK

/// Detail page for a single lyric line: original, translation, estimated meter and rhymes.
struct LineDetailView: View {
    let line: LyricLine
    let number: Int
    let total: Int
    let lines: [LyricLine]
    let busy: Bool
    var music: AppleMusicTrack? = nil
    var translationTarget = ""
    @AppStorage("lyricDetailReadingStyle") private var readingStyle = KaraokeReadingStyle.romaji
    @State private var playbackError: String?
    @State private var startingPlayback = false
    var onReview: () -> Void
    var onTranslate: () -> Void
    var onTranslateWithInstructions: () -> Void
    var onAnalyze: () -> Void
    var onEditTranslation: () -> Void
    var onDeleteTranslation: () -> Void
    var onSelectLine: (Int) -> Void

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    lyricCard
                    actions
                    let cardLayout = geometry.size.width >= 820
                        ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                        : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                    cardLayout {
                        meterCard
                        rhymeCard
                    }
                    if !line.review.isEmpty || activeTimingReview != nil { reviewCard }
                }
                .padding(.horizontal, 40).padding(.vertical, 32)
                .frame(width: min(900, geometry.size.width), alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollContentBackground(.hidden)
        }

        .alert("Apple Music", isPresented: Binding(get: { playbackError != nil }, set: { if !$0 { playbackError = nil } })) {
            Button("OK") { playbackError = nil }
        } message: { Text(playbackError ?? "") }
    }

    // MARK: Header

    var header: some View {
        HStack(spacing: 10) {
            Text("Line \(number)").font(.subheadline.weight(.semibold)).monospacedDigit()
            Text("of \(total)").font(.subheadline).foregroundStyle(.secondary)
            if let section = line.section { Pill(text: section, systemImage: "rectangle.3.group", tint: .purple) }
            if let speaker = line.speaker { Pill(text: speaker, systemImage: "person.fill", tint: .blue) }
            Spacer()
            Pill(text: status.title, systemImage: status.icon, tint: status.tint)
        }
    }

    var status: (title: String, icon: String, tint: Color) {
        if line.approved { return ("Approved", "checkmark.seal.fill", .green) }
        if line.translated.isEmpty { return ("Original", "doc.text", .secondary) }
        return ("Awaiting review", "hourglass", .orange)
    }

    // MARK: Lyrics

    var lyricCard: some View {
        let readingTrack = KaraokeTrack.allCases.first { track in
            track.supportsReadings(for: line.text(track), translationTarget: translationTarget,
                                   trackText: lines.lazy.map { $0.text(track) }.joined(separator: "\n"))
        }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    SectionLabel(title: "Original", systemImage: "text.quote")
                    Spacer()
                    if readingTrack == .original { KaraokeReadingPicker(style: $readingStyle) }
                    linePlayButton(.original)
                }
                lyricText(.original, size: 30, weight: .semibold)
            }
            .padding(24)
            Divider().padding(.horizontal, 24)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionLabel(title: "Translation", systemImage: "character.bubble")
                    Spacer()
                    if readingTrack == .translation { KaraokeReadingPicker(style: $readingStyle) }
                    linePlayButton(.translation)
                }
                if line.translated.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").foregroundStyle(.tint)
                        Text("Your singable translation will appear here.").foregroundStyle(.secondary)
                    }
                    .font(.title3)
                } else {
                    lyricText(.translation, size: 24, weight: .medium)
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.separator.opacity(0.6)))
    }

    @ViewBuilder
    func lyricText(_ track: KaraokeTrack, size: CGFloat, weight: Font.Weight) -> some View {
        let text = line.text(track)
        let words = TimedWord.split(text)
        let readings = TimedWord.pronunciations(for: [words], style: readingStyle,
                                               languageHint: track.romanizationLanguage(translationTarget: translationTarget),
                                               trackText: lines.lazy.map { $0.text(track) }.joined(separator: "\n"))[0]
        if readings.contains(where: { $0 != nil }) {
            let original = track == .original
            AnnotatedLyricText(text: text, words: words, readings: readings,
                               font: .systemFont(ofSize: size, weight: original ? .semibold : .medium),
                               color: original ? .labelColor : .controlAccentColor)
        } else {
            Text(verbatim: text).font(.system(size: size, weight: weight))
                .foregroundStyle(track == .original ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    func linePlayButton(_ track: KaraokeTrack) -> some View {
        if let music, line.words(track).contains(where: \.isTimed) {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let playback = MusicPlayback.shared
                let playing = playback.loadedID == music.id && playback.isPlaying
                Button(playing ? "Pause" : "Play Line", systemImage: playing ? "pause.circle.fill" : "play.circle.fill") {
                    if playback.loadedID == music.id && playback.isPlaying {
                        playback.pause()
                    } else {
                        startingPlayback = true
                        Task { @MainActor in
                            defer { startingPlayback = false }
                            do {
                                try await playback.load(music)
                                try await playback.playLine(line.words(track))
                            } catch { playbackError = error.localizedDescription }
                        }
                    }
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).font(.title2)
                .disabled(startingPlayback || playback.loading)
                .help(playing ? "Pause Apple Music playback" : "Play this line’s timed \(track.rawValue.lowercased()) words")
            }
        }
    }

    var actions: some View {
        HStack(spacing: 10) {
            Menu {
                Button("Translate with Instructions…", systemImage: "text.bubble", action: onTranslateWithInstructions)
            } label: {
                Label(line.translated.isEmpty ? "Translate line" : "Retranslate", systemImage: "wand.and.sparkles")
            } primaryAction: {
                onTranslate()
            }
            .menuStyle(.button)
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .help("Click to translate; open the menu to add instructions or pick more lines")
            Button(action: onEditTranslation) { Label(line.translated.isEmpty ? "Write translation" : "Edit translation", systemImage: "pencil") }
                .buttonStyle(.bordered)
                .help("Type or change this line’s translation yourself")
            Button(action: onReview) { Label("Review line", systemImage: "checkmark.bubble") }
                .buttonStyle(.bordered)
            Spacer()
            if !line.translated.isEmpty {
                Button(role: .destructive, action: onDeleteTranslation) { Label("Delete translation", systemImage: "eraser") }
                    .buttonStyle(.borderless)
            }
        }
        .controlSize(.large)
        .disabled(busy)
    }

    // MARK: Meter

    var meterCard: some View {
        let japanese = line.japaneseMeter(trackText: lines.map(\.original).joined(separator: "\n"))
        return Card {
            HStack(alignment: .firstTextBaseline) {
                SectionLabel(title: "Estimated meter", systemImage: "waveform")
                Spacer()
                if let japanese {
                    if let count = japanese.count { meterCount(count, unit: count == 1 ? "mora" : "morae") }
                } else if line.syllables > 0 {
                    meterCount(line.syllables, unit: line.syllables == 1 ? "syllable" : "syllables")
                }
            }
            if let japanese {
                if let beats = japanese.beats {
                    beatChart(beats, morae: japanese.morae)
                } else {
                    if !japanese.morae.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(Array(japanese.morae.enumerated()), id: \.offset) { _, mora in
                                    Text(verbatim: mora)
                                        .font(.body.weight(.medium))
                                        .padding(.horizontal, 6).frame(minWidth: 28, minHeight: 28)
                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Mora sequence: \(japanese.morae.joined(separator: ", "))")
                        }
                    }
                    Button("Estimate beats…", action: onAnalyze)
                        .buttonStyle(.link).disabled(busy)
                }
            } else if line.stress.isEmpty {
                Text(line.syllables > 0 ? "No stress pattern recorded." : "Analyze the line to see its estimated meter.").font(.callout).foregroundStyle(.secondary)
            } else {
                beatChart(line.stress)
            }
        }
    }

    private func beatChart(_ pattern: String, morae: [String]? = nil) -> some View {
        let japanese = morae != nil
        return VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(Array(pattern.enumerated()), id: \.offset) { index, beat in
                        let strong = beat == "1"
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(strong ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                                .frame(width: 18, height: strong ? 44 : 20)
                            if let morae, morae.indices.contains(index) {
                                Text(verbatim: morae[index]).font(.body.weight(.medium))
                            } else {
                                Text("\(index + 1)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(japanese ? "Estimated mora beats \(pattern)" : "Stress pattern \(pattern)")
            }
            HStack(spacing: 14) {
                Legend(style: AnyShapeStyle(.tint), title: japanese ? "Strong beat" : "Stressed")
                Legend(style: AnyShapeStyle(.quaternary), title: japanese ? "Weak beat" : "Unstressed")
            }
        }
    }

    private func meterCount(_ count: Int, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(count)").font(.title2.weight(.semibold)).monospacedDigit()
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Rhymes

    var rhymeCard: some View {
        Card {
            HStack {
                SectionLabel(title: "Original rhymes", systemImage: "link")
                Spacer()
                if !line.rhymes.isEmpty { Text("\(line.rhymes.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            }
            if line.rhymes.isEmpty {
                let analyzed = line.syllables > 0 || line.moraCount != nil || !line.stress.isEmpty
                Text(analyzed ? "No rhymes found." : "Analyze the line to find internal rhymes and rhyming lines.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(line.rhymes.enumerated()), id: \.offset) { index, rhyme in
                        if index > 0 { Divider() }
                        RhymePopoverRow(rhyme: rhyme, lines: lines, onSelectLine: onSelectLine)
                        .padding(.vertical, 10)
                    }
                }
            }
            Button("Analyze Rhyme & Rhythm…", systemImage: "waveform", action: onAnalyze)
                .buttonStyle(.link)
                .disabled(busy || line.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // MARK: Review

    private var activeTimingReview: TimingReviewReport? {
        line.activeTimingReview(in: lines)
    }

    var reviewCard: some View {
        Card {
            HStack(spacing: 10) {
                SectionLabel(title: "Agent review", systemImage: "text.bubble")
                Spacer()
                if let timing = activeTimingReview {
                    let badge: (icon: String, tint: Color) = {
                        switch timing.status {
                        case .verified: ("checkmark.circle.fill", .green)
                        case .auditionRecommended: ("exclamationmark.triangle.fill", .orange)
                        case .unverified: ("questionmark.circle", .yellow)
                        }
                    }()
                    Pill(text: timing.status.title, systemImage: badge.icon, tint: badge.tint)
                }
            }
            if let timing = activeTimingReview {
                timingReviewSection(timing)
                if !line.review.isEmpty { Divider() }
            }
            if !line.review.isEmpty {
                MarkdownView(text: line.review)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func timingReviewSection(_ timing: TimingReviewReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !timing.phrases.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Original phrasing & pauses")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(timing.phrases.enumerated()), id: \.element.id) { offset, phrase in
                                if offset > 0 {
                                    let prevPause = timing.phrases[offset - 1].pauseAfter
                                    VStack(spacing: 2) {
                                        Image(systemName: "pause.circle")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let prevPause {
                                            Text(String(format: "%.2fs", prevPause))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 2)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(verbatim: phrase.originalText)
                                            .font(.callout.weight(.medium))
                                        if phrase.pace == .fast {
                                            Text("Fast")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .foregroundStyle(.orange)
                                                .background(.orange.opacity(0.14), in: Capsule())
                                        }
                                        if phrase.possibleElongatedTail {
                                            Text("Held tail")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .foregroundStyle(.blue)
                                                .background(.blue.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    if !phrase.translatedText.isEmpty {
                                        Text(verbatim: phrase.translatedText)
                                            .font(.callout)
                                            .foregroundStyle(.tint)
                                    }
                                    if let window = phrase.timeWindowLabel {
                                        Text(window)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }
            }
            if !timing.hints.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(timing.hints) { hint in
                        let tint: Color = hint.isHardOverflow ? .orange : (hint.kind == .timingUnverified ? .yellow : .orange)
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: hint.isHardOverflow ? "exclamationmark.triangle.fill" : "waveform")
                                .foregroundStyle(tint)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(hint.message)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 8) {
                                    if !hint.excerpt.isEmpty {
                                        Text("“\(hint.excerpt)”")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    if let window = hint.timeWindowLabel {
                                        Text(window)
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                            if let music, let start = hint.startTime, let end = hint.endTime, end > start {
                                Button("Audition", systemImage: "play.circle.fill") {
                                    startingPlayback = true
                                    Task { @MainActor in
                                        defer { startingPlayback = false }
                                        do {
                                            try await MusicPlayback.shared.load(music)
                                            try await MusicPlayback.shared.playRange(start: start, end: end)
                                        } catch { playbackError = error.localizedDescription }
                                    }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .font(.title3)
                                .disabled(startingPlayback || MusicPlayback.shared.loading)
                                .help("Audition this phrase in Apple Music")
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            } else {
                Text(timing.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Keeps the lyric selectable as one string and draws its readings on a shared baseline in each row.
private struct AnnotatedLyricText: NSViewRepresentable {
    let text: String
    let words: [TimedWord]
    let readings: [String?]
    let font: NSFont
    let color: NSColor

    private let horizontalInset: CGFloat = 4
    private var readingFont: NSFont { .systemFont(ofSize: font.pointSize * 0.4, weight: .semibold) }
    private var readingHeight: CGFloat { ceil(readingFont.ascender - readingFont.descender) + 4 }

    func makeNSView(context: Context) -> ReadingLyricTextView {
        let view = ReadingLyricTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        return view
    }

    func updateNSView(_ view: ReadingLyricTextView, context: Context) {
        view.textContainerInset = NSSize(width: horizontalInset, height: readingHeight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = readingHeight
        let lyric = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
        var position = text.startIndex
        view.captions = zip(words, readings).compactMap { word, reading in
            guard let range = text.range(of: word.text, options: .literal, range: position..<text.endIndex) else { return nil }
            position = range.upperBound
            guard let reading else { return nil }
            let spoken = text[range].trimmingCharacters(in: .punctuationCharacters)
            let anchor = text.range(of: spoken, options: .literal, range: range) ?? range
            return ReadingLyricTextView.Caption(range: NSRange(anchor, in: text), reading: reading)
        }
        view.readingFont = readingFont
        view.readingColor = color
        if let storage = view.textStorage, !storage.isEqual(to: lyric) { storage.setAttributedString(lyric) }
        view.needsDisplay = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReadingLyricTextView, context: Context) -> CGSize? {
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let insets = horizontalInset * 2
        container.containerSize = NSSize(width: max(1, (width ?? .greatestFiniteMagnitude) - insets), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let size = layout.usedRect(for: container).size
        return CGSize(width: width ?? ceil(size.width) + insets, height: ceil(size.height) + readingHeight * 2)
    }
}

private final class ReadingLyricTextView: NSTextView {
    struct Caption {
        let range: NSRange
        let reading: String
    }

    var captions: [Caption] = []
    var readingFont = NSFont.systemFont(ofSize: 12)
    var readingColor = NSColor.labelColor

    override func draw(_ dirtyRect: NSRect) {
        guard let graphics = NSGraphicsContext.current?.cgContext else {
            super.draw(dirtyRect)
            return
        }
        // The text view clips drawing to the text container. Restore the original clip for the readings above it.
        graphics.saveGState()
        super.draw(dirtyRect)
        graphics.restoreGState()

        guard let layout = layoutManager, let container = textContainer else { return }
        let origin = textContainerOrigin
        let attributes: [NSAttributedString.Key: Any] = [
            .font: readingFont, NSAttributedString.Key(kCTForegroundColorAttributeName as String): readingColor.cgColor
        ]

        for caption in captions {
            let glyphs = layout.glyphRange(forCharacterRange: caption.range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            var rowGlyphs = NSRange()
            let row = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &rowGlyphs)
            let anchor = layout.boundingRect(forGlyphRange: NSIntersectionRange(glyphs, rowGlyphs), in: container)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: caption.reading, attributes: attributes))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            guard width > 0, anchor.width > 0 else { continue }
            let scale = min(1, anchor.width / width)
            let x = origin.x + anchor.midX - width * scale / 2
            let baseline = origin.y + row.minY + readingFont.descender - 2

            graphics.saveGState()
            graphics.translateBy(x: x, y: baseline)
            graphics.scaleBy(x: scale, y: -1)
            graphics.textMatrix = .identity
            graphics.textPosition = .zero
            CTLineDraw(line, graphics)
            graphics.restoreGState()
        }
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator.opacity(0.6)))
    }
}

private struct SectionLabel: View {
    let title: String
    let systemImage: String
    var body: some View {
        Label(title.uppercased(), systemImage: systemImage)
            .font(.caption.weight(.semibold)).tracking(0.6).foregroundStyle(.secondary)
    }
}

private struct Pill: View {
    let text: String
    let systemImage: String
    let tint: Color
    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

private struct Legend: View {
    let style: AnyShapeStyle
    let title: String
    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(style).frame(width: 10, height: 10)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct RhymePopoverRow: View {
    let rhyme: Rhyme
    let lines: [LyricLine]
    let onSelectLine: (Int) -> Void
    @State private var presented = false

    private var related: [Int] {
        Array(Set(rhyme.relatedLines)).sorted().filter { lines.indices.contains($0 - 1) }
    }

    var body: some View {
        Button { presented = true } label: {
            HStack {
                Text("/\(rhyme.sound)/").font(.callout.monospaced()).foregroundStyle(.tint)
                Text(rhyme.words).lineLimit(2)
                Spacer()
                Image(systemName: "text.bubble")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show related lyric lines")
        .popover(isPresented: $presented) {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(rhyme.words) · /\(rhyme.sound)/").font(.headline)
                Text("Original rhyme · related lines").font(.caption).foregroundStyle(.secondary)
                if related.isEmpty {
                    Text("No related lines recorded. This may be an internal rhyme.")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(related, id: \.self) { number in
                                let partner = lines[number - 1]
                                VStack(alignment: .leading, spacing: 6) {
                                    Button("Line \(number) \(partner.label)") {
                                        presented = false
                                        onSelectLine(number)
                                    }
                                    Text(partner.original).textSelection(.enabled)
                                    Text(partner.translated.isEmpty ? "Not translated yet" : partner.translated)
                                        .foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 340)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
    }
}
