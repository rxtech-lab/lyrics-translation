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
    let targetLanguage: String
    private let eligibleIDs: Set<UUID>
    private let usableTimingIDs: Set<UUID>
    var onSubmit: (Set<UUID>, String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<UUID>
    @State private var instruction = ""
    @State private var loadingFlowcy = false
    @State private var flowcyError: String?
    private let flowcy = FlowcyClient.shared
    @AppStorage("flowcy.useForSelectedLyrics") private var useFlowcy = false
    @AppStorage("flowcy.model.translation") private var flowcyModel = ""

    init(lines: [LyricLine], request: LyricLineRequest, targetLanguage: String = "", onSubmit: @escaping (Set<UUID>, String, Bool) -> Void) {
        self.lines = lines
        self.request = request
        self.targetLanguage = targetLanguage
        self.onSubmit = onSubmit
        let eligible = Set(lines.filter {
            !$0.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map(\.id))
        eligibleIDs = eligible
        usableTimingIDs = TimingRhythmAnalyzer.selectionSummary(for: eligible, in: lines, targetLanguage: targetLanguage).usableLineIDs
        _picked = State(initialValue: request.initialSelection.intersection(eligible))
    }

    private var selectedTimedCount: Int {
        picked.intersection(usableTimingIDs).count
    }

    private var hasTranslations: Bool { lines.contains { picked.contains($0.id) && !$0.translated.isEmpty } }

    private var needsFlowcySetup: Bool {
        !request.isAnalysis && useFlowcy && (loadingFlowcy || flowcyModel.isEmpty || !flowcy.hasSession
            || flowcyError != nil || (flowcy.catalogLoaded && flowcy.cachedModel(.translation) == nil))
    }

    var body: some View {
        NavigationStack {
            Form {
                if !request.isAnalysis {
                    Section("Translation") {
                        Picker("Provider", selection: $useFlowcy) {
                            Text("Translation Team").tag(false)
                            Text("Flowcy").tag(true)
                        }
                        if useFlowcy {
                            LabeledContent("Model", value: flowcyModel.isEmpty ? "Choose in Settings" : flowcyModel)
                            if let flowcyError {
                                Text(flowcyError).foregroundStyle(.secondary)
                                Button("Retry Connection") { Task { await checkFlowcy() } }
                            } else if !flowcy.hasSession {
                                Text("Connect your Flowcy account in Settings.").foregroundStyle(.secondary)
                            } else if !flowcyModel.isEmpty && flowcy.catalogLoaded && flowcy.cachedModel(.translation) == nil {
                                Text("Choose a replacement translation model in Settings.").foregroundStyle(.orange)
                            }
                            OpenFlowcySettingsButton()
                        }
                    }
                    translationInstructions
                }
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
                                    HStack(spacing: 6) {
                                        Text(line.translated.isEmpty ? "Not translated" : line.translated)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        if usableTimingIDs.contains(line.id) {
                                            Label("Timed", systemImage: "waveform")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.tint)
                                        }
                                    }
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
                } footer: {
                    if !request.isAnalysis, !picked.isEmpty {
                        Label(
                            "\(selectedTimedCount) of \(picked.count) selected \(picked.count == 1 ? "line" : "lines") can use original word timing.",
                            systemImage: "waveform"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                        onSubmit(picked, instruction, useFlowcy)
                        dismiss()
                    }
                    .disabled(picked.isEmpty || needsFlowcySetup)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .task(id: useFlowcy) { if !request.isAnalysis && useFlowcy { await checkFlowcy() } }
        .frame(minWidth: 620, idealWidth: 720, maxWidth: .infinity, minHeight: 600, idealHeight: 720, maxHeight: .infinity)
    }

    private func checkFlowcy() async {
        flowcyError = nil
        guard flowcy.hasSession else { return }
        loadingFlowcy = true
        defer { loadingFlowcy = false }
        do { try await flowcy.refreshCatalog() }
        catch { if !Task.isCancelled { flowcyError = error.localizedDescription } }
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
