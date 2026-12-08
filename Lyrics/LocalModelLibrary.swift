import CryptoKit
import Foundation

/// The kinds of work a model is listed under in Settings → Models.
enum LocalModelGroup: String, Codable, CaseIterable, Identifiable, Sendable {
    case image, video, lipSync, upscaling
    var id: Self { self }
    var title: String {
        switch self {
        case .image: "Image Generation"
        case .video: "Video Generation"
        case .lipSync: "Lip Sync"
        case .upscaling: "Upscaling"
        }
    }
    var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .lipSync: "mouth"
        case .upscaling: "arrow.up.left.and.arrow.down.right"
        }
    }

    /// Hugging Face pipeline tags that belong to each group.
    static func from(pipelineTag: String?, tags: [String] = []) -> LocalModelGroup? {
        switch pipelineTag {
        case "text-to-image", "image-to-image": .image
        case "text-to-video", "image-to-video": .video
        default:
            if tags.contains("text-to-video") || tags.contains("image-to-video") { .video }
            else if tags.contains("text-to-image") || tags.contains("image-to-image") { .image }
            else { nil }
        }
    }
}

/// Generation operations whose readiness is tracked separately.
enum MediaOperation: String, Codable, CaseIterable, Identifiable, Sendable {
    case textToImage, referenceImage, refineFrame, video
    var id: Self { self }
    var title: String {
        switch self {
        case .textToImage: "Text to image"
        case .referenceImage: "Reference-guided image"
        case .refineFrame: "Frame refinement"
        case .video: "Video generation"
        }
    }
    /// The short reason shown when a model cannot run this operation.
    var inability: String {
        switch self {
        case .textToImage: "Cannot generate images"
        case .referenceImage: "Cannot use reference pictures"
        case .refineFrame: "Cannot refine frames"
        case .video: "Cannot generate video"
        }
    }
    var group: LocalModelGroup { self == .video ? .video : .image }
}

/// Inputs a job sends to its model, beyond the text prompt.
enum MediaInput: String, Codable, CaseIterable, Sendable {
    /// One or more pictures that guide a new image.
    case referenceImage
    /// The picture a clip must start from.
    case startFrame
}

/// A model on this Mac: a repository at a fixed commit and the files of one variant.
struct LocalModelRef: Codable, Hashable, Sendable {
    var repo: String
    var revision: String
    var variant: String

