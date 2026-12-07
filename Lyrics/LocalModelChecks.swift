import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures sent to and read from the local engine.
enum LocalFrames {
    /// Scales and center-crops a picture to the engine's size, as PNG.
    static func fitted(_ data: Data, width: Int, height: Int) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw LocalModelError("The reference picture could not be read.")
        }
        let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let drawn = CGSize(width: Double(image.width) * scale, height: Double(image.height) * scale)
        context.interpolationQuality = .high
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: (Double(width) - drawn.width) / 2, y: (Double(height) - drawn.height) / 2, width: drawn.width, height: drawn.height))
        guard let result = context.makeImage() else { throw LocalModelError("The reference picture could not be resized.") }
        return try png(result)
    }

    static func png(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw LocalModelError("Could not encode a PNG.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw LocalModelError("Could not encode a PNG.") }
        return output as Data
    }

    /// RGB samples on a small grid, for comparing pictures.
    struct Samples: Sendable {
        let width: Int
        let height: Int
        let rgb: [Double]

        init(_ image: CGImage, width: Int = 32, height: Int = 32) throws {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { throw LocalModelError("Could not sample the picture.") }
            self.width = width
            self.height = height
            rgb = (0..<(width * height)).flatMap { i in (0..<3).map { Double(bytes[i * 4 + $0]) / 255 } }
        }

        init(png: Data) throws {
            guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw LocalModelError("The engine output could not be decoded.")
            }
            try self.init(image)
        }

        var luminance: [Double] { stride(from: 0, to: rgb.count, by: 3).map { 0.299 * rgb[$0] + 0.587 * rgb[$0 + 1] + 0.114 * rgb[$0 + 2] } }

        var contrast: Double {
            let values = luminance
            let mean = values.reduce(0, +) / Double(values.count)
            return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
        }

        /// Pearson correlation of the luminance layouts: how alike two compositions are.
        func similarity(to other: Samples) -> Double {
            let a = luminance, b = other.luminance
            let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
            var top = 0.0, da = 0.0, db = 0.0
            for i in a.indices { top += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb) }
            return da > 0 && db > 0 ? top / (da * db).squareRoot() : 0
        }

        /// Fraction of samples clearly dominated by one channel (0 red, 1 green, 2 blue).
        func dominance(_ channel: Int) -> Double {
            var count = 0
            for i in stride(from: 0, to: rgb.count, by: 3) {
                let value = rgb[i + channel], others = (0..<3).filter { $0 != channel }.map { rgb[i + $0] }
                if value > 0.35, value - (others.max() ?? 0) > 0.15 { count += 1 }
            }
            return Double(count) / Double(rgb.count / 3)
        }

        /// Mean absolute difference, 0–1.
        func difference(_ other: Samples) -> Double {
            zip(rgb, other.rgb).map { abs($0 - $1) }.reduce(0, +) / Double(rgb.count)
        }
    }

    /// The engine returned a picture of the requested size with visible content.
    static func checkImage(_ png: Data, width: Int, height: Int) throws {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let actualWidth = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let actualHeight = properties[kCGImagePropertyPixelHeight as String] as? Int else {
            throw LocalModelError("The engine output is not a readable image.")
        }
        guard actualWidth == width, actualHeight == height else {
            throw LocalModelError("The engine returned \(actualWidth)×\(actualHeight) instead of \(width)×\(height).")
        }
        guard try Samples(png: png).contrast > 0.02 else { throw LocalModelError("The engine returned a blank image.") }
    }

    /// A synthetic frame for checks: one red shape on a light table, at a position that differs per `layout`.
    static func syntheticFrame(layout: Int, width: Int, height: Int) throws -> Data {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw LocalModelError("Could not draw a test frame.")
        }
        context.setFillColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.55, green: 0.38, blue: 0.24, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 3))
        context.setFillColor(red: 0.85, green: 0.08, blue: 0.08, alpha: 1)
        let size = Double(min(width, height)) * 0.36
        if layout == 0 {
            context.fillEllipse(in: CGRect(x: Double(width) * 0.12, y: Double(height) * 0.3, width: size, height: size))
        } else {
            context.fill(CGRect(x: Double(width) * 0.88 - size, y: Double(height) * 0.42, width: size, height: size * 0.8))
        }
        guard let image = context.makeImage() else { throw LocalModelError("Could not draw a test frame.") }
        return try png(image)
    }
}

/// sd.cpp writes video as MJPEG AVI. The app stores and plays H.264 MP4.
enum EngineVideo {
    struct Contents { var fps: Double = 16; var width = 0; var height = 0; var frames: [Data] = [] }

