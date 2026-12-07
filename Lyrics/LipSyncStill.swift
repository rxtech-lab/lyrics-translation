import Accelerate
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// One still to make sing: its picture and the part of the song that plays over it.
struct LipSyncStillJob: Sendable {
    /// One face that sings, and the lines it follows.
    struct Singer: Sendable {
        /// The face's box in the picture's top-left pixels: one `faces(in:)` found or one the user marked.
        /// Nil picks the largest face found.
        var face: CGRect?
        /// Song times when this face's singers sing. Nil lets the whole recording move the mouth.
        var sung: [ClosedRange<Double>]?
        /// Who sings, as the picture describes them, so the model changes the right mouth.
        var description: String?
    }

    var image: Data
    /// A local recording aligned with the song's timeline: the song itself or its vocal track.
    var audio: URL
    var start: Double
    var end: Double
    /// The singing faces. Each mouth follows only its own singers' lines.
    var singers: [Singer]
    /// The image model that redraws the frames. It must accept a reference picture.
    var artwork: ArtworkConfiguration
    /// Earlier frames for this source picture and model, keyed by their edit prompts.
    var cachedFrames: [String: Data] = [:]
}

struct LipSyncStillResult: Sendable {
    /// Complete JPEG frames, with the resting pose first.
    var frames: [Data]
    var fps: Double
    var start: Double
    /// One base-36 digit per playback frame: the index in the frame array that shows.
    var track: String
    var drawings: [String: Data]
}

/// Redraws the complete still for each mouth pose the scene needs. Vocal levels and the linked singers' lyric timing
/// select a drawing 15 times a second.
enum LipSyncStillEngine {
    /// Mouth changes per second. Hand-drawn animation changes mouths about this often.
    static let fps = 15.0
    /// Three faces with three mouths each make 27 mixes, which fit one base-36 digit per frame.
    static let maxSingers = 3

    enum Shape: Int, CaseIterable, Sendable {
        case closed, half, open

        var instruction: String {
            switch self {
            case .closed: "lips gently closed and relaxed, as between two sung words"
            case .half: "lips slightly parted in the middle of a sung word, a small opening that shows a hint of the upper teeth"
            case .open: "mouth open wide singing a long “ah”, the jaw lowered, the upper teeth and the inside of the mouth visible"
            }
        }
    }

    /// Whether an image setup can redraw a picture from a reference. Flowcy draws from text alone.
    static func canDraw(_ artwork: ArtworkConfiguration) -> Bool {
        artwork.provider == .codex || (artwork.usesEndpoint && artwork.model != nil)
    }

    static func run(_ job: LipSyncStillJob, progress: @escaping @Sendable (Double, String) -> Void) async throws -> LipSyncStillResult {
        let artist = VideoArtist(job.artwork)
        return try await run(job, draw: { prompt, reference in
            try await artist.draw(prompt, transparent: false, reference: reference, plate: false)
        }, progress: progress)
    }

    static func run(_ job: LipSyncStillJob, draw: @escaping @Sendable (String, Data) async throws -> Data,
                    progress: @escaping @Sendable (Double, String) -> Void) async throws -> LipSyncStillResult {
        let frameCount = ((job.end - job.start) * fps).rounded(.up)
        guard job.start.isFinite, job.end.isFinite, frameCount > 0, frameCount < Double(Int.max) else {
            throw LipSyncError.video("This scene has invalid timestamps.")
        }
        guard !job.singers.isEmpty else { throw LipSyncError.video("Choose a face to sing.") }
        guard job.singers.count <= maxSingers else { throw LipSyncError.video("Up to \(maxSingers) faces can sing in one picture.") }
        progress(0.02, "Listening to the vocals…")
        let samples = try LipSyncEngine.audio(job.audio, start: job.start, duration: job.end - job.start)
        let frames = Int(frameCount)
        let shapes = job.singers.map { shapes(samples, frames: frames, sung: $0.sung, start: job.start) }
        let active = job.singers.indices.filter { shapes[$0] != nil }
        guard !active.isEmpty else {
            throw LipSyncError.audio("No one you chose sings during this scene. Choose other singers, or check the word timing in Karaoke.")
        }
        try Task.checkCancellation()

        progress(0.05, "Finding the faces…")
        let image = try picture(job.image)
        let size = CGSize(width: image.width, height: image.height)
        var faces = try detect(image), chosen: [LipSyncFace] = []
        for singer in job.singers {
            let pick = try choose(singer.face, among: faces, size: size)
            chosen.append(pick.face)
            faces = pick.faces
        }
        let descriptions = active.map { singerDescription(job.singers[$0].description, face: chosen[$0], of: faces, width: size.width) }
        let plan = framePlan(active.compactMap { shapes[$0] }, frames: frames)
        let prompts = plan.poses.map { prompt(Array(zip(descriptions, $0))) }
        var drawings = job.cachedFrames.filter { prompts.contains($0.key) }
        let missing = prompts.filter { drawings[$0] == nil }
        if !missing.isEmpty {
            guard canDraw(job.artwork) else {
                throw ArtworkError("Choose an image model that accepts a reference picture in Image Settings.")
            }
            let total = missing.count
            let drawFrame: @Sendable (String) async throws -> (String, Data) = { prompt in
                try Task.checkCancellation()
                let data = try await draw(prompt, job.image)
                try Task.checkCancellation()
                return (prompt, try completeFrame(data))
            }
            progress(0.08, "Generating \(total) full-image frames…")
            try await withThrowingTaskGroup(of: (String, Data).self) { group in
                let initial = missing.prefix(VideoArtist.parallel)
                var pending = missing.dropFirst(initial.count).makeIterator()
                for instruction in initial {
                    group.addTask { try await drawFrame(instruction) }
                }
                var done = 0
                for try await (instruction, data) in group {
                    drawings[instruction] = data
                    done += 1
                    progress(0.08 + 0.87 * Double(done) / Double(total), "Generated \(done) of \(total) frames…")
                    try Task.checkCancellation()
                    if let instruction = pending.next() {
                        group.addTask { try await drawFrame(instruction) }
                    }
                }
            }
        }
        try Task.checkCancellation()
        let images = try prompts.map { instruction in
            guard let image = drawings[instruction] else { throw ArtworkError("The image model did not finish all the lip-sync frames.") }
            return image
        }
        progress(1, "Preparing playback…")
        return LipSyncStillResult(frames: images, fps: fps, start: job.start, track: plan.track, drawings: drawings)
    }

