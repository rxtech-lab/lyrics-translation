import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MotionCompiler
import MotionCore
import MotionEncode
import MotionRender
import MotionRuntime
import MotionSwiftUI
import Observation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

enum MotionVideoError: LocalizedError {
    case resource(String), compilation(String), rendering(String)

    var errorDescription: String? {
        switch self {
        case .resource(let message), .compilation(let message), .rendering(let message):
            message
        }
    }
}

struct MotionVideoPreparedProject: Sendable {
    let directory: URL
    let bundle: String
    let compositions: [Composition]
    let audio: URL?

    func composition() throws -> Composition {
        guard let main = compositions.first(where: { $0.id == "Main" }) else {
            throw MotionVideoError.compilation("No Composition with id=\"Main\" was registered.")
        }
        return main
    }
}

struct MotionVideoRenderSettings: Sendable {
    let width: Int
    let height: Int
    let fps: Double
    let concurrency: Int
}

struct MotionVideoProgress: Sendable {
    enum Stage: String, Sendable { case rendering, encoding }
    let stage: Stage
    let fraction: Double?
}

extension Composition {
    var duration: TimeInterval { Double(durationInFrames) / fps }
}

@MainActor
final class MotionVideoEngine {
    private let compilerQueue = DispatchQueue(label: "app.rxlab.lyricstudio.motion.compile", qos: .userInitiated)
    private let renderQueue = DispatchQueue(label: "app.rxlab.lyricstudio.motion.render", qos: .userInitiated)
    private var preparation: [URL: Task<MotionVideoPreparedProject, Error>] = [:]
    private var previewSessions: [URL: MotionVideoPreviewSession] = [:]

