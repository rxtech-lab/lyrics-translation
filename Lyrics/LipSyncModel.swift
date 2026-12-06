import CryptoKit
import Foundation
import MLX

/// The open models behind on-device lip sync, pinned to exact files: MuseTalk v1.5 (MIT, commercial use allowed),
/// the Stable Diffusion VAE it paints with (sd-vae-ft-mse, MIT) and the Whisper tiny encoder it listens with (Apache 2.0).
enum LipSyncModelFile: String, CaseIterable, Sendable {
    case unet, vae, whisper, features

    var downloadURL: URL {
        switch self {
        case .unet: URL(string: "https://huggingface.co/TMElyralab/MuseTalk/resolve/c9ac4cdcedcae22c186fbbf67261961e246c4760/musetalkV15/unet.pth")!
        case .vae: URL(string: "https://huggingface.co/stabilityai/sd-vae-ft-mse/resolve/31f26fdeee1355a5c34592e401dd41e45d25a493/diffusion_pytorch_model.safetensors")!
        case .whisper: URL(string: "https://huggingface.co/openai/whisper-tiny/resolve/169d4a4341b33bc18d8881c4b69c2e104e1cc0af/model.safetensors")!
        case .features: URL(string: "https://huggingface.co/openai/whisper-tiny/resolve/169d4a4341b33bc18d8881c4b69c2e104e1cc0af/preprocessor_config.json")!
        }
    }
    var digest: String {
        switch self {
        case .unet: "7ebf6c98c181e20838e4c0054e96e944ac60d5d692cc01db42839fe11b787007"
        case .vae: "a1d993488569e928462932c8c38a0760b874d166399b14414135bd9c42df5815"
        case .whisper: "7ebd0e69e78190ffe1438491fa05cc1f5c1aa3a4c4db3bc1723adbb551ea2395"
        case .features: "9b5cd03a36fbb8a627c64d98a5b5b126ead95a77720723944487311f0110b666"
        }
    }
    var bytes: Int64 {
        switch self {
        case .unet: 3_400_074_924
        case .vae: 334_643_276
        case .whisper: 151_061_672
        case .features: 184_990
        }
    }
    /// The file kept on this Mac. The UNet checkpoint is converted to half-precision safetensors once.
    var filename: String {
        switch self {
        case .unet: "musetalk-v15-unet-f16.safetensors"
        case .vae: "sd-vae-ft-mse.safetensors"
        case .whisper: "whisper-tiny.safetensors"
        case .features: "whisper-tiny-preprocessor.json"
        }
    }
    var title: String {
        switch self {
        case .unet: "MuseTalk 1.5 UNet"
        case .vae: "Stable Diffusion VAE"
        case .whisper: "Whisper tiny"
        case .features: "Whisper audio features"
        }
    }

    static var downloadBytes: Int64 { allCases.reduce(0) { $0 + $1.bytes } }
}

/// Downloads, verifies and loads the lip sync models in Application Support.
@MainActor @Observable final class LipSyncModelStore {
    static let shared = LipSyncModelStore()
    nonisolated static let directory = URL.applicationSupportDirectory.appending(path: "LyricStudio/LipSyncModels")

    enum Phase: Equatable {
        case checking, missing, ready
        case downloading(file: String, received: Int64)
        case preparing(String)
        case failed(String)
    }

    private(set) var phase = Phase.checking
    private let storage: URL
    private(set) var diskBytes: Int64 = 0
    var activeRuns = 0

    init(directory: URL = LipSyncModelStore.directory) {
        storage = directory
    }

    var status: String {
        switch phase {
        case .checking: "Checking…"
        case .missing: diskBytes == 0 ? "Available to download" : "Partially installed"
        case .ready: "Installed"
        case .downloading: "Downloading…"
        case .preparing(let step): step
        case .failed(let message): message
        }
    }

    var isReady: Bool { phase == .ready }
    var isBusy: Bool {
        switch phase {
        case .downloading, .preparing: true
        default: false
        }
    }
    @ObservationIgnored private var task: Task<Void, Never>?

