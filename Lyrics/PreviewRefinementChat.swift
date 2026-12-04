import SwiftUI

struct ShotRefinement: Identifiable, Equatable {
    let scene: PreviewScene
    var medium: StoryboardMedium
    var note = ""
    var id: String { scene.id }
    var changesMedium: Bool { medium != scene.medium }
    var instruction: String {
        let range = "\(scene.start.formatted())–\(scene.end.formatted())s"
        return ["Refine shot “\(scene.title)” (\(id), \(range))", changesMedium ? "Switch from \(scene.medium.label) to \(medium.label)." : "", note]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

@MainActor @Observable final class PreviewRefinementChat {
    struct Message: Identifiable {
        let id = UUID()
        let user: Bool
        let text: String
    }
    var messages: [Message] = []
    var shots: [ShotRefinement] = []
    var draft = ""
    var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !shots.isEmpty
    }
    var instruction: String {
        (shots.map(\.instruction) + [draft.trimmingCharacters(in: .whitespacesAndNewlines)])
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    func queue(_ item: ShotRefinement) {
        if let index = shots.firstIndex(where: { $0.id == item.id }) { shots[index] = item }
        else { shots.append(item) }
    }
}

struct PreviewDirectorChat: View {
    @Bindable var chat: PreviewRefinementChat
    @Binding var setting: AgentSetting
    let send: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Director").font(.headline)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(chat.messages) { message in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.user ? "You" : "Director").font(.caption.bold()).foregroundStyle(.secondary)
                                Text(message.text).textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).id(message.id)
                        }
                    }
                }
                .onChange(of: chat.messages.count) { reader.scrollTo(chat.messages.last?.id, anchor: .bottom) }
            }
            VStack(alignment: .leading, spacing: 8) {
                if !chat.shots.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(chat.shots) { item in
                                HStack(spacing: 5) {
                                    Image(systemName: item.medium == .image ? "photo" : "film")
                                    Text(item.scene.title).lineLimit(1)
                                    Button("Remove \(item.scene.title)", systemImage: "xmark") { chat.shots.removeAll { $0.id == item.id } }
                                        .labelStyle(.iconOnly).buttonStyle(.plain)
                                }
                                .font(.caption).padding(.horizontal, 8).padding(.vertical, 5)
                                .background(.quaternary, in: Capsule()).help(item.instruction)
                            }
                        }
                    }
                }
                TextField("Ask the director to refine the video…", text: $chat.draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(2...7).focused($focused)
                    .onSubmit { if chat.canSend { send() } }
                HStack {
                    DirectorModelMenu(setting: $setting)
                    Spacer()
                    Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                        .labelStyle(.iconOnly).buttonStyle(.plain).font(.title2).foregroundStyle(.tint)
                        .disabled(!chat.canSend).keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(12).background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: chat.shots) { focused = true }
        }
        .padding(14)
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
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(scenes) { scene in
                        Button {
                            if currentID != scene.id { seek(scene.start) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(scene.title, systemImage: scene.medium == .image ? "photo" : "film")
                                    .font(.callout.weight(.medium)).lineLimit(1)
                                Text("\(StoryboardView.time(scene.start))–\(StoryboardView.time(scene.end))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(currentID == scene.id ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.10),
                                        in: RoundedRectangle(cornerRadius: 7))
                        }
                        .id(scene.id)
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(currentID == scene.id ? .isSelected : [])
                        .contextMenu {
                            Button("Refine…", systemImage: "pencil") { selected = scene }
                        }
                        .popover(isPresented: Binding(get: { selected?.id == scene.id }, set: { if !$0, selected?.id == scene.id { selected = nil } })) {
                            SceneRefinementPopover(item: chat.shots.first { $0.id == scene.id } ?? ShotRefinement(scene: scene, medium: scene.medium)) {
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
    let queue: (ShotRefinement) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.scene.title).font(.headline)
            Text("\(StoryboardView.time(item.scene.start))–\(StoryboardView.time(item.scene.end))").foregroundStyle(.secondary).monospacedDigit()
            Picker("Medium", selection: $item.medium) {
                ForEach(StoryboardMedium.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            TextField("Changes for this shot", text: $item.note, axis: .vertical).lineLimit(2...5)
            HStack {
                Spacer()
                Button("Refine", systemImage: "text.badge.plus") {
                    item.note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
                    queue(item)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16).frame(width: 310)
    }
}
