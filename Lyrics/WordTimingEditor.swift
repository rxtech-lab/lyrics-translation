import SwiftUI

/// Precise line editing with every timed word in the song on a zoomable timeline: drag words or edges, type exact times,
/// nudge in milliseconds, set edges at the playhead, and audition a single word or the whole line.
struct WordTimingEditor: View {
    @Binding var song: Song
    let track: KaraokeTrack
    let canEditLines: () -> Bool
    let didInsert: (UUID) -> Void
    private var lineCount: Int { song.lines.count }
    private var currentLine: LyricLine? { song.lines.indices.contains(line) ? song.lines[line] : nil }
    @State private var lineEdit: LineEditRequest?
    let load: (Int) -> [TimedWord]
    let readings: [[String?]]
    let save: (Int, [TimedWord]) -> Void
    let playback: MusicPlayback
    let duration: Double
    var report: (String) -> Void

    @State var line: Int
    @State private var words: [TimedWord] = []
    @State private var original: [TimedWord] = []
    @State private var songWords: [[TimedWord]] = []
    @State private var timeline = SongWordTimeline(lines: [], pointsPerSecond: 260)
    /// -1 means no word is selected.
    @State private var selection = 0
    /// Words selected alongside the primary `selection`; dragging any selected word moves them all.
    @State private var extraSelection: Set<Int> = []
    /// Time range swept by a rubber-band selection on the empty track.
    @State private var marquee: (from: Double, to: Double, base: Set<Int>)?
    @State private var visible: ClosedRange<Double> = 0...5
    @State private var pointsPerSecond: Double = 260
    @State private var scrollPosition = ScrollPosition(x: 0)
    @State private var viewport = TimingViewport()
    /// Playhead time and its on-screen offset, held fixed while the zoom slider is being dragged.
    @State private var zoomAnchor: (time: Double, offset: Double)?
    /// Latest slider value not yet applied; coalesces rapid slider changes into one update per run loop.
    @State private var pendingZoom: Double?
    /// Zoom level when the current pinch began.
    @State private var pinchBase: Double?
    /// Every word under the playhead, including simultaneous vocals.
    @State private var playingWords: Set<Int> = []
    @State private var mergingTracks = false
    @State private var mergeTrack = 0
    @State private var drag: DragState?
    /// Undo history for this editor. Each entry is a line's words before (undo) or after (redo) a change.
    @State private var undoStack: [Snapshot] = []
    @State private var redoStack: [Snapshot] = []
    /// The words as last saved for the current line, i.e. the "before" state of the next change.
    @State private var committed: [TimedWord] = []
    /// Time the dragged edge is currently snapped to, drawn as a guide on the timeline.
    @State private var snapGuide: Double?
    @State private var loop = false
    @State private var preroll = 0.5
    @State private var linkEdges = true
    @State private var auditionTask: Task<Void, Never>?
    @State private var confirmRevert = false
    @State private var recorder = WaveformRecorder.shared
    @State private var waveformAttached = false
    @AppStorage("timing.showWaveform") private var showWaveform = true
    @FocusState private var focused: Bool

    enum Edge { case start, end, both }
    struct Snapshot { var lineID: UUID; var words: [TimedWord]; var selection: Int }
    /// `start`/`end` are the dragged span: the word for a trim, or the whole group's bounds for a move.
    struct DragState {
        var index: Int; var edge: Edge; var start: Double; var end: Double
        var group: [Int: (start: Double, end: Double)]
        var neighbours: [Int: (start: Double, end: Double)]
        var snapTargets: [Double]
    }

    /// Distance in points within which a dragged edge snaps to the playhead or another word's edge.
    static let snapDistance: Double = 8

