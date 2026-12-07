import Foundation
import Vision

/// Which lyric lines move a mouth. Lyrics carry their speaker, so a scene can follow only the lines its actor sings.
enum LipSyncSingers {
    /// Stands for lines that have no speaker.
    static let unnamed = ""

    static func label(_ speaker: String) -> String { speaker == unnamed ? "Lines without a singer" : speaker }

    /// The singers in a speaker tag: "Hamilton & Washington" sings for both.
    static func parts(of speaker: String) -> [String] {
        speaker.replacing(#/\s+(?:and|with|feat\.?|ft\.?)\s+|[&,/+、＆]/#.ignoresCase(), with: "|")
            .split(separator: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// A speaker sings for a character when one of its names is the character's name, or one of the character's words.
    static func speaker(_ speaker: String, names character: String) -> Bool {
        let name = normalized(character)
        guard !name.isEmpty else { return false }
        let words = Set(name.split(separator: " ").map(String.init))
        return parts(of: speaker).map(normalized).contains { part in
            part == name || words.contains(part) || (!part.isEmpty && Set(part.split(separator: " ").map(String.init)).isSuperset(of: words))
        }
    }

    /// The speakers a scene follows when the user has not chosen: those that name someone in its cast.
    /// With no match the whole vocal moves the mouth, as before speakers were known.
    static func defaults(speakers: [String], cast: [String]) -> [String] {
        let named = speakers.filter { speaker in speaker != unnamed && cast.contains { self.speaker(speaker, names: $0) } }
        return named.isEmpty ? speakers : named
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension StoryboardStudio {
    /// Timed original lines that are sung during part of a scene, in song order.
    func sungLines(from start: Double, to end: Double) -> [(line: LyricLine, range: ClosedRange<Double>)] {
        songLines.compactMap { line in
            let words = TimedWord.resolve(line.originalTiming ?? []).compactMap { $0 }
            guard let first = words.map(\.lowerBound).min(), let last = words.map(\.upperBound).max(),
                  last > start, first < end else { return nil }
            return (line, first ... last)
        }
        .sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// The speakers of the lines sung in a scene, in the order they first sing; `LipSyncSingers.unnamed` for lines without one.
    func singers(in shot: VideoStoryboard.Shot) -> [String] {
        var result: [String] = []
        for (line, _) in sungLines(from: shot.start, to: shot.end) {
            let speaker = line.speaker ?? LipSyncSingers.unnamed
            if !result.contains(speaker) { result.append(speaker) }
        }
        return result
    }

    /// The singers a scene's lip sync follows: the user's choice, or those that name the scene's cast.
    func lipSyncSingers(for shot: VideoStoryboard.Shot) -> [String] {
        let available = singers(in: shot)
        if let chosen = shot.lipSyncSingers {
            let kept = chosen.filter(available.contains)
            if !kept.isEmpty || chosen.isEmpty { return kept }
        }
        return LipSyncSingers.defaults(speakers: available, cast: shot.cast)
    }

    /// Remembers whose lines move the mouth in a scene. It is a lip sync setting, so it does not start a version.
    func setLipSyncSingers(_ singers: [String], for shotID: String) {
        guard let index = board.shots.firstIndex(where: { $0.id == shotID }) else { return }
        editWithoutVersion { $0.shots[index].lipSyncSingers = singers }
    }
}

extension StoryboardStudio {
    /// Face links belong to their original picture or clip.
    func singingFaces(for shot: VideoStoryboard.Shot) -> [String: CGRect]? {
        let saved = shot.medium == .video ? shot.clipSingingFaces : shot.singingFaces
        let takeID = shot.medium == .video ? lipSyncSource(for: shot.id)?.id : shot.frameTakeID
        guard let saved, saved.frameTakeID == takeID else { return nil }
        return saved.faces.mapValues(\.rect)
    }

    /// Remembers which face sings each speaker’s lines. It is a lip sync setting, so it does not start a version.
    func setSingingFaces(_ faces: [String: CGRect], for shotID: String, frameTakeID: UUID) {
        guard let index = board.shots.firstIndex(where: { $0.id == shotID }) else { return }
        editWithoutVersion {
            let links = VideoStoryboard.SingingFaces(frameTakeID: frameTakeID, faces: faces.mapValues(VideoStoryboard.FaceBox.init))
            if $0.shots[index].medium == .video { $0.shots[index].clipSingingFaces = links }
            else { $0.shots[index].singingFaces = links }
        }
    }
}

extension LipSyncSingers {
    /// The speakers whose lines move one face: those chosen for it, and lines sung together, like “A & B”, that were not
    /// given a face of their own but name a singer it sings for.
    static func speakers(of face: CGRect, among available: [String], assignment: [String: CGRect]) -> [String] {
        available.filter { speaker in
            if let chosen = assignment[speaker] { return chosen == face }
            return parts(of: speaker).count > 1 && assignment.contains { name, box in
                box == face && name != unnamed && self.speaker(speaker, names: name)
            }
        }
    }

    /// The faces that sing, left to right, without repeats.
    static func singingFaces(_ assignment: [String: CGRect]) -> [CGRect] {
        assignment.values.reduce(into: [CGRect]()) { faces, box in if !faces.contains(box) { faces.append(box) } }
            .sorted { $0.midX < $1.midX }
    }
}

/// Compares local Vision image embeddings of the illustrated heads on the design sheets and in the scene.
enum LipSyncDesignMatcher {
    struct Design: Sendable {
        let name: String
        let sheets: [Data]
    }

    static func designs(in board: VideoStoryboard, shot: VideoStoryboard.Shot) -> [Design] {
        board.cast.filter { shot.cast.isEmpty || shot.cast.contains($0.name) }.compactMap { person in
            let sheets = board.references(for: person, in: shot)
            return sheets.isEmpty ? nil : Design(name: person.name, sheets: sheets)
        }
    }

    static func links(image: Data, faces: [CGRect], designs: [Design], speakers: [String]) throws -> [String: CGRect] {
        let frame = try LipSyncStillEngine.picture(image)
        let scene = faces.map { fingerprint(frame, crop: head(around: $0)) }
        var distances: [[Float]] = []
        for design in designs {
            try Task.checkCancellation()
            var best = Array(repeating: Float.infinity, count: faces.count)
            for sheet in design.sheets {
                try Task.checkCancellation()
                guard let picture = try? LipSyncStillEngine.picture(sheet) else { continue }
                let views = referenceViews(in: picture)
                for view in views {
                    try Task.checkCancellation()
                    guard let reference = fingerprint(picture, crop: view) else { continue }
                    for (index, head) in scene.enumerated() {
                        guard let head else { continue }
                        var distance: Float = .infinity
                        if (try? reference.computeDistance(&distance, to: head)) != nil {
                            best[index] = min(best[index], distance)
                        }
                    }
                }
            }
            distances.append(best)
        }
        let matches = matches(in: distances)
        var links: [String: CGRect] = [:]
        for speaker in speakers where LipSyncSingers.parts(of: speaker).count == 1 {
            let candidates = designs.indices.filter { LipSyncSingers.speaker(speaker, names: designs[$0].name) }
            guard candidates.count == 1, let character = candidates.first, let face = matches[character] else { continue }
            links[speaker] = faces[face]
        }
        return links
    }

    private static func referenceViews(in picture: CGImage) -> [CGRect] {
        if let faces = try? LipSyncStillEngine.detect(picture), !faces.isEmpty {
            return faces.sorted { $0.box.width > $1.box.width }.prefix(12).map { head(around: $0.box) }
        }
        // Stylized expression sheets sometimes produce no face landmarks. Compare local image regions so that
        // a close-up can still match without assuming where the artist placed it on the sheet.
        let width = CGFloat(picture.width), height = CGFloat(picture.height)
        return [0.22, 0.34, 0.5].flatMap { fraction -> [CGRect] in
            let side = min(width, height) * fraction
            let columns = max(1, Int(ceil((width - side) / (side * 0.55))))
            let rows = max(1, Int(ceil((height - side) / (side * 0.55))))
            return (0 ... rows).flatMap { row in
                (0 ... columns).map { column in
                    CGRect(x: (width - side) * CGFloat(column) / CGFloat(columns),
                           y: (height - side) * CGFloat(row) / CGFloat(rows), width: side, height: side)
                }
            }
        }
    }

    /// Some sheets are much closer in style to the entire scene. First require each design to single out a face.
    /// If several designs prefer the same face, only accept a clear winner among those candidates.
    static func matches(in distances: [[Float]]) -> [Int: Int] {
        let margin: Float = 0.035
        var candidates: [Int: [Int]] = [:]
        for (character, scores) in distances.enumerated() {
            let ranked = scores.indices.sorted { scores[$0] < scores[$1] }
            guard let face = ranked.first, scores[face] < 0.78 else { continue }
            if ranked.count > 1, scores[ranked[1]] - scores[face] < margin { continue }
            candidates[face, default: []].append(character)
        }
        var matches: [Int: Int] = [:]
        for (face, characters) in candidates {
            let ranked = characters.sorted { distances[$0][face] < distances[$1][face] }
            guard let best = ranked.first else { continue }
            if ranked.count > 1, distances[ranked[1]][face] - distances[best][face] < margin { continue }
            matches[best] = face
        }
        return matches
    }

    private static func head(around box: CGRect) -> CGRect {
        // Include the hairline and ears that distinguish stylized characters. Exclude most of the sheet or scene background.
        return CGRect(x: box.minX - box.width * 0.18, y: box.minY - box.height * 0.40,
                      width: box.width * 1.36, height: box.height * 1.48)
    }

    private static func fingerprint(_ image: CGImage, crop rect: CGRect) -> VNFeaturePrintObservation? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let crop = image.cropping(to: rect.integral.intersection(bounds)) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        try? VNImageRequestHandler(cgImage: crop).perform([request])
        return request.results?.first
    }
}
