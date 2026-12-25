import SwiftUI
import RxAgentSDK

struct StudioView: View {
    @Binding var document: LyricDocument
    /// File name without extension; empty for untitled documents.
    var title = ""
    @State private var pipeline = Pipeline(notifiesOnCompletion: true)
    @State private var selection: Set<UUID> = []
    @State private var pendingDelete: Set<UUID>?
    @State private var pendingClear: Set<UUID>?
    @State private var videoWindow = LyricVideoWindow()
    @State private var recoveringBoards: [UUID: StoryboardStudio] = [:]
    @State private var sharing = false
    @State private var shareLineIDs: Set<UUID>?
    @State private var sheet: String?
    @State private var editingOriginal = false
    @State private var team: Bool?
    @State private var comment = ""
    @State private var edited = ""
    @State private var restore: Revision?
    @State private var conversationID = UUID()
    @State private var lineRequest: LyricLineRequest?
    /// Line shown in the Split Line sheet.
    @State private var splittingID: UUID?
    @State private var lineEdit: LineEditRequest?
    /// Line shown in the Edit Translation sheet.
    @State private var editingTranslationID: UUID?
    @State private var resolvingJob: TranslationJob?
    private var blockedJob: TranslationJob? {
        guard !pipeline.running else { return nil }
        return document.song.jobs.first { $0.id == pipeline.jobID && $0.needsRhymeResolution && $0.status == pipeline.status }
    }
    @State private var showingJobs = false
    @State private var showingUsage = false
    @State private var karaokeWindow = KaraokeWindow()
    @State private var linkingMusic = false
    @State private var unlinkingMusic = false
    @State private var musicError: String?
    @State private var musicScrub: Double?
    func backgroundPlayer(_ music: AppleMusicTrack) -> some View {
        TimelineView(.animation(minimumInterval: 0.2)) { _ in
            let playback = MusicPlayback.shared
            let loaded = playback.loadedID == music.id
            let duration = max(0, music.duration ?? 0)
            let position = musicScrub ?? (loaded ? playback.time : 0)
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Button { karaokeWindow.open(song: $document.song, title: title) { !pipeline.running } } label: {
                        HStack(spacing: 12) {
                            Artwork(url: music.artworkURL, size: 44)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(music.title).font(.subheadline.bold()).lineLimit(1)
                                Text(music.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.accessibilityLabel("Expand Music Player")
                    let playing = playback.loadedID == music.id && playback.isPlaying
                    Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                        Task { @MainActor in
                            do { try await playback.load(music); try await playback.toggle() }
                            catch { musicError = error.localizedDescription }
                        }
                    }.labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(playback.loading)
                    if playback.loading { ProgressView().controlSize(.small) }
                }
                HStack(spacing: 10) {
                    Text(KaraokeClock.display(position))
                        .frame(minWidth: 44, alignment: .trailing)
                    Slider(value: Binding(get: { min(max(position, 0), max(duration, 1)) }, set: { musicScrub = $0 }), in: 0...max(duration, 1)) { editing in
                        if !editing, let target = musicScrub {
                            if playback.loadedID == music.id { playback.seek(to: target) }
                            musicScrub = nil
                        }
                    }
                    .disabled(!loaded || duration <= 0 || playback.loading)
                    .accessibilityLabel("Playback progress")
                    Text(duration > 0 ? KaraokeClock.display(duration) : "–:––")
                        .frame(minWidth: 44, alignment: .leading)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).padding(12)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .padding(.horizontal, 20).padding(.vertical, 8)
        }
        .onChange(of: music.id) { musicScrub = nil }
        .alert("Apple Music", isPresented: Binding(get: { musicError != nil }, set: { if !$0 { musicError = nil } })) {
            Button("OK") { musicError = nil }
        } message: { Text(musicError ?? "") }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(Array(document.song.lines.enumerated()), id: \.element.id) { index, line in
                    VStack(alignment: .leading, spacing: 5) {
                        if let tag = line.tag {
                            Text(tag)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selection.contains(line.id) ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                        }
                        Text("\(index + 1)  \(line.original)").lineLimit(2)
                        HStack(spacing: 6) {
                            Text(line.approved ? "Approved" : line.translated.isEmpty ? "Original" : "Awaiting review")
                                .font(.caption).foregroundStyle(.secondary)
                            if let timing = line.activeTimingReview(in: document.song.lines), timing.status != .verified {
                                Label(timing.status == .unverified ? "Timing unverified" : "Audition rhythm", systemImage: "waveform")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }.padding(.vertical, 5).tag(line.id)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if !ids.isEmpty {
                    Button(ids.count == 1 ? "Translate with Instructions…" : "Translate \(ids.count) Lines…", systemImage: "wand.and.sparkles") { lineRequest = .translate(ids) }
                        .disabled(pipeline.running)
                    Button("Analyze Rhyme & Rhythm…", systemImage: "waveform") { lineRequest = .analyze(ids) }
                        .disabled(pipeline.running)
                    Divider()
                    if ids.count > 1 {
                        Button("Merge \(ids.count) Lines", systemImage: "arrow.triangle.merge") { merge(ids) }.disabled(pipeline.running)
                    } else if let id = ids.first {
                        LineEditActions(lineID: id) { lineEdit = $0 }.disabled(pipeline.running)
                        Button("Edit Translation…", systemImage: "pencil") { editingTranslationID = id }.disabled(pipeline.running)
                        Button("Split Line…", systemImage: "arrow.triangle.branch") { splittingID = id }.disabled(pipeline.running)
                    }
                    Divider()
                    Button(ids.count == 1 ? "Share Line…" : "Share \(ids.count) Lines…", systemImage: "square.and.arrow.up") {
                        shareLineIDs = ids
                        sharing = true
                    }
                    Divider()
                    let translated = translatedIDs(in: ids)
                    Button(translated.count == 1 ? "Delete Translation" : "Delete \(translated.count) Translations", systemImage: "eraser", role: .destructive) { pendingClear = translated }.disabled(translated.isEmpty || pipeline.running)
                    Button(ids.count == 1 ? "Delete Line" : "Delete \(ids.count) Lines", systemImage: "trash", role: .destructive) { pendingDelete = ids }.disabled(pipeline.running)
                    Divider()
                }
                Button("Delete All Lines", systemImage: "trash.slash", role: .destructive) { pendingDelete = Set(document.song.lines.map(\.id)) }.disabled(document.song.lines.isEmpty || pipeline.running)
            }
            .onDeleteCommand { if !selection.isEmpty, !pipeline.running { pendingDelete = selection } }
            .navigationTitle("Lyrics").navigationSplitViewColumnWidth(min: 220, ideal: 280)
        } detail: {
            VStack(spacing: 0) {
                if let index = document.song.lines.firstIndex(where: { selection.contains($0.id) }) {
                    let line = document.song.lines[index]
                    LineDetailView(line: line, number: index + 1, total: document.song.lines.count, lines: document.song.lines,
                                   busy: pipeline.running, music: document.song.appleMusic, translationTarget: document.song.target) {
                        comment = line.comment; edited = line.translated; sheet = "Review line"
                    } onTranslate: {
                        pipeline.start(song: $document.song, only: line.id)
                    } onTranslateWithInstructions: {
                        lineRequest = .translate([line.id])
                    } onAnalyze: {
                        lineRequest = .analyze([line.id])
                    } onEditTranslation: {
                        editingTranslationID = line.id
                    } onDeleteTranslation: {
                        pendingClear = [line.id]
                    } onSelectLine: { number in
                        if document.song.lines.indices.contains(number - 1) { selection = [document.song.lines[number - 1].id] }
                    }
                } else {
                    ContentUnavailableView("Give your lyrics a new voice", systemImage: "music.note", description: Text("Add original lyrics, choose your agents, and shape a translation you can sing."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let music = document.song.appleMusic {
                    backgroundPlayer(music)
                }
            }
        }
        .frame(minWidth: 960, minHeight: 660)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("Song", systemImage: "doc.text") {
                    Section("Edit") {
                        Button("Edit Original Lyrics…", systemImage: "doc.text") { editingOriginal = true }
                            .disabled(pipeline.running)
                        Button("Translation Agents…", systemImage: "person.3") { team = false }
                            .disabled(pipeline.running)
                        Button("Version History…", systemImage: "clock.arrow.circlepath") { sheet = "Versions" }
                            .disabled(pipeline.running)
                    }
                    Section("Apple Music") {
                        if document.song.appleMusic == nil {
                            Button("Link Music…", systemImage: "link") { linkingMusic = true }
                        } else {
                            Button("Change Linked Music…", systemImage: "magnifyingglass") { linkingMusic = true }
                            Button("Unlink Music…", systemImage: "link.badge.plus", role: .destructive) { unlinkingMusic = true }
                        }
                    }
                    Section {
                        Button("Share Translation…", systemImage: "square.and.arrow.up") { shareLineIDs = nil; sharing = true }
                            .disabled(pipeline.running)
                    }
                }
                .help("Edit lyrics, configure agents, link music and share")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("Playback", systemImage: "play.rectangle") {
                    Button("Karaoke…", systemImage: "music.mic") { karaokeWindow.open(song: $document.song, title: title) { !pipeline.running } }
                        .disabled(document.song.lines.isEmpty)
                        .keyboardShortcut("k", modifiers: [.command, .shift])
                    Button("Lyric Video…", systemImage: "film") {
                        videoWindow.open(song: $document.song, title: title, recoveringBoards: $recoveringBoards)
                    }
                }
                .help("Karaoke timing and lyric video")
            }
            ToolbarItem(placement: .primaryAction) {
                let resumable = document.song.jobs.filter { $0.state != .completed && !(pipeline.running && pipeline.jobID == $0.id) && !$0.pendingIDs.isEmpty }.count
                Menu("Insights", systemImage: "sparkles.rectangle.stack") {
                    Button("Analyze Rhyme & Rhythm…", systemImage: "waveform") {
                        lineRequest = .analyze(Set(document.song.lines.map(\.id)))
                    }
                    .disabled(pipeline.running || document.song.lines.isEmpty)
                    Divider()
                    Button(resumable > 0 ? "Translation Jobs… (\(resumable) resumable)" : "Translation Jobs…", systemImage: "list.bullet.clipboard") { showingJobs = true }
                    Divider()
                    Button("Agent Conversation", systemImage: "bubble.left.and.bubble.right") { ConversationWindow.open(id: conversationID, song: $document.song, pipeline: pipeline, title: title) }
                    Button("Activity Log", systemImage: "list.bullet.rectangle") { sheet = "Activity" }
                    Button("Usage & Cost", systemImage: "chart.bar.xaxis") { showingUsage = true }
                }
                .badge(resumable)
                .help("Rhyme and rhythm analysis, translation jobs, conversation, activity and usage")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            // The one primary action, which turns into Stop while agents run.
            ToolbarItem(placement: .primaryAction) {
                if pipeline.running {
                    Button("Stop", systemImage: "stop.fill") { pipeline.stop() }
                        .keyboardShortcut(".", modifiers: .command)
                        .help("Stop the agents")
                } else {
                    Button("Translate All", systemImage: "play.fill") { team = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(document.song.lines.isEmpty)
                        .keyboardShortcut("r", modifiers: .command)
                        .help("Choose agents and translate every line")
                }
            }
        }
        .sheet(isPresented: $linkingMusic) {
            NavigationStack {
                AppleMusicSearchView(playback: MusicPlayback.shared, current: document.song.appleMusic, suggestion: title) { music in
                    if document.song.appleMusic?.id != music.id { MusicPlayback.shared.pause() }
                    document.song.appleMusic = music
                    musicScrub = nil
                    linkingMusic = false
                    pipeline.status = "Music linked: \(music.title)"
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { linkingMusic = false }
                    }
                }
            }
            .frame(minWidth: 600, minHeight: 500)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .confirmationDialog("Unlink music?", isPresented: $unlinkingMusic) {
            Button("Unlink Music", role: .destructive) {
                if MusicPlayback.shared.loadedID == document.song.appleMusic?.id { MusicPlayback.shared.pause() }
                document.song.appleMusic = nil
                musicScrub = nil
                pipeline.status = "Music unlinked"
            }
        } message: {
            Text("Your lyrics and word timings will be kept.")
        }
        .overlay(alignment: .top) {
            if !pipeline.status.isEmpty {
                HStack {
                    if pipeline.running { ProgressView().controlSize(.small) }
                    Text(pipeline.status)
                    if let blockedJob {
                        Button("Resolve…") { resolvingJob = blockedJob }
                    } else if pipeline.canRetryTranslation {
                        Button("Retry", systemImage: "arrow.clockwise") { pipeline.retryTranslation(song: $document.song) }
                    }
                    Button("Activity") { sheet = "Activity" }
                }
                    .padding().background(.regularMaterial, in: Capsule()).padding()
            }
        }
        .alert("Agent could not finish", isPresented: Binding(get: { pipeline.error != nil }, set: { if !$0 { pipeline.error = nil } })) {
            if let blockedJob {
                Button("Resolve…") { resolvingJob = blockedJob }
            } else if pipeline.canRetryTranslation {
                Button("Retry Translation") { pipeline.retryTranslation(song: $document.song) }
            }
            Button("OK", role: .cancel) { pipeline.error = nil }
        } message: { Text(pipeline.error ?? "") }
        .confirmationDialog("Restore this version? Current work will be saved as a version first.", isPresented: Binding(get: { restore != nil }, set: { if !$0 { restore = nil } })) {
            Button("Restore version") {
                if let restore { document.song.checkpoint("Before restore"); document.song.lines = restore.lines; document.song.speakerNames = restore.speakerNames; document.song.direction = restore.direction; pipeline.status = "Version restored" }
                restore = nil
            }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button(deleteTitle, role: .destructive) {
                if let ids = pendingDelete {
                    document.song.checkpoint("Before deleting \(ids.count) line\(ids.count == 1 ? "" : "s")")
                    document.song.deleteLines(ids)
                    selection.subtract(ids)
                    pipeline.status = "Deleted \(ids.count) line\(ids.count == 1 ? "" : "s")"
                }
                pendingDelete = nil
            }
        } message: { Text("A copy of the current lyrics is saved in Versions so you can restore them.") }
        .confirmationDialog(clearTitle, isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } })) {
            Button(clearTitle, role: .destructive) {
                if let ids = pendingClear {
                    document.song.checkpoint("Before deleting \(ids.count) translation\(ids.count == 1 ? "" : "s")")
                    for index in document.song.lines.indices where ids.contains(document.song.lines[index].id) {
                        document.song.lines[index].translated = ""
                        document.song.lines[index].review = ""
                        document.song.lines[index].approved = false
                        document.song.lines[index].translationTiming = nil
                        document.song.lines[index].timingReview = nil
                    }
                    pipeline.status = "Deleted \(ids.count) translation\(ids.count == 1 ? "" : "s")"
                }
                pendingClear = nil
            }
        } message: { Text("The original lyrics stay. A copy of the current translations is saved in Versions so you can restore them.") }
        .sheet(isPresented: Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })) {
            NavigationStack {
                sheetContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(sheet ?? "")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { sheet = nil } } }
            }.frame(minWidth: 740, idealWidth: 860, maxWidth: .infinity, minHeight: 640, idealHeight: 760, maxHeight: .infinity)
        }
        .sheet(item: $lineEdit) { request in
            LineEditingSheet(song: $document.song, request: request, didInsert: { selection = [$0] },
                             report: { pipeline.status = $0 })
                .disabled(pipeline.running)
        }
        .sheet(isPresented: $editingOriginal) {
            OriginalLyricsSheet(song: $document.song) { source in
                document.song.checkpoint("Before editing original")
                document.song.lines = source.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { LyricLine(original: $0) }
                selection = Set(document.song.lines.prefix(1).map(\.id)); pipeline.status = "Original saved"
            } onFormat: { source in
                pipeline.format(source, song: $document.song) { selection = Set([$0].compactMap { $0 }) }
            }
        }
        .sheet(isPresented: Binding(get: { team != nil }, set: { if !$0 { team = nil } })) {
            TranslationTeamSheet(song: $document.song, startsTranslation: team ?? false) { resume in pipeline.start(song: $document.song, resume: resume) }
        }
        .sheet(item: $lineRequest) { request in
            LyricLineSelectionSheet(lines: document.song.lines, request: request, targetLanguage: document.song.target) { ids, instruction, useFlowcy in
                switch request {
                case .analyze: pipeline.analyze(song: $document.song, lines: ids)
                case .translate: pipeline.start(song: $document.song, lines: ids, instruction: instruction, useFlowcy: useFlowcy)
                }
            }
        }
        .sheet(isPresented: Binding(get: { splittingID != nil }, set: { if !$0 { splittingID = nil } })) {
            if let id = splittingID, let index = document.song.lines.firstIndex(where: { $0.id == id }) {
                SplitLineSheet(line: document.song.lines[index], number: index + 1) { originals, translations in
                    document.song.checkpoint("Before splitting line \(index + 1)")
                    let ids = document.song.split(id, originals: originals, translations: translations)
                    selection = Set(ids.prefix(1))
                    pipeline.status = "Split line \(index + 1) into \(ids.count) lines"
                }
            }
        }
        .sheet(isPresented: Binding(get: { editingTranslationID != nil }, set: { if !$0 { editingTranslationID = nil } })) {
            if let id = editingTranslationID, let index = document.song.lines.firstIndex(where: { $0.id == id }) {
                EditTranslationSheet(line: document.song.lines[index], number: index + 1) { translation, approve in
                    saveTranslation(id, translation: translation, approve: approve)
                }
            }
        }
        .sheet(item: $resolvingJob) { job in
            TranslationResolutionSheet(song: $document.song, pipeline: pipeline, job: job)
        }
        .sheet(isPresented: $showingJobs) { TranslationJobsSheet(song: $document.song, pipeline: pipeline) }
        .sheet(isPresented: $sharing) { ShareLyricsSheet(song: $document.song, title: title, initialLineIDs: shareLineIDs) }
        .sheet(isPresented: $showingUsage) { UsageSheet(song: $document.song) }
        .background(DocumentWindowTabs { videoWindow.documentWindow = $0; karaokeWindow.documentWindow = $0 })
        .onChange(of: title) { videoWindow.updateTitle(title); karaokeWindow.updateTitle(title) }
        .task { await resumeStoryboardMedia() }
        .overlay(alignment: .topTrailing) {
            if videoWindow.window == nil, let studio = recoveringBoards.values.first(where: { $0.isDrawing }) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(studio.progressText.values.sorted().first ?? "Resuming storyboard media…")
                }
                .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).padding()
            }
        }
        .onDisappear {
            pipeline.stop()
            ConversationWindow.close(id: conversationID)
            videoWindow.window?.close()
            karaokeWindow.window?.close()
        }
    }
    @MainActor private func resumeStoryboardMedia() async {
        // Media recovery needs neither an audio file nor a running storyboard planner.
        // Opening the video window while a request runs adopts this same studio.
        var running: [StoryboardStudio] = []
        for board in document.song.storyboards {
            let journal = FlowcyMediaJournal(boardID: board.id)
            guard let records = try? journal.records(), records.contains(where: { $0.failure == nil }) else { continue }
            let studio = StoryboardStudio(board: board, song: $document.song, title: title, lines: [],
                                          duration: board.shots.last?.end ?? 0, notifiesOnCompletion: true)
            recoveringBoards[board.id] = studio
            studio.resumeMedia()
            running.append(studio)
        }
        for studio in running {
            await studio.waitForMedia()
            recoveringBoards[studio.id] = nil
        }
    }

    private func merge(_ ids: Set<UUID>) {
        let numbers = document.song.lines.indices.filter { ids.contains(document.song.lines[$0].id) }.map { $0 + 1 }
        guard numbers.count > 1 else { return }
        document.song.checkpoint("Before merging lines \(numbers.map(String.init).joined(separator: ", "))")
        if let merged = document.song.merge(ids) { selection = [merged] }
        pipeline.status = "Merged \(numbers.count) lines into line \(numbers[0])"
    }
    @ViewBuilder var sheetContent: some View {
        switch sheet {
        case "Review line":
            VStack(alignment: .leading) {
                Text("Translation").font(.headline); TextEditor(text: $edited)
                Text("Direction for retranslation").font(.headline); TextEditor(text: $comment)
                HStack {
                    Button("Approve") { saveReview(approve: true) }
                    Button("Save feedback and retranslate") { saveReview(approve: false); pipeline.start(song: $document.song, only: document.song.lines.first { selection.contains($0.id) }?.id) }
                }
            }.padding()
        case "Versions":
            List(document.song.versions.reversed()) { version in
                HStack { VStack(alignment: .leading) { Text(version.label); Text(version.date.formatted()).font(.caption) }; Spacer(); Button("Restore") { restore = version } }
            }
        default:
            ActivityContent(transcript: pipeline.transcript, running: pipeline.running, status: pipeline.status)
        }
    }
    var deleteTitle: String {
        let count = pendingDelete?.count ?? 0
        return count == document.song.lines.count && count > 1 ? "Delete All \(count) Lines" : count == 1 ? "Delete Line" : "Delete \(count) Lines"
    }
    var clearTitle: String {
        let count = pendingClear?.count ?? 0
        return count == 1 ? "Delete Translation" : "Delete \(count) Translations"
    }
    func translatedIDs(in ids: Set<UUID>) -> Set<UUID> {
        Set(document.song.lines.filter { ids.contains($0.id) && !$0.translated.isEmpty }.map(\.id))
    }
    func saveTranslation(_ id: UUID, translation: String, approve: Bool) {
        guard let index = document.song.lines.firstIndex(where: { $0.id == id }) else { return }
        document.song.checkpoint("Before editing translation of line \(index + 1)")
        if document.song.lines[index].translated != translation {
            document.song.lines[index].translationTiming = nil
            document.song.lines[index].timingReview = nil
        }
        document.song.lines[index].translated = translation
        document.song.lines[index].approved = approve && !translation.isEmpty
        pipeline.status = "Translation of line \(index + 1) saved"
    }
    func saveReview(approve: Bool) {
        guard let index = document.song.lines.firstIndex(where: { selection.contains($0.id) }) else { return }
        document.song.checkpoint("Before user review")
        if document.song.lines[index].translated != edited {
            document.song.lines[index].translationTiming = nil
            document.song.lines[index].timingReview = nil
        }
        document.song.lines[index].translated = edited
        document.song.lines[index].comment = comment
        document.song.lines[index].approved = approve
        sheet = nil; pipeline.status = approve ? "Line approved" : "Feedback saved"
    }
}


