import AgentChatUI
import AppKit
import RxAgentSDK
import SwiftUI
import UniformTypeIdentifiers

private let queuedRefinementFill = Color.purple.opacity(0.24)

struct ShotRefinement: Identifiable, Codable, Equatable {
    let scene: PreviewScene
    var medium: StoryboardMedium
    var note = ""
    var images: [AgentAttachment] = []
    var id: String { scene.id }
    var changesMedium: Bool { medium != scene.medium }
    var instruction: String {
        let range = "\(scene.start.formatted())–\(scene.end.formatted())s"
        return ["Refine shot “\(scene.title)” (\(id), \(range))", changesMedium ? "Switch from \(scene.medium.label) to \(medium.label)." : "", note]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

struct RefinementReference {
    let image: AgentAttachment
    let data: Data
    let filename: String
    let scope: String

    init?(_ image: AgentAttachment, shot: PreviewScene? = nil) {
        guard case let .image(data, mimeType) = image.kind,
              let suffix = UTType(mimeType: mimeType)?.preferredFilenameExtension else { return nil }
        self.image = image
        self.data = data
        filename = "refinement-\(image.id.uuidString).\(suffix)"
        scope = shot.map { "shot “\($0.title)” (\($0.id))" } ?? "the overall refinement"
    }
}

@MainActor @Observable final class PreviewRefinementChat {
    struct Message: Codable, Equatable {
        let id: UUID
        let role: AgentRole
        let text: String
        let context: String
        var timestamp = Date()
        var shots: [ShotRefinement] = []
        var attachments: [AgentAttachment] = []
        /// The director's text and tool calls in order. Nil for user messages.
        var blocks: [SavedAgentBlock]?

        var content: AgentMessage {
            AgentMessage(id: id, role: role, blocks: blocks?.map(\.block) ?? [.text(id: id, text)], timestamp: timestamp, attachments: attachments)
        }
    }

    struct Saved: Codable, Equatable {
        var messages: [Message] = []
        var shots: [ShotRefinement] = []
        var draft = ""
        var images: [AgentAttachment] = []

        var isEmpty: Bool {
            messages.isEmpty && shots.isEmpty && draft.isEmpty && images.isEmpty
        }

        mutating func clearDraft() {
            shots = []
            draft = ""
            images = []
        }
    }

    @ObservationIgnored var onSave: ((Saved) -> Void)?
    /// The media menus of the editor. They are separate from the Director's model and apply to this editor only.
    var imageSelection = MediaSelection.automatic
    /// Why the last run could not generate media; shown above the composer until dismissed.
    var mediaNotice: String?
    var videoSelection = MediaSelection.automatic
    /// The image requirement shown in the media menu. Queued stills are refined from their current frame;
    /// pasted references need a model that accepts a picture. Editor layers cannot come from Flowcy.
    var imageRequirement: MediaRequirement {
        if shots.contains(where: { $0.medium == .image && !$0.changesMedium }) { return MediaRequirement.refine.forEditor }
        return (!images.isEmpty || shots.contains { !$0.images.isEmpty } ? MediaRequirement.reference : .textToImage).forEditor
    }
    /// Scenes queued to become clips.
    var convertsToVideo: Bool { shots.contains { $0.changesMedium && $0.medium == .video } }
    /// Queued scenes held back from the running submission because no compatible model was chosen. They stay queued.
    private(set) var held: Set<String> = []

    /// Queued conversions to clips that cannot run without a clip model.
    func blockedShots(videoAvailable: Bool) -> Set<String> {
        videoAvailable ? [] : Set(shots.filter { $0.changesMedium && $0.medium == .video }.map(\.id))
    }
    /// Whether anything besides the blocked scenes is left to send: typed edits, pictures or other scenes.
    func hasWork(excluding blocked: Set<String>) -> Bool {
        !draftText.isEmpty || !images.isEmpty || shots.contains { !blocked.contains($0.id) }
    }
    func instruction(excluding blocked: Set<String>) -> String {
        let text = (shots.filter { !blocked.contains($0.id) }.map(\.instruction) + [draftText]).filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty && !images.isEmpty ? "Refine the video using the attached image references." : text
    }
    func references(excluding blocked: Set<String>) -> [RefinementReference] {
        shots.filter { !blocked.contains($0.id) }.flatMap { item in item.images.compactMap { RefinementReference($0, shot: item.scene) } }
            + images.compactMap { RefinementReference($0) }
    }
    private(set) var saved: Saved {
        didSet { onSave?(saved) }
    }
    private var pendingMessage: Message?
    var messages: [Message] {
        guard let pendingMessage else { return saved.messages }
        return saved.messages + [pendingMessage]
    }
    var activeMessageID: UUID? { pendingMessage?.id }

    /// The parts of a refinement and the share of the progress bar each one fills.
    enum Stage {
        case editing, checking, enhancing
        var span: ClosedRange<Double> {
            switch self {
            case .editing: 0...0.6
            case .checking: 0.6...0.7
            case .enhancing: 0.7...1
            }
        }
    }
    /// How far the running refinement is, from 0 to 1. Never moves backwards, even when a failed check sends the director back to editing.
    private(set) var progress = 0.0
    private var reply = AgentMessage(role: .assistant)
    /// Agents can reuse tool-call IDs in their next turn, so each turn gets its own prefix.
    private var turn = 0
    private var percents: [String: Int] = [:]
    private var conversions: [String: Double] = [:]
    private var scenes: [PreviewScene] = []
    var shots: [ShotRefinement] {
        get { saved.shots }
        set { saved.shots = newValue }
    }
    var draft: String {
        get { saved.draft }
        set { saved.draft = newValue }
    }
    var images: [AgentAttachment] {
        get { saved.images }
        set { saved.images = newValue }
    }

    init(saved: Saved? = nil) {
        self.saved = saved ?? Saved()
    }

    var canClearHistory: Bool { pendingMessage == nil && !saved.messages.isEmpty }

    func clearHistory() -> Bool {
        guard canClearHistory else { return false }
        saved.messages.removeAll()
        return true
    }

    var draftText: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSend: Bool {
        !draftText.isEmpty || !shots.isEmpty || !images.isEmpty
    }
    var instruction: String {
        let text = (shots.map(\.instruction) + [draftText])
            .filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty && !images.isEmpty ? "Refine the video using the attached image references." : text
    }
    var references: [RefinementReference] {
        shots.flatMap { item in item.images.compactMap { RefinementReference($0, shot: item.scene) } }
            + images.compactMap { RefinementReference($0) }
    }
    var liveReply: AgentMessage? {
        guard activeMessageID != nil, !reply.blocks.isEmpty else { return nil }
        var message = reply
        message.blocks = readableBlocks
        return message
    }
    var isRunningTool: Bool { reply.toolCalls.contains { !$0.isComplete } }
    func queue(_ item: ShotRefinement) {
        if let index = shots.firstIndex(where: { $0.id == item.id }) { shots[index] = item }
        else { shots.append(item) }
    }
    func removeShot(id: String) {
        shots.removeAll { $0.id == id }
    }
    func beginRefinement(scenes: [PreviewScene] = [], holding blocked: Set<String> = []) {
        held = blocked
        pendingMessage = Message(id: UUID(), role: .user, text: draftText, context: "User: " + instruction(excluding: blocked),
                                 shots: shots.filter { !blocked.contains($0.id) }, attachments: references(excluding: blocked).map(\.image))
        self.scenes = scenes
        reply = AgentMessage(role: .assistant)
        turn = 0
        progress = 0
        percents = [:]
        conversions = [:]
    }
    func beginDirectorReply() {
        turn += 1
        reply.isStreaming = true
    }
    /// Adds the director's text and tool calls to the reply in the order they happen.
    func apply(_ event: AgentEvent) {
        guard activeMessageID != nil else { return }
        switch event {
        case .textDelta(let text):
            appendText(text)
        case .toolCallStarted(let id, let name):
            let id = "\(turn)-\(id)"
            guard !reply.toolCalls.contains(where: { $0.id == id }) else { return }
            reply.blocks.append(.toolCall(AgentToolCall(id: id, name: name)))
        case .toolCallInput(let id, let input):
            updateCall("\(turn)-\(id)") {
                $0.input = input.mapValues(Self.shortened)
                $0.hasCompleteInput = true
            }
        case .toolCallResult(let id, let content, let isError):
            updateCall("\(turn)-\(id)") {
                let reviewed = Self.toolName($0) == VideoWorkspace.reviewToolName && !isError
                $0.result = reviewed ? "Scene screenshots rendered." : String(content.prefix(Self.textLimit))
                $0.isError = isError
                if !isError, Self.toolName($0) == "set_scene_medium", let shot = $0.input["id"]?.stringValue { conversions[shot] = 1 }
            }
            advanceEditing()
        default: break
        }
    }
    var onlyReviewed: Bool {
        let calls = reply.toolCalls
        let reviews: Set<String> = ["show_character_design", VideoWorkspace.reviewToolName]
        let reads = reviews.union(["list_files", "read_file", "read_latest_lyrics", "check_video"])
        return calls.contains { reviews.contains(Self.toolName($0)) && $0.isComplete && !$0.isError } &&
            calls.allSatisfy { reads.contains(Self.toolName($0)) }
    }

    func finishDirectorReply() {
        reply.isStreaming = false
        finishSteps()
        advance(.checking)
    }
    /// Progress of the clip that set_scene_medium is generating.
    func updateConversion(of shot: String, percent: Int) {
        guard activeMessageID != nil else { return }
        conversions[shot] = Double(percent) / 100
        advanceEditing()
    }
    /// Shows work the app does after the director's turn as a tool call. Starting another step finishes the one before it.
    func updateStep(_ key: String, name: String, percent: Int? = nil) {
        guard activeMessageID != nil else { return }
        let id = "\(turn)-step-\(key)"
        if !reply.toolCalls.contains(where: { $0.id == id }) {
            finishSteps()
            reply.blocks.append(.toolCall(AgentToolCall(id: id, name: name, hasCompleteInput: true)))
        }
        percents[id] = percent
    }
    func finishSteps(result: String = "", isError: Bool = false) {
        for call in reply.toolCalls where !call.isComplete {
            updateCall(call.id) {
                $0.result = String(result.prefix(Self.textLimit))
                $0.isError = isError
            }
        }
    }
    func advance(_ stage: Stage, _ fraction: Double = 0) {
        guard activeMessageID != nil else { return }
        let span = stage.span
        progress = max(progress, span.lowerBound + min(1, max(0, fraction)) * (span.upperBound - span.lowerBound))
    }
    /// The number of edits is unknown up front, so each finished tool call covers part of what is left.
    /// Generating clips takes most of the time when shots change medium, and reports its real progress.
    private func advanceEditing() {
        let done = Double(reply.toolCalls.count(where: \.isComplete))
        let edits = done / (done + 4)
        let converting = pendingMessage?.shots.filter(\.changesMedium) ?? []
        guard !converting.isEmpty else { return advance(.editing, edits) }
        let converted = converting.reduce(0) { $0 + (conversions[$1.id] ?? 0) } / Double(converting.count)
        advance(.editing, 0.3 * edits + 0.7 * converted)
    }
    private func appendText(_ text: String) {
        if case .text(let id, let previous)? = reply.blocks.last {
            reply.blocks[reply.blocks.count - 1] = .text(id: id, previous + text)
        } else {
            reply.blocks.append(.text(id: UUID(), text))
        }
    }
    private func updateCall(_ id: String, _ change: (inout AgentToolCall) -> Void) {
        guard let index = reply.blocks.firstIndex(where: { $0.toolCall?.id == id }), var call = reply.blocks[index].toolCall else { return }
        change(&call)
        if call.isComplete { percents[id] = nil }
        reply.blocks[index] = .toolCall(call)
    }

    /// Whole files pass through the director's tools. The chat is saved in the document, so it keeps only the start of each.
    private static let textLimit = 4_000
    private static func shortened(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text): .string(String(text.prefix(textLimit)))
        case .array(let values): .array(values.map(shortened))
        case .object(let values): .object(values.mapValues(shortened))
        default: value
        }
    }
    /// Codex can leave out the server: both mcp__server__edit_file and mcp__edit_file are edit_file.
    private static func toolName(_ call: AgentToolCall) -> String {
        call.name.hasPrefix(MCPToolName.prefix) ? call.name.components(separatedBy: MCPToolName.separator).last ?? call.name : call.name
    }
    /// Describes the workspace tools by what they do. Edit, Write and Read are the names the transcript shows with a file name and diff.
    private var readableBlocks: [AgentBlock] {
        reply.blocks.map { block in
            guard case .toolCall(var call) = block else { return block }
            let name = Self.toolName(call)
            let file = call.input["path"]?.stringValue ?? ""
            let asset = call.input["name"]?.stringValue ?? "image"
            switch name {
            case "edit_file": call.name = "Edit"; call.input["file_path"] = .string(file)
            case "write_file": call.name = "Write"; call.input["file_path"] = .string(file)
            case "read_file": call.name = "Read"; call.input["file_path"] = .string(file)
            case "list_files": call.name = "List files"
            case "delete_file": call.name = "Delete \(file)"
            case "generate_image": call.name = "Generate \(asset)"
            case "import_image": call.name = "Import \(asset)"
            case "read_latest_lyrics": call.name = "Read latest lyrics and translations"
            case "refresh_video_lyrics": call.name = "Refresh video lyrics and translations"
            case VideoWorkspace.reviewToolName: call.name = "Review scene screenshots"
            case "check_video": call.name = "Test render"
            case "set_scene_medium":
                let id = call.input["id"]?.stringValue
                let scene = scenes.first { $0.id == id }
                let title = scene.map { "“\($0.title)”" } ?? "shot"
                let medium = call.input["medium"]?.stringValue.flatMap(StoryboardMedium.init(rawValue:))
                if scene?.medium == .video, medium == .video, call.input["movement"]?.stringValue?.isEmpty == false {
                    call.name = "Regenerate \(title)"
                } else {
                    call.name = "Convert \(title)" + (medium.map { " to \($0.label.lowercased())" } ?? "")
                }
                if !call.isComplete, let id, let fraction = conversions[id] {
                    call.name += " · \(Int((fraction * 100).rounded()))%"
                }
            default: call.name = name
            }
            if let percent = percents[call.id] { call.name += " · \(percent)%" }
            return .toolCall(call)
        }
    }
    func endRefinement(reply text: String, succeeded: Bool = false) {
        guard let pendingMessage else { return }
        finishSteps(result: succeeded ? "" : text, isError: !succeeded)
        if !succeeded || !reply.blocks.contains(where: { $0.text != nil }) {
            if reply.blocks.last?.text != nil { appendText("\n\n") }
            appendText(text)
        }
        var updated = saved
        updated.messages.append(pendingMessage)
        updated.messages.append(Message(id: reply.id, role: .assistant, text: text, context: "Director: " + text,
                                        blocks: readableBlocks.map(SavedAgentBlock.init)))
        if succeeded {
            let kept = updated.shots.filter { held.contains($0.id) }
            updated.clearDraft()
            updated.shots = kept
        }
        held = []
        saved = updated
        self.pendingMessage = nil
        reply = AgentMessage(role: .assistant)
    }
}