    func prepare(projectURL: URL, entryPoint: String, enhancedAssets: [String: String] = [:]) async throws -> MotionVideoPreparedProject {
        let directory = projectURL.standardizedFileURL
        let task = Task {
            try await Self.work(on: compilerQueue) {
                do {
                    let publicDirectory = directory.appendingPathComponent("public", isDirectory: true)
                    let compiled = try Compiler(cacheEnabled: false).compile(project: directory, entry: entryPoint)
                    let bundle = try Self.scopingAssets(in: compiled, to: publicDirectory, enhancedAssets: enhancedAssets)
                    let compositions = try Runtime(bundle: bundle).compositions()
                    let timingsURL = directory.appendingPathComponent("src/song.json")
                    let data = try Data(contentsOf: timingsURL)
                    let song = try JSONDecoder().decode(SongAudio.self, from: data)
                    let audio = song.audio.isEmpty ? nil : publicDirectory.appendingPathComponent(song.audio)
                    return MotionVideoPreparedProject(directory: directory, bundle: bundle, compositions: compositions, audio: audio)
                } catch let error as CancellationError {
                    throw error
                } catch {
                    throw MotionVideoError.compilation(Self.message(error))
                }
            }
        }
        close(projectURL: directory)
        preparation[directory] = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func compositions(in project: MotionVideoPreparedProject) async throws -> [Composition] {
        try Task.checkCancellation()
        return project.compositions
    }

    func makePreviewSession(project: MotionVideoPreparedProject) async throws -> MotionVideoPreviewSession {
        let composition = try project.composition()
        let session = MotionVideoPreviewSession()
        await session.player.load(.bundle(project.bundle), compositionID: composition.id)
        try Task.checkCancellation()
        if case .failed(let message) = session.player.status {
            throw MotionVideoError.rendering(message)
        }
        previewSessions[project.directory]?.dispose()
        previewSessions[project.directory] = session
        session.observeRenderingErrors()
        session.observeFrames()
        return session
    }

    func close(projectURL: URL) {
        let directory = projectURL.standardizedFileURL
        preparation.removeValue(forKey: directory)?.cancel()
        previewSessions.removeValue(forKey: directory)?.dispose()
    }

    func closeAll() {
        preparation.values.forEach { $0.cancel() }
        previewSessions.values.forEach { $0.dispose() }
        preparation.removeAll()
        previewSessions.removeAll()
    }

    func renderStill(project: MotionVideoPreparedProject, frame: Int, to output: URL) async throws {
        let composition = try project.composition()
        let frame = min(max(0, frame), composition.durationInFrames - 1)
        let cancellation = Cancellation()
        do {
            try await withTaskCancellationHandler {
                try await Self.work(on: renderQueue) {
                    try cancellation.check()
                    try FramePipeline.run(bundle: project.bundle, composition: composition, frames: [frame],
                                          props: "{}", options: .init(workers: 1, backend: .cpu)) { rendered in
                        try cancellation.check()
                        try Self.writePNG(rendered.pixels, width: composition.width, height: composition.height, to: output)
                    }
                }
            } onCancel: {
                cancellation.cancel()
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            throw MotionVideoError.rendering(Self.message(error))
        }
    }

    func renderReviewFrames(project: MotionVideoPreparedProject, frames: [Int]) async throws -> [Data] {
        let composition = try project.composition()
        let scale = min(1, 1280 / Double(max(composition.width, composition.height)))
        let size = try Renderer.pixelSize(width: composition.width, height: composition.height, scale: scale)
        let cancellation = Cancellation()
        do {
            return try await withTaskCancellationHandler {
                try await Self.work(on: renderQueue) {
                    var snapshots: [Data] = []
                    try cancellation.check()
                    try FramePipeline.run(bundle: project.bundle, composition: composition, frames: frames, props: "{}",
                                          options: .init(workers: 1, backend: .cpu, scale: scale)) { rendered in
                        try cancellation.check()
                        let image = try Self.image(rendered.pixels, width: size.width, height: size.height)
                        let bytes = NSMutableData()
                        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
                            throw MotionVideoError.rendering("Cannot encode the screenshot.")
                        }
                        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                        guard CGImageDestinationFinalize(destination) else {
                            throw MotionVideoError.rendering("Cannot encode the screenshot.")
                        }
                        snapshots.append(bytes as Data)
                    }
                    return snapshots
                }
            } onCancel: { cancellation.cancel() }
        } catch let error as CancellationError { throw error }
        catch { throw MotionVideoError.rendering(Self.message(error)) }
    }

    /// Renders scattered frames at half size and lays them out on contact sheets of twelve, in `frames` order.
    func renderSheets(project: MotionVideoPreparedProject, frames: [Int], labels: [String], to directory: URL) async throws -> [URL] {
        let composition = try project.composition()
        // Frames must ascend for the pipeline; a label can be empty for frames that are only test-rendered.
        let wanted = zip(frames, labels).map { (frame: min(max(0, $0), composition.durationInFrames - 1), label: $1) }.sorted { $0.frame < $1.frame }
        let cancellation = Cancellation()
        do {
            return try await withTaskCancellationHandler {
                try await Self.work(on: renderQueue) {
                    let unique = Array(Set(wanted.map(\.frame))).sorted()
                    let size = try Renderer.pixelSize(width: composition.width, height: composition.height, scale: 0.5)
                    var cells: [(String, CGImage)] = []
                    try FramePipeline.run(bundle: project.bundle, composition: composition, frames: unique, props: "{}",
                                          options: .init(workers: 4, backend: .cpu, scale: 0.5)) { rendered in
                        try cancellation.check()
                        guard let item = wanted.first(where: { $0.frame == rendered.frame && !$0.label.isEmpty }) else { return }
                        cells.append((item.label, try Self.image(rendered.pixels, width: size.width, height: size.height)))
                    }
                    return try stride(from: 0, to: cells.count, by: 12).map { start in
                        let url = directory.appendingPathComponent("check-\(start / 12 + 1).jpg")
                        try Self.writeSheet(Array(cells[start..<min(cells.count, start + 12)]), to: url)
                        return url
                    }
                }
            } onCancel: { cancellation.cancel() }
        } catch let error as CancellationError { throw error }
        catch { throw MotionVideoError.rendering(Self.message(error)) }
    }

    private nonisolated static func writeSheet(_ cells: [(String, CGImage)], to output: URL) throws {
        let columns = 3, width = 640, height = 360, caption = 30
        let rows = (cells.count + columns - 1) / columns, total = rows * (height + caption)
        guard let context = CGContext(data: nil, width: columns * width, height: total, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw MotionVideoError.rendering("Cannot create the contact sheet.")
        }
        for (index, cell) in cells.enumerated() {
            let x = index % columns * width, y = total - (index / columns + 1) * (height + caption)
            context.draw(cell.1, in: CGRect(x: x, y: y + caption, width: width, height: height))
            context.textPosition = CGPoint(x: x + 8, y: y + 9)
            let attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 16, nil),
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)]
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: cell.0, attributes: attributes)), context)
        }
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw MotionVideoError.rendering("Cannot create the contact sheet.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw MotionVideoError.rendering("Cannot write the contact sheet.") }
    }

    func renderMovie(project: MotionVideoPreparedProject, to output: URL, settings: MotionVideoRenderSettings,
                     onProgress: @escaping @MainActor (MotionVideoProgress) -> Void) async throws {
        let composition = try project.composition()
        let scale = Double(settings.width) / Double(composition.width)
        let size = try Renderer.pixelSize(width: composition.width, height: composition.height, scale: scale)
        guard size.width == settings.width, size.height == settings.height, abs(composition.fps - settings.fps) < 0.0001 else {
            throw MotionVideoError.rendering("The composition dimensions or frame rate do not match the export settings.")
        }

        // Stage beside the destination so replacement happens on the same volume.
        let fileManager = FileManager.default
        let directory = output.deletingLastPathComponent().appendingPathComponent(".LyricVideo-" + UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        let video = directory.appendingPathComponent("video.mp4")
        let cancellation = Cancellation()
        let (updates, pendingUpdates) = AsyncStream.makeStream(of: MotionVideoProgress.self, bufferingPolicy: .bufferingNewest(1))
        let progressTask = Task {
            for await progress in updates { onProgress(progress) }
        }
        defer {
            pendingUpdates.finish()
            progressTask.cancel()
        }

        onProgress(.init(stage: .rendering, fraction: 0))
        do {
            try await withTaskCancellationHandler {
                try await Self.work(on: renderQueue) {
                    try cancellation.check()
                    let stream = try SharedVideoStream(output: video, width: size.width, height: size.height, fps: composition.fps)
                    let frames = Array(0..<composition.durationInFrames)
                    do {
                        try FramePipeline.run(bundle: project.bundle, composition: composition, frames: frames, props: "{}",
                                              options: .init(workers: settings.concurrency, backend: .gpu, scale: scale,
                                                             sharedVideoFrames: true)) { rendered in
                            try cancellation.check()
                            guard let frame = rendered.videoFrame else {
                                throw MotionVideoError.rendering("MotionSwift did not return a video frame.")
                            }
                            try stream.write(frame.pixelBuffer)
                            let completed = rendered.index + 1
                            if completed == frames.count || completed.isMultiple(of: 5) {
                                let fraction = Double(completed) / Double(frames.count)
                                pendingUpdates.yield(.init(stage: .rendering, fraction: fraction))
                            }
                        }
                        try cancellation.check()
                        try stream.finish()
                    } catch {
                        stream.cancel()
                        throw error
                    }
                }
            } onCancel: {
                cancellation.cancel()
            }

            pendingUpdates.finish()
            await progressTask.value
            try Task.checkCancellation()
            onProgress(.init(stage: .encoding, fraction: nil))
            let completed: URL
            if let audio = project.audio {
                let muxed = directory.appendingPathComponent("complete.mp4")
                try await Self.addAudio(audio, to: video, output: muxed)
                completed = muxed
            } else {
                completed = video
            }
            try Task.checkCancellation()
            if fileManager.fileExists(atPath: output.path) {
                _ = try fileManager.replaceItemAt(output, withItemAt: completed)
            } else {
                try fileManager.moveItem(at: completed, to: output)
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            throw MotionVideoError.rendering(Self.message(error))
        }
    }

    private struct SongAudio: Decodable { let audio: String }

    // MotionSwift's frame workers run on separate threads. Resolve staticFile() inside the
    // compiled project so previews and exports from different documents cannot share a folder.
    private nonisolated static func scopingAssets(in bundle: String, to directory: URL, enhancedAssets: [String: String]) throws -> String {
        let root = String(decoding: try JSONEncoder().encode(directory.path), as: UTF8.self)
        let overrides = String(decoding: try JSONEncoder().encode(enhancedAssets), as: UTF8.self)
        let scope = """
        (() => {
          const start = globalThis.__ms_start;
          globalThis.__ms_start = () => {
            const shim = __ms_require(__ms_ids.shim);
            const staticFile = shim.staticFile;
            const enhanced = new Map(Object.entries(\(overrides)));
            shim.staticFile = name => {
              const source = staticFile(name);
              if (!source.startsWith('static:')) return source;
              const path = decodeURIComponent(source.slice(7));
              return enhanced.get(path) ?? (\(root) + '/' + path);
            };
            return start();
          };
        })();
        """
        // Keep MotionSwift's compiled bundle line offsets intact for its stack mapper.
        return scope.split(separator: "\n").joined() + bundle
    }

    private nonisolated static func image(_ pixels: Data, width: Int, height: Int) throws -> CGImage {
        guard pixels.count == width * height * 4,
              let colors = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: colors,
                                  bitmapInfo: .init(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw MotionVideoError.rendering("Cannot encode the still frame.")
        }
        return image
    }

    private nonisolated static func writePNG(_ pixels: Data, width: Int, height: Int, to output: URL) throws {
        let image = try image(pixels, width: width, height: height)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MotionVideoError.rendering("Cannot encode the still frame.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw MotionVideoError.rendering("Cannot write the still frame.")
        }
    }

    nonisolated static func addAudio(_ audio: URL, to video: URL, output: URL) async throws {
        let normalized = output.deletingLastPathComponent().appendingPathComponent("audio.m4a")
        let imported = AVURLAsset(url: audio)
        guard let encoder = AVAssetExportSession(asset: imported, presetName: AVAssetExportPresetAppleM4A) else {
            throw MotionVideoError.rendering("Cannot encode the imported audio.")
        }
        try await encoder.export(to: normalized, as: .m4a)
        try Task.checkCancellation()
        let picture = AVURLAsset(url: video)
        let sound = AVURLAsset(url: normalized)
        let mix = AVMutableComposition()
        guard let videoTrack = try await picture.loadTracks(withMediaType: .video).first,
              let audioTrack = try await sound.loadTracks(withMediaType: .audio).first,
              let targetVideo = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let targetAudio = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MotionVideoError.rendering("The video or imported audio does not contain a usable track.")
        }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioRange = try await audioTrack.load(.timeRange)
        try targetVideo.insertTimeRange(videoRange, of: videoTrack, at: .zero)
        try targetAudio.insertTimeRange(CMTimeRange(start: audioRange.start, duration: CMTimeMinimum(videoRange.duration, audioRange.duration)),
                                        of: audioTrack, at: .zero)
        guard let session = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough) else {
            throw MotionVideoError.rendering("Cannot add the imported audio to the video.")
        }
        try await session.export(to: output, as: .mp4)
    }

    private nonisolated static func message(_ error: any Error) -> String {
        if let error = error as? MotionError { return error.description }
        return error.localizedDescription
    }

    private nonisolated static func work<T: Sendable>(on queue: DispatchQueue, _ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let result = try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
        try Task.checkCancellation()
        return result
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func cancel() { lock.withLock { stopped = true } }
        func check() throws { if lock.withLock({ stopped }) { throw CancellationError() } }
    }
}

