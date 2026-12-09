import CoreGraphics
import Foundation
import ImageIO
import MLX
import MLXFast
import MLXRandom

// MARK: Configuration

struct MLXFluxConfig: Equatable, Sendable {
    var inChannels: Int = 64
    var hiddenSize: Int = 3072
    var numHeads: Int = 24
    var headDim: Int = 128
    var jointAttentionDim: Int = 4096
    var pooledProjectionDim: Int = 768
    var numDoubleBlocks: Int = 19
    var numSingleBlocks: Int = 38
    var axesDimsRope: [Int] = [16, 56, 56]
    var ropeTheta: Float = 10_000
    var mlpRatio: Int = 4
    var guidanceEmbeds: Bool = false

    static let schnellDefault = MLXFluxConfig()

    /// Parses a Diffusers `FluxTransformer2DModel` config JSON (missing fields fall back to FLUX.1 schnell defaults).
    static func load(from url: URL) throws -> MLXFluxConfig {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalModelError("Invalid FLUX transformer config JSON at \(url.lastPathComponent).")
        }
        var cfg = MLXFluxConfig()
        if let v = json["in_channels"] as? Int { cfg.inChannels = v }
        if let v = json["num_attention_heads"] as? Int { cfg.numHeads = v }
        if let v = json["attention_head_dim"] as? Int { cfg.headDim = v }
        if let v = json["hidden_size"] as? Int {
            cfg.hiddenSize = v
        } else if json["num_attention_heads"] != nil || json["attention_head_dim"] != nil {
            cfg.hiddenSize = cfg.numHeads * cfg.headDim
        }
        if let v = json["joint_attention_dim"] as? Int { cfg.jointAttentionDim = v }
        if let v = json["pooled_projection_dim"] as? Int { cfg.pooledProjectionDim = v }
        if let v = json["num_layers"] as? Int { cfg.numDoubleBlocks = v }
        if let v = json["num_single_layers"] as? Int { cfg.numSingleBlocks = v }
        if let v = json["axes_dims_rope"] as? [Int], v.count == 3 { cfg.axesDimsRope = v }
        if let v = json["rope_theta"] as? NSNumber { cfg.ropeTheta = v.floatValue }
        if let v = json["mlp_ratio"] as? Int { cfg.mlpRatio = v }
        if let v = json["guidance_embeds"] as? Bool { cfg.guidanceEmbeds = v }
        return cfg
    }
}

struct MLXFluxVAEConfig: Equatable, Sendable {
    var inChannels: Int = 3
    var outChannels: Int = 3
    var latentChannels: Int = 16
    var blockOutChannels: [Int] = [128, 256, 512, 512]
    var layersPerBlock: Int = 2
    var normNumGroups: Int = 32
    var scalingFactor: Float = 0.3611
    var shiftFactor: Float = 0.1159

    static let `default` = MLXFluxVAEConfig()

    /// Spatial compression factor (`2^(blockOutChannels.count - 1)`, 8 for standard 4-block FLUX VAE).
    var spatialScaleFactor: Int { 1 << max(0, blockOutChannels.count - 1) }

    /// Parses a Diffusers `AutoencoderKL` config JSON (missing fields fall back to FLUX VAE defaults).
    static func load(from url: URL) throws -> MLXFluxVAEConfig {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalModelError("Invalid FLUX VAE config JSON at \(url.lastPathComponent).")
        }
        var cfg = MLXFluxVAEConfig()
        if let v = json["in_channels"] as? Int { cfg.inChannels = v }
        if let v = json["out_channels"] as? Int { cfg.outChannels = v }
        if let v = json["latent_channels"] as? Int { cfg.latentChannels = v }
        if let v = json["block_out_channels"] as? [Int], !v.isEmpty { cfg.blockOutChannels = v }
        if let v = json["layers_per_block"] as? Int { cfg.layersPerBlock = v }
        if let v = json["norm_num_groups"] as? Int { cfg.normNumGroups = v }
        if let v = json["scaling_factor"] as? NSNumber { cfg.scalingFactor = v.floatValue }
        if let v = json["shift_factor"] as? NSNumber { cfg.shiftFactor = v.floatValue }
        return cfg
    }
}

