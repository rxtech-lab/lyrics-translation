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
    nonisolated static let directory = URL.applicationSupportDirectory.appending(path: "LyricStudio/LipSyncModels")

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
    private var presentFiles: Set<LipSyncModelFile> = []
    private let storage: URL
    private let defaults: UserDefaults
    private static let preference = "lipSyncVideoModel"
    private var activeRuns: [LipSyncModel: Int] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?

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
        return hasDownload(for: model) ? "Partially installed" : "Available to download"
    }

    func hasDownload(for model: LipSyncModel) -> Bool {
        if presentFiles.contains(model.checkpoint) { return true }
        // Shared files left by an interrupted or legacy installation can also be removed.
        return !presentFiles.isEmpty && !LipSyncModel.allCases.contains { presentFiles.contains($0.checkpoint) }
    }

    func remainingBytes(for model: LipSyncModel) -> Int64 {
        model.files.filter { !verifiedFiles.contains($0) }.reduce(0) { $0 + $1.bytes }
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
        let total = remainingBytes(for: model)
        downloading = model
        phase = .preparing("Checking model files…")
        task = Task {
            defer { downloading = nil; task = nil; refresh() }
            do {
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                var completed: Int64 = 0
                for file in missing {
                    try Task.checkCancellation()
                    phase = .downloading(file: file.title, received: completed, total: total)
                    let base = completed
                    let staging = storage.appending(path: file.rawValue + ".download")
                    defer { try? FileManager.default.removeItem(at: staging) }
                    try await LipSyncDownload.fetch(file.downloadURL, to: staging) { written in
                        Task { @MainActor in
                            if case .downloading(let title, let received, _) = self.phase, title == file.title {
                                self.phase = .downloading(file: title, received: max(received, base + min(file.bytes, written)), total: total)
                            }
                        }
                    }
                    try Task.checkCancellation()
                    phase = .preparing("Verifying and preparing " + file.title + "…")
                    let destination = storage
                    let install = Task.detached(priority: .utility) { try Self.install(file, from: staging, in: destination) }
                    try await withTaskCancellationHandler { try await install.value } onCancel: { install.cancel() }
                    completed += file.bytes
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
        guard try sha256(of: staging) == file.digest else {
            throw LipSyncError.model("The downloaded " + file.title + " could not be verified. Download it again.")
        }
        try Task.checkCancellation()
        let destination = storage.appending(path: file.filename)
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        switch file {
        case .unet, .unetV1: try convertCheckpoint(staging, to: destination)
        default: try manager.moveItem(at: staging, to: destination)
        }
        try file.digest.write(to: storage.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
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

/// A download written straight to disk, reporting the bytes received so far.
private final class LipSyncDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private let lock = NSLock()

    private init(destination: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    static func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let download = LipSyncDownload(destination: destination, progress: progress)
        let session = URLSession(configuration: .default, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.lock.withLock {
                    download.continuation = continuation
                    task.resume()
                    if Task.isCancelled { task.cancel() }
                }
            }
        } onCancel: {
            download.lock.withLock {
                if download.continuation != nil { task.cancel() }
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                throw LipSyncError.model("The lip sync model download failed. Check your connection and try again.")
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(()))
        } catch { finish(.failure(error)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}
