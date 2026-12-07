import AVKit
import SwiftUI

/// One player item keeps both pictures and the scene soundtrack on the same clock, including when scrubbing.
enum LipSyncPreviewTimeline {
    /// `focus` zooms both pictures to that part of the frame, in its unit square with a top-left origin.
    @MainActor static func item(original: URL, synced: URL?, soundtrack: URL?, start: Double, end: Double,
                                focus: CGRect? = nil) async throws -> AVPlayerItem {
        guard start.isFinite, end.isFinite, start >= 0, end > start else {
            throw LipSyncError.video("This scene has invalid timestamps.")
        }
        let composition = AVMutableComposition()
        let clips = [original, synced].compactMap { $0 }
        var panel = CGSize(width: 960, height: 540)
        var duration = CMTime(seconds: end - start, preferredTimescale: 60_000)
        var layers: [AVVideoCompositionLayerInstruction] = []
        var frameDuration = CMTime(value: 1, timescale: 30)
        for (index, url) in clips.enumerated() {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first,
                  let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw LipSyncError.video("The clip has no readable video track.")
            }
            let range = try await source.load(.timeRange)
            duration = CMTimeMinimum(duration, range.duration)
            guard duration.isNumeric, duration > .zero else { throw LipSyncError.video("The clip is empty.") }
            try track.insertTimeRange(CMTimeRange(start: range.start, duration: duration), of: source, at: .zero)
            let (size, orientation) = try await source.load(.naturalSize, .preferredTransform)
            let bounds = CGRect(origin: .zero, size: size).applying(orientation)
            guard bounds.width > 0, bounds.height > 0 else { throw LipSyncError.video("The clip has no picture.") }
            if index == 0, synced != nil {
                // Give portrait faces more of the available review space.
                let width = panel.height * bounds.width / bounds.height
                panel.width = min(panel.width, max(2, (width / 2).rounded() * 2))
            }
            var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
            if let focus, orientation.isIdentity, let region = region(focus, in: size, aspect: panel.width / panel.height) {
                // Both pictures zoom to the same area, cropped so neither spills into the other's half.
                let scale = panel.width / region.width
                layer.setCropRectangle(region, at: .zero)
                layer.setTransform(CGAffineTransform(translationX: -region.minX, y: -region.minY)
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                    .concatenating(CGAffineTransform(translationX: panel.width * CGFloat(index), y: 0)), at: .zero)
            } else {
                let scale = min(panel.width / bounds.width, panel.height / bounds.height)
                let x = panel.width * CGFloat(index) + (panel.width - bounds.width * scale) / 2
                let y = (panel.height - bounds.height * scale) / 2
                layer.setTransform(orientation
                    .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                    .concatenating(CGAffineTransform(translationX: x, y: y)), at: .zero)
            }
            layers.append(AVVideoCompositionLayerInstruction(configuration: layer))
            if index == 0 {
                let minimum = try await source.load(.minFrameDuration)
                if minimum.isNumeric, minimum > .zero { frameDuration = minimum }
            }
        }
        // Generated clips may differ by a frame. End playback when either picture ends.
        if composition.duration > duration {
            composition.removeTimeRange(CMTimeRange(start: duration, end: composition.duration))
        }
        if let soundtrack {
            let asset = AVURLAsset(url: soundtrack)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw LipSyncError.audio("The selected recording has no audio track.")
            }
            let sceneStart = CMTime(seconds: start, preferredTimescale: 60_000)
            let scene = CMTimeRange(start: sceneStart, duration: duration)
            let overlap = scene.intersection(try await source.load(.timeRange))
            guard overlap.duration > .zero else { throw LipSyncError.audio("The recording does not cover this scene. Choose the full-length recording.") }
            try track.insertTimeRange(overlap, of: source, at: overlap.start - sceneStart)
        }
        let instruction = AVVideoCompositionInstruction(configuration: .init(layerInstructions: layers, timeRange: CMTimeRange(start: .zero, duration: duration)))
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = AVVideoComposition(configuration: .init(frameDuration: frameDuration, instructions: [instruction],
            renderSize: CGSize(width: panel.width * CGFloat(clips.count), height: panel.height)))
        return item
    }

    /// The part of a frame around the painted faces, with the panel's shape and room around the faces, in pixels.
    /// Nil when it would show nearly the whole frame anyway.
    static func region(_ focus: CGRect, in size: CGSize, aspect: CGFloat) -> CGRect? {
        guard size.width > 0, size.height > 0, aspect > 0, focus.width > 0, focus.height > 0 else { return nil }
        let faces = CGRect(x: focus.minX * size.width, y: focus.minY * size.height, width: focus.width * size.width, height: focus.height * size.height)
        let height = max(faces.height * 2.2, faces.width * 1.6 / aspect, 64)
        let width = height * aspect
        guard width < size.width * 0.8, height < size.height * 0.8 else { return nil }
        let x = min(max(0, faces.midX - width / 2), size.width - width)
        let y = min(max(0, faces.midY - height / 2), size.height - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

struct LipSyncPreview: View {
    let original: Data
    var synced: Data?
    let soundtrack: URL?
    let start: Double
    let end: Double
    var focus: CGRect? = nil

    @State private var player: AVPlayer?
    @State private var renderSize: CGSize?
    @State private var folder: URL?
    @State private var error: String?

    private var aspectRatio: CGFloat {
        if let renderSize { return renderSize.width / renderSize.height }
        return synced == nil ? 16 / 9 : 32 / 9
    }

    var body: some View {
        VStack(spacing: 6) {
            if synced != nil {
                HStack(spacing: 0) {
                    Text("Original").frame(maxWidth: .infinity)
                    Text("Lip-synced").frame(maxWidth: .infinity)
                }
                .font(.headline)
            }
            ZStack {
                Color.black
                if let player {
                    VideoPlayer(player: player)
                } else if let error {
                    Text(error).foregroundStyle(.white).padding()
                } else {
                    ProgressView().controlSize(.small).colorScheme(.dark)
                }
            }
            .aspectRatio(aspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .task { await prepare() }
        .onDisappear {
            player?.pause()
            player = nil
            if let folder { try? FileManager.default.removeItem(at: folder) }
            folder = nil
        }
    }

    private func prepare() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LipSyncPreview-" + UUID().uuidString)
        let before = folder.appending(path: "original.mp4")
        let after = synced.map { _ in folder.appending(path: "synced.mp4") }
        do {
            try await Task.detached(priority: .userInitiated) { [original, synced] in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try original.write(to: before)
                if let synced, let after { try synced.write(to: after) }
            }.value
            let item = try await LipSyncPreviewTimeline.item(original: before, synced: after, soundtrack: soundtrack, start: start, end: end, focus: focus)
            try Task.checkCancellation()
            self.folder = folder
            renderSize = item.videoComposition?.renderSize
            player = AVPlayer(playerItem: item)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// The first frame of a clip, in the pixel layout lip sync finds faces in, for choosing who sings.
enum LipSyncClipFrame {
    static func first(of clip: Data) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appending(path: "LipSyncFrame-\(UUID().uuidString).mp4")
        try clip.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        // Faces are found in the decoded frames, before the track's rotation.
        generator.appliesPreferredTrackTransform = false
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: .zero)
        return try LipSyncStillEngine.jpeg(image)
    }
}
