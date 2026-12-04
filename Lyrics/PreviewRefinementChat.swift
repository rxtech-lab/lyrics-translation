import AgentChatUI
import AppKit
import RxAgentSDK
import SwiftUI
import UniformTypeIdentifiers

private let queuedRefinementFill = Color.purple.opacity(0.24)

struct ShotRefinement: Identifiable, Equatable {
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
    struct Message {
        let content: AgentMessage
        let context: String
        var shots: [ShotRefinement] = []
    }
    private(set) var messages: [Message] = []
    private(set) var activeMessageID: UUID?
    private var replyID = UUID()
    private var replyText = ""
    private var isReplyStreaming = false
    var shots: [ShotRefinement] = []
    var draft = ""
    var images: [AgentAttachment] = []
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
        guard activeMessageID != nil, !replyText.isEmpty else { return nil }
        return AgentMessage(id: replyID, role: .assistant, blocks: [.text(id: replyID, replyText)], isStreaming: isReplyStreaming)
    }
    func queue(_ item: ShotRefinement) {
        if let index = shots.firstIndex(where: { $0.id == item.id }) { shots[index] = item }
        else { shots.append(item) }
    }
    func removeShot(id: String) {
        shots.removeAll { $0.id == id }
    }
    func beginRefinement() {
        var content = AgentMessage.text(draftText, role: .user)
        content.attachments = references.map(\.image)
        messages.append(.init(content: content, context: "User: " + instruction, shots: shots))
        activeMessageID = content.id
        replyID = UUID()
        replyText = ""
    }
    func beginDirectorReply() {
        replyText = ""
        isReplyStreaming = true
    }
    func appendDirectorReply(_ text: String) {
        replyText += text
    }
    func finishDirectorReply() {
        isReplyStreaming = false
    }
    func endRefinement(reply: String, succeeded: Bool = false) {
        guard activeMessageID != nil else { return }
        let content = AgentMessage(id: replyID, role: .assistant, blocks: [.text(id: replyID, reply)])
        messages.append(.init(content: content, context: "Director: " + reply))
        activeMessageID = nil
        replyText = ""
        isReplyStreaming = false
        if succeeded { clearDraft() }
    }
    func clearDraft() {
        shots = []
        draft = ""
        images = []
    }
}

struct PreviewDirectorChat: View {
    @Bindable var chat: PreviewRefinementChat
    @Binding var setting: AgentSetting
    let status: String?
    let activity: String
    let cancelling: Bool
    let cancel: () -> Void
    let send: () -> Void
    @Environment(\.agentTheme) private var theme
    @State private var focusTrigger: UUID?
    @State private var editingShotID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Director").font(.headline)
                .padding(.horizontal, 14)
            transcript
            VStack(alignment: .leading, spacing: 8) {
                if !chat.shots.isEmpty, status == nil {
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
                if status == nil {
                    RefinementTextInput(placeholder: "Ask the director to refine the video…", text: $chat.draft,
                                        images: $chat.images, lines: 2...7, focusTrigger: focusTrigger) {
                        if chat.canSend { send() }
                    }
                }
                HStack {
                    DirectorModelMenu(setting: $setting).disabled(status != nil)
                    Spacer()
                    if status != nil {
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
    }

    private var transcript: some View {
        let messages = chat.messages
        let submissions = Dictionary(uniqueKeysWithValues: messages.filter { !$0.shots.isEmpty }.map { ($0.content.id, $0.shots) })
        let activeMessageID = chat.activeMessageID
        var rows = messages.map { AgentTranscriptItem.message($0.content) }
        if let liveReply = chat.liveReply { rows.append(.message(liveReply)) }
        if status != nil { rows.append(.accessory(.streamingIndicator)) }
        return AgentTranscriptList(items: rows, isStreaming: status != nil) { _ in
            if let status {
                VStack(alignment: .leading, spacing: 5) {
                    AgentStreamingIndicator(isStreaming: true)
                    Text(status).font(.callout).foregroundStyle(theme.secondaryText)
                    if !activity.isEmpty, activity != status {
                        Text(activity).font(.caption).foregroundStyle(theme.secondaryText)
                    }
                }
            }
        } rowContent: { row in
            if case .message(let message) = row.kind, let shots = submissions[message.id] {
                VStack(alignment: .trailing, spacing: 6) {
                    FlowLayout(alignment: .trailing, spacing: 6) {
                        ForEach(shots) { shot in
                            Label(shot.scene.title, systemImage: shot.medium == .image ? "photo" : "film")
                                .lineLimit(1).font(.caption)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .frame(maxWidth: 240, alignment: .leading)
                                .background(queuedRefinementFill, in: Capsule())
                                .overlay(alignment: .bottom) {
                                    if activeMessageID == message.id { RefinementChipProgress() }
                                }
                                .help(shot.note.isEmpty ? shot.scene.title : shot.note)
                        }
                    }
                    if !message.plainText.isEmpty || !message.attachments.isEmpty { AgentMessageRow(item: row) }
                }
            } else {
                AgentMessageRow(item: row)
            }
        }
        .background(theme.listBackground)
    }
}

private struct RefinementChipProgress: View {
    var body: some View {
        ProgressView()
            .progressViewStyle(.linear)
            .controlSize(.mini)
            .frame(height: 4)
            .background(.primary.opacity(0.14), in: Capsule())
            .padding(.horizontal, 7)
            .accessibilityLabel("Refining shot")
            .allowsHitTesting(false)
    }
}

struct PreviewShotStrip: View {
    let session: MotionVideoPreviewSession
    let scenes: [PreviewScene]
    let chat: PreviewRefinementChat
    @Binding var selected: PreviewScene?
    let seek: (Double) -> Void

    static func current(at time: Double, in scenes: [PreviewScene]) -> PreviewScene? {
        scenes.last(where: { $0.start <= time }) ?? scenes.first
    }
    var body: some View {
        let time = Double(session.frame) / max(1, session.composition?.fps ?? 1)
        let currentID = Self.current(at: time, in: scenes)?.id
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
                            .overlay(alignment: .bottom) {
                                if isQueued && isRefining { RefinementChipProgress() }
                            }
                        }
                        .id(scene.id)
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                        .accessibilityValue(isQueued ? Text(isRefining ? "Refining" : "Queued for refinement") : Text(""))
                        .contextMenu {
                            Button("Refine…", systemImage: "pencil") { selected = scene }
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
