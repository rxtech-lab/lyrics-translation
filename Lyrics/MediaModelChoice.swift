import RxAgentSDK
import SwiftUI

/// A video generator: a Flowcy model or a model on this Mac.
enum VideoChoice: Codable, Hashable, Sendable {
    case flowcy(String)
    case local(LocalModelRef)
}

/// What one job runs with, captured when it starts.
enum MediaChoice: Codable, Hashable, Sendable {
    case image(StoryboardImageModel)
    case video(VideoChoice)

    var isLocal: Bool {
        switch self {
        case .image(let model): model.provider == .local
        case .video(let choice): if case .local = choice { true } else { false }
        }
    }
    var localModel: LocalModelRef? {
        switch self {
        case .image(let model): model.localModel
        case .video(.local(let ref)): ref
        default: nil
        }
    }
    var imageModel: StoryboardImageModel? { if case .image(let model) = self { model } else { nil } }
    var videoChoice: VideoChoice? { if case .video(let choice) = self { choice } else { nil } }
}

/// The inputs and output a job needs from its model.
struct MediaRequirement: Hashable, Sendable {
    var operation: MediaOperation
    var inputs: Set<MediaInput> = []
    /// Layers the video editor draws outside the reviewed storyboard. Flowcy only draws from the reviewed storyboard.
    var editorLayer = false

    var forEditor: MediaRequirement { var copy = self; copy.editorLayer = true; return copy }

    static let textToImage = MediaRequirement(operation: .textToImage)
    static let reference = MediaRequirement(operation: .referenceImage, inputs: [.referenceImage])
    static let refine = MediaRequirement(operation: .refineFrame, inputs: [.referenceImage])
    static func video(startsFromFrame: Bool) -> MediaRequirement { .init(operation: .video, inputs: startsFromFrame ? [.startFrame] : []) }
}

/// Which entry of the model menu a screen uses. A one-off selection never changes the saved default.
enum MediaSelection: Hashable, Sendable {
    /// The storyboard's pinned model if it has one, otherwise System Settings.
    case automatic
    case systemSettings
    case storyboard
    case lastUsed
    case specific(MediaChoice)
}

/// Defaults, Last Used and compatibility for every generation screen.
@MainActor @Observable final class MediaChoices {
    static let shared = MediaChoices()
    static let videoDefaultKey = "videoGeneration.default"
    private let defaults: UserDefaults
    @ObservationIgnored let library: LocalModelLibrary
    @ObservationIgnored private let imageDefault: () -> StoryboardImageModel
    /// Bumped when a default or a Last Used entry changes, so menus refresh.
    private(set) var revision = 0
    /// Operations whose last local job failed. Switching such a job to a remote provider asks first.
    private(set) var localFailures: Set<MediaOperation> = []
    /// Whether the Codex CLI was found; nil until checked.
    private(set) var codexInstalled: Bool?

    init(defaults: UserDefaults = .standard, library: LocalModelLibrary = .shared, imageDefault: (() -> StoryboardImageModel)? = nil) {
        self.defaults = defaults
        self.library = library
        self.imageDefault = imageDefault ?? {
            let config = ArtworkConfiguration.load()
            return StoryboardImageModel(provider: config.provider, model: config.model, localModel: config.localModel)
        }
    }

    /// Called after Image or Video settings are saved, so open menus show the new default.
    func defaultsChanged() { revision += 1 }

    func refreshAvailability() async {
        let found = await ShellEnvironment.shared.findBinary(named: "codex") != nil
        if codexInstalled != found { codexInstalled = found; revision += 1 }
    }

    // MARK: Defaults

    var systemImage: StoryboardImageModel {
        _ = revision
        return imageDefault()
    }

    /// The video default. Older installations used the Flowcy video model chosen in Flowcy Settings.
    var systemVideo: VideoChoice? {
        _ = revision
        if let data = defaults.data(forKey: Self.videoDefaultKey), let choice = try? JSONDecoder().decode(VideoChoice.self, from: data) { return choice }
        let flowcy = defaults.string(forKey: FlowcyCapability.video.key) ?? ""
        return flowcy.isEmpty ? nil : .flowcy(flowcy)
    }

