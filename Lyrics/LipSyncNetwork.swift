import Foundation
import MLX

/// Weights by their PyTorch name, converted once for MLX: convolutions become channels-last
/// (OIHW → OHWI, OIK → OKI) and everything is stored in the network's compute type.
struct LipSyncWeights: @unchecked Sendable {
    private let map: [String: MLXArray]

    init(_ arrays: [String: MLXArray], prefix: String = "", type: DType) {
        var map: [String: MLXArray] = [:]
        for (key, value) in arrays where key.hasPrefix(prefix) {
            var array = value
            if array.ndim == 4 { array = array.transposed(0, 2, 3, 1) }
            else if array.ndim == 3 { array = array.transposed(0, 2, 1) }
            map[String(key.dropFirst(prefix.count))] = array.asType(type)
        }
        eval(Array(map.values))
        self.map = map
    }

    subscript(_ key: String) -> MLXArray {
        get throws {
            guard let value = map[key] else { throw LipSyncError.model("The lip sync weights are missing \(key).") }
            return value
        }
    }
    func has(_ key: String) -> Bool { map[key] != nil }
}

// MARK: Layers

private func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }
private func gelu(_ x: MLXArray) -> MLXArray { x * 0.5 * (1 + erf(x / Float(2).squareRoot())) }

private func linear(_ x: MLXArray, _ w: LipSyncWeights, _ name: String) throws -> MLXArray {
    let y = matmul(x, try w[name + ".weight"].transposed())
    return w.has(name + ".bias") ? y + (try w[name + ".bias"]) : y
}

private func conv(_ x: MLXArray, _ w: LipSyncWeights, _ name: String, stride: Int = 1, padding: Int? = nil) throws -> MLXArray {
    let kernel = try w[name + ".weight"]
    return conv2d(x, kernel, stride: .init(stride), padding: .init(padding ?? kernel.dim(1) / 2)) + (try w[name + ".bias"])
}