    var id: String { "\(repo)@\(revision)#\(variant)" }
    var shortRevision: String { String(revision.prefix(7)) }
    var digest: String { SHA256.hash(data: Data(id.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined() }
}

/// Where a model's files are on disk. Files are stored once by content, so two models that share one use one copy.
struct LocalModelFile: Codable, Hashable, Sendable {
    var path: String
    var size: Int64?
    var sha256: String?
    /// `repo@revision` identifies the download source and keys files without an LFS digest.
    var origin = ""

    func downloadSource(fallback ref: LocalModelRef) -> (repo: String, revision: String) {
        let parts = origin.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return (ref.repo, ref.revision) }
        return (String(parts[0]), String(parts[1]))
    }
    /// The stored file's name: the LFS digest, or the repository revision and path for small Git files.
    /// The checksum, or the size when the Hub publishes none.
    var integrityKey: String { sha256 ?? "size:\(size ?? -1)" }

    var blob: String {
        if let sha256 { return sha256 }
        return "git-" + SHA256.hash(data: Data((origin + "/" + path).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// The result of the last offline check of one operation.
struct OperationReadiness: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case ready, failed, cancelled }
    var state: State
    /// Model revision, engine version and mapping the check ran with. A change makes the result stale.
    var key: String
    var reason: String?
    var checked = Date()
    var seconds: Double?
    var peakMemory: UInt64?
    var macOS = ProcessInfo.processInfo.operatingSystemVersionString
}

struct LocalModelRecord: Codable, Identifiable, Equatable, Sendable {
    var ref: LocalModelRef
    var group: LocalModelGroup
    var title: String
    var pipelineTag: String?
    var gated: Bool
    var files: [LocalModelFile]
    var hasCard: Bool
    var added = Date()
    var installed: Bool = false
    var mapping: EngineMapping?
    var readiness: [MediaOperation: OperationReadiness] = [:]
    /// Why the last download stopped, kept so Models can show it with Retry.
    var downloadProblem: String?
    /// Set when files that were verified changed or disappeared. Readiness is cleared until the files are repaired and checked again.
    var integrityProblem: String?
    /// Why the agent could not find a mapping, shown until it is mapped again.
    var mappingBlocker: String?

    var id: String { ref.id }
    var source: URL { HuggingFaceHub.base.appending(path: "\(ref.repo)/tree/\(ref.revision)") }
    var downloadBytes: Int64 { files.reduce(0) { $0 + ($1.size ?? 0) } }
    var hasUnknownSizes: Bool { files.contains { $0.size == nil } }
    /// Display name, e.g. "FLUX.1-schnell".
    var name: String { title }
}

/// A variant of a repository: the files one engine configuration needs.
struct LocalModelPlan: Identifiable, Hashable, Sendable {
    var name: String
    var files: [LocalModelFile]
    var mapping: EngineMapping?
    var note: String?
    var id: String { name }
    var bytes: Int64 { files.reduce(0) { $0 + ($1.size ?? 0) } }
}

enum LocalModelPlanner {
    static let documentation: Set<String> = ["md", "txt", "png", "jpg", "jpeg", "gif", "webp", "mp4", "pdf", "ds_store"]
    static let weights: Set<String> = ["safetensors", "gguf", "pth", "ckpt", "bin", "pt"]
    static let miniMaxH3Repository = "MiniMaxAI/MiniMax-H3"
    static let miniMaxH3GGUFRepository = "leejet/MiniMax-H3-GGUF"
    static let miniMaxH3Variant = "MiniMax H3 FL2VA · Q4_K_M"

    // These companion files come from the pinned sd-cli release's MiniMax H3 setup guide.
    private static let miniMaxH3Companions: [(EngineMapping.Flag, LocalModelFile)] = [
        (.llm, .init(path: "text_encoders/p-h3-image_text_encoder_int8_convrot.safetensors", size: 5_120_870_504,
                     sha256: "fb42c9ff0597e61729475d0b48b69b591ffe06d0b442a79dde22b14fadbe1c0f",
                     origin: "PrunaAI/P-Image-OSS-Comfy@177745a635feb2f0adf3db3693297cb63fea3dda")),
        (.vae, .init(path: "vae/minimax_h3_sol_vae_int8_convrot.safetensors", size: 1_988_306_504,
                     sha256: "a742069ba173bc3aba64cf8d8289d073e0818f2753f2fc2768f0342645089682",
                     origin: "Comfy-Org/MiniMax-H3@4b53a35191437de05370da548e59aeabe2a5a09a")),
        (.audioVAE, .init(path: "vae/minimax_h3_audio_vae_fp32.safetensors", size: 605_254_808,
                          sha256: "8e505d95dd1561d47abd43d4238fd40d9bb1ae9e147ed0a4cba778d76ae4db48",
                          origin: "Comfy-Org/MiniMax-H3@4b53a35191437de05370da548e59aeabe2a5a09a")),
    ]

    /// The original Diffusers release is distinct from the standalone weights documented for sd-cli.
    static func isOriginalMiniMaxH3Checkpoint(repo: String, files: [LocalModelFile]) -> Bool {
        guard repo.caseInsensitiveCompare(miniMaxH3Repository) == .orderedSame else { return false }
        let transformerFolders = ["transformer/", "transformer_ref/", "FL2VA/transformer/", "Ref2VA/transformer/"]
        return files.contains { file in
            file.path.hasSuffix(".safetensors") && transformerFolders.contains { file.path.hasPrefix($0) }
        }
    }

    /// Variants a repository offers. Built-in mappings come first, then one per standalone weight file, then the whole repository.
    static func variants(of repository: HubRepository) -> [LocalModelPlan] {
        let origin = "\(repository.id)@\(repository.revision)"
        func local(_ entry: HubFile) -> LocalModelFile { LocalModelFile(path: entry.path, size: entry.size, sha256: entry.sha256, origin: origin) }
        func file(_ path: String) -> LocalModelFile? { repository.files.first { $0.path == path }.map(local) }
        var plans: [LocalModelPlan] = []
        if repository.id.caseInsensitiveCompare(miniMaxH3GGUFRepository) == .orderedSame,
           let transformer = file("minimax_h3_fl2va_pruned-Q4_K_M.gguf"), transformer.sha256 != nil {
            let components = [EngineMapping.Component(flag: .diffusionModel, file: transformer.path)]
                + miniMaxH3Companions.map { .init(flag: $0.0, file: $0.1.path) }
            // The bundled 4B encoder hits a Metal crash with the pinned engine. Run only the encoder on CPU.
            let mapping = EngineMapping(components: components,
                                        settings: .init(steps: 20, cfgScale: 1, fps: 24, clipOnCPU: true, offloadToCPU: true),
                                        operations: [.video], inputs: [.startFrame], origin: .builtIn("MiniMax H3 FL2VA"),
                                        videoFormat: .miniMaxH3)
            plans.append(LocalModelPlan(name: miniMaxH3Variant, files: [transformer] + miniMaxH3Companions.map { $0.1 },
                                        mapping: mapping, note: "Text or first frame to video with audio. Includes the text encoder and both VAEs."))
        }
        for known in EngineMapping.builtIn(for: repository) {
            let files = known.requiredPaths.compactMap(file)
            if files.count == known.requiredPaths.count {
                plans.append(LocalModelPlan(name: known.variantName, files: files, mapping: known.mapping, note: known.note))
            }
        }
        // MiniMax publishes two independent checkpoints. Each task family uses the root index and its own directory.
        if repository.id.caseInsensitiveCompare(miniMaxH3Repository) == .orderedSame, let index = file("model_index.json") {
            for family in ["FL2VA", "Ref2VA"] {
                let entries = repository.files.filter { $0.path.hasPrefix(family + "/") }
                if entries.contains(where: { $0.path == family + "/model_index.json" }),
                   entries.contains(where: { $0.path.hasSuffix(".safetensors") }) {
                    plans.append(LocalModelPlan(name: family, files: [index] + entries.map(local),
                                                note: "MiniMax H3 " + family + " checkpoint."))
                }
            }
        }
        let relevant = repository.files.filter { entry in
            let ext = (entry.path as NSString).pathExtension.lowercased()
            return !documentation.contains(ext) && !entry.path.hasPrefix(".") && !entry.path.contains("/.")
                && !(entry.path as NSString).lastPathComponent.hasPrefix(".")
        }
        let standalone = relevant.filter { entry in
            !entry.path.contains("/") && ["gguf", "safetensors"].contains((entry.path as NSString).pathExtension.lowercased())
        }
        // Several root weights usually mean quantizations of the same model.
        if standalone.count > 1 {
            let support = relevant.filter { !weights.contains(($0.path as NSString).pathExtension.lowercased()) }
            for weight in standalone where !plans.contains(where: { $0.name == weight.path }) {
                let files = ([weight] + support).map(local)
                plans.append(LocalModelPlan(name: weight.path, files: files))
            }
        }
        let all = relevant.map(local)
        if !all.isEmpty, !plans.contains(where: { Set($0.files) == Set(all) }) {
            plans.append(LocalModelPlan(name: "Full repository", files: all, note: "Every model file in the repository."))
        }
        return plans
    }
}

/// Samples newly transferred bytes, excluding the initial offset of a resumed file.
struct TransferRate {
    private var sample: (bytes: Int64, time: ContinuousClock.Instant)?
    private var previous: (bytes: Int64, time: ContinuousClock.Instant)?
    private(set) var bytesPerSecond: Int64?

    @discardableResult
    mutating func record(_ bytes: Int64, at time: ContinuousClock.Instant = .now) -> Bool {
        if let previous, time < previous.time { return false }
        defer { previous = (bytes, time) }
        guard let sample, let previous, bytes >= previous.bytes else {
            self.sample = (bytes, time)
            bytesPerSecond = nil
            return true
        }
        let elapsed = sample.time.duration(to: time)
        guard elapsed >= .milliseconds(500) else { return true }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        bytesPerSecond = Int64(Double(bytes - sample.bytes) / seconds)
        self.sample = (bytes, time)
        return true
    }
}

struct ModelFileVerification: Equatable, Sendable {
    var checked: Int64 = 0
    let total: Int64?

    init(_ url: URL) {
        total = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }
}

/// Models on this Mac: what is installed, what is downloading, and which operations are ready.
@MainActor @Observable final class LocalModelLibrary {
    static let shared = LocalModelLibrary()
    nonisolated static let root = URL.applicationSupportDirectory.appending(path: "LyricStudio/Models")

    enum Activity: Equatable {
        case downloading(file: String, received: Int64, total: Int64?, bytesPerSecond: Int64? = nil)
        case verifying(file: String, ModelFileVerification)
        case preparing(String)
        case checking(MediaOperation, String)
        case mapping(String)
    }

    private(set) var records: [LocalModelRecord] = []
    private(set) var activity: [String: Activity] = [:]
    /// Models whose removal waits for running jobs to release their files.
    private(set) var pendingRemoval: Set<String> = []
    private(set) var availableBytes: Int64?
    private(set) var blobBytes: [String: Int64] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// One writer per shared file: models that need the same blob wait on the same transfer.
    private struct BlobWaiter {
        let continuation: CheckedContinuation<Void, Error>
        let path: String
        let base: Int64
        let total: Int64?
    }

    private struct BlobJob {
        var file: LocalModelFile
        var url: URL
        var repo: String
        var task: Task<Void, Never>?
        var waiters: [String: BlobWaiter] = [:]
        var generation = UUID()
        var verification: ModelFileVerification?
        var rate = TransferRate()
    }
    @ObservationIgnored private var blobJobs: [String: BlobJob] = [:]
    /// Downloads one file to a partial path; replaced in tests.
    @ObservationIgnored var fetcher: @Sendable (URL, String, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void = { url, repo, destination, progress in
        try await HubDownload.fetch(url, repo: repo, to: destination, progress: progress)
    }
    /// Free space on the volume that holds the models; replaced in tests.
    @ObservationIgnored var spaceProvider: () -> Int64? = {
        (try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
    @ObservationIgnored private var users: [String: Int] = [:]
    @ObservationIgnored let storage: URL
    @ObservationIgnored private var lastCards: [String: String] = [:]

    init(root: URL = LocalModelLibrary.root) {
        storage = root
        load()
    }

    var blobs: URL { storage.appending(path: "blobs") }
    var prepared: URL { storage.appending(path: "prepared") }
    private var index: URL { storage.appending(path: "library.json") }
    private var cards: URL { storage.appending(path: "cards") }

    func record(_ ref: LocalModelRef) -> LocalModelRecord? { records.first { $0.ref == ref } }
    func record(id: String) -> LocalModelRecord? { records.first { $0.id == id } }

    /// Both prompt-only and first-frame jobs use this same quantized video package.
    var miniMaxH3Package: LocalModelRecord? {
        let matches = records.filter {
            $0.ref.repo.caseInsensitiveCompare(LocalModelPlanner.miniMaxH3GGUFRepository) == .orderedSame
                && $0.ref.variant == LocalModelPlanner.miniMaxH3Variant && !pendingRemoval.contains($0.id)
        }
        return matches.filter(\.installed).max { $0.added < $1.added } ?? matches.max { $0.added < $1.added }
    }
    func isBusy(_ id: String) -> Bool { activity[id] != nil }
    func isInUse(_ id: String) -> Bool { users[id, default: 0] > 0 }

    // MARK: Persistence

    private func load() {
        records = (try? Data(contentsOf: index)).flatMap { try? JSONDecoder().decode([LocalModelRecord].self, from: $0) } ?? []
        var migrated = false
        for i in records.indices {
            if records[i].mapping == nil, records[i].group == .image,
               let known = EngineMapping.miniMaxH3Image(repo: records[i].ref.repo, paths: Set(records[i].files.map(\.path))) {
                records[i].mapping = known.mapping
                records[i].mappingBlocker = nil
                records[i].readiness.removeAll()
                migrated = true
                continue
            }
            // Earlier built-in H3 video installations retained their Metal encoder setting.
            guard var mapping = records[i].mapping, mapping.videoFormat == .miniMaxH3,
                  case .builtIn = mapping.origin, !mapping.settings.clipOnCPU else { continue }
            mapping.settings.clipOnCPU = true
            records[i].mapping = mapping
            records[i].readiness.removeAll()
            migrated = true
        }
        refresh()
        if migrated { persist() }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: index, options: .atomic)
        } catch {}
    }

    /// Re-reads installed files and free space. A record is Installed only while every required file is verified.
    func refresh() {
        var sizes: [String: Int64] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: blobs.path)) ?? [] where !name.hasSuffix(".ok") && !name.hasSuffix(".part") {
            let url = blobs.appending(path: name)
            sizes[name] = Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        blobBytes = sizes
        var changed = false
        for index in records.indices {
            let record = records[index]
            let problem = integrityProblem(record)
            let installed = problem == nil
            if record.installed, !installed, blobJobs.isEmpty || !record.files.contains(where: { blobJobs[$0.blob] != nil }) {
                // Verified files changed since the last check: the old results no longer describe them.
                records[index].readiness = [:]
                records[index].integrityProblem = problem
                changed = true
            } else if installed, record.integrityProblem != nil {
                records[index].integrityProblem = nil
                changed = true
            }
            records[index].installed = installed
        }
        if changed { persist() }
        availableBytes = spaceProvider()
    }

    /// Why a record's files are not usable as verified, or nil when every download and prepared output is intact.
    func integrityProblem(_ record: LocalModelRecord) -> String? {
        if let file = record.files.first(where: { !verified($0) }) {
            let exists = FileManager.default.fileExists(atPath: blobURL(file).path)
            return exists ? "\(file.path) changed on disk since it was verified." : "\(file.path) is missing."
        }
        if let step = record.mapping?.preparations.first(where: { !preparedIntact($0, record) }) {
            return "The prepared file \(step.output) is missing or changed."
        }
        return nil
    }

    func preparedURL(_ output: String, _ record: LocalModelRecord) -> URL { prepared.appending(path: record.ref.digest).appending(path: output) }

    func preparedIntact(_ step: EngineMapping.Preparation, _ record: LocalModelRecord) -> Bool {
        IntegrityMarker.matches(preparedURL(step.output, record), key: step.fingerprint)
    }

    nonisolated func blobURL(_ file: LocalModelFile) -> URL { storage.appending(path: "blobs/\(file.blob)") }

    /// The file is on disk with the size and modification date recorded when its checksum passed.
    func verified(_ file: LocalModelFile) -> Bool {
        IntegrityMarker.matches(blobURL(file), key: file.integrityKey, expectedSize: file.size)
    }

    /// Catalog views also observe blobs installed by another package.
    func hasDownloaded(_ file: LocalModelFile) -> Bool {
        blobBytes[file.blob] != nil && verified(file)
    }

    /// Bytes a cancelled download already wrote for `file`.
    func partialBytes(_ file: LocalModelFile) -> Int64 {
        let url = blobURL(file).appendingPathExtension("part")
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Bytes still to fetch for `files`: shared files already on this Mac and bytes a cancelled download kept count as done.
    func remainingBytes(_ files: [LocalModelFile]) -> Int64 {
        Set(files.filter { !verified($0) }).reduce(0) { $0 + max(0, ($1.size ?? 0) - partialBytes($1)) }
    }

    /// Space the preparation steps still need: each output is about as large as its inputs.
    func preparationBytes(_ record: LocalModelRecord) -> Int64 {
        guard let mapping = record.mapping else { return 0 }
        let sizes = Dictionary(record.files.map { ($0.path, $0.size ?? 0) }, uniquingKeysWith: { first, _ in first })
        return mapping.preparations.filter { !preparedIntact($0, record) }.reduce(0) { total, step in
            total + step.inputs.reduce(0) { $0 + (sizes[$1] ?? 0) }
        }
    }

    /// Space a download needs before it starts: what is left to fetch plus the prepared files.
    func requiredSpace(_ record: LocalModelRecord) -> Int64 { remainingBytes(record.files) + preparationBytes(record) }

    /// Disk space used by a record's files and the files prepared from them.
    func installedBytes(_ record: LocalModelRecord) -> Int64 {
        Set(record.files.map(\.blob)).reduce(0) { $0 + (blobBytes[$1] ?? 0) } + preparedBytes(record)
    }

    func preparedBytes(_ record: LocalModelRecord) -> Int64 {
        let folder = prepared.appending(path: record.ref.digest)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) }
    }

    /// Space a removal frees: files no other model uses, plus prepared copies.
    func reclaimableBytes(_ record: LocalModelRecord) -> Int64 {
        let shared = Set(records.filter { $0.id != record.id }.flatMap { $0.files.map(\.blob) })
        return Set(record.files.map(\.blob)).subtracting(shared).reduce(0) { $0 + (blobBytes[$1] ?? 0) } + preparedBytes(record)
    }

    /// Other models that keep some of this record's files.
    func sharingModels(_ record: LocalModelRecord) -> [LocalModelRecord] {
        let mine = Set(record.files.map(\.blob))
        return records.filter { $0.id != record.id && !mine.isDisjoint(with: $0.files.map(\.blob)) }
    }

    /// model_index.json or config.json at the record's revision.
    func configuration(for record: LocalModelRecord) -> String? {
        if let saved = try? String(contentsOf: cards.appending(path: record.ref.digest + ".config.json"), encoding: .utf8) { return saved }
        return record.files.first { $0.path == "model_index.json" || $0.path == "config.json" }
            .flatMap { try? String(contentsOf: blobURL($0), encoding: .utf8) }
    }

    func card(for record: LocalModelRecord) -> String? {
        if let cached = lastCards[record.id] { return cached }
        let text = try? String(contentsOf: cards.appending(path: record.ref.digest + ".md"), encoding: .utf8)
        if let text { lastCards[record.id] = text }
        return text
    }

    // MARK: Adding and downloading

    /// Adds a model to the library and starts its download. The README is saved for offline reading.
    @discardableResult
    func add(_ repository: HubRepository, plan: LocalModelPlan, group: LocalModelGroup) -> LocalModelRecord {
        let ref = LocalModelRef(repo: repository.id, revision: repository.revision, variant: plan.name)
        if let existing = record(ref) {
            download(existing.id)
            return existing
        }
        let title = repository.id.split(separator: "/").last.map(String.init) ?? repository.id
        let modelGroup = plan.mapping.map { $0.isVideo ? LocalModelGroup.video : .image } ?? group
        let record = LocalModelRecord(ref: ref, group: modelGroup, title: plan.name == "Full repository" || plan.mapping != nil ? title : "\(title) · \(plan.name)",
                                      pipelineTag: repository.pipelineTag, gated: repository.gated, files: plan.files,
                                      hasCard: repository.card != nil, mapping: plan.mapping)
        if let card = repository.card {
            try? FileManager.default.createDirectory(at: cards, withIntermediateDirectories: true)
            try? card.write(to: cards.appending(path: ref.digest + ".md"), atomically: true, encoding: .utf8)
            lastCards[record.id] = card
        }
        // The configuration at this revision is kept for mapping, even when the variant does not download it.
        if let configuration = repository.configuration {
            try? FileManager.default.createDirectory(at: cards, withIntermediateDirectories: true)
            try? configuration.write(to: cards.appending(path: ref.digest + ".config.json"), atomically: true, encoding: .utf8)
        }
        records.append(record)
        persist()
        download(record.id)
        return record
    }

    func download(_ id: String) {
        guard tasks[id] == nil, let record = record(id: id) else { return }
        refresh()
        let missing = record.files.filter { !verified($0) }
        let unknown = missing.contains { $0.size == nil }
        let needed = requiredSpace(record)
        if !unknown, let available = availableBytes, needed > available {
            let preparation = preparationBytes(record)
            let detail = preparation > 0 ? " (\(Self.size(needed - preparation)) to download and \(Self.size(preparation)) to prepare)" : ""
            update(id) { $0.downloadProblem = "Not enough space: \(Self.size(needed)) needed\(detail), \(Self.size(available)) available. Free space on this Mac, then retry." }
            return
        }
        update(id) { $0.downloadProblem = nil }
        let total: Int64? = unknown ? nil : remainingBytes(record.files)
        tasks[id] = Task {
            defer { tasks[id] = nil; activity[id] = nil; refresh(); persist() }
            do {
                try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
                var completed: Int64 = 0
                for file in missing {
                    try Task.checkCancellation()
                    guard !verified(file) else { continue }
                    let size = max(0, (file.size ?? 0) - partialBytes(file))
                    let source = file.downloadSource(fallback: record.ref)
                    try await fetchBlob(file, repo: source.repo, revision: source.revision, for: id, received: completed, total: total)
                    completed += size
                }
                refresh()
                if let current = self.record(id: id), let mapping = current.mapping, !mapping.preparations.isEmpty {
                    activity[id] = .preparing("Preparing files for \(mapping.engine.title)…")
                    try await prepare(id)
                }
                AppNotifications.post(title: "Model downloaded", body: record.title)
            } catch is CancellationError {
                update(id) { $0.downloadProblem = "Download cancelled. Downloaded files are kept; Retry continues where it stopped." }
            } catch {
                if Task.isCancelled { update(id) { $0.downloadProblem = "Download cancelled. Downloaded files are kept; Retry continues where it stopped." } }
                else { update(id) { $0.downloadProblem = error.localizedDescription } }
            }
        }
    }

    func cancel(_ id: String) { tasks[id]?.cancel() }

    /// Fetches one shared file. Models needing the same blob wait on one transfer; cancelling one model leaves the others' transfer running.
    private func fetchBlob(_ file: LocalModelFile, repo: String, revision: String, for id: String, received: Int64, total: Int64?) async throws {
        let blob = file.blob
        // A changed file whose checksum still matches only needs a new marker.
        if let sha = file.sha256, FileManager.default.fileExists(atPath: blobURL(file).path) {
            let url = blobURL(file)
            let verification = ModelFileVerification(url)
            activity[id] = .verifying(file: file.path, verification)
            let check = Task.detached(priority: .utility) {
                try LipSyncModelStore.sha256(of: url) { checked in
                    Task { @MainActor in self.reportVerification(id, path: file.path, checked: checked) }
                }
            }
            let actual = try? await withTaskCancellationHandler { try await check.value } onCancel: { check.cancel() }
            try Task.checkCancellation()
            if actual == sha {
                try IntegrityMarker.write(url, key: file.integrityKey)
                return
            }
        }
        let base = received - partialBytes(file)
        activity[id] = .downloading(file: file.path, received: received, total: total)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if blobJobs[blob] == nil {
                    blobJobs[blob] = BlobJob(file: file, url: HuggingFaceHub.fileURL(repo, revision: revision, path: file.path), repo: repo)
                    startBlobJob(blob)
                }
                blobJobs[blob]?.waiters[id] = BlobWaiter(continuation: continuation, path: file.path, base: base, total: total)
                if let verification = blobJobs[blob]?.verification {
                    activity[id] = .verifying(file: file.path, verification)
                }
            }
        } onCancel: {
            Task { @MainActor in self.leaveBlob(blob, id) }
        }
    }