/// A readable activity feed, with one Markdown response per agent invocation.
private struct ActivityContent: View {
    let transcript: String
    let running: Bool
    let status: String

    private struct Entry: Identifiable {
        let id: Int
        let title: String
        var body: String
    }

    private var entries: [Entry] {
        var result: [Entry] = []
        for line in transcript.components(separatedBy: "\n") {
            if line.hasPrefix("— "), line.hasSuffix(" —"), line.count > 4 {
                result.append(Entry(id: result.count, title: String(line.dropFirst(2).dropLast(2)), body: ""))
            } else if !result.isEmpty {
                result[result.count - 1].body += line + "\n"
            } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                result.append(Entry(id: 0, title: "Activity", body: line + "\n"))
            }
        }
        return result
    }

    var body: some View {
        Group {
            if entries.isEmpty {
                ContentUnavailableView("No activity yet", systemImage: "sparkles", description: Text("Agent direction, translations, and reviews will appear here when you run your team."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 18) {
                                HStack(spacing: 10) {
                                    Image(systemName: "sparkles")
                                        .foregroundStyle(.tint)
                                        .frame(width: 36, height: 36)
                                        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                                    Text(entry.title).font(.headline)
                                    Spacer()
                                    Text("\(entry.id + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Divider()
                                if entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(running ? "Waiting for response…" : "No response text.").foregroundStyle(.secondary)
                                } else if let object = activityObject(entry.body) {
                                    ActivityFields(value: object)
                                } else if running && entry.id == entries.last?.id &&
                                            (entry.body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ||
                                             entry.body.contains("```json")) {
                                    Text("Receiving structured response…").foregroundStyle(.secondary)
                                } else {
                                    MarkdownView(text: entry.body, style: MarkdownStyle(bodyFontSize: 15, lineSpacing: 5, blockSpacing: 14))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(24)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.separator.opacity(0.5)))
                        }
                    }
                    .frame(maxWidth: 820)
                    .padding(28)
                    .padding(.bottom, running ? 64 : 0)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if running {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(status.isEmpty ? "Agents are working…" : status).font(.callout).lineLimit(2)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(20)
            }
        }
    }
}

