import Foundation
import Metal
import MLX
import MLXFast

/// Thread-local cancellation bridge so synchronous MLX compute and video muxing running on a
/// dedicated GCD worker queue observe structured Swift `Task` cancellation immediately without
/// blocking Swift Concurrency's cooperative thread pool or the `MLXMediaRuntime` actor.
enum MLXCancellation {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.withLock { cancelled = true }
        }

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }
    }

    private static let threadKey = "LyricStudio.MLXCancellation.Flag"

    static func check() throws {
        if Task.isCancelled { throw CancellationError() }
        if let flag = Thread.current.threadDictionary[threadKey] as? Flag, flag.isCancelled {
            throw CancellationError()
        }
    }

    static func runOffCooperativePool<T: Sendable>(
        on queue: DispatchQueue,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try MLXCancellation.check()
        let flag = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    let previous = Thread.current.threadDictionary[threadKey]
                    Thread.current.threadDictionary[threadKey] = flag
                    defer {
                        if let previous {
                            Thread.current.threadDictionary[threadKey] = previous
                        } else {
                            Thread.current.threadDictionary.removeObject(forKey: threadKey)
                        }
                    }
                    do {
                        try MLXCancellation.check()
                        let result = try work()
                        try MLXCancellation.check()
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }
}

/// Memory limits, adaptive staging detection, and Metal-safe execution helpers for Apple MLX diffusion.
enum MLXMemorySafety {
    static let stagingThresholdBytes: UInt64 = 24 * 1024 * 1024 * 1024

    /// True on Macs with ≤ 24 GB unified memory, where components stage sequentially to avoid jetsam/OOM.
    static func shouldStageComponents(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory <= stagingThresholdBytes
    }

    /// Configures `MLX.Memory.cacheLimit` conservatively from `MTLDevice.recommendedMaxWorkingSetSize`.
    static func configureCacheLimit(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        let deviceLimit = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? physicalMemory
        let fraction: Double = shouldStageComponents(physicalMemory: physicalMemory) ? 0.15 : 0.25
        let cap = Int(min(Double(deviceLimit) * fraction, Double(8 * 1024 * 1024 * 1024)))
        MLX.Memory.cacheLimit = max(256 * 1024 * 1024, cap)
    }

    /// Resets MLX's peak memory watermark before starting a job.
    static func resetPeakMemory() {
        MLX.Memory.peakMemory = 0
    }

    /// True resident + activation peak memory so warm-cache runs still report resident weight memory.
    static func currentPeakMemory() -> UInt64 {
        UInt64(max(0, max(MLX.Memory.activeMemory, MLX.Memory.peakMemory)))
    }

    /// Wraps MLX graph execution in `MLX.withError` so shape/Metal OOM failures throw `LocalModelError` cleanly.
    static func run<T>(label: String? = nil, _ body: () throws -> T) throws -> T {
        try MLX.withError { error in
            let value: T
            do {
                value = try body()
            } catch {
                MLX.Memory.clearCache()
                throw error
            }
            do {
                try error.check()
            } catch {
                MLX.Memory.clearCache()
                let desc = error.localizedDescription
                let lower = desc.lowercased()
                let context = label.map { " during \($0)" } ?? ""
                if lower.contains("memory") || lower.contains("alloc") || lower.contains("oom") || lower.contains("resource") {
                    throw LocalModelError("Apple MLX ran out of GPU memory\(context). Close other apps or use a smaller size, then retry. (\(desc))")
                }
                throw LocalModelError("Apple MLX execution failed\(context): \(desc)")
            }
            return value
        }
    }

    /// Verifies an evaluated array contains no NaN or Inf values.
    static func assertFinite(_ array: MLXArray, label: String) throws {
        let bad = any(isNaN(array) .|| isInf(array))
        eval(bad)
        if bad.item(Bool.self) {
            MLX.Memory.clearCache()
            throw LocalModelError("Apple MLX produced non-finite values during \(label).")
        }
    }
}

