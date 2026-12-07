import Foundation

/// Keeps each song's soundtrack on this Mac so it can also be used for lip sync and export.
struct StoryboardMusicStore {
    static let didChange = Notification.Name("StoryboardMusicStore.didChange")

    struct Selection: Codable, Equatable {
        fileprivate var recordingID = UUID()
        let name: String
        var usesLocal = true
    }

    var directory = URL.applicationSupportDirectory.appending(path: "LyricStudio/StoryboardMusic")
    var defaults = UserDefaults.standard

    func file(for selection: Selection) -> URL {
        let ext = (selection.name as NSString).pathExtension
        return directory.appending(path: selection.recordingID.uuidString)
            .appendingPathComponent("audio").appendingPathExtension(ext.isEmpty ? "m4a" : ext)
    }

    func load(for songID: UUID?) -> Selection? {
        guard let songID, let data = defaults.data(forKey: key(for: songID)),
              let selection = try? JSONDecoder().decode(Selection.self, from: data),
              FileManager.default.isReadableFile(atPath: file(for: selection).path) else { return nil }
        return selection
    }

    private func save(_ selection: Selection, for songID: UUID) throws {
        defaults.set(try JSONEncoder().encode(selection), forKey: key(for: songID))
        NotificationCenter.default.post(name: Self.didChange, object: songID)
    }

    func setUsesLocal(_ local: Bool, for songID: UUID?) throws {
        guard let songID, var selection = load(for: songID), selection.usesLocal != local else { return }
        selection.usesLocal = local
        try save(selection, for: songID)
    }

    @discardableResult
    func importRecording(_ source: URL, for documentMusicID: inout UUID?) throws -> Selection {
        let songID = documentMusicID ?? UUID()
        let previous = load(for: songID)
        let selection = Selection(name: source.lastPathComponent)
        let destination = file(for: selection)
        let folder = destination.deletingLastPathComponent()
        let manager = FileManager.default
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try manager.copyItem(at: source.resolvingSymlinksInPath(), to: destination)
            try save(selection, for: songID)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
        if let previous { try? manager.removeItem(at: file(for: previous).deletingLastPathComponent()) }
        documentMusicID = songID
        return selection
    }

    private func key(for songID: UUID) -> String { "storyboard.music." + songID.uuidString }
}