/// Statistics in float32: half precision loses the variance of wide activations.
private func groupNorm(_ x: MLXArray, _ w: LipSyncWeights, _ name: String, eps: Float, groups: Int = 32) throws -> MLXArray {
    let (n, h, width, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
    let grouped = x.asType(.float32).reshaped(n, h * width, groups, c / groups)
    let mean = grouped.mean(axes: [1, 3], keepDims: true)
    let variance = grouped.variance(axes: [1, 3], keepDims: true)
    let normalized = ((grouped - mean) * rsqrt(variance + eps)).reshaped(n, h, width, c)
    return (normalized * (try w[name + ".weight"]).asType(.float32) + (try w[name + ".bias"]).asType(.float32)).asType(x.dtype)
}

private func layerNorm(_ x: MLXArray, _ w: LipSyncWeights, _ name: String, eps: Float = 1e-5) throws -> MLXArray {
    MLX.layerNorm(x, weight: try w[name + ".weight"], bias: try w[name + ".bias"], eps: eps)
}

private func attention(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray, heads: Int) -> MLXArray {
    let (b, lq, c) = (q.dim(0), q.dim(1), q.dim(2))
    let lk = k.dim(1), d = c / heads
    let queries = q.reshaped(b, lq, heads, d).transposed(0, 2, 1, 3)
    let keys = k.reshaped(b, lk, heads, d).transposed(0, 2, 1, 3)
    let values = v.reshaped(b, lk, heads, d).transposed(0, 2, 1, 3)
    let out = scaledDotProductAttention(queries: queries, keys: keys, values: values, scale: 1 / Float(d).squareRoot(), mask: nil)
    return out.transposed(0, 2, 1, 3).reshaped(b, lq, c)
}

private func upsample(_ x: MLXArray) -> MLXArray {
    repeated(repeated(x, count: 2, axis: 1), count: 2, axis: 2)
}

private func resnet(_ x: MLXArray, _ w: LipSyncWeights, _ name: String, time: MLXArray? = nil, eps: Float) throws -> MLXArray {
    var h = try conv(silu(groupNorm(x, w, name + ".norm1", eps: eps)), w, name + ".conv1")
    if let time { h = h + (try linear(silu(time), w, name + ".time_emb_proj"))[0..., .newAxis, .newAxis, 0...] }
    h = try conv(silu(groupNorm(h, w, name + ".norm2", eps: eps)), w, name + ".conv2")
    let shortcut = w.has(name + ".conv_shortcut.weight") ? try conv(x, w, name + ".conv_shortcut") : x
    return shortcut + h
}

// MARK: Whisper

/// The Whisper tiny encoder. MuseTalk listens to every layer, not only the last.
struct WhisperEncoder: @unchecked Sendable {
    let weights: LipSyncWeights

    /// `mel` is [frames, 80]. Returns [frames / 2, 5, 384]: the embedding, the three inner layers and the normalized output.
    func hiddenStates(_ mel: MLXArray) throws -> MLXArray {
        let w = weights
        var x = mel.asType(.float32)[.newAxis]
        x = gelu(conv1d(x, try w["conv1.weight"], padding: 1) + (try w["conv1.bias"]))
        x = gelu(conv1d(x, try w["conv2.weight"], stride: 2, padding: 1) + (try w["conv2.bias"]))
        x = x + (try w["embed_positions.weight"])[0 ..< x.dim(1)]
        var states: [MLXArray] = []
        for index in 0 ..< 4 {
            let name = "layers.\(index)"
            states.append(x)
            var h = try layerNorm(x, w, name + ".self_attn_layer_norm")
            h = attention(try linear(h, w, name + ".self_attn.q_proj"), try linear(h, w, name + ".self_attn.k_proj"),
                          try linear(h, w, name + ".self_attn.v_proj"), heads: 6)
            x = x + (try linear(h, w, name + ".self_attn.out_proj"))
            h = try layerNorm(x, w, name + ".final_layer_norm")
            x = x + (try linear(gelu(try linear(h, w, name + ".fc1")), w, name + ".fc2"))
        }
        states.append(try layerNorm(x, w, "layer_norm"))
        return stacked(states, axis: 2)[0]
    }
}

// MARK: VAE

/// The Stable Diffusion VAE (sd-vae-ft-mse), whose 32 × 32 latents MuseTalk paints in.
struct LipSyncVAE: @unchecked Sendable {
    static let scale: Float = 0.18215
    let weights: LipSyncWeights

    private func midAttention(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let w = weights
        let (b, h, width, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let normed = try groupNorm(x, w, name + ".group_norm", eps: 1e-6).reshaped(b, h * width, c)
        let out = attention(try linear(normed, w, name + ".query"), try linear(normed, w, name + ".key"),
                            try linear(normed, w, name + ".value"), heads: 1)
        return x + (try linear(out, w, name + ".proj_attn")).reshaped(b, h, width, c)
    }

    /// Pixels in [-1, 1], [batch, 256, 256, 3]. Returns the scaled latent mean, [batch, 32, 32, 4].
    func encode(_ pixels: MLXArray) throws -> MLXArray {
        let w = weights
        var x = try conv(pixels.asType(w.dtype), w, "encoder.conv_in")
        for block in 0 ..< 4 {
            for layer in 0 ..< 2 { x = try resnet(x, w, "encoder.down_blocks.\(block).resnets.\(layer)", eps: 1e-6) }
            if block < 3 {
                // Diffusers pads only the bottom and right before the strided convolution.
                x = padded(x, widths: [0, [0, 1], [0, 1], 0])
                x = try conv(x, w, "encoder.down_blocks.\(block).downsamplers.0.conv", stride: 2, padding: 0)
            }
        }
        x = try resnet(x, w, "encoder.mid_block.resnets.0", eps: 1e-6)
        x = try midAttention(x, "encoder.mid_block.attentions.0")
        x = try resnet(x, w, "encoder.mid_block.resnets.1", eps: 1e-6)
        x = try conv(silu(groupNorm(x, w, "encoder.conv_norm_out", eps: 1e-6)), w, "encoder.conv_out")
        x = try conv(x, w, "quant_conv")
        return x[0..., 0..., 0..., 0 ..< 4] * Self.scale
    }

    /// Scaled latents [batch, 32, 32, 4] to pixels in [0, 1], [batch, 256, 256, 3].
    func decode(_ latents: MLXArray) throws -> MLXArray {
        let w = weights
        var x = try conv((latents / Self.scale).asType(w.dtype), w, "post_quant_conv")
        x = try conv(x, w, "decoder.conv_in")
        x = try resnet(x, w, "decoder.mid_block.resnets.0", eps: 1e-6)
        x = try midAttention(x, "decoder.mid_block.attentions.0")
        x = try resnet(x, w, "decoder.mid_block.resnets.1", eps: 1e-6)
        for block in 0 ..< 4 {
            for layer in 0 ..< 3 { x = try resnet(x, w, "decoder.up_blocks.\(block).resnets.\(layer)", eps: 1e-6) }
            if block < 3 { x = try conv(upsample(x), w, "decoder.up_blocks.\(block).upsamplers.0.conv") }
        }
        x = try conv(silu(groupNorm(x, w, "decoder.conv_norm_out", eps: 1e-6)), w, "decoder.conv_out")
        return clip(x.asType(.float32) / 2 + 0.5, min: 0, max: 1)
    }
}

// MARK: UNet

/// MuseTalk v1.5: a Stable Diffusion 1.5 UNet that sees the masked and the full face latents (8 channels)
/// and attends to the Whisper features of the frame. It runs once per frame at timestep 0.
struct MuseTalkUNet: @unchecked Sendable {
    let weights: LipSyncWeights
    private func transformer(_ x: MLXArray, _ name: String, context: MLXArray) throws -> MLXArray {
        let w = weights
        let (b, h, width, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        var hidden = try conv(groupNorm(x, w, name + ".norm", eps: 1e-6), w, name + ".proj_in").reshaped(b, h * width, c)
        let block = name + ".transformer_blocks.0"
        var normed = try layerNorm(hidden, w, block + ".norm1")
        hidden = hidden + (try linear(attention(try linear(normed, w, block + ".attn1.to_q"), try linear(normed, w, block + ".attn1.to_k"),
                                                try linear(normed, w, block + ".attn1.to_v"), heads: 8), w, block + ".attn1.to_out.0"))
        normed = try layerNorm(hidden, w, block + ".norm2")
        hidden = hidden + (try linear(attention(try linear(normed, w, block + ".attn2.to_q"), try linear(context, w, block + ".attn2.to_k"),
                                                try linear(context, w, block + ".attn2.to_v"), heads: 8), w, block + ".attn2.to_out.0"))
        normed = try layerNorm(hidden, w, block + ".norm3")
        let projected = try linear(normed, w, block + ".ff.net.0.proj")
        let parts = projected.split(parts: 2, axis: -1)
        hidden = hidden + (try linear(parts[0] * gelu(parts[1]), w, block + ".ff.net.2"))
        return x + (try conv(hidden.reshaped(b, h, width, c), w, name + ".proj_out"))
    }

    /// `latents` [batch, 32, 32, 8]; `audio` [batch, 50, 384] with the positional encoding added.
    func callAsFunction(_ latents: MLXArray, audio: MLXArray) throws -> MLXArray {
        let w = weights
        let type = w.dtype
        let context = audio.asType(type)
        // Timestep 0 with flip_sin_to_cos: cos(0) for the first half, sin(0) for the second.
        let step = concatenated([MLXArray.ones([1, 160], type: Float.self), MLXArray.zeros([1, 160], type: Float.self)], axis: 1).asType(type)
        let time = try linear(silu(try linear(step, w, "time_embedding.linear_1")), w, "time_embedding.linear_2")

        var x = try conv(latents.asType(type), w, "conv_in")
        var skips = [x]
        for block in 0 ..< 4 {
            for layer in 0 ..< 2 {
                x = try resnet(x, w, "down_blocks.\(block).resnets.\(layer)", time: time, eps: 1e-5)
                if block < 3 { x = try transformer(x, "down_blocks.\(block).attentions.\(layer)", context: context) }
                skips.append(x)
            }
            if block < 3 {
                x = try conv(x, w, "down_blocks.\(block).downsamplers.0.conv", stride: 2, padding: 1)
                skips.append(x)
            }
        }
        x = try resnet(x, w, "mid_block.resnets.0", time: time, eps: 1e-5)
        x = try transformer(x, "mid_block.attentions.0", context: context)
        x = try resnet(x, w, "mid_block.resnets.1", time: time, eps: 1e-5)
        for block in 0 ..< 4 {
            for layer in 0 ..< 3 {
                x = concatenated([x, skips.removeLast()], axis: 3)
                x = try resnet(x, w, "up_blocks.\(block).resnets.\(layer)", time: time, eps: 1e-5)
                if block > 0 { x = try transformer(x, "up_blocks.\(block).attentions.\(layer)", context: context) }
            }
            if block < 3 { x = try conv(upsample(x), w, "up_blocks.\(block).upsamplers.0.conv") }
        }
        x = try conv(silu(groupNorm(x, w, "conv_norm_out", eps: 1e-5)), w, "conv_out")
        return x.asType(.float32)
    }
}

extension LipSyncWeights {
    var dtype: DType { (try? self["conv_in.weight"])?.dtype ?? (try? self["encoder.conv_in.weight"])?.dtype ?? .float32 }
}

// MARK: Audio features

enum LipSyncAudioFeatures {
    static let sampleRate = 16_000
    static let segment = 480_000

    /// Whisper's log-mel spectrogram of up to 30 s of 16 kHz mono audio, [3000, 80].
    /// Matches `WhisperFeatureExtractor`: reflect-padded 400-point Hann frames every 160 samples.
    static func mel(_ samples: [Float], filters: MLXArray) -> MLXArray {
        var audio = Array(samples.prefix(segment))
        audio += [Float](repeating: 0, count: segment - audio.count)
        // Reflect padding by n_fft / 2 on both sides.
        let padded = Array(audio[1 ... 200].reversed()) + audio + Array(audio[(segment - 201) ..< (segment - 1)].reversed())
        let signal = MLXArray(padded)
        let frames = 3000
        let index = MLXArray(0 ..< Int32(frames))[0..., .newAxis] * 160 + MLXArray(0 ..< Int32(400))[.newAxis, 0...]
        let window = 0.5 - 0.5 * cos(MLXArray(0 ..< Int32(400)).asType(.float32) * (2 * Float.pi / 400))
        let framed = signal[index] * window
        let n = MLXArray(0 ..< Int32(400)).asType(.float32)[0..., .newAxis]
        let k = MLXArray(0 ..< Int32(201)).asType(.float32)[.newAxis, 0...]
        let angle = n * k * (2 * Float.pi / 400)
        let real = matmul(framed, cos(angle)), imaginary = matmul(framed, sin(angle))
        let power = real * real + imaginary * imaginary
        var log = log10(maximum(matmul(power, filters.transposed()), 1e-10))
        log = maximum(log, log.max() - 8)
        return (log + 4) / 4
    }

    /// Features for each video frame: ten Whisper steps around it from all five layers, [frames, 50, 384],
    /// with MuseTalk's sinusoidal positional encoding added.
    static func frameFeatures(_ states: MLXArray, sampleCount: Int, frames: Int, fps: Double) -> MLXArray {
        let multiplier = 50 / fps
        let actual = min(states.dim(0), Int((Double(sampleCount) / Double(sampleRate) * 50).rounded(.down)))
        let pad = Int(multiplier.rounded(.up))
        let zeros = MLXArray.zeros([pad * 2, 5, 384], type: Float.self)
        var features = concatenated([zeros, states[0 ..< actual].asType(.float32), MLXArray.zeros([pad * 6 + 10, 5, 384], type: Float.self)], axis: 0)
        let needed = Int((Double(max(0, frames - 1)) * multiplier).rounded(.down)) + 10
        if features.dim(0) < needed {
            features = concatenated([features, MLXArray.zeros([needed - features.dim(0), 5, 384], type: Float.self)], axis: 0)
        }
        let starts = (0 ..< frames).map { Int32((Double($0) * multiplier).rounded(.down)) }
        let index = MLXArray(starts)[0..., .newAxis] + MLXArray(0 ..< Int32(10))[.newAxis, 0...]
        let windows = features[index].reshaped(frames, 50, 384)
        return windows + positionalEncoding
    }

    static var positionalEncoding: MLXArray {
        var table = [Float](repeating: 0, count: 50 * 384)
        for position in 0 ..< 50 {
            for pair in 0 ..< 192 {
                let frequency = exp(Float(pair * 2) * -log(Float(10_000)) / 384)
                table[position * 384 + pair * 2] = sin(Float(position) * frequency)
                table[position * 384 + pair * 2 + 1] = cos(Float(position) * frequency)
            }
        }
        return MLXArray(table, [1, 50, 384])
    }
}

enum LipSyncError: LocalizedError {
    case model(String), video(String), audio(String), noFace

    var errorDescription: String? {
        switch self {
        case .model(let message), .video(let message), .audio(let message): message
        case .noFace: "No face was found in this clip. Lip sync needs a clearly visible face looking roughly toward the camera."
        }
    }
}
