import CoreGraphics
import Foundation
import MLX
import MLXFast
import MLXRandom

/// Configuration for the LTX-Video 3D DiT transformer.
struct MLXLTXTransformerConfig: Hashable, Sendable {
    enum StandardizationNorm: String, Codable, Hashable, Sendable {
        case rmsNorm = "rms_norm"
        case layerNorm = "layer_norm"
    }

    var inChannels: Int = 128
    var outChannels: Int = 128
    var numHeads: Int = 32
    var headDim: Int = 64
    var numLayers: Int = 28
    var captionChannels: Int = 4096
    var baseNumFrames: Float = 20.0
    var baseHeight: Float = 2048.0
    var baseWidth: Float = 2048.0
    var theta: Float = 10_000.0
    var timestepScaleMultiplier: Float = 1000.0
    var normEps: Float = 1e-6
    var qkNormEps: Float = 1e-6
    /// Confirmed `"rms_norm"` in `ltxv-2b-0.9.8-distilled.safetensors` metadata and Diffusers `LTXVideoTransformerBlock`.
    var standardizationNorm: StandardizationNorm = .rmsNorm
    /// Matches Lightricks LTX-Video 0.9.8 `causal_fix = True` (frame 0 spans `[0, 1)`, frame `t >= 1` starts at `t * sT - (sT - 1)`).
    var causalTemporalRope: Bool = true

    var hiddenSize: Int { numHeads * headDim }

    static let v098Distilled2B = MLXLTXTransformerConfig()

    /// Parses a Lightricks / Diffusers transformer config JSON (missing fields fall back to v0.9.8 defaults).
    static func load(from url: URL) throws -> MLXLTXTransformerConfig {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalModelError("Invalid LTX transformer config JSON at \(url.lastPathComponent).")
        }
        let dict = (json["transformer"] as? [String: Any]) ?? json
        var cfg = MLXLTXTransformerConfig()
        if let v = dict["in_channels"] as? Int { cfg.inChannels = v }
        if let v = dict["out_channels"] as? Int { cfg.outChannels = v }
        if let v = dict["num_attention_heads"] as? Int { cfg.numHeads = v }
        if let v = dict["attention_head_dim"] as? Int { cfg.headDim = v }
        if let v = dict["num_layers"] as? Int { cfg.numLayers = v }
        if let v = dict["caption_channels"] as? Int { cfg.captionChannels = v }
        if let maxPos = dict["positional_embedding_max_pos"] as? [NSNumber], maxPos.count >= 3 {
            cfg.baseNumFrames = maxPos[0].floatValue
            cfg.baseHeight = maxPos[1].floatValue
            cfg.baseWidth = maxPos[2].floatValue
        }
        if let v = dict["positional_embedding_theta"] as? NSNumber { cfg.theta = v.floatValue }
        if let v = dict["timestep_scale_multiplier"] as? NSNumber { cfg.timestepScaleMultiplier = v.floatValue }
        if let v = dict["norm_eps"] as? NSNumber { cfg.normEps = v.floatValue; cfg.qkNormEps = v.floatValue }
        if let norm = dict["standardization_norm"] as? String, let parsed = StandardizationNorm(rawValue: norm) {
            cfg.standardizationNorm = parsed
        }
        if let v = dict["causal_temporal_rope"] as? Bool { cfg.causalTemporalRope = v }
        return cfg
    }
}

/// Configuration for the LTX-Video 0.9.8 3D Causal Video VAE.
struct MLXLTXVAEConfig: Hashable, Sendable {
    enum DownBlockKind: Hashable, Sendable {
        case res(layers: Int)
        case downsample(stride: (Int, Int, Int), inChannels: Int, outChannels: Int)

        static func == (lhs: DownBlockKind, rhs: DownBlockKind) -> Bool {
            switch (lhs, rhs) {
            case let (.res(a), .res(b)): a == b
            case let (.downsample(sa, ia, oa), .downsample(sb, ib, ob)):
                sa.0 == sb.0 && sa.1 == sb.1 && sa.2 == sb.2 && ia == ib && oa == ob
            default: false
            }
        }

        func hash(into hasher: inout Hasher) {
            switch self {
            case .res(let layers):
                hasher.combine(0); hasher.combine(layers)
            case let .downsample(s, i, o):
                hasher.combine(1); hasher.combine(s.0); hasher.combine(s.1); hasher.combine(s.2); hasher.combine(i); hasher.combine(o)
            }
        }
    }

    enum UpBlockKind: Hashable, Sendable {
        case res(layers: Int, channels: Int)
        case upsample(stride: (Int, Int, Int), inChannels: Int, upscaleFactor: Int, residual: Bool)

        static func == (lhs: UpBlockKind, rhs: UpBlockKind) -> Bool {
            switch (lhs, rhs) {
            case let (.res(la, ca), .res(lb, cb)): la == lb && ca == cb
            case let (.upsample(sa, ia, fa, ra), .upsample(sb, ib, fb, rb)):
                sa.0 == sb.0 && sa.1 == sb.1 && sa.2 == sb.2 && ia == ib && fa == fb && ra == rb
            default: false
            }
        }

        func hash(into hasher: inout Hasher) {
            switch self {
            case let .res(l, c):
                hasher.combine(0); hasher.combine(l); hasher.combine(c)
            case let .upsample(s, i, f, r):
                hasher.combine(1); hasher.combine(s.0); hasher.combine(s.1); hasher.combine(s.2)
                hasher.combine(i); hasher.combine(f); hasher.combine(r)
            }
        }
    }

    var latentChannels: Int = 128
    var patchSize: Int = 4
    var patchSizeT: Int = 1
    var spatialCompression: Int = 32
    var temporalCompression: Int = 8
    var encoderCausal: Bool = true
    var decoderCausal: Bool = false
    var decoderTimestepConditioning: Bool = true
    var decoderTimestep: Float = 0.05
    var timestepScaleMultiplier: Float = 1000.0
    var normEps: Float = 1e-8
    var encoderBlocks: [DownBlockKind] = [
        .res(layers: 4),
        .downsample(stride: (1, 2, 2), inChannels: 128, outChannels: 256),
        .res(layers: 6),
        .downsample(stride: (2, 1, 1), inChannels: 256, outChannels: 512),
        .res(layers: 6),
        .downsample(stride: (2, 2, 2), inChannels: 512, outChannels: 1024),
        .res(layers: 2),
        .downsample(stride: (2, 2, 2), inChannels: 1024, outChannels: 2048),
        .res(layers: 2),
    ]
    var decoderBlocks: [UpBlockKind] = [
        .res(layers: 5, channels: 1024),
        .upsample(stride: (2, 2, 2), inChannels: 1024, upscaleFactor: 2, residual: true),
        .res(layers: 5, channels: 512),
        .upsample(stride: (2, 2, 2), inChannels: 512, upscaleFactor: 2, residual: true),
        .res(layers: 5, channels: 256),
        .upsample(stride: (2, 2, 2), inChannels: 256, upscaleFactor: 2, residual: true),
        .res(layers: 5, channels: 128),
    ]

