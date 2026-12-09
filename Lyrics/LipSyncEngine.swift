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
    struct Singer: Sendable {
        /// Top-left pixel coordinates in the clip’s first frame. Legacy single-face jobs can choose the largest.
        var face: CGRect?
        /// Absolute song times. A nil schedule follows the recording throughout.
        var sung: [ClosedRange<Double>]?

        func sings(at time: Double) -> Bool {
            sung?.contains { $0.lowerBound <= time && time < $0.upperBound } ?? true
        }
    }
    var singers: [Singer]
    /// How far the mouth moves. 1 is MuseTalk as trained; larger values push each frame further from the resting
    /// mouth the model paints for silence, which reads better on small or drawn faces.
    var strength: Double = 1
    var model: LipSyncModel = .museTalk15
}

extension LipSyncJob {
    init(clip: Data, audio: URL, start: Double, sung: [ClosedRange<Double>]?, face: CGRect? = nil, strength: Double = 1) {
        self.init(clip: clip, audio: audio, start: start, singers: [Singer(face: face, sung: sung)], strength: strength)
    }
}

/// A synced clip and where in it the mouth was painted.
struct LipSyncClip: Sendable {
    var data: Data
    var model: LipSyncModel
    /// The area every painted face fits in, in the frame's unit square, top-left origin. Nil when nothing was painted.
    var focus: CGRect?
}

/// How far a synced mouth moves.
enum LipSyncStrength: String, CaseIterable, Identifiable, Sendable {
    case natural = "Natural", strong = "Strong", extra = "Extra Strong"
    var id: Self { self }
    var value: Double {
        switch self {
        case .natural: 1
        case .strong: 2.6
        case .extra: 3.4
        }
    }
}

/// Where MuseTalk paints in one frame, in top-left pixel coordinates.
struct LipSyncFace: Sendable, Equatable {
    /// From the nose-centred upper bound to just below the chin, as MuseTalk v1.5 crops it.
    var box: CGRect
    /// The jaw line from ear to ear, which bounds the blended area.
    var jaw: [CGPoint]
    var lips: CGRect? = nil
}

/// Re-renders a clip with the mouth following the vocals: Vision finds the face in every frame, MuseTalk v1.5
/// repaints its lower half from the Whisper features of the matching audio, and the result is feathered back in.
enum LipSyncEngine {
    static let batch = 8

    static func run(_ job: LipSyncJob, models directory: URL = LipSyncModelStore.directory,
                    progress: @escaping @Sendable (Double, String) -> Void) async throws -> Data {
        try await sync(job, models: directory, progress: progress).data
    }

    static func sync(_ job: LipSyncJob, models directory: URL = LipSyncModelStore.directory,
                     progress: @escaping @Sendable (Double, String) -> Void) async throws -> LipSyncClip {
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

        progress(0.01, "Following singing faces…")
        let faces = try await singingFaces(in: asset, track: track, job: job) { fraction in
            progress(0.01 + fraction * 0.14, "Following singing faces…")
        }
        guard faces.contains(where: { !$0.isEmpty }) else { throw LipSyncError.video("No linked face was found during its singer’s lines.") }

        progress(0.15, "Listening to the vocals…")
        var samples = try audio(job.audio, start: job.start, duration: duration)
        if job.singers.allSatisfy({ $0.sung != nil }) {
            gate(&samples, sung: job.singers.flatMap { $0.sung ?? [] }, start: job.start)
        }
        try Task.checkCancellation()

        try await MLXGPUGate.shared.withLock(evictingDiffusion: true) {
            defer { MLX.Memory.clearCache() }
            progress(0.17, "Loading " + job.model.title + "…")
            let models = try LipSyncModels.load(job.model, from: directory)
            func features(_ samples: [Float]) throws -> MLXArray {
                let states = try models.whisper.hiddenStates(LipSyncAudioFeatures.mel(samples, filters: models.melFilters))
                return LipSyncAudioFeatures.frameFeatures(states, sampleCount: samples.count, frames: faces.count, fps: fps)
            }
            let voiced = try features(samples)
            // The resting mouth MuseTalk paints for silence is the point the mouth is pushed away from.
            let silent = job.strength == 1 ? nil : try features([Float](repeating: 0, count: samples.count))
            eval([voiced] + (silent.map { [$0] } ?? []))
            try Task.checkCancellation()

            let audio = LipSyncAudio(voiced: voiced, silent: silent, strength: Float(job.strength))
            try await render(asset: asset, track: track, faces: faces, audio: audio, models: models, to: output) { done in
                progress(0.22 + 0.77 * Double(done) / Double(max(1, faces.count)), "Syncing frame \(done) of \(faces.count)…")
            }
        }
        progress(1, "Finishing…")
        let size = try await track.load(.naturalSize)
        return LipSyncClip(data: try Data(contentsOf: output), model: job.model, focus: focus(of: faces.flatMap { $0 }, in: size))
    }

