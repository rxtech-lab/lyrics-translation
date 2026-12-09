import CoreGraphics
import Foundation
import MLX
import Tokenizers

/// RGB tensor <-> CGImage helpers shared by MLX image/video pipelines.
enum MLXImageCoding {
    /// Converts a `[H, W, 3]` tensor in `[-1, 1]` to an sRGB `CGImage`.
    static func cgImage(from frame: MLXArray) throws -> CGImage {
        let h = frame.dim(0), w = frame.dim(1)
        let u8 = (clip((frame.asType(.float32) + 1.0) * 0.5, min: 0, max: 1) * 255.0).round().asType(.uint8)
        eval(u8)
        let rgb = u8.asArray(UInt8.self)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0 ..< (w * h) {
            rgba[i * 4 + 0] = rgb[i * 3 + 0]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            throw LocalModelError("Could not encode frame from Apple MLX output.")
        }
        return image
    }
}

/// Observable live status for the Settings → Models Apple MLX detail sheet.
@MainActor @Observable final class MLXRuntimeStatus {
    static let shared = MLXRuntimeStatus()

    private(set) var loadedModelID: String?
    private(set) var loadedModelTitle: String?
    private(set) var activeMemoryBytes: UInt64 = 0

    var isStagingMode: Bool { MLXMemorySafety.shouldStageComponents() }

    var memoryModeDescription: String {
        let gb = Int((Double(ProcessInfo.processInfo.physicalMemory) / Double(1024 * 1024 * 1024)).rounded())
        return isStagingMode
            ? "Staged Components · \(gb) GB Unified Memory"
            : "Resident Cache · \(gb) GB Unified Memory"
    }

    func update(loadedModelID: String?, title: String?, activeMemory: UInt64) {
        self.loadedModelID = loadedModelID
        self.loadedModelTitle = title
        self.activeMemoryBytes = activeMemory
    }

    func unloadFromMemory() {
        Task {
            await MLXMediaRuntime.shared.unload()
        }
    }
}

/// Thread-safe resident weight cache container with active-generation tracking so synchronous library deletion
/// (`LocalModelLibrary.remove`) and user/memory-pressure unloads never clear in-flight weights mid-generation.
private final class MLXResidentCacheBox: @unchecked Sendable {
    struct Entry {
        var modelID: String
        var title: String
        var fingerprint: String
        var weights: [MLXManifest.ComponentRole: MLXWeightStore] = [:]
        var tokenizerMount: MLXTokenizerMount?
        var tokenizers: [MLXManifest.TokenizerRole: any Tokenizer] = [:]
    }

    private let lock = NSLock()
    private var current: Entry?
    private var loadCounts: [String: Int] = [:]
    private var activeCount = 0
    private var pendingUnloadAll = false
    private var pendingEvictModelIDs: Set<String> = []

    func entry(matching modelID: String, fingerprint: String) -> Entry? {
        lock.withLock {
            guard let current, current.modelID == modelID, current.fingerprint == fingerprint else { return nil }
            return current
        }
    }

    func store(_ entry: Entry) {
        lock.withLock { current = entry }
    }

    func update(_ body: (inout Entry) -> Void) {
        lock.withLock {
            if var entry = current {
                body(&entry)
                current = entry
            }
        }
    }

    func recordLoad(modelID: String, role: String) {
        lock.withLock {
            let key = "\(modelID)|\(role)"
            loadCounts[key, default: 0] += 1
        }
    }

    func loadCount(modelID: String, role: String) -> Int {
        lock.withLock { loadCounts["\(modelID)|\(role)"] ?? 0 }
    }

    func resetLoadCounts() {
        lock.withLock { loadCounts.removeAll() }
    }

    func beginGeneration() {
        lock.withLock { activeCount += 1 }
    }

    /// Ends one generation and applies any deferred unload/eviction if no generation remains active.
    /// Returns `true` if cached weights were cleared.
    @discardableResult
    func endGeneration() -> Bool {
        lock.withLock {
            activeCount = max(0, activeCount - 1)
            guard activeCount == 0 else { return false }
            if pendingUnloadAll {
                pendingUnloadAll = false
                pendingEvictModelIDs.removeAll()
                let had = current != nil
                current = nil
                return had
            }
            if !pendingEvictModelIDs.isEmpty {
                let ids = pendingEvictModelIDs
                pendingEvictModelIDs.removeAll()
                if let existing = current, ids.contains(existing.modelID) {
                    current = nil
                    return true
                }
            }
            return false
        }
    }

