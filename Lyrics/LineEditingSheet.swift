import SwiftUI

struct LineEditRequest: Identifiable {
    enum Action: String, CaseIterable {
        case before = "Insert Line Before"
        case after = "Insert Line After"
        case speaker = "Set Speaker"

        var symbol: String {
            switch self {
            case .before: "arrow.up.to.line"
            case .after: "arrow.down.to.line"
            case .speaker: "person"
            }
        }
    }

    let id = UUID()
    let lineID: UUID
    let action: Action
}

struct LineEditActions: View {
    let lineID: UUID
    let present: (LineEditRequest) -> Void

    var body: some View {
        ForEach(LineEditRequest.Action.allCases, id: \.self) { action in
            Button(action.rawValue + "…", systemImage: action.symbol) {
                present(LineEditRequest(lineID: lineID, action: action))
            }
        }
    }
}

struct LineEditingSheet: View {
    @Binding var song: Song
    let request: LineEditRequest
    let didInsert: (UUID) -> Void
    let report: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var original = ""
    @State private var translation = ""
    @State private var speaker: String?
    @State private var managing = false
    @FocusState private var focusOriginal: Bool

    init(song: Binding<Song>, request: LineEditRequest, didInsert: @escaping (UUID) -> Void, report: @escaping (String) -> Void) {
        _song = song
        self.request = request
        self.didInsert = didInsert
        self.report = report
        _speaker = State(initialValue: song.wrappedValue.lines.first { $0.id == request.lineID }?.speaker)
    }

    private var isInsertion: Bool { request.action != .speaker }
    private var source: String { original.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if let index = song.lines.firstIndex(where: { $0.id == request.lineID }) {
                    Section("Line \(index + 1)") { Text(song.lines[index].original) }
                    if isInsertion {
                        Section("New line") {
                            TextField("Original lyric", text: $original).focused($focusOriginal)
                            TextField("Translation (optional)", text: $translation)
                        }
                    }
                    Section {
                        Picker("Speaker", selection: $speaker) {
                            Text("No Speaker").tag(nil as String?)
                            ForEach(song.speakers, id: \.self) { Text($0).tag(Optional($0)) }
                        }
                        Button("Manage Speakers…", systemImage: "person.2") { managing = true }
                    }
                } else {
                    Text("This line was removed.")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationTitle(request.action.rawValue)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isInsertion ? "Insert" : "Save", action: save)
                        .disabled((isInsertion && source.isEmpty) || !song.lines.contains { $0.id == request.lineID })
                }
            }
        }
        .frame(minWidth: 430, idealWidth: 480, minHeight: 350, idealHeight: 390)
        .onAppear { focusOriginal = isInsertion }
        .sheet(isPresented: $managing) {
            SpeakerListSheet(song: $song) { old, new in
                if old == nil || speaker == old { speaker = new }
            }
        }
        .onChange(of: song.speakers) {
            if let speaker, !song.speakers.contains(speaker) { self.speaker = nil }
        }
    }

    private func save() {
        if isInsertion {
            guard let id = song.insertLine(source, translation: translation.trimmingCharacters(in: .whitespacesAndNewlines),
                                           speaker: speaker, relativeTo: request.lineID, after: request.action == .after) else { return }
            didInsert(id)
            report("Line inserted")
        } else {
            guard song.assignSpeaker(speaker, to: request.lineID) else { return }
            report("Line speaker updated")
        }
        dismiss()
    }
}

private struct SpeakerListSheet: View {
    @Binding var song: Song
    let changed: (String?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editor: NameRequest?
    @State private var removing: String?
    @State private var status: String?

    struct NameRequest: Identifiable { let id = UUID(); let old: String? }

    var body: some View {
        NavigationStack {
            List(song.speakers, id: \.self) { name in
                HStack {
                    Text(name)
                    Spacer()
                    Button("Rename \(name)", systemImage: "pencil") { editor = NameRequest(old: name) }
                    Button("Remove \(name)", systemImage: "trash", role: .destructive) { removing = name }
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .overlay {
                if song.speakers.isEmpty {
                    ContentUnavailableView("No speakers yet", systemImage: "person.2", description: Text("Add a speaker to use on lyric lines."))
                }
            }
            .overlay(alignment: .bottom) { StatusOverlay(status: $status).padding() }
            .navigationTitle("Speakers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Speaker", systemImage: "plus") { editor = NameRequest(old: nil) }
                }
            }
        }
        .frame(minWidth: 390, idealWidth: 440, minHeight: 340, idealHeight: 420)
        .sheet(item: $editor) { request in
            SpeakerNameSheet(song: $song, old: request.old) { name in
                changed(request.old, name)
                status = request.old == nil ? "Speaker added" : "Speaker renamed"
            }
        }
        .alert("Remove “\(removing ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { name in
            Button("Remove Speaker", role: .destructive) {
                if song.replaceSpeaker(name, with: nil) { changed(name, nil); status = "Speaker removed" }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Lines assigned to this speaker will have no speaker.") }
    }
}

private struct SpeakerNameSheet: View {
    @Binding var song: Song
    let old: String?
    let saved: (String) -> Void
    @State private var name: String
    @Environment(\.dismiss) private var dismiss

    init(song: Binding<Song>, old: String?, saved: @escaping (String) -> Void) {
        _song = song
        self.old = old
        self.saved = saved
        _name = State(initialValue: old ?? "")
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Speaker name", text: $name)
                if !trimmed.isEmpty, trimmed != old, !song.canNameSpeaker(trimmed, replacing: old) {
                    Text("A speaker with this name already exists.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationTitle(old == nil ? "Add Speaker" : "Rename Speaker")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(old == nil ? "Add" : "Save") {
                        let success = old.map { song.replaceSpeaker($0, with: trimmed) } ?? song.addSpeaker(trimmed)
                        if success { saved(trimmed); dismiss() }
                    }
                    .disabled(!song.canNameSpeaker(trimmed, replacing: old))
                }
            }
        }
        .frame(minWidth: 360, minHeight: 190)
    }
}