    private func startBlobJob(_ blob: String) {
        guard let job = blobJobs[blob] else { return }
        let file = job.file, url = job.url, repo = job.repo, fetcher = fetcher, generation = job.generation
        let destination = blobURL(file), partial = destination.appendingPathExtension("part")
        blobJobs[blob]?.task = Task {
            let result: Result<Void, Error>
            do {
                try await fetcher(url, repo, partial) { written in
                    let time = ContinuousClock.now
                    Task { @MainActor in self.reportBlobProgress(blob, generation: generation, written: written, at: time) }
                }
                try Task.checkCancellation()
                let verification = ModelFileVerification(partial)
                blobJobs[blob]?.verification = verification
                for (id, waiter) in blobJobs[blob]?.waiters ?? [:] { activity[id] = .verifying(file: waiter.path, verification) }
                let install = Task.detached(priority: .utility) {
                    try Self.install(file, from: partial, to: destination) { checked in
                        Task { @MainActor in self.reportBlobVerification(blob, generation: generation, checked: checked) }
                    }
                }
                try await withTaskCancellationHandler { try await install.value } onCancel: { install.cancel() }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            finishBlobJob(blob, result)
        }
    }

    private func reportBlobProgress(_ blob: String, generation: UUID, written: Int64, at time: ContinuousClock.Instant) {
        guard var job = blobJobs[blob], job.generation == generation, job.verification == nil,
              job.rate.record(written, at: time) else { return }
        blobJobs[blob] = job
        for (id, waiter) in job.waiters {
            activity[id] = .downloading(file: waiter.path, received: max(0, waiter.base + written),
                                        total: waiter.total, bytesPerSecond: job.rate.bytesPerSecond)
        }
    }

    private func reportBlobVerification(_ blob: String, generation: UUID, checked: Int64) {
        guard let job = blobJobs[blob], job.generation == generation, let verification = job.verification,
              checked > verification.checked else { return }
        blobJobs[blob]?.verification?.checked = checked
        for (id, waiter) in job.waiters { reportVerification(id, path: waiter.path, checked: checked) }
    }

    private func reportVerification(_ id: String, path: String, checked: Int64) {
        guard case .verifying(let current, var verification) = activity[id], current == path, checked > verification.checked else { return }
        verification.checked = checked
        activity[id] = .verifying(file: path, verification)
    }

    private func finishBlobJob(_ blob: String, _ result: Result<Void, Error>) {
        guard var job = blobJobs[blob] else { return }
        if case .failure(let error) = result, error is CancellationError || (error as NSError).code == NSURLErrorCancelled, !job.waiters.isEmpty {
            // Every earlier waiter left, then another model joined: continue the transfer for it.
            job.task = nil
            job.generation = UUID()
            job.rate = TransferRate()
            job.verification = nil
            blobJobs[blob] = job
            startBlobJob(blob)
            return
        }
        blobJobs[blob] = nil
        for waiter in job.waiters.values { waiter.continuation.resume(with: result) }
    }

    private func leaveBlob(_ blob: String, _ id: String) {
        guard let waiter = blobJobs[blob]?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if blobJobs[blob]?.waiters.isEmpty == true { blobJobs[blob]?.task?.cancel() }
    }

    nonisolated static func install(_ file: LocalModelFile, from partial: URL, to destination: URL, verification: ((Int64) -> Void)? = nil) throws {
        let manager = FileManager.default
        if let sha = file.sha256 {
            guard try LipSyncModelStore.sha256(of: partial, progress: verification) == sha else {
                try? manager.removeItem(at: partial)
                throw LocalModelError("\(file.path) did not match its published checksum. Retry the download.")
            }
        } else if let size = file.size {
            let actual = (try manager.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value
            guard actual == size else {
                try? manager.removeItem(at: partial)
                throw LocalModelError("\(file.path) has an unexpected size. Retry the download.")
            }
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: partial, to: destination)
        try IntegrityMarker.write(destination, key: file.integrityKey)
    }

    /// Runs the mapping's preparation steps (merging shards, converting checkpoints) into this model's prepared folder.
    func prepare(_ id: String, mapping proposed: EngineMapping? = nil) async throws {
        guard let record = record(id: id), let mapping = proposed ?? record.mapping else { return }
        let folder = prepared.appending(path: record.ref.digest)
        let sources = Dictionary(record.files.map { ($0.path, blobURL($0)) }, uniquingKeysWith: { first, _ in first })
        for step in mapping.preparations where !preparedIntact(step, record) {
            try Task.checkCancellation()
            activity[id] = .preparing(step.title)
            try await Task.detached(priority: .utility) { try step.run(sources: sources, into: folder) }.value
        }
    }

    // MARK: Readiness

    func update(_ id: String, _ change: (inout LocalModelRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        change(&records[index])
        persist()
    }

    func setActivity(_ id: String, _ value: Activity?) { activity[id] = value }

    /// Ready only when the last check passed for the current revision, engine version and mapping.
    func readiness(_ record: LocalModelRecord, _ operation: MediaOperation) -> OperationReadiness? {
        guard let result = record.readiness[operation], result.key == readinessKey(record, operation) else { return nil }
        return result
    }

    func isReady(_ record: LocalModelRecord, _ operation: MediaOperation) -> Bool {
        record.installed && !pendingRemoval.contains(record.id) && readiness(record, operation)?.state == .ready
    }

    func readinessKey(_ record: LocalModelRecord, _ operation: MediaOperation) -> String {
        [operation.rawValue, record.ref.revision, StableDiffusionBuild.version, record.mapping?.fingerprint ?? "none"].joined(separator: "|")
    }

    func check(_ id: String, _ operations: [MediaOperation]) {
        guard tasks[id] == nil else { return }
        tasks[id] = Task {
            defer { tasks[id] = nil; activity[id] = nil }
            for operation in operations {
                guard !Task.isCancelled, let record = record(id: id) else { break }
                let key = readinessKey(record, operation)
                let started = Date()
                do {
                    activity[id] = .checking(operation, "Running a small offline \(operation.title.lowercased()) job…")
                    let peak = try await LocalReadinessCheck.run(operation, record: record) { message in
                        Task { @MainActor in self.activity[id] = .checking(operation, message) }
                    }
                    update(id) { $0.readiness[operation] = OperationReadiness(state: .ready, key: key, seconds: Date().timeIntervalSince(started), peakMemory: peak) }
                } catch is CancellationError {
                    update(id) { $0.readiness[operation] = OperationReadiness(state: .cancelled, key: key, reason: "The check was cancelled.") }
                    break
                } catch {
                    let state: OperationReadiness.State = Task.isCancelled ? .cancelled : .failed
                    update(id) { $0.readiness[operation] = OperationReadiness(state: state, key: key, reason: error.localizedDescription) }
                }
            }
        }
    }

    // MARK: Jobs and removal

    /// Holds the files of a model for one job. A removal requested meanwhile runs when the last job releases it.
    func beginUse(_ id: String) { users[id, default: 0] += 1 }

    func endUse(_ id: String) {
        users[id, default: 0] -= 1
        if users[id, default: 0] <= 0 {
            users[id] = nil
            if pendingRemoval.contains(id) { try? remove(id) }
        }
    }

    /// Removes a model. Files another model uses stay. While a job runs, removal is deferred until it ends.
    func remove(_ id: String) throws {
        guard let record = record(id: id) else { return }
        tasks[id]?.cancel()
        if isInUse(id) {
            pendingRemoval.insert(id)
            return
        }
        pendingRemoval.remove(id)
        let shared = Set(records.filter { $0.id != id }.flatMap { $0.files.map(\.blob) })
        let manager = FileManager.default
        for blob in Set(record.files.map(\.blob)).subtracting(shared) {
            for suffix in ["", ".ok", ".part"] {
                let url = blobs.appending(path: blob + suffix)
                if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            }
        }
        try? manager.removeItem(at: prepared.appending(path: record.ref.digest))
        try? manager.removeItem(at: cards.appending(path: record.ref.digest + ".md"))
        try? manager.removeItem(at: cards.appending(path: record.ref.digest + ".config.json"))
        records.removeAll { $0.id == id }
        persist()
        refresh()
    }

    nonisolated static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// The evidence a verified file still matches: the checksum key it passed, its size and modification date.
/// Truncating, replacing or touching the file breaks the match, so it is verified again before use.
enum IntegrityMarker {
    private struct Record: Codable { var key: String; var size: Int64; var modified: Double }

    static func markerURL(_ url: URL) -> URL { url.appendingPathExtension("ok") }

    private static func attributes(_ url: URL) -> (size: Int64, modified: Double)? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (values[.size] as? NSNumber)?.int64Value, let date = values[.modificationDate] as? Date else { return nil }
        return (size, date.timeIntervalSinceReferenceDate)
    }

    static func write(_ url: URL, key: String) throws {
        guard let current = attributes(url) else { throw LocalModelError("\(url.lastPathComponent) is missing.") }
        try JSONEncoder().encode(Record(key: key, size: current.size, modified: current.modified)).write(to: markerURL(url), options: .atomic)
    }

    static func matches(_ url: URL, key: String, expectedSize: Int64? = nil) -> Bool {
        guard let data = try? Data(contentsOf: markerURL(url)), let current = attributes(url) else { return false }
        if let expectedSize, current.size != expectedSize { return false }
        if let record = try? JSONDecoder().decode(Record.self, from: data) {
            return record.key == key && record.size == current.size && abs(record.modified - current.modified) < 0.001
        }
        // Markers written before sizes were recorded hold only the key; the size check above still applies.
        return String(decoding: data, as: UTF8.self) == key && expectedSize != nil
    }
}

struct LocalModelError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A Hub file written straight to disk. A partial file left by a cancelled download is resumed with a range request.
final class HubDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64) -> Void
    private var handle: FileHandle?
    private var written: Int64
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private let repo: String
    private let lock = NSLock()

    private init(destination: URL, offset: Int64, repo: String, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.written = offset
        self.repo = repo
        self.progress = progress
    }

    static func fetch(_ url: URL, repo: String, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let manager = FileManager.default
        let offset = (try? manager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        if offset == 0 { manager.createFile(atPath: destination.path, contents: nil) }
        var request = try await HuggingFaceHub.authorized(url)
        request.timeoutInterval = 120
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let download = HubDownload(destination: destination, offset: offset, repo: repo, progress: progress)
        let session = URLSession(configuration: .default, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        progress(offset)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.lock.withLock {
                    download.continuation = continuation
                    task.resume()
                }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        HuggingFaceRedirectGuard.stripping(request, from: task.originalRequest)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else { return .cancel }
        do {
            try HuggingFaceHub.check(http, repo: repo, signedIn: dataTask.originalRequest?.value(forHTTPHeaderField: "Authorization") != nil)
            let handle = try FileHandle(forWritingTo: destination)
            if http.statusCode == 206 {
                try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0)
                lock.withLock { written = 0 }
                progress(0)
            }
            lock.withLock { self.handle = handle }
            return .allow
        } catch {
            lock.withLock { failure = error }
            return .cancel
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let total = lock.withLock { () -> Int64 in
            do { try handle?.write(contentsOf: data) } catch { failure = error; dataTask.cancel() }
            written += Int64(data.count)
            return written
        }
        progress(total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, failure) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?) in
            try? handle?.close()
            handle = nil
            defer { self.continuation = nil }
            return (self.continuation, self.failure ?? error)
        }
        if let failure {
            if (failure as NSError).code == NSURLErrorCancelled, self.failure == nil { continuation?.resume(throwing: CancellationError()) }
            else { continuation?.resume(throwing: failure) }
        } else { continuation?.resume() }
    }
}