struct PreviewDirectorChat: View {
    @Bindable var chat: PreviewRefinementChat
    @Binding var setting: AgentSetting
    let isRefining: Bool
    let cancelling: Bool
    let cancel: () -> Void
    let send: () -> Void
    var designBoard: VideoStoryboard?
    /// Whether clips start from the scene picture.
    var startsFromFrame = true
    @State private var selectedCharacter: VideoStoryboard.Character?
    @State private var clearedHistoryNotice: UUID?
    @Environment(\.agentTheme) private var theme
    @State private var focusTrigger: UUID?
    @State private var editingShotID: String?
    @State private var mediaModelPresentation = MediaModelMenuPresentation()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Director").font(.headline)
                Spacer()
                CharacterDesignChatMenu(cast: designBoard?.cast ?? []) { selectedCharacter = $0 }
                NewChatButton(title: "Clear Video Editor Chat History?",
                              message: "This clears the director conversation for this video version.",
                              canClear: !isRefining && chat.canClearHistory, notice: $clearedHistoryNotice) {
                    !isRefining && chat.clearHistory()
                }
            }
            .padding(.horizontal, 14)
            transcript
            VStack(alignment: .leading, spacing: 8) {
                if let notice = chat.mediaNotice {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(notice + " Choose a model below and send again.").font(.caption).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Dismiss", systemImage: "xmark") { chat.mediaNotice = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
                    }
                }
                if !chat.shots.isEmpty, !isRefining {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(chat.shots) { item in
                                Button { editingShotID = item.id } label: {
                                    Label(item.scene.title, systemImage: item.medium == .image ? "photo" : "film")
                                        .lineLimit(1)
                                        .font(.caption).padding(.horizontal, 8).padding(.vertical, 5)
                                        .background(queuedRefinementFill, in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .help(item.instruction)
                                .accessibilityHint("Edit queued refinement")
                                .popover(isPresented: Binding(get: { editingShotID == item.id }, set: {
                                    if !$0, editingShotID == item.id { editingShotID = nil }
                                })) {
                                    SceneRefinementPopover(item: item, remove: {
                                        editingShotID = nil
                                        chat.removeShot(id: item.id)
                                    }) {
                                        chat.queue($0)
                                        editingShotID = nil
                                    }
                                }
                            }
                        }
                    }
                }
                if !isRefining {
                    RefinementTextInput(placeholder: "Ask the director to refine the video…", text: $chat.draft,
                                        images: $chat.images, lines: 2...7, focusTrigger: focusTrigger) {
                        if chat.canSend { send() }
                    }
                }
                HStack {
                    DirectorModelMenu(setting: $setting) {
                        MediaModelMenu(title: "Images", requirement: chat.imageRequirement, selection: $chat.imageSelection,
                                       pin: designBoard?.imageModel, submenuPresentation: mediaModelPresentation)
                        MediaModelMenu(title: "Clips", requirement: .video(startsFromFrame: startsFromFrame), selection: $chat.videoSelection,
                                       submenuPresentation: mediaModelPresentation)
                    }
                    .disabled(isRefining)
                    .modifier(MediaModelMenuPresenter(presentation: mediaModelPresentation))
                    Spacer()
                    if isRefining {
                        Button(cancelling ? "Cancelling…" : "Stop Refinement", systemImage: "stop.circle.fill", action: cancel)
                            .labelStyle(.iconOnly).buttonStyle(.plain).font(.title2).foregroundStyle(.tint)
                            .disabled(cancelling)
                    } else {
                        Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                            .labelStyle(.iconOnly).buttonStyle(.plain).font(.title2).foregroundStyle(.tint)
                            .disabled(!chat.canSend).keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
            .padding(12).background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 14)
            .onChange(of: chat.shots) { focusTrigger = UUID() }
        }
        .padding(.vertical, 14)
        .background(theme.background)
        .overlay(alignment: .top) { ChatHistoryClearedNotice(id: $clearedHistoryNotice) }
        .onChange(of: ObjectIdentifier(chat)) { clearedHistoryNotice = nil }
        .sheet(item: $selectedCharacter) { selected in
            NavigationStack {
                if let board = designBoard, let person = board.cast.first(where: { $0.name == selected.name }) {
                    CharacterDesignPreview(file: CharacterDesignFile([person], from: board))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle("Character Design")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { selectedCharacter = nil } } }
                }
            }
            .frame(minWidth: 620, idealWidth: 900, minHeight: 440, idealHeight: 700, maxHeight: .infinity)
        }
    }

    private var transcript: some View {
        let messages = chat.messages
        let submissions = Dictionary(uniqueKeysWithValues: messages.filter { !$0.shots.isEmpty }.map { ($0.id, $0.shots) })
        var rows = messages.map { AgentTranscriptItem.message($0.content) }
        if let liveReply = chat.liveReply { rows.append(.message(liveReply)) }
        // A running tool call shows its own activity.
        if isRefining, cancelling || !chat.isRunningTool { rows.append(.accessory(.streamingIndicator)) }
        return AgentTranscriptList(items: rows, isStreaming: isRefining) { _ in
            VStack(alignment: .leading, spacing: 5) {
                AgentStreamingIndicator(isStreaming: true)
                if cancelling { Text("Cancelling…").font(.callout).foregroundStyle(theme.secondaryText) }
            }
        } rowContent: { row in
            if case .message(let message) = row.kind, message.role == .user {
                let shots = submissions[message.id] ?? []
                VStack(alignment: .trailing, spacing: 6) {
                    if !shots.isEmpty {
                        FlowLayout(alignment: .trailing, spacing: 6) {
                            ForEach(shots) { shot in
                                Label(shot.scene.title, systemImage: shot.medium == .image ? "photo" : "film")
                                    .lineLimit(1).font(.caption)
                                    .padding(.horizontal, 8).padding(.vertical, 6)
                                    .frame(maxWidth: 240, alignment: .leading)
                                    .background(queuedRefinementFill, in: Capsule())
                                    .help(shot.note.isEmpty ? shot.scene.title : shot.note)
                            }
                        }
                    }
                    RefinementProgress(chat: chat, messageID: message.id).frame(maxWidth: 160)
                    if !message.plainText.isEmpty || !message.attachments.isEmpty { AgentMessageRow(item: row) }
                }
            } else {
                CharacterDesignChatRow(item: row, cast: designBoard?.cast ?? []) { selectedCharacter = $0 }
            }
        }
        .background(theme.listBackground)
    }
}