/// Preserve nested agent evidence as readable fields instead of exposing its wire format.
private func activityObject(_ text: String) -> [String: Any]? {
    for candidate in LenientJSON.objects(in: text) {
        let cleaned = candidate.replacingOccurrences(of: #",\s*([}\]])"#, with: "$1", options: .regularExpression)
        if let object = try? JSONSerialization.jsonObject(with: Data(cleaned.utf8)) as? [String: Any] {
            return object
        }
    }
    return nil
}

private struct ActivityFields: View {
    let value: Any

    private func title(_ key: String) -> String {
        key.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression).capitalized
    }

    var body: some View {
        content.textSelection(.enabled)
    }

    private var content: AnyView {
        if let object = value as? [String: Any] {
            let order = ["passes", "corrections", "syllables", "stress", "groups", "rhymes", "checks"]
            let keys = object.keys.sorted {
                let a = order.firstIndex(of: $0) ?? order.count
                let b = order.firstIndex(of: $1) ?? order.count
                return a == b ? $0 < $1 : a < b
            }
            return AnyView(VStack(alignment: .leading, spacing: 12) {
                ForEach(keys, id: \.self) { key in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title(key)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ActivityFields(value: object[key]!)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading))
        }
        if let items = value as? [Any] {
            return AnyView(VStack(alignment: .leading, spacing: 12) {
                if items.isEmpty { Text("None").foregroundStyle(.secondary) }
                ForEach(items.indices, id: \.self) { index in
                    ActivityFields(value: items[index])
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                }
            })
        }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return AnyView(Label(number.boolValue ? "Passed" : "Needs attention",
                                 systemImage: number.boolValue ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(number.boolValue ? Color.green : Color.orange))
        }
        return AnyView(Text(value is NSNull ? "None" : String(describing: value))
            .fixedSize(horizontal: false, vertical: true))
    }
}
