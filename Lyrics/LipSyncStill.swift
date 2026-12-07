import Accelerate
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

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
        /// Mouths fitted earlier for this picture and face. Choosing other singers only changes when they show.
        var mouths: [Data]?
    }

    var image: Data
    /// A local recording aligned with the song's timeline: the song itself or its vocal track.
    var audio: URL
    var start: Double
    var end: Double
    /// The singing faces. Each mouth follows only its own singers' lines.
    var singers: [Singer]
    /// The image model that draws the mouths. It must accept a reference picture.
    var artwork: ArtworkConfiguration
}

struct LipSyncStillResult: Sendable {
    /// JPEG copies of the picture. With one face, from closed to wide open; with several, one per mix of their mouths,
    /// the first with every mouth closed.
    var mouths: [Data]
    var fps: Double
    var start: Double
    /// One base-36 digit per frame: the copy in `mouths` that shows.
    var track: String
    /// Each singer's three fitted mouths, closed to open, to reuse when only the lines change. Nil for a face that never sings.
    var fitted: [[Data]?]
}

/// Makes a still sing without turning it into a clip. The image model redraws the picture three times with a closed,
/// a half-open and an open mouth. Each drawing is aligned to the original by its face landmarks and only the mouth is
/// blended back in, so nothing else moves. The vocals' loudness chooses which mouth shows, 15 times a second.
/// Several faces can sing: each gets its own three mouths and follows only its singers' lines.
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
        guard job.end > job.start, job.start.isFinite, job.end.isFinite else { throw LipSyncError.video("This scene has invalid timestamps.") }
        guard !job.singers.isEmpty else { throw LipSyncError.video("Choose a face to sing.") }
        guard job.singers.count <= maxSingers else { throw LipSyncError.video("Up to \(maxSingers) faces can sing in one picture.") }
        progress(0.02, "Listening to the vocals…")
        let samples = try LipSyncEngine.audio(job.audio, start: job.start, duration: job.end - job.start)
        let frames = max(1, Int(((job.end - job.start) * fps).rounded(.up)))
        let shapes = job.singers.map { shapes(samples, frames: frames, sung: $0.sung, start: job.start) }
        guard shapes.contains(where: { $0 != nil }) else {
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
        // A face whose singers are silent in this scene keeps the picture's own mouth.
        let singing = job.singers.indices.filter { shapes[$0] != nil }
        let missing = singing.filter { job.singers[$0].mouths?.count != Shape.allCases.count }
        if !missing.isEmpty, !canDraw(job.artwork) {
            throw ArtworkError("Choose an image model that accepts a reference picture (Codex, Vercel AI Gateway or OpenAI-compatible) in Artwork Settings.")
        }

        let artist = VideoArtist(job.artwork)
        let total = missing.count * Shape.allCases.count
        final class Count: @unchecked Sendable { var value = 0; let lock = NSLock() }
        let count = Count()
        if total > 0 { progress(0.08, "Drawing \(total) mouths…") }
        let drawn = try await withThrowingTaskGroup(of: (Int, Shape, Data).self) { group in
            for index in missing {
                let who = singerDescription(job.singers[index].description, face: chosen[index], of: faces, width: size.width)
                for shape in Shape.allCases {
                    group.addTask {
                        let data = try await artist.draw(prompt(shape, singer: who), transparent: false, reference: job.image, plate: false)
                        let done = count.lock.withLock { count.value += 1; return count.value }
                        progress(0.08 + 0.8 * Double(done) / Double(total), "Drew \(done) of \(total) mouths…")
                        return (index, shape, data)
                    }
                }
            }
            var result: [Int: [Shape: Data]] = [:]
            for try await (index, shape, data) in group { result[index, default: [:]][shape] = data }
            return result
        }
        progress(0.9, "Fitting the mouths to the picture…")
        var fitted = [[Data]?](repeating: nil, count: job.singers.count)
        for index in singing {
            if let pictures = drawn[index] {
                fitted[index] = try Shape.allCases.map { try compose(pictures[$0]!, onto: image, face: chosen[index]) }
            } else {
                fitted[index] = job.singers[index].mouths
            }
        }
        try Task.checkCancellation()

        progress(0.95, "Mixing the mouths…")
        let parts = try singing.map { index in
            (face: chosen[index], mouths: try fitted[index]!.map(picture), shapes: shapes[index]!)
        }
        let mixed = try mix(parts, onto: image, frames: frames)
        progress(1, "Finishing…")
        return LipSyncStillResult(mouths: mixed.mouths, fps: fps, start: job.start, track: mixed.track, fitted: fitted)
    }

    /// The pictures that show and the base-36 digit of the one in each frame. One face keeps its closed, half-open and open
    /// pictures as they are; several faces get one picture per mix of their mouths that the scene uses, all closed first.
    static func mix(_ parts: [(face: LipSyncFace, mouths: [CGImage], shapes: [Int])], onto original: CGImage, frames: Int) throws -> (mouths: [Data], track: String) {
        if parts.count == 1, let only = parts.first {
            return (try only.mouths.map(jpeg), only.shapes.prefix(frames).map { String($0, radix: 36) }.joined())
        }
        var mixes: [[Int]] = [Array(repeating: 0, count: parts.count)], track = ""
        for frame in 0 ..< frames {
            let mix = parts.map { frame < $0.shapes.count ? $0.shapes[frame] : 0 }
            let index = mixes.firstIndex(of: mix) ?? { mixes.append(mix); return mixes.count - 1 }()
            track += String(index, radix: 36)
        }
        guard mixes.count <= 36 else { throw LipSyncError.video("Too many faces sing at once in this scene.") }
        return (try mixes.map { try jpeg(paint($0, parts: parts, onto: original)) }, track)
    }

    /// The picture with each face's chosen mouth blended in through its own mask.
    static func paint(_ mix: [Int], parts: [(face: LipSyncFace, mouths: [CGImage], shapes: [Int])], onto original: CGImage) throws -> CGImage {
        let size = CGSize(width: original.width, height: original.height)
        guard let context = CGContext(data: nil, width: original.width, height: original.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: LipSyncEngine.colors, bitmapInfo: LipSyncEngine.bgra) else {
            throw LipSyncError.video("The mouths could not be mixed.")
        }
        context.draw(original, in: CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        for (part, shape) in zip(parts, mix) {
            let face = part.face, mouth = part.mouths[min(shape, part.mouths.count - 1)]
            guard let crop = mouth.cropping(to: face.box), let mask = LipSyncEngine.mask(for: face) else { continue }
            let rect = CGRect(x: face.box.minX, y: size.height - face.box.maxY, width: face.box.width, height: face.box.height)
            context.saveGState()
            context.clip(to: rect, mask: mask)
            context.draw(crop, in: rect)
            context.restoreGState()
        }
        guard let image = context.makeImage() else { throw LipSyncError.video("The mouths could not be mixed.") }
        return image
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

    static func prompt(_ shape: Shape, singer: String) -> String {
        """
        Edit the attached picture. Return the same picture with only one change: the mouth of \(singer).
        New mouth: \(shape.instruction).
        Keep everything else exactly as it is: the framing and camera, the picture's size and aspect ratio, the pose and head angle, \
        the eyes, brows, nose and face shape, the hair, clothes, background, lighting, colours and art style. \
        Do not crop, zoom, move, restyle or redraw anything else, and do not change any other person.
        No text, letters, captions, logos or watermarks.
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

    // MARK: Fitting a drawn mouth

    /// The drawn picture moved onto the original by its face landmarks, with only the mouth area blended in.
    /// Models redraw at their own size and framing, so the whole drawing is never used.
    static func compose(_ drawn: Data, onto original: CGImage, face: LipSyncFace) throws -> Data {
        let generated = try picture(drawn)
        let size = CGSize(width: original.width, height: original.height)
        let fit = try alignment(of: generated, to: original, face: face)
        guard let aligned = render(generated, transform: fit, size: size),
              let crop = aligned.cropping(to: face.box), let mask = LipSyncEngine.mask(for: face),
              let context = CGContext(data: nil, width: original.width, height: original.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: LipSyncEngine.colors, bitmapInfo: LipSyncEngine.bgra) else {
            throw LipSyncError.video("The drawn mouth could not be fitted to the picture.")
        }
        let matched = matchingColour(crop, to: original.cropping(to: face.box)) ?? crop
        context.draw(original, in: CGRect(origin: .zero, size: size))
        let rect = CGRect(x: face.box.minX, y: size.height - face.box.maxY, width: face.box.width, height: face.box.height)
        context.interpolationQuality = .high
        context.clip(to: rect, mask: mask)
        context.draw(matched, in: rect)
        guard let image = context.makeImage() else { throw LipSyncError.video("The drawn mouth could not be fitted to the picture.") }
        return try jpeg(image)
    }

    /// Maps the drawn picture's pixels onto the original's, top-left coordinates: by the singer's face when the model kept it
    /// recognisable, otherwise by filling the frame as the model was asked to keep it.
    static func alignment(of generated: CGImage, to original: CGImage, face: LipSyncFace) throws -> CGAffineTransform {
        let source = CGSize(width: generated.width, height: generated.height), target = CGSize(width: original.width, height: original.height)
        let fill = max(target.width / source.width, target.height / source.height)
        let filled = CGAffineTransform(a: fill, b: 0, c: 0, d: fill,
                                       tx: (target.width - source.width * fill) / 2, ty: (target.height - source.height * fill) / 2)
        let wanted = CGPoint(x: face.box.midX, y: face.box.midY)
        // Only the singer's own landmarks: a marked face Vision cannot see must not be matched to someone beside it.
        let reach = max(face.box.width, face.box.height) * 0.6
        guard let mine = try landmarks(in: original).min(by: { distance($0.centre, wanted) < distance($1.centre, wanted) }),
              distance(mine.centre, wanted) < reach else { return filled }
        // Where the face would be if the model kept the framing, so the right face is matched among several.
        let expected = mine.centre.applying(filled.inverted())
        guard let theirs = try landmarks(in: generated).min(by: { distance($0.centre, expected) < distance($1.centre, expected) }),
              distance(theirs.centre, expected) < reach / fill,
              theirs.points.count == mine.points.count, let fit = similarity(from: theirs.points, to: mine.points) else { return filled }
        let scale = sqrt(fit.a * fit.a + fit.b * fit.b)
        // A wildly different scale means the model drew someone else or another framing.
        guard (fill * 0.6 ... fill * 1.6).contains(scale) else { return filled }
        return fit
    }

    /// The least-squares rotation, uniform scale and shift that takes one set of points onto another.
    static func similarity(from source: [CGPoint], to target: [CGPoint]) -> CGAffineTransform? {
        guard source.count == target.count, source.count >= 3 else { return nil }
        let n = CGFloat(source.count)
        let ps = CGPoint(x: source.map(\.x).reduce(0, +) / n, y: source.map(\.y).reduce(0, +) / n)
        let pt = CGPoint(x: target.map(\.x).reduce(0, +) / n, y: target.map(\.y).reduce(0, +) / n)
        var a: CGFloat = 0, b: CGFloat = 0, norm: CGFloat = 0
        for (p, q) in zip(source, target) {
            let x = p.x - ps.x, y = p.y - ps.y, u = q.x - pt.x, v = q.y - pt.y
            a += x * u + y * v
            b += x * v - y * u
            norm += x * x + y * y
        }
        guard norm > 0 else { return nil }
        let cos = a / norm, sin = b / norm
        return CGAffineTransform(a: cos, b: sin, c: -sin, d: cos, tx: pt.x - (cos * ps.x - sin * ps.y), ty: pt.y - (sin * ps.x + cos * ps.y))
    }

    private struct Landmarks { var centre: CGPoint; var points: [CGPoint] }

    /// Every face's 76 landmarks in top-left pixel coordinates.
    private static func landmarks(in image: CGImage) throws -> [Landmarks] {
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = try LipSyncEngine.candidates(in: try pixelBuffer(image))
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        let size = CGSize(width: image.width, height: image.height)
        return (request.results ?? []).compactMap { observation in
            guard let points = observation.landmarks?.allPoints?.pointsInImage(imageSize: size), points.count >= 10 else { return nil }
            let flipped = points.map { CGPoint(x: $0.x, y: size.height - $0.y) }
            let centre = CGPoint(x: flipped.map(\.x).reduce(0, +) / CGFloat(flipped.count), y: flipped.map(\.y).reduce(0, +) / CGFloat(flipped.count))
            return Landmarks(centre: centre, points: flipped)
        }
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    /// The drawn picture placed in the original's frame by a top-left transform.
    private static func render(_ image: CGImage, transform: CGAffineTransform, size: CGSize) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: LipSyncEngine.colors, bitmapInfo: LipSyncEngine.bgra) else { return nil }
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(transform)
        context.translateBy(x: 0, y: CGFloat(image.height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// Nudges the drawn face's average colour towards the original's, so the blended edge does not show.
    private static func matchingColour(_ drawn: CGImage, to original: CGImage?) -> CGImage? {
        guard let original, let a = rgba(drawn), let b = rgba(original), a.bytes.count == b.bytes.count else { return nil }
        var sums = [Double](repeating: 0, count: 6)
        for pixel in stride(from: 0, to: a.bytes.count, by: 4) {
            for channel in 0 ..< 3 { sums[channel] += Double(a.bytes[pixel + channel]); sums[channel + 3] += Double(b.bytes[pixel + channel]) }
        }
        let gains = (0 ..< 3).map { min(1.15, max(0.87, sums[$0 + 3] / max(1, sums[$0]))) }
        var bytes = a.bytes
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            for channel in 0 ..< 3 { bytes[pixel + channel] = UInt8(min(255, Double(bytes[pixel + channel]) * gains[channel])) }
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: a.width, height: a.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: a.width * 4, space: LipSyncEngine.colors,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func rgba(_ image: CGImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: LipSyncEngine.colors, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? (bytes, image.width, image.height) : nil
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