    var selected: TimedWord? { words.indices.contains(selection) ? words[selection] : nil }
    var group: Set<Int> { extraSelection.union(words.indices.contains(selection) ? [selection] : []) }
    func isSelected(_ index: Int) -> Bool { index == selection || extraSelection.contains(index) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            wordStrip
            lane
            zoomBar
            Divider()
            inspector
            Divider()
            TransportBar(playback: playback, duration: duration, report: report)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            // ⌘← / ⌘→ belong to the Previous/Next Line toolbar buttons.
            guard !press.modifiers.contains(.command) else { return .ignored }
            let next = selected == nil ? (press.key == .leftArrow ? words.count - 1 : 0) : selection + (press.key == .leftArrow ? -1 : 1)
            select(next); return .handled
        }
        .onKeyPress(.return) { auditionWord(); return .handled }
        .onKeyPress(.space) { toggle(); return .handled }
        .onKeyPress("[") { setAtPlayhead(.start); return .handled }
        .onKeyPress("]") { setAtPlayhead(.end); return .handled }
        .onKeyPress(.escape) { deselectAll(); return .handled }
        .onKeyPress(characters: ["a"]) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            let timed = words.indices.filter { words[$0].isTimed }
            if selected == nil { selection = timed.first ?? -1 }
            extraSelection = Set(timed).subtracting([selection])
            return .handled
        }
        .onAppear { open(line); focused = true; updateWaveform() }
        .onDisappear { auditionTask?.cancel(); if waveformAttached { recorder.detach(); waveformAttached = false } }
        .onChange(of: showWaveform) { updateWaveform() }
        .onChange(of: recorder.problem) { _, problem in if let problem { report("!" + problem) } }
        .navigationTitle("Line \(line + 1) Timing")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                lineNavigator
                // Window-level shortcuts take precedence over the Edit menu, so ⌘Z undoes timing edits here.
                Button("Undo", systemImage: "arrow.uturn.backward") { undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(undoStack.isEmpty || drag != nil)
                    .help("Undo the last timing change (⌘Z)")
                Button("Redo", systemImage: "arrow.uturn.forward") { redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(redoStack.isEmpty || drag != nil)
                    .help("Redo (⇧⌘Z)")
                Menu("More", systemImage: "ellipsis") {
                    if let currentLine {
                        LineEditActions(lineID: currentLine.id) { lineEdit = $0 }
                            .disabled(!canEditLines() || drag != nil)
                        Divider()
                    }
                    Button("Fill Untimed Words", systemImage: "wand.and.stars") { fillLine() }
                    Button("Revert Line…", systemImage: "arrow.uturn.backward") { confirmRevert = true }.disabled(words == original)
                    Button("Redraw Waveform", systemImage: "waveform.path") {
                        if let id = playback.loadedID { recorder.clear(id); report("Waveform cleared · play the song to draw it again") }
                    }
                    .disabled(playback.loadedID == nil)
                    .help("Forget the recorded waveform, e.g. if other sounds were playing while it was recorded")
                    Divider()
                    Button("Clear Line Timing", systemImage: "eraser", role: .destructive) {
                        words = words.map { TimedWord(text: $0.text, space: $0.space) }; commit(); report("Line timing cleared")
                    }
                }
            }
        }
        .confirmationDialog("Revert this line to how it was when you opened it?", isPresented: $confirmRevert) {
            Button("Revert Line", role: .destructive) { words = original; commit(); fit(); report("Line reverted") }
        }
        .sheet(item: $lineEdit) { request in
            LineEditingSheet(song: $song, request: request, didInsert: { id in
                didInsert(id)
                if let index = song.lines.firstIndex(where: { $0.id == id }) { open(index) }
            }, report: report)
            .disabled(!canEditLines())
        }
        .sheet(isPresented: $mergingTracks) { mergeTrackSheet }
    }

    // MARK: Sections

    var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let tag = currentLine?.tag { Text(tag).font(.caption.weight(.semibold)).foregroundStyle(.tint) }
            Text(currentLine?.text(track) ?? "").font(.title2.weight(.semibold))
            Text("Click a word from another line to edit it. Drag a word to move it, drag its edges to trim. Drag the empty track or ⇧/⌘-click to select several; right-click the selection to merge tracks. ← → select · ⌘← ⌘→ previous/next line · [ ] set start/end at playhead · Return plays the word")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    var lineNavigator: some View {
        HStack(spacing: 8) {
            Button("Previous Line", systemImage: "chevron.left") { open(line - 1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(line == 0 || drag != nil)
                .help("Previous line (⌘←)")
            Text("\(line + 1) / \(lineCount)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Button("Next Line", systemImage: "chevron.right") { open(line + 1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(line + 1 >= lineCount || drag != nil)
                .help("Next line (⌘→)")
        }
        .labelStyle(.iconOnly)
    }

    /// Every word of the line, including untimed ones, for selection.
    var wordStrip: some View {
        let tracks = trackLayout
        let lineReadings = readings.indices.contains(line) ? readings[line] : []
        let hasReadings = lineReadings.contains { $0 != nil }
        return FlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                let playing = playingWords.contains(index)
                let color = trackColor(tracks.rows[index] ?? 0)
                TimingWordLabel(word: word.text, reading: lineReadings.indices.contains(index) ? lineReadings[index] : nil,
                                hasReadings: hasReadings)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .foregroundStyle(isSelected(index) || playing ? AnyShapeStyle(.white) : word.isTimed ? AnyShapeStyle(color) : AnyShapeStyle(.secondary))
                    .background(playing || isSelected(index) ? AnyShapeStyle(color.opacity(playing || index == selection ? 1 : 0.7)) : word.isTimed ? AnyShapeStyle(color.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 6))
                    .overlay {
                        // Keep the selection visible while the word is playing.
                        if isSelected(index) { RoundedRectangle(cornerRadius: 6).strokeBorder(.white, lineWidth: 2) }
                    }
                    .overlay {
                        if !word.isTimed { RoundedRectangle(cornerRadius: 6).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3])).foregroundStyle(.secondary) }
                    }
                    .contentShape(.rect)
                    .onTapGesture { select(index, modifiers: NSEvent.modifierFlags) }
                    .contextMenu { trackMenu(index) }
                    .accessibilityValue(playing ? "Playing, Track \((tracks.rows[index] ?? 0) + 1)" : "Track \((tracks.rows[index] ?? 0) + 1)")
                    .help(word.isTimed ? "Track \((tracks.rows[index] ?? 0) + 1) · \(stamp(word.start)) – \(stamp(word.end))" : "Not timed · use Set at Playhead")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background { Color.clear.contentShape(.rect).onTapGesture { deselectAll() } }
        .background { PlayingWordTracker(playback: playback, words: words, indices: $playingWords) }
    }

    private func rebuildTimeline() {
        var lines = songWords
        if lines.indices.contains(line) { lines[line] = words }
        timeline = SongWordTimeline(lines: lines, pointsPerSecond: pointsPerSecond)
    }

    /// Track operations still act on the active line, using the song timeline's row numbers.
    var trackLayout: WordTimingTracks {
        let range = timeline.lineRanges.indices.contains(line) ? timeline.lineRanges[line] : 0..<0
        return WordTimingTracks(rows: Dictionary(uniqueKeysWithValues: timeline.entries[range].map {
            ($0.word, timeline.tracks.rows[$0.id] ?? 0)
        }), count: timeline.tracks.count)
    }

    func trackColor(_ row: Int) -> Color {
        let colors: [Color] = [.blue, .purple, .teal, .orange, .pink, .indigo, .green]
        return colors[max(0, row) % colors.count]
    }

    @ViewBuilder func trackMenu(_ index: Int) -> some View {
        Button("Merge Selected Words into One Track…", systemImage: "rectangle.3.group") {
            mergeTrack = trackLayout.rows[selection] ?? 0
            mergingTracks = true
        }
        .disabled(!isSelected(index) || group.count < 2 || group.contains { words[$0].start == nil || words[$0].end == nil } || drag != nil)
    }

    var mergeTrackSheet: some View {
        NavigationStack {
            Form {
                Text("Place \(group.count) selected words on one track. Word timings stay the same.")
                Picker("Destination", selection: $mergeTrack) {
                    ForEach(0...trackLayout.count, id: \.self) { row in
                        Text(row == trackLayout.count ? "New Track" : "Track \(row + 1)").tag(row)
                    }
                }
                if let mergeProblem { Text(mergeProblem).foregroundStyle(.secondary) }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationTitle("Merge Word Tracks")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { mergingTracks = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Merge") { mergeSelectedTracks() }.disabled(mergeProblem != nil)
                }
            }
        }
        .frame(width: 440, height: 300)
    }

    var mergeProblem: String? {
        let members = group
        let rows = trackLayout.rows
        for index in members {
            guard let start = words[index].start, let end = words[index].end else { return "Time the selected words first." }
            for other in words.indices where other != index && (members.contains(other) || rows[other] == mergeTrack) {
                guard let otherStart = words[other].start, let otherEnd = words[other].end else { continue }
                if start < otherEnd && otherStart < end {
                    return members.contains(other) ? "The selected words overlap in time. Adjust their timing before placing them on one track." : "Another word overlaps on this track. Choose another track."
                }
            }
        }
        return nil
    }

    func mergeSelectedTracks() {
        guard mergeProblem == nil else { return }
        // Preserve the other tracks so grouping does not rearrange unselected phrases.
        let rows = trackLayout.rows
        for index in words.indices {
            words[index].timingTrack = group.contains(index) ? mergeTrack : rows[index]
        }
        commit()
        mergingTracks = false
        report("Selected words merged into Track \(mergeTrack + 1)")
    }

    /// Song-wide timeline that grows with the window and adds tracks for overlapping words.
    var lane: some View {
        GeometryReader { proxy in
            lane(height: max(130, proxy.size.height - 20))
        }
        .frame(minHeight: 150, maxHeight: .infinity)
    }

    func lane(height: Double) -> some View {
        let width = max(1, (visible.upperBound - visible.lowerBound) * pointsPerSecond)
        let buffer = viewport.drawingRange
        let leading = min(width, buffer.lowerBound)
        let drawingWidth = max(1, min(width, buffer.upperBound) - leading)
        let first = visible.lowerBound + leading / pointsPerSecond
        let last = visible.lowerBound + (leading + drawingWidth) / pointsPerSecond
        let blocks = timeline.entries(in: first...last, dragging: drag.map { (line, $0.index) })
        let tracks = timeline.tracks
        let track = max(height - 30, Double(tracks.count) * 64 + 16)
        let rowHeight = track / Double(tracks.count)
        return ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.clear).frame(width: width, height: 26)
                    .contentShape(.rect)
                    .onTapGesture(coordinateSpace: .local) { point in playFrom(visible.lowerBound + point.x / pointsPerSecond) }
                Ruler(start: first, pointsPerSecond: pointsPerSecond)
                    .frame(width: drawingWidth, height: 26)
                    .offset(x: leading)
                    .allowsHitTesting(false)
                Rectangle().fill(.quaternary.opacity(0.35)).frame(width: width, height: track).offset(y: 30)
                    .onTapGesture(coordinateSpace: .local) { point in playFrom(visible.lowerBound + point.x / pointsPerSecond) }
                    .gesture(marqueeGesture)
                ForEach(1..<tracks.count, id: \.self) { row in
                    Rectangle().fill(.separator).frame(width: width, height: 1)
                        .offset(y: 30 + Double(row) * rowHeight)
                        .allowsHitTesting(false)
                }
                if showWaveform, let id = playback.loadedID {
                    WaveformLane(recorder: recorder, id: id, start: first, pointsPerSecond: pointsPerSecond,
                                 size: CGSize(width: drawingWidth, height: track))
                        .frame(width: drawingWidth, height: track)
                        .offset(x: leading, y: 30)
                        .allowsHitTesting(false)
                }
                if let marquee {
                    let low = min(marquee.from, marquee.to), high = max(marquee.from, marquee.to)
                    RoundedRectangle(cornerRadius: 4).fill(.tint.opacity(0.12))
                        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.tint.opacity(0.6), lineWidth: 1) }
                        .frame(width: max(1, (high - low) * pointsPerSecond), height: track)
                        .offset(x: (low - visible.lowerBound) * pointsPerSecond, y: 30)
                        .allowsHitTesting(false)
                }
                ForEach(blocks) { entry in
                    let row = tracks.rows[entry.id] ?? 0
                    if entry.line == line {
                        block(entry.word, entry.value, start: entry.start, end: entry.end, track: rowHeight, row: row)
                            .offset(y: Double(row) * rowHeight)
                    } else {
                        contextBlock(entry, track: rowHeight, row: row)
                            .offset(y: Double(row) * rowHeight)
                    }
                }
                if let snapGuide {
                    Rectangle().fill(.yellow).frame(width: 1.5, height: track + 26)
                        .offset(x: (snapGuide - visible.lowerBound) * pointsPerSecond - 0.75)
                        .allowsHitTesting(false)
                }
                TimingPlayhead(playback: playback, origin: first, pointsPerSecond: pointsPerSecond)
                    .frame(width: drawingWidth, height: track + 30)
                    .offset(x: leading)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(width: width, height: track + 30, alignment: .topLeading)
            .padding(.horizontal, 20)
            .background { Color.clear.contentShape(.rect).onTapGesture { deselectAll() } }
        }
        .scrollPosition($scrollPosition)
        .simultaneousGesture(
            // Trackpad pinch zooms around the playhead, like the zoom slider.
            MagnifyGesture()
                .onChanged { value in
                    guard drag == nil else { return }
                    let base = pinchBase ?? pointsPerSecond
                    pinchBase = base
                    zoom(to: base * value.magnification)
                }
                .onEnded { _ in pinchBase = nil; zoomAnchor = nil }
        )
        .onScrollGeometryChange(for: CGRect.self) { geometry in
            geometry.visibleRect
        } action: { _, rect in
            viewport.update(rect)
            // Extend only the right edge; the time origin stays fixed so scrolling never jumps.
            if drag == nil, rect.maxX > width - 200 {
                visible = 0...(visible.upperBound + max(30, rect.width / pointsPerSecond))
            }
        }
        .scrollDisabled(drag != nil)
        .contentShape(.rect)
        .clipped()
    }

    /// Other lines remain visible and can be opened without moving the timeline.
    func contextBlock(_ entry: SongWordTimeline.Entry, track: Double, row: Int) -> some View {
        Text(entry.value.text)
            .font(.callout.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 8)
            .frame(width: max(6, (entry.end - entry.start) * pointsPerSecond), height: min(140, max(56, track * 0.6)))
            .background(trackColor(row).opacity(0.18), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
            .onTapGesture {
                open(entry.line, fitting: false)
                select(entry.word)
            }
            .offset(x: (entry.start - visible.lowerBound) * pointsPerSecond,
                    y: 30 + (track - min(140, max(56, track * 0.6))) / 2)
            .help("Line \(entry.line + 1) · \(stamp(entry.start)) – \(stamp(entry.end)) · Click to edit")
            .accessibilityLabel("Line \(entry.line + 1), \(entry.value.text)")
    }

    func block(_ index: Int, _ word: TimedWord, start: Double, end: Double, track: Double, row: Int) -> some View {
        let blockHeight = min(140, max(56, track * 0.6))
        let x = (start - visible.lowerBound) * pointsPerSecond
        let width = max(6, (end - start) * pointsPerSecond)
        let isSelected = isSelected(index)
        let playing = playingWords.contains(index)
        let color = trackColor(row)
        return ZStack {
            RoundedRectangle(cornerRadius: 6).fill(color.opacity(playing || index == selection ? 1 : isSelected ? 0.75 : 0.35))
            Text(word.text).font(.callout.weight(.medium)).lineLimit(1).foregroundStyle(isSelected || playing ? .white : .primary).padding(.horizontal, 8)
        }
        .frame(width: width, height: blockHeight)
        .contentShape(.rect)
        .gesture(dragGesture(index, edge: .both))
        .overlay(alignment: .leading) { handle(index, .start, height: blockHeight) }
        .overlay(alignment: .trailing) { handle(index, .end, height: blockHeight) }
        .overlay { if isSelected { RoundedRectangle(cornerRadius: 6).strokeBorder(.white, lineWidth: 2) } }
        .offset(x: x, y: 30 + (track - blockHeight) / 2)
        .onTapGesture { select(index, modifiers: NSEvent.modifierFlags) }
        .contextMenu { trackMenu(index) }
        .help("Track \(row + 1) · \(stamp(start)) – \(stamp(end))")
    }

    func handle(_ index: Int, _ edge: Edge, height: Double) -> some View {
        Rectangle().fill(.white.opacity(isSelected(index) ? 0.9 : 0.4))
            .frame(width: 4, height: min(44, height * 0.5)).clipShape(Capsule()).padding(.horizontal, 2)
            .frame(width: 10, height: height).contentShape(.rect)
            .highPriorityGesture(dragGesture(index, edge: edge))
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
    }

    var zoomBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
            Slider(value: Binding(get: { pendingZoom ?? pointsPerSecond }, set: { zoom(to: $0) }), in: 60...1200) { editing in
                if !editing { zoomAnchor = nil }
            }
            .frame(width: 200)
                .disabled(drag != nil)
            Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
            Button("Fit Line", action: fit)
            Button("Close All Gaps") {
                words = TimedWord.closingGaps(words)
                commit()
                report("All gaps in this line closed")
            }
            .disabled(TimedWord.closingGaps(words) == words)
            .help("Extend each timed word to the next word’s start in this line")
            Spacer()
            if showWaveform { WaveformStatus(recorder: recorder, id: playback.loadedID) }
            Toggle("Waveform", isOn: $showWaveform).help("Draw the song’s waveform behind the words. It is recorded from the Mac’s audio as the song plays.")
            Toggle("Link touching edges", isOn: $linkEdges).help("Moving one word’s edge also moves the neighbour that touches it")
        }
        .controlSize(.small)
        .padding(.horizontal, 20).padding(.bottom, 10)
    }

    func updateWaveform() {
        if showWaveform, !waveformAttached { recorder.attach(); waveformAttached = true }
        if !showWaveform, waveformAttached { recorder.detach(); waveformAttached = false }
    }

    @ViewBuilder var inspector: some View {
        if let word = selected {
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(word.text).font(.title3.weight(.semibold))
                        if !extraSelection.isEmpty {
                            Text("+\(extraSelection.count) more selected · drag to move together · Esc to clear")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        edgeRow("Start", .start, value: word.start)
                        edgeRow("End", .end, value: word.end)
                        GridRow {
                            Text("Length").foregroundStyle(.secondary)
                            Text(word.start.flatMap { s in word.end.map { String(format: "%.3f s", $0 - s) } } ?? "—").monospacedDigit()
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 10) {
                    HStack {
                        Button("Play Word", systemImage: "play.circle") { auditionWord() }.disabled(!word.isTimed)
                        Button("Play Line", systemImage: "text.line.first.and.arrowtriangle.forward") { auditionLine() }
                            .disabled(!words.contains(where: \.isTimed))
                        if auditionTask != nil { Button("Stop", systemImage: "stop.fill") { stopAudition() } }
                    }
                    HStack {
                        Toggle("Loop", isOn: $loop)
                        Picker("Lead-in", selection: $preroll) {
                            Text("No lead-in").tag(0.0); Text("0.5 s lead-in").tag(0.5); Text("1 s lead-in").tag(1.0); Text("2 s lead-in").tag(2.0)
                        }
                        .labelsHidden().fixedSize()
                    }
                    Button("Clear Word", systemImage: "eraser", role: .destructive) {
                        words[selection].start = nil; words[selection].end = nil
                        words[selection].startSource = nil; words[selection].endSource = nil
                        commit()
                    }
                    .disabled(!word.isTimed)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        } else {
            Text(words.isEmpty ? "This line has no words to time." : "Select a word to edit its timing.")
                .foregroundStyle(.secondary).padding(20)
        }
    }

    func edgeRow(_ title: String, _ edge: Edge, value: Double?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            TextField(title, value: Binding(get: { value }, set: { if let new = $0 { set(edge, to: new) } }),
                      format: .number.precision(.fractionLength(3)))
                .monospacedDigit().frame(width: 90).textFieldStyle(.roundedBorder)
            HStack(spacing: 2) {
                ForEach([-0.05, -0.01, 0.01, 0.05], id: \.self) { step in
                    Button(step < 0 ? "−\(Int(-step * 1000))" : "+\(Int(step * 1000))") { nudge(edge, by: step) }
                        .monospacedDigit().disabled(value == nil)
                }
                Text("ms").font(.caption).foregroundStyle(.secondary)
            }
            .controlSize(.small)
            Button("Set at Playhead", systemImage: "scope") { setAtPlayhead(edge) }.controlSize(.small)
                .help(edge == .start ? "Set the start to the current playback time ( [ )" : "Set the end to the current playback time ( ] )")
        }
    }

    // MARK: Editing

    func open(_ index: Int, fitting: Bool = true) {
        guard index >= 0, index < lineCount else { return }
        stopAudition()
        if songWords.count != lineCount { songWords = (0..<lineCount).map(load) }
        line = index
        words = load(index)
        original = words
        committed = words
        selection = words.firstIndex { !$0.isTimed } ?? 0
        extraSelection = []
        if fitting { fit() } else { rebuildTimeline() }
        focused = true
    }

    /// Saves the line and records the change for undo.
    func commit() {
        guard words != committed, let currentLine else { return }
        undoStack.append(Snapshot(lineID: currentLine.id, words: committed, selection: selection))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        committed = words
        if songWords.indices.contains(line) { songWords[line] = words }
        rebuildTimeline()
        save(line, words)
    }

    func undo() {
        guard let snapshot = undoStack.popLast(), let replaced = restore(snapshot) else { return }
        redoStack.append(replaced)
        report("Undo")
    }

    func redo() {
        guard let snapshot = redoStack.popLast(), let replaced = restore(snapshot) else { return }
        undoStack.append(replaced)
        report("Redo")
    }

    /// Applies a snapshot (switching lines if needed) and returns the state it replaced.
    func restore(_ snapshot: Snapshot) -> Snapshot? {
        guard let index = song.lines.firstIndex(where: { $0.id == snapshot.lineID }) else { return nil }
        if index != line { open(index) }
        let replaced = Snapshot(lineID: snapshot.lineID, words: words, selection: selection)
        words = snapshot.words
        committed = snapshot.words
        selection = words.indices.contains(snapshot.selection) ? snapshot.selection : -1
        extraSelection = []
        if songWords.indices.contains(line) { songWords[line] = words }
        rebuildTimeline()
        save(line, words)
        if words.indices.contains(selection), let start = words[selection].start { reveal(start) }
        return replaced
    }

    func deselectAll() {
        selection = -1
        extraSelection = []
        focused = true
    }

    /// Plain click selects one word; ⇧ extends a range from the current word; ⌘ toggles a word.
    func select(_ index: Int, modifiers: NSEvent.ModifierFlags = []) {
        guard words.indices.contains(index) else { return }
        if selected == nil {
            selection = index
            extraSelection = []
        } else if modifiers.contains(.shift) {
            let range = min(selection, index)...max(selection, index)
            extraSelection.formUnion(range.filter { words[$0].isTimed || $0 == index })
            extraSelection.insert(selection)
            selection = index
            extraSelection.remove(index)
        } else if modifiers.contains(.command) {
            if index == selection {
                if let next = extraSelection.min() { extraSelection.remove(next); selection = next }
                else { deselectAll() }
            } else if extraSelection.contains(index) {
                extraSelection.remove(index)
            } else {
                extraSelection.insert(selection)
                selection = index
            }
        } else {
            selection = index
            extraSelection = []
        }
        focused = true
    }

    /// Rubber-band selection: sweeping the empty track selects every timed word the band overlaps.
    var marqueeGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .local)
            .onChanged { value in
                let from = visible.lowerBound + value.startLocation.x / pointsPerSecond
                let to = visible.lowerBound + value.location.x / pointsPerSecond
                if marquee == nil {
                    let additive = NSEvent.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.command)
                    marquee = (from, to, additive ? group : [])
                }
                marquee?.to = to
                guard let marquee else { return }
                let low = min(from, to), high = max(from, to)
                let hits = words.indices.filter { index in
                    guard let s = words[index].start, let e = words[index].end else { return false }
                    return s < high && e > low
                }
                let all = marquee.base.union(hits)
                guard let first = hits.first ?? all.min() else { deselectAll(); return }
                selection = first
                extraSelection = all.subtracting([first])
            }
            .onEnded { _ in marquee = nil; focused = true }
    }

    /// Fit the current line without restricting how far the timeline can scroll.
    func fit() {
        let times = words.flatMap { [$0.start, $0.end].compactMap { $0 } }
        let low = max(0, (times.min() ?? playback.time) - 0.75)
        let high = (times.max() ?? (playback.time + 5)) + 0.75
        pointsPerSecond = min(1200, max(60, max(1, viewport.rect.width - 40) / max(0.5, high - low)))
        rebuildTimeline()
        let songEnd = timeline.entries.map(\.end).max() ?? high
        visible = 0...max(duration, max(high, songEnd) + 30)
        // Wait for the new content width before positioning the scroll view.
        DispatchQueue.main.async {
            scrollPosition.scrollTo(x: low * pointsPerSecond)
        }
    }

    /// Change the zoom level while keeping the playhead fixed on screen. If the playhead is out of view,
    /// it is brought to the centre instead. The anchor is captured once per slider drag so a stale
    /// scroll offset between rapid changes can't make the view drift.
    func zoom(to newValue: Double) {
        let wasPending = pendingZoom != nil
        pendingZoom = min(1200, max(60, newValue))
        guard !wasPending else { return }
        // Apply outside the slider's callback (scrolling there re-enters AppKit layout), and change the
        // scale and the scroll offset in the same update so the content never shifts for a frame.
        DispatchQueue.main.async {
            guard let new = pendingZoom else { return }
            pendingZoom = nil
            guard new != pointsPerSecond else { return }
            let anchor = zoomAnchor ?? {
                let time = playback.time
                // Content x includes the 20pt leading padding; the time origin is always 0.
                var offset = 20 + time * pointsPerSecond - viewport.rect.minX
                if offset < 0 || offset > viewport.rect.width { offset = viewport.rect.width / 2 }
                return (time, offset)
            }()
            zoomAnchor = anchor
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pointsPerSecond = new
                rebuildTimeline()
                let needed = anchor.time + viewport.rect.width / new + 30
                if visible.upperBound < needed { visible = 0...needed }
                scrollPosition.scrollTo(x: max(0, 20 + anchor.time * new - anchor.offset))
            }
        }
    }

    func reveal(_ time: Double) {
        if time > visible.upperBound - 1 { visible = 0...(time + 30) }
        let x = time * pointsPerSecond
        if x < viewport.rect.minX || x > viewport.rect.maxX - 40 {
            DispatchQueue.main.async {
                scrollPosition.scrollTo(x: max(0, x - viewport.rect.width / 2))
            }
        }
    }

    func set(_ edge: Edge, to value: Double) {
        guard words.indices.contains(selection) else { return }
        let time = max(0, (value * 1000).rounded() / 1000)
        var word = words[selection]
        let oldStart = word.start, oldEnd = word.end
        switch edge {
        case .start:
            word.start = time
            word.startSource = .manual
            if let end = word.end, end < time + 0.03 { word.end = time + 0.03; word.endSource = .manual }
            if word.end == nil {
                word.end = nextStart(after: selection).map { max(time + 0.03, $0) } ?? time + 0.4
                word.endSource = .interpolated
            }
        case .end:
            word.end = time
            word.endSource = .manual
            if let start = word.start, start > time - 0.03 { word.start = max(0, time - 0.03); word.startSource = .manual }
            if word.start == nil {
                word.start = max(0, time - 0.4)
                word.startSource = .interpolated
            }
        case .both: break
        }
        words[selection] = word
        if linkEdges { follow(selection, oldStart: oldStart, oldEnd: oldEnd) }
        reveal(time)
        commit()
    }

    func nudge(_ edge: Edge, by step: Double) {
        guard let word = selected, let value = edge == .start ? word.start : word.end else { return }
        set(edge, to: value + step)
    }

    func setAtPlayhead(_ edge: Edge) { set(edge, to: playback.time) }

    func nextStart(after index: Int) -> Double? { words[(index + 1)...].lazy.compactMap(\.start).first }

    /// Moves neighbouring edges that touched the edited word's old edges.
    func follow(_ index: Int, oldStart: Double?, oldEnd: Double?) {
        let word = words[index]
        if index > 0, let oldStart, let newStart = word.start, let previousEnd = words[index - 1].end, abs(previousEnd - oldStart) < 0.02 {
            words[index - 1].end = max((words[index - 1].start ?? 0) + 0.03, newStart)
            words[index - 1].endSource = .manual
        }
        if index + 1 < words.count, let oldEnd, let newEnd = word.end, let nextStart = words[index + 1].start, abs(nextStart - oldEnd) < 0.02 {
            words[index + 1].start = min((words[index + 1].end ?? .infinity) - 0.03, newEnd)
            words[index + 1].startSource = .manual
        }
    }

    func dragGesture(_ index: Int, edge: Edge) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if drag == nil {
                    guard words[index].start != nil, words[index].end != nil else { return }
                    // Moving a selected word carries the whole selection; trims and unselected words act alone.
                    let members: Set<Int>
                    if isSelected(index) {
                        members = edge == .both ? group.filter { words[$0].isTimed } : [index]
                        extraSelection = group.subtracting([index])
                    } else {
                        members = [index]
                        extraSelection = []
                    }
                    selection = index
                    var spans: [Int: (start: Double, end: Double)] = [:]
                    for member in members { if let s = words[member].start, let e = words[member].end { spans[member] = (s, e) } }
                    let start = spans.values.map(\.start).min()!, end = spans.values.map(\.end).max()!
                    let low = members.min()!, high = members.max()!
                    var neighbours: [Int: (start: Double, end: Double)] = [:]
                    for other in [low - 1, high + 1] where words.indices.contains(other) && !members.contains(other) {
                        if let s = words[other].start, let e = words[other].end { neighbours[other] = (s, e) }
                    }
                    drag = DragState(index: index, edge: edge, start: start, end: end, group: spans, neighbours: neighbours,
                                     snapTargets: snapTargets(excluding: Set(spans.keys), start: start, end: end))
                }
                // Only the gesture that began this edit may update it. A trim handle
                // and its enclosing word can otherwise compete for the same drag.
                guard let drag, drag.index == index, drag.edge == edge else { return }
                let delta = ((value.translation.width / pointsPerSecond) * 100).rounded() / 100   // snap to 10 ms
                var start = drag.start, end = drag.end
                switch drag.edge {
                case .start: start = min(drag.end - 0.03, max(0, drag.start + delta))
                case .end: end = max(drag.start + 0.03, drag.end + delta)
                case .both: let shift = max(-drag.start, delta); start += shift; end += shift
                }
                // Snap to the playhead or a neighbouring word's edge when close enough.
                let threshold = Self.snapDistance / pointsPerSecond
                func nearest(_ value: Double) -> Double? {
                    drag.snapTargets.min { abs($0 - value) < abs($1 - value) }.flatMap { abs($0 - value) <= threshold ? $0 : nil }
                }
                var guide: Double?
                switch drag.edge {
                case .start:
                    if let target = nearest(start), target <= drag.end - 0.03 { start = target; guide = target }
                case .end:
                    if let target = nearest(end), target >= drag.start + 0.03 { end = target; guide = target }
                case .both:
                    let length = drag.end - drag.start
                    let byStart = nearest(start).map { ($0 - start, $0) }
                    let byEnd = nearest(end).map { ($0 - end, $0) }
                    if let best = [byStart, byEnd].compactMap({ $0 }).min(by: { abs($0.0) < abs($1.0) }), start + best.0 >= 0 {
                        start += best.0; end = start + length; guide = best.1
                    }
                }
                if guide != snapGuide {
                    if guide != nil { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                    snapGuide = guide
                }
                var edited = words
                if drag.edge == .both {
                    let shift = start - drag.start
                    for (member, span) in drag.group {
                        edited[member].start = span.start + shift
                        edited[member].end = span.end + shift
                        edited[member].startSource = .manual
                        edited[member].endSource = .manual
                    }
                } else {
                    edited[drag.index].start = start
                    edited[drag.index].end = end
                    if drag.edge == .start { edited[drag.index].startSource = .manual }
                    if drag.edge == .end { edited[drag.index].endSource = .manual }
                }
                if linkEdges {
                    let low = drag.group.keys.min()!, high = drag.group.keys.max()!
                    if let previous = drag.neighbours[low - 1], abs(previous.end - drag.start) < 0.02 {
                        edited[low - 1].end = max(previous.start + 0.03, start)
                        edited[low - 1].endSource = .manual
                    }
                    if let next = drag.neighbours[high + 1], abs(next.start - drag.end) < 0.02 {
                        edited[high + 1].start = min(next.end - 0.03, end)
                        edited[high + 1].startSource = .manual
                    }
                }
                if edited != words {
                    words = edited
                    rebuildTimeline()
                }
            }
            .onEnded { _ in
                guard let active = drag, active.index == index, active.edge == edge else { return }
                drag = nil
                snapGuide = nil
                commit()
            }
    }

    /// Edges a drag can snap to: the playhead and every other word's edges, except the edges of
    /// neighbours that are linked to the dragged word (those move with it).
    func snapTargets(excluding members: Set<Int>, start: Double, end: Double) -> [Double] {
        var targets = [playback.time]
        let low = members.min() ?? 0, high = members.max() ?? 0
        for (other, word) in words.enumerated() where !members.contains(other) {
            if let s = word.start, !(linkEdges && other == high + 1 && abs(s - end) < 0.02) { targets.append(s) }
            if let e = word.end, !(linkEdges && other == low - 1 && abs(e - start) < 0.02) { targets.append(e) }
        }
        return targets
    }

    func fillLine() {
        guard words.contains(where: \.isTimed) else { report("Time at least one word of the line first"); return }
        words = AutoTiming.interpolate([words])[0]
        commit(); fit(); report("Untimed words filled")
    }

    // MARK: Audition

    func toggle() {
        stopAudition()
        Task { do { try await playback.toggle() } catch { report("!" + error.localizedDescription) } }
    }

    /// Clicking the ruler or empty track moves the playhead there and starts playing.
    func playFrom(_ seconds: Double) {
        deselectAll()
        auditionTask?.cancel(); auditionTask = nil
        playback.seek(to: max(0, seconds))
        guard !playback.isPlaying else { return }
        Task { do { try await playback.play() } catch { report("!" + error.localizedDescription) } }
    }

    func auditionWord() {
        guard let word = selected, let start = word.start, let end = word.end else { return }
        audition(from: start, to: end)
    }

    func auditionLine() {
        let ranges = TimedWord.resolve(words).compactMap { $0 }
        guard let start = ranges.map(\.lowerBound).min(), let end = ranges.map(\.upperBound).max() else { return }
        audition(from: start, to: end)
    }

    /// Plays from a little before `from` and pauses just after `to`, repeating while Loop is on.
    func audition(from: Double, to: Double) {
        auditionTask?.cancel()
        auditionTask = Task {
            repeat {
                playback.seek(to: from - preroll)
                do { try await playback.play() } catch { report("!" + error.localizedDescription); break }
                while !Task.isCancelled, playback.isPlaying, playback.time < to + 0.08 {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                guard !Task.isCancelled else { return }
                playback.pause()
                if loop { try? await Task.sleep(for: .milliseconds(350)) }
            } while loop && !Task.isCancelled
            auditionTask = nil
        }
        focused = true
    }

    func stopAudition() {
        guard let task = auditionTask else { return }
        task.cancel()
        auditionTask = nil
        playback.pause()
    }

    func stamp(_ value: Double?) -> String { value.map { String(format: "%.3f s", $0) } ?? "…" }
}