struct NewChatButton: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let canClear: Bool
    @Binding var notice: UUID?
    let clear: () -> Bool
    @State private var confirming = false

    var body: some View {
        Button("New Chat", systemImage: "square.and.pencil") { confirming = true }
            .labelStyle(.iconOnly)
            .font(.system(size: 14, weight: .medium))
            .frame(width: 22, height: 22)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .help("New Chat")
            .disabled(!canClear)
            .alert(title, isPresented: $confirming) {
                Button("Clear History", role: .destructive) {
                    if clear() { notice = UUID() }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(message) }
    }
}

struct ChatHistoryClearedNotice: View {
    @Binding var id: UUID?

    var body: some View {
        if let id {
            Label("Chat history cleared", systemImage: "checkmark.circle.fill")
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 12)
                .allowsHitTesting(false)
                .task(id: id) {
                    try? await Task.sleep(for: .seconds(2.5))
                    if !Task.isCancelled { self.id = nil }
                }
        }
    }
}

/// Reads the chat itself so the bar moves without its transcript row changing.
private struct RefinementProgress: View {
    let chat: PreviewRefinementChat
    let messageID: UUID?

    var body: some View {
        if let messageID, chat.activeMessageID == messageID {
            ProgressView(value: chat.progress)
                .progressViewStyle(.linear)
                .controlSize(.mini)
                .animation(.easeOut(duration: 0.3), value: chat.progress)
                .accessibilityLabel("Refinement progress")
                .allowsHitTesting(false)
        }
    }
}

