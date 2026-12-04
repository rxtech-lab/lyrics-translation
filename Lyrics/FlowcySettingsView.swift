import SwiftUI
import RxAuthSwift
import RxAuthSwiftUI

struct FlowcySettingsView: View {
    private let client = FlowcyClient.shared
    @State private var signIn: OAuthManager?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("Account") {
                LabeledContent("Flowcy", value: client.hasSession ? client.accountName ?? "Checking account…" : "Disconnected")
                Button(client.hasSession ? "Sign In Again…" : "Connect Flowcy…") {
                    do { signIn = try LyricAccount.manager() }
                    catch { self.error = error.localizedDescription }
                }
            }
            if client.hasSession {
                Section("Subscription Models") {
                    ForEach(FlowcyCapability.allCases, id: \.self) { capability in
                        FlowcyModelChoice(capability: capability)
                    }
                    Button("Refresh Models", systemImage: "arrow.clockwise") { Task { await refresh() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(loading)
        .overlay { if loading { ProgressView("Loading Flowcy models…").padding(22).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        .task { if client.hasSession { await refresh() } }
        .alert("Flowcy", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
        .sheet(isPresented: Binding(get: { signIn != nil }, set: { if !$0 { signIn = nil } })) {
            if let manager = signIn {
                NavigationStack {
                    RxSignInView(manager: manager, appearance: RxSignInAppearance(title: "Connect Flowcy", subtitle: "Use the RxAuth account with your Flowcy subscription.", accentColor: .blue),
                                 onAuthSuccess: { signIn = nil; Task { await refresh() } })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle("Sign In")
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { signIn = nil }.disabled(manager.isAuthenticating) } }
                }
                .frame(minWidth: 580, minHeight: 680)
                .interactiveDismissDisabled(manager.isAuthenticating)
            }
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do { try await client.refreshCatalog() }
        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

private struct FlowcyModelChoice: View {
    let capability: FlowcyCapability
    @AppStorage private var selected: String
    private let client = FlowcyClient.shared

    init(capability: FlowcyCapability) {
        self.capability = capability
        _selected = AppStorage(wrappedValue: "", capability.key)
    }

    var body: some View {
        let models = client.models(for: capability)
        Picker(capability.title, selection: $selected) {
            Text("Choose a model").tag("")
            if !selected.isEmpty && !models.contains(where: { $0.id == selected }) {
                Text(client.catalogLoaded ? "\(selected) (unavailable)" : selected).tag(selected)
            }
            ForEach(models) { model in Text(model.name).tag(model.id) }
        }
        if client.catalogLoaded && !selected.isEmpty && !models.contains(where: { $0.id == selected }) {
            Text("Choose another \(capability.rawValue) model before generating.").foregroundStyle(.orange)
        }
    }
}

struct OpenFlowcySettingsButton: View {
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AppSettingsView.tabKey) private var selectedTab = "storage"
    var body: some View {
        Button("Flowcy Settings…", systemImage: "gearshape") {
            selectedTab = AppSettingsView.flowcyTab
            openSettings()
        }
    }
}