    func setSystemVideo(_ choice: VideoChoice?) {
        if let choice, let data = try? JSONEncoder().encode(choice) { defaults.set(data, forKey: Self.videoDefaultKey) }
        else { defaults.removeObject(forKey: Self.videoDefaultKey) }
        if case .flowcy(let id) = choice { defaults.set(id, forKey: FlowcyCapability.video.key) }
        revision += 1
    }

    func systemDefault(for requirement: MediaRequirement) -> MediaChoice? {
        requirement.operation == .video ? systemVideo.map(MediaChoice.video) : .image(systemImage)
    }

    // MARK: Last Used

    private func lastUsedKey(_ operation: MediaOperation) -> String { "media.lastUsed." + operation.rawValue }

    func lastUsed(_ operation: MediaOperation) -> MediaChoice? {
        _ = revision
        return defaults.data(forKey: lastUsedKey(operation)).flatMap { try? JSONDecoder().decode(MediaChoice.self, from: $0) }
    }

    /// Called only after a job succeeded, separately for each operation it ran.
    func recordSuccess(_ choice: MediaChoice, _ operation: MediaOperation) {
        if let data = try? JSONEncoder().encode(choice) { defaults.set(data, forKey: lastUsedKey(operation)) }
        if choice.isLocal { localFailures.remove(operation) }
        revision += 1
    }

    func recordFailure(_ choice: MediaChoice, _ operation: MediaOperation) {
        if choice.isLocal { localFailures.insert(operation) }
    }

    // MARK: Names and compatibility

    func name(_ choice: MediaChoice) -> String {
        switch choice {
        case .image(let model):
            switch model.provider {
            case .codex: return "Codex"
            case .flowcy: return "Flowcy · " + flowcyName(model.model?.id ?? FlowcyCapability.image.savedModelID, .image)
            case .gateway, .endpoint: return model.model?.name ?? model.provider.rawValue
            case .local: return model.localModel.map(localName) ?? "On this Mac"
            }
        case .video(.flowcy(let id)): return "Flowcy · " + flowcyName(id, .video)
        case .video(.local(let ref)): return localName(ref)
        }
    }

    func source(_ choice: MediaChoice) -> String {
        if choice.isLocal { return "On this Mac" }
        switch choice {
        case .image(let model): return model.provider.rawValue
        default: return "Flowcy"
        }
    }

    private func flowcyName(_ id: String, _ capability: FlowcyCapability) -> String {
        id.isEmpty ? "No model" : FlowcyClient.shared.models(for: capability).first { $0.id == id }?.name ?? id
    }

    private func localName(_ ref: LocalModelRef) -> String {
        library.record(ref)?.title ?? (ref.repo.split(separator: "/").last.map(String.init) ?? ref.repo)
    }

    /// The short reason a choice cannot run this job, or nil when it can.
    func problem(_ choice: MediaChoice, _ requirement: MediaRequirement) -> String? {
        switch choice {
        case .image(let model):
            guard requirement.operation != .video else { return MediaOperation.video.inability }
            switch model.provider {
            case .codex: return codexInstalled == false ? "Codex is not installed" : nil
            case .flowcy:
                // Flowcy draws referenced characters and places from their written designs; it cannot edit an existing frame.
                if requirement.operation == .refineFrame { return MediaOperation.refineFrame.inability }
                if requirement.editorLayer { return "Draws only from the reviewed storyboard" }
                return (model.model?.id ?? FlowcyCapability.image.savedModelID).isEmpty ? "No Flowcy image model" : nil
            case .gateway, .endpoint: return model.model == nil ? "No image model chosen" : nil
            case .local:
                guard let ref = model.localModel else { return "No model chosen" }
                return localProblem(ref, requirement)
            }
        case .video(let video):
            guard requirement.operation == .video else { return requirement.operation.inability }
            switch video {
            case .flowcy(let id): return id.isEmpty ? "No Flowcy video model" : nil
            case .local(let ref): return localProblem(ref, requirement)
            }
        }
    }