struct PlayerSceneCanvas<MenuItems: View>: View {
    let session: MotionVideoPreviewSession
    let scenes: [PreviewScene]
    let select: (PreviewScene?) -> Void
    @ViewBuilder let menuItems: (PreviewScene) -> MenuItems

    private var time: Double { Double(session.frame) / max(1, session.composition?.fps ?? 1) }

    var body: some View {
        ZStack {
            Color.black
            MotionVideoPreview(session: session).aspectRatio(16 / 9, contentMode: .fit)
        }
        .contentShape(Rectangle())
        .onTapGesture { select(PreviewScene.current(at: time, in: scenes)) }
        .contextMenu {
            if let scene = PreviewScene.atPlayhead(time, in: scenes) { menuItems(scene) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

struct PreviewShotStrip<MenuItems: View>: View {
    let session: MotionVideoPreviewSession
    let scenes: [PreviewScene]
    let chat: PreviewRefinementChat
    @Binding var selected: PreviewScene?
    let seek: (Double) -> Void
    @ViewBuilder let menuItems: (PreviewScene) -> MenuItems

    var body: some View {
        let time = Double(session.frame) / max(1, session.composition?.fps ?? 1)
        let currentID = PreviewScene.current(at: time, in: scenes)?.id
        let queuedIDs = Set(chat.shots.map(\.id))
        let isRefining = chat.activeMessageID != nil
        let chipShape = RoundedRectangle(cornerRadius: 7)
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(scenes) { scene in
                        let isCurrent = currentID == scene.id
                        let isQueued = queuedIDs.contains(scene.id)
                        let fill = if isQueued {
                            queuedRefinementFill
                        } else if isCurrent {
                            Color.accentColor.opacity(0.22)
                        } else {
                            Color.secondary.opacity(0.10)
                        }
                        Button {
                            if !isCurrent { seek(scene.start) }
                        } label: {
                            VStack(spacing: 4) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Label(scene.title, systemImage: scene.medium == .image ? "photo" : "film")
                                        .font(.callout.weight(.medium)).lineLimit(1)
                                    Text("\(StoryboardView.time(scene.start))–\(StoryboardView.time(scene.end))")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 9).padding(.vertical, 6)
                                .background(fill, in: chipShape)
                                .overlay {
                                    if isCurrent && isQueued {
                                        chipShape.strokeBorder(Color.accentColor, lineWidth: 1)
                                            .allowsHitTesting(false)
                                    }
                                }
                                if isQueued && isRefining { RefinementProgress(chat: chat, messageID: chat.activeMessageID) }
                            }
                        }
                        .id(scene.id)
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                        .accessibilityValue(isQueued ? Text(isRefining ? "Refining" : "Queued for refinement") : Text(""))
                        .contextMenu {
                            menuItems(scene)
                        }
                        .popover(isPresented: Binding(get: { selected?.id == scene.id }, set: { if !$0, selected?.id == scene.id { selected = nil } })) {
                            let item = chat.shots.first { $0.id == scene.id }
                            SceneRefinementPopover(item: item ?? ShotRefinement(scene: scene, medium: scene.medium), remove: item.map { item in
                                {
                                    selected = nil
                                    chat.removeShot(id: item.id)
                                }
                            }) {
                                chat.queue($0)
                                selected = nil
                            }
                        }
                    }
                }
            }
            .onChange(of: currentID, initial: true) { if selected == nil { reader.scrollTo(currentID, anchor: .center) } }
            .onChange(of: selected) { if selected == nil { reader.scrollTo(currentID, anchor: .center) } }
        }
    }
}

