import AVKit
import AgentChatUI
import ImageIO
import RxAgentSDK
import SwiftUI
import UniformTypeIdentifiers

/// The plan beside its chat: every shot as a picture, and the director to change them with.
struct StoryboardView: View {
    @Bindable var studio: StoryboardStudio
    @Binding var director: AgentSetting
    /// The local copy of the song the video uses, or nil while it plays Apple Music. Lip sync listens to it.
    var musicFile: URL? = nil
    var musicName: String? = nil
    var importMusic: (URL) -> Void = { _ in }
    let openStoryboardSettings: () -> Void
    @State private var selected: String?
    @State private var lipSyncing: String?
    @State private var splitting: VideoStoryboard.Shot?
    @State private var openSettingsAfterShot = false
    @State private var showingFailure = false
    private enum RetryScope: Int, Identifiable {
        case failedClips, allPending
        var id: Self { self }
    }
    @State private var retryScope: RetryScope?
    @State private var showingDesigns = false
    @State private var chatCharacter: VideoStoryboard.Character?
    @State private var directorDraft = ""
    @State private var clearedHistoryNotice: UUID?
    /// A scene change waiting for the user's notes to the director, shown in a popover on `anchor`.
    @State private var pending: PendingSceneChange?
    @State private var dropTarget: String?
    @State private var toast: DesignToast?
    @AppStorage(ArtworkConfiguration.defaultsKey) private var artworkData: Data?

    private var usesFlowcyImages: Bool {
        Self.usesFlowcyImages(studio.board, artworkData: artworkData)
    }

    static func usesFlowcyImages(_ board: VideoStoryboard, artworkData: Data?) -> Bool {
        let defaultProvider = artworkData.flatMap { try? JSONDecoder().decode(ArtworkConfiguration.self, from: $0) }?.provider
        return board.look.style.usesArtwork && (board.imageModel?.provider ?? defaultProvider) == .flowcy
    }

