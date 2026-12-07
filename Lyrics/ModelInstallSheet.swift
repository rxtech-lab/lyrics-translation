import SwiftUI

/// The Hub's pipeline tags for the generation tasks supported by this library.
private enum ModelCategory: String, CaseIterable, Identifiable {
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
    @State private var selection: String?
    @State private var catalog = CatalogState.loading
    @State private var retry = 0
    @State private var download: String?

    private struct Filter: Equatable {
        let category: ModelCategory
        let query: String
        let retry: Int
    }

    private var filter: Filter { Filter(category: category, query: query.trimmingCharacters(in: .whitespacesAndNewlines), retry: retry) }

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
                        Picker("Category", selection: $category) {
                            ForEach(ModelCategory.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    .padding(12)
                    Divider()
                    sidebar
                }
                .frame(minWidth: 250, idealWidth: 280, maxWidth: 350)
                .background(.bar)

                Group {
                    if let selection {
                        let reference = HuggingFaceHub.reference(from: filter.query)
                        let revision = reference?.repo == selection ? reference?.revision : nil
                        HubModelDetail(repo: selection, revision: revision) { record in download = record.id }
                            .id(revision)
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
        .sheet(isPresented: Binding(get: { download != nil }, set: { if !$0 { download = nil } })) {
            let record = download.flatMap { LocalModelLibrary.shared.record(id: $0) }
            NavigationStack {
                Group {
                    if let record {
                        InstalledModelDetail(record: record).navigationTitle(record.title)
                    } else { ContentUnavailableView("Model Removed", systemImage: "trash") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { download = nil } } }
            }
            .frame(width: 640, height: record?.installed == true ? 560 : 390)
        }
    }

    @ViewBuilder private var sidebar: some View {
        if let ref = HuggingFaceHub.reference(from: filter.query) {
            List(selection: $selection) {
                Label(ref.repo, systemImage: "link").tag(ref.repo)
            }
            .listStyle(.sidebar)
        } else {
            switch catalog {
            case .loading:
                ProgressView("Loading models…").controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Couldn’t Load Models", systemImage: "wifi.exclamationmark")
                } description: { Text(message) } actions: { Button("Retry") { retry += 1 } }
            case .loaded(let models) where models.isEmpty:
                ContentUnavailableView("No Matching Models", systemImage: "magnifyingglass",
                                       description: Text("Try another search or category."))
            case .loaded(let models):
                List(models, selection: $selection) { model in hubRow(model).tag(model.id) }
                    .listStyle(.sidebar)
            }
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
        catalog = .loading
        do {
            if !requested.query.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
            let models = try await HuggingFaceHub.search(requested.query, task: requested.category.rawValue)
            guard !Task.isCancelled, requested == filter else { return }
            catalog = .loaded(models)
            selection = models.first?.id
        } catch {
            guard !Task.isCancelled, requested == filter else { return }
            catalog = .failed(error.localizedDescription)
        }
    }
}
