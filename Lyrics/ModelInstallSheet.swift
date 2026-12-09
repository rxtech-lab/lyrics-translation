import SwiftUI

/// The Hub's pipeline tags for the generation tasks supported by this library.
enum ModelCategory: String, CaseIterable, Identifiable {
    case textToImage = "text-to-image", imageToImage = "image-to-image"
    case textToVideo = "text-to-video", imageToVideo = "image-to-video"

    var id: Self { self }

    var title: String {
        switch self {
        case .textToImage: "Text-to-Image"
        case .imageToImage: "Image-to-Image"
        case .textToVideo: "Text-to-Video"
        case .imageToVideo: "Image-to-Video"
        }
    }

    func includes(group: LocalModelGroup, acceptsImageInput: Bool) -> Bool {
        switch self {
        case .textToImage: group == .image
        case .imageToImage: group == .image && acceptsImageInput
        case .textToVideo: group == .video
        case .imageToVideo: group == .video && acceptsImageInput
        }
    }

    func includes(_ record: LocalModelRecord) -> Bool {
        if let package = record.ref.externalMLXPackage {
            return includes(group: package.group, acceptsImageInput: package.acceptsImageInput)
        }
        guard let mapping = record.mapping else { return record.pipelineTag == rawValue }
        switch self {
        case .textToImage: return mapping.operations.contains(.textToImage)
        case .imageToImage: return !mapping.operations.isDisjoint(with: [.referenceImage, .refineFrame])
        case .textToVideo: return mapping.isVideo
        case .imageToVideo: return mapping.isVideo && mapping.inputs.contains(.startFrame)
        }
    }
}

private enum CatalogState {
    case loading
    case loaded([HubSearchResult])
    case failed(String)
}