// MARK: FLUX.1 Transformer (DiT)

struct MLXFluxTransformer: @unchecked Sendable {
    let config: MLXFluxConfig
    let weights: MLXWeightStore

    init(weights: MLXWeightStore, config: MLXFluxConfig = .schnellDefault) {
        self.weights = weights
        self.config = config
    }

    /// Packs `[B, H_lat, W_lat, C]` into `[B, (H_lat/2)*(W_lat/2), C*4]` matching Diffusers `(c, ph, pw)` ordering.
    static func packLatents(_ latents: MLXArray) -> MLXArray {
        let (b, h, w, c) = (latents.dim(0), latents.dim(1), latents.dim(2), latents.dim(3))
        let hp = h / 2, wp = w / 2
        return latents.reshaped(b, hp, 2, wp, 2, c)
            .transposed(0, 1, 3, 5, 2, 4)
            .reshaped(b, hp * wp, c * 4)
    }

    /// Unpacks `[B, H_p * W_p, C * 4]` back to `[B, H_p * 2, W_p * 2, C]`.
    static func unpackLatents(_ packed: MLXArray, latentHeight: Int, latentWidth: Int) -> MLXArray {
        let b = packed.dim(0)
        let hp = latentHeight / 2, wp = latentWidth / 2
        let c = packed.dim(2) / 4
        return packed.reshaped(b, hp, wp, c, 2, 2)
            .transposed(0, 1, 4, 2, 5, 3)
            .reshaped(b, latentHeight, latentWidth, c)
    }

    /// Builds 3-axis position IDs `[L_txt + H_p * W_p, 3]` for FLUX RoPE.
    static func positionIDs(textLength: Int, patchHeight: Int, patchWidth: Int) -> MLXArray {
        let txt = MLXArray.zeros([textLength, 3], type: Float.self)
        var img = [Float](repeating: 0, count: patchHeight * patchWidth * 3)
        for y in 0 ..< patchHeight {
            for x in 0 ..< patchWidth {
                let idx = (y * patchWidth + x) * 3
                img[idx + 1] = Float(y)
                img[idx + 2] = Float(x)
            }
        }
        return concatenated([txt, MLXArray(img, [patchHeight * patchWidth, 3])], axis: 0)
    }

    /// Computes interleaved `(cos, sin)` tables `[1, 1, S, headDim]` for 3D FLUX RoPE.
    static func rotaryEmbeddings(ids: MLXArray, axesDims: [Int], theta: Float = 10_000) -> (cos: MLXArray, sin: MLXArray) {
        var cosParts: [MLXArray] = []
        var sinParts: [MLXArray] = []
        for (axis, dim) in axesDims.enumerated() {
            let half = dim / 2
            let positions = ids[0..., axis].asType(.float32) // [S]
            let exponents = MLXArray(0 ..< Int32(half)).asType(.float32) * (2.0 / Float(dim))
            let freqs = 1.0 / pow(MLXArray(theta), exponents) // [half]
            let angles = positions[0..., .newAxis] * freqs[.newAxis, 0...] // [S, half]
            cosParts.append(repeated(cos(angles), count: 2, axis: -1))
            sinParts.append(repeated(sin(angles), count: 2, axis: -1))
        }
        let cosFull = concatenated(cosParts, axis: -1)[.newAxis, .newAxis, 0..., 0...]
        let sinFull = concatenated(sinParts, axis: -1)[.newAxis, .newAxis, 0..., 0...]
        return (cosFull, sinFull)
    }