/// Stable song/word addresses keep context words separate from the active line's selection and undo.
struct SongWordTimeline {
    struct Entry: Identifiable {
        let id: Int
        let line: Int
        let word: Int
        let value: TimedWord
        let start: Double
        let end: Double
    }

    let entries: [Entry]
    let lineRanges: [Range<Int>]
    let tracks: WordTimingTracks
    private let minimumDuration: Double

    func entries(in viewport: ClosedRange<Double>, dragging: (line: Int, word: Int)? = nil) -> [Entry] {
        entries.filter { entry in
            // A drag can move its own block outside the viewport. Keep its gesture alive through mouse-up.
            if let dragging, entry.line == dragging.line, entry.word == dragging.word { return true }
            return entry.start <= viewport.upperBound && max(entry.end, entry.start + minimumDuration) >= viewport.lowerBound
        }
    }

    init(lines: [[TimedWord]], pointsPerSecond: Double) {
        var entries: [Entry] = []
        var lineRanges: [Range<Int>] = []
        let minimumDuration = 6 / pointsPerSecond
        self.minimumDuration = minimumDuration
        var nextID = 0
        for (line, words) in lines.enumerated() {
            let first = entries.count
            for (word, value) in words.enumerated() {
                defer { nextID += 1 }
                guard let start = value.start, let end = value.end else { continue }
                entries.append(Entry(id: nextID, line: line, word: word, value: value, start: start, end: end))
            }
            lineRanges.append(first..<entries.count)
        }
        self.entries = entries
        self.lineRanges = lineRanges
        tracks = WordTimingTracks(entries.map {
            (index: $0.id, start: $0.start, end: max($0.end, $0.start + minimumDuration))
        }, overrides: Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.value.timingTrack.map { (entry.id, $0) }
        }))
    }
}

