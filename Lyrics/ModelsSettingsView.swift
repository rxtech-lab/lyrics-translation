import RxAgentSDK
import SwiftUI

private enum ModelListItem: Hashable, Identifiable {
    case engine
    case recommended(RecommendedModel)
    case library(String)
    case lipSync(LipSyncModel)
    case upscaler(FootageModel)

    var id: Self { self }
}

private enum InstallCatalog: String, Identifiable {
    case lipSync, upscaling, hub
    var id: Self { self }
}

private struct RecommendedModel: Identifiable, Hashable {
    let repo: String
    let title: String
    let group: LocalModelGroup
    var variant: String?
    var id: String { repo }

    static let miniMaxH3 = Self(repo: LocalModelPlanner.miniMaxH3GGUFRepository, title: "MiniMax H3 · Quantized",
                                group: .video, variant: LocalModelPlanner.miniMaxH3Variant)

    static let presets: [Self] = [
        miniMaxH3,
        .init(repo: "Wan-AI/Wan2.1-T2V-1.3B", title: "Wan 2.1 T2V · 1.3B", group: .video),
        .init(repo: "Lightricks/LTX-Video", title: "LTX-Video", group: .video, variant: "ltxv-2b-0.9.8-distilled.safetensors"),
        .init(repo: "black-forest-labs/FLUX.1-schnell", title: "FLUX.1 schnell", group: .image),
        .init(repo: "black-forest-labs/FLUX.1-dev", title: "FLUX.1 dev", group: .image),
    ]
}