/// Loaded safetensors weight dictionary for one component (supports sharded files, optional key prefixes,
/// explicit convolution kernel layout, and transparent quantized 4-bit/8-bit affine MLX linear/embedding layers).
struct MLXWeightStore: @unchecked Sendable {
    let tensors: [String: MLXArray]
    let quantization: MLXManifest.Quantization?
    let convLayout: MLXManifest.ConvLayout
    let computeDType: DType

    init(
        tensors: [String: MLXArray],
        quantization: MLXManifest.Quantization? = nil,
        convLayout: MLXManifest.ConvLayout = .oihw,
        computeDType: DType = .bfloat16
    ) {
        self.tensors = tensors
        self.quantization = quantization
        self.convLayout = convLayout
        self.computeDType = computeDType
    }

    /// Loads all verified shards for one component, stripping `component.keyPrefix` if present.
    static func load(component: MLXManifest.WeightComponent, sources: [String: URL], computeDType: DType = .bfloat16) throws -> MLXWeightStore {
        try MLXMemorySafety.run(label: "loading \(component.role.rawValue)") {
            var map: [String: MLXArray] = [:]
            let prefix = component.keyPrefix
            for path in component.weightFiles {
                try MLXCancellation.check()
                guard let url = sources[path] else {
                    throw LocalModelError("Missing verified weight shard \(path).")
                }
                let loaded = try MLX.loadArrays(url: url)
                for (name, array) in loaded {
                    if let prefix {
                        guard name.hasPrefix(prefix) else { continue }
                        map[String(name.dropFirst(prefix.count))] = array
                    } else {
                        map[name] = array
                    }
                }
            }
            guard !map.isEmpty else {
                throw LocalModelError("Component \(component.role.rawValue) loaded zero tensors.")
            }
            let resolvedLayout = component.convLayout ?? (component.quantization != nil ? .ohwi : .oihw)
            return MLXWeightStore(
                tensors: map,
                quantization: component.quantization,
                convLayout: resolvedLayout,
                computeDType: computeDType
            )
        }
    }

    func has(_ key: String) -> Bool { tensors[key] != nil }

    func tensor(_ key: String) throws -> MLXArray {
        guard let value = tensors[key] else {
            throw LocalModelError("Missing expected MLX weight tensor “\(key)”.")
        }
        return value
    }

    /// Looks up the first matching key among candidate aliases (allows one forward pass to read both mflux and diffusers keys).
    func first(_ keys: [String]) throws -> MLXArray {
        for key in keys {
            if let value = tensors[key] { return value }
        }
        throw LocalModelError("Missing expected MLX weight tensor (tried: \(keys.joined(separator: ", "))).")
    }

    func firstOptional(_ keys: [String]) -> MLXArray? {
        for key in keys {
            if let value = tensors[key] { return value }
        }
        return nil
    }

    /// Resolves which prefix exists for a layer (checks `.weight` presence).
    func resolvePrefix(_ candidates: [String]) throws -> String {
        for candidate in candidates where tensors[candidate + ".weight"] != nil {
            return candidate
        }
        throw LocalModelError("Missing expected MLX layer (tried: \(candidates.joined(separator: ", "))).")
    }

    /// Linear projection supporting both quantized MLX affine weights (`.weight` U32 + `.scales` + `.biases`)
    /// and standard floating-point weights, with optional `.bias`.
    func linear(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let w = try tensor(name + ".weight")
        var y: MLXArray
        if let scales = tensors[name + ".scales"] {
            let biases = tensors[name + ".biases"]
            let q = quantization ?? inferQuantization(weight: w, scales: scales)
            y = MLX.quantizedMM(x, w, scales: scales, biases: biases, transpose: true,
                                groupSize: q.groupSize, bits: q.bits, mode: .affine)
        } else {
            let weight = w.dtype == x.dtype ? w : w.asType(x.dtype)
            y = matmul(x, weight.transposed())
        }
        if let bias = tensors[name + ".bias"] {
            y = y + (bias.dtype == y.dtype ? bias : bias.asType(y.dtype))
        }
        return y
    }

    func linear(_ x: MLXArray, anyOf names: [String]) throws -> MLXArray {
        try linear(x, try resolvePrefix(names))
    }