/// Keeps a phrase on its current track, reusing an available earlier track when the next word overlaps.
/// Explicit track assignments allow the user to join phrases without changing their timing.
struct WordTimingTracks {
    let rows: [Int: Int]
    let count: Int

    init(rows: [Int: Int], count: Int) {
        self.rows = rows
        self.count = count
    }

    typealias Span = (index: Int, start: Double, end: Double)

    init(_ spans: [Span], overrides: [Int: Int] = [:]) {
        var rows: [Int: Int] = [:]
        var occupied: [Int: [Span]] = [:]
        var reservations: [Int: [Span]] = [:]
        for span in spans {
            if let row = overrides[span.index] { reservations[row, default: []].append(span) }
        }
        var current = 0
        for span in spans.sorted(by: { $0.index < $1.index }) {
            let preferred = overrides[span.index].map { min(spans.count, max(0, $0)) } ?? current
            // Each row holds disjoint spans sorted by time. Most words append after the last one.
            func insertionIndex(in row: Int) -> Int? {
                if overrides[span.index] == nil, reservations[row]?.contains(where: {
                    $0.index > span.index && span.start < $0.end && $0.start < span.end
                }) == true { return nil }
                guard let taken = occupied[row], let last = taken.last else { return 0 }
                if last.end <= span.start { return taken.count }
                var low = 0, high = taken.count
                while low < high {
                    let mid = low + (high - low) / 2
                    if taken[mid].end <= span.start { low = mid + 1 } else { high = mid }
                }
                return taken[low].start >= span.end ? low : nil
            }
            var row = preferred
            var slot = insertionIndex(in: row)
            if slot == nil {
                row = 0
                while true {
                    slot = insertionIndex(in: row)
                    if slot != nil { break }
                    row += 1
                }
            }
            occupied[row, default: []].insert(span, at: slot!)
            rows[span.index] = row
            current = row
        }
        self.rows = rows
        count = max(1, (rows.values.max() ?? 0) + 1)
    }

