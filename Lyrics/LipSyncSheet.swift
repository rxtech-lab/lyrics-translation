import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// One lip sync run on this Mac, kept apart from the view so progress arrives on the main actor.
@MainActor @Observable final class LipSyncRun {
    enum Output: Sendable {
        case clip(LipSyncClip)
        case still(LipSyncStillResult)
    }

    private(set) var fraction = 0.0
    private(set) var message = ""
    private(set) var isRunning = false
    /// Counts finished runs, so views can react without comparing the clip data.
    private(set) var completed = 0
    var output: Output?
    var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// The synced clip of a video scene.
    var result: Data? { if case .clip(let clip) = output { clip.data } else { nil } }

    func start(_ job: LipSyncJob) {
        start(model: job.model) { progress in .clip(try await LipSyncEngine.sync(job, progress: progress)) }
    }

    /// A still is drawn by the image model, so the on-device models stay free to manage.
    func start(_ job: LipSyncStillJob) {
        start(model: nil) { progress in .still(try await LipSyncStillEngine.run(job, progress: progress)) }
    }

    private func start(model: LipSyncModel?, _ work: @escaping @Sendable (@escaping @Sendable (Double, String) -> Void) async throws -> Output) {
        guard !isRunning else { return }
        if let model { LipSyncModelStore.shared.beginRun(using: model) }
        isRunning = true
        fraction = 0
        message = "Preparing…"
        output = nil
        task = Task {
            let job = Task.detached(priority: .userInitiated) {
                try await work { fraction, message in
                    Task { @MainActor in
                        guard self.isRunning else { return }
                        self.fraction = fraction
                        self.message = message
                    }
                }
            }
            do {
                output = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                completed += 1
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            if let model { LipSyncModelStore.shared.endRun(using: model) }
            isRunning = false
            task = nil
        }
    }

    func cancel() {
        message = "Cancelling…"
        task?.cancel()
    }
}

/// The vocal track chosen for a song stays chosen for the rest of the session, so syncing scene after scene
/// does not ask for it again.
@MainActor enum LipSyncVocalMemory {
    private static var tracks: [String: URL] = [:]
    private static var listensToVocals: [String: Bool] = [:]

    static func key(_ music: URL?) -> String { music?.standardizedFileURL.path ?? "" }
    static func track(for music: URL?) -> URL? {
        tracks[key(music)].flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }
    static func remember(_ track: URL, for music: URL?) {
        if let old = tracks[key(music)], old != track { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
        tracks[key(music)] = track
    }
    static func usesVocals(for music: URL?) -> Bool { listensToVocals[key(music)] ?? false }
    static func setUsesVocals(_ value: Bool, for music: URL?) { listensToVocals[key(music)] = value }
}

/// Syncs video on this Mac or asks the image model for a still's animation frames. Both follow a local recording.
struct LipSyncSheet: View {
    let studio: StoryboardStudio
    let shotID: String
    /// The local copy of the song chosen for this video, or nil while the video plays Apple Music.
    let musicFile: URL?
    let musicName: String?
    let importMusic: (URL) -> Void
    var onApplied: (() -> Void)? = nil

    private enum Voice: String, CaseIterable, Identifiable {
        case song = "Full song", vocals = "Vocal track"
        var id: Self { self }
    }
    private enum Importing: Identifiable { case music, vocals, characterFile; var id: Self { self } }

    @State private var models = LipSyncModelStore.shared
    @State private var run = LipSyncRun()
    @State private var voice = Voice.song
    @State private var vocalTrack: URL?
    @State private var restsBetweenWords = true
    /// The scene's face links. Nil until changed in this sheet, so the saved choice shows.
    @State private var chosenFaces: [String: CGRect]?
    @State private var suggestedFaces: [String: CGRect] = [:]
    @State private var editRevision = 0
    private struct MatchInput: Equatable {
        let take: UUID?
        let faces: [VideoStoryboard.FaceBox]
        let file: UUID?
    }
    private struct ImportedDesigns {
        var id = UUID()
        let designs: [LipSyncDesignMatcher.Design]
    }
    @State private var importedDesigns: ImportedDesigns?
    @State private var matchedFile: UUID?
    @State private var matchMessage: String?
    @State private var sceneFaces: [CGRect] = []
    /// The clip's first frame, where the singing face is chosen.
    @State private var firstFrame: Data?
    @AppStorage("lipSyncStrength") private var strength = LipSyncStrength.strong
    @AppStorage("stillLipSyncImageCount") private var preferredStillImageCount = LipSyncStillEngine.defaultImageCount
    @State private var importing: Importing?
    private struct PreviewSelection: Hashable {
        let sourceID: UUID
        let soundtrack: URL?
        let start: Double
        let end: Double
    }

