import SwiftUI
import Security

/// Credentials stay in this Mac's Keychain and are never included in songs, prompts or MCP tool arguments.
enum ArtworkKeychain {
    static func account(_ config: ArtworkConfiguration) -> String { config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func query(_ config: ArtworkConfiguration) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.rxlab.LyricStudio.artwork", kSecAttrAccount as String: account(config)]
    }
    static func read(_ config: ArtworkConfiguration) -> String {
        var query = query(config); query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func save(_ key: String, for config: ArtworkConfiguration) throws {
        let query = query(config)
        if key.isEmpty { let status = SecItemDelete(query as CFDictionary); guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw ArtworkError("Could not remove the saved image API key.") }; return }
        let data = Data(key.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; item[kSecValueData as String] = data; item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ArtworkError("Could not save the image API key to Keychain.") }
    }
}

/// Settings → Image: the provider and model that generate pictures by default.
struct ImageSettingsView: View {
    @State private var config = ArtworkConfiguration.load()
    @State private var key = ""
    @State private var models: [ArtworkModel] = []
    @State private var loading = false
    @State private var saving = false
    @State private var saved = false
    @State private var error: String?
    @State private var catalogLoaded = false
    @State private var library = LocalModelLibrary.shared

    var body: some View {
        Form {
            Section {
                Picker("Generate with", selection: $config.provider) {
                    ForEach(ArtworkConfiguration.Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                switch config.provider {
                case .codex:
                    Text("Uses the Codex CLI signed in on this Mac. Claude Code and other directors can call it through the same Generate Image tool.")
                    Text("Run codex login in Terminal if you have not signed in.").font(.caption).foregroundStyle(.secondary)
                case .flowcy:
                    LabeledContent("Image model", value: FlowcyCapability.image.savedModelID.isEmpty ? "Choose in Flowcy Settings" : FlowcyCapability.image.savedModelID)
                    Text("Flowcy draws each scene from its text description. Portrait and frame reference images cannot be sent. Edit the description to keep characters consistent.")
                    OpenFlowcySettingsButton()
                case .local:
                    LocalModelPicker(group: .image, selection: $config.localModel)
                    if let ref = config.localModel, let record = library.record(ref) {
                        LocalReadinessSummary(record: record)
                    }
                    OpenSettingsTabButton(title: "Manage Models…", tab: AppSettingsView.modelsTab)
                case .gateway, .endpoint:
                    if config.provider == .endpoint { TextField("API base URL", text: $config.endpoint) }
                    else { LabeledContent("Endpoint", value: config.baseURL) }
                    SecureField("API key (optional with environment authentication)", text: $key)
                    Text("Stored in Keychain. An empty key uses AI_GATEWAY_API_KEY / VERCEL_OIDC_TOKEN for Gateway, or OPENAI_API_KEY for a compatible endpoint.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Image model", selection: Binding(get: { config.model?.id ?? "" }, set: { id in config.model = models.first { $0.id == id } })) {
                        Text("Choose a model").tag("")
                        if let model = config.model, !models.contains(model) { Text(model.name + " (saved)").tag(model.id) }
                        ForEach(models) { Text($0.name).tag($0.id) }
                    }
                    Button("Load Image Models", systemImage: "arrow.clockwise") { loadModels() }.disabled(loading)
                    if catalogLoaded && models.isEmpty { Text("No image output models were advertised by this endpoint.").foregroundStyle(.secondary) }
                }
            } header: {
                Text("Default image model")
            } footer: {
                Text("Generation screens show this model as System Settings in the menu beside Generate. A storyboard can pin its own model in Storyboard Settings.")
            }
            Section("Layer backgrounds") {
                Text("Cutouts default to transparency. Codex and GPT Image request native alpha; other models, including models on this Mac, render on pure green and the app removes the green background. Full scene plates remain opaque when the director requests it.")
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Spacer()
                    Button("Save") { save() }
                        .keyboardShortcut("s")
                        .disabled(saving || loading || (config.usesEndpoint && config.model == nil) || (config.provider == .local && config.localModel == nil))
                }
            }
        }
        .formStyle(.grouped)
        .disabled(saving)
        .overlay {
            if saving { ProgressView("Saving image settings…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) }
            else if saved {
                Label("Image settings saved", systemImage: "checkmark.circle.fill")
                    .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .task { try? await Task.sleep(for: .seconds(1.2)); saved = false }
            }
        }
        .alert("Image Settings", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .onAppear { key = config.usesEndpoint ? ArtworkKeychain.read(config) : ""; library.refresh() }
        .onChange(of: config.provider) { changedEndpoint() }
        .onChange(of: config.endpoint) { changedEndpoint() }
    }

    private func changedEndpoint() {
        models = []; catalogLoaded = false
        if config.usesEndpoint { config.model = nil }
        key = config.usesEndpoint ? ArtworkKeychain.read(config) : ""
    }
    private func loadModels() {
        let snapshot = config, credential = key
        loading = true
        Task {
            defer { loading = false }
            do {
                let loaded = try await ArtworkAPI(configuration: snapshot, key: credential).models()
                guard snapshot.baseURL == config.baseURL, snapshot.provider == config.provider else { return }
                models = loaded; catalogLoaded = true
                if let selected = config.model { config.model = loaded.first { $0.id == selected.id } }
            } catch { self.error = error.localizedDescription }
        }
    }
    private func save() {
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                if config.usesEndpoint { try ArtworkKeychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: config) }
                try config.save()
                MediaChoices.shared.defaultsChanged()
                saved = true
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// Opens the Settings window on one tab.
struct OpenSettingsTabButton: View {
    let title: String
    let tab: String
    var systemImage = "gearshape"
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AppSettingsView.tabKey) private var selectedTab = "storage"
    var body: some View {
        Button(title, systemImage: systemImage) {
            selectedTab = tab
            openSettings()
        }
    }
}

/// Picks an installed model of one group, showing models that are not ready yet with their state.
struct LocalModelPicker: View {
    let group: LocalModelGroup
    @Binding var selection: LocalModelRef?
    @State private var library = LocalModelLibrary.shared

    var body: some View {
        let records = library.records.filter { $0.group == group }
        Picker("Model on this Mac", selection: $selection) {
            Text(records.isEmpty ? "No models downloaded" : "Choose a model").tag(nil as LocalModelRef?)
            if let selection, library.record(selection) == nil { Text("\(selection.repo) (Deleted)").tag(Optional(selection)) }
            ForEach(records) { record in
                Text(record.installed ? record.title : "\(record.title) (Not downloaded)").tag(Optional(record.ref))
            }
        }
    }
}

/// Which operations of a local model passed their offline check.
struct LocalReadinessSummary: View {
    let record: LocalModelRecord
    @State private var library = LocalModelLibrary.shared

    var body: some View {
        if let mapping = record.mapping {
            ForEach(MediaOperation.allCases.filter(mapping.operations.contains)) { operation in
                LabeledContent(operation.title) {
                    if library.isReady(record, operation) { Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else if let result = library.readiness(record, operation), result.state != .ready {
                        Label(result.state == .failed ? "Check failed" : "Check cancelled", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else { Text(record.installed ? "Not checked" : "Not downloaded").foregroundStyle(.secondary) }
                }
            }
        } else {
            Label("No engine settings yet. Map this model in Models.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }
}
