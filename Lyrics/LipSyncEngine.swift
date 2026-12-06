import Accelerate
import AVFoundation
import CoreGraphics
import MLX
import Vision

/// One clip to re-sync: its footage and the part of the song that plays over it.
struct LipSyncJob: Sendable {
    var clip: Data
    /// A local recording aligned with the song's timeline: the song itself or its vocal track.
    var audio: URL
    /// Song time at the first frame of the clip.
    var start: Double
    /// Song times when lyrics are sung. Between them the mouth is given silence, so it rests.
    var sung: [ClosedRange<Double>]?
}

/// Where MuseTalk paints in one frame, in top-left pixel coordinates.
struct LipSyncFace: Sendable, Equatable {
    /// From the nose-centred upper bound to just below the chin, as MuseTalk v1.5 crops it.
    var box: CGRect
    /// The jaw line from ear to ear, which bounds the blended area.
    var jaw: [CGPoint]
}

/// Re-renders a clip with the mouth following the vocals: Vision finds the face in every frame, MuseTalk v1.5
/// repaints its lower half from the Whisper features of the matching audio, and the result is feathered back in.
enum LipSyncEngine {
    static let batch = 8

    static func run(_ job: LipSyncJob, models directory: URL = LipSyncModelStore.directory,
                    progress: @escaping @Sendable (Double, String) -> Void) async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LipSync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "clip.mp4"), output = folder.appending(path: "synced.mp4")
        try job.clip.write(to: input)

        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw LipSyncError.video("This clip has no video.") }
        let duration = try await asset.load(.duration).seconds
        let fps = Double(try await track.load(.nominalFrameRate))
        guard duration > 0, fps > 0 else { throw LipSyncError.video("This clip cannot be read.") }

        progress(0.01, "Finding the face…")
        let detected = try await faces(in: asset, track: track) { fraction in progress(0.01 + fraction * 0.14, "Finding the face…") }
        guard detected.contains(where: { $0 != nil }) else { throw LipSyncError.noFace }
        let faces = smoothed(detected)

        progress(0.15, "Listening to the vocals…")
        var samples = try audio(job.audio, start: job.start, duration: duration)
        if let sung = job.sung { gate(&samples, sung: sung, start: job.start) }
        try Task.checkCancellation()

        progress(0.17, "Loading the lip sync model…")
        let models = try LipSyncModels.load(from: directory)
        let states = try models.whisper.hiddenStates(LipSyncAudioFeatures.mel(samples, filters: models.melFilters))
        let features = LipSyncAudioFeatures.frameFeatures(states, sampleCount: samples.count, frames: faces.count, fps: fps)
        eval(features)
        try Task.checkCancellation()

        try await render(asset: asset, track: track, faces: faces, features: features, models: models, to: output) { done in
            progress(0.22 + 0.77 * Double(done) / Double(max(1, faces.count)), "Syncing frame \(done) of \(faces.count)…")
        }
        progress(1, "Finishing…")
        return try Data(contentsOf: output)
    }

    // MARK: Faces

    private static func faces(in asset: AVAsset, track: AVAssetTrack, progress: (Double) -> Void) async throws -> [LipSyncFace?] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw LipSyncError.video("This clip cannot be read.") }
        let expected = try await Double(track.load(.nominalFrameRate)) * asset.load(.duration).seconds
        var faces: [LipSyncFace?] = [], previous: CGRect?
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let face = try detect(pixels, near: previous)
            faces.append(face)
            if let face { previous = face.box }
            progress(min(1, Double(faces.count) / max(1, expected)))
        }
        guard reader.status == .completed else { throw LipSyncError.video(reader.error?.localizedDescription ?? "This clip cannot be read.") }
        return faces
    }

    /// The face to sync: the largest, preferring the one that overlaps the face in the previous frame.
    static func detect(_ pixels: CVPixelBuffer, near previous: CGRect?) throws -> LipSyncFace? {
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let request = VNDetectFaceLandmarksRequest()
        try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        let size = CGSize(width: width, height: height)
        func flip(_ points: [CGPoint]) -> [CGPoint] { points.map { CGPoint(x: $0.x, y: size.height - $0.y) } }
        let candidates = (request.results ?? []).compactMap { observation -> (score: Double, face: LipSyncFace)? in
            guard let landmarks = observation.landmarks, let all = landmarks.allPoints?.pointsInImage(imageSize: size),
                  let contour = landmarks.faceContour?.pointsInImage(imageSize: size), contour.count >= 5 else { return nil }
            let crest = landmarks.noseCrest.map { flip($0.pointsInImage(imageSize: size)) }
            guard let face = museTalkFace(points: flip(all), jaw: flip(contour), noseCrest: crest, frame: size) else { return nil }
            let area = Double(face.box.width * face.box.height)
            let overlap = previous.map { Double(iou($0, face.box)) } ?? 0
            return (area * (1 + 2 * overlap), face)
        }
        return candidates.max { $0.score < $1.score }?.face
    }

    /// MuseTalk v1.5's crop: the landmarks' width, from the nose bridge mirrored above it down to the chin plus a margin.
    static func museTalkFace(points: [CGPoint], jaw: [CGPoint], noseCrest: [CGPoint]?, frame: CGSize) -> LipSyncFace? {
        guard let left = points.map(\.x).min(), let right = points.map(\.x).max(), let chin = points.map(\.y).max() else { return nil }
        let half: CGFloat
        if let crest = noseCrest?.map(\.y).sorted(), let top = crest.first, let tip = crest.last, tip > top {
            // Landmark 29 of the 68-point layout sits two thirds of the way down the bridge.
            half = top + (tip - top) * 2 / 3
        } else {
            guard let top = points.map(\.y).min() else { return nil }
            half = top + (chin - top) * 0.45
        }
        let upper = max(0, half - (chin - half))
        let lower = min(frame.height, chin + max(4, (frame.height * 0.014).rounded()))
        let box = CGRect(x: max(0, left), y: upper, width: min(frame.width, right) - max(0, left), height: lower - upper).integral
            .intersection(CGRect(origin: .zero, size: frame))
        guard box.width >= 40, box.height >= 40 else { return nil }
        return LipSyncFace(box: box, jaw: jaw)
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        guard !overlap.isNull else { return 0 }
        let shared = overlap.width * overlap.height
        return shared / (a.width * a.height + b.width * b.height - shared)
    }

    /// Detections jitter by a few pixels from frame to frame. Averaging over neighbouring frames keeps the painted area still.
    static func smoothed(_ faces: [LipSyncFace?], radius: Int = 2) -> [LipSyncFace?] {
        faces.indices.map { index in
            guard let face = faces[index] else { return nil }
            let neighbours = faces[max(0, index - radius) ... min(faces.count - 1, index + radius)].compactMap { $0 }
            let count = CGFloat(neighbours.count)
            let box = CGRect(x: neighbours.map(\.box.minX).reduce(0, +) / count, y: neighbours.map(\.box.minY).reduce(0, +) / count,
                             width: neighbours.map(\.box.width).reduce(0, +) / count, height: neighbours.map(\.box.height).reduce(0, +) / count).integral
            let dx = box.midX - face.box.midX, dy = box.midY - face.box.midY
            return LipSyncFace(box: box, jaw: face.jaw.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
        }
    }

    // MARK: Audio

    /// 16 kHz mono samples of the recording from `start`, exactly `duration` long.
    static func audio(_ url: URL, start: Double, duration: Double) throws -> [Float] {
        let count = Int((duration * Double(LipSyncAudioFeatures.sampleRate)).rounded(.up))
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw LipSyncError.audio("The music file cannot be read. Choose another local copy of the song.") }
        let rate = file.processingFormat.sampleRate
        let first = AVAudioFramePosition((max(0, start) * rate).rounded())
        guard first < file.length else { return [Float](repeating: 0, count: count) }
        file.framePosition = first
        let frames = AVAudioFrameCount(min(Double(file.length - first), (duration + 0.1) * rate))
        guard frames > 0, let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(LipSyncAudioFeatures.sampleRate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(frames) * format.sampleRate / rate) + 4096) else {
            throw LipSyncError.audio("The music file cannot be converted.")
        }
        try file.read(into: source, frameCount: frames)
        converter.downmix = true
        final class Once: @unchecked Sendable { var supplied = false }
        let once = Once()
        var failure: NSError?
        let status = converter.convert(to: converted, error: &failure) { _, state in
            if once.supplied { state.pointee = .endOfStream; return nil }
            once.supplied = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, let channel = converted.floatChannelData?[0] else {
            throw LipSyncError.audio(failure?.localizedDescription ?? "The music file cannot be converted.")
        }
        var samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)).prefix(count))
        samples += [Float](repeating: 0, count: count - samples.count)
        return samples
    }

    /// Silences the audio away from sung words, with short fades, so instruments do not move the mouth.
    static func gate(_ samples: inout [Float], sung: [ClosedRange<Double>], start: Double) {
        let rate = Double(LipSyncAudioFeatures.sampleRate)
        var gain = [Float](repeating: 0, count: samples.count)
        for range in sung {
            let from = max(0, Int(((range.lowerBound - 0.06) - start) * rate)), to = min(samples.count, Int(((range.upperBound + 0.12) - start) * rate))
            if from < to { for index in from ..< to { gain[index] = 1 } }
        }
        // A moving average turns the steps into 50 ms fades.
        let width = Int(rate * 0.05)
        var running: Float = 0
        var faded = [Float](repeating: 0, count: samples.count)
        for index in gain.indices {
            running += gain[index]
            if index >= width { running -= gain[index - width] }
            faded[max(0, index - width / 2)] = running / Float(width)
        }
        vDSP.multiply(samples, faded, result: &samples)
    }

    // MARK: Rendering

    private static func render(asset: AVAsset, track: AVAssetTrack, faces: [LipSyncFace?], features: MLXArray,
                               models: LipSyncModels, to url: URL, progress: (Int) -> Void) async throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = true
        reader.add(output)

        let size = try await track.load(.naturalSize)
        let fps = Double(try await track.load(.nominalFrameRate))
        let width = Int(size.width), height = Int(size.height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(8_000_000, Int(Double(width * height) * fps * 0.25)),
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = false
        input.transform = try await track.load(.preferredTransform)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw LipSyncError.video(writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "The synced clip cannot be written.")
        }

        var pending: [(pixels: CVPixelBuffer, time: CMTime, index: Int)] = []
        var index = 0, started = false, written = 0
        func flush() async throws {
            let painted = pending.filter { $0.index < faces.count && faces[$0.index] != nil }
            if !painted.isEmpty {
                let crops = try painted.map { try crop($0.pixels, to: faces[$0.index]!.box) }
                let generated = try paint(crops, frames: painted.map(\.index), features: features, models: models)
                for (item, face) in zip(painted, generated) { try blend(face, into: item.pixels, face: faces[item.index]!) }
            }
            for item in pending {
                if !started { writer.startSession(atSourceTime: item.time); started = true }
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(5))
                    if writer.status == .failed { throw LipSyncError.video(writer.error?.localizedDescription ?? "The synced clip cannot be written.") }
                }
                guard adaptor.append(item.pixels, withPresentationTime: item.time) else {
                    throw LipSyncError.video(writer.error?.localizedDescription ?? "The synced clip cannot be written.")
                }
                written += 1
            }
            pending.removeAll()
            progress(written)
        }
        do {
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                pending.append((pixels, CMSampleBufferGetPresentationTimeStamp(sample), index))
                index += 1
                if pending.count == batch { try await flush() }
            }
            try await flush()
            guard reader.status == .completed else { throw LipSyncError.video(reader.error?.localizedDescription ?? "This clip cannot be read.") }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw LipSyncError.video(writer.error?.localizedDescription ?? "The synced clip cannot be written.") }
    }

    private static let colors = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bgra = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private static func withContext<T>(_ pixels: CVPixelBuffer, _ body: (CGContext) throws -> T) throws -> T {
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: CVPixelBufferGetWidth(pixels),
                                      height: CVPixelBufferGetHeight(pixels), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: colors, bitmapInfo: bgra) else {
            throw LipSyncError.video("A frame of this clip cannot be read.")
        }
        return try body(context)
    }

    /// The face box resized to MuseTalk's 256 × 256 RGB input.
    static func crop(_ pixels: CVPixelBuffer, to box: CGRect) throws -> [UInt8] {
        guard let frame = try withContext(pixels, { $0.makeImage() }), let face = frame.cropping(to: box),
              let target = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024, space: colors,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = target.data else { throw LipSyncError.video("A face in this clip cannot be cropped.") }
        target.interpolationQuality = .high
        target.draw(face, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        let rgba = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 256 * 256 * 4)
        var rgb = [UInt8](repeating: 0, count: 256 * 256 * 3)
        for pixel in 0 ..< 256 * 256 {
            rgb[pixel * 3] = rgba[pixel * 4]
            rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
            rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
        }
        return rgb
    }

    /// MuseTalk for a batch of crops: the VAE latents of the face with its lower half blanked and of the whole face,
    /// one UNet pass with the frames' audio, and the decoded faces.
    static func paint(_ crops: [[UInt8]], frames: [Int], features: MLXArray, models: LipSyncModels) throws -> [[UInt8]] {
        let count = crops.count
        let pixels = MLXArray(Data(crops.joined()), [count, 256, 256, 3], type: UInt8.self).asType(.float32) / 255
        let upper = (MLXArray(0 ..< Int32(256))[0..., .newAxis, .newAxis] .< 128).asType(.float32)
        let encoded = try models.vae.encode(concatenated([pixels * upper, pixels], axis: 0) * 2 - 1)
        let latents = concatenated([encoded[0 ..< count], encoded[count ..< 2 * count]], axis: 3)
        let indices = MLXArray(frames.map { Int32(min($0, features.dim(0) - 1)) })
        let predicted = try models.unet(latents, audio: features[indices])
        let faces = (try models.vae.decode(predicted) * 255).round().asType(.uint8)
        eval(faces)
        let bytes = faces.asData().data
        let stride = 256 * 256 * 3
        return (0 ..< count).map { Array(bytes[$0 * stride ..< ($0 + 1) * stride]) }
    }

    /// Pastes the painted face over the frame through a feathered mask of the lower face: inside the jaw line, below the nose.
    static func blend(_ rgb: [UInt8], into pixels: CVPixelBuffer, face: LipSyncFace) throws {
        guard let provider = CGDataProvider(data: Data(rgb) as CFData),
              let painted = CGImage(width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: 768, space: colors,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let mask = mask(for: face) else { throw LipSyncError.video("A synced face cannot be blended.") }
        try withContext(pixels) { context in
            let height = CGFloat(context.height)
            let rect = CGRect(x: face.box.minX, y: height - face.box.maxY, width: face.box.width, height: face.box.height)
            context.interpolationQuality = .high
            context.saveGState()
            context.clip(to: rect, mask: mask)
            context.draw(painted, in: rect)
            context.restoreGState()
        }
    }

    /// White where the painted face shows. MuseTalk keeps the half of its crop above the nose untouched.
    static func mask(for face: LipSyncFace) -> CGImage? {
        let width = Int(face.box.width), height = Int(face.box.height)
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(gray: 1, alpha: 1)
        let local = face.jaw.map { CGPoint(x: $0.x - face.box.minX, y: h - ($0.y - face.box.minY)) }
        if local.count >= 3 {
            let centre = CGPoint(x: local.map(\.x).reduce(0, +) / CGFloat(local.count), y: local.map(\.y).reduce(0, +) / CGFloat(local.count))
            let path = CGMutablePath()
            path.addLines(between: local.map { CGPoint(x: centre.x + ($0.x - centre.x) * 1.08, y: centre.y + ($0.y - centre.y) * 1.08) })
            path.closeSubpath()
            context.addPath(path)
            context.fillPath()
        } else {
            context.fillEllipse(in: CGRect(x: w * 0.1, y: 0, width: w * 0.8, height: h))
        }
        // Rows above the middle of the crop (Quartz counts from the bottom) keep the original face.
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: h / 2, width: w, height: h / 2))
        guard let data = context.data else { return nil }
        var source = vImage_Buffer(data: data, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: context.bytesPerRow)
        guard let scratch = malloc(context.bytesPerRow * height) else { return nil }
        defer { free(scratch) }
        var blurred = vImage_Buffer(data: scratch, height: source.height, width: source.width, rowBytes: context.bytesPerRow)
        let kernel = UInt32(max(3, Int(0.075 * Double(max(width, height))) | 1))
        // Two tent passes approximate the Gaussian feather MuseTalk applies to its mask.
        vImageTentConvolve_Planar8(&source, &blurred, nil, 0, 0, kernel, kernel, 0, vImage_Flags(kvImageEdgeExtend))
        vImageTentConvolve_Planar8(&blurred, &source, nil, 0, 0, kernel, kernel, 0, vImage_Flags(kvImageEdgeExtend))
        return context.makeImage()
    }
}