    /// Applies pairwise 2D rotation (`[-x1, x0, -x3, x2, ...]`) matching Diffusers `apply_rotary_emb`.
    static func applyRoPE(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let xf = x.asType(.float32)
        let shape = xf.shape
        let pairs = xf.reshaped(Array(shape.dropLast()) + [shape.last! / 2, 2])
        let xEven = pairs[.ellipsis, 0]
        let xOdd = pairs[.ellipsis, 1]
        let rotated = stacked([-xOdd, xEven], axis: -1).reshaped(shape)
        let out = xf * cos + rotated * sin
        return x.dtype == .float32 ? out : out.asType(x.dtype)
    }

    /// Forward pass of FLUX.1 DiT.
    /// - `packedLatents`: `[B, H_p * W_p, inChannels]`
    /// - `encoderHiddenStates`: T5 hidden states `[B, L_txt, jointAttentionDim]`
    /// - `pooledProjections`: CLIP pooled embedding `[B, pooledProjectionDim]`
    /// - `timestep`: sigma in `[0, 1]` (multiplied by 1000 internally to match Diffusers `FluxTransformer2DModel`)
    func forward(
        packedLatents: MLXArray,
        encoderHiddenStates: MLXArray,
        pooledProjections: MLXArray,
        timestep: Float,
        patchHeight: Int,
        patchWidth: Int
    ) throws -> MLXArray {
        let w = weights
        let batch = packedLatents.dim(0)
        let txtLen = encoderHiddenStates.dim(1)
        let dtype = w.computeDType

        var hidden = try w.linear(packedLatents.asType(dtype), "x_embedder")
        var context = try w.linear(encoderHiddenStates.asType(dtype), "context_embedder")

        // Combined timestep + pooled CLIP embedding.
        let tSin = MLXOps.sinusoidalTimestepEmbedding(MLXArray([timestep * 1000.0]), dim: 256).asType(dtype)
        let tEmb = try w.linear(MLXOps.silu(try w.linear(tSin, "time_text_embed.timestep_embedder.linear_1")),
                                "time_text_embed.timestep_embedder.linear_2")
        let pEmb = try w.linear(MLXOps.silu(try w.linear(pooledProjections.asType(dtype), "time_text_embed.text_embedder.linear_1")),
                                "time_text_embed.text_embedder.linear_2")
        let temb = tEmb + pEmb // [B, D]
        let siluTemb = MLXOps.silu(temb)

        // 3D RoPE shared by all double and single blocks.
        let ids = Self.positionIDs(textLength: txtLen, patchHeight: patchHeight, patchWidth: patchWidth)
        let (ropeCos, ropeSin) = Self.rotaryEmbeddings(ids: ids, axesDims: config.axesDimsRope, theta: config.ropeTheta)

        let heads = config.numHeads
        let headDim = config.headDim
        let scale = 1.0 / Float(headDim).squareRoot()

        // Dual-stream transformer blocks.
        for index in 0 ..< config.numDoubleBlocks {
            try MLXCancellation.check()
            let prefix = "transformer_blocks.\(index)"
            let imgMod = (try w.linear(siluTemb, prefix + ".norm1.linear")).split(parts: 6, axis: -1)
            let ctxMod = (try w.linear(siluTemb, prefix + ".norm1_context.linear")).split(parts: 6, axis: -1)

            let normHidden = MLXOps.layerNorm(hidden, eps: 1e-6) * (1 + imgMod[1][0..., .newAxis, 0...]) + imgMod[0][0..., .newAxis, 0...]
            let normContext = MLXOps.layerNorm(context, eps: 1e-6) * (1 + ctxMod[1][0..., .newAxis, 0...]) + ctxMod[0][0..., .newAxis, 0...]

            var qImg = try w.linear(normHidden, prefix + ".attn.to_q").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            var kImg = try w.linear(normHidden, prefix + ".attn.to_k").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            let vImg = try w.linear(normHidden, prefix + ".attn.to_v").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            qImg = MLXOps.rmsNorm(qImg, weight: try w.tensor(prefix + ".attn.norm_q.weight"), eps: 1e-6)
            kImg = MLXOps.rmsNorm(kImg, weight: try w.tensor(prefix + ".attn.norm_k.weight"), eps: 1e-6)

            var qCtx = try w.linear(normContext, prefix + ".attn.add_q_proj").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            var kCtx = try w.linear(normContext, prefix + ".attn.add_k_proj").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            let vCtx = try w.linear(normContext, prefix + ".attn.add_v_proj").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            qCtx = MLXOps.rmsNorm(qCtx, weight: try w.tensor(prefix + ".attn.norm_added_q.weight"), eps: 1e-6)
            kCtx = MLXOps.rmsNorm(kCtx, weight: try w.tensor(prefix + ".attn.norm_added_k.weight"), eps: 1e-6)

            let q = Self.applyRoPE(concatenated([qCtx, qImg], axis: 2), cos: ropeCos, sin: ropeSin)
            let k = Self.applyRoPE(concatenated([kCtx, kImg], axis: 2), cos: ropeCos, sin: ropeSin)
            let v = concatenated([vCtx, vImg], axis: 2)

            let attn = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: nil)
                .transposed(0, 2, 1, 3).reshaped(batch, -1, config.hiddenSize)

            let ctxAttn = attn[0..., 0 ..< txtLen, 0...]
            let imgAttn = attn[0..., txtLen..., 0...]

            hidden = hidden + imgMod[2][0..., .newAxis, 0...] * (try w.linear(imgAttn, prefix + ".attn.to_out.0"))
            context = context + ctxMod[2][0..., .newAxis, 0...] * (try w.linear(ctxAttn, prefix + ".attn.to_add_out"))

            let ffImgIn = MLXOps.layerNorm(hidden, eps: 1e-6) * (1 + imgMod[4][0..., .newAxis, 0...]) + imgMod[3][0..., .newAxis, 0...]
            let ffImgMid = MLXOps.geluApprox(try w.linear(ffImgIn, anyOf: [prefix + ".ff.linear1", prefix + ".ff.net.0.proj"]))
            let ffImgOut = try w.linear(ffImgMid, anyOf: [prefix + ".ff.linear2", prefix + ".ff.net.2"])
            hidden = hidden + imgMod[5][0..., .newAxis, 0...] * ffImgOut

            let ffCtxIn = MLXOps.layerNorm(context, eps: 1e-6) * (1 + ctxMod[4][0..., .newAxis, 0...]) + ctxMod[3][0..., .newAxis, 0...]
            let ffCtxMid = MLXOps.geluApprox(try w.linear(ffCtxIn, anyOf: [prefix + ".ff_context.linear1", prefix + ".ff_context.net.0.proj"]))
            let ffCtxOut = try w.linear(ffCtxMid, anyOf: [prefix + ".ff_context.linear2", prefix + ".ff_context.net.2"])
            context = context + ctxMod[5][0..., .newAxis, 0...] * ffCtxOut
        }