    private struct ReviewSource {
        let original: Data
        let selection: PreviewSelection
        let singers: [String]
        var selectedClipID: UUID?
        var artwork: ArtworkConfiguration?
    }

    @State private var reviewSource: ReviewSource?
    @State private var reviewing = false
    @State private var managingModels = false
    @State private var showingImporter = false
    @State private var confirmingRemoval = false
    @State private var editingStillLinks = false
    /// Generated variants can be reused when retiming the same picture in this sheet.
    @State private var drawn: (take: UUID, artwork: ArtworkConfiguration, frames: [String: Data])?
    @State private var applied = 0
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var shot: VideoStoryboard.Shot? { studio.board.shots.first { $0.id == shotID } }
    private var isStill: Bool { shot?.medium == .image }
    private var source: VideoStoryboard.Take? { isStill ? studio.stillLipSyncSource(for: shotID) : studio.lipSyncSource(for: shotID) }
    private var audio: URL? { voice == .vocals ? vocalTrack : musicFile }
    private var soundtrack: URL? { musicFile ?? audio }
    private var available: [String] { shot.map(studio.singers(in:)) ?? [] }
    private var singers: [String] { shot.map(studio.lipSyncSingers(for:)) ?? [] }
    private var isTimed: Bool { shot.flatMap { studio.sungRanges(from: $0.start, to: $0.end) } != nil }
    private var canSync: Bool {
        guard (isStill ? stillArtwork != nil : models.isReady) && source != nil && audio != nil && !run.isRunning else { return false }
        return (!isTimed || !available.isEmpty) && !singingFaces.isEmpty && (isStill || firstFrame != nil)
            && (!isStill || singingFaces.count <= LipSyncStillEngine.maxSingers)
    }

    /// Timed lyric speakers and individual members of shared lines. Untimed music has one vocal track.
    private var linkableSpeakers: [String] {
        guard !available.isEmpty else { return [LipSyncSingers.unnamed] }
        return available.reduce(into: available) { names, tag in
            let members = LipSyncSingers.parts(of: tag)
            for member in members where members.count > 1 && !names.contains(member) { names.append(member) }
        }
    }
    /// Speaker to the face that sings their lines.
    private var faceAssignment: [String: CGRect] {
        (chosenFaces ?? shot.flatMap(studio.singingFaces(for:)) ?? suggestedFaces).filter { linkableSpeakers.contains($0.key) }
    }
    private var singingFaces: [CGRect] { LipSyncSingers.singingFaces(faceAssignment) }
    private func faceSpeakers(_ face: CGRect) -> [String] {
        available.isEmpty ? [] : LipSyncSingers.speakers(of: face, among: available, assignment: faceAssignment)
    }
    /// The faces, numbered left to right, that sing a line of `speaker`.
    private func faceNumbers(for speaker: String) -> [Int] {
        sceneFaces.indices.filter { index in
            singingFaces.contains(sceneFaces[index]) && (available.isEmpty || faceSpeakers(sceneFaces[index]).contains(speaker))
        }.map { $0 + 1 }
    }

    /// Prefer the storyboard's image model and fall back to the app settings for reference-based edits.
    private var stillArtwork: ArtworkConfiguration? {
        [studio.board.artworkConfiguration, ArtworkConfiguration.load()].first(where: LipSyncStillEngine.canDraw)
    }

    private var stillImageCountRange: ClosedRange<Int> { LipSyncStillEngine.imageCountRange(singers: singingFaces.count) }

    private var stillImageCount: Int {
        let range = stillImageCountRange
        return min(range.upperBound, max(range.lowerBound, preferredStillImageCount))
    }

