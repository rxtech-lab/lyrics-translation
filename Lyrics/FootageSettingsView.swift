import SwiftUI

struct FootageSettingsView: View {
    @AppStorage(FootageModel.preference) private var model = FootageModel.general
    @State private var downloading = false
    @State private var installed = false
    @State private var error: String?
    @State private var lipSync = LipSyncModelStore.shared
    @State private var managingLipSync = false

    var body: some View {
        Form {
            Section {
                Picker("Upscaling model", selection: $model) {
                    ForEach(FootageModel.allCases) { Text($0.title).tag($0) }
                }
                if model != .original {
                    LabeledContent("Model download", value: model == .animation ? "2.5 MB" : "4.9 MB")
                    Button(installed ? "Model downloaded" : "Download model") {
                        let selected = model
                        AppNotifications.prepare()
                        downloading = true
                        Task {
                            defer { downloading = false }
                            do {
                                _ = try await selected.weights(in: FootageModel.directory)
                                installed = true
                                AppNotifications.post(title: "Upscaling model downloaded", body: selected.title)
                            } catch {
                                self.error = error.localizedDescription
                                if !Task.isCancelled, !(error is CancellationError) {
                                    AppNotifications.post(title: "Upscaling model download failed", body: selected.title)
                                }
                            }
                        }
                    }
                    .disabled(installed)
                }
            } header: {
                Text("4K footage")
            } footer: {
                Text("The next lyric video preview or export downloads the selected model if needed. Enhanced stills and clips are cached on this Mac. The first preview of a long clip can take several minutes.")
            }
            Section {
                LipSyncModelSettingsLink(models: lipSync) { managingLipSync = true }
            } header: {
                Text("Lip sync")
            } footer: {
                Text("MuseTalk 1.5 re-syncs the mouth in a video scene to the vocals of your local copy of the song. Right-click a video scene in the storyboard and choose Lip Sync. It runs on this Mac.")
            }
        }
        .formStyle(.grouped)
        .disabled(downloading)
        .task(id: model) {
            guard model != .original else { installed = false; return }
            let selected = model
            let isInstalled = await Task.detached {
                let file = FootageModel.directory.appending(path: selected.digest + ".safetensors")
                return (try? Data(contentsOf: file)).map(footageDigest) == selected.digest
            }.value
            if !Task.isCancelled, model == selected { installed = isInstalled }
        }
        .overlay {
            if downloading {
                ProgressView("Downloading model…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear { lipSync.refresh() }
        .sheet(isPresented: $managingLipSync) { LipSyncModelSettings(models: lipSync) }
        .alert("Model download failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}

struct LipSyncModelSettingsLink: View {
    let models: LipSyncModelStore
    let manage: () -> Void

    var body: some View {
        LabeledContent {
            Button("Manage Models…", action: manage)
        } label: {
            Text("MuseTalk 1.5")
            Text(models.status)
        }
    }
}

struct LipSyncModelSettings: View {
    let models: LipSyncModelStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemoval = false
    @State private var error: String?
    @State private var removed = false

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("MuseTalk 1.5") {
                    LabeledContent("Status", value: models.status)
                    LabeledContent("Full download", value: size(LipSyncModelFile.downloadBytes))
                    LabeledContent("Space used on this Mac", value: size(models.diskBytes))
                }
                Section {
                    ForEach(LipSyncModelFile.allCases, id: \.self) { file in
                        LabeledContent(file.title, value: size(file.bytes))
                    }
                } header: {
                    Text("Download sizes")
                } footer: {
                    Text("Lyric Studio downloads these files on demand and converts MuseTalk to half precision. The installed models use about 2.19 GB.")
                }
                if !models.isReady {
                    Button("Download Models") {
                        AppNotifications.prepare()
                        models.download()
                    }
                }
                if models.diskBytes > 0 {
                    Button("Remove Downloaded Models…", role: .destructive) { confirmRemoval = true }
                        .disabled(models.activeRuns > 0)
                }
            }
            .formStyle(.grouped)
            .disabled(models.isBusy || removed)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Lip Sync Models")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(width: 500)
        .frame(minHeight: 480, maxHeight: .infinity)
        .onAppear { models.refresh() }
        .overlay {
            if models.isBusy || removed {
                VStack(spacing: 12) {
                    switch models.phase {
                    case .downloading(let file, let received):
                        let fraction = Double(received) / Double(LipSyncModelFile.downloadBytes)
                        Text(file).font(.headline)
                        ProgressView(value: fraction)
                        Text("\(fraction.formatted(.percent.precision(.fractionLength(0)))) · \(size(received)) of \(size(LipSyncModelFile.downloadBytes))")
                            .monospacedDigit()
                        Button("Cancel Download") { models.cancelDownload() }
                    case .preparing(let step):
                        ProgressView(step)
                    default:
                        if removed {
                            Label("Models removed", systemImage: "checkmark.circle")
                            Button("Done") { removed = false }
                        }
                    }
                }
                .frame(width: 280).padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .confirmationDialog("Remove downloaded lip sync models?", isPresented: $confirmRemoval) {
            Button("Remove Models", role: .destructive) {
                do { try models.remove(); removed = true } catch { self.error = error.localizedDescription }
            }
        } message: { Text("You can download them again. Your storyboard clips are saved in the document.") }
        .onChange(of: models.phase) { _, phase in
            if case .failed(let message) = phase { error = message }
        }
        .alert("Lip Sync Models", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }
}