        // Single-stream transformer blocks over concatenated [context, hidden].
        var combined = concatenated([context, hidden], axis: 1)
        for index in 0 ..< config.numSingleBlocks {
            try MLXCancellation.check()
            let prefix = "single_transformer_blocks.\(index)"
            let mod = (try w.linear(siluTemb, prefix + ".norm.linear")).split(parts: 3, axis: -1)
            let normed = MLXOps.layerNorm(combined, eps: 1e-6) * (1 + mod[1][0..., .newAxis, 0...]) + mod[0][0..., .newAxis, 0...]

            let mlpHidden = MLXOps.geluApprox(try w.linear(normed, prefix + ".proj_mlp"))
            var q = try w.linear(normed, prefix + ".attn.to_q").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            var k = try w.linear(normed, prefix + ".attn.to_k").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            let v = try w.linear(normed, prefix + ".attn.to_v").reshaped(batch, -1, heads, headDim).transposed(0, 2, 1, 3)
            q = Self.applyRoPE(MLXOps.rmsNorm(q, weight: try w.tensor(prefix + ".attn.norm_q.weight"), eps: 1e-6), cos: ropeCos, sin: ropeSin)
            k = Self.applyRoPE(MLXOps.rmsNorm(k, weight: try w.tensor(prefix + ".attn.norm_k.weight"), eps: 1e-6), cos: ropeCos, sin: ropeSin)

            let attn = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: nil)
                .transposed(0, 2, 1, 3).reshaped(batch, -1, config.hiddenSize)

