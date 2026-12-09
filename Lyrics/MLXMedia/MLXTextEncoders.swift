import Foundation
import MLX
import MLXFast

// MARK: CLIP-L Text Encoder

struct MLXCLIPConfig: Equatable, Sendable {
    var vocabSize: Int = 49408
    var hiddenSize: Int = 768
    var intermediateSize: Int = 3072
    var numLayers: Int = 12
    var numHeads: Int = 12
    var maxPositionEmbeddings: Int = 77
    var layerNormEps: Float = 1e-5

    static let fluxDefault = MLXCLIPConfig()

    /// Parses a Hugging Face / Diffusers `CLIPTextConfig` JSON (missing fields fall back to CLIP-L defaults).
    static func load(from url: URL) throws -> MLXCLIPConfig {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalModelError("Invalid CLIP config JSON at \(url.lastPathComponent).")
        }
        let dict = (json["text_config"] as? [String: Any]) ?? json
        var cfg = MLXCLIPConfig()
        if let v = dict["vocab_size"] as? Int { cfg.vocabSize = v }
        if let v = dict["hidden_size"] as? Int { cfg.hiddenSize = v }
        if let v = dict["intermediate_size"] as? Int { cfg.intermediateSize = v }
        if let v = dict["num_hidden_layers"] as? Int { cfg.numLayers = v }
        if let v = dict["num_attention_heads"] as? Int { cfg.numHeads = v }
        if let v = dict["max_position_embeddings"] as? Int { cfg.maxPositionEmbeddings = v }
        if let v = dict["layer_norm_eps"] as? NSNumber { cfg.layerNormEps = v.floatValue }
        return cfg
    }
}

/// Pure-Swift Apple MLX CLIP-L text encoder (supports both pre-quantized 4-bit/8-bit and floating-point weights).
struct MLXCLIPTextEncoder: @unchecked Sendable {
    let config: MLXCLIPConfig
    let weights: MLXWeightStore

    init(weights: MLXWeightStore, config: MLXCLIPConfig = .fluxDefault) {
        self.weights = weights
        self.config = config
    }

    /// Runs CLIP-L on token IDs `[B, L]` (Int32). Returns `(lastHiddenState [B, L, D], pooledOutput [B, D])`.
    /// `eosIndices` gives the index of the EOS token per batch element (defaults to `argmax(inputIDs, axis: -1)`).
    func forward(inputIDs: MLXArray, eosIndices: [Int]? = nil) throws -> (hiddenStates: MLXArray, pooled: MLXArray) {
        let w = weights
        let batch = inputIDs.dim(0)
        let seqLen = inputIDs.dim(1)
        let headDim = config.hiddenSize / config.numHeads
        let scale = 1.0 / Float(headDim).squareRoot()

        let positions = MLXArray(0 ..< Int32(seqLen))[.newAxis, 0...]
        let tokEmb = try w.embedding(inputIDs, "text_model.embeddings.token_embedding")
        let posEmb = try w.embedding(positions, "text_model.embeddings.position_embedding")
        var x = tokEmb + posEmb

        // Causal additive mask [1, 1, L, L]: 0 on and below diagonal, -inf above.
        let idx = MLXArray(0 ..< Int32(seqLen))
        let upper = idx[.newAxis, 0...] .> idx[0..., .newAxis]
        let causalMask = MLX.where(upper, MLXArray(-Float.infinity), MLXArray(Float(0))).asType(x.dtype)[.newAxis, .newAxis, 0..., 0...]

        for layer in 0 ..< config.numLayers {
            try MLXCancellation.check()
            let prefix = "text_model.encoder.layers.\(layer)"
            let ln1 = MLXOps.layerNorm(
                x,
                weight: try w.tensor(prefix + ".layer_norm1.weight"),
                bias: try w.tensor(prefix + ".layer_norm1.bias"),
                eps: config.layerNormEps
            )
            let q = try w.linear(ln1, prefix + ".self_attn.q_proj")
                .reshaped(batch, seqLen, config.numHeads, headDim).transposed(0, 2, 1, 3)
            let k = try w.linear(ln1, prefix + ".self_attn.k_proj")
                .reshaped(batch, seqLen, config.numHeads, headDim).transposed(0, 2, 1, 3)
            let v = try w.linear(ln1, prefix + ".self_attn.v_proj")
                .reshaped(batch, seqLen, config.numHeads, headDim).transposed(0, 2, 1, 3)

            let attn = MLXFast.scaledDotProductAttention(
                queries: q, keys: k, values: v, scale: scale, mask: .array(causalMask)
            ).transposed(0, 2, 1, 3).reshaped(batch, seqLen, config.hiddenSize)
            x = x + (try w.linear(attn, prefix + ".self_attn.out_proj"))

            let ln2 = MLXOps.layerNorm(
                x,
                weight: try w.tensor(prefix + ".layer_norm2.weight"),
                bias: try w.tensor(prefix + ".layer_norm2.bias"),
                eps: config.layerNormEps
            )
            let mlp = try w.linear(MLXOps.quickGelu(try w.linear(ln2, prefix + ".mlp.fc1")), prefix + ".mlp.fc2")
            x = x + mlp
        }

        x = MLXOps.layerNorm(
            x,
            weight: try w.tensor("text_model.final_layer_norm.weight"),
            bias: try w.tensor("text_model.final_layer_norm.bias"),
            eps: config.layerNormEps
        )

        let pooled: MLXArray
        if let eosIndices {
            let rows = (0 ..< batch).map { b in x[b, eosIndices[b], 0...] }
            pooled = stacked(rows, axis: 0)
        } else {
            let eosPos = argMax(inputIDs, axis: -1)
            let batchIdx = MLXArray(0 ..< Int32(batch))
            pooled = x[batchIdx, eosPos]
        }
        return (x, pooled)
    }
}