    private var needsCatalog: Bool {
        studio.board.clipCount > 0 || (usesFlowcyImages && !studio.board.shots.isEmpty)
    }

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if studio.board.needsDesignReview, studio.board.sceneDesigns != nil {
                    StoryboardDesignReview(studio: studio)
                } else if studio.board.shots.isEmpty { waiting } else { plan }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            directorChat
        }
        .overlay(alignment: .bottomLeading) { status.padding(20) }
        .overlay(alignment: .top) {
            if let toast {
                Label(toast.text, systemImage: "paperplane.fill")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
                    .padding()
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        try? await Task.sleep(for: .seconds(2.5))
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .animation(.default, value: toast)
        .sensoryFeedback(.success, trigger: toast) { _, shown in shown != nil }
        .sensoryFeedback(.alignment, trigger: dropTarget) { _, target in target != nil }
        .onChange(of: studio.isPlanning) { _, planning in if !planning { studio.save() } }
        .task(id: needsCatalog) {
            if needsCatalog, FlowcyClient.shared.hasSession { try? await FlowcyClient.shared.refreshCatalog() }
        }
        .sensoryFeedback(.success, trigger: studio.isReady) { _, ready in ready }
        .sensoryFeedback(.selection, trigger: selected)
        .sheet(item: Binding(get: { selected.map(ShotID.init) }, set: { selected = $0?.id }), onDismiss: {
            if openSettingsAfterShot {
                openSettingsAfterShot = false
                openStoryboardSettings()
            }
        }) { item in
            ShotSheet(studio: studio, usesFlowcyImages: usesFlowcyImages, id: item.id) {
                openSettingsAfterShot = true
                selected = nil
            }
        }
        .sheet(item: Binding(get: { lipSyncing.map(ShotID.init) }, set: { lipSyncing = $0?.id })) { item in
            LipSyncSheet(studio: studio, shotID: item.id, musicFile: musicFile, musicName: musicName, importMusic: importMusic)
        }
        .confirmationDialog("Split this scene?", isPresented: Binding(get: { splitting != nil }, set: { if !$0 { splitting = nil } }),
                            presenting: splitting) { shot in
            Button("Split Scene") { studio.split(shot) }
        } message: { _ in Text("The storyboard places the cut near the midpoint, using a nearby lyric boundary when available.") }
        .sheet(item: $chatCharacter) { CharacterDesignSheet(studio: studio, name: $0.name) }
        .sheet(isPresented: $showingDesigns) {
            NavigationStack {
                StoryboardDesignReview(studio: studio)
                    .navigationTitle("Characters and Scenes")
                    .toolbar { Button("Done") { showingDesigns = false } }
            }
            .frame(minWidth: 560, idealWidth: 680, minHeight: 480, idealHeight: 640, maxHeight: .infinity)
            .alert("Characters and Scenes", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(studio.error ?? "") }
        }
        .sheet(isPresented: $studio.reviewingFootage) { FootageReviewSheet(studio: studio) }
        .alert("Media generation needs attention", isPresented: $showingFailure) {
            if !studio.failedClipIDs.isEmpty { regenerateFailedClipsButton }
            if studio.failedClipIDs.count < studio.failures.count {
                Button("Generate Again") {
                    if studio.failedClipIDs.isEmpty { studio.drawPictures() }
                    else { retryScope = .allPending }
                }
            }
            if needsCatalog { OpenFlowcySettingsButton() }
            if !usesFlowcyImages && !studio.board.shots.isEmpty && studio.board.look.style.usesArtwork {
                OpenSettingsTabButton(title: "Image Settings…", tab: AppSettingsView.imageTab)
            }
            Button("OK", role: .cancel) {}
        } message: { Text(studio.failures.values.first ?? "") }
        .alert("Storyboard", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(studio.error ?? "") }
    }

    private var directorChat: some View {
        VStack(spacing: 0) {
            Group {
                if let agent = studio.agent {
                    AgentChatView(agent: agent, draft: $directorDraft, row: { item in
                        CharacterDesignChatRow(item: item, cast: studio.board.cast) { chatCharacter = $0 }
                    }) {
                        DirectorModelMenu(setting: $director).disabled(studio.isPlanning)
                    }
                    .agentToolbar(.hidden)
                    .onChange(of: director.model) { _, model in agent.model = model.isEmpty ? nil : model }
                } else if let failure = studio.connectionFailure {
                    ContentUnavailableView {
                        Label("Director Unavailable", systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(failure)
                    } actions: {
                        DirectorModelMenu(setting: $director)
                        Button("Reconnect") { studio.open(director) }
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                // Floats above the transcript so the composer only holds message controls.
                HStack(alignment: .center) {
                    CharacterDesignChatMenu(cast: studio.board.cast) { chatCharacter = $0 }
                    Spacer(minLength: 8)
                    NewChatButton(
                        title: studio.board.needsDesignReview ? "Clear Character Design Chat History?" : "Clear Storyboard Chat History?",
                        message: "This clears the shared director conversation for the storyboard and its character design review.",
                        canClear: studio.canClearChatHistory, notice: $clearedHistoryNotice
                    ) { studio.clearChatHistory(director) }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            .overlay(alignment: .top) { ChatHistoryClearedNotice(id: $clearedHistoryNotice) }
        }
        .frame(width: 370)
        .onChange(of: [director.clientSelectionID, director.executable, director.arguments]) { studio.open(director) }
    }

    static func time(_ seconds: Double) -> String { "\(Int(seconds) / 60):\(String(format: "%02d", Int(seconds) % 60))" }

    private struct ShotID: Identifiable { let id: String }

    private struct PendingSceneChange: Equatable {
        static let end = "storyboard.add-at-end"
        let change: StoryboardStudio.SceneChange
        let anchor: String
    }

    private func popover(for anchor: String) -> Binding<Bool> {
        Binding(get: { pending?.anchor == anchor }, set: { if !$0, pending?.anchor == anchor { pending = nil } })
    }

    @ViewBuilder private func changePopover(_ anchor: String) -> some View {
        if let pending, pending.anchor == anchor {
            SceneChangePopover(studio: studio, initial: pending.change) {
                self.pending = nil
            } send: { change, notes in
                if studio.request(change, instructions: notes) {
                    toast = DesignToast("Sent to the director")
                    self.pending = nil
                }
            }
        }
    }

    @ViewBuilder private var waiting: some View {
        if studio.agent == nil || studio.isPlanning {
            VStack(spacing: 22) {
                HStack(spacing: 10) {
                    ForEach(0..<3) { index in
                        RoundedRectangle(cornerRadius: 10).fill(.quaternary).frame(width: 150, height: 84)
                            .phaseAnimator([0.35, 1.0]) { $0.opacity($1) } animation: { _ in .easeInOut(duration: 1).delay(Double(index) * 0.2) }
                    }
                }
                Text(studio.board.needsDesignReview ? "Designing characters and scenes…" : "Planning the shots…").font(.title3.weight(.medium)).foregroundStyle(.secondary)
            }
        } else {
            ContentUnavailableView {
                Label(studio.board.needsDesignReview ? "No designs yet" : "No shots yet", systemImage: "rectangle.on.rectangle.angled")
            } description: {
                if let failure = studio.planFailure { Text(failure).lineLimit(4) }
            } actions: {
                Button("Plan Again") { studio.plan() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var plan: some View {
        let problems = studio.board.problems
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(studio.board.title).font(.largeTitle.bold())
                        Spacer()
                        Text("\(studio.board.imageShots.count) images · \(studio.board.clipCount) clips · \(StoryboardView.time(studio.duration))").font(.title3).foregroundStyle(.secondary).monospacedDigit()
                        HStack(spacing: -5) {
                            ForEach(studio.board.palette, id: \.self) { hex in
                                Circle().fill(Color(karaokeHex: hex)).frame(width: 22, height: 22).overlay { Circle().strokeBorder(.white.opacity(0.7)) }
                            }
                        }
                        .accessibilityLabel("Palette")
                    }
                    if needsCatalog { OpenFlowcySettingsButton() }
                    Text(studio.board.concept).font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if let problem = problems.first {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                }
                if studio.board.sceneDesigns != nil || !studio.board.cast.isEmpty {
                    Button("Characters and Scenes…", systemImage: "person.2.crop.square.stack") { showingDesigns = true }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 340), spacing: 18, alignment: .top)], alignment: .leading, spacing: 22) {
                    ForEach(Array(studio.board.shots.enumerated()), id: \.element.id) { index, shot in
                        card(shot, number: index + 1, problem: problems.first { $0.hasPrefix(shot.id + ":") })
                    }
                    addSceneTile
                }
            }
            .padding(24)
            .padding(.bottom, 60)
        }
    }

    private var addSceneTile: some View {
        Button {
            pending = PendingSceneChange(change: .add(after: studio.board.shots.last?.id, before: nil), anchor: PendingSceneChange.end)
        } label: {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .foregroundStyle(.tertiary)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { Label("Add Scene", systemImage: "plus").font(.headline).foregroundStyle(.secondary) }
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(!canChangeScenes)
        .help("Ask the director to add a scene at the end.")
        .popover(isPresented: popover(for: PendingSceneChange.end), arrowEdge: .bottom) { changePopover(PendingSceneChange.end) }
    }

    private var canChangeScenes: Bool { studio.agent != nil && !studio.isPlanning }

    private func card(_ shot: VideoStoryboard.Shot, number: Int, problem: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { selected = shot.id } label: {
                VStack(alignment: .leading, spacing: 8) {
                    ShotPicture(studio: studio, shot: shot)
                        .overlay(alignment: .topTrailing) {
                            Text("Scene \(number)")
                                .font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                                .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.6), in: Capsule()).padding(8)
                                .help("Refer to this shot as “Scene \(number)” in the director chat.")
                        }
                        .overlay(alignment: .bottomLeading) {
                            Text("\(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))")
                                .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                                .padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.55), in: Capsule()).padding(8)
                        }
                        .overlay(alignment: .topLeading) {
                            if let mark = studio.board.currentTake(of: shot)?.mark {
                                Label(mark.label, systemImage: mark.icon).font(.caption.weight(.semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 8).padding(.vertical, 4).background(.orange, in: Capsule()).padding(8)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if (shot.medium == .video && studio.board.currentTake(of: shot)?.lipSyncedFrom != nil) || studio.board.hasCurrentMouthSync(shot) {
                                Image(systemName: "mouth.fill").font(.caption.weight(.semibold)).foregroundStyle(.white)
                                    .padding(6).background(.black.opacity(0.55), in: Circle()).padding(8)
                                    .help(shot.medium == .video ? "The mouth in this clip follows the vocals." : "This picture sings: its mouth follows the vocals.")
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            if dropTarget == shot.id {
                                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3)
                            }
                        }
                    Text(shot.title).font(.headline).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: popover(for: shot.id), arrowEdge: .trailing) { changePopover(shot.id) }
            HStack(spacing: 8) {
                SceneMediumMenu(studio: studio, shot: shot)
                if studio.canLipSync(shot.id) {
                    let synced = (shot.medium == .video && studio.board.currentTake(of: shot)?.lipSyncedFrom != nil) || studio.board.hasCurrentMouthSync(shot)
                    Button(synced ? "Lip-Synced" : "Lip Sync", systemImage: synced ? "mouth.fill" : "mouth") { lipSyncing = shot.id }
                        .fixedSize()
                        .help(shot.medium == .video ? "Make the mouth in this clip follow the singer, on this Mac." : "Generate full-image frames that follow the singer.")
                }
            }
            Text(shot.medium == .video ? studio.board.clipPrompt(shot) : shot.picture)
                .font(.callout).foregroundStyle(.secondary).lineLimit(3)
            if shot.medium == .video || studio.board.look.style.usesArtwork {
                ShotLyrics(studio: studio, shot: shot, compact: true)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            SceneMediaFeedback(studio: studio, shot: shot, allowsSplit: false, usesFlowcyImages: usesFlowcyImages)
        }
        .contextMenu {
            Button("Refine Scene…", systemImage: "wand.and.stars") {
                pending = PendingSceneChange(change: .refine(shot.id), anchor: shot.id)
            }
            .disabled(!canChangeScenes)
            StoryboardSceneMenu(scene: PreviewScene(shot), scenes: studio.board.shots.map(PreviewScene.init),
                                canChange: canChangeScenes, canSplit: !studio.isPlanning && !studio.isDrawing, canLipSync: studio.canLipSync(shot.id)) { action in
                switch action {
                case .split: splitting = shot
                case .details: selected = shot.id
                case .lipSync: lipSyncing = shot.id
                case .change(let change): pending = PendingSceneChange(change: change, anchor: shot.id)
                }
            }
        }
        .draggable(shot.id) {
            ShotPicture(studio: studio, shot: shot, showsFailure: false).frame(width: 180).clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .dropDestination(for: String.self, isEnabled: canChangeScenes) { items, session in
            dropTarget = nil
            guard session.localSession != nil, let id = items.first, id != shot.id, studio.board.shots.contains(where: { $0.id == id }) else { return }
            pending = PendingSceneChange(change: .move(id, to: shot.id), anchor: shot.id)
        }
        .onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active: if session.localSession != nil { dropTarget = shot.id }
            default: if dropTarget == shot.id { dropTarget = nil }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if studio.referenceProgress != nil {
            if !studio.board.needsDesignReview { ReferenceBatchProgress(studio: studio) }
        } else if studio.isDrawing {
            pill {
                ProgressView().controlSize(.small)
                Text(studio.drawingDesign.map { "Drawing \($0)…" } ?? studio.localClipProgress.values.first?.label ?? "Generating media…")
                    .monospacedDigit()
                Button("Stop") { studio.stopDrawing() }
            }
        } else if !studio.failures.isEmpty {
            pill {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                let count = studio.failures.count
                Button("\(count) generation \(count == 1 ? "issue" : "issues")") { showingFailure = true }
                if !studio.failedClipIDs.isEmpty {
                    regenerateFailedClipsButton
                }
            }
            .popover(item: $retryScope) { scope in
                VideoRetryPopover(studio: studio) { video in
                    if scope == .failedClips { studio.regenerateFailedClips(video: video) }
                    else { studio.drawPictures(video: video) }
                }
            }
        } else if studio.waitingPictures, !studio.isPlanning {
            pill {
                GenerateModelMenus(studio: studio)
                Button("Generate", systemImage: "wand.and.stars") { studio.drawPictures() }
                    .disabled(!studio.board.problems.isEmpty || !studio.generateIsReady)
                    .help(studio.generateBlocker ?? "")
            }
        } else if !studio.board.markedShots.isEmpty, !studio.isPlanning {
            let count = studio.board.markedShots.count
            pill {
                Button("\(count) \(count == 1 ? "shot" : "shots") marked", systemImage: "film.stack") { studio.reviewingFootage = true }
            }
        }
    }

    private var regenerateFailedClipsButton: some View {
        Button(studio.failedClipIDs.count == 1 ? "Regenerate Failed Clip" : "Regenerate Failed Clips") {
            retryScope = .failedClips
        }
        .disabled(studio.isDrawing || studio.isPlanning)
        .help("Retries the failed video scenes one at a time.")
    }

    private func pill(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 10, content: content).padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }
}

/// An action in the transcript opens the live design for the character mentioned by the director.
struct CharacterDesignChatRow: View {
    let item: AgentTranscriptItem
    let cast: [VideoStoryboard.Character]
    let open: (VideoStoryboard.Character) -> Void

    /// Shows what the storyboard tools did instead of their internal names.
    private static func readable(_ item: AgentTranscriptItem) -> AgentTranscriptItem {
        guard case .message(var message) = item.kind else { return item }
        message.blocks = message.blocks.map { block in
            guard case .toolCall(var call) = block else { return block }
            switch MCPToolName.bare(call.name) {
            case "show_character_design": call.name = "View character design"
            case "update_character_design": call.name = "Update character design"
            case "read_storyboard": call.name = "Read the storyboard"
            case "propose_designs": call.name = "Character and scene designs"
            case "update_imported_character": call.name = "Update imported character"
            case "adapt_designs_to_lyrics": call.name = "Adapt designs to lyrics"
            case "write_storyboard": call.name = call.isError ? "Revising the plan" : "Storyboard"
            case "edit_storyboard": call.name = call.isError ? "Revising the change" : "Shot changes"
            case "set_scene_medium": call.name = "Change scene medium"
            case "set_look": call.name = "Look"
            default: return block
            }
            return .toolCall(call)
        }
        return .message(message)
    }

    private var characters: [VideoStoryboard.Character] {
        let blocks: [AgentToolCall]
        switch item.kind {
        case .message(let message): blocks = message.toolCalls
        case .transientGroup(let calls): blocks = calls
        case .accessory: return []
        }
        let calls = blocks.filter { $0.isComplete && !$0.isError }
        if calls.contains(where: { MCPToolName.bare($0.name) == "propose_designs" ||
            (MCPToolName.bare($0.name) == "show_character_design" && $0.input["name"] == nil) }) { return cast }
        let names = Set(calls.compactMap { call -> String? in
            guard CharacterDesignTools.names.contains(MCPToolName.bare(call.name)) || MCPToolName.bare(call.name) == "update_imported_character" else { return nil }
            return call.input["name"]?.stringValue
        })
        return cast.filter { names.contains($0.name) }
    }

    var body: some View {
        VStack(alignment: .leading) {
            AgentMessageRow(item: Self.readable(item))
            ForEach(characters) { person in
                Button { open(person) } label: {
                    Label("View \(person.name)’s design", systemImage: "person.text.rectangle")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("chat-character-design-\(person.name)")
            }
        }
    }
}

struct CharacterDesignChatMenu: View {
    let cast: [VideoStoryboard.Character]
    let open: (VideoStoryboard.Character) -> Void

    @State private var showingCast = false
    private static let stackLimit = 4

    var body: some View {
        if !cast.isEmpty {
            Button { showingCast = true } label: {
                HStack(spacing: 8) {
                    HStack(spacing: -8) {
                        ForEach(cast.prefix(Self.stackLimit)) { person in
                            CharacterAvatar(person: person, size: 24)
                                .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                        }
                        if cast.count > Self.stackLimit {
                            Text("+\(cast.count - Self.stackLimit)")
                                .font(.caption2.weight(.semibold)).monospacedDigit()
                                .frame(width: 24, height: 24)
                                .background(.quaternary, in: Circle())
                                .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                        }
                    }
                    Text(cast.count == 1 ? "1 Character" : "\(cast.count) Characters")
                        .font(.callout.weight(.medium))
                }
                .padding(.leading, 4).padding(.trailing, 6)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .fixedSize()
            .help("View character designs")
            .accessibilityLabel("Character Designs")
            .popover(isPresented: $showingCast, arrowEdge: .bottom) {
                CharacterCastPicker(cast: cast) { person in
                    showingCast = false
                    open(person)
                }
            }
        }
    }
}

/// The cast with their portraits; picking one opens that character's design.
private struct CharacterCastPicker: View {
    let cast: [VideoStoryboard.Character]
    let pick: (VideoStoryboard.Character) -> Void
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Character Designs").font(.headline).padding(.horizontal, 8).padding(.top, 4)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(cast) { person in
                        Button { pick(person) } label: {
                            HStack(spacing: 10) {
                                CharacterAvatar(person: person, size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(person.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text(person.look).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .padding(8)
                            .background(hovered == person.name ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                                        in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .onHover { hovered = $0 ? person.name : (hovered == person.name ? nil : hovered) }
                        .accessibilityIdentifier("chat-character-design-picker-\(person.name)")
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(8)
        .frame(width: 300)
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A round crop of the character's turnaround, or their initial while it is still being drawn.
struct CharacterAvatar: View {
    let person: VideoStoryboard.Character
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Circle().fill(Self.tint(for: person.name).gradient)
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(person.name.prefix(1).uppercased())
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: "\(person.portraitKey ?? "")-\(person.portrait?.count ?? 0)-\(size)") {
            image = await Self.thumbnail(person.portrait ?? person.detailSheet, size: size)
        }
    }

    private static func tint(for name: String) -> Color {
        let palette: [Color] = [.indigo, .teal, .orange, .pink, .purple, .blue, .mint, .brown]
        return palette[Int(name.unicodeScalars.reduce(0) { $0 &+ $1.value } % UInt32(palette.count))]
    }

    /// Turnarounds lay out several views side by side, so the crop keeps the first (front) view's head.
    private static func thumbnail(_ data: Data?, size: CGFloat) async -> NSImage? {
        guard let data else { return nil }
        return await Task.detached(priority: .utility) { () -> NSImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let full = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: max(size * 12, 256),
                  ] as CFDictionary) else { return nil }
            let width = CGFloat(full.width), height = CGFloat(full.height)
            // A wide sheet holds several poses; take a square from the left pose's upper body.
            let side = width > height * 1.3 ? min(height * 0.5, width / 4) : min(width, height)
            let originX = width > height * 1.3 ? max(0, width / 8 - side / 2) : (width - side) / 2
            let crop = CGRect(x: originX, y: height * 0.04, width: side, height: side).integral
            guard let cropped = full.cropping(to: crop) else { return nil }
            return NSImage(cgImage: cropped, size: NSSize(width: size, height: size))
        }.value
    }
}

enum StoryboardSceneAction {
    case details, lipSync, split, change(StoryboardStudio.SceneChange)
}

/// Both surfaces use the displayed scene's stable ID when the menu opens.
struct StoryboardSceneMenu: View {
    let scene: PreviewScene
    let scenes: [PreviewScene]
    let canChange: Bool
    let canSplit: Bool
    let canLipSync: Bool
    let perform: (StoryboardSceneAction) -> Void

    var body: some View {
        if let index = scenes.firstIndex(where: { $0.id == scene.id }) {
            Button("Scene Details…", systemImage: "film") { perform(.details) }
            Button("Copy “Scene \(index + 1)”", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("Scene \(index + 1)", forType: .string)
            }
            Button("Lip Sync…", systemImage: "mouth") { perform(.lipSync) }.disabled(!canLipSync)
            if scene.medium == .video {
                Button("Split Scene…", systemImage: "scissors") { perform(.split) }
                    .disabled(!canSplit || scene.end - scene.start < 3)
            }
            Divider()
            Group {
                Button("Move…", systemImage: "arrow.up.arrow.down") {
                    let target = index + 1 < scenes.count ? index + 1 : index - 1
                    if scenes.indices.contains(target) { perform(.change(.move(scene.id, to: scenes[target].id))) }
                }
                .disabled(scenes.count < 2)
                Button("Change Duration…", systemImage: "timer") {
                    perform(.change(.duration(scene.id, seconds: ((scene.end - scene.start) * 2).rounded() / 2)))
                }
                Divider()
                Button("Add Scene Before…", systemImage: "plus.rectangle.on.rectangle") { perform(.change(.add(after: nil, before: scene.id))) }
                Button("Add Scene After…", systemImage: "plus.rectangle.on.rectangle") { perform(.change(.add(after: scene.id, before: nil))) }
                Divider()
                Button("Remove Scene…", systemImage: "trash", role: .destructive) { perform(.change(.remove(scene.id))) }
            }
            .disabled(!canChange)
        }
    }
}

/// A scene-specific request for the storyboard director.
struct SceneChangePopover: View {
    let studio: StoryboardStudio
    let cancel: () -> Void
    let send: (StoryboardStudio.SceneChange, String) -> Void
    @State private var change: StoryboardStudio.SceneChange
    @State private var notes = ""

    init(studio: StoryboardStudio, initial: StoryboardStudio.SceneChange, cancel: @escaping () -> Void,
         send: @escaping (StoryboardStudio.SceneChange, String) -> Void) {
        self.studio = studio
        self.cancel = cancel
        self.send = send
        _change = State(initialValue: initial)
    }

    private var placeholder: String {
        switch change {
        case .refine: "What would you like to change about this scene?"
        case .move: "How should the director handle the move? (optional)"
        case .remove: "How should its time be filled? (optional)"
        case .add: "Describe the new scene, or let the director decide (optional)"
        case .duration: "Which scenes should give or take the time? (optional)"
        }
    }

    private var actionTitle: String {
        switch change {
        case .refine: "Send to Director"
        case .move: "Ask Director to Move"
        case .remove: "Ask Director to Remove"
        case .add: "Ask Director to Add"
        case .duration: "Ask Director to Retime"
        }
    }

    private var shot: VideoStoryboard.Shot? {
        let id: String? = switch change {
        case .refine(let id), .move(let id, _), .remove(let id), .duration(let id, _): id
        case .add: nil
        }
        return id.flatMap { id in studio.board.shots.first { $0.id == id } }
    }

    private var isChange: Bool {
        switch change {
        case .refine: !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .move(let id, let target): id != target
        case .duration(_, let seconds): shot.map { abs(($0.end - $0.start) - seconds) >= 0.05 } ?? false
        default: true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studio.summary(of: change)).font(.headline).fixedSize(horizontal: false, vertical: true)
            editor
            TextField(placeholder, text: $notes, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...7)
                .accessibilityLabel("Instructions for the director")
            if studio.isPlanning || studio.agent == nil {
                Label("The director is busy. Try again when it finishes.", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(actionTitle, role: change.isRemoval ? .destructive : nil) { send(change, notes) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(studio.isPlanning || studio.agent == nil || !isChange || shot == nil && !change.isAddition)
            }
        }
        .padding()
        .frame(width: 380)
    }

    @ViewBuilder private var editor: some View {
        if change.retimesScenes {
            Text("The director makes this change and retimes the neighbouring scenes so the video still covers the whole song.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        switch change {
        case .move(let id, let target):
            let shots = studio.board.shots
            Picker("Position", selection: Binding(get: { target }, set: { change = .move(id, to: $0) })) {
                ForEach(Array(shots.enumerated()), id: \.element.id) { index, other in
                    Text(other.id == id ? "Scene \(index + 1) (current)" : "Scene \(index + 1) · \(other.title)").tag(other.id)
                }
            }
        case .duration(let id, let seconds):
            let length = Binding(get: { seconds }, set: {
                change = .duration(id, seconds: min(StoryboardStudio.sceneLengths.upperBound, max(StoryboardStudio.sceneLengths.lowerBound, $0)))
            })
            LabeledContent("Length") {
                HStack(spacing: 6) {
                    TextField("Seconds", value: length, format: .number.precision(.fractionLength(1)))
                        .textFieldStyle(.roundedBorder).frame(width: 70).multilineTextAlignment(.trailing)
                        .accessibilityLabel("Length in seconds")
                    Text("s").foregroundStyle(.secondary)
                    Stepper("Length", value: length, in: StoryboardStudio.sceneLengths, step: 0.5).labelsHidden()
                }
            }
            if let shot {
                Text("Now \(String(format: "%.1f", shot.end - shot.start)) s (\(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))). Scenes can last \(String(format: "%.1f", StoryboardStudio.sceneLengths.lowerBound))–\(Int(StoryboardStudio.sceneLengths.upperBound)) s.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        default:
            EmptyView()
        }
    }
}

private extension StoryboardStudio.SceneChange {
    var retimesScenes: Bool { if case .refine = self { false } else { true } }
    var isRemoval: Bool { if case .remove = self { true } else { false } }
    var isAddition: Bool { if case .add = self { true } else { false } }
}

private struct StoryboardDesignReview: View {
    @Bindable var studio: StoryboardStudio
    @State private var confirming = false
    @State private var selectedCharacter: VideoStoryboard.Character?
    @State private var adapting: VideoStoryboard.Character?
    @State private var editing: DesignTarget?
    @State private var toast: DesignToast?

    var body: some View {
        let board = studio.board
        let canAdapt = studio.agent != nil && !studio.isPlanning && !studio.isDrawing && !studio.designLyrics.isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(board.title).font(.largeTitle.bold()).fixedSize()
                        Spacer()
                        exportButton
                        generateAllButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(board.title).font(.largeTitle.bold())
                        HStack { exportButton; generateAllButton }
                    }
                }
                Text(board.concept).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    ForEach(Array(board.palette.enumerated()), id: \.offset) { _, hex in
                        Circle().fill(Color(karaokeHex: hex)).frame(width: 22, height: 22).accessibilityLabel(hex)
                    }
                }
                Text("Character Designs").font(.title2.bold())
                if board.cast.isEmpty { Text("This concept has no recurring characters.").foregroundStyle(.secondary) }
                ForEach(board.cast) { person in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top) {
                            Button { selectedCharacter = person } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(person.name).font(.headline)
                                            if person.imported != nil {
                                                Text("Imported").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                                                    .help("Based on a character imported from another video.")
                                            }
                                        }
                                        Text(person.look).foregroundStyle(.secondary).lineLimit(2)
                                        usage(.character, person.name)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            editButton(.character, person.name, look: person.look)
                        }
                        if person.imported != nil, board.needsDesignReview {
                            Button("Adapt to Lyrics…", systemImage: "wand.and.stars") { adapting = person }
                                .disabled(!canAdapt)
                                .accessibilityLabel("Adapt \(person.name) to lyrics")
                        }
                        if board.currentPortrait(person) == nil {
                            let requirement = studio.requirement(for: .character(person.name, details: false))
                            HStack(spacing: 8) {
                                MediaModelMenu(title: "Character design", requirement: requirement, selection: $studio.imageSelection, pin: board.imageModel)
                                Button("Generate Character Design", systemImage: "paintbrush") {
                                    selectedCharacter = person
                                    studio.generateReference(.character(person.name, details: false))
                                }
                                .disabled(studio.isPlanning || studio.isDrawing || !studio.canDraw(requirement))
                                .accessibilityLabel("Generate character design for \(person.name)")
                            }
                        }
                    }
                }
                Text("Scene Designs").font(.title2.bold())
                ForEach(board.sceneDesigns ?? []) { scene in
                    sceneRow(scene)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .sheet(item: $selectedCharacter) { person in
            CharacterDesignSheet(studio: studio, name: person.name)
        }
        .sheet(item: $adapting) { person in
            AdaptCharacterSheet(person: person) { notes in
                guard studio.requestImportedUpdate(person.name, notes: notes) else { return false }
                toast = DesignToast("Sent \(person.name)’s design to the director")
                return true
            }
        }
        .sheet(item: $editing) { target in
            EditDesignSheet(studio: studio, target: target) { version in
                if let version { toast = DesignToast("Saved as version \(version)") }
            }
        }
        .overlay(alignment: .bottom) { ReferenceBatchProgress(studio: studio).padding() }
        .overlay(alignment: .top) {
            if let toast {
                Label(toast.text, systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
                    .padding()
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        try? await Task.sleep(for: .seconds(2.5))
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .animation(.default, value: toast)
        .sensoryFeedback(.success, trigger: toast) { _, shown in shown != nil }
        .safeAreaInset(edge: .bottom) {
            if board.needsDesignReview {
                HStack {
                    Text("Request changes in the director chat or confirm to plan the shots.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Confirm Designs…") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(studio.isPlanning || studio.isDrawing || studio.agent == nil)
                        .confirmationDialog("Use these character and scene designs for the storyboard?", isPresented: $confirming, titleVisibility: .visible) {
                            Button("Confirm and Plan Shots") { studio.confirmDesigns() }
                            Button("Cancel", role: .cancel) {}
                        }
                }
                .padding().background(.bar)
            }
        }
    }

    private func editButton(_ kind: VideoStoryboard.DesignKind, _ name: String, look: String) -> some View {
        Button("Edit…", systemImage: "pencil") { editing = DesignTarget(kind: kind, name: name, look: look) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(studio.isPlanning || studio.isDrawing)
            .help(studio.board.needsDesignReview ? "Edit \(name)" : "Edit \(name) in a new storyboard version")
            .accessibilityLabel("Edit \(name)")
    }

    @ViewBuilder private func usage(_ kind: VideoStoryboard.DesignKind, _ name: String) -> some View {
        let count = studio.board.shots(using: kind, named: name).count
        if !studio.board.shots.isEmpty {
            Text(count == 0 ? "Not used in any shot" : "Used in \(count) \(count == 1 ? "shot" : "shots")")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }

    private var exportButton: some View {
        ExportCharactersButton(studio: studio, characters: studio.board.cast, filename: studio.board.title.isEmpty ? "Characters" : "\(studio.board.title) Characters",
                               label: "Export Characters…") { toast = DesignToast($0) }
    }

    private var generateAllButton: some View {
        let requirement = studio.referenceRequirement(studio.missingReferenceGroups.flatMap { $0 })
        return HStack(spacing: 8) {
            MediaModelMenu(title: "References", requirement: requirement, selection: $studio.imageSelection, pin: studio.board.imageModel)
            Button("Generate All References", systemImage: "photo.stack") { studio.generateAllReferences() }
                .disabled(studio.isPlanning || studio.isDrawing || studio.missingReferenceGroups.isEmpty
                          || studio.imageResolution(requirement).choice == nil)
                .help("Draw missing or outdated character sheets and scene references.")
        }
    }

    private func sceneRow(_ scene: VideoStoryboard.SceneDesign) -> some View {
        let target = StoryboardStudio.DesignReference.scene(scene.name)
        let reference = studio.board.currentSceneReference(scene)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(scene.name).font(.headline)
                editButton(.scene, scene.name, look: scene.look)
                RefineReferenceButton(studio: studio, target: target, title: scene.name, instructions: scene.referenceInstructions) { notes in
                    studio.generateReference(target, instructions: notes)
                }
            }
            usage(.scene, scene.name)
            if let reference {
                StoryboardPicture(data: reference, key: scene.referenceKey, drawing: studio.drawingDesign == scene.name)
                    .aspectRatio(16 / 9, contentMode: .fit).frame(maxWidth: 460)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text(scene.look).textSelection(.enabled)
            if reference == nil, studio.board.needsDesignReview {
                let requirement = studio.requirement(for: target)
                HStack(spacing: 8) {
                    MediaModelMenu(title: "Scene reference", requirement: requirement, selection: $studio.imageSelection, pin: studio.board.imageModel)
                    Button("Draw Reference", systemImage: "paintbrush") { studio.generateReference(target) }
                        .disabled(studio.isPlanning || studio.isDrawing || !studio.canDraw(requirement))
                }
            }
        }
    }
}

private struct AdaptCharacterSheet: View {
    let person: VideoStoryboard.Character
    let send: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var notes = ""
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Current design") { Text(person.look).textSelection(.enabled) }
                Section {
                    TextField("What should change for this song?", text: $notes, axis: .vertical)
                        .lineLimit(3...8)
                } header: {
                    Text("Direction (optional)")
                } footer: {
                    Text("The director adapts this design to the lyrics and draws the updated sheets for your review.")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Adapt \(person.name) to Lyrics")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Request Update") {
                        if send(notes) { dismiss() } else { unavailable = true }
                    }
                }
            }
            .alert("Couldn’t request an update", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            } message: { Text("Reopen the character when the director is available and the storyboard is in design review.") }
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 420, idealHeight: 500, maxHeight: .infinity)
    }
}

private struct DesignTarget: Identifiable {
    let kind: VideoStoryboard.DesignKind
    let name: String
    let look: String
    var id: String { "\(kind == .character ? "character" : "scene")/\(name)" }
}

struct DesignToast: Equatable {
    let id = UUID()
    let text: String
    init(_ text: String) { self.text = text }
}

/// Changes one character or scene design. After shot planning, saving continues the storyboard in a new version.
private struct EditDesignSheet: View {
    let studio: StoryboardStudio
    let target: DesignTarget
    let saved: (Int?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var look = ""
    @State private var confirming = false

    private var kindLabel: String { target.kind == .character ? "Character" : "Scene" }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedLook: String { look.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var changed: Bool { trimmedName != target.name || trimmedLook != target.look }
    private var versions: Bool { !studio.board.needsDesignReview }
    private var affected: Int { studio.board.shots(using: target.kind, named: target.name).count }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                } header: {
                    Text("Name")
                } footer: {
                    if versions, trimmedName != target.name, affected > 0 {
                        Text("Shots that use “\(target.name)” will use the new name.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    TextEditor(text: $look)
                        .font(.body)
                        .frame(minHeight: 180)
                        .accessibilityLabel("Visual description")
                } header: {
                    Text(target.kind == .character ? "Look — face, hair, build, wardrobe, colours" : "Look — place, architecture, props, light, time of day")
                }
                if versions {
                    Section {
                        Label {
                            Text("Saving creates version \(studio.board.nextVersion) of this storyboard. \(impact) Earlier versions keep their designs and footage.")
                        } icon: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Edit \(kindLabel) Design")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(versions ? "Save as New Version…" : "Save") {
                        if versions { confirming = true } else { save() }
                    }
                    .disabled(!changed || trimmedName.isEmpty || trimmedLook.isEmpty || studio.isPlanning || studio.isDrawing)
                }
            }
            .confirmationDialog("Save “\(trimmedName)” as storyboard version \(studio.board.nextVersion)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Save as Version \(studio.board.nextVersion)") { save() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(impact)
            }
        }
        .frame(minWidth: 520, idealWidth: 600, minHeight: 460, idealHeight: 560, maxHeight: .infinity)
        .onAppear {
            name = target.name
            look = target.look
        }
        .alert("\(kindLabel) Design", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(studio.error ?? "") }
    }

    private var impact: String {
        let reference = target.kind == .character ? "Its character sheets" : "Its reference"
        guard affected > 0 else { return "\(reference) will need redrawing." }
        return "\(reference) and the \(affected) \(affected == 1 ? "shot" : "shots") that use it will need new pictures."
    }

    private func save() {
        let version = studio.reviseDesign(target.kind, named: target.name, name: trimmedName, look: trimmedLook)
        guard studio.error == nil else { return }
        saved(version)
        dismiss()
    }
}

/// A character file can be exported from a storyboard or opened as a read-only document.
struct CharacterDesignDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.lyricCast] }
    static var importTypes: [UTType] { [.lyricCast, .json] }
    let file: CharacterDesignFile

    init(_ file: CharacterDesignFile) { self.file = file }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        file = try CharacterDesignFile(data: data)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: try file.encoded()) }
}

/// Saves characters and their current sheets to a file that a later video can import.
private struct ExportCharactersButton: View {
    let studio: StoryboardStudio
    let characters: [VideoStoryboard.Character]
    let filename: String
    let label: String
    let exported: (String) -> Void
    @State private var document: CharacterDesignDocument?

    var body: some View {
        Button(label, systemImage: "square.and.arrow.up") {
            document = CharacterDesignDocument(CharacterDesignFile(characters, from: studio.board))
        }
        .disabled(characters.isEmpty || studio.isDrawing)
        .help("Save the character descriptions and sheets so another song's video can reuse them.")
        .fileExporter(isPresented: Binding(get: { document != nil }, set: { if !$0 { document = nil } }), document: document,
                      contentType: .lyricCast, defaultFilename: filename) { result in
            switch result {
            case .success:
                exported(characters.count == 1 ? "Exported \(characters[0].name)" : "Exported \(characters.count) characters")
            case .failure(let failure):
                if (failure as? CocoaError)?.code != .userCancelled { studio.error = failure.localizedDescription }
            }
        }
    }
}

private struct ReferenceBatchProgress: View {
    let studio: StoryboardStudio

    var body: some View {
        if let progress = studio.referenceProgress {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Drawing references · \(progress.completed)/\(progress.total)").monospacedDigit()
                Button("Stop") { studio.stopDrawing() }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
        }
    }
}

private struct CharacterDesignSheet: View {
    @Bindable var studio: StoryboardStudio
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var toast: DesignToast?
    @State private var selectedLook = CharacterAppearance.defaultName
    @State private var editingAppearance = false
    @State private var editingNew = false
    @State private var removingAppearance = false

    /// The requirement of the next draw on this sheet: an appearance starts from the turnaround; details follow the turnaround.
    private var characterRequirement: MediaRequirement {
        if selectedLook != CharacterAppearance.defaultName { return .reference }
        guard let person = studio.board.cast.first(where: { $0.name == name }) else { return .textToImage }
        return studio.requirement(for: .character(name, details: studio.board.currentPortrait(person) != nil))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let person = studio.board.cast.first(where: { $0.name == name }) {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack {
                            Picker("Appearance", selection: $selectedLook) {
                                Text("Default").tag(CharacterAppearance.defaultName)
                                ForEach(person.appearances ?? []) { Text($0.name).tag($0.name) }
                            }
                            Button("Add Appearance…", systemImage: "plus") {
                                editingNew = true
                                editingAppearance = true
                            }
                            .disabled(studio.isPlanning || studio.isDrawing)
                        }
                        if let appearance = person.appearances?.first(where: { $0.name == selectedLook }) {
                            Text(appearance.description).textSelection(.enabled)
                            HStack {
                                Button("Edit Appearance…") { editingNew = false; editingAppearance = true }
                                Button("Delete…", role: .destructive) { removingAppearance = true }
                            }
                            .disabled(studio.isPlanning || studio.isDrawing)
                            if let data = studio.board.currentSheet(appearance, of: person), let image = NSImage(data: data) {
                                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel(appearance.name)
                            } else {
                                Button("Draw Turnaround", systemImage: "paintbrush") {
                                    studio.generateReference(.appearance(name, appearance.name))
                                }
                                .disabled(studio.isDrawing || studio.isPlanning || !studio.canDraw(.reference))
                                .help(studio.canDraw(.reference) ? "" : "Choose a model that accepts a reference picture in the menu above.")
                            }
                        } else {
                            Text(person.look).textSelection(.enabled)
                            if studio.board.artworkConfiguration.provider == .flowcy {
                                Text("Flowcy draws each sheet and opening frame from the written design. The video uses the opening frame.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            sheetView("3D Turnaround", data: studio.board.currentPortrait(person), instructions: person.turnaroundInstructions, details: false)
                            if studio.board.currentPortrait(person) != nil {
                                sheetView("Expressions and Details", data: studio.board.currentDetails(person), instructions: person.detailInstructions, details: true)
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(name)
            .toolbar {
                ToolbarItem {
                    MediaModelMenu(title: "Character design", requirement: characterRequirement, selection: $studio.imageSelection, pin: studio.board.imageModel)
                }
                ToolbarItem {
                    ExportCharactersButton(studio: studio, characters: studio.board.cast.filter { $0.name == name }, filename: name,
                                           label: "Export…") { toast = DesignToast($0) }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 620, idealWidth: 900, minHeight: 440, idealHeight: 700, maxHeight: .infinity)
        .sheet(isPresented: $editingAppearance) {
            let existing = studio.board.cast.first { $0.name == name }?.appearances?.first { $0.name == selectedLook }
            AppearanceEditor(studio: studio, character: name, appearance: editingNew ? nil : existing) { label in
                selectedLook = label
                toast = DesignToast("Saved \(label)")
            }
        }
        .confirmationDialog("Delete the \"\(selectedLook)\" appearance?", isPresented: $removingAppearance) {
            Button("Delete Appearance", role: .destructive) {
                do {
                    try studio.saveCharacterDesign(.init(action: .removeAppearance, name: name, appearance: selectedLook))
                    selectedLook = CharacterAppearance.defaultName
                    toast = DesignToast("Appearance deleted")
                } catch { studio.error = error.localizedDescription }
            }
        } message: { Text("Scenes that used only this appearance will use the default design.") }
        .overlay(alignment: .top) {
            if let toast {
                Label(toast.text, systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
                    .padding(.top, 60)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        try? await Task.sleep(for: .seconds(2.5))
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .animation(.default, value: toast)
        .sensoryFeedback(.success, trigger: toast) { _, shown in shown != nil }
        .overlay(alignment: .bottom) {
            if studio.referenceProgress != nil {
                ReferenceBatchProgress(studio: studio).padding()
            } else if studio.drawingDesign == name || studio.drawingDesign == "\(name) (\(selectedLook))" {
                HStack { ProgressView().controlSize(.small); Text("Drawing reference…") }
                    .padding().background(.regularMaterial, in: Capsule()).padding()
            }
        }
        .alert("Character Design", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(studio.error ?? "") }
    }

    @ViewBuilder private func sheetView(_ title: String, data: Data?, instructions: String?, details: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline)
            RefineReferenceButton(studio: studio, target: .character(name, details: details), title: title, instructions: instructions) { notes in
                studio.generateReference(.character(name, details: details), instructions: notes)
            }
        }
        if let data, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit().accessibilityLabel(title)
        } else {
            let requirement = studio.requirement(for: .character(name, details: details))
            Button("Draw \(title)", systemImage: "paintbrush") {
                studio.generateReference(.character(name, details: details))
            }
            .disabled(studio.isPlanning || studio.isDrawing || !studio.canDraw(requirement))
            .help(studio.canDraw(requirement) ? "" : "Choose a compatible model in the menu above.")
        }
    }
}

private struct AppearanceEditor: View {
    let studio: StoryboardStudio
    let character: String
    let appearance: CharacterAppearance?
    let saved: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var age = ""
    @State private var look = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Appearance name", text: $label).disabled(appearance != nil)
                TextField("Age or life stage", text: $age)
                Section("Visual description") {
                    TextEditor(text: $look).frame(minHeight: 140)
                }
            }
            .formStyle(.grouped).frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(appearance == nil ? "New Appearance" : "Edit Appearance")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
                        do {
                            if appearance == nil, studio.board.cast.first(where: { $0.name == character })?.appearances?.contains(where: {
                                $0.name.caseInsensitiveCompare(name) == .orderedSame
                            }) == true { throw ArtworkError("An appearance with this name already exists.") }
                            try studio.saveCharacterDesign(.init(action: .saveAppearance, name: character, appearance: name, age: age, look: look))
                            saved(name)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(label.isEmpty || look.isEmpty || studio.isPlanning || studio.isDrawing)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 380, maxHeight: .infinity)
        .onAppear { label = appearance?.name ?? ""; age = appearance?.age ?? ""; look = appearance?.look ?? "" }
        .alert("Character Appearance", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }
}

private struct ShotAppearancePicker: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot
    let person: VideoStoryboard.Character
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []
    @State private var error: String?
    let saved: () -> Void
    private var labels: [String] { [CharacterAppearance.defaultName] + (person.appearances ?? []).map(\.name) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Show together in this scene") {
                    ForEach(labels, id: \.self) { label in
                        Toggle(label, isOn: Binding(get: { selection.contains(label) }, set: { shown in
                            if shown { selection.insert(label) } else { selection.remove(label) }
                        }))
                    }
                }
            }
            .formStyle(.grouped).frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(person.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try studio.saveCharacterDesign(.init(action: .assignAppearances, name: person.name, shotID: shot.id,
                                                                 appearances: labels.filter(selection.contains)))
                            saved()
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(selection.isEmpty || studio.isPlanning || studio.isDrawing)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 320, maxHeight: .infinity)
        .onAppear { selection = Set(shot.appearances?[person.name] ?? [CharacterAppearance.defaultName]) }
        .alert("Scene Appearances", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }
}

/// Redraws a design with new instructions. The model menu sits beside Generate and is checked against the redraw's inputs.
private struct RefineReferenceButton: View {
    @Bindable var studio: StoryboardStudio
    let target: StoryboardStudio.DesignReference
    let title: String
    let instructions: String?
    let generate: (String) -> Void
    @State private var showing = false
    @State private var draft = ""

    private var notes: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var busy: Bool { studio.isPlanning || studio.isDrawing }

    var body: some View {
        Button("Refine…", systemImage: "wand.and.stars") {
            draft = instructions ?? ""
            showing = true
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .help("Refine \(title)")
        .accessibilityLabel("Refine \(title)")
        .popover(isPresented: $showing) {
            let requirement = studio.requirement(for: target, instructions: notes.isEmpty ? nil : notes)
            VStack(alignment: .leading, spacing: 12) {
                Text("Refine \(title)").font(.headline)
                TextField("Describe what to change…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...7)
                    .accessibilityLabel("Refinement instructions")
                HStack {
                    MediaModelMenu(title: "Refine \(title)", requirement: requirement, selection: $studio.imageSelection, pin: studio.board.imageModel)
                        .controlSize(.small)
                    Spacer()
                    Button("Cancel", role: .cancel) { showing = false }
                    Button("Generate") {
                        showing = false
                        generate(notes)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || notes.isEmpty || notes == instructions || !studio.canDraw(requirement))
                }
            }
            .padding()
            .frame(width: 420)
        }
    }
}

private struct SceneMediumMenu: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot

    var body: some View {
        Menu {
            ForEach(StoryboardMedium.allCases, id: \.self) { medium in
                Button(medium.label) { studio.chooseMedium(medium, for: shot.id) }
            }
            if shot.mediumLocked {
                Divider()
                Button("Unlock for AI Suggestions") { studio.unlockMedium(for: shot.id) }
            }
        } label: {
            Label(shot.medium.label, systemImage: shot.mediumLocked ? "lock.fill" : shot.medium == .image ? "photo" : "film")
        }
        .fixedSize()
        .help(shot.mediumLocked ? "Your choice is locked until you unlock it." : "Choose a medium and keep it for future planner edits.")
    }
}

private struct SceneMediaFeedback: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot
    let allowsSplit: Bool
    let usesFlowcyImages: Bool
    var openStoryboardSettings: (() -> Void)? = nil
    @AppStorage("flowcy.model.image") private var imageModelID = ""
    @AppStorage("flowcy.model.video") private var modelID = ""

    var body: some View {
        // On a card the failure shows over the picture, with its retry button and details.
        if allowsSplit, let failure = studio.failures[shot.id] {
            Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
        }
        if (shot.medium == .video || usesFlowcyImages), !studio.isCurrent(shot) {
            if let problem = selectionProblem {
                warning(problem.message)
                if allowsSplit {
                    if problem.settings == .storyboard, let openStoryboardSettings {
                        Button("Storyboard Settings…", systemImage: "slider.horizontal.3", action: openStoryboardSettings)
                    } else {
                        OpenFlowcySettingsButton()
                    }
                }
            } else if shot.medium == .video, let problem = durationProblem {
                warning(problem)
                if allowsSplit, shot.end - shot.start >= 3 {
                    Button("Split Scene", systemImage: "scissors") { studio.split(shot) }
                }
            }
            if usesFlowcyImages, !studio.board.hasCurrentFrame(shot), !shot.cast.isEmpty, allowsSplit {
                Text("Flowcy draws pictures from the image description and cast details. It accepts text prompts only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private enum Settings: String { case storyboard = "Storyboard Settings", flowcy = "Flowcy Settings" }
    private typealias ModelProblem = (message: String, settings: Settings)

    private var selectionProblem: ModelProblem? {
        guard FlowcyClient.shared.hasSession else { return ("Connect your Flowcy account before generating.", .flowcy) }
        // A video scene needs its picture first.
        let drawsFrame = usesFlowcyImages && (shot.medium == .image || !studio.board.hasCurrentFrame(shot))
        return (drawsFrame ? modelProblem(.image) : nil) ?? (shot.medium == .video ? modelProblem(.video) : nil)
    }

    private func modelProblem(_ capability: FlowcyCapability) -> ModelProblem? {
        let client = FlowcyClient.shared
        let selected = capability == .image ? studio.board.flowcyImageModelID ?? imageModelID : modelID
        let settings: Settings = capability == .image && studio.board.flowcyImageModelID != nil ? .storyboard : .flowcy
        if selected.isEmpty { return ("Choose a \(capability.rawValue) model in \(settings.rawValue).", settings) }
        if client.catalogLoaded, !client.models(for: capability).contains(where: { $0.id == selected }) {
            return ("The saved \(capability.rawValue) model is unavailable. Choose a replacement in \(settings.rawValue).", settings)
        }
        return nil
    }
    private var durationProblem: String? {
        guard let model = FlowcyClient.shared.cachedModel(.video) else { return nil }
        do {
            _ = try FlowcyVideoOptions.duration(modelID: model.id, provider: model.provider, sceneLength: shot.end - shot.start)
            return nil
        } catch { return error.localizedDescription }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
    }
}

/// A projection of the clip while denoising, then the actual frames as the writer accepts them.
struct LocalClipProgressOverlay: View {
    let progress: LocalClipProgress

    var body: some View {
        Color.clear
            .overlay {
                if let picture = progress.picture, let image = NSImage(data: picture) {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                }
            }
            .overlay {
                VStack(spacing: 4) {
                    if let fraction = progress.phaseFraction {
                        ProgressView(value: fraction).progressViewStyle(.linear)
                    } else {
                        ProgressView()
                    }
                    Text(progress.label)
                        .font(.caption.weight(.semibold)).monospacedDigit().multilineTextAlignment(.center)
                }
                    .controlSize(.small).tint(.white)
                    .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 6))
                    .padding(4)
            }
            .clipped()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Local video generation")
            .accessibilityValue(progress.label)
            .allowsHitTesting(false)
    }
}

/// A shot's picture, or its palette when the style has no artwork.
private struct ShotPicture: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot
    var showsFailure = true

    var body: some View {
        let drawing = studio.drawing.contains(shot.id)
        Color.clear.aspectRatio(16 / 9, contentMode: .fit).overlay {
            if shot.medium == .video {
                ZStack {
                    if let clip = shot.clip, let id = shot.clipTakeID, studio.isCurrent(shot) || shot.frame == nil {
                        ClipPoster(id: id, data: clip).opacity(studio.isCurrent(shot) ? 1 : 0.45)
                        if !studio.isCurrent(shot), !drawing {
                            Text("Clip needs updating").font(.callout.weight(.medium)).padding(8).background(.regularMaterial, in: Capsule())
                        }
                    } else if let frame = shot.frame {
                        // The picture the clip will start from.
                        StoryboardPicture(data: frame, key: shot.frameKey).opacity(studio.board.hasCurrentFrame(shot) ? 1 : 0.45)
                        if shot.clip != nil, !drawing {
                            Text("Clip needs updating").font(.callout.weight(.medium)).padding(8).background(.regularMaterial, in: Capsule())
                        }
                    } else {
                        Rectangle().fill(.quaternary)
                        if !drawing { Label("Video scene", systemImage: "film").foregroundStyle(.secondary) }
                    }
                }
            } else if studio.board.look.style.usesArtwork {
                StoryboardPicture(data: shot.frame, key: shot.frameKey)
                    .opacity(shot.frame == nil || studio.isCurrent(shot) ? 1 : 0.45)
            } else {
                let colors = studio.board.palette.map { Color(karaokeHex: $0) }
                let index = studio.board.shots.firstIndex { $0.id == shot.id } ?? 0
                ZStack {
                    if colors.isEmpty { Color.secondary } else {
                        LinearGradient(colors: [colors[index % colors.count], colors[(index + 1) % colors.count]], startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    ShotLyrics(studio: studio, shot: shot, compact: true)
                        .font(.system(size: 22, weight: .heavy)).foregroundStyle(.white).shadow(radius: 4)
                        .multilineTextAlignment(.center).minimumScaleFactor(0.6).padding(14)
                }
            }
        }
        .blur(radius: drawing ? 3 : 0, opaque: true)
        .overlay {
            if !drawing, showsFailure, let failure = studio.failures[shot.id] {
                SceneFailureOverlay(studio: studio, shot: shot, failure: failure)
            }
        }
        .overlay {
            if drawing, let progress = studio.localClipProgress[shot.id] {
                LocalClipProgressOverlay(progress: progress)
            } else if drawing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white).accessibilityHidden(true)
                    Text(studio.progressText[shot.id] ?? "Generating media…")
                        .font(.callout.weight(.semibold)).monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.black.opacity(0.72), in: Capsule())
                .allowsHitTesting(false)
            }
        }
        .clipped()
    }
}

private struct ShotLyrics: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot
    let compact: Bool

    var body: some View {
        if studio.board.track != VideoLyricMode.none.rawValue {
            let lines = studio.lyrics(in: shot)
            let visible = compact ? lines.prefix(1) : lines[...]
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(visible.enumerated()), id: \.offset) { _, line in
                    if !line.text.isEmpty { Text(line.text).lineLimit(compact ? 2 : nil) }
                    if !line.subtitle.isEmpty {
                        Text(line.subtitle).font(.callout).lineLimit(compact ? 2 : nil)
                    }
                }
            }
        }
    }
}

/// Retries failed clips with the model chosen in the video menu. The choice applies to this retry only.
private struct VideoRetryPopover: View {
    let studio: StoryboardStudio
    let onRetry: (VideoChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: MediaSelection

    init(studio: StoryboardStudio, onRetry: @escaping (VideoChoice) -> Void) {
        self.studio = studio
        self.onRetry = onRetry
        // The storyboard's video menu when it resolves; otherwise the Flowcy model of the failed request.
        let last = studio.retryVideoModelID
        let current = studio.videoResolution().choice
        _selection = State(initialValue: current != nil || last.isEmpty ? studio.videoSelection : .specific(.video(.flowcy(last))))
    }

    var body: some View {
        let requirement = MediaRequirement.video(startsFromFrame: studio.board.drawsFrames)
        let resolution = MediaChoices.shared.resolve(selection, requirement)
        VStack(alignment: .leading, spacing: 14) {
            Text("Retry Video Generation").font(.headline)
            LabeledContent("Video model") {
                MediaModelMenu(title: "Video", requirement: requirement, selection: $selection)
            }
            if resolution.choice == nil {
                Text("Choose a model that can make this clip\(studio.board.drawsFrames ? " from its picture" : "").")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Retry") {
                    guard let video = resolution.choice?.videoChoice else { return }
                    dismiss()
                    onRetry(video)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(resolution.choice == nil)
            }
        }
        .padding()
        .frame(width: 380)
        .task { try? await studio.flowcy.refreshCatalog() }
    }
}

/// The image and video menus beside storyboard Generate. A batch with clips shows both; each is validated against the batch's inputs.
struct GenerateModelMenus: View {
    @Bindable var studio: StoryboardStudio

    var body: some View {
        if studio.board.look.style.usesArtwork || studio.board.drawsFrames {
            MediaModelMenu(title: "Images", requirement: studio.frameRequirement, selection: $studio.imageSelection, pin: studio.board.imageModel)
        }
        if studio.board.shots.contains(where: { $0.medium == .video }) {
            MediaModelMenu(title: "Video", requirement: .video(startsFromFrame: studio.board.drawsFrames), selection: $studio.videoSelection)
        }
    }
}

/// A scene whose picture or clip could not be generated: what went wrong and a retry, over the picture it has so far.
/// The ⓘ button shows the provider's full message.
struct SceneFailureOverlay: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot
    let failure: String
    private enum Panel: Int, Identifiable {
        case details, videoModel
        var id: Self { self }
    }
    @State private var panel: Panel?
    @State private var retried = 0

    private var isClip: Bool { shot.medium == .video }

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.58))
            VStack(spacing: 8) {
                Label(isClip ? "Clip generation failed" : "Picture generation failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold)).foregroundStyle(.orange)
                Text(failure).font(.caption).foregroundStyle(.white.opacity(0.9)).lineLimit(2).multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(studio.isDrawing || studio.isPlanning)
                    .help(isClip ? "Generates this clip again." : "Draws this picture again.")
                    Button("Details", systemImage: "info.circle") { panel = .details }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.white).font(.title3)
                        .help("Show the full error.")
                }
                .popover(item: $panel, arrowEdge: .bottom) { page in
                    switch page {
                    case .details: details
                    case .videoModel:
                        VideoRetryPopover(studio: studio) { video in
                            retried += 1
                            studio.regenerateFailedClips(only: shot.id, video: video)
                        }
                    }
                }
            }
            .padding(12)
        }
        .sensoryFeedback(.impact, trigger: retried)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(isClip ? "Clip generation failed" : "Picture generation failed", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            if let number = studio.board.sceneNumber(of: shot.id) {
                Text("Scene \(number) · \(shot.title)").font(.subheadline).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(failure).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            HStack {
                Button("Copy Error", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure, forType: .string)
                }
                Spacer()
                Button("Retry", systemImage: "arrow.clockwise", action: retry)
                .buttonStyle(.borderedProminent)
                .disabled(studio.isDrawing || studio.isPlanning)
            }
        }
        .padding()
        .frame(width: 380)
    }

    private func retry() {
        if isClip {
            panel = .videoModel
        } else {
            panel = nil
            retried += 1
            studio.redraw(shot.id)
        }
    }
}