    static let v098 = MLXLTXVAEConfig()

    /// Exact temporal receptive-field radius (in latent frames) of the decoder's `kT = 3` 3D convolutions.
    /// Walking backward from `conv_out` through `decoderBlocks` to `conv_in`:
    /// - `conv_out`: +1
    /// - `.res(layers)`: +2 * layers
    /// - `.upsample(stride: (st, _, _))`: ceil(radius / st) + 1
    /// - `conv_in`: +1
    var temporalReceptiveFieldRadiusLatents: Int {
        var radius = 1
        for block in decoderBlocks.reversed() {
            switch block {
            case let .res(layers, _):
                radius += layers * 2
            case let .upsample(stride, _, _, _):
                let st = max(1, stride.0)
                radius = (radius + st - 1) / st + 1
            }
        }
        radius += 1
        return radius
    }

    /// Bounded streaming temporal halo (in latent frames).
    /// With `temporalCompression = 8`, 1 latent = 8 pixel frames of context on each side plus an 8-frame
    /// linear crossfade (`blendPixels = min(8, scaleT)`), matching Diffusers `AutoencoderKLLTXVideo`
    /// temporal tiling while keeping 81-frame clips (`totalLatentT = 11`) strictly bounded in peak RAM.
    var recommendedTemporalHaloLatents: Int {
        1
    }

    /// Bounded temporal chunking settings for streaming VAE decode so even 81-frame clips (`totalLatentT = 11`)
    /// never decode the full clip in one pass:
    /// - `staged == true` (<= 24 GB Macs): `core = 2, halo = 1` -> max window <= 5 latents (<= 33 pixel frames).
    /// - `staged == false`: `core = 3, halo = 1` -> max window <= 6 latents (<= 41 pixel frames).
    func recommendedTemporalChunkSettings(staged: Bool) -> (chunkLatents: Int, haloLatents: Int) {
        staged ? (chunkLatents: 2, haloLatents: recommendedTemporalHaloLatents)
               : (chunkLatents: 3, haloLatents: recommendedTemporalHaloLatents)
    }

    /// Parses an LTX VAE config JSON (supports both full Lightricks metadata and minimal custom configs).
    static func load(from url: URL) throws -> MLXLTXVAEConfig {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalModelError("Invalid LTX VAE config JSON at \(url.lastPathComponent).")
        }
        let dict = (json["vae"] as? [String: Any]) ?? json
        var cfg = MLXLTXVAEConfig()
        if let v = dict["latent_channels"] as? Int { cfg.latentChannels = v }
        if let v = dict["patch_size"] as? Int { cfg.patchSize = v }
        if let v = dict["patch_size_t"] as? Int { cfg.patchSizeT = v }
        if let v = dict["spatial_compression"] as? Int { cfg.spatialCompression = v }
        if let v = dict["temporal_compression"] as? Int { cfg.temporalCompression = v }
        if let v = dict["causal_encoder"] as? Bool { cfg.encoderCausal = v }
        if let v = dict["causal_decoder"] as? Bool { cfg.decoderCausal = v }
        if let v = dict["timestep_conditioning"] as? Bool { cfg.decoderTimestepConditioning = v }
        if let v = dict["decoder_timestep"] as? NSNumber { cfg.decoderTimestep = v.floatValue }
        if let v = dict["timestep_scale_multiplier"] as? NSNumber { cfg.timestepScaleMultiplier = v.floatValue }
        if let v = dict["norm_eps"] as? NSNumber { cfg.normEps = v.floatValue }

        if let enc = dict["encoder_blocks_spec"] as? [[String: Any]] {
            cfg.encoderBlocks = enc.compactMap { item in
                guard let kind = item["kind"] as? String else { return nil }
                if kind == "res", let layers = item["layers"] as? Int {
                    return .res(layers: layers)
                }
                if kind == "downsample",
                   let stride = item["stride"] as? [Int], stride.count == 3,
                   let inC = item["in_channels"] as? Int, let outC = item["out_channels"] as? Int {
                    return .downsample(stride: (stride[0], stride[1], stride[2]), inChannels: inC, outChannels: outC)
                }
                return nil
            }
        }
        if let dec = dict["decoder_blocks_spec"] as? [[String: Any]] {
            cfg.decoderBlocks = dec.compactMap { item in
                guard let kind = item["kind"] as? String else { return nil }
                if kind == "res", let layers = item["layers"] as? Int, let channels = item["channels"] as? Int {
                    return .res(layers: layers, channels: channels)
                }
                if kind == "upsample",
                   let stride = item["stride"] as? [Int], stride.count == 3,
                   let inC = item["in_channels"] as? Int {
                    let factor = (item["upscale_factor"] as? Int) ?? 2
                    let residual = (item["residual"] as? Bool) ?? true
                    return .upsample(stride: (stride[0], stride[1], stride[2]), inChannels: inC, upscaleFactor: factor, residual: residual)
                }
                return nil
            }
        }
        return cfg
    }
}

// MARK: LTX-Video 3D DiT Transformer

struct MLXLTXTransformer: @unchecked Sendable {
    let config: MLXLTXTransformerConfig
    let store: MLXWeightStore