    private func localProblem(_ ref: LocalModelRef, _ requirement: MediaRequirement) -> String? {
        guard let record = library.record(ref) else { return "Deleted" }
        if !record.installed, record.integrityProblem != nil { return "Needs repair" }
        guard record.installed, !library.pendingRemoval.contains(record.id) else { return "Not downloaded" }
        if ref.externalMLXPackage != nil {
            guard requirement.operation == .video else { return requirement.operation.inability }
            return library.externalVideoProblem(record, inputs: requirement.inputs)
        }
        guard let mapping = record.mapping else { return "No engine settings" }
        guard mapping.operations.contains(requirement.operation) else { return requirement.operation.inability }
        if requirement.inputs.contains(.startFrame), !mapping.inputs.contains(.startFrame) { return "Cannot start from a picture" }
        if requirement.inputs.contains(.referenceImage), !mapping.inputs.contains(.referenceImage) { return MediaOperation.referenceImage.inability }
        if mapping.requiresCLI, LocalEngine.cli() == nil { return "Engine not installed" }
        guard library.isReady(record, requirement.operation) else {
            return library.readiness(record, requirement.operation).map { $0.state == .ready ? "Not ready" : "Check failed" } ?? "Not checked"
        }
        return nil
    }

    // MARK: Resolution

    struct Resolution: Equatable {
        /// The choice the job will run with; nil when nothing compatible is selected.
        var choice: MediaChoice?
        var label: String
    }

    func resolve(_ selection: MediaSelection, _ requirement: MediaRequirement, pin: StoryboardImageModel? = nil) -> Resolution {
        _ = revision
        let isImage = requirement.operation != .video
        let pinned = isImage ? pin.map(MediaChoice.image) : nil
        func usable(_ choice: MediaChoice?) -> MediaChoice? { choice.flatMap { problem($0, requirement) == nil ? $0 : nil } }
        switch selection {
        case .automatic:
            if let pinned {
                if let choice = usable(pinned) { return Resolution(choice: choice, label: "Storyboard model — " + name(choice)) }
            } else if let system = systemDefault(for: requirement), let choice = usable(system) {
                return Resolution(choice: choice, label: "System Settings — " + name(choice))
            }
            // Never fall back from a failing local default to a remote model silently: project media would leave this Mac.
            let saved = pinned ?? systemDefault(for: requirement)
            if let last = usable(lastUsed(requirement.operation)), !(saved?.isLocal == true && !last.isLocal) {
                return Resolution(choice: last, label: "Last Used — " + name(last))
            }
        case .systemSettings:
            if let choice = usable(systemDefault(for: requirement)) { return Resolution(choice: choice, label: "System Settings — " + name(choice)) }
        case .storyboard:
            if let choice = usable(pinned) { return Resolution(choice: choice, label: "Storyboard model — " + name(choice)) }
        case .lastUsed:
            if let choice = usable(lastUsed(requirement.operation)) { return Resolution(choice: choice, label: "Last Used — " + name(choice)) }
        case .specific(let choice):
            if usable(choice) != nil { return Resolution(choice: choice, label: name(choice)) }
        }
        return Resolution(choice: nil, label: "Choose a compatible model")
    }

    /// One saved entry of the menu: its label names the model and, when it cannot run this job, why.
    struct MenuEntry: Hashable {
        var selection: MediaSelection
        var choice: MediaChoice?
        var label: String
        var disabled: Bool
    }

    /// System Settings, the storyboard's pinned model and Last Used, each disabled with its reason when incompatible.
    func entries(_ requirement: MediaRequirement, pin: StoryboardImageModel? = nil) -> [MenuEntry] {
        func entry(_ selection: MediaSelection, _ prefix: String, _ choice: MediaChoice?, empty: String) -> MenuEntry {
            guard let choice else { return MenuEntry(selection: selection, choice: nil, label: empty, disabled: true) }
            let problem = problem(choice, requirement)
            return MenuEntry(selection: selection, choice: choice, label: "\(prefix) — \(name(choice))" + (problem.map { " (\($0))" } ?? ""),
                             disabled: problem != nil)
        }
        var result = [entry(.systemSettings, "System Settings", systemDefault(for: requirement), empty: "System Settings (None set)")]
        if requirement.operation != .video, let pin { result.append(entry(.storyboard, "Storyboard model", .image(pin), empty: "")) }
        result.append(entry(.lastUsed, "Last Used", lastUsed(requirement.operation), empty: "Last Used (None yet)"))
        return result
    }

