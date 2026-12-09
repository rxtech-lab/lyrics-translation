import AVFoundation
import CoreImage
import Foundation
import ImageIO
import MLX
import UniformTypeIdentifiers

struct FootageProgress: Sendable {
    let message: String
    /// The scene asset being worked on; nil while the model loads.
    var asset: String?
    /// Progress of this asset, when it is known.
    var percent: Int?
    /// Progress across every asset that still needs enhancing, from 0 to 1.
    var fraction = 0.0
}

struct FootagePreparation {
    var cache = URL.cachesDirectory.appending(path: "LyricStudio/EnhancedFootage")
    var models = FootageModel.directory

    /// Resolves only scene media. Other static files, including the song, retain their original paths.
    func prepare(in project: URL, model: FootageModel, forPreview: Bool = false,
                 progress: @escaping @Sendable (FootageProgress) async -> Void) async throws -> [String: String] {
        guard model != .original else { return [:] }
        let scenes = project.appending(path: "public/scenes")
        let manager = FileManager.default
        guard manager.fileExists(atPath: scenes.path) else { return [:] }
        let files = try manager.contentsOfDirectory(at: scenes, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var jobs: [Job] = []
        for file in files where VideoWorkspace.validAssetName(file.lastPathComponent) {
            try Task.checkCancellation()
            let name = file.lastPathComponent
            let movie = file.pathExtension.lowercased() == "mp4"
            let size: CGSize
            let image: CIImage?
            let asset = AVURLAsset(url: file)
            let track: AVAssetTrack?
            if movie {
                track = try await asset.loadTracks(withMediaType: .video).first
                guard let track else { throw MotionVideoError.resource("No video track in \(name).") }
                size = try await track.load(.naturalSize)
                image = nil
            } else {
                image = CIImage(contentsOf: file, options: [.applyOrientationProperty: true])
                guard let image else { throw MotionVideoError.resource("Cannot read \(name).") }
                size = image.extent.size
                track = nil
            }
            guard let target = footageTarget(size, video: movie) else { continue }
            let hash = footageDigest(try Data(contentsOf: file, options: .mappedIfSafe))
            let ext = movie ? "mp4" : "png"
            jobs.append(Job(name: name, output: cache.appending(path: "v2-\(model.digest)-\(hash).\(ext)"), target: target,
                            asset: asset, track: track, image: image))
        }
        let uncached = jobs.filter { !manager.fileExists(atPath: $0.output.path) }
        let pending = Double(max(1, Set(uncached.map(\.output)).count))
        var finished = 0.0

        // Ensure upscaler weights are present on disk BEFORE acquiring the shared MLX GPU gate so
        // network downloads never block diffusion work or evict resident weights prematurely.
        if !uncached.isEmpty {
            await progress(FootageProgress(message: "Preparing \(model.title) model…"))
            let weights = try await model.weights(in: models)

            try await MLXGPUGate.shared.withLock(evictingDiffusion: true) {
                defer { MLX.Memory.clearCache() }
                var network: FootageNetwork?
                for job in uncached {
                    try Task.checkCancellation()
                    let name = job.name, output = job.output, target = job.target
                    guard !manager.fileExists(atPath: output.path) else { continue }
                    if network == nil {
                        network = try FootageNetwork(model: model, url: weights)
                    }
                    guard let network else { throw MotionVideoError.resource("Could not load the footage model.") }
                    try manager.createDirectory(at: cache, withIntermediateDirectories: true)
                    let temporary = cache.appending(path: ".\(UUID().uuidString).\(output.pathExtension)")
                    defer { try? manager.removeItem(at: temporary) }
                    let before = finished
                    await progress(FootageProgress(message: "Enhancing \(name) to \(Int(target.width)) × \(Int(target.height))…",
                                                   asset: name, fraction: before / pending))
                    let context = CIContext(options: [.cacheIntermediates: false])
                    if let track = job.track {
                        try await Self.movie(asset: job.asset, track: track, target: target, network: network,
                                             context: context, output: temporary) { percent in
                            await progress(FootageProgress(message: "Enhancing \(name) · \(percent)%", asset: name, percent: percent,
                                                           fraction: (before + Double(percent) / 100) / pending))
                        }
                    } else if let image = job.image {
                        let frame = try Self.frame(image, context: context)
                        let result = try network.render(frame, target: target)
                        guard let dest = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil)
                        else { throw MotionVideoError.rendering("Cannot create an enhanced still.") }
                        CGImageDestinationAddImage(dest, result, nil)
                        guard CGImageDestinationFinalize(dest) else { throw MotionVideoError.rendering("Cannot save the enhanced still.") }
                    }
                    try Task.checkCancellation()
                    do { try manager.moveItem(at: temporary, to: output) }
                    catch CocoaError.fileWriteFileExists { /* Another workspace finished the same asset. */ }
                    finished += 1
                }
                network = nil
            }
        }

        var paths: [String: String] = [:]
        for job in jobs {
            try Task.checkCancellation()
            let name = job.name, output = job.output, target = job.target, movie = job.track != nil
            var media = output
            if forPreview, !movie {
                media = cache.appending(path: "preview-1080-v1-" + output.lastPathComponent)
                if !manager.fileExists(atPath: media.path) {
                    await progress(FootageProgress(message: "Preparing preview of \(name)…", asset: name, fraction: finished / pending))
                    try autoreleasepool { try Self.writePreviewStill(from: output, to: media, target: target) }
                }
            }
            // A workspace link keeps its media alive if the system evicts cached files during playback.
            let directory = project.appending(path: "enhanced")
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let link = directory.appending(path: media.lastPathComponent)
            if !manager.fileExists(atPath: link.path) {
                do { try manager.linkItem(at: media, to: link) }
                catch { try manager.copyItem(at: media, to: link) }
            }
            paths["scenes/" + name] = link.path
        }
        return paths
    }