            let out = try w.linear(concatenated([attn, mlpHidden], axis: -1), prefix + ".proj_out")
            combined = combined + mod[2][0..., .newAxis, 0...] * out
        }

        // AdaLayerNormContinuous: scale is chunk 0, shift is chunk 1.
        let imageTokens = combined[0..., txtLen..., 0...]
        let finalMod = (try w.linear(siluTemb, "norm_out.linear")).split(parts: 2, axis: -1)
        let finalNorm = MLXOps.layerNorm(imageTokens, eps: 1e-6) * (1 + finalMod[0][0..., .newAxis, 0...]) + finalMod[1][0..., .newAxis, 0...]
        return try w.linear(finalNorm, "proj_out")
    }
}

// MARK: FLUX AutoencoderKL VAE

struct MLXFluxVAE: @unchecked Sendable {
    let config: MLXFluxVAEConfig
    let weights: MLXWeightStore

    init(weights: MLXWeightStore, config: MLXFluxVAEConfig = .default) {
        self.weights = weights
        self.config = config
    }

    private func resnet(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let w = weights
        var h = MLXOps.groupNorm(x, weight: try w.tensor(name + ".norm1.weight"),
                                 bias: try w.tensor(name + ".norm1.bias"), groups: config.normNumGroups, eps: 1e-6)
        h = try w.conv2d(MLXOps.silu(h), name + ".conv1", stride: 1, padding: 1)
        h = MLXOps.groupNorm(h, weight: try w.tensor(name + ".norm2.weight"),
                             bias: try w.tensor(name + ".norm2.bias"), groups: config.normNumGroups, eps: 1e-6)
        h = try w.conv2d(MLXOps.silu(h), name + ".conv2", stride: 1, padding: 1)
        let shortcut = w.has(name + ".conv_shortcut.weight") ? try w.conv2d(x, name + ".conv_shortcut", stride: 1, padding: 0) : x
        return shortcut + h
    }

    private func midAttention(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let w = weights
        let (b, h, width, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let normed = MLXOps.groupNorm(x, weight: try w.tensor(name + ".group_norm.weight"),
                                      bias: try w.tensor(name + ".group_norm.bias"), groups: config.normNumGroups, eps: 1e-6)
            .reshaped(b, h * width, c)
        let q = try w.linear(normed, anyOf: [name + ".to_q", name + ".query"]).reshaped(b, h * width, 1, c).transposed(0, 2, 1, 3)
        let k = try w.linear(normed, anyOf: [name + ".to_k", name + ".key"]).reshaped(b, h * width, 1, c).transposed(0, 2, 1, 3)
        let v = try w.linear(normed, anyOf: [name + ".to_v", name + ".value"]).reshaped(b, h * width, 1, c).transposed(0, 2, 1, 3)
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: 1.0 / Float(c).squareRoot(), mask: nil)
            .transposed(0, 2, 1, 3).reshaped(b, h * width, c)
        let projected = try w.linear(out, anyOf: [name + ".to_out.0", name + ".proj_attn"]).reshaped(b, h, width, c)
        return x + projected
    }