    static func parse(_ data: Data) throws -> Contents {
        let bytes = [UInt8](data)
        func fourCC(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
        func u32(_ at: Int) -> UInt32 { UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24 }
        guard bytes.count >= 12, fourCC(0) == "RIFF", fourCC(8) == "AVI " else { throw LocalModelError("The engine output is not an AVI video.") }
        var contents = Contents()
        var kinds: [String] = []
        func walk(_ start: Int, _ end: Int) {
            var offset = start
            while offset + 8 <= end {
                let id = fourCC(offset), size = Int(u32(offset + 4)), body = offset + 8
                guard body + size <= end else { return }
                if id == "LIST" || id == "RIFF" { walk(body + 4, body + size) }
                else if id == "strh", size >= 32 {
                    kinds.append(fourCC(body))
                    let scale = Double(u32(body + 20)), rate = Double(u32(body + 24))
                    if kinds.last == "vids", scale > 0, rate > 0 { contents.fps = rate / scale }
                } else if id == "strf", kinds.last == "vids", size >= 12 {
                    contents.width = Int(Int32(bitPattern: u32(body + 4)))
                    contents.height = abs(Int(Int32(bitPattern: u32(body + 8))))
                } else if let stream = Int(id.prefix(2)), stream < kinds.count, kinds[stream] == "vids", id.hasSuffix("dc") || id.hasSuffix("db") {
                    contents.frames.append(Data(bytes[body..<body + size]))
                }
                offset = body + size + (size & 1)
            }
        }
        walk(12, bytes.count)
        guard !contents.frames.isEmpty else { throw LocalModelError("The generated video has no frames.") }
        return contents
    }

    static func convert(avi: URL, to mp4: URL, fps: Int) async throws {
        let contents = try parse(Data(contentsOf: avi, options: .mappedIfSafe))
        try await Task.detached(priority: .userInitiated) { try write(contents, fps: Double(fps), to: mp4) }.value
    }

    static func write(_ contents: Contents, fps: Double, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let images = try contents.frames.enumerated().map { index, data -> CGImage in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw LocalModelError("Frame \(index + 1) of the generated video could not be decoded.")
            }
            return image
        }
        let width = images[0].width, height = images[0].height
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        guard writer.startWriting() else { throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")") }
        writer.startSession(atSourceTime: .zero)
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))
        for (index, image) in images.enumerated() {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            guard let pool = adaptor.pixelBufferPool else { throw LocalModelError("Could not write the MP4.") }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw LocalModelError("Could not write the MP4.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTimeMultiply(duration, multiplier: Int32(index))) else {
                throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
            }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.endSession(atSourceTime: CMTimeMultiply(duration, multiplier: Int32(images.count)))
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")") }
    }

    /// What the app reads back from a clip: decoded size, frame count, rate, and samples of its frames.
    struct Inspection: Sendable {
        var width: Int; var height: Int; var frames: Int; var fps: Double
        var first: LocalFrames.Samples; var last: LocalFrames.Samples
        /// The largest change between neighbouring frames, 0–1.
        var largestStep: Double
        /// How far the last frame moved from the first, 0–1.
        var span: Double { first.difference(last) }
    }

    /// Why a clip does not match the request, or nil when its size, frame count, rate and movement are right.
    static func problem(_ clip: Inspection, width: Int, height: Int, frames: Int, fps: Int) -> String? {
        if clip.width != width || clip.height != height { return "The clip decoded at \(clip.width)×\(clip.height) instead of \(width)×\(height)." }
        if clip.frames != frames { return "The clip has \(clip.frames) frames instead of \(frames)." }
        if abs(clip.fps - Double(fps)) > 0.5 { return "The clip plays at \(String(format: "%.1f", clip.fps)) fps instead of \(fps)." }
        if clip.first.contrast <= 0.02 { return "The clip is blank." }
        // Compression noise stays well below these; a subject crossing the frame exceeds them.
        if clip.span < 0.01 && clip.largestStep < 0.006 { return "The clip does not move: its frames are nearly identical." }
        return nil
    }

    static func inspect(_ mp4: Data) async throws -> Inspection {
        let url = FileManager.default.temporaryDirectory.appending(path: "LyricInspect-\(UUID().uuidString).mp4")
        try mp4.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw LocalModelError("The clip has no video track.") }
        let size = try await track.load(.naturalSize)
        let rate = Double(try await track.load(.nominalFrameRate))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var count = 0
        var first: LocalFrames.Samples?, previous: LocalFrames.Samples?
        var largestStep = 0.0
        while let sample = output.copyNextSampleBuffer() {
            count += 1
            guard let buffer = CMSampleBufferGetImageBuffer(sample), let image = Self.image(buffer) else { continue }
            let samples = try LocalFrames.Samples(image)
            if let previous { largestStep = max(largestStep, samples.difference(previous)) }
            if first == nil { first = samples }
            previous = samples
        }
        guard let first, let last = previous else { throw LocalModelError("The clip's frames could not be decoded.") }
        return Inspection(width: Int(size.width), height: Int(size.height), frames: count, fps: rate, first: first, last: last, largestStep: largestStep)
    }

    private static func image(_ buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return context?.makeImage()
    }
}