@MainActor
@Observable
final class MotionVideoPreviewSession {
    enum Event { case error(String) }

    let player: MotionPlayer
    var onEvent: ((Event) -> Void)?
    var composition: Composition? { player.composition }
    var frame: Int { player.currentFrame }
    var playing: Bool { player.isPlaying || ratePlayback != nil }

    private var rate = 1.0
    private var ratePlayback: Task<Void, Never>?
    private var disposed = false
    private static let log = Logger(subsystem: "app.rxlab.LyricStudio", category: "VideoPreview")
    /// Instruments: add the os_signpost instrument and filter by this subsystem to see one event per shown frame.
    private static let signposter = OSSignposter(subsystem: "app.rxlab.LyricStudio", category: "VideoPreview")
    @ObservationIgnored private var diagnostics: Task<Void, Never>?
    @ObservationIgnored private var stats = MotionVideoPreviewStats()

    init() {
        // Lyric scripts do their layout and storyboard work at module level, which used to rerun for
        // every frame (~50 ms). Preview keeps module state; exports still evaluate each frame fresh.
        player = MotionPlayer(configuration: .init(scale: 1, backend: .gpu, cacheBytes: 96 << 20, retainsModules: true))
        player.loops = false
    }

    func play() async throws {
        guard let composition, !disposed, !playing else { return }
        defer { if playing { logPlayback() } }
        if rate == 1 {
            player.play()
            return
        }
        let startFrame = frame >= composition.durationInFrames - 1 ? 0 : frame
        player.seek(to: startFrame)
        let start = ProcessInfo.processInfo.systemUptime
        ratePlayback = Task { [weak self] in
            while let self, !Task.isCancelled {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let target = startFrame + Int(elapsed * composition.fps * self.rate)
                let lastFrame = composition.durationInFrames - 1
                if target >= lastFrame {
                    self.player.seek(to: lastFrame)
                    self.stop()
                    return
                }
                if target != self.frame, self.player.displayedFrame?.frame == self.frame {
                    self.player.seek(to: target)
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    func pause() async throws { stop() }

    func seek(to frame: Int) async throws {
        guard !disposed else { return }
        let resume = ratePlayback != nil
        if resume { stop() }
        player.seek(to: frame)
        if resume { try await play() }
    }

    func setPlaybackRate(_ rate: Double) async throws {
        guard rate.isFinite, rate > 0 else { return }
        let resume = playing
        if resume { stop() }
        self.rate = rate
        if resume { try await play() }
    }

    func dispose() {
        disposed = true
        stop()
        onEvent = nil
    }

    private func stop() {
        diagnostics?.cancel()
        diagnostics = nil
        ratePlayback?.cancel()
        ratePlayback = nil
        player.pause()
    }

    private func logPlayback() {
        diagnostics?.cancel()
        guard let composition else { return }
        let configuration = player.configuration
        Self.log.info("Playback started: \(composition.width)x\(composition.height) at \(configuration.scale)x, target \(composition.fps) fps, speed \(self.rate)x, \(configuration.backend.rawValue, privacy: .public), retained modules \(configuration.retainsModules)")
        stats.reset(at: ProcessInfo.processInfo.systemUptime)
        diagnostics = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.playing else { return }
                let summary = self.stats.summary(now: ProcessInfo.processInfo.systemUptime, targetFPS: composition.fps * self.rate)
                self.stats.reset(at: ProcessInfo.processInfo.systemUptime)
                Self.log.info("Preview: \(summary, privacy: .public)")
            }
        }
    }

    /// Records every newly shown frame while playing, for the periodic summary and Instruments.
    fileprivate func observeFrames() {
        guard !disposed else { return }
        if playing, let shown = player.displayedFrame {
            if stats.record(shown, playhead: player.currentFrame) {
                let timings = shown.timings
                Self.signposter.emitEvent("Frame", "\(shown.frame) total \(shown.renderMs, format: .fixed(precision: 1)) ms js \(timings.javascript.total, format: .fixed(precision: 1)) paint \(timings.paint, format: .fixed(precision: 1)) readback \(timings.readback, format: .fixed(precision: 1))")
            }
        }
        withObservationTracking {
            _ = player.displayedFrame
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeFrames() }
        }
    }

    fileprivate func observeRenderingErrors() {
        guard !disposed else { return }
        if let message = player.renderError {
            stop()
            onEvent?(.error(message))
        }
        withObservationTracking {
            _ = player.renderError
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRenderingErrors() }
        }
    }
}