    /// Encodes pixels in `[-1, 1]` `[B, H, W, 3]` to scaled FLUX latents `[B, H/scale, W/scale, C]`.
    func encode(_ pixels: MLXArray) throws -> MLXArray {
        let w = weights
        let numBlocks = config.blockOutChannels.count
        var x = try w.conv2d(pixels.asType(w.computeDType), anyOf: ["encoder.conv_in.conv2d", "encoder.conv_in"], stride: 1, padding: 1)
        for block in 0 ..< numBlocks {
            for layer in 0 ..< config.layersPerBlock {
                x = try resnet(x, "encoder.down_blocks.\(block).resnets.\(layer)")
            }
            if block < numBlocks - 1 {
                x = padded(x, widths: [0, [0, 1], [0, 1], 0])
                x = try w.conv2d(x, "encoder.down_blocks.\(block).downsamplers.0.conv", stride: 2, padding: 0)
            }
        }
        x = try resnet(x, "encoder.mid_block.resnets.0")
        x = try midAttention(x, "encoder.mid_block.attentions.0")
        x = try resnet(x, "encoder.mid_block.resnets.1")
        let normW = try w.first(["encoder.conv_norm_out.norm.weight", "encoder.conv_norm_out.weight"])
        let normB = try w.first(["encoder.conv_norm_out.norm.bias", "encoder.conv_norm_out.bias"])
        x = MLXOps.silu(MLXOps.groupNorm(x, weight: normW, bias: normB, groups: config.normNumGroups, eps: 1e-6))
        x = try w.conv2d(x, anyOf: ["encoder.conv_out.conv2d", "encoder.conv_out"], stride: 1, padding: 1)
        let mean = x[0..., 0..., 0..., 0 ..< config.latentChannels]
        return (mean.asType(.float32) - config.shiftFactor) * config.scalingFactor
    }

    /// Decodes scaled FLUX latents `[B, H_lat, W_lat, C]` to pixels in `[0, 1]` `[B, H_lat*scale, W_lat*scale, 3]`.
    func decode(_ latents: MLXArray, tiled: Bool = false, tileLatentSize: Int = 64, tileOverlap: Int = 8) throws -> MLXArray {
        let h = latents.dim(1), width = latents.dim(2)
        if tiled && (h > tileLatentSize || width > tileLatentSize) {
            return try decodeTiled(latents, tileSize: tileLatentSize, overlap: tileOverlap)
        }
        return try decodeSingle(latents)
    }

    private func decodeSingle(_ latents: MLXArray) throws -> MLXArray {
        let w = weights
        let numBlocks = config.blockOutChannels.count
        let unscaled = (latents.asType(.float32) / config.scalingFactor + config.shiftFactor).asType(w.computeDType)
        var x = try w.conv2d(unscaled, anyOf: ["decoder.conv_in.conv2d", "decoder.conv_in"], stride: 1, padding: 1)
        x = try resnet(x, "decoder.mid_block.resnets.0")
        x = try midAttention(x, "decoder.mid_block.attentions.0")
        x = try resnet(x, "decoder.mid_block.resnets.1")
        for block in 0 ..< numBlocks {
            for layer in 0 ..< (config.layersPerBlock + 1) {
                x = try resnet(x, "decoder.up_blocks.\(block).resnets.\(layer)")
            }
            if block < numBlocks - 1 {
                x = repeated(repeated(x, count: 2, axis: 1), count: 2, axis: 2)
                x = try w.conv2d(x, "decoder.up_blocks.\(block).upsamplers.0.conv", stride: 1, padding: 1)
            }
        }
        let normW = try w.first(["decoder.conv_norm_out.norm.weight", "decoder.conv_norm_out.weight"])
        let normB = try w.first(["decoder.conv_norm_out.norm.bias", "decoder.conv_norm_out.bias"])
        x = MLXOps.silu(MLXOps.groupNorm(x, weight: normW, bias: normB, groups: config.normNumGroups, eps: 1e-6))
        x = try w.conv2d(x, anyOf: ["decoder.conv_out.conv2d", "decoder.conv_out"], stride: 1, padding: 1)
        return clip(x.asType(.float32) * 0.5 + 0.5, min: 0, max: 1)
    }

