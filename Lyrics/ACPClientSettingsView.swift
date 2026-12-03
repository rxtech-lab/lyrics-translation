import RxAgentSDK
import SwiftUI

struct ACPClientSettingsView: View {
    private let registry = ACPRegistryStore.shared
    @State private var installing = false
    @State private var signingIn: InstalledACPClient?
    @State private var listingModels: InstalledACPClient?
    @State private var removal: InstalledACPClient?
    @State private var activity: String?
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                if registry.installed.isEmpty {
                    ContentUnavailableView("No ACP Clients", systemImage: "cpu",
                                           description: Text("Install a client to use it for translation, chat, or lyric videos."))
                }
                ForEach(registry.installed) { client in
                    HStack(spacing: 10) {
                        Image(systemName: "cpu").foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(client.name)
                            Text("Version \(client.version)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu("Manage…") {
                            Button("Sign In…") { signingIn = client }
                            Button("Sign Out") { signOut(client) }
                            Divider()
                            Button("List Models…") { listingModels = client }
                            Divider()
                            Button("Uninstall…", role: .destructive) { removal = client }
                        }
                        .fixedSize()
                        .accessibilityLabel("Manage \(client.name)")
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                HStack {
                    Text("Installed Clients")
                    Spacer()
                    Button("Install Client…", systemImage: "plus") { installing = true }
                        .textCase(nil)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(activity != nil)
        .overlay(alignment: .bottom) { ACPActionStatus(activity: activity, notice: $notice) }
        .sheet(isPresented: $installing) { ACPInstallSheet() }
        .sheet(item: $signingIn) { client in
            ACPSignInSheet(client: client) { notice = $0 }
        }
        .sheet(item: $listingModels) { ACPModelsSheet(client: $0) }
        .alert("Uninstall ACP Client?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { client in
            Button("Cancel", role: .cancel) {}
            Button("Uninstall", role: .destructive) {
                notice = nil
                activity = "Uninstalling \(client.name)…"
                Task {
                    defer { activity = nil }
                    do {
                        try await registry.uninstall(client)
                        notice = "Uninstalled \(client.name)."
                    } catch { self.error = error.localizedDescription }
                }
            }
        } message: { client in
            Text("Documents using \(client.name) will need it reinstalled or another client selected.")
        }
        .acpErrorAlert("Client Action Failed", error: $error)
    }

    private func signOut(_ client: InstalledACPClient) {
        notice = nil
        activity = "Signing out of \(client.name)…"
        Task {
            defer { activity = nil }
            do {
                try await client.signOut()
                notice = "Signed out of \(client.name)."
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ACPInstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let registry = ACPRegistryStore.shared
    @State private var query = ""
    @State private var loading = false
    @State private var activity: String?
    @State private var notice: String?
    @State private var error: String?
    private var matches: [ACPRegistryAgent] {
        registry.agents.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.description.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List(matches) { agent in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(agent.name).font(.headline)
                        Text(agent.description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        Text("Version \(agent.version)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if registry.installed.contains(where: { $0.id == agent.id }) {
                        Label("Installed", systemImage: "checkmark").foregroundStyle(.secondary)
                    } else if agent.isCompatible {
                        Button("Install") { install(agent) }.accessibilityLabel("Install \(agent.name)")
                    } else {
                        Text("Unavailable on this Mac").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            .disabled(activity != nil)
            .overlay {
                if loading && registry.agents.isEmpty {
                    ProgressView("Loading registry…")
                } else if matches.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("Registry Unavailable", systemImage: "network.slash",
                                               description: Text("Refresh to load the ACP registry."))
                    } else { ContentUnavailableView.search(text: query) }
                }
            }
            .overlay(alignment: .bottom) { ACPActionStatus(activity: activity, notice: $notice) }
            .searchable(text: $query, prompt: "Search clients")
            .navigationTitle("Install ACP Client")
            .toolbar {
                ToolbarItem {
                    Button("Refresh Registry", systemImage: "arrow.clockwise") { Task { await refresh() } }
                        .disabled(loading || activity != nil)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(activity != nil) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 580, height: 500)
        .interactiveDismissDisabled(activity != nil)
        .task { await refresh() }
        .acpErrorAlert("Registry Action Failed", error: $error)
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do { try await registry.refresh() }
        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func install(_ agent: ACPRegistryAgent) {
        notice = nil
        activity = "Installing \(agent.name)…"
        Task {
            defer { activity = nil }
            do {
                try await registry.install(agent)
                notice = "Installed \(agent.name)."
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ACPSignInSheet: View {
    let client: InstalledACPClient
    let signedIn: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var methods: [ACPAuthMethod] = []
    @State private var selection = ""
    @State private var values: [String: String] = [:]
    @State private var loading = true
    @State private var loadError: String?
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    private var method: ACPAuthMethod? { methods.first { $0.id == selection } }
    private var usesCredentials: Bool {
        if case .envVar = method?.kind { return true }
        return false
    }

    private var canSignIn: Bool {
        guard let method, task == nil else { return false }
        if case let .envVar(variables, _) = method.kind {
            return variables.allSatisfy { $0.optional || !(values[$0.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                if loading {
                    ProgressView("Loading sign-in methods…")
                } else if let loadError {
                    Section {
                        Text(loadError).foregroundStyle(.secondary)
                        Button("Retry") { Task { await loadMethods() } }
                    }
                } else if methods.isEmpty {
                    ContentUnavailableView("No Sign-In Methods", systemImage: "person.crop.circle",
                                           description: Text("\(client.name) did not advertise a sign-in method."))
                } else {
                    Section {
                        Picker("Sign-in method", selection: $selection) {
                            ForEach(methods, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        if let description = method?.description { Text(description).foregroundStyle(.secondary) }
                    }
                    if let method, case let .envVar(variables, link) = method.kind {
                        Section("Credentials") {
                            ForEach(variables, id: \.name) { variable in
                                let label = variable.label ?? variable.name
                                let binding = Binding(get: { values[variable.name] ?? "" }, set: { values[variable.name] = $0 })
                                if variable.secret { SecureField(label, text: binding) } else { TextField(label, text: binding) }
                            }
                            if let link, let url = URL(string: link), url.scheme?.lowercased() == "https" {
                                Link("Get Credentials", destination: url)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(task != nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Sign In to \(client.name)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { task?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(usesCredentials ? "Save Credentials" : "Sign In") { signIn() }.disabled(!canSignIn)
                }
            }
        }
        .frame(width: 480, height: 400)
        .overlay(alignment: .bottom) {
            if task != nil {
                ACPActionStatus(activity: signInStatus, notice: .constant(nil))
            }
        }
        .task { await loadMethods() }
        .onDisappear { task?.cancel() }
        .acpErrorAlert("Sign-In Failed", error: $error)
    }

    private var signInStatus: String {
        switch method?.kind {
        case .terminal: "Complete sign-in in Terminal…"
        case .envVar: "Saving credentials…"
        default: "Waiting for sign-in…"
        }
    }

    private func loadMethods() async {
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            methods = try await client.authMethods()
            selection = methods.first?.id ?? ""
        } catch { if !Task.isCancelled { loadError = error.localizedDescription } }
    }

    private func signIn() {
        guard let method, canSignIn else { return }
        task = Task {
            defer { task = nil }
            do {
                try await client.signIn(method, values: values)
                try Task.checkCancellation()
                signedIn(usesCredentials ? "Credentials saved for \(client.name)." : "Signed in to \(client.name).")
                dismiss()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct ACPModelsSheet: View {
    let client: InstalledACPClient
    @Environment(\.dismiss) private var dismiss
    @State private var models: [AgentModelOption] = []
    @State private var loading = true
    @State private var error: String?
    @State private var refresh = 0

    var body: some View {
        NavigationStack {
            List(models) { model in
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.displayName)
                    if model.displayName != model.id { Text(model.id).font(.caption).foregroundStyle(.secondary) }
                    if let description = model.modelDescription { Text(description).font(.callout).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 3)
            }
            .overlay {
                if loading { ProgressView("Loading models…") }
                else if let error {
                    ContentUnavailableView("Couldn’t Load Models", systemImage: "exclamationmark.triangle", description: Text(error))
                } else if models.isEmpty {
                    ContentUnavailableView("Provider Default", systemImage: "cpu",
                                           description: Text("\(client.name) did not list any selectable models."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("\(client.name) Models")
            .toolbar {
                ToolbarItem { Button("Reload Models", systemImage: "arrow.clockwise") { refresh += 1 }.disabled(loading) }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(width: 500, height: 440)
        .task(id: refresh) {
            loading = true
            error = nil
            do { models = try await client.models() }
            catch { models = []; self.error = error.localizedDescription }
            loading = false
        }
    }
}

private struct ACPActionStatus: View {
    let activity: String?
    @Binding var notice: String?

    var body: some View {
        if let text = activity ?? notice {
            HStack(spacing: 8) {
                if activity != nil { ProgressView().controlSize(.small) }
                else { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                Text(text)
                if activity == nil { Button("Dismiss") { notice = nil } }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding()
        }
    }
}

private extension View {
    func acpErrorAlert(_ title: String, error: Binding<String?>) -> some View {
        alert(title, isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error.wrappedValue ?? "") }
    }
}