    /// Computes 3D fractional RoPE matching Lightricks LTX-Video 0.9.8 / Diffusers `LTXVideoRotaryPosEmbed`.
    /// When `config.causalTemporalRope == true`, applies LTX 0.9.8's causal frame alignment where latent
    /// frame 0 sits at pixel time `0` and latent frame `t >= 1` starts at `t * temporalCompression - (temporalCompression - 1)`.
    /// Returns `(cosFreqs, sinFreqs)` of shape `[1, T*H*W, hiddenSize]` in float32.
    func rotaryEmbeddings(numFrames: Int, height: Int, width: Int,
                          temporalCompression: Int = 8, fps: Double = 24.0,
                          spatialScale: Float = 32.0) -> (cos: MLXArray, sin: MLXArray) {
        let fpsF = Float(max(1.0, fps))
        let gridT: MLXArray
        if config.causalTemporalRope {
            var tCoords = [Float](repeating: 0, count: numFrames)
            for t in 0 ..< numFrames {
                let pixelT: Float = t == 0 ? 0 : Float(t * temporalCompression - (temporalCompression - 1))
                tCoords[t] = pixelT / (fpsF * config.baseNumFrames)
            }
            gridT = MLXArray(tCoords)
        } else {
            let temporalScale = Float(temporalCompression) / fpsF
            gridT = MLXArray(0 ..< Int32(numFrames)).asType(.float32) * (temporalScale / config.baseNumFrames)
        }
        let gridH = MLXArray(0 ..< Int32(height)).asType(.float32) * (spatialScale / config.baseHeight)
        let gridW = MLXArray(0 ..< Int32(width)).asType(.float32) * (spatialScale / config.baseWidth)

        let tFull = broadcast(gridT.reshaped(numFrames, 1, 1), to: [numFrames, height, width]).reshaped(-1)
        let hFull = broadcast(gridH.reshaped(1, height, 1), to: [numFrames, height, width]).reshaped(-1)
        let wFull = broadcast(gridW.reshaped(1, 1, width), to: [numFrames, height, width]).reshaped(-1)
        let grid = stacked([tFull, hFull, wFull], axis: -1).expandedDimensions(axis: 0)

        let dim = config.hiddenSize
        let numFreqs = max(1, dim / 6)
        let exponents: MLXArray
        if numFreqs > 1 {
            exponents = MLXArray(0 ..< Int32(numFreqs)).asType(.float32) / Float(numFreqs - 1)
        } else {
            exponents = MLXArray([Float(0)])
        }
        let baseFreqs = pow(MLXArray(config.theta), exponents) * (Float.pi / 2.0)
        var freqs = (grid[.ellipsis, .newAxis] * 2.0 - 1.0) * baseFreqs
        freqs = freqs.transposed(0, 1, 3, 2).reshaped(1, numFrames * height * width, numFreqs * 3)

        var cosFreqs = stacked([cos(freqs), cos(freqs)], axis: -1).reshaped(1, numFrames * height * width, numFreqs * 6)
        var sinFreqs = stacked([sin(freqs), sin(freqs)], axis: -1).reshaped(1, numFrames * height * width, numFreqs * 6)

        let remainder = dim - numFreqs * 6
        if remainder > 0 {
            let cosPad = MLXArray.ones([1, numFrames * height * width, remainder], type: Float.self)
            let sinPad = MLXArray.zeros([1, numFrames * height * width, remainder], type: Float.self)
            cosFreqs = concatenated([cosPad, cosFreqs], axis: -1)
            sinFreqs = concatenated([sinPad, sinFreqs], axis: -1)
        }
        return (cosFreqs, sinFreqs)
    }

    static func applyRotary(_ x: MLXArray, freqs: (cos: MLXArray, sin: MLXArray)) -> MLXArray {
        let (b, seq, dim) = (x.dim(0), x.dim(1), x.dim(2))
        let pairs = x.asType(.float32).reshaped(b, seq, dim / 2, 2)
        let xReal = pairs[0..., 0..., 0..., 0]
        let xImag = pairs[0..., 0..., 0..., 1]
        let rotated = stacked([-xImag, xReal], axis: -1).reshaped(b, seq, dim)
        let out = x.asType(.float32) * freqs.cos + rotated * freqs.sin
        return out.asType(x.dtype)
    }

    /// Forward pass accepting per-token timesteps `[B, N]` (or `[B, 1]`) so `.startFrame` conditioning can pin
    /// latent frame 0 at `t = 0` while remaining frames denoise freely.
    func forward(hiddenStates: MLXArray, encoderHiddenStates: MLXArray, encoderAttentionMask: MLXArray?,
                 timesteps: MLXArray, numFrames: Int, height: Int, width: Int,
                 fps: Double, spatialCompression: Int = 32, temporalCompression: Int = 8) throws -> MLXArray {
        let batch = hiddenStates.dim(0)
        let seqLen = hiddenStates.dim(1)
        let dtype = hiddenStates.dtype

        let rope = rotaryEmbeddings(numFrames: numFrames, height: height, width: width,
                                    temporalCompression: temporalCompression, fps: fps,
                                    spatialScale: Float(spatialCompression))

        var x = try store.linear(hiddenStates, anyOf: ["patchify_proj", "proj_in"])

        let tShape = timesteps.shape
        let tTokens = tShape.count == 2 ? tShape[1] : 1
        let scaledT = timesteps.reshaped(-1) * config.timestepScaleMultiplier
        let tSin = MLXOps.sinusoidalTimestepEmbedding(scaledT, dim: 256, flipSinToCos: true, downscaleFreqShift: 0)
            .asType(dtype)
        var embeddedT = try store.linear(tSin, anyOf: [
            "adaln_single.emb.timestep_embedder.linear_1",
            "time_embed.emb.timestep_embedder.linear_1",
        ])
        embeddedT = MLXOps.silu(embeddedT)
        embeddedT = try store.linear(embeddedT, anyOf: [
            "adaln_single.emb.timestep_embedder.linear_2",
            "time_embed.emb.timestep_embedder.linear_2",
        ])
        let tembFlat = try store.linear(MLXOps.silu(embeddedT), anyOf: [
            "adaln_single.linear",
            "time_embed.linear",
        ])
        let temb = tembFlat.reshaped(batch, tTokens, 6, config.hiddenSize)
        let embeddedTimestep = embeddedT.reshaped(batch, tTokens, config.hiddenSize)

        var caption = try store.linear(encoderHiddenStates, "caption_projection.linear_1")
        caption = MLXOps.geluApprox(caption)
        caption = try store.linear(caption, "caption_projection.linear_2")

        let crossMask: MLXArray? = encoderAttentionMask.map { mask in
            let inv = (MLXArray(Float(1.0)) - mask.asType(.float32)) * Float(-10_000.0)
            return inv.reshaped(batch, 1, 1, mask.dim(1)).asType(dtype)
        }

        for i in 0 ..< config.numLayers {
            try MLXCancellation.check()
            x = try transformerBlock(x, encoderHiddenStates: caption, temb: temb,
                                     rope: rope, crossMask: crossMask, index: i)
            if (i + 1) % 7 == 0 { eval(x) }
        }

        let outTable = try store.tensor("scale_shift_table").asType(dtype)
        let outShift = outTable[0] + embeddedTimestep
        let outScale = outTable[1] + embeddedTimestep
        x = MLXOps.layerNorm(x, eps: config.normEps) * (1 + outScale) + outShift
        x = try store.linear(x, "proj_out")
        precondition(x.dim(1) == seqLen)
        return x
    }

