import AVFoundation
import SwiftUI

/// Still frames of saved clips, made once per take.
@MainActor private enum ClipPosters {
    private static let cache = NSCache<NSUUID, NSImage>()

    static func cached(_ id: UUID) -> NSImage? { cache.object(forKey: id as NSUUID) }

    static func poster(_ id: UUID, _ data: Data) async -> NSImage? {
        if let image = cached(id) { return image }
        let frame = await Task.detached(priority: .utility) { () -> CGImage? in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("LyricVideo-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: file) }
            guard (try? data.write(to: file)) != nil else { return nil }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.maximumSize = CGSize(width: 720, height: 720)
            generator.appliesPreferredTrackTransform = true
            return try? await generator.image(at: .zero).image
        }.value
        guard let frame else { return nil }
        let image = NSImage(cgImage: frame, size: .zero)
        cache.setObject(image, forKey: id as NSUUID)
        return image
    }
}

/// The opening frame of a clip.
struct ClipPoster: View {
    let id: UUID
    let data: Data
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image = image ?? ClipPosters.cached(id) { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else { Rectangle().fill(.quaternary) }
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: "play.fill").font(.caption.bold()).foregroundStyle(.white)
                    .padding(6).background(.black.opacity(0.5), in: Circle()).padding(8)
            }
            .clipped()
            .task(id: id) { image = await ClipPosters.poster(id, data) }
    }
}

/// A take as a 16:9 still.
struct TakePicture: View {
    let take: VideoStoryboard.Take