// MARK: T5-v1.1-XXL Text Encoder

struct MLXT5Config: Equatable, Sendable {
    var vocabSize: Int = 32128
    var dModel: Int = 4096
    var dKV: Int = 64
    var dFF: Int = 10240
    var numLayers: Int = 24
    var numHeads: Int = 64
    var relativeAttentionNumBuckets: Int = 32
    var relativeAttentionMaxDistance: Int = 128
    var layerNormEps: Float = 1e-6

    static let xxlDefault = MLXT5Config()

    /// Parses a Hugging Face `T5Config` JSON (missing fields fall back to T5-v1.1-XXL defaults).
    static func load(from url: URL) throws -> MLXT5Config {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalModelError("Invalid T5 config JSON at \(url.lastPathComponent).")
        }
        var cfg = MLXT5Config()
        if let v = json["vocab_size"] as? Int { cfg.vocabSize = v }
        if let v = json["d_model"] as? Int { cfg.dModel = v }
        if let v = json["d_kv"] as? Int { cfg.dKV = v }
        if let v = json["d_ff"] as? Int { cfg.dFF = v }
        if let v = json["num_layers"] as? Int { cfg.numLayers = v }
        if let v = json["num_heads"] as? Int { cfg.numHeads = v }
        if let v = json["relative_attention_num_buckets"] as? Int { cfg.relativeAttentionNumBuckets = v }
        if let v = json["relative_attention_max_distance"] as? Int { cfg.relativeAttentionMaxDistance = v }
        if let v = json["layer_norm_epsilon"] as? NSNumber { cfg.layerNormEps = v.floatValue }
        return cfg
    }
}

/// Pure-Swift Apple MLX T5-v1.1-XXL encoder (shared by FLUX.1 and LTX-Video).
/// Reads both `mflux` (`t5_blocks.N.*`) and Hugging Face (`encoder.block.N.layer.*`) weight naming layouts.
struct MLXT5Encoder: @unchecked Sendable {
    let config: MLXT5Config
    let weights: MLXWeightStore

    init(weights: MLXWeightStore, config: MLXT5Config = .xxlDefault) {
        self.weights = weights
        self.config = config
    }

    /// Computes T5 bidirectional relative position buckets `[queryLen, keyLen]` (Int32).
    static func relativePositionBuckets(queryLength: Int, keyLength: Int,
                                        numBuckets: Int = 32, maxDistance: Int = 128) -> MLXArray {
        let half = numBuckets / 2
        let maxExact = half / 2
        let logRatio = log(Float(maxDistance) / Float(maxExact))
        var buckets = [Int32](repeating: 0, count: queryLength * keyLength)
        for q in 0 ..< queryLength {
            for k in 0 ..< keyLength {
                let rel = k - q
                var bucket = rel > 0 ? half : 0
                let n = abs(rel)
                if n < maxExact {
                    bucket += n
                } else {
                    let scaled = Float(maxExact) + (log(Float(n) / Float(maxExact)) / logRatio) * Float(half - maxExact)
                    bucket += min(Int(scaled), half - 1)
                }
                buckets[q * keyLength + k] = Int32(bucket)
            }
        }
        return MLXArray(buckets, [queryLength, keyLength])
    }