    static func activeIndices(_ spans: [(index: Int, start: Double, end: Double)], at time: Double) -> Set<Int> {
        Set(spans.filter { $0.start <= time && time < $0.end }.map(\.index))
    }
}

/// Keep exact scroll coordinates for commands. SwiftUI only observes the buffered drawing range.
@Observable private final class TimingViewport {
    @ObservationIgnored private(set) var rect = CGRect(x: 0, y: 0, width: 800, height: 0)
    private(set) var drawingRange: ClosedRange<Double> = 0...1536

    func update(_ viewport: CGRect) {
        rect = viewport
        // Convert from scroll content coordinates to the timeline inside its 20-point padding.
        let left = max(0, viewport.minX - 20)
        let right = max(left, viewport.maxX - 20)
        guard (drawingRange.lowerBound > 0 && left < drawingRange.lowerBound + 128)
                || right > drawingRange.upperBound - 128 else { return }

        // Align the waveform columns across updates and leave room to reverse direction.
        let chunk = 512.0
        let start = max(0, floor(left / chunk) * chunk - chunk)
        let end = ceil(right / chunk) * chunk + chunk
        drawingRange = start...end
    }
}

/// Scroll with the native document so a stationary playhead needs no repaint while panning.
private struct TimingPlayhead: NSViewRepresentable {
    let playback: MusicPlayback
    let origin: Double
    let pointsPerSecond: Double

