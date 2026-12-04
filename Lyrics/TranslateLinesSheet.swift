import SwiftUI

enum LyricLineRequest: Identifiable {
    case translate(Set<UUID>)
    case analyze(Set<UUID>)

    var title: String {
        switch self {
        case .translate: "Translate Lines"
        case .analyze: "Analyze Rhyme & Rhythm"
        }
    }

    var id: String { title }

    var initialSelection: Set<UUID> {
        switch self {
        case .translate(let ids), .analyze(let ids): ids
        }
    }

    var isAnalysis: Bool {
        if case .analyze = self { return true }
        return false
    }
}

struct LyricLineSelectionSheet: View {
    let lines: [LyricLine]
    let request: LyricLineRequest
    private let eligibleIDs: Set<UUID>
    var onSubmit: (Set<UUID>, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<UUID>
    @State private var instruction = ""

    init(lines: [LyricLine], request: LyricLineRequest, onSubmit: @escaping (Set<UUID>, String) -> Void) {
        self.lines = lines
        self.request = request
        self.onSubmit = onSubmit
        eligibleIDs = Set(lines.filter {
            !$0.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map(\.id))
        _picked = State(initialValue: request.initialSelection.intersection(eligibleIDs))
    }

    private var hasTranslations: Bool { lines.contains { picked.contains($0.id) && !$0.translated.isEmpty } }

    var body: some View {
        NavigationStack {
            Form {
                if !request.isAnalysis { translationInstructions }
                Section {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        Toggle(isOn: Binding(get: { picked.contains(line.id) },
                                             set: { if $0 { picked.insert(line.id) } else { picked.remove(line.id) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(index + 1)  \(line.original)").lineLimit(1)
                                if request.isAnalysis {
                                    if let tag = line.tag {
                                        Text(tag).font(.caption).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text(line.translated.isEmpty ? "Not translated" : line.translated)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .disabled(!eligibleIDs.contains(line.id))
                    }
                } header: {
                    HStack {
                        Text("Lines · \(picked.count) selected")
                        Spacer()
                        Button("Select All") { picked = eligibleIDs }.buttonStyle(.link)
                        if !request.isAnalysis {
                            Button("Untranslated") { picked = eligibleIDs.intersection(lines.filter { $0.translated.isEmpty }.map(\.id)) }
                                .buttonStyle(.link)
                        }
                        Button("None") { picked = [] }.buttonStyle(.link)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(request.title)
            .navigationSubtitle(request.isAnalysis ? "Estimate meter and find rhymes in the original lyrics" :
                                    (hasTranslations ? "Current translations are saved in Versions first" : ""))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    let verb = request.isAnalysis ? "Analyze" : "Translate"
                    Button(picked.count == 1 ? "\(verb) Line" : "\(verb) \(picked.count) Lines") {
                        onSubmit(picked, instruction)
                        dismiss()
                    }
                    .disabled(picked.isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(minWidth: 620, idealWidth: 720, maxWidth: .infinity, minHeight: 600, idealHeight: 720, maxHeight: .infinity)
    }

    private var translationInstructions: some View {
        Section {
            TextEditor(text: $instruction)
                .font(.body)
                .frame(minHeight: 90)
                .overlay(alignment: .topLeading) {
                    if instruction.isEmpty {
                        Text("Optional, e.g. “Keep the rhyme on -ang”, “Make it more casual”, or a suggested wording")
                            .foregroundStyle(.tertiary).padding(.top, 1).padding(.leading, 5).allowsHitTesting(false)
                    }
                }
        } header: {
            Text("Instructions")
        } footer: {
            Text("Applied to every selected line on top of the song’s direction and each line’s feedback.")
        }
    }
}
