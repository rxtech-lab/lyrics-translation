import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ArtworkModel: Identifiable, Codable, Sendable, Hashable {
    let id: String
    let name: String
    let chat: Bool
    var nativeTransparency: Bool {
        let family = id.lowercased().split(separator: "/").last.map(String.init) ?? ""
        return family.hasPrefix("gpt-image-") || family == "chatgpt-image-latest"
    }

    /// Output capabilities take precedence over names. Vision input alone is never image generation.
    static func parse(_ value: [String: Any]) -> ArtworkModel? {
        guard let id = value["id"] as? String else { return nil }
        let modalities = value["modalities"] as? [String: Any]
        let architecture = value["architecture"] as? [String: Any]
        let explicit = (modalities?["output"] as? [String]) ?? (value["output_modalities"] as? [String])
            ?? (architecture?["output_modalities"] as? [String])
        let type = value["type"] as? String
        let capabilities = value["capabilities"] as? [String: Any]
        let tags = value["capabilities"] as? [String] ?? []
        let advertised = explicit != nil || type != nil || capabilities != nil || !tags.isEmpty
        let image = explicit?.contains("image") == true || type == "image"
            || capabilities?["image_generation"] as? Bool == true || tags.contains("image_generation")
        // OpenAI's /models omits modalities. Only recognize image-generation families there.
        let family = id.lowercased().split(separator: "/").last.map(String.init) ?? ""
        let known = family.hasPrefix("gpt-image-") || family == "chatgpt-image-latest" || family.hasPrefix("dall-e-")
        guard image || (!advertised && known) else { return nil }
        return Self(id: id, name: value["name"] as? String ?? id,
                    chat: type != "image" && explicit?.contains("text") == true)
    }
}

struct ArtworkConfiguration: Codable, Equatable, Sendable {
    enum Provider: String, CaseIterable, Codable, Sendable {
        case codex = "Codex", flowcy = "Flowcy", gateway = "Vercel AI Gateway", endpoint = "OpenAI-compatible", local = "On this Mac"
    }
    var provider: Provider = .codex
    var usesEndpoint: Bool { provider == .gateway || provider == .endpoint }
    var endpoint = "https://api.openai.com/v1"
    var model: ArtworkModel?
    /// The installed model used when `provider` is `.local`.
    var localModel: LocalModelRef?
    var baseURL: String { provider == .gateway ? "https://ai-gateway.vercel.sh/v1" : endpoint }
    static let defaultsKey = "lyricArtworkConfiguration"
    static func load() -> Self {
        UserDefaults.standard.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    func save() throws { UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.defaultsKey) }
}

struct ArtworkAPI: Sendable {
    let configuration: ArtworkConfiguration
    let key: String
    var session: URLSession = .shared