    private func blockNorm(_ x: MLXArray) -> MLXArray {
        switch config.standardizationNorm {
        case .rmsNorm: MLXOps.rmsNorm(x, eps: config.normEps)
        case .layerNorm: MLXOps.layerNorm(x, eps: config.normEps)
        }
    }

    private func transformerBlock(_ hiddenStates: MLXArray, encoderHiddenStates: MLXArray, temb: MLXArray,
                                  rope: (cos: MLXArray, sin: MLXArray), crossMask: MLXArray?, index: Int) throws -> MLXArray {
        let prefix = "transformer_blocks.\(index)"
        let dtype = hiddenStates.dtype
        let table = try store.tensor("\(prefix).scale_shift_table").asType(dtype)
        let ada = table.reshaped(1, 1, 6, config.hiddenSize) + temb

        let shiftMSA = ada[0..., 0..., 0, 0...]
        let scaleMSA = ada[0..., 0..., 1, 0...]
        let gateMSA = ada[0..., 0..., 2, 0...]
        let shiftMLP = ada[0..., 0..., 3, 0...]
        let scaleMLP = ada[0..., 0..., 4, 0...]
        let gateMLP = ada[0..., 0..., 5, 0...]

        var x = hiddenStates
        let norm1 = blockNorm(x) * (1 + scaleMSA) + shiftMSA
        let selfAttn = try attention(norm1, context: nil, rope: rope, mask: nil, prefix: "\(prefix).attn1")
        x = x + selfAttn * gateMSA

        let crossAttn = try attention(x, context: encoderHiddenStates, rope: nil, mask: crossMask, prefix: "\(prefix).attn2")
        x = x + crossAttn

        let norm2 = blockNorm(x) * (1 + scaleMLP) + shiftMLP
        var ff = try store.linear(norm2, "\(prefix).ff.net.0.proj")
        ff = MLXOps.geluApprox(ff)
        ff = try store.linear(ff, "\(prefix).ff.net.2")
        x = x + ff * gateMLP
        return x
    }

    private func attention(_ hiddenStates: MLXArray, context: MLXArray?, rope: (cos: MLXArray, sin: MLXArray)?,
                           mask: MLXArray?, prefix: String) throws -> MLXArray {
        let kvSource = context ?? hiddenStates
        let batch = hiddenStates.dim(0)
        let qLen = hiddenStates.dim(1)
        let kvLen = kvSource.dim(1)

        var q = try store.linear(hiddenStates, "\(prefix).to_q")
        var k = try store.linear(kvSource, "\(prefix).to_k")
        let v = try store.linear(kvSource, "\(prefix).to_v")

        let qNormW = try store.first(["\(prefix).q_norm.weight", "\(prefix).norm_q.weight"])
        let kNormW = try store.first(["\(prefix).k_norm.weight", "\(prefix).norm_k.weight"])
        q = MLXOps.rmsNorm(q, weight: qNormW, eps: config.qkNormEps)
        k = MLXOps.rmsNorm(k, weight: kNormW, eps: config.qkNormEps)

        if let rope {
            q = Self.applyRotary(q, freqs: rope)
            k = Self.applyRotary(k, freqs: rope)
        }

        q = q.reshaped(batch, qLen, config.numHeads, config.headDim).transposed(0, 2, 1, 3)
        k = k.reshaped(batch, kvLen, config.numHeads, config.headDim).transposed(0, 2, 1, 3)
        let vh = v.reshaped(batch, kvLen, config.numHeads, config.headDim).transposed(0, 2, 1, 3)

        let scale = Float(1.0) / Float(config.headDim).squareRoot()
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: vh, scale: scale, mask: mask)
            .transposed(0, 2, 1, 3)
            .reshaped(batch, qLen, config.hiddenSize)
        return try store.linear(out, "\(prefix).to_out.0")
    }
}

// MARK: LTX-Video 0.9.8 3D Causal Video VAE

struct MLXLTXVideoVAE: @unchecked Sendable {
    let config: MLXLTXVAEConfig
    let store: MLXWeightStore

    /// Pull-based temporal-chunked decoder yielding decoded RGB chunks `[1, chunkFrames, H, W, 3]` on demand
    /// so `EngineVideo.write` streams directly to MP4 with bounded RAM.
    ///
    /// Each core latent chunk `coreStart ..< coreEnd` is decoded with `haloLatents` real context latents on
    /// both sides so `kT = 3` 3D convolutions never suffer artificial boundary reflection at chunk seams.
    /// The valid interior frames are cropped at exact global pixel coordinates and lightly crossfaded over
    /// `blendPixels` frames inside the halo overlap to eliminate deep-block seam discontinuities while
    /// maintaining exact total frame count `1 + (totalLatentT - 1) * temporalCompression`.
    final class ChunkIterator {
        private let vae: MLXLTXVideoVAE
        private let z: MLXArray
        private let totalLatentT: Int
        private let coreLatents: Int
        private let haloLatents: Int
        private let spatialTileLatents: Int?
        private let scaleT: Int
        private let blendPixels: Int
        private var coreStart = 0
        private var done = false
        private var pendingTail: MLXArray?
        private var queued: [MLXArray] = []
        /// Maximum latent window length passed to `decodeSpatiallyTiled` across all chunks so far.
        private(set) var maxDecodedWindowLatents: Int = 0
        /// Maximum pixel-frame window length materialized at once across all chunks so far.
        private(set) var maxDecodedWindowFrames: Int = 0
        /// Number of VAE decode passes executed by this iterator.
        private(set) var decodedChunkCount: Int = 0

        init(
            vae: MLXLTXVideoVAE,
            denormalizedLatents: MLXArray,
            temporalChunkLatents: Int,
            temporalHaloLatents: Int? = nil,
            spatialTileLatents: Int?
        ) {
            self.vae = vae
            self.z = denormalizedLatents
            self.totalLatentT = denormalizedLatents.dim(1)
            self.coreLatents = max(1, temporalChunkLatents)
            self.haloLatents = max(1, temporalHaloLatents ?? vae.config.recommendedTemporalHaloLatents)
            self.spatialTileLatents = spatialTileLatents
            self.scaleT = max(1, vae.config.temporalCompression)
            self.blendPixels = self.scaleT >= 2 ? min(8, self.scaleT) : 0
        }