    /// Embedding lookup supporting both quantized MLX affine tables and standard floating-point tables.
    func embedding(_ ids: MLXArray, _ name: String) throws -> MLXArray {
        let w = try tensor(name + ".weight")
        if let scales = tensors[name + ".scales"] {
            let biases = tensors[name + ".biases"]
            let q = quantization ?? inferQuantization(weight: w, scales: scales)
            let gatheredW = w[ids]
            let gatheredS = scales[ids]
            let gatheredB = biases.map { $0[ids] }
            return MLX.dequantized(gatheredW, scales: gatheredS, biases: gatheredB,
                                   groupSize: q.groupSize, bits: q.bits, mode: .affine, dtype: computeDType)
        }
        let result = w[ids]
        return result.dtype == computeDType ? result : result.asType(computeDType)
    }

    /// 2D convolution on channels-last `[B, H, W, C]`. Uses explicit `convLayout` (`.oihw` vs `.ohwi`) so
    /// 3-channel RGB 3×3 kernels (`[out, 3, 3, 3]`) are never misclassified.
    func conv2d(_ x: MLXArray, _ name: String, stride: Int = 1, padding: Int = 1) throws -> MLXArray {
        var kernel = try tensor(name + ".weight")
        if convLayout == .oihw {
            kernel = kernel.transposed(0, 2, 3, 1)
        }
        if kernel.dtype != x.dtype { kernel = kernel.asType(x.dtype) }
        var y = MLX.conv2d(x, kernel, stride: .init(stride), padding: .init(padding))
        if let bias = tensors[name + ".bias"] {
            y = y + (bias.dtype == y.dtype ? bias : bias.asType(y.dtype))
        }
        return y
    }

    func conv2d(_ x: MLXArray, anyOf names: [String], stride: Int = 1, padding: Int = 1) throws -> MLXArray {
        try conv2d(x, try resolvePrefix(names), stride: stride, padding: padding)
    }

    /// 3D convolution on channels-last `[B, T, H, W, C]`. Uses explicit `convLayout` (`.oihw` = `[Out, In, kT, kH, kW]`,
    /// `.ohwi` = `[Out, kT, kH, kW, In]`).
    func conv3d(_ x: MLXArray, _ name: String, stride: (Int, Int, Int) = (1, 1, 1),
                padding: (Int, Int, Int) = (0, 0, 0)) throws -> MLXArray {
        var kernel = try tensor(name + ".weight")
        if convLayout == .oihw {
            kernel = kernel.transposed(0, 2, 3, 4, 1)
        }
        if kernel.dtype != x.dtype { kernel = kernel.asType(x.dtype) }
        var y = MLX.conv3d(x, kernel, stride: .init(stride), padding: .init(padding))
        if let bias = tensors[name + ".bias"] {
            y = y + (bias.dtype == y.dtype ? bias : bias.asType(y.dtype))
        }
        return y
    }

    private func inferQuantization(weight: MLXArray, scales: MLXArray) -> MLXManifest.Quantization {
        // Default mflux group size is 64; infer bits from ratio of packed columns to scale columns.
        let groupSize = 64
        if weight.ndim == 2, scales.ndim == 2, scales.dim(1) > 0 {
            let unquantizedCols = scales.dim(1) * groupSize
            let packFactor = max(1, unquantizedCols / max(1, weight.dim(1)))
            let bits = 32 / packFactor
            if bits == 4 || bits == 8 { return .init(bits: bits, groupSize: groupSize) }
        }
        return .init(bits: 4, groupSize: groupSize)
    }
}

// MARK: Shared MLX Math Primitives