extension PreviewScene {
    static func atPlayhead(_ time: Double, in scenes: [PreviewScene]) -> PreviewScene? {
        scenes.last { $0.start <= time && time < $0.end }
    }

    static func current(at time: Double, in scenes: [PreviewScene]) -> PreviewScene? {
        scenes.last(where: { $0.start <= time }) ?? scenes.first
    }
}

private struct SceneRefinementPopover: View {
    @State var item: ShotRefinement
    let remove: (() -> Void)?
    let queue: (ShotRefinement) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.scene.title).font(.headline)
            Text("\(StoryboardView.time(item.scene.start))–\(StoryboardView.time(item.scene.end))").foregroundStyle(.secondary).monospacedDigit()
            Picker("Medium", selection: $item.medium) {
                ForEach(StoryboardMedium.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            RefinementTextInput(placeholder: "Changes for this shot", text: $item.note,
                                images: $item.images, lines: 2...5, onReturn: save)
            HStack {
                if let remove {
                    Button("Remove", systemImage: "trash", role: .destructive, action: remove)
                }
                Spacer()
                Button(remove == nil ? "Refine" : "Save", action: save)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16).frame(width: 310)
    }

    private func save() {
        item.note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
        queue(item)
    }
}

private struct RefinementTextInput: View {
    let placeholder: String
    @Binding var text: String
    @Binding var images: [AgentAttachment]
    let lines: ClosedRange<Int>
    var focusTrigger: UUID? = nil
    let onReturn: @MainActor () -> Void
    @State private var attachmentError: String?