    func request(_ path: String) throws -> URLRequest {
        guard let url = URL(string: configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme), url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw ArtworkError("Enter a valid API base URL, including /v1 where required.") }
        var request = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: 600)
        let env = ProcessInfo.processInfo.environment
        let token = !key.isEmpty ? key : configuration.provider == .gateway
            ? (env["AI_GATEWAY_API_KEY"] ?? env["VERCEL_OIDC_TOKEN"] ?? "") : (env["OPENAI_API_KEY"] ?? "")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    func models() async throws -> [ArtworkModel] {
        var request = try request("models"); request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]] else { throw ArtworkError("The endpoint returned an invalid model catalog.") }
        var seen = Set<String>()
        return rows.compactMap(ArtworkModel.parse).filter { seen.insert($0.id).inserted }.sorted { $0.name < $1.name }
    }

    /// `plate: false` asks for the picture as described, for edits of a whole frame.
    func generate(prompt: String, transparent: Bool, reference: Data?, plate: Bool = true) async throws -> Data {
        guard let model = configuration.model else { throw ArtworkError("Choose an image model in Artwork Settings first.") }
        if configuration.provider == .gateway, !model.chat {
            return try await gatewayImage(model: model, prompt: prompt, transparent: transparent, reference: reference, plate: plate)
        }
        var body: [String: Any] = ["model": model.id]
        let native = model.nativeTransparency
        let instruction = Self.prompt(prompt, transparent: transparent, native: native, plate: plate)
        var request: URLRequest
        if model.chat {
            request = try self.request("chat/completions")
            var content: [[String: Any]] = [["type": "text", "text": instruction]]
            if let reference { content.append(["type": "image_url", "image_url": ["url": "data:image/png;base64," + reference.base64EncodedString()]]) }
            body["messages"] = [["role": "user", "content": content]]
            body["modalities"] = ["image", "text"]
            body["stream"] = false
        } else {
            request = try self.request(reference == nil ? "images/generations" : "images/edits")
            body["prompt"] = instruction; body["n"] = 1
            if native {
                body["background"] = transparent ? "transparent" : "opaque"
                body["output_format"] = "png"
                if !transparent { body["size"] = "1536x1024" }
            } else { body["response_format"] = "b64_json" }
        }
        request.httpMethod = "POST"
        if let reference, !model.chat {
            let boundary = "Artwork-" + UUID().uuidString
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            var multipart = Data()
            for (name, value) in body.sorted(by: { $0.key < $1.key }) {
                multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"reference.png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
            multipart.append(reference); multipart.append(Data("\r\n--\(boundary)--\r\n".utf8)); request.httpBody = multipart
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let item = (object["data"] as? [[String: Any]])?.first {
            if let b64 = item["b64_json"] as? String, let result = Data(base64Encoded: b64) { return result }
            if let url = item["url"] as? String { return try await image(at: url) }
        }
        let message = ((object["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
        for item in (message["images"] as? [[String: Any]] ?? []) + (message["content"] as? [[String: Any]] ?? []) {
            if let url = (item["image_url"] as? [String: Any])?["url"] as? String { return try await image(at: url) }
        }
        throw ArtworkError("The image provider returned no image. Check the selected model's generation support.")
    }

    /// Gateway image-only models use the AI SDK image protocol, not OpenAI's /images endpoint.
    private func gatewayImage(model: ArtworkModel, prompt: String, transparent: Bool, reference: Data?, plate: Bool) async throws -> Data {
        var request = try self.request("models")
        request.url = URL(string: "https://ai-gateway.vercel.sh/v4/ai/image-model")!
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("4", forHTTPHeaderField: "ai-image-model-specification-version")
        request.setValue(model.id, forHTTPHeaderField: "ai-model-id")
        request.setValue("0.0.1", forHTTPHeaderField: "ai-gateway-protocol-version")
        let hasAPIKey = !key.isEmpty || !(ProcessInfo.processInfo.environment["AI_GATEWAY_API_KEY"] ?? "").isEmpty
        request.setValue(hasAPIKey ? "api-key" : "oidc", forHTTPHeaderField: "ai-gateway-auth-method")
        var body: [String: Any] = ["prompt": Self.prompt(prompt, transparent: transparent, native: model.nativeTransparency, plate: plate), "n": 1]
        // Background plates and frames are widescreen; a square plate loses almost half its pixels to cropping.
        if transparent { body["size"] = "1024x1024" }
        else if model.nativeTransparency { body["size"] = "1536x1024" }
        else { body["aspectRatio"] = "16:9" }
        if model.nativeTransparency {
            body["providerOptions"] = ["openai": ["background": transparent ? "transparent" : "opaque", "outputFormat": "png"]]
        }
        if let reference {
            body["files"] = [["type": "file", "mediaType": "image/png", "data": reference.base64EncodedString()]]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let encoded = (object?["images"] as? [String])?.first,
              let image = Data(base64Encoded: encoded), image.count <= 20_000_000 else {
            throw ArtworkError("AI Gateway returned no supported image under 20 MB.")
        }
        return image
    }

    static func prompt(_ prompt: String, transparent: Bool, native: Bool, plate: Bool = true) -> String {
        guard transparent else { return plate ? prompt + "\nRender an opaque, full-bleed background plate." : prompt }
        return prompt + (native ? "\nUse a genuinely transparent background with alpha. No checkerboard or baked-in shadow."
            : "\nIsolate the subject against a perfectly flat pure #00FF00 green-screen background. No green on the subject, no gradient, shadow, glow or checkerboard. Preserve fine edges; the app will key out green.")
    }

    private func image(at value: String) async throws -> Data {
        if value.hasPrefix("data:image/"), let comma = value.firstIndex(of: ","), let data = Data(base64Encoded: String(value[value.index(after: comma)...])) { return data }
        guard let url = URL(string: value), url.scheme == "https" else { throw ArtworkError("The provider returned an invalid image URL.") }
        // Signed provider downloads never receive the user's API credential.
        let (data, response) = try await session.data(from: url); try Self.check(response, data)
        return data
    }
    static func check(_ response: URLResponse, _ data: Data) throws {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // Keep upstream bodies (which can contain credentials or signed URLs) out of tool logs.
            throw ArtworkError("Image provider request failed (HTTP \(status)). Check credentials, model access and endpoint configuration.")
        }
        guard data.count <= 30_000_000 else { throw ArtworkError("The image provider response exceeds 30 MB.") }
    }
}

struct ArtworkError: LocalizedError { let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message } }

/// Convert every result to PNG. Chroma key includes enclosed gaps, softens edges and suppresses green spill.
enum ArtworkPNG {
    static func encode(_ data: Data, keyGreen: Bool, requireAlpha: Bool) throws -> Data {
        guard data.count <= 20_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 20_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ArtworkError("The provider did not return a supported still image under 20 MB / 20 megapixels.") }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
        }
        guard drawn else { throw ArtworkError("Could not decode image pixels.") }
        if keyGreen { key(&pixels, width: width, height: height) }
        if requireAlpha {
            let clear = stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0] < 32 }.count
            guard clear > max(1, width * height / 1000), clear < width * height * 99 / 100 else {
                throw ArtworkError("The cutout has no usable transparency. Regenerate it with a clean transparent or pure green background.")
            }
        }
        let output = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let result = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw ArtworkError("Could not encode the scene PNG.") }
        CGImageDestinationAddImage(destination, result, nil)
        guard CGImageDestinationFinalize(destination) else { throw ArtworkError("Could not save the scene PNG.") }
        return output as Data
    }

    static func key(_ pixels: inout [UInt8], width: Int, height: Int) {
        for i in 0..<(width * height) {
            let p = i * 4
            let r = Double(pixels[p]), g = Double(pixels[p + 1]), b = Double(pixels[p + 2])
            let dominance = g - max(r, b)
            guard g > 65, dominance > 25 else { continue }
            let blend = min(1, max(0, (dominance - 25) / 100))
            let keep = 1 - blend * blend * (3 - 2 * blend)
            pixels[p] = UInt8(r * keep)
            pixels[p + 1] = UInt8(min(g, max(r, b)) * keep)
            pixels[p + 2] = UInt8(b * keep)
            pixels[p + 3] = UInt8(Double(pixels[p + 3]) * keep)
        }
    }
}

