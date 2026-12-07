import SwiftUI
import RxAgentSDK

extension AgentSetting {
    static func acpSelectionID(_ registryID: String) -> String { "acp:" + registryID }

    var clientSelectionID: String {
        get {
            if provider == "ACP", let acpClientID { return Self.acpSelectionID(acpClientID) }
            return provider
        }
        set {
            guard newValue != clientSelectionID else { return }
            if newValue.hasPrefix("acp:") {
                provider = "ACP"
                acpClientID = String(newValue.dropFirst("acp:".count))
            } else {
                provider = newValue
                acpClientID = nil
            }
            executable = ""
            arguments = ""
            model = ""
        }
    }

    @MainActor var clientDisplayName: String {
        guard provider == "ACP" else { return provider }
        guard let acpClientID else { return executable.isEmpty ? "Choose an ACP Client" : "Saved ACP Client" }
        return ACPRegistryStore.shared.installed.first { $0.id == acpClientID }?.name ?? "\(acpClientID) (not installed)"
    }
}

struct ManageACPClientsButton: View {
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AppSettingsView.tabKey) private var selectedTab = "storage"

    var body: some View {
        Button("Manage ACP Clients…", systemImage: "gearshape") {
            selectedTab = AppSettingsView.clientsTab
            openSettings()
        }
    }
}

struct AgentModelPicker: View {
    @Binding var setting: AgentSetting
    var allowsFlowcy = false
    @AppStorage("flowcy.model.translation") private var flowcyModel = ""
    @State private var models: [AgentModelOption] = []
    @State private var loading = false
    @State private var message: String?
    @State private var refresh = 0
    private let registry = ACPRegistryStore.shared
    private var identity: String {
        "\(setting.clientSelectionID)|\(setting.executable)|\(setting.arguments)|\(setting.provider == "ACP" ? registry.revision : 0)|\(refresh)"
    }

    var body: some View {
        Section(setting.id) {
            Picker("Client", selection: $setting.clientSelectionID) {
                Text("Codex").tag("Codex")
                Text("Claude Code").tag("Claude Code")
                if allowsFlowcy { Text("Flowcy").tag("Flowcy") }
                if !registry.installed.isEmpty || setting.provider == "ACP" {
                    Section("ACP Clients") {
                        if setting.provider == "ACP", !registry.installed.contains(where: { $0.id == setting.acpClientID }) {
                            Text(setting.clientDisplayName).tag(setting.clientSelectionID)
                        }
                        ForEach(registry.installed) { client in
                            Text(client.name).tag(AgentSetting.acpSelectionID(client.id))
                        }
                    }
                }
            }
            if setting.provider == "Flowcy" {
                LabeledContent("Translation model", value: flowcyModel.isEmpty ? "Choose in Settings" : flowcyModel)
                OpenFlowcySettingsButton()
            } else {
                ManageACPClientsButton()
                Picker("Model", selection: $setting.model) {
                    Text("Provider default").tag("")
                    if !setting.model.isEmpty && !models.contains(where: { $0.id == setting.model }) {
                        Text("\(setting.model) (saved selection)").tag(setting.model)
                    }
                    ForEach(models) { model in Text(model.displayName).tag(model.id) }
                }.disabled(loading)
                if let description = models.first(where: { $0.id == setting.model })?.modelDescription {
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("Reload Models", systemImage: "arrow.clockwise") { refresh += 1 }.disabled(loading)
                    if loading { ProgressView().controlSize(.small) }
                }
            }
        }
        .task(id: identity) { if setting.provider != "Flowcy" { await loadModels(setting) } }
    }

    private func loadModels(_ snapshot: AgentSetting) async {
        models = []
        message = nil
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let available = try await snapshot.client().isAvailable()
            try Task.checkCancellation()
            guard available else {
                message = "This client is unavailable. Check its installation, then reload models."
                return
            }
            let options = try await ProviderModels.load(snapshot)
            try Task.checkCancellation()
            models = options
            if options.isEmpty { message = "This client uses its default model." }
        } catch {
            guard !Task.isCancelled else { return }
            message = error.localizedDescription
        }
    }
}

/// The director model for the next turn, shared by the storyboard and video composers.
struct DirectorModelMenu<MediaMenus: View>: View {
    @Binding var setting: AgentSetting
    private let mediaMenus: MediaMenus?
    @State private var models: [AgentModelOption] = []
    @State private var error: String?
    @State private var loading = false
    @State private var refresh = 0
    @State private var configuring = false
    @State private var draft = AgentSetting(id: "Video director")

    init(setting: Binding<AgentSetting>, @ViewBuilder mediaMenus: () -> MediaMenus) {
        _setting = setting
        self.mediaMenus = mediaMenus()
    }

    init(setting: Binding<AgentSetting>) where MediaMenus == EmptyView {
        _setting = setting
        mediaMenus = nil
    }

    var body: some View {
        Menu {
            if let mediaMenus {
                Menu("Director", systemImage: "cpu") { directorItems }
                mediaMenus
            } else {
                directorItems
            }
        } label: {
            let name = models.first { $0.id == setting.model }?.displayName
            Label("\(setting.clientDisplayName) · \(name ?? (setting.model.isEmpty ? "Default model" : setting.model))", systemImage: "cpu")
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(mediaMenus == nil ? "Director model" : "Models")
        .sheet(isPresented: $configuring, onDismiss: { setting = draft }) { DirectorSheet(setting: $draft) }
        .task(id: "\(setting.clientSelectionID)|\(setting.executable)|\(setting.arguments)|\(refresh)") {
            error = nil
            loading = true
            models = []
            defer { if !Task.isCancelled { loading = false } }
            do {
                let options = try await ProviderModels.load(setting)
                if !Task.isCancelled { models = options }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private var directorItems: some View {
        Picker("Model", selection: $setting.model) {
            Text("Provider default").tag("")
            if !setting.model.isEmpty, !models.contains(where: { $0.id == setting.model }) {
                Text(setting.model).tag(setting.model)
            }
            ForEach(models) { Text($0.displayName).tag($0.id) }
        }
        if let error { Text(error) }
        Divider()
        Button("Choose Director…") {
            draft = setting
            configuring = true
        }
        Button(loading ? "Loading models…" : "Reload Models") { refresh += 1 }.disabled(loading)
    }
}