        func nextChunk() throws -> MLXArray? {
            if !queued.isEmpty { return queued.removeFirst() }
            while !done {
                try MLXCancellation.check()
                if totalLatentT <= coreLatents {
                    done = true
                    let chunk = try vae.decodeSpatiallyTiled(z, tileLatents: spatialTileLatents)
                    eval(chunk)
                    maxDecodedWindowLatents = max(maxDecodedWindowLatents, z.dim(1))
                    maxDecodedWindowFrames = max(maxDecodedWindowFrames, chunk.dim(1))
                    decodedChunkCount += 1
                    return chunk
                }

                let coreEnd = min(totalLatentT, coreStart + coreLatents)
                let isFirst = (coreStart == 0)
                let isLast = (coreEnd == totalLatentT)

                let extraRight = (!isLast && blendPixels > 0) ? 1 : 0
                let winStart = max(0, coreStart - haloLatents)
                let winEnd = min(totalLatentT, coreEnd + haloLatents + extraRight)
                let haloLeft = coreStart - winStart

                let subZ = z[0..., winStart ..< winEnd, 0..., 0..., 0...]
                let decoded = try vae.decodeSpatiallyTiled(subZ, tileLatents: spatialTileLatents)
                eval(decoded)
                maxDecodedWindowLatents = max(maxDecodedWindowLatents, subZ.dim(1))
                maxDecodedWindowFrames = max(maxDecodedWindowFrames, decoded.dim(1))
                decodedChunkCount += 1

                // Exact interior pixel slice matching global pixel coordinates:
                // In `subZ`, local latent 0 owns pixel 0 (1 frame) and local latent j >= 1 owns
                // pixel range `[1 + (j - 1) * scaleT, 1 + j * scaleT)`.
                let cropStart: Int
                let cropEnd: Int
                if isFirst {
                    cropStart = 0
                    cropEnd = 1 + (coreEnd - 1) * scaleT
                } else {
                    cropStart = 1 + (haloLeft - 1) * scaleT
                    cropEnd = 1 + (haloLeft + (coreEnd - coreStart) - 1) * scaleT
                }

                var emitStart = cropStart
                if let tail = pendingTail, blendPixels > 0, cropStart + blendPixels <= cropEnd {
                    let head = decoded[0..., cropStart ..< (cropStart + blendPixels), 0..., 0..., 0...]
                    let alpha = (MLXArray(0 ..< Int32(blendPixels)).asType(.float32) + 0.5) / Float(blendPixels)
                    let w = alpha.reshaped(1, blendPixels, 1, 1, 1).asType(decoded.dtype)
                    let blended = tail * (1 - w) + head * w
                    eval(blended)
                    queued.append(blended)
                    emitStart = cropStart + blendPixels
                    pendingTail = nil
                } else if let tail = pendingTail {
                    queued.append(tail)
                    pendingTail = nil
                }

                if emitStart < cropEnd {
                    queued.append(decoded[0..., emitStart ..< cropEnd, 0..., 0..., 0...])
                }

                if !isLast && blendPixels > 0 && cropEnd + blendPixels <= decoded.dim(1) {
                    // These `blendPixels` frames align 1-to-1 with the next chunk's `cropStart ..< cropStart + blendPixels`.
                    let tail = decoded[0..., cropEnd ..< (cropEnd + blendPixels), 0..., 0..., 0...]
                    eval(tail)
                    pendingTail = tail
                }

                if isLast {
                    done = true
                    pendingTail = nil
                } else {
                    coreStart = coreEnd
                    MLX.Memory.clearCache()
                }

                if !queued.isEmpty { return queued.removeFirst() }
            }
            return nil
        }
    }

    func latentsMean(dtype: DType) throws -> MLXArray {
        let raw = try store.first(["per_channel_statistics.mean-of-means", "latents_mean"])
        return raw.dtype == dtype ? raw : raw.asType(dtype)
    }

    func latentsStd(dtype: DType) throws -> MLXArray {
        let raw = try store.first(["per_channel_statistics.std-of-means", "latents_std"])
        return raw.dtype == dtype ? raw : raw.asType(dtype)
    }

    func normalizeLatents(_ latents: MLXArray) throws -> MLXArray {
        let mean = try latentsMean(dtype: latents.dtype)
        let std = try latentsStd(dtype: latents.dtype)
        return (latents - mean) / std
    }

    func denormalizeLatents(_ latents: MLXArray) throws -> MLXArray {
        let mean = try latentsMean(dtype: latents.dtype)
        let std = try latentsStd(dtype: latents.dtype)
        return latents * std + mean
    }

    /// Encodes `[B, T, H, W, 3]` video in `[-1, 1]` to normalized latent `[B, T_lat, H_lat, W_lat, C_lat]`.
    func encode(_ video: MLXArray) throws -> MLXArray {
        let p = config.patchSize
        let (b, t, h, w, c) = (video.dim(0), video.dim(1), video.dim(2), video.dim(3), video.dim(4))
        var x = video.reshaped(b, t, h / p, p, w / p, p, c)
            .transposed(0, 1, 2, 4, 6, 5, 3)
            .reshaped(b, t, h / p, w / p, c * p * p)

        x = try causalConv3d(x, prefix: "encoder.conv_in", causal: config.encoderCausal)

        for (index, block) in config.encoderBlocks.enumerated() {
            try MLXCancellation.check()
            switch block {
            case .res(let layers):
                for j in 0 ..< layers {
                    x = try resnetBlock3d(x, prefix: "encoder.down_blocks.\(index).res_blocks.\(j)",
                                          temb: nil, causal: config.encoderCausal)
                }
            case let .downsample(stride, inChannels, outChannels):
                x = try downsample3d(x, prefix: "encoder.down_blocks.\(index)",
                                     stride: stride, inChannels: inChannels, outChannels: outChannels,
                                     causal: config.encoderCausal)
            }
            eval(x)
        }

        x = MLXOps.pixelNorm(x, eps: config.normEps)
        x = MLXOps.silu(x)
        x = try causalConv3d(x, prefix: "encoder.conv_out", causal: config.encoderCausal)
        let meanLatent = x[0..., 0..., 0..., 0..., 0 ..< config.latentChannels]
        return try normalizeLatents(meanLatent)
    }

    /// Full decode of normalized latents `[B, T_lat, H_lat, W_lat, C_lat]` to RGB `[B, T_out, H_out, W_out, 3]` in `[-1, 1]`.
    func decode(_ normalizedLatents: MLXArray) throws -> MLXArray {
        let z = try denormalizeLatents(normalizedLatents)
        return try decodeDenormalized(z)
    }