    func makeNSView(context: Context) -> PlayheadView { PlayheadView() }

    func updateNSView(_ view: PlayheadView, context: Context) {
        view.position = { (playback.time - origin) * pointsPerSecond }
        view.updatePosition()
    }

    static func dismantleNSView(_ view: PlayheadView, coordinator: ()) { view.stop() }

    final class PlayheadView: NSView {
        var position: (() -> Double)?
        private var timer: Timer?
        private var x: Double?

        override init(frame: NSRect) {
            super.init(frame: frame)
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePosition() }
            }
            self.timer = timer
            // Keep updating during word drags and trackpad scrolling, too.
            RunLoop.main.add(timer, forMode: .common)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func stop() { timer?.invalidate(); timer = nil; position = nil }

        func updatePosition() {
            guard let position else { return }
            let next = position()
            let visible = next >= 0 && next <= bounds.width ? next : nil
            guard visible != x else { return }
            for position in [x, visible].compactMap({ $0 }) {
                setNeedsDisplay(NSRect(x: floor(position) - 1, y: 0, width: 4, height: bounds.height))
            }
            x = visible
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let x else { return }
            NSColor.systemRed.setFill()
            NSRect(x: x - 1, y: 4, width: 2, height: max(0, bounds.height - 4)).fill()
        }
    }
}

