import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CharacterAppearance: Codable, Hashable, Identifiable, Sendable {
    static let defaultName = "Default"
    var name: String
    var age: String
    var look: String
    var sheet: Data?
    var sheetKey: String?
    var id: String { name }
    var description: String { age.isEmpty ? look : "Age \(age). \(look)" }
}

extension UTType {
    static let lyricCast = UTType(exportedAs: "app.rxlab.lyric-cast")
}

/// Characters saved to disk with their model sheets, so another song's storyboard can reuse them.
struct CharacterDesignFile: Codable, Sendable {
    static let format = "com.lyricstudio.characters"
    static let fileExtension = "lyriccast"

    struct Entry: Codable, Hashable, Sendable {
        var name: String
        var look: String
        var style: String
        var turnaround: Data?
        var details: Data?
        var turnaroundInstructions: String?
        var detailInstructions: String?
        var appearances: [CharacterAppearance]?
    }

    var format = Self.format
    var version = 1
    var exported = Date()
    var characters: [Entry]
}

extension CharacterDesignFile {
    init(data: Data) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(Self.self, from: data), file.format == Self.format else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "This file is not a Lyric Studio character file."])
        }
        guard file.version <= 1 else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "This character file was saved by a newer version of Lyric Studio."])
        }
        self = file
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    static func read(_ url: URL) throws -> Self {
        try Self(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// Downsample at decode time so a model sheet fits within Quick Look's drawing budget.
    static func image(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}