    /// Spatial tiled VAE decode with linear feather blending across overlaps and per-tile cancellation.
    private func decodeTiled(_ latents: MLXArray, tileSize: Int, overlap: Int) throws -> MLXArray {
        let scale = config.spatialScaleFactor
        let b = latents.dim(0), h = latents.dim(1), w = latents.dim(2)
        let outH = h * scale, outW = w * scale
        let step = max(1, tileSize - overlap)

        var accum = [Float](repeating: 0, count: b * outH * outW * config.outChannels)
        var weightAccum = [Float](repeating: 0, count: outH * outW)

        func tileOrigins(total: Int) -> [Int] {
            if total <= tileSize { return [0] }
            var origins: [Int] = []
            var pos = 0
            while pos + tileSize < total {
                origins.append(pos)
                pos += step
            }
            origins.append(max(0, total - tileSize))
            return origins
        }

        let ys = tileOrigins(total: h)
        let xs = tileOrigins(total: w)
        let feather = overlap * scale

        for y0 in ys {
            let y1 = min(h, y0 + tileSize)
            for x0 in xs {
                try MLXCancellation.check()
                let x1 = min(w, x0 + tileSize)
                let tile = try decodeSingle(latents[0..., y0 ..< y1, x0 ..< x1, 0...]).asType(.float32)
                eval(tile)
                let th = tile.dim(1), tw = tile.dim(2)
                let values = tile.asArray(Float.self)

                let oy = y0 * scale, ox = x0 * scale
                let hasTop = y0 > 0, hasBottom = y1 < h, hasLeft = x0 > 0, hasRight = x1 < w

                for ty in 0 ..< th {
                    var wy: Float = 1.0
                    if hasTop && ty < feather { wy = min(wy, Float(ty + 1) / Float(feather + 1)) }
                    if hasBottom && (th - 1 - ty) < feather { wy = min(wy, Float(th - ty) / Float(feather + 1)) }
                    for tx in 0 ..< tw {
                        var wx: Float = 1.0
                        if hasLeft && tx < feather { wx = min(wx, Float(tx + 1) / Float(feather + 1)) }
                        if hasRight && (tw - 1 - tx) < feather { wx = min(wx, Float(tw - tx) / Float(feather + 1)) }
                        let weight = wy * wx
                        let gy = oy + ty, gx = ox + tx
                        weightAccum[gy * outW + gx] += weight
                        for batchIdx in 0 ..< b {
                            for ch in 0 ..< config.outChannels {
                                let src = ((batchIdx * th + ty) * tw + tx) * config.outChannels + ch
                                let dst = ((batchIdx * outH + gy) * outW + gx) * config.outChannels + ch
                                accum[dst] += values[src] * weight
                            }
                        }
                    }
                }
            }
        }

        for gy in 0 ..< outH {
            for gx in 0 ..< outW {
                let inv = 1.0 / max(1e-6, weightAccum[gy * outW + gx])
                for batchIdx in 0 ..< b {
                    let base = ((batchIdx * outH + gy) * outW + gx) * config.outChannels
                    for ch in 0 ..< config.outChannels {
                        accum[base + ch] = min(1, max(0, accum[base + ch] * inv))
                    }
                }
            }
        }
        return MLXArray(accum, [b, outH, outW, config.outChannels])
    }
}

// MARK: FLUX.1 Rectified-Flow Sampler & Image Helpers

enum MLXFluxSampler {
    /// Linearly spaced rectified-flow sigma schedule from `startSigma` down to `0.0`.
    static func sigmas(steps: Int, startSigma: Float = 1.0) -> [Float] {
        let count = max(1, steps)
        let s0 = min(1.0, max(0.05, startSigma))
        return (0 ... count).map { i in s0 * Float(count - i) / Float(count) }
    }

    /// Exact rectified-flow noise mixing for reference-guided generation and frame refinement:
    /// `z_t = (1 - sigmaStart) * z0 + sigmaStart * noise`.
    static func mixRectifiedFlow(cleanLatents z0: MLXArray, noise: MLXArray, sigmaStart: Float) -> MLXArray {
        let s = min(1.0, max(0.0, sigmaStart))
        return z0.asType(.float32) * (1.0 - s) + noise.asType(.float32) * s
    }