    func refresh() {
        guard !isBusy else { return }
        updateDiskUsage()
        phase = Self.installed(in: storage) ? .ready : .missing
    }

    nonisolated static func installed(in directory: URL = directory) -> Bool {
        LipSyncModelFile.allCases.allSatisfy { isInstalled($0, in: directory) }
    }

    func download() {
        guard task == nil, !isReady else { return }
        phase = .preparing("Checking model files…")
        task = Task {
            defer { updateDiskUsage(); task = nil }
            do {
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                let missing = LipSyncModelFile.allCases.filter { !Self.isInstalled($0, in: storage) }
                var completed = LipSyncModelFile.downloadBytes - missing.reduce(0) { $0 + $1.bytes }
                for file in missing {
                    try Task.checkCancellation()
                    phase = .downloading(file: file.title, received: completed)
                    let base = completed
                    let staging = storage.appending(path: file.rawValue + ".download")
                    defer { try? FileManager.default.removeItem(at: staging) }
                    try await LipSyncDownload.fetch(file.downloadURL, to: staging) { written in
                        Task { @MainActor in
                            if case .downloading(let title, let received) = self.phase, title == file.title {
                                self.phase = .downloading(file: title, received: max(received, base + min(file.bytes, written)))
                            }
                        }
                    }
                    try Task.checkCancellation()
                    phase = .preparing("Verifying \(file.title.lowercased())…")
                    let digest = try await Task.detached(priority: .utility) { try Self.sha256(of: staging) }.value
                    guard digest == file.digest else {
                        throw LipSyncError.model("The downloaded \(file.title.lowercased()) could not be verified. Download it again.")
                    }
                    let destination = storage.appending(path: file.filename)
                    try? FileManager.default.removeItem(at: destination)
                    if file == .unet {
                        phase = .preparing("Preparing the lip sync model for this Mac…")
                        try await Task.detached(priority: .utility) { try Self.convertCheckpoint(staging, to: destination) }.value
                    } else {
                        try FileManager.default.moveItem(at: staging, to: destination)
                    }
                    try file.digest.write(to: storage.appending(path: file.filename + ".source"), atomically: true, encoding: .utf8)
                    completed += file.bytes
                }
                phase = .ready
                AppNotifications.post(title: "Lip sync model ready", body: "Lip sync now runs on this Mac.")
            } catch is CancellationError {
                phase = .missing
            } catch let error as URLError where error.code == .cancelled {
                phase = .missing
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() { task?.cancel() }

    func remove() throws {
        guard !isBusy, activeRuns == 0 else { throw LipSyncError.model("The models are in use. Try again after lip sync finishes.") }
        if FileManager.default.fileExists(atPath: storage.path) { try FileManager.default.removeItem(at: storage) }
        refresh()
    }

    private func updateDiskUsage() {
        let files = (try? FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        diskBytes = files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private nonisolated static func isInstalled(_ file: LipSyncModelFile, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: file.filename).path)
            && (try? String(contentsOf: directory.appending(path: file.filename + ".source"), encoding: .utf8)) == file.digest
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 16 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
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
        let staging = destination.deletingLastPathComponent().appending(path: UUID().uuidString + ".safetensors")
        defer { try? FileManager.default.removeItem(at: staging) }
        try MLX.save(arrays: arrays, url: staging)
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}

/// The three networks, loaded for one lip sync run and released after it.
struct LipSyncModels: @unchecked Sendable {
    let whisper: WhisperEncoder
    let vae: LipSyncVAE
    let unet: MuseTalkUNet
    let melFilters: MLXArray

    static func load(from directory: URL = LipSyncModelStore.directory) throws -> LipSyncModels {
        guard LipSyncModelStore.installed(in: directory) else { throw LipSyncError.model("Download the lip sync model first.") }
        func file(_ model: LipSyncModelFile) -> URL { directory.appending(path: model.filename) }
        let unet = MuseTalkUNet(weights: LipSyncWeights(try loadArrays(url: file(.unet)), type: .float16))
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
                download.lock.withLock { download.continuation = continuation }
                task.resume()
            }
        } onCancel: { task.cancel() }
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