/// Decodes a stored picture once, so scrolling and progress updates stay smooth.
struct StoryboardPicture: View {
    let data: Data?
    let key: String?
    var drawing = false
    var failed = false
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else { Rectangle().fill(.quaternary) }
            }
            .overlay {
                if drawing { ProgressView().controlSize(.small).padding(10).background(.regularMaterial, in: Circle()) }
                else if failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title2) }
            }
            .clipped()
            .task(id: "\(key ?? "")\(data?.count ?? 0)") { image = data.flatMap(NSImage.init(data:)) }
    }
}

/// One shot up close, with a field that asks the director to change just this shot.
struct ShotSheet: View {
    @Bindable var studio: StoryboardStudio
    let usesFlowcyImages: Bool
    @State var id: String
    var onDone: (() -> Void)? = nil
    let openStoryboardSettings: () -> Void
    private struct Editing: Identifiable { let medium: StoryboardMedium; var id: StoryboardMedium { medium } }
    @State private var editing: Editing?
    @State private var promptDraft = ""
    @State private var selectingPerson: VideoStoryboard.Character?
    @State private var appearanceToast: DesignToast?
    @State private var showingFootage = false
    @State private var choosingRetryModel = false
    @Environment(\.dismiss) private var dismiss

    private var index: Int? { studio.board.shots.firstIndex { $0.id == id } }