enum MLXOps {
    static func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }

    /// Exact GELU (`0.5 * x * (1 + erf(x / sqrt(2)))`).
    static func gelu(_ x: MLXArray) -> MLXArray {
        x * 0.5 * (1 + erf(x / Float(2).squareRoot()))
    }

    /// Tanh-approximate GELU (`gelu_pytorch_tanh` / `gelu-approximate`), matching T5-v1.1, FLUX, and LTX-Video.
    static func geluApprox(_ x: MLXArray) -> MLXArray {
        let xf = x.asType(.float32)
        let k = Float(2.0 / Double.pi).squareRoot()
        let out = 0.5 * xf * (1.0 + tanh(k * (xf + 0.044715 * xf * xf * xf)))
        return x.dtype == .float32 ? out : out.asType(x.dtype)
    }

    /// CLIP QuickGELU (`x * sigmoid(1.702 * x)`).
    static func quickGelu(_ x: MLXArray) -> MLXArray {
        x * sigmoid(x * Float(1.702))
    }

    /// Float32-accumulated RMSNorm with optional affine weight.
    static func rmsNorm(_ x: MLXArray, weight: MLXArray? = nil, eps: Float = 1e-6) -> MLXArray {
        if let weight {
            return MLXFast.rmsNorm(x, weight: weight.dtype == x.dtype ? weight : weight.asType(x.dtype), eps: eps)
        }
        let xf = x.asType(.float32)
        let norm = xf * rsqrt(mean(xf * xf, axis: -1, keepDims: true) + eps)
        return x.dtype == .float32 ? norm : norm.asType(x.dtype)
    }

    /// LayerNorm over the last axis with optional affine weight and bias.
    static func layerNorm(_ x: MLXArray, weight: MLXArray? = nil, bias: MLXArray? = nil, eps: Float = 1e-5) -> MLXArray {
        let w = weight.map { $0.dtype == x.dtype ? $0 : $0.asType(x.dtype) }
        let b = bias.map { $0.dtype == x.dtype ? $0 : $0.asType(x.dtype) }
        return MLXFast.layerNorm(x, weight: w, bias: b, eps: eps)
    }

    /// Float32-accumulated GroupNorm on channels-last `[B, H, W, C]`.
    static func groupNorm(_ x: MLXArray, weight: MLXArray, bias: MLXArray, groups: Int = 32, eps: Float = 1e-6) -> MLXArray {
        let (b, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let grouped = x.asType(.float32).reshaped(b, h * w, groups, c / groups)
        let m = grouped.mean(axes: [1, 3], keepDims: true)
        let v = grouped.variance(axes: [1, 3], keepDims: true)
        let norm = ((grouped - m) * rsqrt(v + eps)).reshaped(b, h, w, c)
        let out = norm * weight.asType(.float32) + bias.asType(.float32)
        return x.dtype == .float32 ? out : out.asType(x.dtype)
    }

    /// LTX-Video PixelNorm across channels on `[B, T, H, W, C]` (last axis).
    static func pixelNorm(_ x: MLXArray, eps: Float = 1e-8) -> MLXArray {
        let xf = x.asType(.float32)
        let out = xf * rsqrt(mean(xf * xf, axis: -1, keepDims: true) + eps)
        return x.dtype == .float32 ? out : out.asType(x.dtype)
    }

    /// Standard Diffusers sinusoidal timestep embedding (`flip_sin_to_cos = true`, `downscale_freq_shift = 0`).
    /// Accepts 1D `[B]` or 2D `[B, N]` timesteps and returns `[..., dim]`.
    static func sinusoidalTimestepEmbedding(_ timesteps: MLXArray, dim: Int, maxPeriod: Float = 10_000,
                                            flipSinToCos: Bool = true, downscaleFreqShift: Float = 0,
                                            scale: Float = 1.0) -> MLXArray {
        let half = dim / 2
        let exponent = -log(maxPeriod) * MLXArray(0 ..< Int32(half)).asType(.float32) / (Float(half) - downscaleFreqShift)
        let freqs = exp(exponent)
        let args = timesteps.asType(.float32)[.ellipsis, .newAxis] * freqs * scale
        let sinPart = sin(args)
        let cosPart = cos(args)
        var emb = flipSinToCos ? concatenated([cosPart, sinPart], axis: -1) : concatenated([sinPart, cosPart], axis: -1)
        if dim % 2 == 1 {
            emb = concatenated([emb, MLXArray.zeros(emb.shape.dropLast() + [1], type: Float.self)], axis: -1)
        }
        return emb
    }
}