    /// Whether choosing `choice` for this job needs consent: the last local job failed and project media would leave this Mac.
    func needsRemoteConsent(_ choice: MediaChoice?, _ requirement: MediaRequirement) -> Bool {
        guard let choice, !choice.isLocal, localFailures.contains(requirement.operation) else { return false }
        return !requirement.inputs.isEmpty || requirement.operation == .refineFrame
    }

    /// Ready local models and configured remote models that accept the job's exact inputs and output.
    func compatibleChoices(_ requirement: MediaRequirement) -> [MediaChoice] {
        var choices: [MediaChoice] = []
        if requirement.operation == .video {
            choices += library.records.filter { $0.group == .video }.map { .video(.local($0.ref)) }
            var flowcy = FlowcyClient.shared.models(for: .video).map(\.id)
            if let saved = systemVideo, case .flowcy(let id) = saved, !flowcy.contains(id) { flowcy.insert(id, at: 0) }
            choices += flowcy.map { .video(.flowcy($0)) }
        } else {
            choices += library.records.filter { $0.group == .image && $0.ref.externalMLXPackage == nil }.map {
                .image(StoryboardImageModel(provider: .local, model: nil, localModel: $0.ref))
            }
            if codexInstalled != false { choices.append(.image(StoryboardImageModel(provider: .codex, model: nil))) }
            let config = ArtworkConfiguration.load()
            if config.usesEndpoint, let model = config.model { choices.append(.image(StoryboardImageModel(provider: config.provider, model: model))) }
            var flowcy = FlowcyClient.shared.models(for: .image).map { ArtworkModel(id: $0.id, name: $0.name, chat: false) }
            let saved = FlowcyCapability.image.savedModelID
            if !saved.isEmpty, !flowcy.contains(where: { $0.id == saved }) { flowcy.insert(ArtworkModel(id: saved, name: saved, chat: false), at: 0) }
            choices += flowcy.map { .image(StoryboardImageModel(provider: .flowcy, model: $0)) }
        }
        var seen = Set<MediaChoice>()
        return choices.filter { problem($0, requirement) == nil && seen.insert($0).inserted }
    }
}

// MARK: Menu

/// The menu beside Generate or Refine. It shows the model that will run and lets this job use another one.
struct MediaModelMenu: View {
    let title: String
    let requirement: MediaRequirement
    @Binding var selection: MediaSelection
    var pin: StoryboardImageModel? = nil
    var submenuPresentation: MediaModelMenuPresentation? = nil
    @State private var standalonePresentation = MediaModelMenuPresentation()
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AppSettingsView.tabKey) private var settingsTab = "storage"
    private var choices: MediaChoices { .shared }

    @ViewBuilder
    var body: some View {
        let resolution = choices.resolve(selection, requirement, pin: pin)
        if let submenuPresentation {
            Menu {
                Text(resolution.label)
                Divider()
                items(presentation: submenuPresentation)
            } label: {
                Label(title, systemImage: requirement.operation == .video ? "film" : "photo")
            }
        } else {
            Menu {
                items(presentation: standalonePresentation)
            } label: {
                Label(resolution.label, systemImage: resolution.choice == nil ? "exclamationmark.triangle" : (resolution.choice?.isLocal == true ? "desktopcomputer" : "cloud"))
            }
            .menuStyle(.button)
            .fixedSize()
            .help("\(title): the model this job runs with")
            .accessibilityLabel("\(title) model: \(resolution.label)")
            .modifier(MediaModelMenuPresenter(presentation: standalonePresentation))
        }
    }

    @ViewBuilder
    private func items(presentation: MediaModelMenuPresentation) -> some View {
        let selection = $selection
        ForEach(choices.entries(requirement, pin: pin), id: \.self) { entry in
            Button(entry.label) {
                presentation.apply(entry.selection, choice: entry.choice, requirement: requirement, selection: selection)
            }
            .disabled(entry.disabled)
        }
        Divider()
        Button("Choose Model…") {
            presentation.picker = .init(requirement: requirement) { [weak presentation, requirement] choice in
                presentation?.apply(.specific(choice), choice: choice, requirement: requirement, selection: selection)
            }
        }
        Button("Model Settings…") {
            settingsTab = requirement.operation == .video ? AppSettingsView.videoTab : AppSettingsView.imageTab
            openSettings()
        }
    }

}