/// Small offline jobs through the same engine path Generate uses. An operation is Ready only after its job's output decodes and passes.
@MainActor enum LocalReadinessCheck {
    static let seed = 1234
    /// The checks run at the sizes of the plan's trials: a 512 × 512 still and an 832 × 480, 33-frame clip.
    static let imageSize = 512
    static let clipSize = (width: 832, height: 480)
    static let clipFrames = 33

    /// Returns the peak memory of the engine during the check.
    static func run(_ operation: MediaOperation, record: LocalModelRecord, status: @escaping @Sendable (String) -> Void) async throws -> UInt64 {
        switch operation {
        case .textToImage:
            let result = try await LocalGeneration.image(record.ref, operation: .textToImage, prompt: "a red ball on a white table, studio photo",
                                                         width: imageSize, height: imageSize, seed: seed, checking: true, status: status)
            try LocalFrames.checkImage(result.png, width: imageSize, height: imageSize)
            let samples = try LocalFrames.Samples(png: result.png)
            guard samples.dominance(0) > 0.005 else { throw LocalModelError("The test image does not show the requested red subject.") }
            return result.peakMemory
        case .referenceImage:
            let reference = try LocalFrames.syntheticFrame(layout: 0, width: imageSize, height: imageSize)
            let result = try await LocalGeneration.image(record.ref, operation: .referenceImage, prompt: "a red ball on a wooden table, same framing",
                                                         width: imageSize, height: imageSize, seed: seed, reference: reference, checking: true, status: status)
            let similarity = try LocalFrames.Samples(png: result.png).similarity(to: LocalFrames.Samples(png: reference))
            guard similarity > 0.3 else { throw LocalModelError("The result ignored the reference picture (similarity \(String(format: "%.2f", similarity))).") }
            return result.peakMemory
        case .refineFrame:
            return try await refinement(record, status: status)
        case .video:
            let fps = record.mapping?.settings.fps ?? 16
            let frames = LocalGeneration.frameCount(clipFrames, step: record.mapping?.settings.frameStep ?? 1)
            let clip = try await LocalGeneration.video(record.ref, prompt: "a red ball rolling across a white table", width: clipSize.width,
                                                       height: clipSize.height, frames: frames, fps: fps, seed: seed, checking: true, status: status)
            let inspection = try await EngineVideo.inspect(clip.mp4)
            if let problem = EngineVideo.problem(inspection, width: clipSize.width, height: clipSize.height, frames: frames, fps: fps) {
                throw LocalModelError(problem)
            }
            guard inspection.first.dominance(0) > 0.002 || inspection.last.dominance(0) > 0.002 else {
                throw LocalModelError("The test clip does not show the requested red subject.")
            }
            return clip.peakMemory
        }
    }

    /// Two different source frames, the same seed and instruction: each result keeps its own composition and makes the color change.
    static func refinement(_ record: LocalModelRecord, status: @escaping @Sendable (String) -> Void) async throws -> UInt64 {
        let instruction = "Keep the exact composition, camera and table. Change only the red object to bright blue."
        var peak: UInt64 = 0
        let sources = try [0, 1].map { try LocalFrames.syntheticFrame(layout: $0, width: imageSize, height: imageSize) }
        let sourceSamples = try sources.map { try LocalFrames.Samples(png: $0) }
        for (index, source) in sources.enumerated() {
            status("Refining test frame \(index + 1) of 2…")
            let result = try await LocalGeneration.image(record.ref, operation: .refineFrame, prompt: instruction, width: imageSize, height: imageSize,
                                                         seed: seed, reference: source, checking: true, status: status)
            peak = max(peak, result.peakMemory)
            let samples = try LocalFrames.Samples(png: result.png)
            let own = samples.similarity(to: sourceSamples[index]), other = samples.similarity(to: sourceSamples[1 - index])
            guard own > other else {
                throw LocalModelError("Refined frame \(index + 1) lost its composition (\(String(format: "%.2f", own)) vs \(String(format: "%.2f", other))).")
            }
            guard samples.dominance(2) > sourceSamples[index].dominance(2) + 0.01, samples.dominance(0) < sourceSamples[index].dominance(0) else {
                throw LocalModelError("Refined frame \(index + 1) did not change the red object to blue.")
            }
        }
        return peak
    }
}