    /// The area every painted face fits in, in the frame's unit square.
    static func focus(of faces: [LipSyncFace?], in size: CGSize) -> CGRect? {
        let boxes = faces.compactMap { $0?.box }
        guard let first = boxes.first, size.width > 0, size.height > 0 else { return nil }
        let union = boxes.dropFirst().reduce(first) { $0.union($1) }
        return CGRect(x: union.minX / size.width, y: union.minY / size.height, width: union.width / size.width, height: union.height / size.height)
    }

    // MARK: Faces

    /// The singing face in every frame. Vision's object tracker follows the face from frame to frame, so drawn faces the
    /// face detector misses on some frames are kept; where a detected face sits on the tracked area its landmarks are used.
    private static func singingFaces(in asset: AVAsset, track: AVAssetTrack, job: LipSyncJob,
                                     progress: (Double) -> Void) async throws -> [[LipSyncFace]] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw LipSyncError.video("This clip cannot be read.") }
        let fps = Double(try await track.load(.nominalFrameRate))
        let expected = try await fps * asset.load(.duration).seconds
        var followers = job.singers.map { LipSyncFaceFollower(target: $0.face) }
        var tracks = followers.map { _ in [LipSyncFace?]() }
        var times: [Double] = []
        var firstTime: Double?
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if firstTime == nil { firstTime = time }
            times.append(job.start + (time - (firstTime ?? time)))
            let detected = try faces(in: pixels, model: job.model)
            var thorough: [LipSyncFace]?
            for index in followers.indices {
                tracks[index].append(try followers[index].next(pixels, detected: detected) {
                    if let thorough { return thorough }
                    let found = try faces(in: pixels, thorough: true, model: job.model)
                    thorough = found
                    return found
                })
            }
            progress(min(1, Double(times.count) / max(1, expected)))
        }
        guard reader.status == .completed else { throw LipSyncError.video(reader.error?.localizedDescription ?? "This clip cannot be read.") }
        for index in tracks.indices {
            // Explicit links only paint frames with a tracked or detected face.
            if job.singers[index].face == nil { tracks[index] = filled(tracks[index], fps: fps) }
            tracks[index] = smoothed(tracks[index])
        }
        return times.indices.map { frame in
            activeFaces(tracks.map { $0[frame] }, singers: job.singers, at: times[frame])
        }
    }

    static func activeFaces(_ tracked: [LipSyncFace?], singers: [LipSyncJob.Singer], at time: Double) -> [LipSyncFace] {
        tracked.indices.compactMap { index in
            guard let face = tracked[index], singers[index].sings(at: time) else { return nil }
            // Trackers can converge when characters cross. Skip ambiguous identities, including a silent singer's face.
            let ambiguous = tracked.indices.contains { other in
                other != index && tracked[other].map { overlaps($0.box, face.box) } == true
            }
            return ambiguous ? nil : face
        }
    }

    /// The face nearest a tracked area, or the largest without one. A face away from the tracked area is someone else.
    static func pick(_ faces: [LipSyncFace], near previous: CGRect?) -> LipSyncFace? {
        guard let previous else { return faces.max { $0.box.width * $0.box.height < $1.box.width * $1.box.height } }
        let reach = max(previous.width, previous.height) * 0.6
        return faces
            .filter { overlaps($0.box, previous) || hypot($0.box.midX - previous.midX, $0.box.midY - previous.midY) < reach }
            .max { Double(iou($0.box, previous)) < Double(iou($1.box, previous)) }
    }

    /// Frames where the face was briefly lost take the face around them: interpolated inside a gap of up to a second,
    /// otherwise held for up to half a second on either side. The rest of a longer gap stays unpainted, as the face has gone.
    static func filled(_ faces: [LipSyncFace?], fps: Double) -> [LipSyncFace?] {
        var result = faces
        let found = faces.indices.filter { faces[$0] != nil }
        guard let first = found.first, let last = found.last else { return faces }
        let bridge = max(1, Int(fps.rounded())), hold = max(1, Int((fps / 2).rounded()))
        for (a, b) in zip(found, found.dropFirst()) where b - a > 1 {
            let from = faces[a]!, to = faces[b]!
            for index in a + 1 ..< b {
                if b - a - 1 <= bridge {
                    result[index] = blend(from, to, CGFloat(index - a) / CGFloat(b - a))
                } else if index - a <= hold {
                    result[index] = from
                } else if b - index <= hold {
                    result[index] = to
                }
            }
        }
        for index in max(0, first - hold) ..< first { result[index] = faces[first] }
        if last + 1 < faces.count { for index in last + 1 ... min(faces.count - 1, last + hold) { result[index] = faces[last] } }
        return result
    }

    private static func blend(_ a: LipSyncFace, _ b: LipSyncFace, _ t: CGFloat) -> LipSyncFace {
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
        let box = CGRect(x: mix(a.box.minX, b.box.minX), y: mix(a.box.minY, b.box.minY),
                         width: mix(a.box.width, b.box.width), height: mix(a.box.height, b.box.height)).integral
        let jaw: [CGPoint]
        if a.jaw.count == b.jaw.count {
            jaw = zip(a.jaw, b.jaw).map { CGPoint(x: mix($0.x, $1.x), y: mix($0.y, $1.y)) }
        } else {
            let near = t < 0.5 ? a : b
            jaw = near.jaw.map { CGPoint(x: $0.x + box.midX - near.box.midX, y: $0.y + box.midY - near.box.midY) }
        }
        return LipSyncFace(box: box, jaw: jaw)
    }

    /// Every face MuseTalk can paint in a frame, left to right.
    /// `thorough` also asks every face detector Vision ships, on the picture and its mirror image. Drawn and cartoon faces
    /// are often missed by one detector or one side, so stills use it; it costs about six times as much per frame.
    static func faces(in pixels: CVPixelBuffer, thorough: Bool = false, model: LipSyncModel = .museTalk15) throws -> [LipSyncFace] {
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let request = VNDetectFaceLandmarksRequest()
        if thorough { request.inputFaceObservations = try candidates(in: pixels) }
        try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        let size = CGSize(width: width, height: height)
        func flip(_ points: [CGPoint]) -> [CGPoint] { points.map { CGPoint(x: $0.x, y: size.height - $0.y) } }
        return (request.results ?? []).compactMap { observation -> LipSyncFace? in
            guard let landmarks = observation.landmarks, let all = landmarks.allPoints?.pointsInImage(imageSize: size),
                  let contour = landmarks.faceContour?.pointsInImage(imageSize: size), contour.count >= 5 else { return nil }
            let crest = landmarks.noseCrest.map { flip($0.pointsInImage(imageSize: size)) }
            var face = museTalkFace(points: flip(all), jaw: flip(contour), noseCrest: crest, frame: size, model: model)
            if let points = landmarks.outerLips?.pointsInImage(imageSize: size), points.count >= 3 {
                let path = CGMutablePath()
                path.addLines(between: flip(points))
                face?.lips = path.boundingBoxOfPath
            }
            return face
        }
        .reduce(into: [LipSyncFace]()) { kept, face in
            if !kept.contains(where: { overlaps($0.box, face.box) }) { kept.append(face) }
        }
        .sorted { $0.box.midX < $1.box.midX }
    }

    /// Face rectangles from every detector revision, on the picture and mirrored, without duplicates. Normalised, bottom-left.
    static func candidates(in pixels: CVPixelBuffer) throws -> [VNFaceObservation] {
        var found: [VNFaceObservation] = []
        for orientation in [CGImagePropertyOrientation.up, .upMirrored] {
            let requests = VNDetectFaceRectanglesRequest.supportedRevisions.map { revision in
                let request = VNDetectFaceRectanglesRequest()
                request.revision = revision
                return request
            }
            try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: orientation).perform(requests)
            for observation in requests.flatMap({ $0.results ?? [] }) {
                var box = observation.boundingBox
                if orientation == .upMirrored { box.origin.x = 1 - box.maxX }
                found.append(VNFaceObservation(boundingBox: box))
            }
        }
        return found.reduce(into: []) { kept, face in
            if !kept.contains(where: { overlaps($0.boundingBox, face.boundingBox) }) { kept.append(face) }
        }
    }

    /// Whether two boxes are the same face: they share at least a third of the smaller one.
    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        guard !shared.isNull, !shared.isEmpty else { return false }
        return shared.width * shared.height > min(a.width * a.height, b.width * b.height) / 3
    }

    /// MuseTalk v1.5's crop: the landmarks' width, from the nose bridge mirrored above it down to the chin plus a margin.
    static func museTalkFace(points: [CGPoint], jaw: [CGPoint], noseCrest: [CGPoint]?, frame: CGSize, model: LipSyncModel = .museTalk15) -> LipSyncFace? {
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
        let chinMargin: CGFloat = model == .museTalk15 ? max(4, (frame.height * 0.014).rounded()) : 0
        let lower = min(frame.height, chin + chinMargin)
        let box = CGRect(x: max(0, left), y: upper, width: min(frame.width, right) - max(0, left), height: lower - upper).integral
            .intersection(CGRect(origin: .zero, size: frame))
        guard box.width >= 40, box.height >= 40 else { return nil }
        return LipSyncFace(box: box, jaw: jaw)
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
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
            return LipSyncFace(box: box, jaw: face.jaw.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }, lips: face.lips)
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

    private static func render(asset: AVAsset, track: AVAssetTrack, faces: [[LipSyncFace]], audio: LipSyncAudio,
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
            guard let last = pending.last else { return }
            guard faces.indices.contains(last.index) else { throw LipSyncError.video("The clip changed frame count while rendering.") }
            let mouths = pending.flatMap { item in
                faces[item.index].map { (pixels: item.pixels, index: item.index, face: $0) }
            }
            for offset in stride(from: 0, to: mouths.count, by: batch) {
                try Task.checkCancellation()
                let chunk = mouths[offset ..< min(offset + batch, mouths.count)]
                let crops = try chunk.map { try crop($0.pixels, to: $0.face.box) }
                let generated = try paint(crops, frames: chunk.map(\.index), audio: audio, models: models)
                for (item, rgb) in zip(chunk, generated) { try blend(rgb, into: item.pixels, face: item.face) }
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

    static let colors = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bgra = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    static func withContext<T>(_ pixels: CVPixelBuffer, _ body: (CGContext) throws -> T) throws -> T {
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
    /// one UNet pass with the frames' audio, and the decoded faces. With a strength above 1 the same faces are also
    /// painted for silence, and each latent is pushed past the voiced one, away from the resting mouth.
    static func paint(_ crops: [[UInt8]], frames: [Int], audio: LipSyncAudio, models: LipSyncModels) throws -> [[UInt8]] {
        let count = crops.count
        let pixels = MLXArray(Data(crops.joined()), [count, 256, 256, 3], type: UInt8.self).asType(.float32) / 255
        let upper = (MLXArray(0 ..< Int32(256))[0..., .newAxis, .newAxis] .< 128).asType(.float32)
        let encoded = try models.vae.encode(concatenated([pixels * upper, pixels], axis: 0) * 2 - 1)
        let latents = concatenated([encoded[0 ..< count], encoded[count ..< 2 * count]], axis: 3)
        let indices = MLXArray(frames.map { Int32(min($0, audio.voiced.dim(0) - 1)) })
        var predicted: MLXArray
        if let silent = audio.silent {
            let both = try models.unet(concatenated([latents, latents], axis: 0),
                                       audio: concatenated([audio.voiced[indices], silent[indices]], axis: 0))
            let voiced = both[0 ..< count], rest = both[count ..< 2 * count]
            predicted = rest + (voiced - rest) * audio.strength
        } else {
            predicted = try models.unet(latents, audio: audio.voiced[indices])
        }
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
              let mask = mask(for: face, mouthOnly: true) else { throw LipSyncError.video("A synced face cannot be blended.") }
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
    static func mask(for face: LipSyncFace, mouthOnly: Bool = false) -> CGImage? {
        let width = Int(face.box.width), height = Int(face.box.height)
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(gray: 1, alpha: 1)
        let local = face.jaw.map { CGPoint(x: $0.x - face.box.minX, y: h - ($0.y - face.box.minY)) }
        if mouthOnly {
            let lips = face.lips ?? CGRect(x: face.box.minX + w * 0.25, y: face.box.minY + h * 0.61,
                                           width: w * 0.5, height: h * 0.18)
            let area = lips.insetBy(dx: -w * 0.06, dy: -h * 0.07)
            context.fillEllipse(in: CGRect(x: area.minX - face.box.minX, y: face.box.maxY - area.maxY,
                                           width: area.width, height: area.height))
        } else if local.count >= 3 {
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

/// The Whisper features of each frame, and of silence when the mouth is pushed further than MuseTalk moves it.
struct LipSyncAudio: @unchecked Sendable {
    var voiced: MLXArray
    var silent: MLXArray?
    var strength: Float
}

/// Follows one face through a clip. The tracked area keeps the face when the detector misses it; detections on the area
/// give its landmarks and put the tracker back on the face.
struct LipSyncFaceFollower {
    private var target: CGRect?
    private var request: VNTrackObjectRequest?
    private var sequence = VNSequenceRequestHandler()
    /// Frames in a row where the tracker was unsure. The face has gone once there are many.
    private var unsure = 0

    init(target: CGRect?) { self.target = target }

    mutating func next(_ pixels: CVPixelBuffer) throws -> LipSyncFace? {
        try next(pixels, detected: LipSyncEngine.faces(in: pixels)) { try LipSyncEngine.faces(in: pixels, thorough: true) }
    }

    mutating func next(_ pixels: CVPixelBuffer, detected: [LipSyncFace], thorough: () throws -> [LipSyncFace]) throws -> LipSyncFace? {
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        var area = target
        if let current = request {
            try sequence.perform([current], on: pixels, orientation: .up)
            if let observation = current.results?.first as? VNDetectedObjectObservation {
                current.inputObservation = observation
                if observation.confidence >= 0.3 {
                    area = Self.pixels(observation.boundingBox, in: size)
                    unsure = 0
                } else {
                    unsure += 1
                }
            }
        }
        if unsure > 15 { area = target }
        var face = LipSyncEngine.pick(detected, near: area)
        if face == nil { face = LipSyncEngine.pick(try thorough(), near: area) }
        if let face {
            target = face.box
            // The tracker is put back on the face when it has drifted off it.
            if request == nil || unsure > 0 || area.map({ LipSyncEngine.iou($0, face.box) < 0.5 }) ?? true { follow(face.box, in: size) }
            return face
        }
        guard let area, unsure == 0 else { return nil }
        target = area
        if request == nil { follow(area, in: size) }
        // A drawn face no detector sees: the tracked area is painted as a face the user marked.
        return LipSyncStillEngine.marked(area, in: size)
    }

    /// Puts the tracker back on a box, as detections are more exact than tracking. Vision allows only a few trackers at a
    /// time, so the old one goes with its sequence handler.
    private mutating func follow(_ box: CGRect, in size: CGSize) {
        let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: Self.normalised(box, in: size)))
        request.trackingLevel = .accurate
        self.request = request
        sequence = VNSequenceRequestHandler()
        unsure = 0
    }

    static func normalised(_ box: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: box.minX / size.width, y: 1 - box.maxY / size.height, width: box.width / size.width, height: box.height / size.height)
    }

    static func pixels(_ box: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height).integral
    }
}
