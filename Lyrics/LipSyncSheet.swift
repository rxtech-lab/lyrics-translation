import SwiftUI
import UniformTypeIdentifiers

/// One lip sync run on this Mac, kept apart from the view so progress arrives on the main actor.
@MainActor @Observable final class LipSyncRun {
    private(set) var fraction = 0.0
    private(set) var message = ""
    private(set) var isRunning = false
    /// Counts finished runs, so views can react without comparing the clip data.
    private(set) var completed = 0
    var result: Data?
    var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func start(_ job: LipSyncJob) {
        guard !isRunning else { return }
        LipSyncModelStore.shared.activeRuns += 1
        isRunning = true
        fraction = 0
        message = "Preparing…"
        result = nil
        task = Task {
            let work = Task.detached(priority: .userInitiated) {
                try await LipSyncEngine.run(job) { fraction, message in
                    Task { @MainActor in
                        guard self.isRunning else { return }
                        self.fraction = fraction
                        self.message = message
                    }
                }
            }
            do {
                result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                completed += 1
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            LipSyncModelStore.shared.activeRuns -= 1
            isRunning = false
            task = nil
        }
    }

    func cancel() {
        message = "Cancelling…"
        task?.cancel()
    }
}

/// Re-syncs the mouth in a scene's clip to the vocals of a local copy of the song, entirely on this Mac.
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
    private enum Importing: Identifiable { case music, vocals; var id: Self { self } }

    @State private var models = LipSyncModelStore.shared
    @State private var run = LipSyncRun()
    @State private var voice = Voice.song
    @State private var vocalTrack: URL?
    @State private var restsBetweenWords = true
    @State private var importing: Importing?
    private struct PreviewSelection: Hashable {
        let sourceID: UUID
        let soundtrack: URL?
        let start: Double
        let end: Double
    }

    private struct ReviewSource {
        let clip: Data
        let selection: PreviewSelection
    }

    @State private var reviewSource: ReviewSource?
    @State private var reviewing = false
    @State private var managingModels = false
    @State private var showingImporter = false
    @State private var applied = 0
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var shot: VideoStoryboard.Shot? { studio.board.shots.first { $0.id == shotID } }
    private var source: VideoStoryboard.Take? { studio.lipSyncSource(for: shotID) }
    private var audio: URL? { voice == .vocals ? vocalTrack : musicFile }
    private var soundtrack: URL? { musicFile ?? audio }
    private var sung: [ClosedRange<Double>]? { shot.flatMap { studio.sungRanges(from: $0.start, to: $0.end + 15) } }
    private var canSync: Bool { models.isReady && source != nil && audio != nil && !run.isRunning }

    var body: some View {
        NavigationStack {
            Form {
                if let source, let shot {
                    Section {
                        if !run.isRunning && !reviewing {
                            LipSyncPreview(original: source.data, soundtrack: soundtrack, start: shot.start, end: shot.end)
                                .id(PreviewSelection(sourceID: source.id, soundtrack: soundtrack, start: shot.start, end: shot.end))
                                .listRowInsets(EdgeInsets())
                        }
                    } footer: {
                        if soundtrack != nil {
                            Text("Scene audio · \(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))")
                        } else {
                            Text("Choose a local recording to hear this scene in the preview.")
                        }
                    }
                } else {
                    Section { Label("Generate this scene's clip before syncing its lips.", systemImage: "film").foregroundStyle(.secondary) }
                }
                musicSection
                voiceSection
                Section {
                    LipSyncModelSettingsLink(models: models) { managingModels = true }
                } header: {
                    Text("Model")
                } footer: {
                    Text("MuseTalk 1.5 runs on this Mac with Apple silicon. Nothing is uploaded.")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(run.isRunning)
            .navigationTitle(shot.map { "Lip Sync · \($0.title)" } ?? "Lip Sync")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(run.isRunning) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sync Lips", systemImage: "mouth") { start() }.disabled(!canSync)
                }
            }
            .navigationDestination(isPresented: $reviewing) { review }
        }
        .frame(width: reviewing ? 840 : 620)
        .frame(minHeight: 640, maxHeight: .infinity)
        .interactiveDismissDisabled(run.isRunning)
        .overlay { if run.isRunning { progress } }
        .onAppear { models.refresh() }
        .onDisappear {
            run.cancel()
            if let vocalTrack { try? FileManager.default.removeItem(at: vocalTrack.deletingLastPathComponent()) }
        }
        .onChange(of: run.completed) { reviewing = run.result != nil }
        .onChange(of: run.error) { _, failure in if let failure { error = failure; run.error = nil } }
        .sensoryFeedback(.success, trigger: run.completed)
        .sensoryFeedback(.success, trigger: applied)
        .sensoryFeedback(.error, trigger: error) { _, error in error != nil }
        .sheet(isPresented: $managingModels) { LipSyncModelSettings(models: models) }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.audio]) { result in
            guard let target = importing else { return }
            importing = nil
            switch result {
            case .success(let url): target == .music ? importMusic(url) : chooseVocals(url)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .alert("Lip Sync", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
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
            Toggle("Rest the mouth between sung words", isOn: $restsBetweenWords)
                .disabled(sung == nil)
        } header: {
            Text("Voice")
        } footer: {
            if sung == nil {
                Text("Time the words in Karaoke to keep instruments from moving the mouth.")
            } else if voice == .song {
                Text("Instruments can move the mouth too. Resting between the timed words keeps it closed when no one sings. An isolated vocal track gives the cleanest result.")
            } else {
                Text("The vocal track must start at the same time as the song.")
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
        if let result = run.result, let reviewSource {
            let selection = reviewSource.selection
            LipSyncReview(original: reviewSource.clip, synced: result, soundtrack: selection.soundtrack,
                          start: selection.start, end: selection.end, discard: {
                reviewing = false
                run.result = nil
            }, apply: apply)
        }
    }

    private func start() {
        guard let shot, let source, let audio else { return }
        reviewSource = ReviewSource(clip: source.data, selection: PreviewSelection(sourceID: source.id, soundtrack: soundtrack, start: shot.start, end: shot.end))
        run.start(LipSyncJob(clip: source.data, audio: audio, start: shot.start, sung: restsBetweenWords ? sung : nil))
    }

    private func apply() {
        guard let result = run.result, let reviewSource else { return }
        do {
            try studio.useLipSync(result, shotID: shotID, source: reviewSource.selection.sourceID)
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
            if let vocalTrack { try? FileManager.default.removeItem(at: vocalTrack.deletingLastPathComponent()) }
            vocalTrack = copy
        } catch { self.error = error.localizedDescription }
    }
}

struct LipSyncReview: View {
    let original: Data
    let synced: Data
    let soundtrack: URL?
    let start: Double
    let end: Double
    let discard: () -> Void
    let apply: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            LipSyncPreview(original: original, synced: synced, soundtrack: soundtrack, start: start, end: end)
            Text("Scene audio · \(StoryboardView.time(start))–\(StoryboardView.time(end))")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Review Lip Sync")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Discard", action: discard) }
            ToolbarItem(placement: .confirmationAction) { Button("Use Lip-Synced Clip", action: apply) }
        }
    }
}