    /// Runs T5 encoder on token IDs `[B, L]` (Int32) with optional attention mask `[B, L]` (1 = attend, 0 = pad).
    func forward(inputIDs: MLXArray, attentionMask: MLXArray? = nil) throws -> MLXArray {
        let w = weights
        let batch = inputIDs.dim(0)
        let seqLen = inputIDs.dim(1)
        let innerDim = config.numHeads * config.dKV

        var x = try w.embedding(inputIDs, "shared")

        // Relative position bias computed once from block 0 and reused for all layers.
        let relBuckets = Self.relativePositionBuckets(
            queryLength: seqLen,
            keyLength: seqLen,
            numBuckets: config.relativeAttentionNumBuckets,
            maxDistance: config.relativeAttentionMaxDistance
        )
        let relBiasKey = try w.resolvePrefix([
            "t5_blocks.0.attention.SelfAttention.relative_attention_bias",
            "encoder.block.0.layer.0.SelfAttention.relative_attention_bias",
        ])
        // [L, L, numHeads] -> [1, numHeads, L, L]
        var positionBias = try w.embedding(relBuckets, relBiasKey)
            .transposed(2, 0, 1)[.newAxis, 0..., 0..., 0...].asType(x.dtype)

        if let attentionMask {
            let additive = (1.0 - attentionMask.asType(.float32)) * Float(-1e9)
            positionBias = positionBias + additive[0..., .newAxis, .newAxis, 0...].asType(x.dtype)
        }

        let isMflux = w.has("t5_blocks.0.attention.layer_norm.weight")

        for layer in 0 ..< config.numLayers {
            try MLXCancellation.check()
            let attnNormKey = isMflux
                ? "t5_blocks.\(layer).attention.layer_norm.weight"
                : "encoder.block.\(layer).layer.0.layer_norm.weight"
            let saPrefix = isMflux
                ? "t5_blocks.\(layer).attention.SelfAttention"
                : "encoder.block.\(layer).layer.0.SelfAttention"
            let ffNormKey = isMflux
                ? "t5_blocks.\(layer).ff.layer_norm.weight"
                : "encoder.block.\(layer).layer.1.layer_norm.weight"
            let ffPrefix = isMflux
                ? "t5_blocks.\(layer).ff.DenseReluDense"
                : "encoder.block.\(layer).layer.1.DenseReluDense"

            // Self-attention (note: T5 uses scale = 1.0, NOT 1/sqrt(dKV)).
            let normed = MLXOps.rmsNorm(x, weight: try w.tensor(attnNormKey), eps: config.layerNormEps)
            let q = try w.linear(normed, saPrefix + ".q")
                .reshaped(batch, seqLen, config.numHeads, config.dKV).transposed(0, 2, 1, 3)
            let k = try w.linear(normed, saPrefix + ".k")
                .reshaped(batch, seqLen, config.numHeads, config.dKV).transposed(0, 2, 1, 3)
            let v = try w.linear(normed, saPrefix + ".v")
                .reshaped(batch, seqLen, config.numHeads, config.dKV).transposed(0, 2, 1, 3)

            let attn = MLXFast.scaledDotProductAttention(
                queries: q, keys: k, values: v, scale: 1.0, mask: .array(positionBias)
            ).transposed(0, 2, 1, 3).reshaped(batch, seqLen, innerDim)
            x = x + (try w.linear(attn, saPrefix + ".o"))

            // Gated GEGLU feed-forward network.
            let ffNormed = MLXOps.rmsNorm(x, weight: try w.tensor(ffNormKey), eps: config.layerNormEps)
            let gate = MLXOps.geluApprox(try w.linear(ffNormed, ffPrefix + ".wi_0"))
            let linearProj = try w.linear(ffNormed, ffPrefix + ".wi_1")
            x = x + (try w.linear(gate * linearProj, ffPrefix + ".wo"))
        }

        let finalNorm = try w.first(["final_layer_norm.weight", "encoder.final_layer_norm.weight"])
        return MLXOps.rmsNorm(x, weight: finalNorm, eps: config.layerNormEps)
    }
}
