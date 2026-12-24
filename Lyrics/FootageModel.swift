import CryptoKit
import Foundation
import MLX

enum FootageModel: String, CaseIterable, Identifiable {
    case original, general, animation
    static let preference = "lyricVideoFootageModel"
    var id: Self { self }
    var title: String {
        switch self {
        case .original: "Original footage"
        case .general: "Real-ESRGAN · General"
        case .animation: "Real-ESRGAN · Animation"
        }
    }
    var digest: String {
        switch self {
        case .original: ""
        case .general: "6b217ff50258cc7823169f074d2af7fa52d03bb8c9da615cb16b439576bde838"
        case .animation: "c5a3177446372b9181f99a4015fffcecfbbb67b3e8507aca716391d8c66a7c9e"
        }
    }
    var filename: String {
        self == .animation ? "realesr-animevideov3.safetensors" : "realesr-general-x4v3.safetensors"
    }
    var downloadURL: URL {
        URL(string: "https://huggingface.co/D3rPapst/realesrgan-srvgg-gufo/resolve/6eb6028e2cebbc591c675cc9baaedf45d3b01b2b/")!
            .appending(path: filename)
    }

    func weights(in directory: URL) async throws -> URL {
        let destination = directory.appending(path: digest + ".safetensors")
        guard self != .original else { throw MotionVideoError.resource("Choose an upscaling model to download.") }
        if let cached = try? Data(contentsOf: destination), footageDigest(cached) == digest { return destination }
        let size: Int64 = self == .animation ? 2_490_040 : 4_861_400
        if try await SharedModelStorage.reuse(sha256: digest, size: size, at: destination) { return destination }
        let (data, response) = try await URLSession.shared.data(from: downloadURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200, footageDigest(data) == digest else {
            throw MotionVideoError.resource("The downloaded \(title) weights could not be verified. Try downloading again in Video settings.")
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        return destination
    }

    static let directory = SharedModelStorage.directory("Upscale", legacy: URL.applicationSupportDirectory.appending(path: "LyricStudio/UpscaleModels"))
}

func footageDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Real-ESRGAN SRVGGNetCompact. Weights on the Hub are OIHW, while MLX convolutions use OHWI.
struct FootageNetwork {
    private struct Layer {
        let kernel: MLXArray
        let bias: MLXArray
        let slope: MLXArray?
    }
    private let layers: [Layer]
    var halo: Int { layers.count }

    init(model: FootageModel, url: URL) throws {
        let parameters = try MLX.loadArrays(url: url)
        let last = model == .animation ? 17 : 33
        layers = try (0...last).map { index in
            let prefix = "body.\(index * 2)"
            let channels = index == last ? 48 : 64
            let slope = parameters["body.\(index * 2 + 1).weight"]
            guard let weight = parameters[prefix + ".weight"],
                  weight.shape == [channels, index == 0 ? 3 : 64, 3, 3],
                  let bias = parameters[prefix + ".bias"], bias.shape == [channels],
                  index == last || slope?.shape == [64] else {
                throw MotionVideoError.resource("The \(model.title) weights have an incompatible layout.")
            }
            return Layer(kernel: weight.transposed(0, 2, 3, 1).asType(.float16),
                         bias: bias.asType(.float16), slope: slope?.asType(.float16))
        }
    }

    /// Input bytes are premultiplied sRGB. The caller reapplies the original alpha at delivery size.
    func upscale(_ bytes: Data, width: Int, height: Int) throws -> Data {
        try MLX.withError { error in
            let pixels = MLXArray(bytes, [1, height, width, 4], type: UInt8.self).asType(.float16)
            let input = pixels[0..., 0..., 0..., 0..<3] / maximum(pixels[0..., 0..., 0..., 3..<4], 1)
            var x = input
            for layer in layers {
                x = conv2d(x, layer.kernel, padding: 1) + layer.bias
                if let slope = layer.slope { x = maximum(x, 0) + minimum(x, 0) * slope }
            }
            let residual = x.reshaped(1, height, width, 3, 4, 4).transposed(0, 1, 4, 2, 5, 3)
                .reshaped(1, height * 4, width * 4, 3)
            let base = repeated(repeated(input, count: 4, axis: 1), count: 4, axis: 2)
            let output = (clip(residual + base, min: 0, max: 1) * 255).round().asType(.uint8)
            eval(output)
            try error.check()
            return output.asData().data
        }
    }
}