    var body: some View {
        NavigationStack {
            Form {
                previewSection
                singersSection
                musicSection
                voiceSection
                if isStill, let shot, let sync = shot.mouthSync, studio.board.hasCurrentMouthSync(shot) {
                    Section {
                        Button("Stop This Picture Singing", systemImage: "mouth", role: .destructive) { confirmingRemoval = true }
                    } footer: {
                        Text(sync.singers.isEmpty ? "Follows the vocals."
                             : "Follows \(sync.singers.map(LipSyncSingers.label).formatted(.list(type: .and))).")
                    }
                }
                if isStill { imageModelSection } else {
                    Section {
                        LipSyncModelSettingsLink(models: models) { managingModels = true }
                    } header: {
                        Text("Model")
                    } footer: {
                        Text("The selected video model runs on this Mac with Apple silicon.")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(run.isRunning)
            .navigationTitle(shot.map { "Lip Sync · \($0.title)" } ?? "Lip Sync")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(run.isRunning) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isStill ? "Make It Sing" : "Sync Lips", systemImage: "mouth") { start() }.disabled(!canSync)
                }
            }
            .navigationDestination(isPresented: $reviewing) { review }
        }
        .frame(width: reviewing ? 840 : 620)
        .frame(minHeight: 640, maxHeight: .infinity)
        .interactiveDismissDisabled(run.isRunning)
        .overlay { if run.isRunning { progress } }
        .onAppear {
            if !isStill { models.refresh() }
            vocalTrack = LipSyncVocalMemory.track(for: musicFile)
            if vocalTrack != nil, LipSyncVocalMemory.usesVocals(for: musicFile) { voice = .vocals }
        }
        .task(id: source?.id) {
            firstFrame = nil
            sceneFaces = []
            chosenFaces = nil
            suggestedFaces = [:]
            matchMessage = nil
            importedDesigns = nil
            matchedFile = nil
            editingStillLinks = false
            guard !isStill, let clip = source?.data else { return }
            do {
                let frame = try await LipSyncClipFrame.first(of: clip)
                if !Task.isCancelled { firstFrame = frame }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onDisappear { run.cancel() }
        .onChange(of: voice) { _, voice in LipSyncVocalMemory.setUsesVocals(voice == .vocals, for: musicFile) }
        .onChange(of: run.completed) {
            if case .still(let result) = run.output, let source = reviewSource, let artwork = source.artwork {
                let take = source.selection.sourceID
                let frames = cachedFrames(for: take, artwork: artwork).merging(result.drawings) { _, current in current }
                drawn = (take, artwork, frames)
            }
            reviewing = run.output != nil
        }
        .onChange(of: run.error) { _, failure in if let failure { error = failure; run.error = nil } }
        .sensoryFeedback(.success, trigger: run.completed)
        .sensoryFeedback(.success, trigger: applied)
        .sensoryFeedback(.selection, trigger: singers)
        .sensoryFeedback(.error, trigger: error) { _, error in error != nil }
        .sheet(isPresented: $managingModels) { LipSyncModelSettings(models: models) }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: importing == .characterFile ? CharacterDesignDocument.importTypes : [.audio]) { result in
            guard let target = importing else { return }
            importing = nil
            switch result {
            case .success(let url):
                switch target {
                case .music: importMusic(url)
                case .vocals: chooseVocals(url)
                case .characterFile: loadCharacterFile(url)
                }
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .confirmationDialog("Stop this picture singing?", isPresented: $confirmingRemoval) {
            Button("Stop Singing", role: .destructive) {
                studio.removeMouthSync(shotID: shotID)
                applied += 1
                if let onApplied { onApplied() } else { dismiss() }
            }
        } message: { Text("The scene will return to its original picture.") }
        .alert("Lip Sync", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    // MARK: Sections

    @ViewBuilder private var previewSection: some View {
        if let source, let shot {
            Section {
                if !run.isRunning && !reviewing {
                    if isStill {
                        if let sync = shot.mouthSync, studio.board.hasCurrentMouthSync(shot), !editingStillLinks {
                            MouthSyncPreview(sync: sync, soundtrack: soundtrack, start: shot.start, end: shot.end)
                                .listRowInsets(EdgeInsets())
                            Button("Edit Singer Links…", systemImage: "link") { editingStillLinks = true }
                        } else {
                            facePicker(source.data).id(source.id)
                        }
                    } else if let firstFrame {
                        facePicker(firstFrame).id(source.id)
                    } else {
                        Color.black.aspectRatio(16 / 9, contentMode: .fit)
                            .overlay { ProgressView().controlSize(.small).colorScheme(.dark) }
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .listRowInsets(EdgeInsets())
                    }
                }
            } footer: {
                if !isStill {
                    Text("Right-click a face to link a singer. If a face is missing, use Mark a Face. Linked mouths follow their singers’ timed lines.")
                } else if editingStillLinks || !studio.board.hasCurrentMouthSync(shot) {
                    Text("Link a singer to each face that should move, or mark a face the app missed. The image model redraws the full scene for each mouth pose, and the frames play in time with the vocals.")
                } else if soundtrack != nil {
                    Text("Scene audio · \(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))")
                } else {
                    Text("Choose a local recording to hear this scene in the preview.")
                }
            }
        } else {
            Section {
                Label(isStill ? "Draw this scene's picture before making it sing." : "Generate this scene's clip before syncing its lips.",
                      systemImage: isStill ? "photo" : "film").foregroundStyle(.secondary)
            }
        }
    }

    private func facePicker(_ image: Data) -> some View {
        let input = MatchInput(take: source?.id, faces: sceneFaces.map(VideoStoryboard.FaceBox.init), file: importedDesigns?.id)
        return SingingFacesPicker(image: image, singers: linkableSpeakers,
                                  assignment: Binding(get: { faceAssignment }, set: editLinks), faces: $sceneFaces)
            .overlay(alignment: .bottom) {
                if let matchMessage {
                    Text(matchMessage).font(.callout).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule()).padding(8).allowsHitTesting(false)
                }
            }
            .task(id: input) { await suggestLinks(image: image, input: input) }
            .listRowInsets(EdgeInsets())
    }

    private func editLinks(_ links: [String: CGRect]) {
        editRevision += 1
        matchMessage = nil
        chosenFaces = links
        if let source { studio.setSingingFaces(links, for: shotID, frameTakeID: source.id) }
    }

    private func loadCharacterFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let file = try CharacterDesignFile.read(url)
            let designs = file.characters.compactMap { entry -> LipSyncDesignMatcher.Design? in
                let sheets = [entry.turnaround, entry.details].compactMap { $0 }
                return sheets.isEmpty ? nil : .init(name: entry.name, sheets: sheets)
            }
            guard !designs.isEmpty else { throw ArtworkError("This character file has no design images to match.") }
            importedDesigns = ImportedDesigns(designs: designs)
        } catch { self.error = error.localizedDescription }
    }

    private func suggestLinks(image: Data, input: MatchInput) async {
        matchMessage = nil
        guard !sceneFaces.isEmpty, let shot, source?.id == input.take else { return }
        let explicitMatch = input.file != nil && matchedFile != input.file
        let saved = chosenFaces ?? studio.singingFaces(for: shot)
        guard explicitMatch || saved == nil else { return }
        let designs = importedDesigns?.designs ?? LipSyncDesignMatcher.designs(in: studio.board, shot: shot)
        let speakers = linkableSpeakers
        let boxes = sceneFaces
        guard !designs.isEmpty, speakers.contains(where: { !LipSyncSingers.parts(of: $0).isEmpty }) else {
            if isStill || boxes.count == 1, let largest = boxes.max(by: { $0.width * $0.height < $1.width * $1.height }) {
                suggestedFaces = Dictionary(uniqueKeysWithValues: (available.isEmpty ? speakers : singers).map { ($0, largest) })
            }
            return
        }
        let revision = editRevision
        matchMessage = "Matching faces to character designs…"
        let work = Task.detached(priority: .userInitiated) {
            try LipSyncDesignMatcher.links(image: image, faces: boxes, designs: designs, speakers: speakers)
        }
        let matches = await withTaskCancellationHandler {
            (try? await work.value) ?? [:]
        } onCancel: { work.cancel() }
        guard !Task.isCancelled, editRevision == revision, input.take == source?.id else { return }
        matchedFile = input.file
        let links = (saved ?? [:]).merging(matches) { existing, _ in existing }
        suggestedFaces = links
        if explicitMatch, saved != nil, let source {
            chosenFaces = links
            studio.setSingingFaces(links, for: shotID, frameTakeID: source.id)
        }
        let added = matches.keys.filter { saved?[$0] == nil }.count
        matchMessage = added == 0 ? "No new matches. Right-click a face to link a singer." :
            "Matched \(added) \(added == 1 ? "singer" : "singers"). Right-click a face to change."
        try? await Task.sleep(for: .seconds(5))
        if !Task.isCancelled { matchMessage = nil }
    }

    @ViewBuilder private var singersSection: some View {
        if let shot {
            Section {
                if available.isEmpty {
                    Label(isTimed ? "No timed lyrics are sung during this scene." : "Time the words in Karaoke to choose who sings.",
                          systemImage: "music.mic").foregroundStyle(.secondary)
                } else {
                    ForEach(linkableSpeakers, id: \.self) { speaker in singerRow(speaker, in: shot) }
                    if !sceneFaces.isEmpty, available.contains(where: { $0 != LipSyncSingers.unnamed }) {
                        Button("Match from Character File…", systemImage: "person.crop.rectangle.stack") {
                            importing = .characterFile; showingImporter = true
                        }
                        .help("Match unlinked singers using a Lyric Studio character design file.")
                    }
                    linesInScene(shot)
                }
            } header: {
                Text("Who Sings")
            } footer: {
                singersFooter
            }
        }
    }

    @ViewBuilder private var singersFooter: some View {
        if singingFaces.isEmpty, !isTimed || !available.isEmpty {
            Text(available.isEmpty ? "Choose the face that sings the vocals." : "Link a face to at least one singer.").foregroundStyle(.orange)
        } else if isStill, singingFaces.count > LipSyncStillEngine.maxSingers {
            Text("Up to \(LipSyncStillEngine.maxSingers) faces can sing in one picture.").foregroundStyle(.orange)
        } else if !available.isEmpty {
            Text("Each linked mouth follows its singer’s lines. Singers on a shared line can move together.")
        }
    }

    /// The singer and the face linked to their lines.
    private func singerRow(_ speaker: String, in shot: VideoStoryboard.Shot) -> some View {
        let isDuet = LipSyncSingers.parts(of: speaker).count > 1
        return Picker(selection: Binding<Int?>(get: { faceAssignment[speaker].flatMap { sceneFaces.firstIndex(of: $0) } }, set: { index in
            var next = faceAssignment
            next[speaker] = index.flatMap { sceneFaces.indices.contains($0) ? sceneFaces[$0] : nil }
            editLinks(next)
        })) {
            Text(isDuet ? "Use individual links" : "No face").tag(Int?.none)
            ForEach(sceneFaces.indices, id: \.self) { Text("Face \($0 + 1)").tag(Int?.some($0)) }
        } label: {
            HStack {
                Text(LipSyncSingers.label(speaker))
                if speaker != LipSyncSingers.unnamed, shot.cast.contains(where: { LipSyncSingers.speaker(speaker, names: $0) }) {
                    Text("In this scene").font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                }
            }
        }
        .disabled(sceneFaces.isEmpty)
    }

    private func linesInScene(_ shot: VideoStoryboard.Shot) -> some View {
        DisclosureGroup("Lines in this scene") {
            ForEach(Array(studio.sungLines(from: shot.start, to: shot.end).enumerated()), id: \.offset) { _, item in
                let speaker = item.line.speaker ?? LipSyncSingers.unnamed
                let numbers = faceNumbers(for: speaker)
                let moves = !numbers.isEmpty
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: moves ? "mouth.fill" : "mouth").foregroundStyle(moves ? Color.accentColor : .secondary)
                        .accessibilityLabel(moves ? "Moves the mouth" : "Mouth rests")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.line.original).lineLimit(2)
                        Text(([item.line.speaker ?? "No singer", StoryboardView.time(item.range.lowerBound)]
                              + (numbers.isEmpty ? [] : [numbers.map { "Face \($0)" }.formatted(.list(type: .and))])).joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .opacity(moves ? 1 : 0.55)
            }
        }
    }

    private var imageModelSection: some View {
        Section {
            Stepper(value: Binding(get: { stillImageCount }, set: { preferredStillImageCount = $0 }), in: stillImageCountRange) {
                LabeledContent("Images per scene", value: String(stillImageCount))
            }
            LabeledContent("Generates frames") {
                if let artwork = stillArtwork {
                    Text([artwork.provider.rawValue, artwork.model?.name].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                } else {
                    Text("No image editing model selected").foregroundStyle(.orange)
                }
            }
            OpenSettingsTabButton(title: "Image Settings…", tab: AppSettingsView.imageTab, systemImage: "paintpalette")
        } header: {
            Text("Image Generation")
        } footer: {
            if stillArtwork == nil {
                Text("Pick Codex or another image model that can edit a reference picture.")
                    .foregroundStyle(.orange)
            } else {
                Text("Higher counts add intermediate mouth poses and take longer to generate. Scenes with multiple singers use up to the selected count.")
            }
        }
    }

    private var musicSection: some View {
        Section {
            LabeledContent("Song") {
                if let musicFile {
                    Label(musicName ?? musicFile.lastPathComponent, systemImage: "music.note").lineLimit(1)
                } else {
                    Label("Apple Music", systemImage: "applelogo").foregroundStyle(.secondary)
                }
            }
            Button(musicFile == nil ? "Choose Local Music…" : "Change Local Music…", systemImage: "folder") { importing = .music; showingImporter = true }
        } header: {
            Text("Music")
        } footer: {
            if musicFile == nil {
                Text("Apple Music recordings are protected, so they cannot be listened to. Choose your own copy of the same recording. The storyboard's Music menu switches the whole video to it.")
                    .foregroundStyle(.orange)
            } else {
                Text("Use the same recording as the lyric timing, so the song plays in time with the scene.")
            }
        }
    }

    private var voiceSection: some View {
        Section {
            Picker("Listen to", selection: $voice) {
                ForEach(Voice.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            if voice == .vocals {
                LabeledContent("Vocal track") {
                    Button(vocalTrack?.lastPathComponent ?? "Choose…") { importing = .vocals; showingImporter = true }
                }
            }
            if !isStill {
                Picker("Mouth movement", selection: $strength) {
                    ForEach(LipSyncStrength.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            Toggle("Rest the mouth between sung words", isOn: $restsBetweenWords)
                .disabled(!isTimed)
        } header: {
            Text("Voice")
        } footer: {
            if !isStill, strength != .natural {
                Text("\(strength.rawValue) opens the mouth wider than MuseTalk does on its own, so small and drawn faces read clearly. Use Natural for close-ups of realistic faces.")
            } else if !isTimed {
                Text("Time the words in Karaoke to keep instruments from moving the mouth.")
            } else if voice == .song {
                Text("Instruments can move the mouth too. Resting between the timed words keeps it closed when no one sings; turned off, the chosen singers' whole lines move it. An isolated vocal track gives the cleanest result.")
            } else {
                Text("The vocal track must start at the same time as the song. It stays chosen for this song until you quit.")
            }
        }
    }

    private var progress: some View {
        VStack(spacing: 14) {
            ProgressView(value: run.fraction).frame(width: 260)
            Text(run.message).font(.headline).monospacedDigit()
            Text("Lip sync runs on this Mac. Keep this window open.").font(.caption).foregroundStyle(.secondary)
            Button("Cancel") { run.cancel() }
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }

    @ViewBuilder private var review: some View {
        if let output = run.output, let reviewSource {
            let selection = reviewSource.selection
            switch output {
            case .clip(let result):
                LipSyncReview(original: reviewSource.original, synced: result.data, focus: result.focus, soundtrack: selection.soundtrack,
                              start: selection.start, end: selection.end, discard: discard, apply: apply)
            case .still(let result):
                StillLipSyncReview(sync: mouthSync(result, from: reviewSource), soundtrack: selection.soundtrack,
                                   start: selection.start, end: selection.end, discard: discard, redraw: {
                    drawn = nil
                    discard()
                    start()
                }, apply: apply)
            }
        }
    }

    // MARK: Actions

    private func start() {
        guard let shot, let source, let audio else { return }
        let selection = PreviewSelection(sourceID: source.id, soundtrack: soundtrack, start: shot.start, end: shot.end)
        let faces = singingFaces
        guard !faces.isEmpty else { return }
        let speakers = available.filter { speaker in faces.contains { faceSpeakers($0).contains(speaker) } }
        if !available.isEmpty { studio.setLipSyncSingers(speakers, for: shotID) }
        studio.setSingingFaces(faceAssignment, for: shotID, frameTakeID: source.id)
        if isStill {
            guard let artwork = stillArtwork else { return }
            reviewSource = ReviewSource(original: source.data, selection: selection, singers: speakers, artwork: artwork)
            let parts = faces.map { face in
                let names = faceSpeakers(face)
                return LipSyncStillJob.Singer(face: face, sung: sungRanges(names, in: shot), description: singerDescription(names, in: shot))
            }
            run.start(LipSyncStillJob(image: source.data, audio: audio, start: shot.start, end: shot.end, singers: parts,
                                      artwork: artwork, imageCount: stillImageCount, cachedFrames: cachedFrames(for: source.id, artwork: artwork)))
            return
        }
        reviewSource = ReviewSource(original: source.data, selection: selection, singers: speakers, selectedClipID: shot.clipTakeID)
        let targets = faces.map { face in
            LipSyncJob.Singer(face: face, sung: sungRanges(faceSpeakers(face), in: shot))
        }
        run.start(LipSyncJob(clip: source.data, audio: audio, start: shot.start, singers: targets, strength: strength.value, model: models.selected))
    }

    private func sungRanges(_ speakers: [String], in shot: VideoStoryboard.Shot) -> [ClosedRange<Double>]? {
        guard isTimed else { return nil }
        let lines = studio.sungLines(from: shot.start, to: shot.end).filter { speakers.contains($0.line.speaker ?? LipSyncSingers.unnamed) }
        let ranges = restsBetweenWords ? lines.flatMap { TimedWord.resolve($0.line.originalTiming ?? []).compactMap { $0 } } : lines.map(\.range)
        return ranges.compactMap { range in
            let start = max(shot.start, range.lowerBound), end = min(shot.end, range.upperBound)
            return start < end ? start ... end : nil
        }
    }

    /// The cast members a face's speakers name, as the picture was described, so the model edits the right face.
    private func singerDescription(_ speakers: [String], in shot: VideoStoryboard.Shot) -> String? {
        let people = studio.board.cast.filter { person in
            shot.cast.contains(person.name) && speakers.contains { LipSyncSingers.speaker($0, names: person.name) }
        }
        guard !people.isEmpty else { return speakers.filter { $0 != LipSyncSingers.unnamed }.first }
        return people.map { "\($0.name): \($0.look)" }.joined(separator: "; ")
    }

    private func cachedFrames(for take: UUID, artwork: ArtworkConfiguration) -> [String: Data] {
        guard let drawn, drawn.take == take, drawn.artwork == artwork else { return [:] }
        return drawn.frames
    }

    private func mouthSync(_ result: LipSyncStillResult, from source: ReviewSource) -> VideoStoryboard.MouthSync {
        VideoStoryboard.MouthSync(frameTakeID: source.selection.sourceID, mouths: result.frames, fps: result.fps,
                                  start: result.start, track: result.track, singers: source.singers)
    }

    private func discard() {
        reviewing = false
        run.output = nil
    }

    private func apply() {
        guard let output = run.output, let reviewSource else { return }
        do {
            switch output {
            case .clip(let result): try studio.useLipSync(result.data, shotID: shotID, source: reviewSource.selection.sourceID, selectedTake: reviewSource.selectedClipID, model: result.model)
            case .still(let result): try studio.useMouthSync(mouthSync(result, from: reviewSource), shotID: shotID)
            }
            applied += 1
            if let onApplied { onApplied() } else { dismiss() }
        } catch { self.error = error.localizedDescription }
    }

    private func chooseVocals(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "LipSyncVocals-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: copy)
            LipSyncVocalMemory.remember(copy, for: musicFile)
            vocalTrack = copy
        } catch { self.error = error.localizedDescription }
    }
}

struct LipSyncReview: View {
    let original: Data
    let synced: Data
    /// Where the mouth was painted, in the frame's unit square.
    var focus: CGRect? = nil
    let soundtrack: URL?
    let start: Double
    let end: Double
    let discard: () -> Void
    let apply: () -> Void

    @AppStorage("lipSyncReviewZoom") private var zoomed = true

    var body: some View {
        VStack(spacing: 12) {
            LipSyncPreview(original: original, synced: synced, soundtrack: soundtrack, start: start, end: end, focus: zoomed ? focus : nil)
                .id(zoomed)
            Text("Scene audio · \(StoryboardView.time(start))–\(StoryboardView.time(end))\(zoomed && focus != nil ? " · Zoomed to the singing face" : "")")
                .font(.callout).foregroundStyle(.secondary)
        }
        .sensoryFeedback(.selection, trigger: zoomed)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Review Lip Sync")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Discard", action: discard) }
            if focus != nil {
                ToolbarItem(placement: .primaryAction) {
                    Toggle("Zoom to Face", systemImage: "plus.magnifyingglass", isOn: $zoomed)
                        .help("Shows the singing face up close in both pictures.")
                }
            }
            ToolbarItem(placement: .confirmationAction) { Button("Use Lip-Synced Clip", action: apply) }
        }
    }
}