    var body: some View {
        NavigationStack {
            Group {
                if let index { content(studio.board.shots[index]) }
                else { ContentUnavailableView("This shot was removed", systemImage: "rectangle.slash") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button("Previous Shot", systemImage: "chevron.left") { move(-1) }.disabled((index ?? 0) == 0)
                        .keyboardShortcut(.leftArrow, modifiers: .command)
                    Button("Next Shot", systemImage: "chevron.right") { move(1) }.disabled(index.map { $0 + 1 >= studio.board.shots.count } ?? true)
                        .keyboardShortcut(.rightArrow, modifiers: .command)
                }
                if !studio.board.takes(for: id).isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Footage (\(studio.board.takes(for: id).count))", systemImage: "film.stack") { showingFootage = true }
                            .labelStyle(.titleAndIcon)
                    }
                }
                if let index, studio.board.shots[index].medium == .video || studio.board.look.style.usesArtwork {
                    ToolbarItem(placement: .primaryAction) {
                        HStack(spacing: 6) {
                            if studio.board.look.style.usesArtwork {
                                MediaModelMenu(title: "Picture", requirement: studio.sceneImageRequirement(studio.board.shots[index]),
                                               selection: $studio.imageSelection, pin: studio.board.imageModel)
                            }
                            if studio.board.shots[index].medium == .video {
                                MediaModelMenu(title: "Clip", requirement: .video(startsFromFrame: studio.board.drawsFrames), selection: $studio.videoSelection)
                            }
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        let failedClip = studio.board.shots[index].medium == .video && studio.failures[id] != nil
                        Button(failedClip ? "Regenerate Clip" : "Generate Scene", systemImage: failedClip ? "arrow.clockwise" : "wand.and.stars") {
                            if failedClip { choosingRetryModel = true }
                            else { studio.redraw(id) }
                        }
                            .labelStyle(.titleAndIcon).disabled(studio.isDrawing || studio.isPlanning || studio.sceneBlocker(studio.board.shots[index]) != nil)
                            .popover(isPresented: $choosingRetryModel) {
                                VideoRetryPopover(studio: studio) { studio.regenerateFailedClips(only: id, video: $0) }
                            }
                            .help(studio.board.shots[index].medium == .video && studio.board.drawsFrames ? "Generates the clip from the storyboard picture, and draws the picture first when it is missing." : "")
                    }
                    if studio.board.shots[index].medium == .video, studio.board.drawsFrames {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Redraw Picture", systemImage: "photo") { studio.redrawPicture(id) }
                                .labelStyle(.titleAndIcon)
                                .disabled(studio.isDrawing || studio.isPlanning || !studio.canDraw(studio.sceneImageRequirement(studio.board.shots[index])))
                                .help("Draws only the picture the clip starts from, so you can check it first.")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { if let onDone { onDone() } else { dismiss() } } }
            }
            .navigationTitle(index.map { "Scene \($0 + 1): \(studio.board.shots[$0].title)" } ?? "")
            .sheet(isPresented: $showingFootage) { ShotFootageSheet(studio: studio, shotID: id) }
        }
        .frame(width: 820, height: 760)
        .overlay(alignment: .top) {
            if let appearanceToast {
                Text(appearanceToast.text).padding(10).background(.regularMaterial, in: Capsule())
                    .task(id: appearanceToast.id) {
                        try? await Task.sleep(for: .seconds(2))
                        self.appearanceToast = nil
                    }
            }
        }
        .sensoryFeedback(.selection, trigger: id)
    }