extension ArtworkPNG {
    struct Cutout: Sendable { var png: Data; var aspect: Double; var edges: String }

    private static func pixels(_ data: Data) throws -> (bytes: [UInt8], width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ArtworkError("Could not decode the artwork.")
        }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
        }
        guard drawn else { throw ArtworkError("Could not decode the artwork.") }
        return (bytes, width, height)
    }

    /// Clears faint haze, trims empty margins and records which sides the subject itself is cut off at ("l", "r", "t", "b").
    /// A `figure` with a wide flat base is a person cut at the waist or chest, so its base counts as cut off too.
    /// Most standing figures match as well. That keeps them on the frame's lower edge, where a misplaced one cannot float above the floor.
    static func cutout(_ data: Data, figure: Bool = false) throws -> Cutout {
        var (bytes, width, height) = try pixels(data)
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            for x in 0..<width {
                let p = (y * width + x) * 4, alpha = Int(bytes[p + 3])
                guard alpha > 0, alpha < 255 else { if alpha == 255 { left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y) }; continue }
                let next = min(255, max(0, (alpha - 14) * 255 / 228))
                for channel in 0..<3 { bytes[p + channel] = UInt8(min(next, Int(bytes[p + channel]) * next / alpha)) }
                bytes[p + 3] = UInt8(next)
                if next > 24 { left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y) }
            }
        }
        guard right > left, bottom > top else { throw ArtworkError("The cutout is empty. Try drawing it again.") }
        func solid(row y: Int) -> Int { (left...right).count { bytes[(y * width + $0) * 4 + 3] > 150 } }
        func solid(column x: Int) -> Int { (top...bottom).count { bytes[($0 * width + x) * 4 + 3] > 150 } }
        // A side counts as cut off when a good part of it is solid right at the image border, or when a narrow part
        // such as a rail or an arm runs straight off it. Something that only touches the border widens quickly further in.
        let depth = max(4, min(width, height) / 64)
        func cut(_ border: Int, _ inside: Int, of length: Int) -> Bool {
            border * 8 > length || (border * 50 > length && border * 5 >= inside * 4)
        }
        var edges = ""
        if left <= 3, cut(solid(column: 2), solid(column: min(right, 2 + depth)), of: bottom - top + 1) { edges += "l" }
        if right >= width - 4, cut(solid(column: width - 3), solid(column: max(left, width - 3 - depth)), of: bottom - top + 1) { edges += "r" }
        if top <= 3, cut(solid(row: 2), solid(row: min(bottom, 2 + depth)), of: right - left + 1) { edges += "t" }
        if bottom >= height - 4, cut(solid(row: height - 3), solid(row: max(top, height - 3 - depth)), of: right - left + 1) { edges += "b" }
        else if figure {
            if solid(row: bottom - (bottom - top) / 80) * 10 > (right - left + 1) * 3 { edges += "b" }
        }
        let output = NSMutableData()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent)?
                .cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw ArtworkError("Could not save the cutout.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ArtworkError("Could not save the cutout.") }
        return Cutout(png: output as Data, aspect: Double(image.width) / Double(image.height), edges: edges)
    }

    /// Opaque pictures are stored as JPEG: a storyboard holds dozens of them.
    static func jpeg(_ data: Data, maxPixels: Int, quality: Double) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary) else { throw ArtworkError("Could not decode the artwork.") }
        return try jpeg(image, quality: quality)
    }

    /// Image providers accept a single reference. Tile the cast's sheets in shot order without cropping them.
    static func referenceSheet(_ sheets: [Data]) throws -> Data? {
        guard sheets.count > 1 else { return sheets.first }
        let columns = Int(ceil(sqrt(Double(sheets.count))))
        let rows = (sheets.count + columns - 1) / columns
        let cellWidth = max(1, 2560 / columns)
        let cellHeight = max(1, cellWidth * 9 / 16)
        guard let context = CGContext(data: nil, width: columns * cellWidth, height: rows * cellHeight,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ArtworkError("Could not lay out character references.") }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.interpolationQuality = .high
        for (index, data) in sheets.enumerated() {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: cellWidth] as CFDictionary) else { throw ArtworkError("Could not read a character reference.") }
            let scale = min(Double(cellWidth) / Double(image.width), Double(cellHeight) / Double(image.height))
            let width = Double(image.width) * scale, height = Double(image.height) * scale
            let x = Double(index % columns * cellWidth) + (Double(cellWidth) - width) / 2
            let y = Double((rows - 1 - index / columns) * cellHeight) + (Double(cellHeight) - height) / 2
            context.draw(image, in: CGRect(x: x, y: y, width: width, height: height))
        }
        guard let result = context.makeImage() else { throw ArtworkError("Could not save character references.") }
        return try jpeg(result, quality: 0.92)
    }

    /// The start of a clip: the 16:9 part of the picture that the storyboard shows, large enough for a 720p clip.
    static func firstFrame(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary) else { throw ArtworkError("Could not decode the storyboard picture.") }
        guard let frame = widescreenCrop(image) else {
            throw ArtworkError("Could not crop the storyboard picture.")
        }
        return try jpeg(frame, quality: 0.92)
    }

    static func widescreenCrop(_ image: CGImage) -> CGImage? {
        let width = min(image.width, image.height * 16 / 9)
        let height = min(image.height, image.width * 9 / 16)
        guard width > 0, height > 0 else { return nil }
        return image.cropping(to: CGRect(x: (image.width - width) / 2, y: (image.height - height) / 2, width: width, height: height))
    }

    /// Preserve every pixel of a production still when storing it as a JPEG.
    static func fullResolutionJPEG(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ArtworkError("Could not decode the production image.")
        }
        return try jpeg(image, quality: 0.94)
    }

    /// Cuts the normalized PNG before scaling each preview. On odd dimensions the last row or column keeps the extra pixel.
    static func storyboardFrames(from sheet: Data, count: Int) throws -> [Data] {
        guard (1...4).contains(count),
              let source = CGImageSourceCreateWithData(sheet as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width >= 2, image.height >= 2 else { throw ArtworkError("Could not read the four-panel storyboard sheet.") }
        let middleX = image.width / 2
        let middleY = image.height / 2
        return try (0..<count).map { index in
            let onRight = index % 2 == 1
            let onBottom = index >= 2
            let bounds = CGRect(x: onRight ? middleX : 0, y: onBottom ? middleY : 0,
                                width: onRight ? image.width - middleX : middleX,
                                height: onBottom ? image.height - middleY : middleY)
            guard let panel = image.cropping(to: bounds) else { throw ArtworkError("Could not cut a frame from the storyboard sheet.") }
            let longestSide = max(panel.width, panel.height)
            guard longestSide > 1280 else { return try jpeg(panel, quality: 0.8) }
            let scale = 1280.0 / Double(longestSide)
            let width = max(1, Int((Double(panel.width) * scale).rounded()))
            let height = max(1, Int((Double(panel.height) * scale).rounded()))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ArtworkError("Could not resize the storyboard frame.") }
            context.interpolationQuality = .high
            context.draw(panel, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let preview = context.makeImage() else { throw ArtworkError("Could not resize the storyboard frame.") }
            return try jpeg(preview, quality: 0.8)
        }
    }

    private static func jpeg(_ image: CGImage, quality: Double) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { throw ArtworkError("Could not encode the picture.") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ArtworkError("Could not save the picture.") }
        return output as Data
    }
}