    /// Clears cached weights immediately when idle, or defers until the active generation finishes.
    /// Returns `(clearedNow, deferred)`.
    @discardableResult
    func requestClear(matchingModelID modelID: String? = nil) -> (cleared: Bool, deferred: Bool) {
        lock.withLock {
            if activeCount > 0 {
                if let modelID {
                    pendingEvictModelIDs.insert(modelID)
                } else {
                    pendingUnloadAll = true
                }
                return (false, true)
            }
            guard let existing = current else { return (false, false) }
            if let modelID, existing.modelID != modelID { return (false, false) }
            current = nil
            return (true, false)
        }
    }

    /// Unconditionally replaces or clears the current cache entry (e.g., switching models, staged mode, or failed load).
    @discardableResult
    func replaceClear() -> Bool {
        lock.withLock {
            let had = current != nil
            current = nil
            return had
        }
    }

    var summary: (modelID: String?, title: String?) {
        lock.withLock { (current?.modelID, current?.title) }
    }

    var hasPendingClear: Bool {
        lock.withLock { pendingUnloadAll || !pendingEvictModelIDs.isEmpty }
    }
}

/// Native Apple MLX image and video generation runtime with resident weight caching, 90s idle timeout,
/// macOS memory-pressure unloading, adaptive ≤ 24 GB staging, config-driven pipeline loading, and `MLXGPUGate` coordination.
/// Synchronous Metal compute and MP4 muxing run on a dedicated worker queue so the runtime actor and
/// Swift Concurrency's cooperative thread pool are never blocked during generation.
actor MLXMediaRuntime {
    static let shared = MLXMediaRuntime()

    private let cache = MLXResidentCacheBox()
    private let workerQueue = DispatchQueue(label: "LyricStudio.MLXMediaRuntime.worker", qos: .userInitiated)
    private var idleTimeoutSeconds: TimeInterval
    private var idleTask: Task<Void, Never>?
    private var activeGenerations = 0
    private var registeredWithGate = false
    private var stagingOverride: Bool?
    private let pressureSource: DispatchSourceMemoryPressure

    init(idleTimeoutSeconds: TimeInterval = 90) {
        self.idleTimeoutSeconds = idleTimeoutSeconds
        let cacheBox = self.cache
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                             queue: DispatchQueue.global(qos: .utility))
        self.pressureSource = source
        source.setEventHandler {
            // Record eviction immediately without waiting for actor execution.
            let result = cacheBox.requestClear(matchingModelID: nil)
            if result.cleared {
                MLX.Memory.clearCache()
                let active = UInt64(max(0, MLX.Memory.activeMemory))
                Task { @MainActor in
                    MLXRuntimeStatus.shared.update(loadedModelID: nil, title: nil, activeMemory: active)
                }
            }
        }
        source.resume()
    }

    deinit {
        pressureSource.cancel()
        idleTask?.cancel()
    }

    private func ensureGateRegistered() async {
        guard !registeredWithGate else { return }
        registeredWithGate = true
        await MLXGPUGate.shared.setDiffusionEvictor { [weak self] in
            await self?.evictForExternalGPUWork()
        }
    }

    func setIdleTimeout(_ seconds: TimeInterval) {
        idleTimeoutSeconds = max(0.05, seconds)
    }

    func setStagingOverride(_ staged: Bool?) {
        stagingOverride = staged
    }

    func simulateMemoryPressure() async {
        await handleMemoryPressure()
    }

    func componentLoadCount(modelID: String, role: String) -> Int {
        cache.loadCount(modelID: modelID, role: role)
    }

    func resetInstrumentation() {
        cache.resetLoadCounts()
    }

    func loadedModelID() -> String? {
        cache.summary.modelID
    }

    /// Synchronously releases resident weights for `modelID` when idle, or defers until active generation finishes.
    nonisolated func evictSync(modelID: String) {
        let result = cache.requestClear(matchingModelID: modelID)
        if result.cleared {
            MLX.Memory.clearCache()
            let active = UInt64(max(0, MLX.Memory.activeMemory))
            Task { @MainActor in
                MLXRuntimeStatus.shared.update(loadedModelID: nil, title: nil, activeMemory: active)
            }
        }
    }

    func evict(modelID: String) async {
        idleTask?.cancel()
        idleTask = nil
        let result = cache.requestClear(matchingModelID: modelID)
        if result.cleared {
            MLX.Memory.clearCache()
        }
        if !result.deferred {
            await publishStatus()
        }
    }

    enum UnloadOutcome: Equatable, Sendable {
        case cleared
        case deferred
        case alreadyEmpty
    }

    @discardableResult
    func unload() async -> UnloadOutcome {
        idleTask?.cancel()
        idleTask = nil
        let result = cache.requestClear(matchingModelID: nil)
        if result.deferred {
            return .deferred
        }
        if result.cleared {
            MLX.Memory.clearCache()
            await publishStatus()
            return .cleared
        }
        await publishStatus()
        return .alreadyEmpty
    }

    private func evictForExternalGPUWork() async {
        guard activeGenerations == 0 else { return }
        idleTask?.cancel()
        idleTask = nil
        if cache.requestClear(matchingModelID: nil).cleared {
            MLX.Memory.clearCache()
        }
        await publishStatus()
    }

    private func handleMemoryPressure() async {
        await unload()
    }

    private func scheduleIdleUnload() {
        guard activeGenerations == 0 else { return }
        idleTask?.cancel()
        let timeout = idleTimeoutSeconds
        idleTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.evictForExternalGPUWork()
        }
    }

    private func publishStatus() async {
        let info = cache.summary
        let active = UInt64(max(0, MLX.Memory.activeMemory))
        await MainActor.run {
            MLXRuntimeStatus.shared.update(loadedModelID: info.modelID, title: info.title, activeMemory: active)
        }
    }

    private func finishGeneration(failed: Bool) async {
        activeGenerations = max(0, activeGenerations - 1)
        let deferredCleared = cache.endGeneration()
        if failed {
            _ = cache.replaceClear()
        }
        if failed || deferredCleared {
            MLX.Memory.clearCache()
        }
        if activeGenerations == 0 {
            if failed || deferredCleared {
                await publishStatus()
            } else {
                scheduleIdleUnload()
            }
        }
    }

    // MARK: Component & Config Loading

    nonisolated private func configURL(for role: MLXManifest.ComponentRole, manifest: MLXManifest, sources: [String: URL]) -> URL? {
        guard let path = manifest.component(role)?.configFile else { return nil }
        return sources[path]
    }

    nonisolated private func loadComponent(
        _ role: MLXManifest.ComponentRole,
        manifest: MLXManifest,
        modelID: String,
        title: String,
        fingerprint: String,
        sources: [String: URL],
        staged: Bool
    ) throws -> MLXWeightStore {
        guard let spec = manifest.component(role) else {
            throw LocalModelError("The MLX manifest is missing the \(role.rawValue) component.")
        }
        if !staged, let entry = cache.entry(matching: modelID, fingerprint: fingerprint), let cached = entry.weights[role] {
            return cached
        }
        let store = try MLXWeightStore.load(component: spec, sources: sources)
        cache.recordLoad(modelID: modelID, role: role.rawValue)
        if !staged {
            if cache.entry(matching: modelID, fingerprint: fingerprint) == nil {
                if cache.replaceClear() { MLX.Memory.clearCache() }
                cache.store(.init(modelID: modelID, title: title, fingerprint: fingerprint))
            }
            cache.update { $0.weights[role] = store }
        }
        return store
    }

    private func loadTokenizer(
        _ role: MLXManifest.TokenizerRole,
        manifest: MLXManifest,
        modelID: String,
        title: String,
        fingerprint: String,
        sources: [String: URL],
        staged: Bool
    ) async throws -> any Tokenizer {
        if !staged, let entry = cache.entry(matching: modelID, fingerprint: fingerprint), let cached = entry.tokenizers[role] {
            return cached
        }
        let mount: MLXTokenizerMount
        if !staged, let existing = cache.entry(matching: modelID, fingerprint: fingerprint)?.tokenizerMount {
            mount = existing
        } else {
            mount = try MLXTokenizerMount(tokenizers: manifest.tokenizers, sources: sources)
            if !staged {
                if cache.entry(matching: modelID, fingerprint: fingerprint) == nil {
                    if cache.replaceClear() { MLX.Memory.clearCache() }
                    cache.store(.init(modelID: modelID, title: title, fingerprint: fingerprint))
                }
                cache.update { $0.tokenizerMount = mount }
            }
        }
        let tokenizer = try await mount.loadTokenizer(for: role)
        cache.recordLoad(modelID: modelID, role: "tokenizer.\(role.rawValue)")
        if !staged {
            cache.update { $0.tokenizers[role] = tokenizer }
        }
        return tokenizer
    }

    // MARK: Image Generation (FLUX.1 schnell)

    func generateImage(
        modelID: String,
        title: String,
        manifest: MLXManifest,
        fingerprint: String,
        sources: [String: URL],
        settings: EngineMapping.Settings,
        operation: MediaOperation,
        prompt: String,
        width: Int,
        height: Int,
        seed: Int,
        reference: Data?,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> LocalGeneration.Image {
        await ensureGateRegistered()
        guard manifest.recipe.architecture == .flux1Schnell else {
            throw LocalModelError("Apple MLX image architecture \(manifest.recipe.architecture.rawValue) is not implemented in this build.")
        }

        return try await MLXGPUGate.shared.withLock(evictingDiffusion: false) {
            idleTask?.cancel()
            idleTask = nil
            activeGenerations += 1
            cache.beginGeneration()

            var failed = true
            do {
                status("Validating Apple MLX model files…")
                _ = try MLXManifestValidator.validateOnDisk(manifest, sources: sources)
                MLXMemorySafety.configureCacheLimit()
                MLXMemorySafety.resetPeakMemory()

                let staged = stagingOverride ?? MLXMemorySafety.shouldStageComponents()
                if staged {
                    _ = cache.replaceClear()
                    MLX.Memory.clearCache()
                }

                let clipConfig = try configURL(for: .clipL, manifest: manifest, sources: sources).map(MLXCLIPConfig.load(from:)) ?? .fluxDefault
                let t5Config = try configURL(for: .t5xxl, manifest: manifest, sources: sources).map(MLXT5Config.load(from:)) ?? .xxlDefault
                let fluxConfig = try configURL(for: .transformer, manifest: manifest, sources: sources).map(MLXFluxConfig.load(from:)) ?? .schnellDefault
                let vaeConfig = try configURL(for: .vae, manifest: manifest, sources: sources).map(MLXFluxVAEConfig.load(from:)) ?? .default

                // 1. Tokenize prompt asynchronously on the actor before entering the dedicated GPU worker queue.
                status("Encoding prompt…")
                let clipTok = try await loadTokenizer(.clipL, manifest: manifest, modelID: modelID, title: title,
                                                      fingerprint: fingerprint, sources: sources, staged: staged)
                let t5Tok = try await loadTokenizer(.t5xxl, manifest: manifest, modelID: modelID, title: title,
                                                    fingerprint: fingerprint, sources: sources, staged: staged)
                let (clipIDs, eosIdx) = MLXPromptTokenization.clipIDs(prompt: prompt, tokenizer: clipTok,
                                                                      maxLength: min(77, clipConfig.maxPositionEmbeddings))
                let (t5IDs, _) = MLXPromptTokenization.t5IDs(prompt: prompt, tokenizer: t5Tok, maxLength: 256)

                let result = try await MLXCancellation.runOffCooperativePool(on: workerQueue) { [self] in
                    // 1a. CLIP-L encoding (isolated scope so weights release before clearing cache in staged mode).
                    let clipPooled: MLXArray
                    do {
                        let clipStore = try self.loadComponent(.clipL, manifest: manifest, modelID: modelID, title: title,
                                                               fingerprint: fingerprint, sources: sources, staged: staged)
                        let clipEncoder = MLXCLIPTextEncoder(weights: clipStore, config: clipConfig)
                        let (_, pooled) = try MLXMemorySafety.run(label: "CLIP-L encoding") {
                            let out = try clipEncoder.forward(inputIDs: MLXArray(clipIDs, [1, clipIDs.count]), eosIndices: [eosIdx])
                            eval(out.pooled)
                            return out
                        }
                        clipPooled = pooled
                    }
                    if staged { MLX.Memory.clearCache() }

                    // 1b. T5-XXL encoding (isolated scope so weights release before clearing cache in staged mode).
                    let t5Embeds: MLXArray
                    do {
                        let t5Store = try self.loadComponent(.t5xxl, manifest: manifest, modelID: modelID, title: title,
                                                             fingerprint: fingerprint, sources: sources, staged: staged)
                        let t5Encoder = MLXT5Encoder(weights: t5Store, config: t5Config)
                        t5Embeds = try MLXMemorySafety.run(label: "T5-XXL encoding") {
                            let out = try t5Encoder.forward(inputIDs: MLXArray(t5IDs, [1, t5IDs.count]), attentionMask: nil)
                            eval(out)
                            return out
                        }
                    }
                    if staged { MLX.Memory.clearCache() }

                    // 2. Encode optional reference image for `.referenceImage` / `.refineFrame`.
                    let cleanLatents: MLXArray?
                    if let reference {
                        status("Encoding reference picture…")
                        do {
                            let refTensor = try MLXFluxSampler.imageToTensor(reference, width: width, height: height)
                            let vaeStore = try self.loadComponent(.vae, manifest: manifest, modelID: modelID, title: title,
                                                                  fingerprint: fingerprint, sources: sources, staged: staged)
                            let vae = MLXFluxVAE(weights: vaeStore, config: vaeConfig)
                            cleanLatents = try MLXMemorySafety.run(label: "FLUX VAE encode") {
                                let z = try vae.encode(refTensor)
                                eval(z)
                                return z
                            }
                        }
                        if staged { MLX.Memory.clearCache() }
                    } else {
                        cleanLatents = nil
                    }

                    // 3. Denoise with FLUX.1 schnell DiT.
                    let strength = Float(operation == .refineFrame ? settings.refineStrength : settings.referenceStrength)
                    let steps = max(1, settings.steps)
                    let vaeScale = vaeConfig.spatialScaleFactor
                    status("Loading FLUX.1 schnell transformer…")
                    let denoisedLatents: MLXArray
                    do {
                        let ditStore = try self.loadComponent(.transformer, manifest: manifest, modelID: modelID, title: title,
                                                              fingerprint: fingerprint, sources: sources, staged: staged)
                        let dit = MLXFluxTransformer(weights: ditStore, config: fluxConfig)
                        let startTime = Date()
                        denoisedLatents = try MLXFluxSampler.sample(
                            transformer: dit,
                            t5Embeddings: t5Embeds,
                            clipPooled: clipPooled,
                            latentHeight: max(2, height / vaeScale),
                            latentWidth: max(2, width / vaeScale),
                            steps: steps,
                            seed: seed,
                            cleanLatents: cleanLatents,
                            strength: strength
                        ) { done, total in
                            let elapsed = max(0.01, Date().timeIntervalSince(startTime))
                            let rate = String(format: "%.1fs/it", elapsed / Double(max(1, done)))
                            status("Step \(done) of \(total) · \(rate)")
                        }
                    }
                    if staged { MLX.Memory.clearCache() }

                    // 4. Decode latents through FLUX VAE (tiled for > 1 MP or ≤ 24 GB Macs).
                    status("Decoding image…")
                    let useTiledVAE = staged || (width * height > 1024 * 1024)
                    let pixels: MLXArray
                    do {
                        let vaeStore = try self.loadComponent(.vae, manifest: manifest, modelID: modelID, title: title,
                                                              fingerprint: fingerprint, sources: sources, staged: staged)
                        let vae = MLXFluxVAE(weights: vaeStore, config: vaeConfig)
                        pixels = try MLXMemorySafety.run(label: "FLUX VAE decode") {
                            let decoded = try vae.decode(denoisedLatents, tiled: useTiledVAE)
                            eval(decoded)
                            return decoded
                        }
                    }
                    if staged { MLX.Memory.clearCache() }

                    try MLXMemorySafety.assertFinite(pixels, label: "FLUX VAE decode")
                    let png = try MLXFluxSampler.tensorToPNG(pixels)
                    try LocalFrames.checkImage(png, width: width, height: height)

                    let peak = MLXMemorySafety.currentPeakMemory()
                    if staged { MLX.Memory.clearCache() }
                    return LocalGeneration.Image(png: png, peakMemory: peak)
                }

                failed = false
                await finishGeneration(failed: false)
                await publishStatus()
                return result
            } catch {
                await finishGeneration(failed: failed)
                throw error
            }
        }
    }

    // MARK: Video Generation (LTX-Video 2B Distilled)

    func generateVideo(
        modelID: String,
        title: String,
        manifest: MLXManifest,
        fingerprint: String,
        sources: [String: URL],
        settings: EngineMapping.Settings,
        prompt: String,
        width: Int,
        height: Int,
        frames: Int,
        fps: Int,
        seed: Int,
        startFrame: Data?,
        showPreview: Bool,
        progress: @escaping @Sendable (LocalClipProgress) -> Void
    ) async throws -> LocalGeneration.Clip {
        await ensureGateRegistered()
        guard manifest.recipe.architecture == .ltxVideoDistilled else {
            throw LocalModelError("Apple MLX video architecture \(manifest.recipe.architecture.rawValue) is not implemented in this build.")
        }

        return try await MLXGPUGate.shared.withLock(evictingDiffusion: false) {
            idleTask?.cancel()
            idleTask = nil
            activeGenerations += 1
            cache.beginGeneration()

            var failed = true
            do {
                let sigmas = manifest.recipe.sigmas ?? MLXCatalog.ltx098DistilledSigmas
                progress(.init(phase: .preparing(steps: sigmas.count), frames: frames))

                _ = try MLXManifestValidator.validateOnDisk(manifest, sources: sources)
                MLXMemorySafety.configureCacheLimit()
                MLXMemorySafety.resetPeakMemory()

                let staged = stagingOverride ?? MLXMemorySafety.shouldStageComponents()
                if staged {
                    _ = cache.replaceClear()
                    MLX.Memory.clearCache()
                }

                let t5Config = try configURL(for: .t5xxl, manifest: manifest, sources: sources).map(MLXT5Config.load(from:)) ?? .xxlDefault
                let ditConfig = try configURL(for: .transformer, manifest: manifest, sources: sources).map(MLXLTXTransformerConfig.load(from:)) ?? .v098Distilled2B
                let vaeConfig = try configURL(for: .vae, manifest: manifest, sources: sources).map(MLXLTXVAEConfig.load(from:)) ?? .v098

                // 1. Tokenize prompt asynchronously on the actor before entering the dedicated GPU worker queue.
                let t5Tok = try await loadTokenizer(.t5xxl, manifest: manifest, modelID: modelID, title: title,
                                                    fingerprint: fingerprint, sources: sources, staged: staged)
                let (t5IDs, t5Mask) = MLXPromptTokenization.t5IDs(prompt: prompt, tokenizer: t5Tok, maxLength: 256)

                let result = try await MLXCancellation.runOffCooperativePool(on: workerQueue) { [self] in
                    let maskArray = MLXArray(t5Mask, [1, t5Mask.count])

                    // 1b. Encode prompt with T5-XXL (isolated scope so weights release before clearCache).
                    let t5Embeds: MLXArray
                    do {
                        let t5Store = try self.loadComponent(.t5xxl, manifest: manifest, modelID: modelID, title: title,
                                                             fingerprint: fingerprint, sources: sources, staged: staged)
                        let t5Encoder = MLXT5Encoder(weights: t5Store, config: t5Config)
                        t5Embeds = try MLXMemorySafety.run(label: "T5-XXL encoding") {
                            let out = try t5Encoder.forward(inputIDs: MLXArray(t5IDs, [1, t5IDs.count]), attentionMask: maskArray)
                            eval(out)
                            return out
                        }
                    }
                    if staged { MLX.Memory.clearCache() }

                    // 2. Encode optional `.startFrame` through LTX 3D VAE to latent frame 0.
                    let startFrameLatent: MLXArray?
                    if let startFrame {
                        do {
                            let frameTensor = try MLXFluxSampler.imageToTensor(startFrame, width: width, height: height)
                                .expandedDimensions(axis: 1) // [1, 1, H, W, 3]
                            let vaeStore = try self.loadComponent(.vae, manifest: manifest, modelID: modelID, title: title,
                                                                  fingerprint: fingerprint, sources: sources, staged: staged)
                            let vae = MLXLTXVideoVAE(config: vaeConfig, store: vaeStore)
                            startFrameLatent = try MLXMemorySafety.run(label: "LTX VAE encode") {
                                let z = try vae.encode(frameTensor.asType(.bfloat16))
                                eval(z)
                                return z
                            }
                        }
                        if staged { MLX.Memory.clearCache() }
                    } else {
                        startFrameLatent = nil
                    }

                    // 3. Denoise with LTX-Video 2B Distilled 3D DiT (`cfgScale = 1.0`).
                    let latents: MLXArray
                    do {
                        let ditStore = try self.loadComponent(.transformer, manifest: manifest, modelID: modelID, title: title,
                                                              fingerprint: fingerprint, sources: sources, staged: staged)
                        let transformer = MLXLTXTransformer(config: ditConfig, store: ditStore)
                        latents = try MLXLTXSampler.sample(
                            transformer: transformer,
                            t5Embeddings: t5Embeds,
                            t5AttentionMask: maskArray,
                            numFrames: frames,
                            height: height,
                            width: width,
                            fps: Double(fps),
                            sigmas: sigmas,
                            seed: seed,
                            startFrameLatent: startFrameLatent,
                            spatialCompression: vaeConfig.spatialCompression,
                            temporalCompression: vaeConfig.temporalCompression,
                            showPreview: showPreview
                        ) { done, total, preview in
                            progress(.init(phase: .sampling(done: done, total: total), frames: frames, picture: preview))
                        }
                    }
                    if staged { MLX.Memory.clearCache() }

                    // 4. Stream temporal VAE chunks directly into H.264 MP4 (no AVI file, bounded RAM).
                    progress(.init(phase: .decoding, frames: frames))
                    let work = FileManager.default.temporaryDirectory.appending(path: "LyricMLXVideo-\(UUID().uuidString)")
                    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: work) }
                    let mp4URL = work.appending(path: "out.mp4")

                    do {
                        let vaeStore = try self.loadComponent(.vae, manifest: manifest, modelID: modelID, title: title,
                                                              fingerprint: fingerprint, sources: sources, staged: staged)
                        let vae = MLXLTXVideoVAE(config: vaeConfig, store: vaeStore)
                        let chunkCfg = vaeConfig.recommendedTemporalChunkSettings(staged: staged)
                        let chunkIterator = try vae.makeChunkIterator(
                            latents.asType(.bfloat16),
                            temporalChunkLatents: chunkCfg.chunkLatents,
                            temporalHaloLatents: chunkCfg.haloLatents,
                            spatialTileLatents: staged ? 12 : nil
                        )

                        var activeChunk: MLXArray? = nil
                        var activeOffset = 0
                        progress(.init(phase: .encoding, frames: frames))

                        try EngineVideo.write(
                            width: width,
                            height: height,
                            frameCount: frames,
                            fps: Double(fps),
                            to: mp4URL,
                            includePreviewData: showPreview,
                            nextFrame: { _ in
                                try MLXMemorySafety.run(label: "LTX VAE decode") {
                                    while activeChunk == nil || activeOffset >= (activeChunk?.dim(1) ?? 0) {
                                        activeChunk = nil
                                        activeOffset = 0
                                        guard let next = try chunkIterator.nextChunk() else {
                                            throw LocalModelError("LTX-Video decoder ended before producing all \(frames) frames.")
                                        }
                                        activeChunk = next
                                    }
                                    guard let chunk = activeChunk else {
                                        throw LocalModelError("Missing decoded video chunk.")
                                    }
                                    let frameSlice = chunk[0, activeOffset, 0..., 0..., 0...]
                                    activeOffset += 1
                                    let image = try MLXImageCoding.cgImage(from: frameSlice)
                                    if activeOffset >= chunk.dim(1) {
                                        activeChunk = nil
                                        activeOffset = 0
                                    }
                                    return image
                                }
                            },
                            progress: { written, total, previewData in
                                let pic = showPreview && !previewData.isEmpty ? previewData : nil
                                progress(.init(phase: .saving(done: written), frames: total, picture: pic))
                                if written == total {
                                    progress(.init(phase: .finishing, frames: total, picture: pic))
                                }
                            }
                        )
                    }
                    if staged { MLX.Memory.clearCache() }

                    try MLXCancellation.check()
                    let mp4Data = try Data(contentsOf: mp4URL)
                    let peak = MLXMemorySafety.currentPeakMemory()
                    if staged { MLX.Memory.clearCache() }
                    return LocalGeneration.Clip(mp4: mp4Data, peakMemory: peak)
                }

                failed = false
                await finishGeneration(failed: false)
                await publishStatus()
                return result
            } catch {
                await finishGeneration(failed: failed)
                throw error
            }
        }
    }
}