    /// Runs the guidance-free FLUX.1 `schnell` Euler sampler on packed latents.
    static func sample(
        transformer: MLXFluxTransformer,
        t5Embeddings: MLXArray,
        clipPooled: MLXArray,
        latentHeight: Int,
        latentWidth: Int,
        steps: Int,
        seed: Int,
        cleanLatents: MLXArray? = nil,
        strength: Float = 1.0,
        progress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) throws -> MLXArray {
        let patchHeight = latentHeight / 2
        let patchWidth = latentWidth / 2
        let key = MLXRandom.key(UInt64(bitPattern: Int64(seed)))
        let noise = MLXRandom.normal([1, latentHeight, latentWidth, transformer.config.inChannels / 4], key: key).asType(.float32)

        let startSigma: Float = cleanLatents == nil ? 1.0 : min(1.0, max(0.05, strength))
        let schedule = sigmas(steps: steps, startSigma: startSigma)
        let initialLatents: MLXArray
        if let cleanLatents {
            initialLatents = mixRectifiedFlow(cleanLatents: cleanLatents, noise: noise, sigmaStart: startSigma)
        } else {
            initialLatents = noise
        }

        var packed = MLXFluxTransformer.packLatents(initialLatents)
        eval(packed)

        let total = schedule.count - 1
        for step in 0 ..< total {
            try MLXCancellation.check()
            let sigma = schedule[step]
            let sigmaNext = schedule[step + 1]
            let dt = sigmaNext - sigma
            let velocity = try MLXMemorySafety.run(label: "FLUX step \(step + 1)/\(total)") {
                let v = try transformer.forward(
                    packedLatents: packed,
                    encoderHiddenStates: t5Embeddings,
                    pooledProjections: clipPooled,
                    timestep: sigma,
                    patchHeight: patchHeight,
                    patchWidth: patchWidth
                )
                let next = packed.asType(.float32) + v.asType(.float32) * dt
                eval(next)
                return next
            }
            try MLXMemorySafety.assertFinite(velocity, label: "FLUX step \(step + 1)/\(total)")
            packed = velocity
            progress(step + 1, total)
        }

        return MLXFluxTransformer.unpackLatents(packed, latentHeight: latentHeight, latentWidth: latentWidth)
    }

    /// Converts fitted PNG bytes into `[-1, 1]` float32 `[1, H, W, 3]` MLXArray.
    static func imageToTensor(_ data: Data, width: Int, height: Int) throws -> MLXArray {
        let fitted = try LocalFrames.fitted(data, width: width, height: height)
        guard let source = CGImageSourceCreateWithData(fitted as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw LocalModelError("Could not decode reference image for Apple MLX.")
        }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw LocalModelError("Could not rasterize reference image for Apple MLX.") }
        var rgb = [Float](repeating: 0, count: width * height * 3)
        for i in 0 ..< (width * height) {
            rgb[i * 3 + 0] = Float(rgba[i * 4 + 0]) / 127.5 - 1.0
            rgb[i * 3 + 1] = Float(rgba[i * 4 + 1]) / 127.5 - 1.0
            rgb[i * 3 + 2] = Float(rgba[i * 4 + 2]) / 127.5 - 1.0
        }
        return MLXArray(rgb, [1, height, width, 3])
    }

    /// Converts decoded `[1, H, W, 3]` float pixels in `[0, 1]` to PNG data.
    static func tensorToPNG(_ pixels: MLXArray) throws -> Data {
        let h = pixels.dim(1), w = pixels.dim(2)
        let u8 = (clip(pixels[0].asType(.float32), min: 0, max: 1) * 255.0).round().asType(.uint8)
        eval(u8)
        let rgb = u8.asArray(UInt8.self)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0 ..< (w * h) {
            rgba[i * 4 + 0] = rgb[i * 3 + 0]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cgImage = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            throw LocalModelError("Could not create CGImage from Apple MLX output.")
        }
        return try LocalFrames.png(cgImage)
    }
}
