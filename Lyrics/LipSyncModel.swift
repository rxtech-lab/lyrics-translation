import CryptoKit
import Foundation
import MLX

/// Both released MuseTalk checkpoints use the same UNet architecture, VAE and Whisper encoder.
enum LipSyncModel: String, CaseIterable, Identifiable, Sendable {
    case museTalk15, museTalk10

    var id: Self { self }
    var title: String { self == .museTalk15 ? "MuseTalk 1.5" : "MuseTalk 1.0" }
    var checkpoint: LipSyncModelFile { self == .museTalk15 ? .unet : .unetV1 }
    var files: [LipSyncModelFile] { [checkpoint, .vae, .whisper, .features] }
}

enum LipSyncModelFile: String, CaseIterable, Sendable {
    case unet, unetV1, vae, whisper, features

    var downloadURL: URL {
        switch self {
        case .unet: URL(string: "https://huggingface.co/TMElyralab/MuseTalk/resolve/c9ac4cdcedcae22c186fbbf67261961e246c4760/musetalkV15/unet.pth")!
        case .unetV1: URL(string: "https://huggingface.co/TMElyralab/MuseTalk/resolve/c9ac4cdcedcae22c186fbbf67261961e246c4760/musetalk/pytorch_model.bin")!
        case .vae: URL(string: "https://huggingface.co/stabilityai/sd-vae-ft-mse/resolve/31f26fdeee1355a5c34592e401dd41e45d25a493/diffusion_pytorch_model.safetensors")!
        case .whisper: URL(string: "https://huggingface.co/openai/whisper-tiny/resolve/169d4a4341b33bc18d8881c4b69c2e104e1cc0af/model.safetensors")!
        case .features: URL(string: "https://huggingface.co/openai/whisper-tiny/resolve/169d4a4341b33bc18d8881c4b69c2e104e1cc0af/preprocessor_config.json")!
        }
    }
    var repository: String {
        switch self {
        case .unet, .unetV1: "TMElyralab/MuseTalk"
        case .vae: "stabilityai/sd-vae-ft-mse"
        case .whisper, .features: "openai/whisper-tiny"
        }
    }
    var digest: String {
        switch self {
        case .unet: "7ebf6c98c181e20838e4c0054e96e944ac60d5d692cc01db42839fe11b787007"
        case .unetV1: "0ee7d5ea03ea75d8dca50ea7a76df791e90633687a135c4a69393abfc0475ffe"
        case .vae: "a1d993488569e928462932c8c38a0760b874d166399b14414135bd9c42df5815"
        case .whisper: "7ebd0e69e78190ffe1438491fa05cc1f5c1aa3a4c4db3bc1723adbb551ea2395"
        case .features: "9b5cd03a36fbb8a627c64d98a5b5b126ead95a77720723944487311f0110b666"
        }
    }
    var bytes: Int64 {
        switch self {
        case .unet: 3_400_074_924
        case .unetV1: 3_400_076_549
        case .vae: 334_643_276
        case .whisper: 151_061_672
        case .features: 184_990
        }
    }
    /// The file kept on this Mac. The UNet checkpoint is converted to half-precision safetensors once.
    var filename: String {
        switch self {
        case .unet: "musetalk-v15-unet-f16.safetensors"
        case .unetV1: "musetalk-v1-unet-f16.safetensors"
        case .vae: "sd-vae-ft-mse.safetensors"
        case .whisper: "whisper-tiny.safetensors"
        case .features: "whisper-tiny-preprocessor.json"
        }
    }
    var title: String {
        switch self {
        case .unet: "MuseTalk 1.5 UNet"
        case .unetV1: "MuseTalk 1.0 UNet"
        case .vae: "Stable Diffusion VAE"
        case .whisper: "Whisper tiny"
        case .features: "Whisper audio features"
        }
    }

    var localNames: [String] { [filename, filename + ".source", filename + ".preparing.safetensors", rawValue + ".download"] }
}