    /// Index zero is always the resting pose for silence and scene boundaries.
    static func framePlan(_ shapes: [[Int]], frames: Int) -> (poses: [[Shape]], track: String) {
        let rest = Array(repeating: Shape.closed, count: shapes.count)
        var poses = [rest]
        var indices = [rest: 0]
        var track = ""
        track.reserveCapacity(frames)
        for frame in 0 ..< frames {
            let pose = shapes.map { Shape.allCases[$0[frame]] }
            let index = indices[pose] ?? poses.count
            if index == poses.count {
                poses.append(pose)
                indices[pose] = index
            }
            track += String(index, radix: 36)
        }
        return (poses, track)
    }

    /// Keeps the generated frame's pixels and applies the same centered widescreen crop as the scene player.
    private static func completeFrame(_ data: Data) throws -> Data {
        guard let frame = ArtworkPNG.widescreenCrop(try picture(data)) else {
            throw ArtworkError("The image model returned a frame too small to use.")
        }
        return try jpeg(frame)
    }

    /// The singing face and every face in the picture, left to right. A chosen box no detected face matches was marked by
    /// the user, so it is added as a face of its own.
    static func choose(_ box: CGRect?, among detected: [LipSyncFace], size: CGSize) throws -> (face: LipSyncFace, faces: [LipSyncFace]) {
        guard let box else {
            guard !detected.isEmpty else { throw LipSyncError.video(noFaceMessage) }
            return (largest(detected), detected)
        }
        if let match = detected.first(where: { $0.box == box }) ?? detected.first(where: { LipSyncEngine.overlaps($0.box, box) }) {
            return (match, detected)
        }
        guard let face = marked(box, in: size) else { throw LipSyncError.video("The marked face is too small. Drag around the whole face.") }
        return (face, (detected + [face]).sorted { $0.box.midX < $1.box.midX })
    }

    static let noFaceMessage = "No face was found in this picture. Drag around the singer's face to mark it."

    /// A face the user dragged around. The mouth sits in the lower half, so the blended area is the half ellipse below the
    /// middle of the box, as the jaw line of a detected face bounds it.
    static func marked(_ box: CGRect, in size: CGSize) -> LipSyncFace? {
        let box = box.integral.intersection(CGRect(origin: .zero, size: size))
        guard !box.isNull, box.width >= 24, box.height >= 24 else { return nil }
        let jaw = (0 ... 16).map { step -> CGPoint in
            let angle = Double.pi * Double(step) / 16
            return CGPoint(x: box.midX - cos(angle) * box.width / 2 * 0.9, y: box.midY + sin(angle) * box.height / 2 * 0.95)
        }
        return LipSyncFace(box: box, jaw: jaw)
    }

    static func largest(_ faces: [LipSyncFace]) -> LipSyncFace {
        faces.max { $0.box.width * $0.box.height < $1.box.width * $1.box.height }!
    }

    static func prompt(_ poses: [(singer: String, shape: Shape)]) -> String {
        let changes = poses.map { "- \($0.singer): \($0.shape.instruction)." }.joined(separator: "\n")
        return """
        Edit the attached picture into one complete animation frame. Show the entire reference composition, including all characters and the background.
        Change the mouth and natural jaw expression of the following characters only:
        \(changes)

        Match the reference as closely as possible. Lock the camera, crop, character positions, head angles, eyes, hair, clothes, \
        background, lighting, colours and art style across frames. Keep other people unchanged. \
        Use the same widescreen framing, with no zoom, inset, panel layout, lettering, borders or watermark.
        """
    }

