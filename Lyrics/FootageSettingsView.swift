import SwiftUI

/// Settings → Video: the default video generator, the active lip-sync model and the active upscaler.
/// Downloading and deleting their files happens in Settings → Models.
struct FootageSettingsView: View {
    @AppStorage(FootageModel.preference) private var upscaler = FootageModel.general
    @State private var lipSync = LipSyncModelStore.shared
    @State private var library = LocalModelLibrary.shared
    @State private var choices = MediaChoices.shared
    @State private var flowcy = FlowcyClient.shared
    @State private var upscalerInstalled: Set<FootageModel> = []

    private var videoDefault: Binding<VideoChoice?> {
        Binding(get: { choices.systemVideo }, set: { choices.setSystemVideo($0) })
    }

    var body: some View {
        Form {
            Section {
                Picker("Generate video with", selection: videoDefault) {
                    Text("Choose a model").tag(nil as VideoChoice?)
                    let flowcyModels = flowcy.models(for: .video)
                    if case .flowcy(let id)? = choices.systemVideo, !flowcyModels.contains(where: { $0.id == id }) {
                        Text("Flowcy · \(id)").tag(Optional(VideoChoice.flowcy(id)))
                    }
                    ForEach(flowcyModels) { Text("Flowcy · \($0.name)").tag(Optional(VideoChoice.flowcy($0.id))) }
                    let local = library.records.filter { record in
                        record.group == .video &&
                            (record.ref.externalMLXPackage?.supportsStudioVideo != false || choices.systemVideo == .local(record.ref))
                    }
                    if !local.isEmpty { Divider() }
                    ForEach(local) { record in
                        Text(record.installed ? "\(record.title) · On this Mac" : "\(record.title) (Not downloaded)").tag(Optional(VideoChoice.local(record.ref)))
                    }
                }
                if case .local(let ref)? = choices.systemVideo, let record = library.record(ref) {
                    if record.ref.externalMLXPackage != nil {
                        LabeledContent("Status") {
                            if let problem = library.externalVideoProblem(record, inputs: []) {
                                Text(problem).foregroundStyle(.orange)
                            } else {
                                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            }
                        }
                    } else {
                        LocalReadinessSummary(record: record)
                    }
                    if record.ref.externalMLXPackage?.supportsStudioVideo != false, !record.acceptsVideoStartFrame {
                        Label("Text to video only: storyboard clips that start from their picture need another model.", systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Video generation")
            } footer: {
                Text("Generation screens show this model as System Settings in the menu beside Generate.")
            }
            Section {
                Picker("Lip sync model", selection: Binding(get: { lipSync.selected }, set: { lipSync.select($0) })) {
                    ForEach(LipSyncModel.allCases) { model in
                        Text(lipSync.isInstalled(model) ? model.title : "\(model.title) (\(lipSync.status(for: model)))").tag(model)
                            .disabled(!lipSync.isInstalled(model))
                    }
                }
                LabeledContent("Status", value: lipSync.status(for: lipSync.selected))
            } header: {
                Text("Lip sync")
            } footer: {
                Text("To sync a scene to your vocals, right-click it in the storyboard and choose Lip Sync.")
            }
            Section {
                Picker("Upscaling model", selection: $upscaler) {
                    ForEach(FootageModel.allCases) { model in
                        Text(model == .original || upscalerInstalled.contains(model) ? model.title : "\(model.title) (Downloads when first used)").tag(model)
                    }
                }
            } header: {
                Text("4K footage")
            } footer: {
                Text("The next lyric video preview or export downloads the selected model if needed. Enhanced stills and clips are cached on this Mac.")
            }
            Section {
                OpenSettingsTabButton(title: "Manage Models…", tab: AppSettingsView.modelsTab, systemImage: "square.stack.3d.down.right")
            } footer: {
                Text("Download, check and delete video, lip sync and upscaling models in Models.")
            }
        }
        .formStyle(.grouped)
        .onAppear { lipSync.refresh(); library.refresh() }
        .task {
            upscalerInstalled = await Task.detached { Set(FootageModel.allCases.filter(\.isInstalled)) }.value
            if flowcy.hasSession { try? await flowcy.refreshCatalog() }
        }
    }
}

extension FootageModel {
    /// The weights are on this Mac and match their published digest.
    nonisolated var isInstalled: Bool {
        guard self != .original else { return false }
        let file = FootageModel.directory.appending(path: digest + ".safetensors")
        return (try? Data(contentsOf: file)).map(footageDigest) == digest
    }
    /// The weights file is on this Mac (the digest is checked when it is used).
    nonisolated var hasWeights: Bool {
        self != .original && FileManager.default.fileExists(atPath: FootageModel.directory.appending(path: digest + ".safetensors").path)
    }
    nonisolated var downloadBytes: Int64 { self == .animation ? 2_480_000 : 4_880_000 }
    nonisolated var repository: String { "D3rPapst/realesrgan-srvgg-gufo" }
    nonisolated var revision: String { "6eb6028e2cebbc591c675cc9baaedf45d3b01b2b" }
}

struct LipSyncModelSettingsLink: View {
    let models: LipSyncModelStore
    let manage: () -> Void

    var body: some View {
        LabeledContent {
            Button("Manage Models…", action: manage)
        } label: {
            Text(models.selected.title)
            Text(models.status(for: models.selected))
        }
    }
}

struct LipSyncModelSettings: View {
    let models: LipSyncModelStore
    @Environment(\.dismiss) private var dismiss
    @State private var removal: LipSyncModel?
    @State private var feedback: String?
    @State private var error: String?

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Video lip sync") {
                    ForEach(LipSyncModel.allCases) { model in
                        HStack {
                            NavigationLink(value: model) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(model.title)
                                    Text(models.isInstalled(model) ? models.status(for: model) : size(models.remainingBytes(for: model)) + " to download")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if !models.isInstalled(model) {
                                Button("Get") {
                                    AppNotifications.prepare()
                                    models.download(model)
                                }
                                .accessibilityLabel("Get " + model.title)
                            } else if models.selected == model {
                                Label("Selected", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                LabeledContent("Space used on this Mac", value: size(models.diskBytes))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Lip Sync Models")
            .navigationDestination(for: LipSyncModel.self) { model in
                Form {
                    Section {
                        LabeledContent("Status", value: models.status(for: model))
                        if models.isInstalled(model) {
                            Button(models.selected == model ? "Selected for Video Lip Sync" : "Use for Video Lip Sync") {
                                models.select(model)
                                feedback = model.title + " selected"
                            }
                            .disabled(models.selected == model)
                        } else {
                            Button("Download " + model.title + " (" + size(models.remainingBytes(for: model)) + ")") {
                                AppNotifications.prepare()
                                models.download(model)
                            }
                        }
                    } footer: {
                        Text(model == .museTalk15 ? "MuseTalk’s recommended version for face detail and lip timing." : "The original MuseTalk release offers a second set of mouth shapes for the same performance.")
                        Link("Compare the developer’s examples", destination: URL(string: "https://github.com/TMElyralab/MuseTalk#cases")!)
                    }
                    Section {
                        ForEach(model.files, id: \.self) { file in
                            LabeledContent(file.title, value: models.verifiedFiles.contains(file) ? "Installed" : size(file.bytes))
                        }
                    } header: { Text("Model files") } footer: {
                        Text("Both versions share the face decoder and Whisper audio files. Each file downloads once.")
                    }
                    if models.hasDownload(for: model) {
                        Button("Remove Download…", role: .destructive) { removal = model }
                            .disabled(!models.canRemove(model))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(model.title)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .frame(minHeight: 480, maxHeight: .infinity)
        .disabled(models.downloading != nil || feedback != nil)
        .onAppear {
            models.refresh()
            if case .failed(let message) = models.phase { error = message }
        }
        .overlay {
            if let model = models.downloading {
                VStack(spacing: 12) {
                    Text(model.title).font(.headline)
                    switch models.phase {
                    case .downloading(let file, let received, let total):
                        Text(file)
                        let fraction = Double(received) / Double(max(1, total))
                        ProgressView(value: fraction)
                        Text("\(fraction.formatted(.percent.precision(.fractionLength(0)))) · \(size(received)) of \(size(total))")
                            .monospacedDigit()
                    case .preparing(let step): ProgressView(step)
                    default: EmptyView()
                    }
                    HStack {
                        Button("Cancel Download") { models.cancelDownload() }
                        Button("Continue in Background") { dismiss() }
                    }
                }
                .frame(width: 280).padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if let feedback {
                Label(feedback, systemImage: "checkmark.circle")
                    .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .task(id: feedback) {
                        try? await Task.sleep(for: .seconds(1.2))
                        if !Task.isCancelled { self.feedback = nil }
                    }
            }
        }
        .confirmationDialog("Remove " + (removal?.title ?? "model") + "?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { model in
            Button("Remove Download", role: .destructive) {
                do { try models.remove(model); feedback = model.title + " removed" }
                catch { self.error = error.localizedDescription }
            }
        } message: { _ in Text("Files used by another downloaded model are kept. You can install this model again.") }
        .onChange(of: models.downloading) { previous, current in
            if let previous, current == nil, models.isInstalled(previous) { feedback = previous.title + " installed" }
        }
        .onChange(of: models.phase) { _, phase in
            if case .failed(let message) = phase { error = message }
        }
        .alert("Lip Sync Models", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }
}


/// Downloads the two predefined Real-ESRGAN weight sets.
struct UpscalingCatalogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var installed: Set<FootageModel>?
    @State private var downloading: FootageModel?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Video upscaling") {
                    ForEach(FootageModel.allCases.filter { $0 != .original }) { model in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.title)
                                Text(LocalModelLibrary.size(model.downloadBytes)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let installed {
                                if installed.contains(model) {
                                    Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                                } else {
                                    Button("Get") { install(model) }.accessibilityLabel("Get " + model.title)
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Upscaling Models")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .frame(width: 500, height: 480)
        .task { installed = await Task.detached { Set(FootageModel.allCases.filter(\.isInstalled)) }.value }
        .disabled(downloading != nil)
        .interactiveDismissDisabled(downloading != nil)
        .overlay {
            if let downloading {
                ProgressView("Downloading " + downloading.title + "…")
                    .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .alert("Download Failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") {}
        } message: { Text(failure ?? "") }
    }

    private func install(_ model: FootageModel) {
        guard downloading == nil else { return }
        downloading = model
        Task {
            defer { downloading = nil }
            do {
                _ = try await model.weights(in: FootageModel.directory)
                installed?.insert(model)
            } catch { failure = error.localizedDescription }
        }
    }
}
