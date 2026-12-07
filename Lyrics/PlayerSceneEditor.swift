import RxAgentSDK
import SwiftUI

/// A player edit starts from the playing version. Its director and media jobs work on a private
/// storyboard until the user applies the changes to the document.
@MainActor final class PlayerSceneEdit: Identifiable {
    let id = UUID()
    let video: LyricVideoScript
    let sceneID: String
    let action: StoryboardSceneAction
    let studio: StoryboardStudio
    private let draft: Draft

    @MainActor @Observable final class Draft {
        @ObservationIgnored var song: Song
        var changed = false
        init(_ song: Song) { self.song = song }
    }

    var changed: Bool { draft.changed }

    init(video: LyricVideoScript, family: VideoStoryboard, sceneID: String, action: StoryboardSceneAction,
         song: Song, title: String, duration: Double) throws {
        guard family.id == video.storyboardID, let snapshot = family.snapshot(video.storyboardVersionID) else {
            throw ArtworkError("The storyboard version for this video is unavailable.")
        }
        var board = family
        board.replacePlan(with: snapshot)
        if let plan = PreviewScenePlan(video.files?["storyboard.ts"]) {
            // A director may have added, reordered or removed scenes in the rendered version.
            let saved = board.shots
            board.shots = plan.scenes.map { scene in
                saved.first { $0.id == scene.id } ?? .init(id: scene.id, start: scene.start, end: scene.end, title: scene.title)
            }
            try plan.apply(to: &board, assets: video.assets ?? [:])
            if let index = board.shots.firstIndex(where: { $0.id == sceneID }), board.shots[index].medium == .video,
               !board.hasCurrentClip(board.shots[index]), let clip = board.shots[index].clip {
                board.receive(clip, medium: .video, at: index, sourceTake: board.shots[index].frameTakeID)
            }
        }
        guard board.shots.contains(where: { $0.id == sceneID }) else { throw ArtworkError("This scene is no longer in the video.") }
        // A different ID isolates this editor's media journal and director conversation.
        board.id = UUID()
        board.history = nil
        var local = song
        local.storyboards = [board]
        local.videoHistory = []
        initialTakes = Dictionary((board.footage ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let draft = Draft(local)
        let lines = try LyricVideoView.storyboardLines(song: song, mode: VideoLyricMode(rawValue: board.track) ?? .original, duration: duration, requireTiming: false)
        self.video = video
        self.sceneID = sceneID
        self.action = action
        self.draft = draft
        studio = StoryboardStudio(board: board, song: Binding(get: { draft.song }, set: { draft.song = $0; draft.changed = true }),
                                  title: title, lines: lines, duration: duration)
    }

    /// Freeze the current family head, including when editing an older video, and retain its footage history.
    func saveBoard(in song: inout Song) throws -> VideoStoryboard {
        guard changed, let index = song.storyboards.firstIndex(where: { $0.id == video.storyboardID }),
              song.videoHistory.contains(where: { $0.id == video.id }) else {
            throw ArtworkError("The video or its storyboard is no longer available to update.")
        }
        var family = song.storyboards[index]
        let edited = studio.board
        family.startVersion("Edited scenes in the video player")
        // Keep takes added elsewhere while the editor was open.
        var footage = family.footage ?? []
        let editedIDs = Set((edited.footage ?? []).map(\.id))
        footage.removeAll { initialTakes[$0.id] != nil && !editedIDs.contains($0.id) }
        for take in edited.footage ?? [] {
            if let at = footage.firstIndex(where: { $0.id == take.id }) {
                if take != initialTakes[take.id] { footage[at] = take }
            }
            else { footage.append(take) }
        }
        family.footage = footage
        family.settledRequests = (family.settledRequests ?? []).union(edited.settledRequests ?? [])
        family.replacePlan(with: edited)
        song.storyboards[index] = family
        return family
    }

    /// Lip sync changes one scene's footage. Preserve the playing video's lettering, layers and every other scene.
    func videoWithSyncedClip(for board: VideoStoryboard) throws -> LyricVideoScript? {
        guard case .lipSync = action, var files = video.files,
              let plan = PreviewScenePlan(files["storyboard.ts"]),
              let index = plan.shots.firstIndex(where: { $0["id"]?.stringValue == sceneID }) else { return nil }
        if let position = board.shots.firstIndex(where: { $0.id == sceneID }), board.shots[position].medium == .image {
            return try videoWithSingingStill(board.shots[position], in: board, plan: plan, at: index, files: files)
        }
        guard let previous = plan.shots[index]["clip"]?.stringValue,
              let shot = board.shots.first(where: { $0.id == sceneID }), let clip = shot.clip else { return nil }
        var assets = video.assets ?? [:]
        if plan.shots.filter({ $0["clip"]?.stringValue == previous }).count > 1 {
            var staged = plan.shots[index]
            let name = "lip-sync-\(UUID().uuidString).mp4"
            staged["clip"] = .string(name)
            files["storyboard.ts"] = try plan.replacing(index, with: staged)
            assets[name] = clip
        } else {
            assets[previous] = clip
        }
        var next = LyricVideoScript(track: video.track, files: files, assets: assets, style: video.style, agent: video.agent,
                                    storyboardID: board.id, storyboardVersionID: board.versionID)
        next.note = "Lip-synced “\(shot.title)”"
        return next
    }

    /// A singing still plays as its complete frame with the painted mouths swapped over it. Its kit learns to swap them.
    private func videoWithSingingStill(_ shot: VideoStoryboard.Shot, in board: VideoStoryboard, plan: PreviewScenePlan, at index: Int,
                                       files: [String: String]) throws -> LyricVideoScript? {
        var files = files
        var staged = plan.shots[index]
        var assets = video.assets ?? [:]
        let prefix = "lip-sync-\(UUID().uuidString)"
        if let sync = shot.mouthSync, board.hasCurrentMouthSync(shot), let frame = shot.frame {
            let names = sync.mouths.indices.map { "\(prefix)-mouth-\($0 + 1).jpg" }
            for (name, data) in zip(names, sync.mouths) { assets[name] = data }
            assets["\(prefix)-frame.jpg"] = frame
            staged["layers"] = .array([.object(["src": .string("\(prefix)-frame.jpg"), "role": .string("background"), "motion": .string("still"),
                                                "x": .number(0.5), "y": .number(0.5), "height": .number(1), "aspect": .number(16.0 / 9.0), "edges": .string("")])])
            staged["mouths"] = .object(["files": .array(names.map(JSONValue.string)), "fps": .number(sync.fps),
                                        "start": .number(sync.start), "track": .string(sync.track)])
            files["kit.tsx"] = VideoKit.source
        } else if staged["mouths"] != nil {
            // The still stopped singing. Its frame stays; only the mouths go.
            staged["mouths"] = nil
        } else {
            return nil
        }
        files["storyboard.ts"] = try plan.replacing(index, with: staged)
        var next = LyricVideoScript(track: video.track, files: files, assets: assets, style: video.style, agent: video.agent,
                                    storyboardID: board.id, storyboardVersionID: board.versionID)
        next.note = shot.mouthSync == nil ? "Removed lip sync from “\(shot.title)”" : "Lip-synced “\(shot.title)”"
        return next
    }

    func close() {
        studio.close()
        let journal = FlowcyMediaJournal(boardID: studio.id)
        Task {
            await studio.waitForMedia()
            ConversationStore.delete(studio.id)
            try? FileManager.default.removeItem(at: journal.directory)
        }
    }

    func lines(for mode: VideoLyricMode) throws -> [VideoStoryboard.Lyric] {
        try LyricVideoView.storyboardLines(song: draft.song, mode: mode, duration: studio.duration)
    }

    private let initialTakes: [UUID: VideoStoryboard.Take]
}

struct PlayerSceneEditor: View {
    let edit: PlayerSceneEdit
    @Binding var director: AgentSetting
    let musicFile: URL?
    let musicName: String?
    let importMusic: (URL) -> Void
    let apply: () -> Void

    @State private var showingBoard = false
    @State private var settings = false
    @AppStorage(ArtworkConfiguration.defaultsKey) private var artworkData: Data?
    @Environment(\.dismiss) private var dismiss

    private var studio: StoryboardStudio { edit.studio }

    var body: some View {
        VStack(spacing: 0) {
            if showingBoard {
                NavigationStack {
                    StoryboardView(studio: studio, director: $director, musicFile: musicFile, musicName: musicName,
                                   importMusic: importMusic) { settings = true }
                        .navigationTitle("Edit Video Scenes")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Update Video", action: apply)
                                    .disabled(!edit.changed || !studio.isReady || !studio.board.problems.isEmpty)
                            }
                        }
                }
                .frame(minWidth: 960, minHeight: 640, maxHeight: .infinity)
            } else {
                switch edit.action {
                case .change(let change):
                    NavigationStack {
                        VStack(spacing: 12) {
                            SceneChangePopover(studio: studio, initial: change, cancel: { dismiss() }) { change, notes in
                                if studio.request(change, instructions: notes) { showingBoard = true }
                            }
                            if let failure = studio.connectionFailure {
                                Text(failure).foregroundStyle(.secondary)
                                Button("Reconnect Director") { studio.open(director) }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle("Edit Video Scene")
                    }
                    .frame(width: 440).frame(minHeight: 320, maxHeight: .infinity)
                case .split:
                    NavigationStack {
                        VStack(spacing: 18) {
                            Text("Split this scene near its midpoint. The storyboard uses a nearby lyric boundary when one is available.")
                            HStack {
                                Button("Cancel") { dismiss() }
                                Button("Split Scene") {
                                    if let shot = studio.board.shots.first(where: { $0.id == edit.sceneID }) {
                                        studio.split(shot)
                                        showingBoard = true
                                    }
                                }
                                .keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle("Split Scene")
                    }
                    .frame(width: 420).frame(minHeight: 220, maxHeight: .infinity)
                case .lipSync:
                    LipSyncSheet(studio: studio, shotID: edit.sceneID, musicFile: musicFile, musicName: musicName,
                                 importMusic: importMusic, onApplied: apply)
                case .details:
                    ShotSheet(studio: studio, usesFlowcyImages: StoryboardView.usesFlowcyImages(studio.board, artworkData: artworkData),
                              id: edit.sceneID, onDone: {
                        if edit.changed || studio.isDrawing || studio.isPlanning { showingBoard = true } else { dismiss() }
                    }) { settings = true }
                }
            }
        }
        .onAppear {
            switch edit.action {
            case .lipSync: break
            case .change, .details, .split: studio.open(director)
            }
        }
        .alert("Video Scene", isPresented: Binding(get: { !showingBoard && studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK") {}
        } message: { Text(studio.error ?? "") }
        .onDisappear { edit.close() }
        .sheet(isPresented: $settings) {
            StoryboardSettingsSheet(mode: VideoLyricMode(rawValue: studio.board.track) ?? .original, imageModel: studio.board.imageModel,
                                    usesArtwork: studio.board.look.style.usesArtwork) { mode, model in
                do {
                    let lines = try edit.lines(for: mode)
                    studio.updateSettings(track: mode.rawValue, imageModel: model)
                    studio.loadTimeline(lines, duration: studio.duration)
                } catch { studio.error = error.localizedDescription }
            }
        }
    }
}