    /// Names the singing face so the model edits the right one: who it is and, among several faces, where it is.
    static func singerDescription(_ singer: String?, face: LipSyncFace, of faces: [LipSyncFace], width: CGFloat) -> String {
        let name = singer?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard faces.count > 1 else { return name.map { "the singer (\($0))" } ?? "the person singing" }
        let x = face.box.midX / max(1, width)
        let place = x < 0.38 ? "on the left" : x > 0.62 ? "on the right" : "in the middle"
        let order = faces.sorted { $0.box.midX < $1.box.midX }.firstIndex(of: face).map { " (face \($0 + 1) of \(faces.count) from the left)" } ?? ""
        return "\(name.map { "\($0), " } ?? "")the person \(place) of the picture\(order)"
    }

    /// The faces in a picture and its size, for choosing who sings.
    static func faces(in data: Data) throws -> (size: CGSize, boxes: [CGRect]) {
        let image = try picture(data)
        return (CGSize(width: image.width, height: image.height), try detect(image).map(\.box))
    }

    /// Every face Vision finds, trying harder than for a clip: pictures are often drawn, and there is only one frame.
    static func detect(_ image: CGImage) throws -> [LipSyncFace] {
        try LipSyncEngine.faces(in: try pixelBuffer(image), thorough: true)
    }

    // MARK: Timing

    static func isVoiced(_ frame: Int, sung: [ClosedRange<Double>]?, start: Double) -> Bool {
        guard let sung else { return true }
        let time = start + (Double(frame) + 0.5) / fps
        return sung.contains { $0.lowerBound - 0.06 <= time && time <= $0.upperBound + 0.12 }
    }

    /// Which mouth shows in each frame of the scene, from how loud the face's singers are. Nil when they do not sing in it.
    static func shapes(_ samples: [Float], frames: Int, sung: [ClosedRange<Double>]?, start: Double) -> [Int]? {
        var samples = samples
        if let sung { LipSyncEngine.gate(&samples, sung: sung, start: start) }
        let levels = levels(samples, frames: frames, sung: sung, start: start)
        guard levels.contains(where: { $0 != nil }) else { return nil }
        return shapes(levels, closed: 0, half: 0.5, open: 1)
    }

    /// Loudness of each frame relative to the loud sung frames; nil where no one sings.
    static func levels(_ samples: [Float], frames: Int, sung: [ClosedRange<Double>]?, start: Double) -> [Double?] {
        let step = Double(LipSyncAudioFeatures.sampleRate) / fps
        let rms = (0 ..< frames).map { frame -> Double in
            let from = min(samples.count, Int(Double(frame) * step)), to = min(samples.count, Int(Double(frame + 1) * step))
            guard to > from else { return 0 }
            return Double(vDSP.rootMeanSquare(samples[from ..< to]))
        }
        let peak = rms.max() ?? 0
        let voiced = rms.indices.filter { isVoiced($0, sung: sung, start: start) && rms[$0] > max(1e-4, peak * 0.04) }
        let loud = voiced.map { rms[$0] }.sorted()
        guard !loud.isEmpty else { return Array(repeating: nil, count: frames) }
        let reference = max(1e-6, loud[min(loud.count - 1, Int(Double(loud.count - 1) * 0.85))])
        let set = Set(voiced)
        return rms.indices.map { set.contains($0) ? rms[$0] / reference : nil }
    }

    /// Which mouth shows in each frame: closed while no one sings, otherwise the shape nearest to the frame's score.
    /// A shape that lasts a single frame between two equal ones is dropped, so the mouth does not flicker.
    static func track(_ scores: [Double?], closed: Double, half: Double, open: Double) -> String {
        shapes(scores, closed: closed, half: half, open: open).map(String.init).joined()
    }

    static func shapes(_ scores: [Double?], closed: Double, half: Double, open: Double) -> [Int] {
        let low = (closed + half) / 2, high = (half + open) / 2
        var shapes = scores.map { score -> Int in
            guard let score else { return 0 }
            return score < low ? 0 : score < high || open <= half ? 1 : 2
        }
        if shapes.count > 2 {
            for index in 1 ..< shapes.count - 1 where shapes[index - 1] == shapes[index + 1] && shapes[index] != shapes[index - 1] {
                shapes[index] = shapes[index - 1]
            }
        }
        return shapes
    }

    // MARK: Pictures

    static func picture(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw LipSyncError.video("This picture cannot be read.") }
        return image
    }

    private static func pixelBuffer(_ image: CGImage) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { throw LipSyncError.video("This picture is too large to read.") }
        try LipSyncEngine.withContext(buffer) { $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) }
        return buffer
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw LipSyncError.video("The singing picture cannot be saved.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw LipSyncError.video("The singing picture cannot be saved.") }
        return data as Data
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