    func makeChunkIterator(_ normalizedLatents: MLXArray, temporalChunkLatents: Int = 3,
                           temporalHaloLatents: Int? = nil,
                           spatialTileLatents: Int? = nil) throws -> ChunkIterator {
        let z = try denormalizeLatents(normalizedLatents)
        return ChunkIterator(vae: self, denormalizedLatents: z,
                             temporalChunkLatents: temporalChunkLatents,
                             temporalHaloLatents: temporalHaloLatents ?? config.recommendedTemporalHaloLatents,
                             spatialTileLatents: spatialTileLatents)
    }

    /// Push wrapper around `ChunkIterator` for streaming decode and parity verification.
    func decodeStreaming(_ normalizedLatents: MLXArray, temporalChunkLatents: Int = 3,
                         temporalHaloLatents: Int? = nil,
                         spatialTileLatents: Int? = nil,
                         onChunk: (MLXArray) throws -> Void) throws {
        let iterator = try makeChunkIterator(normalizedLatents, temporalChunkLatents: temporalChunkLatents,
                                             temporalHaloLatents: temporalHaloLatents,
                                             spatialTileLatents: spatialTileLatents)
        while let chunk = try iterator.nextChunk() {
            try onChunk(chunk)
        }
    }

    func decodeSpatiallyTiled(_ denormalizedLatents: MLXArray, tileLatents: Int?) throws -> MLXArray {
        guard let tile = tileLatents,
              denormalizedLatents.dim(2) > tile || denormalizedLatents.dim(3) > tile else {
            return try decodeDenormalized(denormalizedLatents)
        }
        let (b, tLat, hLat, wLat) = (denormalizedLatents.dim(0), denormalizedLatents.dim(1),
                                     denormalizedLatents.dim(2), denormalizedLatents.dim(3))
        let scale = config.spatialCompression
        let outT = 1 + (tLat - 1) * config.temporalCompression
        let outH = hLat * scale
        let outW = wLat * scale
        let overlap = max(2, tile / 4)
        let step = max(1, tile - overlap)

        let accum = MLXArray.zeros([b, outT, outH, outW, 3], type: Float.self)
        let weights = MLXArray.zeros([1, 1, outH, outW, 1], type: Float.self)

        var y0 = 0
        while y0 < hLat {
            let y1 = min(hLat, y0 + tile)
            var x0 = 0
            while x0 < wLat {
                try MLXCancellation.check()
                let x1 = min(wLat, x0 + tile)
                let sub = denormalizedLatents[0..., 0..., y0 ..< y1, x0 ..< x1, 0...]
                let decoded = try decodeDenormalized(sub).asType(.float32)
                eval(decoded)

                let py0 = y0 * scale, py1 = y1 * scale
                let px0 = x0 * scale, px1 = x1 * scale
                let tileH = py1 - py0, tileW = px1 - px0
                let feather = overlap * scale

                var wy = [Float](repeating: 1, count: tileH)
                if y0 > 0 { for i in 0 ..< min(feather, tileH) { wy[i] = Float(i + 1) / Float(feather + 1) } }
                if y1 < hLat { for i in 0 ..< min(feather, tileH) { wy[tileH - 1 - i] = min(wy[tileH - 1 - i], Float(i + 1) / Float(feather + 1)) } }
                var wx = [Float](repeating: 1, count: tileW)
                if x0 > 0 { for i in 0 ..< min(feather, tileW) { wx[i] = Float(i + 1) / Float(feather + 1) } }
                if x1 < wLat { for i in 0 ..< min(feather, tileW) { wx[tileW - 1 - i] = min(wx[tileW - 1 - i], Float(i + 1) / Float(feather + 1)) } }

                let wMask = MLXArray(wy).reshaped(1, 1, tileH, 1, 1) * MLXArray(wx).reshaped(1, 1, 1, tileW, 1)
                accum[0..., 0..., py0 ..< py1, px0 ..< px1, 0...] = accum[0..., 0..., py0 ..< py1, px0 ..< px1, 0...] + decoded * wMask
                weights[0..., 0..., py0 ..< py1, px0 ..< px1, 0...] = weights[0..., 0..., py0 ..< py1, px0 ..< px1, 0...] + wMask

                if x1 == wLat { break }
                x0 += step
            }
            if y1 == hLat { break }
            y0 += step
        }
        return (accum / maximum(weights, MLXArray(Float(1e-6)))).asType(denormalizedLatents.dtype)
    }

    private func decodeDenormalized(_ z: MLXArray) throws -> MLXArray {
        let dtype = z.dtype
        let batch = z.dim(0)
        var x = try causalConv3d(z, prefix: "decoder.conv_in", causal: config.decoderCausal)

        let rawMult = store.firstOptional(["decoder.timestep_scale_multiplier"])
        let mult = rawMult.map { $0.asType(.float32).item(Float.self) } ?? config.timestepScaleMultiplier
        let scaledT = MLXArray.full([batch], values: MLXArray(config.decoderTimestep * mult))

        for (index, block) in config.decoderBlocks.enumerated() {
            try MLXCancellation.check()
            switch block {
            case let .res(layers, channels):
                let blockPrefix = "decoder.up_blocks.\(index)"
                let blockTemb: MLXArray?
                if config.decoderTimestepConditioning {
                    let rawTemb = try decoderTimeEmbed(scaledT, prefix: "\(blockPrefix).time_embedder", dtype: dtype)
                    blockTemb = rawTemb.reshaped(batch, 4, channels)
                } else {
                    blockTemb = nil
                }
                for j in 0 ..< layers {
                    x = try resnetBlock3d(x, prefix: "\(blockPrefix).res_blocks.\(j)",
                                          temb: blockTemb, causal: config.decoderCausal)
                }
            case let .upsample(stride, _, upscaleFactor, residual):
                x = try upsample3d(x, prefix: "decoder.up_blocks.\(index)",
                                   stride: stride, upscaleFactor: upscaleFactor,
                                   residual: residual, causal: config.decoderCausal)
            }
            eval(x)
        }

        x = MLXOps.pixelNorm(x, eps: config.normEps)
        if config.decoderTimestepConditioning {
            let lastChannels = x.dim(4)
            let lastTemb = try decoderTimeEmbed(scaledT, prefix: "decoder.last_time_embedder", dtype: dtype)
                .reshaped(batch, 2, lastChannels)
            let lastTable = try store.first(["decoder.last_scale_shift_table", "decoder.scale_shift_table"]).asType(dtype)
            let ada = lastTable.reshaped(1, 2, lastChannels) + lastTemb
            let shift = ada[0..., 0, 0...].reshaped(batch, 1, 1, 1, lastChannels)
            let scale = ada[0..., 1, 0...].reshaped(batch, 1, 1, 1, lastChannels)
            x = x * (1 + scale) + shift
        }

        x = MLXOps.silu(x)
        x = try causalConv3d(x, prefix: "decoder.conv_out", causal: config.decoderCausal)

        let p = config.patchSize
        let (b, t, h, w, totalC) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
        let outC = totalC / (p * p)
        return x.reshaped(b, t, h, w, outC, p, p)
            .transposed(0, 1, 2, 6, 3, 5, 4)
            .reshaped(b, t, h * p, w * p, outC)
    }