/// Downloads, verifies and loads the lip sync models in Application Support.
@MainActor @Observable final class LipSyncModelStore {
    static let shared = LipSyncModelStore()
    nonisolated static let directory = SharedModelStorage.directory("LipSync", legacy: URL.applicationSupportDirectory.appending(path: "LyricStudio/LipSyncModels"))

    enum Phase: Equatable {
        case idle
        case downloading(file: String, received: Int64, total: Int64)
        case preparing(String)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var selected: LipSyncModel
    private(set) var downloading: LipSyncModel?
    private(set) var diskBytes: Int64 = 0
    private(set) var verifiedFiles: Set<LipSyncModelFile> = []
    private(set) var partialBytesByFile: [LipSyncModelFile: Int64] = [:]
    private var presentFiles: Set<LipSyncModelFile> = []
    private let storage: URL
    private let defaults: UserDefaults
    private static let preference = "lipSyncVideoModel"
    private var activeRuns: [LipSyncModel: Int] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Downloads one file to a resumable staging path; replaced in tests.
    @ObservationIgnored var fetcher: @Sendable (URL, String, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void = { url, repo, destination, progress in
        try await HubDownload.fetch(url, repo: repo, to: destination, progress: progress)
    }
    /// Installs one downloaded file after verification; replaced in tests.
    @ObservationIgnored var installer: @Sendable (LipSyncModelFile, URL, URL) throws -> Void = { file, staging, destination in
        try LipSyncModelStore.install(file, from: staging, in: destination)
    }

    init(directory: URL = LipSyncModelStore.directory, defaults: UserDefaults = .standard) {
        storage = directory
        self.defaults = defaults
        selected = defaults.string(forKey: Self.preference).flatMap(LipSyncModel.init(rawValue:)) ?? .museTalk15
    }

    var isReady: Bool { isInstalled(selected) }

    func isInstalled(_ model: LipSyncModel) -> Bool {
        verifiedFiles.isSuperset(of: model.files)
    }

    func status(for model: LipSyncModel) -> String {
        if downloading == model { return "Installing…" }
        if isInstalled(model) { return "Installed" }
        guard hasDownload(for: model) else { return "Available to download" }
        let total = model.files.reduce(Int64(0)) { $0 + $1.bytes }
        let downloaded = downloadedBytes(for: model)
        guard total > 0, downloaded > 0 else { return "Partially installed" }
        let percent = (Double(min(downloaded, total)) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
        return "Partially installed · \(percent)"
    }

    func hasDownload(for model: LipSyncModel) -> Bool {
        if presentFiles.contains(model.checkpoint) { return true }
        // Shared files left by an interrupted or legacy installation can also be removed.
        return !presentFiles.isEmpty && !LipSyncModel.allCases.contains { presentFiles.contains($0.checkpoint) }
    }

    func partialBytes(for file: LipSyncModelFile) -> Int64 {
        _ = partialBytesByFile[file]
        let staging = storage.appending(path: file.rawValue + ".download")
        return (try? FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    func downloadedBytes(for model: LipSyncModel) -> Int64 {
        model.files.reduce(0) { sum, file in
            if verifiedFiles.contains(file) { return sum + file.bytes }
            return sum + min(file.bytes, partialBytes(for: file))
        }
    }

    func remainingBytes(for model: LipSyncModel) -> Int64 {
        model.files.filter { !verifiedFiles.contains($0) }
            .reduce(0) { $0 + max(0, $1.bytes - partialBytes(for: $1)) }
    }

    func select(_ model: LipSyncModel) {
        guard isInstalled(model) else { return }
        selected = model
        defaults.set(model.rawValue, forKey: Self.preference)
    }

    func refresh() {
        let files = (try? FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let names = Set(files.map(\.lastPathComponent))
        diskBytes = files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        presentFiles = Set(LipSyncModelFile.allCases.filter { !names.isDisjoint(with: $0.localNames) })
        verifiedFiles = Set(LipSyncModelFile.allCases.filter { Self.isInstalled($0, in: storage) })
        var partials: [LipSyncModelFile: Int64] = [:]
        for file in LipSyncModelFile.allCases {
            let staging = storage.appending(path: file.rawValue + ".download")
            if let size = (try? FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? NSNumber)?.int64Value, size > 0 {
                partials[file] = size
            }
        }
        partialBytesByFile = partials
        if !isReady, let first = LipSyncModel.allCases.first(where: isInstalled) { select(first) }
    }

    nonisolated static func installed(_ model: LipSyncModel = .museTalk15, in directory: URL = directory) -> Bool {
        model.files.allSatisfy { isInstalled($0, in: directory) }
    }

    func download(_ model: LipSyncModel) {
        guard task == nil else { return }
        refresh()
        guard !isInstalled(model) else { return }
        let missing = model.files.filter { !verifiedFiles.contains($0) }
        let total = model.files.reduce(Int64(0)) { $0 + $1.bytes }
        let fetcher = self.fetcher
        let installer = self.installer
        downloading = model
        phase = .preparing("Checking model files…")
        task = Task {
            defer { downloading = nil; task = nil; refresh() }
            do {
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                for file in missing {
                    try Task.checkCancellation()
                    let base = model.files.filter { $0 != file }.reduce(Int64(0)) { sum, other in
                        if verifiedFiles.contains(other) { return sum + other.bytes }
                        return sum + min(other.bytes, partialBytes(for: other))
                    }
                    let staging = storage.appending(path: file.rawValue + ".download")
                    var existing = partialBytes(for: file)
                    if existing > file.bytes {
                        try? FileManager.default.removeItem(at: staging)
                        existing = 0
                    }
                    let hasCompleteStaging = FileManager.default.fileExists(atPath: staging.path) && existing == file.bytes
                    phase = .downloading(file: file.title, received: base + min(file.bytes, existing), total: total)
                    if !hasCompleteStaging, !(try await SharedModelStorage.reuse(sha256: file.digest, size: file.bytes, at: staging)) {
                        try await fetcher(file.downloadURL, file.repository, staging) { written in
                            Task { @MainActor in
                                if case .downloading(let title, _, _) = self.phase, title == file.title {
                                    self.phase = .downloading(file: title, received: base + min(file.bytes, written), total: total)
                                }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    phase = .preparing("Verifying and preparing " + file.title + "…")
                    let destination = storage
                    let install = Task.detached(priority: .utility) { try installer(file, staging, destination) }
                    try await withTaskCancellationHandler { try await install.value } onCancel: { install.cancel() }
                    try? FileManager.default.removeItem(at: staging)
                    refresh()
                }
                phase = .idle
                AppNotifications.post(title: "Lip sync model ready", body: model.title)
            } catch {
                if Task.isCancelled { phase = .idle }
                else { phase = .failed(error.localizedDescription) }
            }
        }
    }

    func cancelDownload() { task?.cancel() }

    func beginRun(using model: LipSyncModel) { activeRuns[model, default: 0] += 1 }

    func endRun(using model: LipSyncModel) { activeRuns[model, default: 0] -= 1 }

    func canRemove(_ model: LipSyncModel) -> Bool {
        downloading == nil && activeRuns[model, default: 0] == 0
    }

    func remove(_ model: LipSyncModel) throws {
        guard canRemove(model) else { throw LipSyncError.model("This model is in use. Try again after the operation finishes.") }
        defer { refresh() }
        let keepShared = LipSyncModel.allCases.contains { $0 != model && presentFiles.contains($0.checkpoint) }
        let removing = keepShared ? [model.checkpoint] : model.files
        let manager = FileManager.default
        for name in removing.flatMap(\.localNames) {
            let url = storage.appending(path: name)
            if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        }
        if (try? manager.contentsOfDirectory(atPath: storage.path).isEmpty) == true { try manager.removeItem(at: storage) }
        phase = .idle
    }

    private nonisolated static func isInstalled(_ file: LipSyncModelFile, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: file.filename).path)
            && (try? String(contentsOf: directory.appending(path: file.filename + ".source"), encoding: .utf8)) == file.digest
    }

    nonisolated static func install(_ file: LipSyncModelFile, from staging: URL, in storage: URL) throws {
        let manager = FileManager.default
        let actual = (try manager.attributesOfItem(atPath: staging.path)[.size] as? NSNumber)?.int64Value ?? 0
        if actual < file.bytes {
            throw LipSyncError.model("\(file.title) stopped before finishing (\(LocalModelLibrary.size(actual)) of \(LocalModelLibrary.size(file.bytes))). Retry to continue.")
        }
        if actual > file.bytes {
            try? manager.removeItem(at: staging)
            throw LipSyncError.model("The downloaded \(file.title) has an unexpected size. Download it again.")
        }
        guard try sha256(of: staging) == file.digest else {
            try? manager.removeItem(at: staging)
            throw LipSyncError.model("The downloaded " + file.title + " could not be verified. Download it again.")
        }
        try Task.checkCancellation()
        let destination = storage.appending(path: file.filename)
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        switch file {
        case .unet, .unetV1: try convertCheckpoint(staging, to: destination)
        default: try manager.moveItem(at: staging, to: destination)
        }
        try file.digest.write(to: storage.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
        if manager.fileExists(atPath: staging.path) { try? manager.removeItem(at: staging) }
    }

    nonisolated static func sha256(of url: URL, progress: ((Int64) -> Void)? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var checked: Int64 = 0
        while let chunk = try handle.read(upToCount: 16 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
            checked += Int64(chunk.count)
            progress?(checked)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Rewrites MuseTalk's PyTorch checkpoint as half-precision safetensors, which MLX maps directly.
    nonisolated static func convertCheckpoint(_ source: URL, to destination: URL) throws {
        let checkpoint = try TorchCheckpoint(url: source)
        guard checkpoint.tensors.count == 686, checkpoint.tensors["conv_in.weight"]?.shape == [320, 8, 3, 3] else {
            throw LipSyncError.model("The lip sync model has an unexpected layout.")
        }
        var arrays: [String: MLXArray] = [:]
        for name in checkpoint.tensors.keys {
            try Task.checkCancellation()
            let array = try checkpoint.array(name, as: .float16)
            eval(array)
            arrays[name] = array
        }
        let staging = destination.appendingPathExtension("preparing.safetensors")
        defer { try? FileManager.default.removeItem(at: staging) }
        try MLX.save(arrays: arrays, url: staging)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}

/// The three networks, loaded for one lip sync run and released after it.
struct LipSyncModels: @unchecked Sendable {
    let whisper: WhisperEncoder
    let vae: LipSyncVAE
    let unet: MuseTalkUNet
    let melFilters: MLXArray

    static func load(_ model: LipSyncModel = .museTalk15, from directory: URL = LipSyncModelStore.directory) throws -> LipSyncModels {
        guard LipSyncModelStore.installed(model, in: directory) else { throw LipSyncError.model("Download " + model.title + " first.") }
        func file(_ model: LipSyncModelFile) -> URL { directory.appending(path: model.filename) }
        let unet = MuseTalkUNet(weights: LipSyncWeights(try loadArrays(url: file(model.checkpoint)), type: .float16))
        let vae = LipSyncVAE(weights: LipSyncWeights(try loadArrays(url: file(.vae)), type: .float16))
        let whisper = WhisperEncoder(weights: LipSyncWeights(try loadArrays(url: file(.whisper)), prefix: "model.encoder.", type: .float32))
        struct Features: Decodable { let mel_filters: [[Float]] }
        let filters = try JSONDecoder().decode(Features.self, from: Data(contentsOf: file(.features))).mel_filters
        guard filters.count == 80, filters.allSatisfy({ $0.count == 201 }) else { throw LipSyncError.model("The voice features file is invalid.") }
        return LipSyncModels(whisper: whisper, vae: vae, unet: unet, melFilters: MLXArray(filters.flatMap { $0 }, [80, 201]))
    }
}