@MainActor
@Observable
final class MediaModelMenuPresentation {
    struct Picker: Identifiable {
        let id = UUID()
        let requirement: MediaRequirement
        let choose: (MediaChoice) -> Void
    }

    struct Consent {
        let requirement: MediaRequirement
        let choice: MediaChoice
        let confirm: () -> Void
    }

    var picker: Picker?
    var consent: Consent?

    func apply(_ entry: MediaSelection, choice: MediaChoice?, requirement: MediaRequirement, selection: Binding<MediaSelection>) {
        if let choice, MediaChoices.shared.needsRemoteConsent(choice, requirement) {
            consent = .init(requirement: requirement, choice: choice) { selection.wrappedValue = entry }
            return
        }
        selection.wrappedValue = entry
    }
}

/// Presents sheets and confirmations from the visible control, including for nested menu items.
struct MediaModelMenuPresenter: ViewModifier {
    @Bindable var presentation: MediaModelMenuPresentation

    func body(content: Content) -> some View {
        let choices = MediaChoices.shared
        let consent = presentation.consent
        let showingConsent = Binding(
            get: { presentation.consent != nil },
            set: { if !$0 { presentation.consent = nil } }
        )
        content
            .task { await choices.refreshAvailability() }
            .sheet(item: $presentation.picker) { picker in
                ChooseModelSheet(requirement: picker.requirement, choose: picker.choose)
            }
            .confirmationDialog("Send project media to \(consent.map { choices.source($0.choice) } ?? "a remote provider")?",
                                isPresented: showingConsent, titleVisibility: .visible) {
                Button("Use \(consent.map { choices.name($0.choice) } ?? "Remote Model")") {
                    consent?.confirm()
                    presentation.consent = nil
                }
                Button("Cancel", role: .cancel) { presentation.consent = nil }
            } message: {
                let job = consent?.requirement.operation.title.lowercased() ?? "media"
                Text("The last local \(job) job failed on this Mac. This job's prompts and pictures will be uploaded to the provider.")
            }
    }
}

/// A one-off choice for one job, from ready local models and configured remote models.
struct ChooseModelSheet: View {
    let requirement: MediaRequirement
    let choose: (MediaChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AppSettingsView.tabKey) private var settingsTab = "storage"

    var body: some View {
        let choices = MediaChoices.shared.compatibleChoices(requirement)
        NavigationStack {
            Group {
                if choices.isEmpty {
                    ContentUnavailableView {
                        Label("No Compatible Models", systemImage: "square.stack.3d.up.slash")
                    } description: {
                        Text("No ready model accepts this job's inputs for \(requirement.operation.title.lowercased()). Download a model and run its check in Models.")
                    } actions: {
                        Button("Open Models Settings") { settingsTab = AppSettingsView.modelsTab; openSettings(); dismiss() }
                    }
                } else {
                    Form {
                        Section {
                            ForEach(choices, id: \.self) { choice in
                                Button {
                                    choose(choice)
                                    dismiss()
                                } label: {
                                    LabeledContent {
                                        Text(MediaChoices.shared.source(choice)).foregroundStyle(.secondary)
                                    } label: {
                                        Label(MediaChoices.shared.name(choice), systemImage: choice.isLocal ? "desktopcomputer" : "cloud")
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } footer: {
                            Text("This choice applies to this screen only. Defaults stay in Settings.")
                        }
                    }
                    .formStyle(.grouped)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Choose Model")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .frame(width: 460, height: 420)
    }
}