    private func decoderTimeEmbed(_ scaledT: MLXArray, prefix: String, dtype: DType) throws -> MLXArray {
        let sinEmb = MLXOps.sinusoidalTimestepEmbedding(scaledT, dim: 256, flipSinToCos: true, downscaleFreqShift: 0)
            .asType(dtype)
        var h = try store.linear(sinEmb, "\(prefix).timestep_embedder.linear_1")
        h = MLXOps.silu(h)
        h = try store.linear(h, "\(prefix).timestep_embedder.linear_2")
        return h
    }

    private func causalConv3d(_ x: MLXArray, prefix: String, causal: Bool) throws -> MLXArray {
        let resolved = try store.resolvePrefix(["\(prefix).conv", prefix])
        let weight = try store.tensor(resolved + ".weight")
        let isOIHWD = (store.convLayout == .oihw)
        let kT = isOIHWD ? weight.dim(2) : weight.dim(1)
        let kH = isOIHWD ? weight.dim(3) : weight.dim(2)
        let kW = isOIHWD ? weight.dim(4) : weight.dim(3)

        var padded = x
        if kT > 1 {
            if causal {
                let first = x[0..., 0 ..< 1, 0..., 0..., 0...]
                let left = concatenated(Array(repeating: first, count: kT - 1), axis: 1)
                padded = concatenated([left, x], axis: 1)
            } else {
                let leftCount = (kT - 1) / 2
                let rightCount = (kT - 1) / 2
                var parts: [MLXArray] = []
                if leftCount > 0 {
                    let first = x[0..., 0 ..< 1, 0..., 0..., 0...]
                    parts.append(contentsOf: Array(repeating: first, count: leftCount))
                }
                parts.append(x)
                if rightCount > 0 {
                    let last = x[0..., (x.dim(1) - 1) ..< x.dim(1), 0..., 0..., 0...]
                    parts.append(contentsOf: Array(repeating: last, count: rightCount))
                }
                padded = concatenated(parts, axis: 1)
            }
        }

        return try store.conv3d(padded, resolved, stride: (1, 1, 1), padding: (0, kH / 2, kW / 2))
    }

    private func resnetBlock3d(_ x: MLXArray, prefix: String, temb: MLXArray?, causal: Bool) throws -> MLXArray {
        let dtype = x.dtype
        let batch = x.dim(0)
        var h = MLXOps.pixelNorm(x, eps: config.normEps)

        var shift2: MLXArray? = nil
        var scale2: MLXArray? = nil
        if let temb, let table = store.firstOptional(["\(prefix).scale_shift_table"]) {
            let c = x.dim(4)
            let ada = table.asType(dtype).reshaped(1, 4, c) + temb
            let shift1 = ada[0..., 0, 0...].reshaped(batch, 1, 1, 1, c)
            let scale1 = ada[0..., 1, 0...].reshaped(batch, 1, 1, 1, c)
            shift2 = ada[0..., 2, 0...].reshaped(batch, 1, 1, 1, c)
            scale2 = ada[0..., 3, 0...].reshaped(batch, 1, 1, 1, c)
            h = h * (1 + scale1) + shift1
        }

        h = MLXOps.silu(h)
        h = try causalConv3d(h, prefix: "\(prefix).conv1", causal: causal)
        h = MLXOps.pixelNorm(h, eps: config.normEps)
        if let s2 = shift2, let sc2 = scale2 {
            h = h * (1 + sc2) + s2
        }
        h = MLXOps.silu(h)
        h = try causalConv3d(h, prefix: "\(prefix).conv2", causal: causal)

        var shortcut = x
        if store.has("\(prefix).conv_shortcut.weight") || store.has("\(prefix).conv_shortcut.conv.weight") {
            if let norm3W = store.firstOptional(["\(prefix).norm3.weight"]) {
                let norm3B = store.firstOptional(["\(prefix).norm3.bias"])
                shortcut = MLXOps.layerNorm(shortcut, weight: norm3W, bias: norm3B, eps: 1e-6)
            }
            shortcut = try causalConv3d(shortcut, prefix: "\(prefix).conv_shortcut", causal: causal)
        }
        return shortcut + h
    }