    private struct Job {
        let name: String
        let output: URL
        let target: CGSize
        let asset: AVURLAsset
        let track: AVAssetTrack?
        let image: CIImage?
    }

    private static func writePreviewStill(from enhanced: URL, to output: URL, target: CGSize) throws {
        // Enhanced footage fits a 4K envelope in either orientation. Keep that aspect ratio at 1080p.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: Int(max(target.width, target.height) / 2)]
        let temporary = output.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let source = CGImageSourceCreateWithURL(enhanced as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw MotionVideoError.rendering("Cannot create the preview still.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw MotionVideoError.rendering("Cannot save the preview still.") }
        try Task.checkCancellation()
        do { try FileManager.default.moveItem(at: temporary, to: output) }
        catch CocoaError.fileWriteFileExists { /* Another preview finished the same still. */ }
    }

    private static func frame(_ source: CIImage, context: CIContext) throws -> CGImage {
        guard let frame = context.createCGImage(source, from: source.extent, format: .RGBA8,
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else {
            throw MotionVideoError.rendering("Cannot read the footage frame.")
        }
        return frame
    }

    private static func movie(asset: AVURLAsset, track: AVAssetTrack, target: CGSize, network: FootageNetwork,
                              context: CIContext, output: URL, progress: (Int) async -> Void) async throws {
        let reader = try AVAssetReader(asset: asset)
        let decoder = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let samples = reader.outputProvider(for: decoder)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = audio.isEmpty ? output : output.deletingPathExtension().appendingPathExtension("video.mp4")
        defer { if video != output { try? FileManager.default.removeItem(at: video) } }
        let writer = try AVAssetWriter(outputURL: video, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(target.width), AVVideoHeightKey: Int(target.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        let size = try await track.load(.naturalSize)
        var transform = try await track.load(.preferredTransform)
        transform.tx *= target.width / size.width
        transform.ty *= target.height / size.height
        input.transform = transform
        // AVFoundation guesses display primaries for untagged clips after YUV-to-RGB decoding.
        // Keep their decoded RGB values in sRGB. Tagged clips retain their declared profile.
        let descriptions = try await track.load(.formatDescriptions)
        let tagged = descriptions.first.flatMap {
            CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries)
        } != nil
        let sourceOptions: [CIImageOption: Any] = tagged ? [:] : [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!]
        let range = try await track.load(.timeRange)
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: Int(target.width), height: Int(target.height)))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try reader.start()
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        do {
            var previous = -1
            while let sample = try await samples.next() {
                try Task.checkCancellation()
                let time = sample.presentationTimeStamp
                let buffer = try autoreleasepool {
                    try sample.withUnsafeSampleBuffer { raw in
                        guard let decoded = CMSampleBufferGetImageBuffer(raw) else {
                            throw MotionVideoError.rendering("Cannot decode a frame of the source clip.")
                        }
                        let cg = try frame(CIImage(cvPixelBuffer: decoded, options: sourceOptions), context: context)
                        let enhanced = try network.render(cg, target: target)
                        let destination = try receiver.pixelBufferPool?.makeMutablePixelBuffer() ?? CVMutablePixelBuffer(attributes)
                        destination.withUnsafeBuffer { buffer in
                            let image = CIImage(cgImage: enhanced)
                            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                            context.render(image, to: buffer, bounds: image.extent, colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
                        }
                        return CVReadOnlyPixelBuffer(destination)
                    }
                }
                try await receiver.append(buffer, with: time)
                let percent = Int(100 * (time - range.start).seconds / max(range.duration.seconds, 0.001))
                if percent != previous { await progress(percent); previous = percent }
            }
            writer.endSession(atSourceTime: range.end)
            receiver.finish()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? MotionVideoError.rendering("Cannot finish the enhanced clip.") }
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
        if !audio.isEmpty {
            let mix = AVMutableComposition()
            let picture = AVURLAsset(url: video)
            guard let pictureTrack = try await picture.loadTracks(withMediaType: .video).first,
                  let pictureTarget = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw MotionVideoError.rendering("Cannot open the enhanced video track.") }
            let encoded = try await pictureTrack.load(.timeRange)
            try pictureTarget.insertTimeRange(encoded, of: pictureTrack, at: encoded.start)
            pictureTarget.preferredTransform = transform
            for sound in audio {
                guard let destination = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw MotionVideoError.rendering("Cannot copy the footage audio.") }
                let audioRange = try await sound.load(.timeRange)
                try destination.insertTimeRange(audioRange, of: sound, at: audioRange.start)
            }
            guard let session = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough) else {
                throw MotionVideoError.rendering("Cannot preserve the footage audio.")
            }
            try await session.export(to: output, as: .mp4)
        }
    }
}
