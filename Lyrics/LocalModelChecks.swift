import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Observation
import RxAgentSDK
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

    static func jpeg(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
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

/// sd.cpp writes MJPEG and optional PCM in AVI. The app stores H.264 and AAC in MP4.
/// Apple MLX streams decoded frames directly into `EngineVideo.write(width:height:frameCount:fps:to:nextFrame:progress:)`.
enum EngineVideo {
    struct Soundtrack {
        var sampleRate: Int
        var channels: Int
        var pcm: Data = Data()
        var bytesPerFrame: Int { channels * MemoryLayout<Int16>.size }
    }

    struct Contents {
        var fps: Double = 16
        var width = 0
        var height = 0
        var frames: [Data] = []
        var soundtrack: Soundtrack?
    }

    static func parse(_ data: Data) throws -> Contents {
        let bytes = [UInt8](data)
        func fourCC(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24 }
        guard bytes.count >= 12, fourCC(0) == "RIFF", fourCC(8) == "AVI " else { throw LocalModelError("The engine output is not an AVI video.") }
        var contents = Contents()
        var kinds: [String] = []
        func walk(_ start: Int, _ end: Int) throws {
            var offset = start
            while offset + 8 <= end {
                let id = fourCC(offset), size = Int(u32(offset + 4)), body = offset + 8
                guard body + size <= end else { return }
                if id == "LIST" || id == "RIFF" { try walk(body + 4, body + size) }
                else if id == "strh", size >= 32 {
                    kinds.append(fourCC(body))
                    let scale = Double(u32(body + 20)), rate = Double(u32(body + 24))
                    if kinds.last == "vids", scale > 0, rate > 0 { contents.fps = rate / scale }
                } else if id == "strf", kinds.last == "vids", size >= 12 {
                    contents.width = Int(Int32(bitPattern: u32(body + 4)))
                    contents.height = abs(Int(Int32(bitPattern: u32(body + 8))))
                } else if id == "strf", kinds.last == "auds" {
                    guard size >= 16, u16(body) == 1, u16(body + 14) == 16 else {
                        throw LocalModelError("The generated soundtrack is not 16-bit PCM.")
                    }
                    let track = Soundtrack(sampleRate: Int(u32(body + 4)), channels: u16(body + 2))
                    guard track.sampleRate > 0, track.sampleRate <= Int(Int32.max), (1...2).contains(track.channels),
                          u16(body + 12) == track.bytesPerFrame else {
                        throw LocalModelError("The generated soundtrack format is invalid.")
                    }
                    contents.soundtrack = track
                } else if let stream = Int(id.prefix(2)), kinds.indices.contains(stream), kinds[stream] == "vids", id.hasSuffix("dc") || id.hasSuffix("db") {
                    contents.frames.append(Data(bytes[body..<body + size]))
                } else if let stream = Int(id.prefix(2)), kinds.indices.contains(stream), kinds[stream] == "auds", id.hasSuffix("wb") {
                    contents.soundtrack?.pcm.append(contentsOf: bytes[body..<body + size])
                }
                offset = body + size + (size & 1)
            }
        }
        try walk(12, bytes.count)
        guard !contents.frames.isEmpty else { throw LocalModelError("The generated video has no frames.") }
        if let track = contents.soundtrack, track.pcm.isEmpty || track.pcm.count % track.bytesPerFrame != 0 {
            throw LocalModelError("The generated soundtrack is missing or incomplete.")
        }
        return contents
    }

    /// The CLI writes a small MJPEG preview or, for a single image, appends .png to the requested path.
    static func previewFrame(at url: URL, previous: Data?) async -> Data? {
        // sd-cli prints the step before replacing the preview file. Read on the display task so the pipe keeps draining.
        for _ in 0..<8 {
            guard !Task.isCancelled else { break }
            let picture: Data?
            if let data = try? Data(contentsOf: url), let preview = try? parse(data) {
                picture = preview.frames[preview.frames.count / 2]
            } else {
                picture = try? Data(contentsOf: url.appendingPathExtension("png"))
            }
            if let picture, !picture.isEmpty, picture != previous { return picture }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return previous
    }

    typealias FrameProgress = @Sendable (_ written: Int, _ total: Int, _ frame: Data) -> Void

    static func convert(avi: URL, to mp4: URL, fps: Int, progress: @escaping FrameProgress) async throws {
        let contents = try parse(Data(contentsOf: avi, options: .mappedIfSafe))
        try await Task.detached(priority: .userInitiated) { try write(contents, fps: Double(fps), to: mp4, progress: progress) }.value
    }

    /// Streams frames produced on demand straight into an H.264 MP4 without materializing the full clip or an AVI file.
    static func write(width: Int, height: Int, frameCount: Int, fps: Double, to url: URL,
                      includePreviewData: Bool = false,
                      nextFrame: (Int) throws -> CGImage,
                      progress: FrameProgress = { _, _, _ in }) throws {
        guard width > 0, height > 0, frameCount > 0 else {
            throw LocalModelError("The generated video has no frames.")
        }
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else {
            throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
        }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))

        for index in 0 ..< frameCount {
            try MLXCancellation.check()
            while !input.isReadyForMoreMediaData {
                try MLXCancellation.check()
                guard writer.status == .writing else {
                    throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard writer.status == .writing else {
                throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
            }
            let image = try nextFrame(index)
            guard let pool = adaptor.pixelBufferPool else {
                throw LocalModelError("Could not write the MP4.")
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                throw LocalModelError("Could not write the MP4.")
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTimeMultiply(duration, multiplier: Int32(index))) else {
                throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
            }
            let preview = includePreviewData ? (LocalFrames.jpeg(image) ?? Data()) : Data()
            progress(index + 1, frameCount, preview)
        }

        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.endSession(atSourceTime: CMTimeMultiply(duration, multiplier: Int32(frameCount)))
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
        }
    }

    static func write(_ contents: Contents, fps: Double, to url: URL, progress: FrameProgress = { _, _, _ in }) throws {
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
        let audio = try contents.soundtrack.map { track in
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(track.sampleRate),
                                             channels: AVAudioChannelCount(track.channels), interleaved: true) else {
                throw LocalModelError("Could not read the generated soundtrack.")
            }
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: track.sampleRate,
                AVNumberOfChannelsKey: track.channels, AVEncoderBitRateKey: 64_000 * track.channels
            ], sourceFormatHint: format.formatDescription)
            guard writer.canAdd(audioInput) else { throw LocalModelError("Could not add the soundtrack to the MP4.") }
            writer.add(audioInput)
            return (track: track, input: audioInput, format: format.formatDescription)
        }
        guard writer.startWriting() else { throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))
        let audioFrames = audio.map {
            min($0.track.pcm.count / $0.track.bytesPerFrame, images.count * $0.track.sampleRate / Int(duration.timescale))
        } ?? 0
        if audioFrames == 0 { audio?.input.markAsFinished() }
        var videoPosition = 0
        var audioPosition = 0
        func appendFrame(_ index: Int) throws {
            guard let pool = adaptor.pixelBufferPool else { throw LocalModelError("Could not write the MP4.") }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw LocalModelError("Could not write the MP4.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.draw(images[index], in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTimeMultiply(duration, multiplier: Int32(index))) else {
                throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")")
            }
        }
        // A writer may wait for the other track before accepting more samples. Keep feeding either input that is ready.
        while videoPosition < images.count || audioPosition < audioFrames {
            guard writer.status == .writing else { throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")") }
            var madeProgress = false
            if videoPosition < images.count, input.isReadyForMoreMediaData {
                try appendFrame(videoPosition)
                videoPosition += 1
                progress(videoPosition, images.count, contents.frames[videoPosition - 1])
                if videoPosition == images.count { input.markAsFinished() }
                madeProgress = true
            }
            if let audio, audioPosition < audioFrames, audio.input.isReadyForMoreMediaData {
                let end = min(audioFrames, audioPosition + 1024)
                let samples = try audioBuffer(audio.track, format: audio.format, frames: audioPosition..<end)
                guard audio.input.append(samples) else {
                    throw LocalModelError("Could not write the soundtrack: \(writer.error?.localizedDescription ?? "")")
                }
                audioPosition = end
                if audioPosition == audioFrames { audio.input.markAsFinished() }
                madeProgress = true
            }
            if !madeProgress { Thread.sleep(forTimeInterval: 0.005) }
        }
        let done = DispatchSemaphore(value: 0)
        writer.endSession(atSourceTime: CMTimeMultiply(duration, multiplier: Int32(images.count)))
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw LocalModelError("Could not write the MP4: \(writer.error?.localizedDescription ?? "")") }
    }

    private static func audioBuffer(_ track: Soundtrack, format: CMAudioFormatDescription, frames: Range<Int>) throws -> CMSampleBuffer {
        let length = frames.count * track.bytesPerFrame
        var block: CMBlockBuffer?
        let error = LocalModelError("Could not encode the generated soundtrack.")
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                                customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0,
                                                blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { throw error }
        let status = try track.pcm.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { throw error }
            return CMBlockBufferReplaceDataBytes(with: start.advanced(by: frames.lowerBound * track.bytesPerFrame),
                                                 blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        var sample: CMSampleBuffer?
        let time = CMTime(value: Int64(frames.lowerBound), timescale: Int32(track.sampleRate))
        guard status == kCMBlockBufferNoErr,
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                 sampleCount: frames.count, presentationTimeStamp: time,
                                                                 packetDescriptions: nil, sampleBufferOut: &sample) == noErr,
              let sample else { throw error }
        return sample
    }

    /// Build one scene asset from sequential local shots, including any generated soundtrack.
    @MainActor static func assembleScene(_ plan: MLXSceneVideoPlan, startFrame: Data?, continueFromLastFrame: Bool,
                                         willJoin: () -> Void = {},
                                         generate: (Int, MLXSceneVideoPlan.Shot, Data?) async throws -> Data) async throws -> Data {
        let work = FileManager.default.temporaryDirectory.appending(path: "LyricScene-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let composition = AVMutableComposition()
        let fps = CMTimeScale(plan.fps)
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw LocalModelError("Could not create the scene's video track.")
        }
        var audio: AVMutableCompositionTrack?
        var position = CMTime.zero
        var frame = startFrame
        for (index, shot) in plan.shots.enumerated() {
            try Task.checkCancellation()
            let data = try await generate(index, shot, frame)
            try Task.checkCancellation()
            let file = work.appending(path: "shot-\(index).mp4")
            try data.write(to: file)
            let asset = AVURLAsset(url: file)
            let duration = CMTime(value: Int64(shot.frames), timescale: fps)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw LocalModelError("Shot \(index + 1) has no video track.")
            }
            let available = try await track.load(.timeRange)
            guard available.duration >= duration else {
                throw LocalModelError("Shot \(index + 1) is shorter than its part of the scene.")
            }
            let range = CMTimeRange(start: available.start, duration: duration)
            if index == 0 { video.preferredTransform = try await track.load(.preferredTransform) }
            try video.insertTimeRange(range, of: track, at: position)
            if let sound = try await asset.loadTracks(withMediaType: .audio).first {
                let audible = range.intersection(try await sound.load(.timeRange))
                if audible.isValid, !audible.isEmpty {
                    if audio == nil { audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
                    guard let audio else { throw LocalModelError("Could not create the scene's audio track.") }
                    try audio.insertTimeRange(audible, of: sound, at: position + (audible.start - range.start))
                }
            }
            position = position + duration

            if continueFromLastFrame, index + 1 < plan.shots.count {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let lastTime = range.end - CMTime(value: 1, timescale: fps)
                frame = try await LocalFrames.png(generator.image(at: lastTime).image)
            }
        }
        try Task.checkCancellation()
        willJoin()
        let output = work.appending(path: "scene.mp4")
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw LocalModelError("Could not assemble the scene's video.")
        }
        try await session.export(to: output, as: .mp4)
        try Task.checkCancellation()
        let asset = AVURLAsset(url: output)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.timeRange).duration >= position else {
            throw LocalModelError("The assembled video does not cover the whole scene.")
        }
        return try Data(contentsOf: output)
    }

    /// What the app reads back from a clip: decoded size, frame count, rate, and samples of its frames.
    struct Inspection: Sendable {
        var width: Int; var height: Int; var frames: Int; var fps: Double
        var first: LocalFrames.Samples; var last: LocalFrames.Samples
        /// The largest change between neighbouring frames, 0–1.
        var largestStep: Double
        var hasAudio = false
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
        let hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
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
        return Inspection(width: Int(size.width), height: Int(size.height), frames: count, fps: rate, first: first, last: last,
                          largestStep: largestStep, hasAudio: hasAudio)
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
    /// Default check sizes for images and video.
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
            guard let mapping = record.mapping else { throw LocalModelError("The model has no engine settings.") }
            let isMiniMax = mapping.videoFormat == .miniMaxH3
            let isLTXMLX = mapping.engine == .mlx && mapping.mlx?.recipe.architecture == .ltxVideoDistilled
            let (width, height, frames) = isMiniMax ? (384, 224, 22)
                : (isLTXMLX ? (512, 320, 25) : (clipSize.width, clipSize.height, clipFrames))
            let size = mapping.videoParameters(width: width, height: height, frames: frames, fps: nil)
            let prompt = isMiniMax
                ? "A bright red ball rolls across a white table, making a soft rolling sound. Static camera."
                : "a red ball rolling across a white table"
            let clip = try await LocalGeneration.video(record.ref, prompt: prompt, width: width, height: height,
                                                       frames: frames, seed: seed, checking: true) { status($0.label) }
            let inspection = try await EngineVideo.inspect(clip.mp4)
            if let problem = EngineVideo.problem(inspection, width: size.width, height: size.height, frames: size.frames, fps: size.fps) {
                throw LocalModelError(problem)
            }
            if isMiniMax, !inspection.hasAudio {
                throw LocalModelError("The test clip is missing its generated soundtrack.")
            }
            guard inspection.first.dominance(0) > 0.002 || inspection.last.dominance(0) > 0.002 else {
                throw LocalModelError("The test clip does not show the requested red subject.")
            }
            var peak = clip.peakMemory
            // Verify first-frame conditioning when the MLX video mapping declares `.startFrame`.
            if mapping.engine == .mlx, mapping.inputs.contains(.startFrame) {
                status("Checking first-frame video conditioning…")
                let startFrame = try LocalFrames.syntheticFrame(layout: 0, width: size.width, height: size.height)
                let startSamples = try LocalFrames.Samples(png: startFrame)
                let guidedClip = try await LocalGeneration.video(record.ref, prompt: "the red ball rolls smoothly to the right across the table",
                                                                 width: size.width, height: size.height, frames: size.frames,
                                                                 seed: seed, startFrame: startFrame, checking: true) { status($0.label) }
                peak = max(peak, guidedClip.peakMemory)
                let guided = try await EngineVideo.inspect(guidedClip.mp4)
                if let problem = EngineVideo.problem(guided, width: size.width, height: size.height, frames: size.frames, fps: size.fps) {
                    throw LocalModelError("Start-frame check failed: \(problem)")
                }
                let similarity = guided.first.similarity(to: startSamples)
                guard similarity > 0.35 else {
                    throw LocalModelError("Start-frame conditioning ignored the first frame (similarity \(String(format: "%.2f", similarity))).")
                }
            }
            return peak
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

/// Offline verification for downloaded external MLX packages: file integrity, JSON configs,
/// safetensors headers & bounds, shard indexes, quantization metadata, symlinked folder layout,
/// and local external runtime detection.
enum ExternalMLXPackageCheck {
    static let version = "2"

    struct Summary: Equatable, Sendable {
        var fileCount: Int
        var shardCount: Int
        var tensorCount: Int
        var quantizedTensorCount: Int
        var quantizationSummary: String?
        var configFiles: [String]
        var runtime: ExternalMLXCheckResult.RuntimeStatus
        var sample: ExternalMLXCheckResult.SampleResult?
    }

    struct SampleRequest: Sendable {
        var package: ExternalMLXPackage
        var layoutFolder: URL
        var runtime: ExternalMLXCheckResult.RuntimeStatus
        var destinationURL: URL
    }

    typealias SampleGenerator = @Sendable (
        _ request: SampleRequest,
        _ status: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalMLXCheckResult.SampleResult

    private struct DeclaredQuantization: Sendable {
        var groupSize: Int?
        var bits: Set<Int> = []
        var layerCounts: [Int: Int]?
        var sourcePath: String
    }

    private static let dtypeByteSizes: [String: UInt64] = [
        "F32": 4, "F16": 2, "BF16": 2,
        "U32": 4, "U16": 2, "U8": 1,
        "I64": 8, "I32": 4, "I16": 2, "I8": 1,
        "BOOL": 1, "F8_E4M3": 1, "F8_E5M2": 1,
    ]
    private static let supportedQuantBits = [2, 3, 4, 6, 8]
    private static let supportedGroupSizes = [32, 64, 128]
    private static let quantizationConfigNames: Set<String> = [
        "config.json", "quant_config.json", "quantization_config.json",
        "model_index.json", "mflux_model.json", "shuttrr.json",
    ]

    static func detectRuntime(for package: ExternalMLXPackage) async -> ExternalMLXCheckResult.RuntimeStatus {
        await detectRuntime(for: package, managedRoot: ExternalMLXRuntimeInstaller.defaultRoot)
    }

    static func detectRuntime(
        for package: ExternalMLXPackage,
        managedRoot: URL
    ) async -> ExternalMLXCheckResult.RuntimeStatus {
        let fm = FileManager.default
        if let spec = package.runtimeInstall,
           let managed = ExternalMLXRuntimeInstaller.managedLocation(for: spec, in: managedRoot) {
            return .init(name: package.runtime, installed: true, location: managed.path)
        }
        if let appName = package.runtimeAppName {
            let candidates = [
                URL(filePath: "/Applications").appending(path: appName),
                fm.homeDirectoryForCurrentUser.appending(path: "Applications").appending(path: appName),
            ]
            for url in candidates where fm.fileExists(atPath: url.path) {
                return .init(name: package.runtime, installed: true, location: url.path)
            }
        }
        for binary in package.runtimeBinaries {
            if let path = await ShellEnvironment.shared.findBinary(named: binary) {
                if let spec = package.runtimeInstall, ExternalMLXRuntimeInstaller.isManagedLocation(path, for: spec, in: managedRoot) {
                    continue
                }
                return .init(name: package.runtime, installed: true, location: path)
            }
        }
        return .init(name: package.runtime, installed: false, location: nil)
    }

    static func run(
        record: LocalModelRecord,
        package: ExternalMLXPackage,
        sources: [String: URL],
        layoutRoot: URL,
        layoutFolder: URL,
        sampleDestination: URL? = nil,
        detectRuntime: @escaping @Sendable (ExternalMLXPackage) async -> ExternalMLXCheckResult.RuntimeStatus = Self.detectRuntime,
        sampleGenerator: @escaping SampleGenerator = { request, status in
            try await Self.generateSample(request, status: status)
        },
        status: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> Summary {
        let files = record.files
        let inspection = try await Task.detached(priority: .userInitiated) {
            try inspectOffline(
                files: files,
                package: package,
                sources: sources,
                layoutRoot: layoutRoot,
                layoutFolder: layoutFolder,
                status: status
            )
        }.value
        try Task.checkCancellation()
        status("Checking \(package.runtime) on this Mac…")
        let runtime = await detectRuntime(package)
        try Task.checkCancellation()

        let sample: ExternalMLXCheckResult.SampleResult?
        if let sampleDestination {
            let kindLabel = package.sampleKind == .video ? "video" : "image"
            if runtime.installed {
                status("Generating sample \(kindLabel) with \(package.runtime)…")
                do {
                    sample = try await sampleGenerator(
                        SampleRequest(
                            package: package,
                            layoutFolder: layoutFolder,
                            runtime: runtime,
                            destinationURL: sampleDestination
                        ),
                        status
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    sample = .init(state: .failed, kind: package.sampleKind, reason: error.localizedDescription)
                }
            } else {
                sample = .init(
                    state: .skipped,
                    kind: package.sampleKind,
                    reason: "Install \(package.runtime) on this Mac to generate a sample \(kindLabel)."
                )
            }
        } else {
            sample = nil
        }

        return Summary(
            fileCount: inspection.fileCount,
            shardCount: inspection.shardCount,
            tensorCount: inspection.tensorCount,
            quantizedTensorCount: inspection.quantizedTensorCount,
            quantizationSummary: inspection.quantizationSummary,
            configFiles: inspection.configFiles,
            runtime: runtime,
            sample: sample
        )
    }

    static func generateSample(
        _ request: SampleRequest,
        commandRunner: @escaping ExternalMLXRuntimeInstaller.CommandRunner = ExternalMLXRuntimeInstaller.defaultRunCommand,
        environmentProvider: @escaping ExternalMLXRuntimeInstaller.EnvironmentProvider = { await ShellEnvironment.shared.environment() },
        status: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> ExternalMLXCheckResult.SampleResult {
        let package = request.package
        let kind = package.sampleKind
        let kindLabel = kind == .video ? "video" : "image"
        guard request.runtime.installed, let runtimeLocation = request.runtime.location else {
            return .init(
                state: .skipped,
                kind: kind,
                reason: "Install \(package.runtime) on this Mac to generate a sample \(kindLabel)."
            )
        }
        if runtimeLocation.hasSuffix(".app") {
            return .init(
                state: .skipped,
                kind: kind,
                reason: "\(package.runtime) runs through its desktop app. Open \(URL(filePath: runtimeLocation).lastPathComponent) to generate a sample \(kindLabel) with these weights."
            )
        }

        let fm = FileManager.default
        let started = Date()
        let tempDir = fm.temporaryDirectory.appending(path: "lyric-ext-sample-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        var env = await environmentProvider()
        env["PYTHONUNBUFFERED"] = "1"

        let executable: String
        let arguments: [String]
        let tempOutput: URL

        switch package.runtime {
        case "minimax-h3-mlx":
            guard fm.isExecutableFile(atPath: runtimeLocation) else {
                throw LocalModelError("The \(package.runtime) launcher at \(runtimeLocation) is not executable. Reinstall it from Manage….")
            }
            tempOutput = tempDir.appending(path: "sample.mp4")
            executable = runtimeLocation
            arguments = try miniMaxArguments(
                package: package, layout: request.layoutFolder, output: tempOutput,
                prompt: "A bright red ball rolls smoothly across a clean white table, studio lighting.",
                width: 256, height: 160, duration: 0.9, steps: 4, seed: 1234
            )

        case "mlx-vlm":
            let resolvedExec = resolveMLXVLMExecutable(from: runtimeLocation)
            guard fm.isExecutableFile(atPath: resolvedExec.executable) else {
                throw LocalModelError("The mlx-vlm executable at \(resolvedExec.executable) is not executable.")
            }
            tempOutput = tempDir.appending(path: "sample.png")
            executable = resolvedExec.executable
            arguments = resolvedExec.prefixArguments + [
                "--output-modality", "image",
                "--model", request.layoutFolder.path,
                "--prompt", "A bright red ceramic ball on a clean white table, studio lighting.",
                "--gen-kwargs", #"{"upsample_prompt":false}"#,
                "--size", "512x512",
                "--seed", "1234",
                "--output", tempOutput.path,
            ]

        case "mflux":
            guard fm.isExecutableFile(atPath: runtimeLocation) else {
                throw LocalModelError("The mflux executable at \(runtimeLocation) is not executable.")
            }
            tempOutput = tempDir.appending(path: "sample.png")
            executable = runtimeLocation
            arguments = [
                "--path", request.layoutFolder.path,
                "--prompt", "A bright red ball on a white table, studio photo.",
                "--width", "512",
                "--height", "512",
                "--steps", "4",
                "--seed", "1234",
                "--output", tempOutput.path,
            ]

        default:
            return .init(
                state: .skipped,
                kind: kind,
                reason: "Automatic sample \(kindLabel) generation is not configured for \(package.runtime)."
            )
        }

        status("Generating sample \(kindLabel) with \(package.runtime)…")
        let result = try await commandRunner(executable, arguments, env, tempDir) { chunk in
            if let progressLine = Self.parseSampleProgressLine(chunk, kindLabel: kindLabel) {
                status(progressLine)
            }
        }
        try Task.checkCancellation()

        guard result.exitCode == 0 else {
            let tail = Self.lastOutputLine(result.output)
            let suffix = tail.isEmpty ? "" : " \(tail)"
            throw LocalModelError("\(package.runtime) exited with status \(result.exitCode) while generating the sample \(kindLabel).\(suffix)")
        }

        try fm.createDirectory(at: request.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if kind == .video {
            status("Verifying sample video…")
            let (_, inspection) = try await videoOutput(at: tempOutput, runtime: package.runtime)
            try? fm.removeItem(at: request.destinationURL)
            try fm.moveItem(at: tempOutput, to: request.destinationURL)
            return .init(
                state: .passed,
                kind: .video,
                outputPath: request.destinationURL.path,
                width: inspection.width,
                height: inspection.height,
                frameCount: inspection.frames,
                fps: inspection.fps,
                hasAudio: inspection.hasAudio,
                seconds: Date().timeIntervalSince(started),
                reason: nil
            )
        } else {
            status("Verifying sample image…")
            guard fm.fileExists(atPath: tempOutput.path) else {
                throw LocalModelError("\(package.runtime) finished without writing a sample image.")
            }
            let data = try Data(contentsOf: tempOutput, options: .mappedIfSafe)
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw LocalModelError("The generated sample image could not be decoded.")
            }
            let samples = try LocalFrames.Samples(image)
            guard samples.contrast > 0.01 else {
                throw LocalModelError("The generated sample image is blank.")
            }
            try? fm.removeItem(at: request.destinationURL)
            try fm.moveItem(at: tempOutput, to: request.destinationURL)
            return .init(
                state: .passed,
                kind: .image,
                outputPath: request.destinationURL.path,
                width: image.width,
                height: image.height,
                frameCount: nil,
                fps: nil,
                hasAudio: nil,
                seconds: Date().timeIntervalSince(started),
                reason: nil
            )
        }
    }

    static func miniMaxArguments(package: ExternalMLXPackage, layout: URL, output: URL, prompt: String,
                                 width: Int, height: Int, duration: Double, steps: Int, seed: Int, startFrame: URL? = nil) throws -> [String] {
        guard let checkpoint = package.checkpoint else {
            throw LocalModelError("The MiniMax video package is missing its checkpoint configuration.")
        }
        let companion = layout.appending(path: checkpoint.directory, directoryHint: .isDirectory)
        var arguments = ["-o", output.path, "-c", companion.path, "-t", layout.path, "-d", String(duration),
                         "-s", String(steps), "--width", String(width), "--height", String(height), "--seed", String(seed)]
        if let startFrame { arguments += ["--image", startFrame.path, "--anchor", "first"] }
        return arguments + ["--", prompt]
    }

    static func videoOutput(at output: URL, runtime: String) async throws -> (Data, EngineVideo.Inspection) {
        let fm = FileManager.default
        let framesDir = output.deletingPathExtension()
        if fm.fileExists(atPath: framesDir.path) {
            // The runtime writes frames and a WAV when ffmpeg cannot produce the MP4.
            let wav = output.deletingPathExtension().appendingPathExtension("wav")
            try? fm.removeItem(at: output)
            if fm.fileExists(atPath: wav.path) {
                let silentVideo = output.deletingLastPathComponent().appending(path: "frames.mp4")
                try assembleMP4FromFrameDirectory(framesDir, to: silentVideo, fps: 24)
                try await MotionVideoEngine.addAudio(wav, to: silentVideo, output: output)
            } else {
                try assembleMP4FromFrameDirectory(framesDir, to: output, fps: 24)
            }
        }
        guard fm.fileExists(atPath: output.path) else {
            throw LocalModelError("\(runtime) finished without writing a video.")
        }
        let mp4 = try Data(contentsOf: output, options: .mappedIfSafe)
        let inspection = try await EngineVideo.inspect(mp4)
        guard inspection.frames >= 1, inspection.width > 0, inspection.height > 0 else {
            throw LocalModelError("The generated video has no readable frames.")
        }
        guard inspection.first.contrast > 0.01 || inspection.last.contrast > 0.01 else {
            throw LocalModelError("The generated video is blank.")
        }
        return (mp4, inspection)
    }

    private static func resolveMLXVLMExecutable(from location: String) -> (executable: String, prefixArguments: [String]) {
        let url = URL(filePath: location)
        if url.lastPathComponent == "mlx_vlm.generate" {
            return (location, [])
        }
        let sibling = url.deletingLastPathComponent().appending(path: "mlx_vlm.generate")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return (sibling.path, [])
        }
        if url.lastPathComponent.hasPrefix("python") {
            return (location, ["-m", "mlx_vlm.generate"])
        }
        return (location, [])
    }

    private static func assembleMP4FromFrameDirectory(_ framesDir: URL, to destination: URL, fps: Double) throws {
        let fm = FileManager.default
        let pngs = ((try? fm.contentsOfDirectory(at: framesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !pngs.isEmpty else {
            throw LocalModelError("No sample video frames were produced.")
        }
        let images: [CGImage] = try pngs.map { url in
            let data = try Data(contentsOf: url)
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw LocalModelError("Could not decode generated frame \(url.lastPathComponent).")
            }
            return image
        }
        try EngineVideo.write(
            width: images[0].width,
            height: images[0].height,
            frameCount: images.count,
            fps: fps,
            to: destination,
            nextFrame: { images[$0] }
        )
    }

    private static func parseSampleProgressLine(_ chunk: String, kindLabel: String) -> String? {
        let lines = chunk
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines.reversed() {
            let lower = line.lowercased()
            if lower.contains("step ") {
                return "Generating sample \(kindLabel) · \(String(line.prefix(64)))"
            }
            if lower.contains("loading ") || lower.contains("text encoder") || lower.contains("transformer") || lower.contains("video vae") || lower.contains("audio vae") || lower.contains("adaln") {
                return "Sample \(kindLabel) · \(String(line.prefix(64)))"
            }
        }
        return nil
    }

    static func lastOutputLine(_ output: String) -> String {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return "" }
        return String(last.prefix(240))
    }

    private struct OfflineInspection: Sendable {
        var fileCount: Int
        var shardCount: Int
        var tensorCount: Int
        var quantizedTensorCount: Int
        var quantizationSummary: String?
        var configFiles: [String]
    }

    private static func inspectOffline(
        files: [LocalModelFile],
        package: ExternalMLXPackage,
        sources: [String: URL],
        layoutRoot: URL,
        layoutFolder: URL,
        status: @Sendable (String) -> Void
    ) throws -> OfflineInspection {
        let fm = FileManager.default
        guard !files.isEmpty else {
            throw LocalModelError("The MLX package lists no files.")
        }

        // 1. Verify file paths, blob presence, integrity markers, and symlinked MLX folder layout.
        status("Verifying \(files.count) files and MLX layout…")
        var layoutIsDir: ObjCBool = false
        guard fm.fileExists(atPath: layoutFolder.path, isDirectory: &layoutIsDir), layoutIsDir.boolValue else {
            throw LocalModelError("The MLX model folder is missing.")
        }
        for file in files {
            try Task.checkCancellation()
            guard MLXManifestValidator.isSafeRelativePath(file.path) else {
                throw LocalModelError("Unsafe model file path: \(file.path)")
            }
            guard let blobURL = sources[file.path], fm.fileExists(atPath: blobURL.path) else {
                throw LocalModelError("\(file.path) is missing.")
            }
            guard IntegrityMarker.matches(blobURL, key: file.integrityKey, expectedSize: file.size) else {
                throw LocalModelError("\(file.path) changed on disk since it was verified.")
            }
            let linkURL = layoutRoot.appending(path: file.path)
            guard fm.fileExists(atPath: linkURL.path), fm.isReadableFile(atPath: linkURL.path) else {
                throw LocalModelError("The MLX layout link for \(file.path) is missing or unreadable.")
            }
            let resolvedLink = linkURL.resolvingSymlinksInPath().standardizedFileURL
            let resolvedBlob = blobURL.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedLink == resolvedBlob else {
                throw LocalModelError("The MLX layout link for \(file.path) does not point to its verified blob.")
            }
        }

        let shardFiles = files.filter { $0.path.lowercased().hasSuffix(".safetensors") }.sorted { $0.path < $1.path }
        guard !shardFiles.isEmpty else {
            throw LocalModelError("No .safetensors weight files were found in this package.")
        }
        if let dir = package.directory {
            let prefix = dir + "/"
            guard shardFiles.contains(where: { $0.path.hasPrefix(prefix) }) else {
                throw LocalModelError("No .safetensors weight files were found inside \(dir)/.")
            }
        }

        // 2. Validate package JSON syntax and read quantization settings from model configs.
        let indexFiles = files.filter { $0.path.lowercased().hasSuffix(".safetensors.index.json") }.sorted { $0.path < $1.path }
        let jsonConfigFiles = files.filter {
            let lower = $0.path.lowercased()
            return lower.hasSuffix(".json") && !lower.hasSuffix(".safetensors.index.json")
        }.sorted { $0.path < $1.path }

        var quantByDir: [String: DeclaredQuantization] = [:]
        if !jsonConfigFiles.isEmpty {
            status("Checking \(jsonConfigFiles.count) JSON config \(jsonConfigFiles.count == 1 ? "file" : "files")…")
        }
        for file in jsonConfigFiles {
            try Task.checkCancellation()
            guard let url = sources[file.path] else { throw LocalModelError("\(file.path) is missing.") }
            let json: Any
            do {
                json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            } catch {
                throw LocalModelError("\(file.path) is not valid JSON.")
            }
            // Tokenizer vocabularies can contain tokens named "bits" with integer IDs.
            let fileName = (file.path as NSString).lastPathComponent.lowercased()
            if quantizationConfigNames.contains(fileName), let declared = try parseDeclaredQuantization(json, path: file.path) {
                let dir = (file.path as NSString).deletingLastPathComponent
                if let existing = quantByDir[dir] {
                    // Prefer dedicated quant_config.json over generic config.json when both exist in the same folder.
                    let isDedicated = fileName.contains("quant")
                    let existingDedicated = (existing.sourcePath as NSString).lastPathComponent.lowercased().contains("quant")
                    if isDedicated || !existingDedicated {
                        quantByDir[dir] = mergeDeclaredQuantization(primary: declared, fallback: existing)
                    } else {
                        quantByDir[dir] = mergeDeclaredQuantization(primary: existing, fallback: declared)
                    }
                } else {
                    quantByDir[dir] = declared
                }
            }
        }

        // 3. Parse every safetensors header, verify dtypes, shapes, exact byte lengths, file bounds, and duplicates per component directory.
        var shardEntriesByPath: [String: [String: SafetensorsFile.Entry]] = [:]
        var dirTensors: [String: [String: SafetensorsFile.Entry]] = [:]
        var dirTensorOrigin: [String: [String: String]] = [:]
        var dirShards: [String: [String]] = [:]
        var totalTensors = 0
        var floatDTypeCounts: [String: Int] = [:]

        for (index, file) in shardFiles.enumerated() {
            try Task.checkCancellation()
            status("Checking safetensors shard \(index + 1) of \(shardFiles.count)…")
            guard let url = sources[file.path] else { throw LocalModelError("\(file.path) is missing.") }
            guard let sizeNum = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber else {
                throw LocalModelError("Could not read file size for \(file.path).")
            }
            let fileSize = sizeNum.uint64Value
            let entries: [SafetensorsFile.Entry]
            do {
                entries = try SafetensorsFile.entries(url)
            } catch {
                throw LocalModelError("Weight shard \(file.path) has an invalid safetensors header: \(error.localizedDescription)")
            }
            guard !entries.isEmpty else {
                throw LocalModelError("Weight shard \(file.path) contains no tensors.")
            }

            let dir = (file.path as NSString).deletingLastPathComponent
            dirShards[dir, default: []].append(file.path)
            var shardMap: [String: SafetensorsFile.Entry] = [:]
            for entry in entries {
                guard let elemSize = dtypeByteSizes[entry.dtype] else {
                    throw LocalModelError("Tensor \(entry.name) in \(file.path) uses unsupported dtype \(entry.dtype).")
                }
                let expectedBytes = try expectedTensorBytes(shape: entry.shape, elementBytes: elemSize, tensor: entry.name, shard: file.path)
                guard entry.length == expectedBytes else {
                    throw LocalModelError("Tensor \(entry.name) in \(file.path) has byte size \(entry.length) instead of \(expectedBytes).")
                }
                let (endOffset, overflow) = entry.offset.addingReportingOverflow(entry.length)
                guard !overflow, endOffset <= fileSize else {
                    throw LocalModelError("Weight shard \(file.path) is truncated: tensor \(entry.name) extends past the end of the file.")
                }
                if let existingShard = dirTensorOrigin[dir]?[entry.name] {
                    throw LocalModelError("Duplicate tensor \(entry.name) found in both \(existingShard) and \(file.path).")
                }
                dirTensorOrigin[dir, default: [:]][entry.name] = file.path
                dirTensors[dir, default: [:]][entry.name] = entry
                shardMap[entry.name] = entry
                totalTensors += 1
                if ["BF16", "F16", "F32"].contains(entry.dtype) {
                    floatDTypeCounts[entry.dtype, default: 0] += 1
                }
            }
            shardEntriesByPath[file.path] = shardMap
        }

        // 4. Validate every safetensors shard index file against parsed shard headers.
        for indexFile in indexFiles {
            try Task.checkCancellation()
            status("Checking shard index \(indexFile.path)…")
            guard let url = sources[indexFile.path] else { throw LocalModelError("\(indexFile.path) is missing.") }
            let json: Any
            do {
                json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            } catch {
                throw LocalModelError("Shard index \(indexFile.path) is not valid JSON.")
            }
            guard let dict = json as? [String: Any],
                  let weightMap = dict["weight_map"] as? [String: String],
                  !weightMap.isEmpty else {
                throw LocalModelError("Shard index \(indexFile.path) has an invalid weight_map.")
            }
            let indexDir = (indexFile.path as NSString).deletingLastPathComponent
            let shardsInDir = Set(dirShards[indexDir] ?? [])
            var referencedShards = Set<String>()
            for (tensorName, shardFilename) in weightMap {
                guard MLXManifestValidator.isSafeRelativePath(shardFilename) else {
                    throw LocalModelError("Shard index \(indexFile.path) contains an unsafe shard path “\(shardFilename)” for tensor \(tensorName).")
                }
                let fullShardPath = indexDir.isEmpty ? shardFilename : "\(indexDir)/\(shardFilename)"
                guard let shardTensors = shardEntriesByPath[fullShardPath] else {
                    throw LocalModelError("Shard index \(indexFile.path) references missing shard \(fullShardPath) for tensor \(tensorName).")
                }
                referencedShards.insert(fullShardPath)
                guard shardTensors[tensorName] != nil else {
                    throw LocalModelError("Shard index \(indexFile.path) maps tensor \(tensorName) to \(fullShardPath), but that shard does not contain it.")
                }
            }
            for shardPath in shardsInDir.sorted() where !referencedShards.contains(shardPath) {
                throw LocalModelError("Weight shard \(shardPath) is not referenced by shard index \(indexFile.path).")
            }
        }

        // 5. Verify MLX quantized tensor pairing, shapes, and declared quantization counts.
        status("Checking quantization metadata…")
        var totalQuantized = 0
        var allDiscoveredBits = Set<Int>()
        var allDiscoveredGroupSizes = Set<Int>()

        for dir in dirTensors.keys.sorted() {
            try Task.checkCancellation()
            // FL2VA is the original full-precision checkpoint. The transformer's MLX recipe applies only to its own weights.
            if let checkpoint = package.checkpoint, dir.hasPrefix(checkpoint.directory + "/") { continue }
            let tensors = dirTensors[dir] ?? [:]
            let declared = quantByDir[dir] ?? package.directory.flatMap { quantByDir[$0] } ?? quantByDir[""]

            // Ensure no orphaned .scales or .biases without a matching .weight tensor.
            for name in tensors.keys.sorted() {
                if name.hasSuffix(".scales") {
                    let base = String(name.dropLast(".scales".count))
                    guard tensors[base + ".weight"] != nil else {
                        throw LocalModelError("Quantization tensor \(name) has no matching .weight tensor.")
                    }
                } else if name.hasSuffix(".biases") {
                    let base = String(name.dropLast(".biases".count))
                    guard tensors[base + ".weight"] != nil else {
                        throw LocalModelError("Quantization tensor \(name) has no matching .weight tensor.")
                    }
                }
            }

            var dirQuantizedCount = 0
            var dirCountsByBits: [Int: Int] = [:]
            let candidateGroups = declared?.groupSize.map { [$0] } ?? supportedGroupSizes

            for name in tensors.keys.sorted() {
                guard name.hasSuffix(".weight"), let entry = tensors[name], entry.dtype == "U32" else { continue }
                let base = String(name.dropLast(".weight".count))
                guard let scales = tensors[base + ".scales"], let biases = tensors[base + ".biases"] else {
                    throw LocalModelError("Quantized tensor \(name) is missing matching .scales or .biases.")
                }
                guard entry.shape.count >= 2,
                      scales.shape.count == entry.shape.count,
                      biases.shape == scales.shape,
                      Array(entry.shape.dropLast()) == Array(scales.shape.dropLast()),
                      let weightCols = entry.shape.last, weightCols > 0,
                      let scaleCols = scales.shape.last, scaleCols > 0 else {
                    throw LocalModelError("Quantized tensor \(name) has incompatible shape \(entry.shape) with scales \(scales.shape) and biases \(biases.shape).")
                }
                var matches: [(bits: Int, groupSize: Int)] = []
                for gs in candidateGroups {
                    for bits in supportedQuantBits {
                        if weightCols * 32 == scaleCols * gs * bits {
                            matches.append((bits, gs))
                        }
                    }
                }
                guard !matches.isEmpty else {
                    let gsNote = declared?.groupSize.map { " for group_size \($0)" } ?? ""
                    throw LocalModelError("Quantized tensor \(name) has incompatible shape \(entry.shape) with scales \(scales.shape)\(gsNote).")
                }
                let chosen = matches.first(where: { declared?.bits.contains($0.bits) == true })
                    ?? matches.first(where: { $0.groupSize == 64 })
                    ?? matches[0]
                dirQuantizedCount += 1
                totalQuantized += 1
                dirCountsByBits[chosen.bits, default: 0] += 1
                allDiscoveredBits.insert(chosen.bits)
                allDiscoveredGroupSizes.insert(chosen.groupSize)
            }

            if let expectedLayers = declared?.layerCounts, !expectedLayers.isEmpty, declared?.groupSize != nil {
                let expectedTotal = expectedLayers.values.reduce(0, +)
                guard dirQuantizedCount == expectedTotal else {
                    throw LocalModelError("\(declared?.sourcePath ?? "quant_config.json") declares \(expectedTotal) quantized layers, but \(dirQuantizedCount) were found.")
                }
                for (bits, expectedCount) in expectedLayers.sorted(by: { $0.key < $1.key }) {
                    let actualCount = dirCountsByBits[bits, default: 0]
                    guard actualCount == expectedCount else {
                        throw LocalModelError("\(declared?.sourcePath ?? "quant_config.json") declares \(expectedCount) \(bits)-bit layers, but \(actualCount) were found.")
                    }
                }
            }
        }

        let summaryText: String?
        if totalQuantized > 0 {
            let bitsPart = allDiscoveredBits.sorted().map { "\($0)-bit" }.joined(separator: " / ")
            let groupPart = allDiscoveredGroupSizes.count == 1 ? " (g\(allDiscoveredGroupSizes.first!))" : ""
            summaryText = "\(bitsPart) MLX\(groupPart)"
        } else if let dominant = floatDTypeCounts.max(by: { $0.value < $1.value })?.key {
            summaryText = "\(dominant) MLX"
        } else {
            summaryText = nil
        }

        return OfflineInspection(
            fileCount: files.count,
            shardCount: shardFiles.count,
            tensorCount: totalTensors,
            quantizedTensorCount: totalQuantized,
            quantizationSummary: summaryText,
            configFiles: jsonConfigFiles.map(\.path)
        )
    }

    private static func expectedTensorBytes(shape: [Int], elementBytes: UInt64, tensor: String, shard: String) throws -> UInt64 {
        var elements: UInt64 = 1
        for dim in shape {
            guard dim >= 0 else {
                throw LocalModelError("Tensor \(tensor) in \(shard) has a negative dimension.")
            }
            let (next, overflow) = elements.multipliedReportingOverflow(by: UInt64(dim))
            guard !overflow else {
                throw LocalModelError("Tensor \(tensor) in \(shard) has an invalid shape.")
            }
            elements = next
        }
        let (bytes, overflow) = elements.multipliedReportingOverflow(by: elementBytes)
        guard !overflow else {
            throw LocalModelError("Tensor \(tensor) in \(shard) has an invalid byte length.")
        }
        return bytes
    }

    private static func intValue(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let value = num.intValue
        return Double(value) == num.doubleValue ? value : nil
    }

    private static func parseDeclaredQuantization(_ json: Any, path: String) throws -> DeclaredQuantization? {
        guard let dict = json as? [String: Any] else { return nil }
        var declared = DeclaredQuantization(sourcePath: path)
        var found = false

        let nested = (dict["quantization"] as? [String: Any]) ?? (dict["quantization_config"] as? [String: Any])
        let source = nested ?? dict

        if let gs = intValue(source["group_size"]) ?? intValue(dict["group_size"]) {
            guard supportedGroupSizes.contains(gs) else {
                throw LocalModelError("\(path) declares unsupported quantization group_size \(gs).")
            }
            declared.groupSize = gs
            found = true
        }
        for key in ["bits", "adaln_bits", "quantize", "quantization_level"] {
            if let bits = intValue(source[key]) ?? intValue(dict[key]) {
                guard supportedQuantBits.contains(bits) else {
                    throw LocalModelError("\(path) declares unsupported \(bits)-bit quantization.")
                }
                declared.bits.insert(bits)
                found = true
            }
        }
        if let rawLayers = (source["quantized_layers"] as? [String: Any]) ?? (dict["quantized_layers"] as? [String: Any]) {
            var counts: [Int: Int] = [:]
            for (bitKey, rawCount) in rawLayers {
                guard let bits = Int(bitKey), supportedQuantBits.contains(bits),
                      let count = intValue(rawCount), count >= 0 else {
                    throw LocalModelError("\(path) has an invalid quantized_layers entry for “\(bitKey)”.")
                }
                counts[bits] = count
                declared.bits.insert(bits)
            }
            if !counts.isEmpty {
                declared.layerCounts = counts
                found = true
            }
        }
        return found ? declared : nil
    }

    private static func mergeDeclaredQuantization(primary: DeclaredQuantization, fallback: DeclaredQuantization) -> DeclaredQuantization {
        DeclaredQuantization(
            groupSize: primary.groupSize ?? fallback.groupSize,
            bits: primary.bits.union(fallback.bits),
            layerCounts: primary.layerCounts ?? fallback.layerCounts,
            sourcePath: primary.sourcePath
        )
    }
}


/// Downloads and installs external MLX runtimes (Python packages, GitHub MLX repos, or macOS app archives)
/// into LyricStudio's managed Application Support directory without mutating system Python.
@MainActor @Observable final class ExternalMLXRuntimeInstaller {
    static let shared = ExternalMLXRuntimeInstaller()

    nonisolated static let defaultRoot = URL.applicationSupportDirectory
        .appending(path: "LyricStudio/Runtimes", directoryHint: .isDirectory)

    enum Phase: Equatable {
        case idle
        case working(String)
        case failed(String)
    }

    struct CommandResult: Sendable {
        var exitCode: Int32
        var output: String
    }

    typealias CommandRunner = @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String],
        _ workingDirectory: URL?,
        _ onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> CommandResult

    typealias ArchiveDownloader = @Sendable (_ url: URL) async throws -> URL
    typealias EnvironmentProvider = @Sendable () async -> [String: String]
    typealias BinaryFinder = @Sendable (_ name: String) async -> String?

    let root: URL
    private(set) var phases: [String: Phase] = [:]
    private(set) var logs: [String: String] = [:]
    private(set) var installedRevision = 0
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let commandRunner: CommandRunner
    @ObservationIgnored private let downloader: ArchiveDownloader
    @ObservationIgnored private let environmentProvider: EnvironmentProvider
    @ObservationIgnored private let binaryFinder: BinaryFinder

    init(
        root: URL = defaultRoot,
        commandRunner: @escaping CommandRunner = ExternalMLXRuntimeInstaller.defaultRunCommand,
        downloader: @escaping ArchiveDownloader = ExternalMLXRuntimeInstaller.defaultDownloadArchive,
        environmentProvider: @escaping EnvironmentProvider = { await ShellEnvironment.shared.environment() },
        binaryFinder: @escaping BinaryFinder = { await ShellEnvironment.shared.findBinary(named: $0) }
    ) {
        self.root = root
        self.commandRunner = commandRunner
        self.downloader = downloader
        self.environmentProvider = environmentProvider
        self.binaryFinder = binaryFinder
    }

    func phase(for spec: ExternalMLXPackage.RuntimeInstallSpec) -> Phase {
        phases[spec.id] ?? .idle
    }

    func log(for spec: ExternalMLXPackage.RuntimeInstallSpec) -> String {
        logs[spec.id] ?? ""
    }

    func isWorking(for spec: ExternalMLXPackage.RuntimeInstallSpec) -> Bool {
        if case .working = phase(for: spec) { return true }
        return false
    }

    nonisolated static func managedDirectory(
        for spec: ExternalMLXPackage.RuntimeInstallSpec,
        in root: URL = defaultRoot
    ) -> URL {
        root.appending(path: spec.id, directoryHint: .isDirectory)
    }

    nonisolated static func managedLocation(
        for spec: ExternalMLXPackage.RuntimeInstallSpec,
        in root: URL = defaultRoot
    ) -> URL? {
        let fm = FileManager.default
        let dir = managedDirectory(for: spec, in: root)
        let marker = dir.appending(path: ".installed")
        guard fm.fileExists(atPath: marker.path) else { return nil }
        switch spec.method {
        case .githubPythonRepo(_, _, _, let wrapperName, let additionalRequirements, _):
            guard (try? String(contentsOf: marker, encoding: .utf8)) == githubInstallMarker(for: spec, additionalRequirements: additionalRequirements) else {
                return nil
            }
            let launcher = dir.appending(path: "bin").appending(path: wrapperName)
            return fm.isExecutableFile(atPath: launcher.path) ? launcher : nil
        case .pythonPackage(_, let executableNames, _):
            let bin = dir.appending(path: ".venv/bin", directoryHint: .isDirectory)
            for name in executableNames {
                let candidate = bin.appending(path: name)
                if fm.isExecutableFile(atPath: candidate.path) { return candidate }
            }
            let python = bin.appending(path: "python")
            return fm.isExecutableFile(atPath: python.path) ? python : nil
        case .macOSAppArchive(_, _, _, _, let appName):
            let app = dir.appending(path: appName, directoryHint: .isDirectory)
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: app.path, isDirectory: &isDir) && isDir.boolValue ? app : nil
        }
    }

    private nonisolated static func githubInstallMarker(
        for spec: ExternalMLXPackage.RuntimeInstallSpec, additionalRequirements: [String]
    ) -> String {
        (["installed \(spec.id)"] + additionalRequirements + [""]).joined(separator: "\n")
    }

    nonisolated static func isManagedLocation(
        _ location: String?,
        for spec: ExternalMLXPackage.RuntimeInstallSpec,
        in root: URL = defaultRoot
    ) -> Bool {
        guard let location else { return false }
        let prefix = managedDirectory(for: spec, in: root).standardizedFileURL.path
        let normalized = URL(filePath: location).standardizedFileURL.path
        return normalized == prefix || normalized.hasPrefix(prefix + "/")
    }

    func install(
        _ spec: ExternalMLXPackage.RuntimeInstallSpec,
        onFinished: (@MainActor (_ installed: Bool) async -> Void)? = nil
    ) {
        guard tasks[spec.id] == nil else { return }
        logs[spec.id] = ""
        phases[spec.id] = .working("Preparing \(spec.displayName)…")
        let root = self.root
        let runner = self.commandRunner
        let downloader = self.downloader
        let environmentProvider = self.environmentProvider
        let binaryFinder = self.binaryFinder

        tasks[spec.id] = Task {
            var succeeded = false
            defer {
                tasks[spec.id] = nil
                installedRevision += 1
                if let onFinished {
                    let finalSucceeded = succeeded
                    Task { @MainActor in await onFinished(finalSucceeded) }
                }
            }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let setStatus: @Sendable (String) -> Void = { [weak self] message in
                    Task { @MainActor in self?.phases[spec.id] = .working(message) }
                }
                let appendLog: @Sendable (String) -> Void = { [weak self] chunk in
                    Task { @MainActor in self?.appendLog(chunk, id: spec.id) }
                }

                switch spec.method {
                case .githubPythonRepo(let archiveURL, let requirementsFile, let entrypointScript, let wrapperName, let additionalRequirements, let verifyScript):
                    try await Self.installGitHubPythonRepo(
                        spec: spec,
                        root: root,
                        archiveURL: archiveURL,
                        requirementsFile: requirementsFile,
                        entrypointScript: entrypointScript,
                        wrapperName: wrapperName,
                        additionalRequirements: additionalRequirements,
                        verifyScript: verifyScript,
                        runner: runner,
                        downloader: downloader,
                        environmentProvider: environmentProvider,
                        binaryFinder: binaryFinder,
                        setStatus: setStatus,
                        appendLog: appendLog
                    )
                case .pythonPackage(let packageName, _, let verifyImport):
                    try await Self.installPythonPackage(
                        spec: spec,
                        root: root,
                        packageName: packageName,
                        verifyImport: verifyImport,
                        runner: runner,
                        environmentProvider: environmentProvider,
                        binaryFinder: binaryFinder,
                        setStatus: setStatus,
                        appendLog: appendLog
                    )
                case .macOSAppArchive(let archiveURL, let version, let sha256, _, let appName):
                    try await Self.installMacOSAppArchive(
                        spec: spec,
                        root: root,
                        archiveURL: archiveURL,
                        version: version,
                        expectedSHA256: sha256,
                        appName: appName,
                        runner: runner,
                        downloader: downloader,
                        setStatus: setStatus,
                        appendLog: appendLog
                    )
                }

                guard Self.managedLocation(for: spec, in: root) != nil else {
                    throw LocalModelError("\(spec.displayName) finished installing, but its executable could not be verified.")
                }
                succeeded = true
                phases[spec.id] = .idle
            } catch is CancellationError {
                phases[spec.id] = .idle
            } catch {
                phases[spec.id] = Task.isCancelled ? .idle : .failed(error.localizedDescription)
            }
        }
    }

    func cancel(_ spec: ExternalMLXPackage.RuntimeInstallSpec) {
        tasks[spec.id]?.cancel()
    }

    func remove(_ spec: ExternalMLXPackage.RuntimeInstallSpec) throws {
        guard tasks[spec.id] == nil else {
            throw LocalModelError("Wait for the current \(spec.displayName) installation to finish before removing it.")
        }
        let dir = Self.managedDirectory(for: spec, in: root)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
        phases[spec.id] = .idle
        logs[spec.id] = ""
        installedRevision += 1
    }

    func removeAsync(
        _ spec: ExternalMLXPackage.RuntimeInstallSpec,
        onFinished: (@MainActor (_ error: String?) async -> Void)? = nil
    ) {
        guard tasks[spec.id] == nil else { return }
        phases[spec.id] = .working("Removing \(spec.displayName)…")
        let dir = Self.managedDirectory(for: spec, in: root)
        tasks[spec.id] = Task {
            var errorMessage: String?
            defer {
                tasks[spec.id] = nil
                installedRevision += 1
                if let onFinished {
                    let finalError = errorMessage
                    Task { @MainActor in await onFinished(finalError) }
                }
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: dir.path) {
                        try FileManager.default.removeItem(at: dir)
                    }
                }.value
                logs[spec.id] = ""
                phases[spec.id] = .idle
            } catch {
                errorMessage = error.localizedDescription
                phases[spec.id] = .failed(error.localizedDescription)
            }
        }
    }

    private func appendLog(_ chunk: String, id: String) {
        guard !chunk.isEmpty else { return }
        var current = logs[id] ?? ""
        current.append(chunk)
        if current.count > 24_000 {
            current = String(current.suffix(24_000))
        }
        logs[id] = current
    }

    // MARK: Install methods

    private nonisolated static func installGitHubPythonRepo(
        spec: ExternalMLXPackage.RuntimeInstallSpec,
        root: URL,
        archiveURL: URL,
        requirementsFile: String,
        entrypointScript: String,
        wrapperName: String,
        additionalRequirements: [String],
        verifyScript: String,
        runner: CommandRunner,
        downloader: ArchiveDownloader,
        environmentProvider: EnvironmentProvider,
        binaryFinder: BinaryFinder,
        setStatus: @escaping @Sendable (String) -> Void,
        appendLog: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let env = await environmentProvider()
        setStatus("Checking Python 3.10+…")
        let python = try await findPython310OrNewer(env: env, binaryFinder: binaryFinder, runner: runner)
        let uvPath = await binaryFinder("uv")

        let targetDir = managedDirectory(for: spec, in: root)
        try? fm.removeItem(at: targetDir)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        do {
            setStatus("Downloading \(spec.displayName) source…")
            let downloadedArchive = try await downloader(archiveURL)
            defer { try? fm.removeItem(at: downloadedArchive) }
            try Task.checkCancellation()

            setStatus("Extracting \(spec.displayName)…")
            let extractRoot = targetDir.appending(path: "extract", directoryHint: .isDirectory)
            try fm.createDirectory(at: extractRoot, withIntermediateDirectories: true)
            let extractResult = try await runner("/usr/bin/ditto", ["-x", "-k", downloadedArchive.path, extractRoot.path], env, nil, appendLog)
            guard extractResult.exitCode == 0 else {
                throw LocalModelError("Could not extract the \(spec.displayName) archive.\(tailSummary(extractResult.output))")
            }

            let repoSource = try locateExtractedRepo(in: extractRoot, requirementsFile: requirementsFile, entrypointScript: entrypointScript)
            let finalRepo = targetDir.appending(path: "repo", directoryHint: .isDirectory)
            try fm.moveItem(at: repoSource, to: finalRepo)
            try? fm.removeItem(at: extractRoot)
            try Task.checkCancellation()

            let venvDir = targetDir.appending(path: ".venv", directoryHint: .isDirectory)
            let venvPython = venvDir.appending(path: "bin/python")
            setStatus("Creating Python virtual environment…")
            try await createVirtualEnvironment(python: python, uvPath: uvPath, at: venvDir, env: env, runner: runner, appendLog: appendLog)
            try Task.checkCancellation()

            let requirementsURL = finalRepo.appending(path: requirementsFile)
            setStatus("Installing Python dependencies (mlx & requirements)…")
            try await installRequirements(requirementsURL: requirementsURL, additionalRequirements: additionalRequirements,
                                          venvPython: venvPython, uvPath: uvPath, env: env, runner: runner, appendLog: appendLog)
            try Task.checkCancellation()

            setStatus("Verifying \(spec.displayName)…")
            var verifyEnv = env
            verifyEnv["PYTHONPATH"] = finalRepo.path
            let verifyResult = try await runner(
                venvPython.path,
                ["-c", verifyScript],
                verifyEnv,
                finalRepo,
                appendLog
            )
            guard verifyResult.exitCode == 0 else {
                throw LocalModelError("\(spec.displayName) failed import verification.\(tailSummary(verifyResult.output))")
            }

            let entrypoint = finalRepo.appending(path: entrypointScript)
            let binDir = targetDir.appending(path: "bin", directoryHint: .isDirectory)
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
            let launcher = binDir.appending(path: wrapperName)
            let script = "#!/bin/sh\nexec \(shellQuoted(venvPython.path)) \(shellQuoted(entrypoint.path)) \"$@\"\n"
            try script.write(to: launcher, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: launcher.path)

            try githubInstallMarker(for: spec, additionalRequirements: additionalRequirements)
                .write(to: targetDir.appending(path: ".installed"), atomically: true, encoding: .utf8)
        } catch {
            try? fm.removeItem(at: targetDir)
            throw error
        }
    }

    private nonisolated static func installPythonPackage(
        spec: ExternalMLXPackage.RuntimeInstallSpec,
        root: URL,
        packageName: String,
        verifyImport: String,
        runner: CommandRunner,
        environmentProvider: EnvironmentProvider,
        binaryFinder: BinaryFinder,
        setStatus: @escaping @Sendable (String) -> Void,
        appendLog: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let env = await environmentProvider()
        setStatus("Checking Python 3.10+…")
        let python = try await findPython310OrNewer(env: env, binaryFinder: binaryFinder, runner: runner)
        let uvPath = await binaryFinder("uv")

        let targetDir = managedDirectory(for: spec, in: root)
        try? fm.removeItem(at: targetDir)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        do {
            let venvDir = targetDir.appending(path: ".venv", directoryHint: .isDirectory)
            let venvPython = venvDir.appending(path: "bin/python")
            setStatus("Creating Python virtual environment…")
            try await createVirtualEnvironment(python: python, uvPath: uvPath, at: venvDir, env: env, runner: runner, appendLog: appendLog)
            try Task.checkCancellation()

            setStatus("Installing \(packageName) (this may take a minute)…")
            if let uvPath {
                let res = try await runner(uvPath, ["pip", "install", "--python", venvPython.path, "--upgrade", packageName], env, targetDir, appendLog)
                guard res.exitCode == 0 else {
                    throw LocalModelError("Failed to install \(packageName) with uv.\(tailSummary(res.output))")
                }
            } else {
                let res = try await runner(venvPython.path, ["-m", "pip", "install", "--disable-pip-version-check", "--upgrade", packageName], env, targetDir, appendLog)
                guard res.exitCode == 0 else {
                    throw LocalModelError("Failed to install \(packageName) with pip.\(tailSummary(res.output))")
                }
            }
            try Task.checkCancellation()

            setStatus("Verifying \(spec.displayName)…")
            let verifyResult = try await runner(venvPython.path, ["-c", "import \(verifyImport)"], env, targetDir, appendLog)
            guard verifyResult.exitCode == 0 else {
                throw LocalModelError("\(spec.displayName) failed import verification.\(tailSummary(verifyResult.output))")
            }

            try "installed \(spec.id)\n".write(to: targetDir.appending(path: ".installed"), atomically: true, encoding: .utf8)
        } catch {
            try? fm.removeItem(at: targetDir)
            throw error
        }
    }

    private nonisolated static func installMacOSAppArchive(
        spec: ExternalMLXPackage.RuntimeInstallSpec,
        root: URL,
        archiveURL: URL,
        version: String,
        expectedSHA256: String,
        appName: String,
        runner: CommandRunner,
        downloader: ArchiveDownloader,
        setStatus: @escaping @Sendable (String) -> Void,
        appendLog: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        setStatus("Downloading \(spec.displayName) \(version)…")
        let downloadedArchive = try await downloader(archiveURL)
        defer { try? fm.removeItem(at: downloadedArchive) }
        try Task.checkCancellation()

        setStatus("Verifying SHA-256 checksum…")
        let actualDigest = try LipSyncModelStore.sha256(of: downloadedArchive)
        guard actualDigest.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
            throw LocalModelError("The downloaded \(spec.displayName) archive did not match its published SHA-256 checksum. Retry the download.")
        }

        let staging = root.appending(path: "\(spec.id).staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        setStatus("Extracting \(appName)…")
        let extractRoot = staging.appending(path: "extract", directoryHint: .isDirectory)
        try fm.createDirectory(at: extractRoot, withIntermediateDirectories: true)
        let extractResult = try await runner("/usr/bin/ditto", ["-x", "-k", downloadedArchive.path, extractRoot.path], [:], nil, appendLog)
        guard extractResult.exitCode == 0 else {
            throw LocalModelError("Could not extract the \(spec.displayName) archive.\(tailSummary(extractResult.output))")
        }

        let foundApp = try locateAppBundle(named: appName, in: extractRoot)
        let stagedApp = staging.appending(path: appName, directoryHint: .isDirectory)
        try fm.moveItem(at: foundApp, to: stagedApp)
        try? fm.removeItem(at: extractRoot)
        try "installed \(spec.id) \(version)\n".write(to: staging.appending(path: ".installed"), atomically: true, encoding: .utf8)

        let targetDir = managedDirectory(for: spec, in: root)
        try? fm.removeItem(at: targetDir)
        try fm.moveItem(at: staging, to: targetDir)
    }

    // MARK: Helpers

    private nonisolated static func createVirtualEnvironment(
        python: String,
        uvPath: String?,
        at venvDir: URL,
        env: [String: String],
        runner: CommandRunner,
        appendLog: @escaping @Sendable (String) -> Void
    ) async throws {
        if let uvPath {
            let res = try await runner(uvPath, ["venv", "--seed", "--python", python, venvDir.path], env, nil, appendLog)
            if res.exitCode == 0 { return }
            try? FileManager.default.removeItem(at: venvDir)
        }
        let res = try await runner(python, ["-m", "venv", venvDir.path], env, nil, appendLog)
        guard res.exitCode == 0 else {
            throw LocalModelError("Could not create a Python virtual environment.\(tailSummary(res.output))")
        }
    }

    private nonisolated static func installRequirements(
        requirementsURL: URL,
        additionalRequirements: [String],
        venvPython: URL,
        uvPath: String?,
        env: [String: String],
        runner: CommandRunner,
        appendLog: @escaping @Sendable (String) -> Void
    ) async throws {
        let requirements = ["-r", requirementsURL.path] + additionalRequirements
        if let uvPath {
            let res = try await runner(uvPath, ["pip", "install", "--python", venvPython.path] + requirements, env, nil, appendLog)
            if res.exitCode == 0 { return }
        }
        let res = try await runner(venvPython.path, ["-m", "pip", "install", "--disable-pip-version-check"] + requirements, env, nil, appendLog)
        guard res.exitCode == 0 else {
            throw LocalModelError("Failed to install Python dependencies from requirements.txt.\(tailSummary(res.output))")
        }
    }

    private nonisolated static func findPython310OrNewer(
        env: [String: String],
        binaryFinder: BinaryFinder,
        runner: CommandRunner
    ) async throws -> String {
        var candidates: [String] = []
        if let fromEnv = await binaryFinder("python3") { candidates.append(fromEnv) }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/python3.13",
            "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3.11",
            "/opt/homebrew/bin/python3.10",
            "/opt/homebrew/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.10/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ])

        var seen = Set<String>()
        var oldestFoundVersion: String?
        let fm = FileManager.default
        for candidate in candidates {
            guard seen.insert(candidate).inserted, fm.isExecutableFile(atPath: candidate) else { continue }
            let check = try? await runner(candidate, ["-c", "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')"], env, nil) { _ in }
            guard let check, check.exitCode == 0 else { continue }
            let version = check.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = version.split(separator: ".").compactMap { Int($0) }
            if parts.count >= 2, parts[0] > 3 || (parts[0] == 3 && parts[1] >= 10) {
                return candidate
            }
            if !version.isEmpty, oldestFoundVersion == nil { oldestFoundVersion = version }
        }

        if let found = oldestFoundVersion {
            throw LocalModelError("Python 3.10 or newer is required for MLX runtimes (found Python \(found)). Install Python 3.12 via Homebrew (brew install python@3.12) or python.org, then retry.")
        }
        throw LocalModelError("Python 3.10 or newer was not found on this Mac. Install Python 3.12 via Homebrew (brew install python@3.12) or python.org, then retry.")
    }

    private nonisolated static func locateExtractedRepo(
        in root: URL,
        requirementsFile: String,
        entrypointScript: String
    ) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: root.appending(path: requirementsFile).path),
           fm.fileExists(atPath: root.appending(path: entrypointScript).path) {
            return root
        }
        let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for entry in entries {
            if fm.fileExists(atPath: entry.appending(path: requirementsFile).path),
               fm.fileExists(atPath: entry.appending(path: entrypointScript).path) {
                return entry
            }
        }
        throw LocalModelError("The downloaded archive did not contain \(requirementsFile) and \(entrypointScript).")
    }

    private nonisolated static func locateAppBundle(named appName: String, in root: URL) throws -> URL {
        let fm = FileManager.default
        let direct = root.appending(path: appName)
        if fm.fileExists(atPath: direct.path) { return direct }
        let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsPackageDescendants])
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == appName { return url }
        }
        throw LocalModelError("The downloaded archive did not contain \(appName).")
    }

    private nonisolated static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func tailSummary(_ output: String) -> String {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return "" }
        return " \(String(last.prefix(240)))"
    }

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        let process = Process()
        private var output = Data()
        private var cancelled = false

        func append(_ data: Data) {
            lock.withLock { output.append(data) }
        }

        func snapshot() -> (cancelled: Bool, output: String) {
            lock.withLock { (cancelled, String(data: output, encoding: .utf8) ?? "") }
        }

        func runIfNotCancelled() throws {
            try lock.withLock {
                if cancelled || Task.isCancelled {
                    cancelled = true
                    throw CancellationError()
                }
                try process.run()
            }
        }

        func cancel() {
            let shouldTerminate = lock.withLock { () -> Bool in
                cancelled = true
                return process.isRunning
            }
            if shouldTerminate { process.terminate() }
        }
    }

    nonisolated static func defaultRunCommand(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> CommandResult {
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                let pipe = Pipe()
                let process = box.process
                process.executableURL = URL(filePath: executable)
                process.arguments = arguments
                if !environment.isEmpty { process.environment = environment }
                process.currentDirectoryURL = workingDirectory
                process.standardOutput = pipe
                process.standardError = pipe

                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    box.append(data)
                    if let text = String(data: data, encoding: .utf8) {
                        onOutput(text)
                    }
                }

                try box.runIfNotCancelled()
                process.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil
                let remainder = pipe.fileHandleForReading.readDataToEndOfFile()
                if !remainder.isEmpty {
                    box.append(remainder)
                    if let text = String(data: remainder, encoding: .utf8) {
                        onOutput(text)
                    }
                }

                let (wasCancelled, collected) = box.snapshot()
                if wasCancelled || Task.isCancelled {
                    throw CancellationError()
                }
                return CommandResult(exitCode: process.terminationStatus, output: collected)
            }.value
        } onCancel: {
            box.cancel()
        }
    }

    nonisolated static func defaultDownloadArchive(from url: URL) async throws -> URL {
        let (temporary, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw LocalModelError("Download failed (HTTP \(status)). Check your connection and retry.")
        }
        let copy = FileManager.default.temporaryDirectory
            .appending(path: "lyric-runtime-\(UUID().uuidString).zip")
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.moveItem(at: temporary, to: copy)
        return copy
    }
}