/// Polls playback in a tiny view and updates only when the set of active words changes.
private struct PlayingWordTracker: View {
    let playback: MusicPlayback
    let words: [TimedWord]
    @Binding var indices: Set<Int>

    var body: some View {
        Color.clear.task(id: words) {
            while !Task.isCancelled {
                let next = current()
                if next != indices { indices = next }
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
    }

    func current() -> Set<Int> {
        guard playback.isPlaying else { return [] }
        return WordTimingTracks.activeIndices(words.enumerated().compactMap { index, word in
            guard let start = word.start, let end = word.end else { return nil }
            return (index, start, end)
        }, at: playback.time)
    }
}

/// Time ruler with labelled ticks that adapt to the zoom level.
private struct Ruler: View {
    let start: Double
    let pointsPerSecond: Double

    var body: some View {
        Canvas { context, size in
            let step: Double = pointsPerSecond > 600 ? 0.05 : pointsPerSecond > 250 ? 0.1 : 0.25
            let labelEvery: Double = pointsPerSecond > 600 ? 0.25 : pointsPerSecond > 250 ? 0.5 : 1
            let last = start + size.width / pointsPerSecond
            var time = (start / step).rounded(.up) * step
            while time <= last {
                let x = (time - start) * pointsPerSecond
                let major = abs((time / labelEvery).rounded() * labelEvery - time) < step / 2
                context.fill(Path(CGRect(x: x, y: major ? 14 : 20, width: 1, height: major ? 12 : 6)), with: .color(.secondary.opacity(major ? 0.8 : 0.4)))
                if major {
                    context.draw(Text(KaraokeClock.precise(time)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary),
                                 at: CGPoint(x: x + 2, y: 6), anchor: .leading)
                }
                time += step
            }
        }
    }
}

/// Observe recording updates locally so they don't invalidate word controls or the timeline.
private struct WaveformStatus: View {
    let recorder: WaveformRecorder
    let id: String?

    var body: some View {
        if let problem = recorder.problem {
            Label("No waveform", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(problem)
            Button("Try Again") { recorder.retry() }
        } else if let id {
            let _ = recorder.revision
            if !recorder.hasWaveform(id) {
                Text("Play the song to draw its waveform").foregroundStyle(.secondary)
            }
        }
    }
}

/// The recorded waveform for the visible part of the timeline. Only this view redraws as recording adds audio.
private struct WaveformLane: View {
    let recorder: WaveformRecorder
    let id: String
    /// Song time at the view's leading edge.
    let start: Double
    let pointsPerSecond: Double
    let size: CGSize

    var body: some View {
        // Prepare the path when the buffer or recording changes. Scrolling can then
        // composite the existing shape without reading the peak bins again.
        let _ = recorder.revision
        let step: Double = 2
        let count = Int(size.width / step)
        let levels = recorder.levels(id, range: start...(start + Double(count) * step / pointsPerSecond), count: count)
        let middle = size.height / 2, reach = middle - 4
        var path = Path()
        for (column, level) in levels.enumerated() {
            guard let level else { continue }
            let half = max(0.5, Double(level).squareRoot() * reach)
            path.addRect(CGRect(x: Double(column) * step, y: middle - half, width: step - 0.5, height: half * 2))
        }
        return path.fill(.secondary.opacity(0.45))
    }
}