struct ModelsSettingsView: View {
    @State private var library = LocalModelLibrary.shared
    @State private var lipSync = LipSyncModelStore.shared
    @State private var account = HuggingFaceAccount.shared
    @State private var engine = LocalEngine.stableDiffusion
    @State private var upscalers: Set<FootageModel> = []
    @State private var catalog: InstallCatalog?
    @State private var selection: ModelListItem?
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    icon("person.crop.circle", tint: .orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Hugging Face").fontWeight(.medium)
                        Text(accountStatus).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if account.signingIn {
                        Button("Cancel") { account.cancelSignIn() }
                    } else if account.profile != nil {
                        Button("Sign Out") { Task { await account.signOut() } }
                    } else {
                        Button("Sign In…") {
                            Task {
                                do { try await account.signIn() }
                                catch is CancellationError {}
                                catch { self.error = error.localizedDescription }
                            }
                        }
                    }
                }
                .padding(.vertical, 3)
            }

            Section {
                let installed = library.records.filter(\.installed)
                let voices = LipSyncModel.allCases.filter(lipSync.isInstalled)
                if installed.isEmpty && voices.isEmpty && upscalers.isEmpty {
                    ContentUnavailableView("No Downloaded Models", systemImage: "square.stack.3d.up",
                                           description: Text("Use the plus button to install your first model."))
                }
                ForEach(installed) { record in recordRow(record) }
                ForEach(voices) { model in
                    modelRow(.lipSync(model), title: model.title, subtitle: LocalModelGroup.lipSync.title,
                             symbol: LocalModelGroup.lipSync.symbol, tint: .pink)
                }
                ForEach(FootageModel.allCases.filter { upscalers.contains($0) }) { model in
                    modelRow(.upscaler(model), title: model.title, subtitle: LocalModelGroup.upscaling.title,
                             symbol: LocalModelGroup.upscaling.symbol, tint: .teal)
                }
            } header: {
                HStack {
                    Text("Downloaded Models").font(.title3.bold())
                    Spacer()
                    Menu {
                        Button("Download Lip Sync Models…") { catalog = .lipSync }
                        Button("Download Upscaling Models…") { catalog = .upscaling }
                        Button("Browse Image and Video Models…") { catalog = .hub }
                    } label: { Image(systemName: "plus") }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Install Model")
                    .accessibilityLabel("Install Model")
                }
            }

            let incomplete = library.records.filter { !$0.installed }
            let partial = LipSyncModel.allCases.filter {
                !lipSync.isInstalled($0) && (lipSync.hasDownload(for: $0) || lipSync.downloading == $0)
            }
            if !incomplete.isEmpty || !partial.isEmpty {
                Section("Unfinished Downloads") {
                    ForEach(incomplete) { record in recordRow(record) }
                    ForEach(partial) { model in
                        modelRow(.lipSync(model), title: model.title, subtitle: lipSync.status(for: model),
                                 symbol: LocalModelGroup.lipSync.symbol, tint: .pink)
                    }
                }
            }

            recommendations(for: .video)
            recommendations(for: .image)

            Section("Generation Engine") {
                modelRow(.engine, title: engine.title, subtitle: engine.installed ? "Installed" : "Not installed",
                         symbol: "cpu", tint: .secondary)
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
        .sheet(item: $catalog, onDismiss: { Task { await refresh() } }) { catalog in
            switch catalog {
            case .lipSync: LipSyncModelSettings(models: lipSync)
            case .upscaling: UpscalingCatalogSheet()
            case .hub: ModelInstallSheet()
            }
        }
        .sheet(item: $selection, onDismiss: { Task { await refresh() } }) { item in
            NavigationStack {
                Group {
                    switch item {
                    case .library(let id):
                        if let record = library.record(id: id) {
                            InstalledModelDetail(record: record) { package in
                                selection = package.map { .library($0.id) } ?? .recommended(.miniMaxH3)
                            }
                            .navigationTitle(record.title)
                        } else {
                            ContentUnavailableView("Model Removed", systemImage: "trash")
                        }
                    case .recommended(let preset):
                        HubModelDetail(repo: preset.repo, revision: nil, showDownloads: true, preferredVariant: preset.variant) {
                            selection = .library($0.id)
                        }
                        .navigationTitle(preset.title)
                    case .engine: EngineDetail().navigationTitle(engine.title)
                    case .lipSync(let model): LipSyncModelDetail(model: model).navigationTitle(model.title)
                    case .upscaler(let model): UpscalerModelDetail(model: model).navigationTitle(model.title)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { selection = nil } }
                }
            }
            .frame(width: 660, height: detailHeight(for: item))
        }
        .alert("Hugging Face", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func detailHeight(for item: ModelListItem) -> CGFloat {
        if case .library(let id) = item, library.record(id: id)?.installed != true { return 390 }
        return 580
    }

    @ViewBuilder private func recommendations(for group: LocalModelGroup) -> some View {
        let presets = RecommendedModel.presets.filter { preset in
            preset.group == group && !library.records.contains { record in
                record.installed && record.ref.repo.caseInsensitiveCompare(preset.repo) == .orderedSame
                    && (preset.variant == nil || record.ref.variant == preset.variant)
            }
        }
        if !presets.isEmpty {
            Section(group == .video ? "Recommended Video Models" : "Recommended Image Models") {
                ForEach(presets) { preset in
                    HStack(spacing: 12) {
                        icon(group.symbol, tint: group == .video ? .indigo : .blue)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(preset.title).fontWeight(.medium)
                            Text(preset.repo).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Get") { selection = .recommended(preset) }
                            .accessibilityLabel("Get " + preset.title)
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private var accountStatus: String {
        if account.signingIn { return "Signing in…" }
        if let profile = account.profile { return "Signed in as @\(profile.username)" }
        return "Signed out"
    }

    private func refresh() async {
        library.refresh()
        lipSync.refresh()
        upscalers = await Task.detached { Set(FootageModel.allCases.filter(\.isInstalled)) }.value
    }

    private func icon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol).font(.system(size: 15, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 32, height: 32)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private func recordRow(_ record: LocalModelRecord) -> some View {
        modelRow(.library(record.id), title: record.title, subtitle: record.group.title + " · " + status(record),
                 symbol: record.group.symbol, tint: record.group == .video ? .indigo : .blue)
    }

    private func modelRow(_ item: ModelListItem, title: String, subtitle: String, symbol: String, tint: Color) -> some View {
        Button { selection = item } label: {
            HStack(spacing: 12) {
                icon(symbol, tint: tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fontWeight(.medium)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.caption.bold())
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func status(_ record: LocalModelRecord) -> String {
        if let activity = library.activity[record.id] { return ModelActivityText(activity: activity).short }
        if library.pendingRemoval.contains(record.id) { return "Removing after the current job…" }
        if record.integrityProblem != nil, !record.installed { return "Needs repair" }
        if record.downloadProblem != nil { return "Download stopped" }
        guard record.installed else { return "Not downloaded" }
        guard let mapping = record.mapping else {
            if LocalModelPlanner.isOriginalMiniMaxH3Checkpoint(repo: record.ref.repo, files: record.files) {
                return library.miniMaxH3Package?.installed == true ? "Installed · quantized weights downloaded" : "Installed · requires compatible weights"
            }
            return "Installed · needs engine settings"
        }
        let ready = mapping.operations.filter { library.isReady(record, $0) }.count
        return ready == mapping.operations.count ? "Installed · Ready" : "Installed · \(ready) of \(mapping.operations.count) ready"
    }

}

/// Human text for a library activity.
struct ModelActivityText {
    let activity: LocalModelLibrary.Activity
    var short: String {
        switch activity {
        case .downloading(_, let received, let total, _):
            guard let total, total > 0 else { return "Downloading · \(LocalModelLibrary.size(received))" }
            return "Downloading · \((Double(received) / Double(total)).formatted(.percent.precision(.fractionLength(0))))"
        case .verifying: return "Verifying files…"
        case .preparing: return "Preparing files…"
        case .checking(let operation, _): return "Checking \(operation.title.lowercased())…"
        case .mapping: return "Mapping with agent…"
        }
    }
}

// MARK: Shared pieces

private struct CardView: View {
    let markdown: String?
    let repo: String
    let revision: String
    @State private var cardHeight: CGFloat = 1

    var body: some View {
        Section("README") {
            if let markdown {
                ModelCardWebView(markdown: HuggingFaceHub.cardBody(markdown),
                                 baseURL: HuggingFaceHub.base.appending(path: "\(repo)/resolve/\(revision)", directoryHint: .isDirectory),
                                 height: $cardHeight)
                    .frame(maxWidth: .infinity)
                    .frame(height: cardHeight)
            } else {
                Label("This repository has no model card.", systemImage: "doc.questionmark").foregroundStyle(.secondary)
            }
        }
    }
}

private struct DownloadProgressRow: View {
    let file: String
    let received: Int64
    let total: Int64?
    var bytesPerSecond: Int64? = nil
    var verifying = false
    let cancel: () -> Void

    private var progressText: String {
        let amount = LocalModelLibrary.size(received)
        if let total, total > 0 {
            let fraction = min(1, Double(received) / Double(total))
            let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
            let summary = "\(percent) · \(amount) of \(LocalModelLibrary.size(total))"
            return verifying ? "\(summary) checked" : summary
        }
        return verifying ? "\(amount) checked" : "\(amount) downloaded · total size unknown"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verifying ? "Verifying" : "Downloading").font(.headline)
                Spacer()
                Button("Cancel Download", role: .cancel, action: cancel)
            }
            if let total, total > 0 {
                ProgressView(value: Double(min(received, total)), total: Double(total))
            } else {
                ProgressView()
            }
            HStack {
                Text(progressText)
                if let bytesPerSecond {
                    Spacer()
                    Text("\(LocalModelLibrary.size(bytesPerSecond))/s").foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            Text(file).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.vertical, 3)
    }
}

// MARK: Hugging Face repository (not yet downloaded)

struct HubModelDetail: View {
    let repo: String
    let revision: String?
    let added: (LocalModelRecord) -> Void
    private enum Tab: String, CaseIterable { case readme = "README", downloads = "Downloads" }
    @State private var tab = Tab.readme
    @State private var repository: HubRepository?
    @State private var plans: [LocalModelPlan] = []
    @State private var plan: String = ""
    @State private var group: LocalModelGroup = .image
    @State private var loading = true
    @State private var failure: String?
    @State private var library = LocalModelLibrary.shared

    let preferredVariant: String?

    init(repo: String, revision: String?, showDownloads: Bool = false, preferredVariant: String? = nil,
         added: @escaping (LocalModelRecord) -> Void) {
        self.repo = repo
        self.revision = revision
        self.added = added
        self.preferredVariant = preferredVariant
        _tab = State(initialValue: showDownloads ? .downloads : .readme)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(repo.components(separatedBy: "/").last ?? repo).font(.title3.bold()).lineLimit(2)
                    Text(repo.components(separatedBy: "/").first ?? repo).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Link(destination: HuggingFaceHub.base.appending(path: repo)) { Image(systemName: "arrow.up.right.square") }
                    .accessibilityLabel("Open on Hugging Face")
            }
            .padding(.horizontal, 20).padding(.top, 14)
            Picker("Model details", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 210).padding(.vertical, 12)
            Divider()
            detail
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if tab == .downloads, let repository, let selected = plans.first(where: { $0.name == plan }) {
                let ref = LocalModelRef(repo: repository.id, revision: repository.revision, variant: selected.name)
                let existing = library.record(ref)
                let filesOnDisk = !selected.files.isEmpty && selected.files.allSatisfy(library.hasDownloaded)
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        Text(selected.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let existing {
                            Button {
                                added(existing)
                            } label: {
                                Label(existing.installed ? "Open Downloaded Model…" : "Manage Download…", systemImage: "ellipsis.circle")
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button {
                                AppNotifications.prepare()
                                added(library.add(repository, plan: selected, group: group))
                            } label: {
                                Label(filesOnDisk ? "Use Downloaded Files" : "Download", systemImage: filesOnDisk ? "checkmark.circle" : "arrow.down.circle")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(selected.files.isEmpty)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
                .background(.bar)
            }
        }
        .task { await load() }
    }

    private var detail: some View {
        Form {
            if loading {
                Section { HStack { ProgressView().controlSize(.small); Text("Reading \(repo)…") } }
            } else if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Button("Retry") { Task { await load() } }
                    Link("Open on Hugging Face", destination: HuggingFaceHub.base.appending(path: repo))
                }
            } else if let repository, tab == .readme {
                CardView(markdown: repository.card, repo: repository.id, revision: repository.revision)
            } else if let repository {
                Section {
                    LabeledContent("Source") { Link(repository.id, destination: HuggingFaceHub.base.appending(path: "\(repository.id)/tree/\(repository.revision)")) }
                    LabeledContent("Revision", value: String(repository.revision.prefix(12)))
                    LabeledContent("Task", value: repository.pipelineTag ?? "Not stated")
                    if repository.gated {
                        Label("Restricted repository: accept its terms on Hugging Face and sign in under Settings → Models to download it.", systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                    }
                    if let mapping = plans.first(where: { $0.name == plan })?.mapping {
                        LabeledContent("Kind", value: mapping.isVideo ? LocalModelGroup.video.title : LocalModelGroup.image.title)
                    } else {
                        Picker("Kind", selection: $group) {
                            Text(LocalModelGroup.image.title).tag(LocalModelGroup.image)
                            Text(LocalModelGroup.video.title).tag(LocalModelGroup.video)
                        }
                    }
                }
                Section {
                    if plans.isEmpty {
                        Text("No model files were found in this repository.").foregroundStyle(.secondary)
                    } else {
                        Picker("Variant", selection: $plan) { ForEach(plans) { Text($0.name).tag($0.name) } }
                        if let selected = plans.first(where: { $0.name == plan }) {
                            if let note = selected.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                            let unknown = selected.files.contains { $0.size == nil }
                            LabeledContent("Download size", value: LocalModelLibrary.size(selected.bytes) + (unknown ? " + files of unknown size" : ""))
                            LabeledContent("Still to download", value: LocalModelLibrary.size(library.remainingBytes(selected.files)))
                            LabeledContent("Available on this Mac", value: library.availableBytes.map(LocalModelLibrary.size) ?? "Unknown")
                            if selected.mapping == nil,
                               LocalModelPlanner.isOriginalMiniMaxH3Checkpoint(repo: repository.id, files: selected.files) {
                                MiniMaxH3CompatibilityNotice(package: library.miniMaxH3Package, open: added)
                            } else {
                                LabeledContent("Engine settings", value: selected.mapping?.originDescription ?? "None built in · map with an agent after download")
                            }
                            LabeledContent("Tested on this Mac", value: measured ?? "Untested configuration · memory and clip limits are unverified")
                            DisclosureGroup("\(selected.files.count) files") {
                                ForEach(selected.files, id: \.path) { file in
                                    LabeledContent(file.path) {
                                        if library.hasDownloaded(file) { Label("Downloaded", systemImage: "checkmark.circle") }
                                        Text(file.size.map(LocalModelLibrary.size) ?? "Unknown size")
                                    }
                                        .font(.caption)
                                }
                            }
                        }
                    }
                } header: { Text("Download") }
            }
        }
        .formStyle(.grouped)
    }

    /// A model of the same repository that already passed checks on this Mac.
    private var measured: String? {
        let tested = library.records.filter { $0.ref.repo == repo }.flatMap { record in
            record.readiness.values.filter { $0.state == .ready && $0.seconds != nil }.map { (record, $0) }
        }
        guard let (record, result) = tested.first else { return nil }
        let memory = result.peakMemory.map { ", peak \(LocalModelLibrary.size(Int64($0)))" } ?? ""
        return "\(record.title): check in \(Int(result.seconds ?? 0)) s\(memory)"
    }

    private func load() async {
        loading = true
        failure = nil
        defer { loading = false }
        do {
            let repository = try await HuggingFaceHub.repository(repo, revision: revision)
            self.repository = repository
            plans = LocalModelPlanner.variants(of: repository)
            library.refresh()
            let downloaded = plans.first { variant in
                library.record(LocalModelRef(repo: repository.id, revision: repository.revision, variant: variant.name))?.installed == true
            }
            plan = plans.first(where: { $0.name == preferredVariant })?.name ?? downloaded?.name ?? plans.first?.name ?? ""
            group = LocalModelGroup.from(pipelineTag: repository.pipelineTag, tags: repository.tags) ?? (plans.first?.mapping?.isVideo == true ? .video : .image)
        } catch {
            failure = error.localizedDescription
        }
    }
}

// MARK: Installed model

struct InstalledModelDetail: View {
    let record: LocalModelRecord
    let showCompatibleMiniMax: (LocalModelRecord?) -> Void
    @State private var library = LocalModelLibrary.shared
    @State private var confirmingDelete = false
    @State private var showingMapper = false
    @State private var feedback: String?

    var body: some View {
        Form {
            Section { downloadStatus }
            Section {
                LabeledContent("Source") {
                    Link(destination: record.source) {
                        HStack(spacing: 5) {
                            Text(record.ref.repo)
                            Image(systemName: "arrow.up.right").font(.caption)
                                .accessibilityHidden(true)
                        }
                    }
                    .help("Open on Hugging Face")
                }
            }
            if record.installed { compatibility }
            Section {
                Button(record.installed ? "Delete Model…" : "Delete Download…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(library.pendingRemoval.contains(record.id))
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showingMapper) { MapModelSheet(record: record) }
        .confirmationDialog("Delete \(record.title)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete and Free \(LocalModelLibrary.size(library.reclaimableBytes(record)))", role: .destructive) {
                do {
                    try library.remove(record.id)
                    feedback = library.pendingRemoval.contains(record.id) ? "Deletion waits for the running job" : nil
                } catch { feedback = error.localizedDescription }
            }
        } message: {
            let shared = library.sharingModels(record)
            Text("Frees \(LocalModelLibrary.size(library.reclaimableBytes(record))).\(shared.isEmpty ? "" : " Files used by \(shared.map(\.title).joined(separator: ", ")) are kept.") Media you already generated is not affected.\(library.isInUse(record.id) ? " A job is using this model; deletion finishes after it." : "")")
        }
        .overlay(alignment: .bottom) {
            if let feedback {
                Label(feedback, systemImage: "info.circle").padding(12).background(.regularMaterial, in: Capsule()).padding()
                    .task { try? await Task.sleep(for: .seconds(2.5)); self.feedback = nil }
            }
        }
    }

    @ViewBuilder private var downloadStatus: some View {
        if library.pendingRemoval.contains(record.id) {
            Label("Deleting after the current job…", systemImage: "clock")
        } else if case .downloading(let file, let received, let total, let speed)? = library.activity[record.id] {
            DownloadProgressRow(file: file, received: received, total: total, bytesPerSecond: speed) { library.cancel(record.id) }
        } else if case .verifying(let file, let verification)? = library.activity[record.id] {
            DownloadProgressRow(file: file, received: verification.checked, total: verification.total, verifying: true) { library.cancel(record.id) }
        } else if case .preparing(let step)? = library.activity[record.id] {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(step).lineLimit(1).truncationMode(.middle)
            }
        } else if record.installed {
            Label {
                Text("Downloaded").font(.headline)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        } else {
            let repair = record.integrityProblem != nil
            let retry = record.downloadProblem != nil
            HStack {
                Text(repair ? "Needs Repair" : retry ? "Download Stopped" : "Not Downloaded").font(.headline)
                Spacer()
                Button(repair ? "Repair Download" : retry ? "Retry" : "Download") { library.download(record.id) }
                    .buttonStyle(.borderedProminent)
            }
            if let problem = record.downloadProblem ?? record.integrityProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var compatibility: some View {
        let needsMiniMaxH3Pipeline = record.mapping == nil
            && LocalModelPlanner.isOriginalMiniMaxH3Checkpoint(repo: record.ref.repo, files: record.files)
        Section {
            if LocalEngine.cli() == nil, !needsMiniMaxH3Pipeline {
                Label("Install the \(StableDiffusionBuild.title) engine (Engine in the list) to run this model.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if let mapping = record.mapping {
                LabeledContent("Engine settings", value: mapping.originDescription)
                LabeledContent("Accepts", value: mapping.inputs.isEmpty ? "Text prompt only" : (["Text prompt"] + mapping.inputs.map { $0 == .referenceImage ? "Reference picture" : "Start frame" }).joined(separator: ", "))
                ForEach(MediaOperation.allCases.filter(mapping.operations.contains)) { operation in
                    OperationRow(record: record, operation: operation)
                }
                HStack {
                    Button("Run All Checks") { library.check(record.id, MediaOperation.allCases.filter(mapping.operations.contains)) }
                        .disabled(library.isBusy(record.id) || LocalEngine.cli() == nil)
                    if case .checking? = library.activity[record.id] { Button("Cancel Check") { library.cancel(record.id) } }
                    Spacer()
                    if case .agent = mapping.origin { Button("Map Again…") { showingMapper = true } }
                }
            } else if needsMiniMaxH3Pipeline {
                MiniMaxH3CompatibilityNotice(package: library.miniMaxH3Package) { showCompatibleMiniMax($0) }
                if library.miniMaxH3Package == nil {
                    Button("Get Compatible Weights…", systemImage: "arrow.down.circle") { showCompatibleMiniMax(nil) }
                }
            } else {
                if let blocker = record.mappingBlocker {
                    Label("The agent could not map this download. \(blocker)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Label("No built-in engine settings for this model.", systemImage: "questionmark.circle").foregroundStyle(.secondary)
                }
                Button("Map with Agent…", systemImage: "wand.and.stars") { showingMapper = true }.disabled(library.isBusy(record.id))
            }
            if case .mapping(let step)? = library.activity[record.id] { HStack { ProgressView().controlSize(.small); Text(step) } }
        } header: {
            Text("Compatibility on this Mac")
        } footer: {
            if !needsMiniMaxH3Pipeline {
                Text("An operation is Ready after a small offline job through the same engine Generate uses produces output that decodes and passes its check.")
            }
        }
    }
}

private struct MiniMaxH3CompatibilityNotice: View {
    let package: LocalModelRecord?
    let open: (LocalModelRecord) -> Void

    var body: some View {
        Text("This is the original Diffusers checkpoint. On this Mac, text-to-video and first-frame-to-video both use the MiniMax H3 quantized package.")
        if let package {
            LabeledContent("Quantized weights", value: package.installed ? "Downloaded" : "Download incomplete")
            Button(package.installed ? "Open Quantized Model…" : "Manage Quantized Download…") { open(package) }
        }
        Link("MiniMax H3 engine requirements",
             destination: URL(string: "https://github.com/leejet/stable-diffusion.cpp/blob/\(StableDiffusionBuild.version)/docs/models/minimax_h3.md")!)
    }
}

private struct OperationRow: View {
    let record: LocalModelRecord
    let operation: MediaOperation
    @State private var library = LocalModelLibrary.shared

    var body: some View {
        let result = library.readiness(record, operation)
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(operation.title) {
                if case .checking(let checking, let message)? = library.activity[record.id], checking == operation {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(message).lineLimit(1) }
                } else if library.isReady(record, operation) {
                    Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if let result {
                    HStack {
                        Label(result.state == .failed ? "Failed" : "Cancelled", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Button("Retry") { library.check(record.id, [operation]) }.disabled(library.isBusy(record.id))
                    }
                } else {
                    Button("Run Check") { library.check(record.id, [operation]) }.disabled(library.isBusy(record.id) || LocalEngine.cli() == nil)
                }
            }
            if let result, result.state == .ready {
                Text("Checked \(result.checked.formatted(date: .abbreviated, time: .shortened)) · \(Int(result.seconds ?? 0)) s\(result.peakMemory.map { " · peak \(LocalModelLibrary.size(Int64($0)))" } ?? "") · revision \(record.ref.shortRevision) · \(StableDiffusionBuild.title) \(StableDiffusionBuild.version) · macOS \(result.macOS)")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let reason = result?.reason {
                Text(reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(6)
            }
        }
    }
}

/// Asks the selected agent to map a model whose settings are not built in.
private struct MapModelSheet: View {
    let record: LocalModelRecord
    @Environment(\.dismiss) private var dismiss
    @AppStorage("modelMapping.agent") private var agentData: Data?
    @State private var agent = AgentSetting(id: "Model Mapping", provider: "Claude Code")
    @State private var running = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    AgentModelPicker(setting: $agent)
                } header: {
                    Text("Agent")
                } footer: {
                    Text("The agent reads the model card, configuration and verified file list, and proposes engine settings. Only recognized settings and files inside this installation are accepted. Checks then run offline without the agent.")
                }
                if let error { Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Map \(record.title)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(running) }
                ToolbarItem(placement: .confirmationAction) { Button("Map") { map() }.disabled(running) }
            }
            .overlay { if running { ProgressView("Asking \(agent.clientDisplayName)…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        }
        .frame(width: 520, height: 420)
        .onAppear { if let agentData, let saved = try? JSONDecoder().decode(AgentSetting.self, from: agentData) { agent = saved } }
    }

    private func map() {
        running = true
        error = nil
        agentData = try? JSONEncoder().encode(agent)
        let id = record.id, agent = agent
        Task {
            defer { running = false }
            do {
                let pipeline = Pipeline()
                try await ModelMappingAgent.map(id, agent: agent) { setting, prompt in
                    try await pipeline.ask(setting, prompt, step: "Model mapping",
                                           context: "You map locally installed AI model files to inference engine settings. Do not use tools. Return only the requested JSON.")
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: Engine and built-in models

private struct EngineDetail: View {
    @State private var engine = LocalEngine.stableDiffusion
    @State private var confirmingRemove = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Engine", value: StableDiffusionBuild.title)
                LabeledContent("Version", value: StableDiffusionBuild.version)
                LabeledContent("Source") { Link("github.com/leejet/stable-diffusion.cpp", destination: URL(string: "https://github.com/leejet/stable-diffusion.cpp/releases/tag/\(StableDiffusionBuild.version)")!) }
                LabeledContent("License") { Link("MIT", destination: StableDiffusionBuild.license) }
                LabeledContent("Download size", value: LocalModelLibrary.size(StableDiffusionBuild.archiveBytes))
                LabeledContent("Status", value: engine.installed ? "Installed · checksum verified" : "Not installed")
            } footer: {
                Text("A native Metal engine for FLUX image models and Wan video models. It is downloaded separately, pinned to this release and verified by its SHA-256. Changing the engine version runs every model's checks again.")
            }
            Section {
                switch engine.phase {
                case .downloading, .installing:
                    HStack { ProgressView().controlSize(.small); Text(engine.phase == .installing ? "Verifying and installing…" : "Downloading…") }
                    Button("Cancel") { engine.cancel() }
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Button("Retry") { engine.install() }
                case .idle:
                    if engine.installed { Button("Remove Engine…", role: .destructive) { confirmingRemove = true } }
                    else { Button("Install Engine", systemImage: "arrow.down.circle") { engine.install() }.buttonStyle(.borderedProminent) }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Remove \(StableDiffusionBuild.title)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { try? engine.remove() }
        } message: { Text("Downloaded models are kept. Local generation is unavailable until the engine is installed again.") }
    }
}

struct LipSyncModelDetail: View {
    let model: LipSyncModel
    @State private var store = LipSyncModelStore.shared

    /// Downloaded files no other installed version uses.
    private var reclaimable: Int64 {
        let others = LipSyncModel.allCases.filter { $0 != model && store.hasDownload(for: $0) }.flatMap(\.files)
        return model.files.filter { store.verifiedFiles.contains($0) && !others.contains($0) }.reduce(0) { $0 + $1.bytes }
    }
    @State private var card: String?
    @State private var confirmingRemove = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Source") { Link("TMElyralab/MuseTalk", destination: URL(string: "https://huggingface.co/TMElyralab/MuseTalk/tree/c9ac4cdcedcae22c186fbbf67261961e246c4760")!) }
                LabeledContent("Download size", value: LocalModelLibrary.size(model.files.reduce(0) { $0 + $1.bytes }))
                LabeledContent("Still to download", value: LocalModelLibrary.size(store.remainingBytes(for: model)))
                LabeledContent("Status", value: store.status(for: model))
                LabeledContent("Compatibility", value: store.isInstalled(model) ? "Ready · built-in MLX engine" : "Runs with the built-in MLX engine once installed")
                if store.isInstalled(model), store.selected != model { Button("Use for Lip Sync") { store.select(model) } }
            }
            Section {
                ForEach(model.files, id: \.self) { file in
                    LabeledContent {
                        Text(store.verifiedFiles.contains(file) ? "Installed" : LocalModelLibrary.size(file.bytes))
                    } label: {
                        Link(file.title, destination: file.downloadURL)
                    }
                }
            } header: { Text("Files") } footer: { Text("Both MuseTalk versions share the face decoder and Whisper audio files. Each downloads once.") }
            Section {
                if let downloading = store.downloading, downloading == model {
                    switch store.phase {
                    case .downloading(let file, let received, let total):
                        DownloadProgressRow(file: file, received: received, total: total) { store.cancelDownload() }
                    case .preparing(let step): HStack { ProgressView().controlSize(.small); Text(step) }
                    default: EmptyView()
                    }
                } else if !store.isInstalled(model) {
                    if case .failed(let message) = store.phase { Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Button(store.hasDownload(for: model) ? "Retry Download" : "Download", systemImage: "arrow.down.circle") {
                        AppNotifications.prepare(); store.download(model)
                    }
                    .disabled(store.downloading != nil)
                }
                if store.hasDownload(for: model) {
                    Button("Delete…", systemImage: "trash", role: .destructive) { confirmingRemove = true }.disabled(!store.canRemove(model))
                }
            }
            CardView(markdown: card, repo: "TMElyralab/MuseTalk", revision: "c9ac4cdcedcae22c186fbbf67261961e246c4760")
        }
        .formStyle(.grouped)
        .task { card = try? await HuggingFaceHub.text("TMElyralab/MuseTalk", revision: "c9ac4cdcedcae22c186fbbf67261961e246c4760", path: "README.md") }
        .confirmationDialog("Delete \(model.title)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Delete and Free \(LocalModelLibrary.size(reclaimable))", role: .destructive) {
                do { try store.remove(model) } catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("Frees \(LocalModelLibrary.size(reclaimable)). Files used by the other MuseTalk version are kept. Scenes you already synced are not affected.")
        }
        .alert("Lip Sync", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK") {} } message: { Text(error ?? "") }
    }
}

struct UpscalerModelDetail: View {
    let model: FootageModel
    @State private var installed = false
    @State private var downloading = false
    @State private var bytes: Int64?
    @State private var card: String?
    @State private var error: String?
    @AppStorage(FootageModel.preference) private var active = FootageModel.general
    @State private var confirmingDelete = false

    private var weightsURL: URL { FootageModel.directory.appending(path: model.digest + ".safetensors") }
    private var reclaimable: Int64 { (try? FileManager.default.attributesOfItem(atPath: weightsURL.path)[.size] as? NSNumber)?.int64Value ?? 0 }

    var body: some View {
        Form {
            Section {
                LabeledContent("Source") { Link(model.repository, destination: HuggingFaceHub.base.appending(path: "\(model.repository)/tree/\(model.revision)")) }
                LabeledContent("Download size", value: LocalModelLibrary.size(bytes ?? model.downloadBytes))
                LabeledContent("Installed size", value: installed ? LocalModelLibrary.size(bytes ?? model.downloadBytes) : "Not installed")
                LabeledContent("Compatibility", value: installed ? "Ready · built-in MLX engine" : "Runs with the built-in MLX engine once installed")
                if active != model { Button("Use for 4K Footage") { active = model } }
            }
            Section {
                if downloading { HStack { ProgressView().controlSize(.small); Text("Downloading and verifying…") } }
                else if installed {
                    Button("Delete…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                        .disabled(LocalCacheActivity.shared.videoUsers > 0)
                    if LocalCacheActivity.shared.videoUsers > 0 {
                        Text("A video is using the upscaler. Delete it after the video finishes.").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Button("Download", systemImage: "arrow.down.circle") {
                        downloading = true
                        Task {
                            defer { downloading = false }
                            do { _ = try await model.weights(in: FootageModel.directory); installed = true } catch { self.error = error.localizedDescription }
                        }
                    }
                }
            }
            CardView(markdown: card, repo: model.repository, revision: model.revision)
        }
        .formStyle(.grouped)
        .task {
            installed = await Task.detached { model.isInstalled }.value
            if let files = try? await HuggingFaceHub.tree(model.repository, revision: model.revision) {
                bytes = files.first { $0.path == model.filename }?.size
                if files.contains(where: { $0.path == "README.md" }) {
                    card = try? await HuggingFaceHub.text(model.repository, revision: model.revision, path: "README.md")
                }
            }
        }
        .confirmationDialog("Delete \(model.title)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete and Free \(LocalModelLibrary.size(reclaimable))", role: .destructive) {
                do { try FileManager.default.removeItem(at: weightsURL) } catch { self.error = error.localizedDescription }
                installed = model.isInstalled
            }
        } message: {
            Text("Frees \(LocalModelLibrary.size(reclaimable)). 4K footage you already enhanced is not affected; enhancing again downloads the model.")
        }
        .alert("Upscaling", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK") {} } message: { Text(error ?? "") }
    }
}