    private func downsample3d(_ input: MLXArray, prefix: String, stride: (Int, Int, Int),
                              inChannels: Int, outChannels: Int, causal: Bool) throws -> MLXArray {
        let (st, sh, sw) = stride
        var x = input
        if st > 1 {
            let first = x[0..., 0 ..< (st - 1), 0..., 0..., 0...]
            x = concatenated([first, x], axis: 1)
        }
        let (b, t, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
        let groupSize = (inChannels * st * sh * sw) / outChannels

        let resPacked = x.reshaped(b, t / st, st, h / sh, sh, w / sw, sw, c)
            .transposed(0, 1, 3, 5, 7, 2, 4, 6)
            .reshaped(b, t / st, h / sh, w / sw, outChannels, groupSize)
        let residual = mean(resPacked, axis: -1)

        let convOut = try causalConv3d(x, prefix: "\(prefix).conv", causal: causal)
        let cConv = convOut.dim(4)
        let main = convOut.reshaped(b, t / st, st, h / sh, sh, w / sw, sw, cConv)
            .transposed(0, 1, 3, 5, 7, 2, 4, 6)
            .reshaped(b, t / st, h / sh, w / sw, cConv * st * sh * sw)

        return main + residual
    }

    private func upsample3d(_ x: MLXArray, prefix: String, stride: (Int, Int, Int),
                            upscaleFactor: Int, residual: Bool, causal: Bool) throws -> MLXArray {
        let (st, sh, sw) = stride
        let (b, t, h, w) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let strideProd = st * sh * sw

        func depthToSpace(_ tensor: MLXArray) -> MLXArray {
            let outC = tensor.dim(4) / strideProd
            var out = tensor.reshaped(b, t, h, w, outC, st, sh, sw)
                .transposed(0, 1, 5, 2, 6, 3, 7, 4)
                .reshaped(b, t * st, h * sh, w * sw, outC)
            if st > 1 {
                out = out[0..., (st - 1) ..< out.dim(1), 0..., 0..., 0...]
            }
            return out
        }

        var y = depthToSpace(try causalConv3d(x, prefix: "\(prefix).conv", causal: causal))
        if residual {
            let resBase = depthToSpace(x)
            let repeats = strideProd / max(1, upscaleFactor)
            let resRepeated = repeats > 1 ? concatenated(Array(repeating: resBase, count: repeats), axis: -1) : resBase
            y = y + resRepeated
        }
        return y
    }
}

// MARK: LTX-Video Distilled Sampler & Start-Frame Conditioning

enum MLXLTXSampler {
    static func sample(
        transformer: MLXLTXTransformer,
        t5Embeddings: MLXArray,
        t5AttentionMask: MLXArray?,
        numFrames: Int,
        height: Int,
        width: Int,
        fps: Double,
        sigmas: [Double],
        seed: Int,
        startFrameLatent: MLXArray? = nil,
        spatialCompression: Int = 32,
        temporalCompression: Int = 8,
        computeDType: DType = .bfloat16,
        showPreview: Bool = false,
        onStep: (_ done: Int, _ total: Int, _ previewPNG: Data?) -> Void
    ) throws -> MLXArray {
        let latentT = max(1, (numFrames - 1) / temporalCompression + 1)
        let latentH = height / spatialCompression
        let latentW = width / spatialCompression
        let latentC = transformer.config.inChannels
        let spatialTokens = latentH * latentW
        let totalTokens = latentT * spatialTokens

        let key = MLXRandom.key(UInt64(bitPattern: Int64(seed)))
        var latents = MLXRandom.normal([1, latentT, latentH, latentW, latentC], dtype: .float32, key: key)

        let conditioningMask: MLXArray?
        let cleanStartTokens: MLXArray?
        if let start = startFrameLatent {
            let startF32 = start.asType(.float32)
            precondition(startF32.dim(1) == 1 && startF32.dim(2) == latentH && startF32.dim(3) == latentW && startF32.dim(4) == latentC,
                         "startFrameLatent shape mismatch")
            if latentT > 1 {
                latents = concatenated([startF32, latents[0..., 1 ..< latentT, 0..., 0..., 0...]], axis: 1)
            } else {
                latents = startF32
            }
            var maskValues = [Float](repeating: 0.0, count: totalTokens)
            for i in 0 ..< spatialTokens { maskValues[i] = 1.0 }
            conditioningMask = MLXArray(maskValues).reshaped(1, totalTokens)
            cleanStartTokens = latents.reshaped(1, totalTokens, latentC)
        } else {
            conditioningMask = nil
            cleanStartTokens = nil
        }

        var schedule = sigmas.map(Float.init)
        if schedule.last ?? 0 > 1e-4 { schedule.append(0.0) }
        let totalSteps = max(1, schedule.count - 1)

        var tokens = latents.reshaped(1, totalTokens, latentC)
        let textEmbed = t5Embeddings.asType(computeDType)

        for step in 0 ..< totalSteps {
            try MLXCancellation.check()
            let sigma = schedule[step]
            let sigmaNext = schedule[step + 1]
            let dt = sigmaNext - sigma

            tokens = try MLXMemorySafety.run(label: "LTX-Video step \(step + 1)/\(totalSteps)") {
                let timesteps: MLXArray
                if let mask = conditioningMask {
                    timesteps = MLXArray.full([1, totalTokens], values: MLXArray(sigma)) * (MLXArray(Float(1.0)) - mask)
                } else {
                    timesteps = MLXArray([sigma]).reshaped(1, 1)
                }

                let velocity = try transformer.forward(
                    hiddenStates: tokens.asType(computeDType),
                    encoderHiddenStates: textEmbed,
                    encoderAttentionMask: t5AttentionMask,
                    timesteps: timesteps,
                    numFrames: latentT,
                    height: latentH,
                    width: latentW,
                    fps: fps,
                    spatialCompression: spatialCompression,
                    temporalCompression: temporalCompression
                ).asType(.float32)

                let updated = tokens + velocity * dt
                let next: MLXArray
                if let mask = conditioningMask, let clean = cleanStartTokens {
                    let m = mask[.ellipsis, .newAxis]
                    next = clean * m + updated * (MLXArray(Float(1.0)) - m)
                } else {
                    next = updated
                }
                eval(next)
                return next
            }
            try MLXMemorySafety.assertFinite(tokens, label: "LTX-Video step \(step + 1)/\(totalSteps)")

            let previewPNG: Data? = showPreview ? midpointLatentPreviewPNG(
                tokens.reshaped(1, latentT, latentH, latentW, latentC), width: width, height: height
            ) : nil
            onStep(step + 1, totalSteps, previewPNG)
        }

        return tokens.reshaped(1, latentT, latentH, latentW, latentC)
    }

    static func midpointLatentPreviewPNG(_ latents: MLXArray, width: Int, height: Int) -> Data? {
        let midT = latents.dim(1) / 2
        let mid = latents[0, midT, 0..., 0..., 0...].asType(.float32)
        let c = mid.dim(2)
        guard c >= 3 else { return nil }
        let third = max(1, c / 3)
        let r = mean(mid[0..., 0..., 0 ..< third], axis: -1, keepDims: true)
        let g = mean(mid[0..., 0..., third ..< min(c, third * 2)], axis: -1, keepDims: true)
        let b = mean(mid[0..., 0..., min(c - 1, third * 2) ..< c], axis: -1, keepDims: true)
        let rgb = concatenated([r, g, b], axis: -1)
        let std = maximum(sqrt(variance(rgb)) * 2.0, MLXArray(Float(1e-3)))
        let norm = clip((rgb - mean(rgb)) / std, min: -1, max: 1)
        eval(norm)
        guard let cg = try? MLXImageCoding.cgImage(from: norm) else { return nil }
        let previewW = min(256, max(64, width))
        let previewH = max(36, previewW * height / max(1, width))
        guard let ctx = CGContext(data: nil, width: previewW, height: previewH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return try? LocalFrames.png(cg)
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: previewW, height: previewH))
        return ctx.makeImage().flatMap { try? LocalFrames.png($0) }
    }
}