    var body: some View {
        let lineCount = text.reduce(into: 1) { if $1.isNewline { $0 += 1 } }
        AgentTextInput(text: $text, isFocused: .constant(false), hasMarkedText: .constant(false),
                       focusTrigger: focusTrigger, placeholder: placeholder,
                       handlers: AgentTextInputHandlers(onReturn: { onReturn() }, onPasteImages: paste,
                                                        onAttachmentError: { attachmentError = $0.localizedDescription }))
            .frame(height: CGFloat(min(max(lineCount, lines.lowerBound), lines.upperBound)) * 18)
            .background { RefinementImagePasteShortcut().allowsHitTesting(false) }
            .accessibilityLabel(placeholder)
            .alert("Couldn’t paste image", isPresented: Binding(get: { attachmentError != nil }, set: {
                if !$0 { attachmentError = nil }
            })) {
                Button("OK") { attachmentError = nil }
            } message: {
                Text(attachmentError ?? "")
            }
        if !images.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(images) { image in
                        HStack(spacing: 5) {
                            AgentAttachmentPreview(attachment: image)
                            Button("Remove \(image.label ?? "image")", systemImage: "xmark") {
                                images.removeAll { $0.id == image.id }
                            }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                    }
                }
            }
        }
    }

    private func paste(_ attachments: [AgentAttachment]) {
        let pastedImages = attachments.filter { RefinementReference($0) != nil }
        images.append(contentsOf: pastedImages)
        if pastedImages.isEmpty { attachmentError = "Copy an image, then paste it into the refinement field." }
    }
}

/// Plain NSTextView disables the Paste menu for an image-only clipboard, even
/// though the SDK's editor handles images when its paste action is called.
private struct RefinementImagePasteShortcut: NSViewRepresentable {
    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) {}
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stopMonitoring() }

    final class MonitorView: NSView {
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if self?.pasteImage(for: event) == true { return nil }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func pasteImage(for event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v",
                  let window, event.window === window,
                  let editor = window.firstResponder as? NSTextView, let scrollView = editor.enclosingScrollView else { return false }
            let editorFrame = scrollView.convert(scrollView.bounds, to: nil)
            guard convert(bounds, to: nil).contains(CGPoint(x: editorFrame.midX, y: editorFrame.midY)),
                  NSPasteboard.general.availableType(from: [.png, .tiff, .fileURL]) != nil else { return false }
            editor.paste(nil)
            return true
        }
    }
}
