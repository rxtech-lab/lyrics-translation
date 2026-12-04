import SwiftUI

struct FootageSettingsView: View {
    @AppStorage(FootageModel.preference) private var model = FootageModel.general
    @State private var downloading = false
    @State private var installed = false
    @State private var error: String?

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
        .alert("Model download failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}