struct ModelInstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var category = ModelCategory.textToImage
    @State private var mlxOnly = false
    @State private var selection: String?
    @State private var catalog = CatalogState.loading
    @State private var retry = 0
    @State private var download: String?
    @State private var showingCompatibleMiniMax = false
    @State private var library = LocalModelLibrary.shared

    struct Filter: Equatable {
        let category: ModelCategory
        let query: String
        let mlxOnly: Bool
        let retry: Int

        var recommendations: [RecommendedModel] {
            guard mlxOnly else { return [] }
            return RecommendedModel.presets.filter { preset in
                category.includes(group: preset.group, acceptsImageInput: preset.externalPackage?.acceptsImageInput ?? true)
                    && matches(repo: preset.repo, title: preset.title)
            }
        }

        func includes(_ record: LocalModelRecord) -> Bool {
            guard category.includes(record), matches(repo: record.ref.repo, title: record.title) else { return false }
            guard mlxOnly else { return true }
            if let mapping = record.mapping { return mapping.engine == .mlx }
            return record.ref.externalMLXPackage != nil || isMLXLibrary(record.hubLibraryName)
        }

        func includes(_ model: HubSearchResult) -> Bool {
            !mlxOnly || isMLXLibrary(model.libraryName)
        }

        private func isMLXLibrary(_ name: String?) -> Bool {
            let library = name?.lowercased() ?? ""
            return library == "mlx" || library == "mflux" || library.hasPrefix("mlx-")
        }

        private func matches(repo: String, title: String) -> Bool {
            query.isEmpty || repo.localizedCaseInsensitiveContains(query) || title.localizedCaseInsensitiveContains(query)
        }
    }

    private var filter: Filter {
        Filter(category: category, query: query.trimmingCharacters(in: .whitespacesAndNewlines), mlxOnly: mlxOnly, retry: retry)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Install Model").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    VStack(spacing: 10) {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Search or paste a model link", text: $query)
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Search models")
                            if !query.isEmpty {
                                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                            }
                        }
                        .padding(8)
                        .background(.background, in: RoundedRectangle(cornerRadius: 7))
                        HStack {
                            Picker("Category", selection: $category) {
                                ForEach(ModelCategory.allCases) { Text($0.title).tag($0) }
                            }
                            Picker("Format", selection: $mlxOnly) {
                                Text("All Formats").tag(false)
                                Text("MLX").tag(true)
                            }
                        }
                        .labelsHidden()
                    }
                    .padding(12)
                    Divider()
                    sidebar
                }
                .frame(minWidth: 270, idealWidth: 290, maxWidth: 350)
                .background(.bar)

                Group {
                    if let selection {
                        let reference = HuggingFaceHub.reference(from: filter.query)
                        let preset = reference == nil ? filter.recommendations.first(where: { $0.repo == selection }) : nil
                        let revision = reference?.repo == selection ? reference?.revision : preset?.revision
                        HubModelDetail(repo: selection, revision: revision, showDownloads: preset != nil,
                                       preferredVariant: preset?.variant, preferMLX: mlxOnly && reference == nil) { record in
                            download = record.id
                        }
                        .id(preset?.id ?? revision)
                    } else {
                        ContentUnavailableView("Select a Model", systemImage: "doc.text",
                                               description: Text("Choose a model to read its README and see download options."))
                    }
                }
                .id(selection)
                .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 920, height: 590)
        .task(id: filter) { [filter] in await browse(filter) }
        .sheet(isPresented: Binding(get: { download != nil }, set: { if !$0 { closeDownload() } })) {
            let record = download.flatMap { library.record(id: $0) }
            NavigationStack {
                Group {
                    if showingCompatibleMiniMax {
                        HubModelDetail(repo: LocalModelPlanner.miniMaxH3GGUFRepository, revision: nil, showDownloads: true,
                                       preferredVariant: LocalModelPlanner.miniMaxH3Variant) { record in
                            download = record.id
                            showingCompatibleMiniMax = false
                        }
                        .navigationTitle("MiniMax H3 · Quantized")
                    } else if let record {
                        InstalledModelDetail(record: record) { package in
                            if let package { download = package.id }
                            else { showingCompatibleMiniMax = true }
                        }
                        .navigationTitle(record.title)
                    } else { ContentUnavailableView("Model Removed", systemImage: "trash") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: closeDownload) } }
            }
            .frame(width: 640, height: showingCompatibleMiniMax || record?.installed == true ? 560 : 390)
        }
    }

    private func closeDownload() {
        download = nil
        showingCompatibleMiniMax = false
    }

    private var downloadedMatches: [LocalModelRecord] {
        let filter = filter
        return library.records.filter {
            $0.installed && filter.includes($0) && !library.pendingRemoval.contains($0.id)
        }
    }

    @ViewBuilder private var sidebar: some View {
        if let ref = HuggingFaceHub.reference(from: filter.query) {
            List(selection: $selection) {
                Label(ref.repo, systemImage: "link").tag(ref.repo)
            }
            .listStyle(.sidebar)
        } else {
            let downloaded = downloadedMatches
            let recommended = filter.recommendations
            let hasLocalResults = !downloaded.isEmpty || !recommended.isEmpty
            List(selection: $selection) {
                if !downloaded.isEmpty {
                    Section("Downloaded") {
                        ForEach(downloaded) { record in
                            Button { download = record.id } label: {
                                Label(record.title, systemImage: "checkmark.circle")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !recommended.isEmpty {
                    Section("Recommended MLX Models") {
                        ForEach(recommended) { preset in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(preset.title).fontWeight(.medium)
                                Text(preset.externalPackage.map { "Requires \($0.runtime)" } ?? MLXEngineBuild.title)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                            .tag(preset.repo)
                        }
                    }
                }
                Section {
                    if case .loaded(let models) = catalog {
                        ForEach(models) { model in hubRow(model).tag(model.id) }
                    }
                    if hasLocalResults { catalogStatus(showEmpty: false) }
                } header: {
                    if hasLocalResults { Text("Hugging Face") }
                }
            }
            .listStyle(.sidebar)
            .overlay { if !hasLocalResults { catalogStatus(showEmpty: true) } }
        }
    }

    @ViewBuilder private func catalogStatus(showEmpty: Bool) -> some View {
        switch catalog {
        case .loading:
            ProgressView("Loading models…").controlSize(.small)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn’t Load Models", systemImage: "wifi.exclamationmark")
            } description: { Text(message) } actions: { Button("Retry") { retry += 1 } }
        case .loaded(let models) where models.isEmpty && showEmpty:
            ContentUnavailableView("No Matching Models", systemImage: "magnifyingglass",
                                   description: Text("Try adjusting the search, category, or format."))
        case .loaded: EmptyView()
        }
    }

    private func hubRow(_ model: HubSearchResult) -> some View {
        let parts = model.id.split(separator: "/")
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(parts.last.map(String.init) ?? model.id).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if model.gated { Image(systemName: "lock.fill").font(.caption2).accessibilityLabel("Restricted") }
            }
            HStack {
                Text(parts.count > 1 ? String(parts[0]) : "Hugging Face").lineLimit(1)
                Spacer()
                Label(model.downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func browse(_ requested: Filter) async {
        guard !Task.isCancelled, requested == filter else { return }
        selection = nil
        if let ref = HuggingFaceHub.reference(from: requested.query) {
            selection = ref.repo
            return
        }
        let recommendations = requested.recommendations
        selection = recommendations.first?.repo
        catalog = .loading
        do {
            if !requested.query.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
            let models = try await HuggingFaceHub.search(requested.query, task: requested.category.rawValue,
                                                        tag: requested.mlxOnly ? "mlx" : nil)
            guard !Task.isCancelled, requested == filter else { return }
            let recommendedRepos = Set(recommendations.map { $0.repo.lowercased() })
            let matches = models.filter { requested.includes($0) && !recommendedRepos.contains($0.id.lowercased()) }
            catalog = .loaded(matches)
            if selection == nil { selection = matches.first?.id }
        } catch {
            guard !Task.isCancelled, requested == filter else { return }
            catalog = .failed(error.localizedDescription)
        }
    }
}