/// Per-stage preview timings over one logging window.
struct MotionVideoPreviewStats {
    private var start = 0.0
    private var lastFrame: Int?
    private var shown = 0
    private var reused = 0
    private var skipped = 0
    private var totals: [Double] = []
    private var modules = 0.0, react = 0.0, settle = 0.0, commit = 0.0, bridge = 0.0, paint = 0.0, readback = 0.0

    mutating func reset(at time: Double) {
        let last = lastFrame
        self = MotionVideoPreviewStats()
        start = time
        lastFrame = last
    }

    /// Returns whether `frame` is new: repeated deliveries of the same frame are ignored.
    mutating func record(_ frame: MotionFrame, playhead: Int) -> Bool {
        guard frame.frame != lastFrame else { return false }
        if let lastFrame, frame.frame > lastFrame + 1 { skipped += frame.frame - lastFrame - 1 }
        lastFrame = frame.frame
        shown += 1
        totals.append(frame.renderMs)
        let timings = frame.timings
        if timings.reusedImage { reused += 1 }
        modules += timings.javascript.modules
        react += timings.javascript.render
        settle += timings.javascript.settle
        commit += timings.javascript.commit
        bridge += timings.javascript.bridge
        paint += timings.paint
        readback += timings.readback
        return true
    }

    func summary(now: Double, targetFPS: Double) -> String {
        let elapsed = max(now - start, 0.001)
        guard shown > 0 else { return String(format: "no new frames in %.1f s (target %.0f fps)", elapsed, targetFPS) }
        let count = Double(shown)
        let sorted = totals.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        return String(format: "%.1f fps shown (target %.0f), %d skipped, %d reused · render avg %.1f / p95 %.1f ms · "
                      + "JS modules %.1f react %.1f settle %.1f commit %.1f bridge %.1f · paint %.1f · readback %.1f ms",
                      count / elapsed, targetFPS, skipped, reused, totals.reduce(0, +) / count, p95,
                      modules / count, react / count, settle / count, commit / count, bridge / count,
                      paint / count, readback / count)
    }
}

struct MotionVideoPreview: View {
    let session: MotionVideoPreviewSession

    var body: some View { MotionView(player: session.player) }
}