    private func edit(_ shot: VideoStoryboard.Shot, _ medium: StoryboardMedium) {
        promptDraft = medium == .video ? studio.board.clipPrompt(shot) : shot.picture
        editing = Editing(medium: medium)
    }

    private func move(_ step: Int) {
        guard let index, studio.board.shots.indices.contains(index + step) else { return }
        id = studio.board.shots[index + step].id
    }

    private func content(_ shot: VideoStoryboard.Shot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if shot.medium == .video, !studio.drawing.contains(shot.id), let clip = shot.clip, studio.isCurrent(shot) || shot.frame == nil {
                    SavedClipPreview(data: clip).id(shot.clipRequestID?.uuidString ?? shot.id).aspectRatio(16 / 9, contentMode: .fit)
                } else {
                    ShotPicture(studio: studio, shot: shot).clipShape(RoundedRectangle(cornerRadius: 14))
                }
                HStack {
                    SceneMediumMenu(studio: studio, shot: shot)
                    Text("\(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    if shot.medium == .image || studio.board.drawsFrames { Button("Edit Picture…") { edit(shot, .image) } }
                    if shot.medium == .video { Button("Edit Movement…") { edit(shot, .video) } }
                }
                .sheet(item: $editing) { item in
                    NavigationStack {
                        TextEditor(text: $promptDraft).padding(16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .navigationTitle(item.medium == .video ? "Movement" : "Picture Description")
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Save") {
                                        studio.setPrompt(promptDraft, for: shot.id, medium: item.medium)
                                        editing = nil
                                    }
                                    .disabled(promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                    }
                    .frame(width: 520, height: 380)
                }
                if shot.medium == .video { Text(studio.board.clipPrompt(shot)).textSelection(.enabled) }
                if shot.medium == .image || studio.board.drawsFrames {
                    Text(shot.picture).foregroundStyle(shot.medium == .video ? .secondary : .primary).textSelection(.enabled)
                }
                SceneMediaFeedback(studio: studio, shot: shot, allowsSplit: true, usesFlowcyImages: usesFlowcyImages, openStoryboardSettings: openStoryboardSettings)
                ForEach(studio.board.problems.filter { $0.hasPrefix(shot.id + ":") }, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if shot.medium == .image || studio.board.clipPrompt(shot) != shot.action {
                    Text(shot.action).font(.title3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if studio.board.track != VideoLyricMode.none.rawValue, let note = studio.alignmentNote(for: shot) {
                    Label(note, systemImage: "waveform").font(.callout).foregroundStyle(.secondary)
                }
                ShotLyrics(studio: studio, shot: shot, compact: false)
                    .italic().foregroundStyle(.secondary).textSelection(.enabled)
                ForEach(studio.board.cast.filter { shot.cast.contains($0.name) && $0.appearances?.isEmpty == false }) { person in
                    let selected = shot.appearances?[person.name] ?? [CharacterAppearance.defaultName]
                    Button("\(person.name) · \(selected.joined(separator: ", "))…") { selectingPerson = person }
                        .disabled(studio.isDrawing || studio.isPlanning)
                }
                .sheet(item: $selectingPerson) { person in
                    ShotAppearancePicker(studio: studio, shot: shot, person: person) { appearanceToast = DesignToast("Scene appearances saved") }
                }
                FlowTags(items: tags(for: shot))
            }
            .padding(24)
        }
    }

    private func tags(for shot: VideoStoryboard.Shot) -> [(String, String)] {
        var result = [("rectangle.2.swap", Self.name(shot.transition))]
        result += shot.effects.map { ("sparkles", Self.name($0)) }
        if shot.medium == .image {
            result.append(("video", Self.name(shot.camera)))
            result += shot.layers.map { ("square.3.layers.3d", "\(Self.name($0.role)) · \(Self.name($0.motion))") }
        }
        return result
    }

    static func name(_ value: String) -> String {
        let words = value.replacingOccurrences(of: "-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

struct SavedClipPreview: View {
    let data: Data
    @State private var player: AVPlayer?
    @State private var file: URL?
    @State private var error: String?

    var body: some View {
        Group {
            if let player { VideoPlayer(player: player) }
            else if let error { Text(error).foregroundStyle(.secondary) }
            else { ProgressView() }
        }
        .task {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            do {
                try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
                try Task.checkCancellation()
                let preview = AVPlayer(url: url)
                preview.isMuted = true
                player = preview
                file = url
            } catch {
                try? FileManager.default.removeItem(at: url)
                self.error = error.localizedDescription
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
            if let file { try? FileManager.default.removeItem(at: file) }
        }
    }
}

private struct FlowTags: View {
    let items: [(icon: String, text: String)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
            ForEach(items.indices, id: \.self) { index in
                Label(items[index].text, systemImage: items[index].icon).font(.callout).lineLimit(1)
                    .padding(.horizontal, 10).padding(.vertical, 6).background(.quaternary.opacity(0.6), in: Capsule())
            }
        }
    }
}

/// The model and lyric tracks saved with a single storyboard.
struct StoryboardSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var mode: VideoLyricMode
    @State private var provider: ArtworkConfiguration.Provider?
    @State private var model: ArtworkModel?
    @State private var localModel: LocalModelRef?
    @State private var defaults = ArtworkConfiguration.load()
    @State private var models: [ArtworkModel] = []
    @State private var loading = false
    @State private var error: String?
    @State private var refresh = 0
    private let usesArtwork: Bool
    private let onSave: (VideoLyricMode, StoryboardImageModel?) -> Void

    init(mode: VideoLyricMode, imageModel: StoryboardImageModel?, usesArtwork: Bool,
         onSave: @escaping (VideoLyricMode, StoryboardImageModel?) -> Void) {
        _mode = State(initialValue: mode)
        _provider = State(initialValue: imageModel?.provider)
        _model = State(initialValue: imageModel?.model)
        _localModel = State(initialValue: imageModel?.localModel)
        self.usesArtwork = usesArtwork
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Lyrics", selection: $mode) {
                        ForEach(VideoLyricMode.allCases) { Text($0.label).tag($0) }
                    }
                }
                if usesArtwork {
                    Section("Storyboard Images") {
                        Picker("Image provider", selection: $provider) {
                            Text("Use Image Settings").tag(nil as ArtworkConfiguration.Provider?)
                            ForEach(ArtworkConfiguration.Provider.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                        }
                        .onChange(of: provider) { resetModelForProvider() }
                        if provider == nil {
                            LabeledContent("Image model", value: defaultModelName)
                        } else if provider == .codex {
                            LabeledContent("Image model", value: "Codex image generation")
                        } else if provider == .local {
                            LocalModelPicker(group: .image, selection: $localModel)
                        } else {
                            Picker("Image model", selection: Binding(get: { model?.id ?? "" }, set: { id in
                                model = models.first { $0.id == id }
                            })) {
                                Text("Choose a model").tag("")
                                if let model, !models.contains(where: { $0.id == model.id }) {
                                    Text("\(model.name) (saved)").tag(model.id)
                                }
                                ForEach(models) { Text($0.name).tag($0.id) }
                            }
                            Button("Refresh Models", systemImage: "arrow.clockwise") { refresh += 1 }
                            if provider == .flowcy { OpenFlowcySettingsButton() }
                        }
                        OpenSettingsTabButton(title: "Image Settings…", tab: AppSettingsView.imageTab)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Storyboard Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(mode, provider.map { StoryboardImageModel(provider: $0, model: $0 == .local ? nil : model, localModel: $0 == .local ? localModel : nil) })
                        dismiss()
                    }
                    .disabled(usesArtwork && provider != nil && provider != .codex && (provider == .local ? localModel == nil : model == nil))
                }
            }
            .overlay {
                if loading {
                    ProgressView("Loading image models…").padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .alert("Image Models", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: { Text(error ?? "") }
        }
        .frame(width: 520, height: 440)
        .task(id: "\(provider?.rawValue ?? "")-\(refresh)") { await loadModels() }
    }

    private var defaultModelName: String {
        switch defaults.provider {
        case .codex: "Codex image generation"
        case .flowcy: FlowcyCapability.image.savedModelID.isEmpty ? "Choose in Flowcy Settings" : FlowcyCapability.image.savedModelID
        case .gateway, .endpoint: defaults.model?.name ?? "Choose in Image Settings"
        case .local: defaults.localModel.flatMap { LocalModelLibrary.shared.record($0)?.title } ?? "Choose in Image Settings"
        }
    }

    private func resetModelForProvider() {
        models = []
        if provider == .flowcy, !FlowcyCapability.image.savedModelID.isEmpty {
            let id = FlowcyCapability.image.savedModelID
            model = ArtworkModel(id: id, name: id, chat: false)
        } else {
            model = provider == defaults.provider && defaults.usesEndpoint ? defaults.model : nil
        }
    }

    private func loadModels() async {
        guard usesArtwork, let provider, provider != .codex, provider != .local else { loading = false; return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let found: [ArtworkModel]
            if provider == .flowcy {
                let client = FlowcyClient.shared
                guard client.hasSession else { return }
                try await client.refreshCatalog()
                found = client.models(for: .image).map { ArtworkModel(id: $0.id, name: $0.name, chat: false) }
            } else {
                var config = defaults
                config.provider = provider
                found = try await ArtworkAPI(configuration: config, key: ArtworkKeychain.read(config)).models()
            }
            try Task.checkCancellation()
            models = found
            if let match = found.first(where: { $0.id == model?.id }) { model = match }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