    var body: some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if take.medium == .video { ClipPoster(id: take.id, data: take.data) }
                else { StoryboardPicture(data: take.data, key: take.id.uuidString) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// A picture at full size, or a clip with playback controls.
private struct FootagePlayer: View {
    let id: String
    let medium: StoryboardMedium
    let data: Data

    var body: some View {
        Group {
            if medium == .video { SavedClipPreview(data: data) } else { StoryboardPicture(data: data, key: id) }
        }
        .id(id)
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

extension VideoStoryboard.Take.Mark {
    var label: String { self == .regenerate ? "Regenerate" : "Refine" }
    var icon: String { self == .regenerate ? "arrow.trianglehead.2.clockwise" : "pencil.and.scribble" }
}

/// Keeps footage, or marks it for the next version. Refining asks what should change.
private struct FootageMarkMenu: View {
    let studio: StoryboardStudio
    let take: VideoStoryboard.Take
    @State private var refining = false

    var body: some View {
        Menu {
            Button("Keep", systemImage: "checkmark") { studio.annotate(take.id, mark: nil) }
            Button("Refine…", systemImage: VideoStoryboard.Take.Mark.refine.icon) { refining = true }
            Button("Regenerate", systemImage: VideoStoryboard.Take.Mark.regenerate.icon) { studio.annotate(take.id, mark: .regenerate) }
        } label: {
            Label(take.mark?.label ?? "Keep", systemImage: take.mark?.icon ?? "checkmark")
        }
        .fixedSize()
        .sensoryFeedback(.selection, trigger: take.mark)
        .sheet(isPresented: $refining) {
            RefineFootageSheet(note: take.note) { studio.annotate(take.id, mark: .refine, note: $0) }
        }
    }
}

private struct RefineFootageSheet: View {
    @State var note: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("What should change?") {
                    TextField("Change", text: $note, prompt: Text("Slower walk, warmer light…"), axis: .vertical)
                        .labelsHidden().lineLimit(5...10).focused($focused)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Refine Footage")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(note); dismiss() }
                        .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(width: 480, height: 320)
        .onAppear { focused = true }
    }
}

// MARK: Review

/// Every shot's footage, where the user decides what the next version keeps.
struct FootageReviewSheet: View {
    let studio: StoryboardStudio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let board = studio.board, marked = board.markedShots
        NavigationStack {
            List(board.shots) { shot in
                if let take = board.currentTake(of: shot) { row(shot, take) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Review Footage")
            .navigationSubtitle(summary(marked.map(\.take)))
            .navigationDestination(for: UUID.self) { id in
                if let take = studio.board.take(id) {
                    FootagePlayer(id: take.id.uuidString, medium: take.medium, data: take.data).padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle(studio.board.shots.first { $0.id == take.shotID }?.title ?? "Footage")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create Version \(board.nextVersion)") { dismiss(); studio.applyMarks() }
                        .disabled(marked.isEmpty || studio.isPlanning || studio.isDrawing)
                        .help("Generates the marked shots again and keeps all other footage.")
                }
            }
        }
        .frame(width: 820, height: 680)
    }

    private func summary(_ marked: [VideoStoryboard.Take]) -> String {
        guard !marked.isEmpty else { return "All footage is kept" }
        let refine = marked.filter { $0.mark == .refine }.count, regenerate = marked.count - refine
        return [regenerate == 0 ? nil : "\(regenerate) to regenerate", refine == 0 ? nil : "\(refine) to refine"].compactMap { $0 }.joined(separator: " · ")
    }

    private func row(_ shot: VideoStoryboard.Shot, _ take: VideoStoryboard.Take) -> some View {
        HStack(spacing: 16) {
            NavigationLink(value: take.id) {
                TakePicture(take: take).frame(width: 176).opacity(take.mark == .regenerate ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View \(shot.title)")
            VStack(alignment: .leading, spacing: 5) {
                Text(shot.title).font(.headline).lineLimit(1)
                Text("\(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                if take.mark == .refine {
                    Text(take.note).font(.callout).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            FootageMarkMenu(studio: studio, take: take)
        }
        .padding(.vertical, 6)
    }
}

// MARK: Takes of one shot

/// All footage ever generated for a shot, so an earlier take can be used again.
struct ShotFootageSheet: View {
    let studio: StoryboardStudio
    let shotID: String
    @State private var selected: UUID?
    @State private var deleting: VideoStoryboard.Take?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let shot = studio.board.shots.first { $0.id == shotID }
        let takes = studio.board.takes(for: shotID)
        let current = shot.flatMap { studio.board.currentTake(of: $0)?.id }
        // A video scene shows its clip and keeps the picture the clip starts from.
        let inUse = Set([current, shot?.medium == .video ? shot?.frameTakeID : nil].compactMap { $0 })
        let take = takes.first { $0.id == selected } ?? takes.first { $0.id == current } ?? takes.first
        NavigationStack {
            Group {
                if let take {
                    VStack(alignment: .leading, spacing: 16) {
                        FootagePlayer(id: take.id.uuidString, medium: take.medium, data: take.data).frame(maxWidth: .infinity)
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(take.created.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                                Text(take.prompt).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(take.prompt)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if take.id == current { FootageMarkMenu(studio: studio, take: take) }
                        }
                        ScrollView(.horizontal) {
                            HStack(spacing: 12) {
                                ForEach(takes) { item in tile(item, isShown: item.id == take.id, isCurrent: inUse.contains(item.id)) }
                            }
                            .padding(3)
                        }
                        .scrollIndicators(.never)
                    }
                    .padding(24)
                } else {
                    ContentUnavailableView("No Footage", systemImage: "film.stack")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Footage")
            .navigationSubtitle(shot?.title ?? "")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if let take, !inUse.contains(take.id), shot != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use This Take") {
                            Task { do { try await studio.use(take) } catch { self.error = error.localizedDescription } }
                        }
                            .disabled(studio.isPlanning || studio.drawing.contains(shotID))
                    }
                }
            }
        }
        .frame(width: 760, height: 700)
        .sensoryFeedback(.success, trigger: inUse)
        .confirmationDialog("Delete this take?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { take in
            Button("Delete", role: .destructive) { studio.deleteTake(take.id) }
        } message: { _ in Text("Earlier versions that show it keep their copy.") }
        .alert("Footage", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func tile(_ take: VideoStoryboard.Take, isShown: Bool, isCurrent: Bool) -> some View {
        Button { selected = take.id } label: {
            VStack(alignment: .leading, spacing: 6) {
                TakePicture(take: take).frame(width: 150)
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isShown ? Color.accentColor : .clear, lineWidth: 3) }
                if isCurrent { Label("In use", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.tint) }
                else if let mark = take.mark {
                    Label(mark == .refine ? take.note : "Thrown away", systemImage: mark == .refine ? mark.icon : "trash")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(width: 150, alignment: .leading)
                } else {
                    Text(take.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !isCurrent { Button("Delete…", systemImage: "trash", role: .destructive) { deleting = take } }
        }
    }
}

// MARK: Versions

/// One storyboard or video with all its versions.
struct VideoVersionsSheet: View {
    @Binding var song: Song
    let familyID: UUID
    /// The video in the preview.
    let playing: UUID?
    let canOpen: Bool
    let openVideo: (LyricVideoScript) -> Void
    let restore: (VideoStoryboard) -> Void
    let deleteVersion: (VideoStoryboard) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VideoVersionsList(song: $song, familyID: familyID, playing: playing, canOpen: canOpen,
                              openVideo: { dismiss(); openVideo($0) }, restore: { dismiss(); restore($0) }, deleteVersion: deleteVersion)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .frame(width: 860, height: 640)
    }
}

/// Storyboard versions with the videos made from each, or just the versions of a video that has no storyboard.
struct VideoVersionsList: View {
    @Binding var song: Song
    let familyID: UUID
    let playing: UUID?
    let canOpen: Bool
    let openVideo: (LyricVideoScript) -> Void
    let restore: (VideoStoryboard) -> Void
    let deleteVersion: (VideoStoryboard) -> Void
    @State private var deletingVideo: LyricVideoScript?
    @State private var deletingVersion: VideoStoryboard?

    private var board: VideoStoryboard? { song.storyboards.first { $0.id == familyID } }
    /// Newest first.
    private var videos: [LyricVideoScript] { song.videoHistory.filter { $0.familyID == familyID } }

    var body: some View {
        let versions = board.map { [$0] + $0.pastVersions } ?? []
        let known = Set(versions.map(\.versionID))
        let loose = videos.filter { $0.storyboardID == nil || !known.contains($0.storyboardVersionID) }
        List {
            ForEach(versions, id: \.version) { version in
                Section {
                    NavigationLink {
                        StoryboardVersionPage(version: version, restore: version.versionID == board?.versionID ? nil : { restore(version) })
                    } label: { strip(version) }
                    .contextMenu {
                        if version.versionID != board?.versionID {
                            Button("Restore This Version", systemImage: "arrow.uturn.backward") { restore(version) }.disabled(!canOpen)
                            Button("Delete…", systemImage: "trash", role: .destructive) { deletingVersion = version }
                        }
                    }
                    ForEach(videos.filter { $0.storyboardVersionID == version.versionID }) { row($0) }
                } header: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("Version \(version.version)").font(.title3.bold()).foregroundStyle(.primary)
                        if version.versionID == board?.versionID { Text("Current").font(.callout.weight(.semibold)).foregroundStyle(.tint) }
                        if let note = version.versionNote { Text(note).font(.callout).lineLimit(1) }
                        Spacer()
                        Text((version.versionDate ?? version.created).formatted(date: .abbreviated, time: .shortened)).font(.callout)
                    }
                    .padding(.vertical, 4)
                }
            }
            if !loose.isEmpty {
                Section(versions.isEmpty ? "Versions" : "Other Versions") { ForEach(loose) { row($0) } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { if versions.isEmpty && videos.isEmpty { ContentUnavailableView("No Versions", systemImage: "clock.arrow.circlepath") } }
        .navigationTitle("Versions")
        .navigationSubtitle(board?.title ?? videos.first?.style ?? "")
        .confirmationDialog("Delete this video version?", isPresented: Binding(get: { deletingVideo != nil }, set: { if !$0 { deletingVideo = nil } }), presenting: deletingVideo) { item in
            Button("Delete", role: .destructive) { song.videoHistory.removeAll { $0.id == item.id } }
        } message: { Text(title($0)) }
        .confirmationDialog("Delete this storyboard version?", isPresented: Binding(get: { deletingVersion != nil }, set: { if !$0 { deletingVersion = nil } }), presenting: deletingVersion) { item in
            Button("Delete", role: .destructive) { deleteVersion(item) }
        } message: { Text("Version \($0.version). Its videos and raw footage are kept.") }
    }

    private func strip(_ version: VideoStoryboard) -> some View {
        HStack(spacing: 8) {
            ForEach(version.shots.prefix(6)) { shot in
                VersionShotPicture(board: version, shot: shot).frame(maxWidth: 110).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            if version.shots.count > 6 { Text("+\(version.shots.count - 6)").foregroundStyle(.secondary).monospacedDigit() }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityLabel("Version \(version.version), \(version.shots.count) shots")
    }

    private func title(_ video: LyricVideoScript) -> String {
        let number = videos.count - (videos.firstIndex { $0.id == video.id } ?? 0)
        guard let note = video.note, !note.isEmpty else { return "Video \(number)" }
        return "Video \(number) · \(note)"
    }

    private func row(_ video: LyricVideoScript) -> some View {
        Button { openVideo(video) } label: {
            HStack(spacing: 12) {
                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.tint)
                Text(title(video)).lineLimit(1)
                Spacer()
                if video.id == playing { Text("Open").foregroundStyle(.tint) }
                Text(video.created.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpen || video.id == playing)
        .contextMenu { if video.id != playing { Button("Delete…", systemImage: "trash", role: .destructive) { deletingVideo = video } } }
    }
}

/// The picture a shot had in a saved version.
private struct VersionShotPicture: View {
    let board: VideoStoryboard
    let shot: VideoStoryboard.Shot

    var body: some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit).overlay {
            if shot.medium == .video, let clip = shot.clip, let id = shot.clipTakeID { ClipPoster(id: id, data: clip) }
            else if board.look.style.usesArtwork, let frame = shot.frame { StoryboardPicture(data: frame, key: shot.frameKey) }
            else {
                let colors = board.palette.map { Color(karaokeHex: $0) }
                LinearGradient(colors: colors.isEmpty ? [.secondary] : colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .clipped()
    }
}

/// A saved version, shot by shot.
private struct StoryboardVersionPage: View {
    let version: VideoStoryboard
    let restore: (() -> Void)?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 340), spacing: 18, alignment: .top)], alignment: .leading, spacing: 22) {
                ForEach(version.shots) { shot in
                    NavigationLink { page(shot) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            VersionShotPicture(board: version, shot: shot).clipShape(RoundedRectangle(cornerRadius: 10))
                            Text(shot.title).font(.headline).lineLimit(1)
                            Text("\(StoryboardView.time(shot.start))–\(StoryboardView.time(shot.end))").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Version \(version.version)")
        .navigationSubtitle(version.versionNote ?? "")
        .toolbar {
            if let restore {
                ToolbarItem(placement: .primaryAction) {
                    Button("Restore This Version") { restore() }
                        .help("Continues from this version. The current one stays in the list.")
                }
            }
        }
    }

    private func page(_ shot: VideoStoryboard.Shot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if shot.medium == .video, let clip = shot.clip {
                    FootagePlayer(id: "\(version.version)-\(shot.id)", medium: .video, data: clip)
                } else if let frame = shot.frame {
                    FootagePlayer(id: "\(version.version)-\(shot.id)", medium: .image, data: frame)
                }
                Text(shot.action).font(.title3)
                Text(shot.medium == .video ? version.clipPrompt(shot) : shot.picture).foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(shot.title)
    }
}
