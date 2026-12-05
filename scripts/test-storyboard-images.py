"""Run the storyboard drawing queue and image pipeline with a deterministic offline provider."""
from pathlib import Path
import os
import subprocess
from flowcy_media_server import MediaServer
import tempfile

lyrics = Path(__file__).resolve().parents[1] / "Lyrics"
studio = (lyrics / "StoryboardStudio.swift").read_text()
drawing = studio[studio.index("    // MARK: Pictures"):studio.index("\nextension VideoStoryboard")]
harness = r'''
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PipelineError: Error { case invalid(String) }
enum ArtworkKeychain {
    static func read(_ configuration: ArtworkConfiguration) -> String { fatalError("Unexpected image provider") }
}
@MainActor final class LocalCacheActivity {
    static let shared = LocalCacheActivity()
    var videoUsers = 0
}
@MainActor final class Studio {
    var board: VideoStoryboard
    let flowcy = FlowcyClient.shared
    let notifiesOnCompletion = false
    var closed = false, isPlanning = false
    var drawTask: Task<Void, Never>?
    var drawing: Set<String> = []
    var failures: [String: String] = [:]
    var error: String?
    var progressText: [String: String] = [:] {
        didSet {
            if let message = progressText["1"] { clipProgress.append(message) }
        }
    }
    var clipProgress: [String] = []
    var mediaJournal: FlowcyMediaJournal {
        FlowcyMediaJournal(boardID: board.id, root: URL(fileURLWithPath: ProcessInfo.processInfo.environment["FLOWCY_FIXTURE_DIR"]!), download: { url in
            precondition(url.absoluteString == "https://storage.example/clip.mp4")
            return try await URLSession.shared.download(from: FlowcyClient.origin.appending(path: "clip.mp4"))
        }, upload: { request, picture in
            precondition(request.url?.absoluteString == "https://storage.example/first-frame" && request.httpMethod == "PUT")
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg")
            var local = request
            local.url = FlowcyClient.origin.appending(path: "first-frame")
            return try await URLSession.shared.upload(for: local, from: picture).1
        })
    }
    init(_ board: VideoStoryboard) { self.board = board }
    func syncSavedBoard() -> Bool { true }
    func update(_ change: (inout VideoStoryboard) -> Void) { change(&board) }
'''

checks = r'''
actor CodexArtwork {
    static let fixture = CodexArtwork()
    var active = 0, peak = 0, expectedPeak = 0
    var batches: [[Int]] = []

    func reset(expectedPeak: Int) {
        self.expectedPeak = expectedPeak
        active = 0
        peak = 0
        batches = []
    }
    static func generate(prompt: String, reference: URL?) async throws -> Data {
        if prompt.contains("Character model sheet for Sol") {
            precondition(prompt.contains("Japanese anime") && prompt.contains("3D character model"))
            precondition(prompt.contains("front, three-quarter, side and back") && reference == nil)
            return image(ids: [3], sheet: false)
        }
        if prompt.contains("[duet-frame]") {
            // The opening-frame request includes Rei's turnaround, her detail page, then Sol's turnaround.
            precondition(prompt.contains("two silver hairpins") && prompt.contains("yellow scarf"))
            let data = try Data(contentsOf: reference!)
            let source = CGImageSourceCreateWithData(data as CFData, nil)!
            let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            for (index, id) in [1, 2, 3].enumerated() {
                let x = sheet.width * (1 + 2 * (index % 2)) / 4
                let y = sheet.height * (1 + 2 * (index / 2)) / 4
                let sample = sheet.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
                let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
                context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let pixel = context.data!.assumingMemoryBound(to: UInt8.self)
                for channel in 0..<3 { precondition(abs(Int(pixel[channel]) - Int(color(id)[channel])) < 8, "Incorrect cast reference") }
            }
            return image(ids: [4], sheet: false)
        }
        return try await fixture.render(prompt)
    }
    func render(_ prompt: String) async throws -> Data {
        let ids = prompt.matches(of: /\[fixture-(\d+)\]/).map { Int($0.1)! }
        precondition(!ids.isEmpty && ids.count <= 4 && Set(ids).count == ids.count)
        batches.append(ids)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        // Release the first requests together so peak concurrency can be asserted independently of machine speed.
        while peak < expectedPeak { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(ids[0] == 0 ? 30 : 2))
        return Self.image(ids: ids, sheet: prompt.contains("Top left cell:"))
    }

    static func color(_ id: Int) -> [UInt8] {
        [UInt8((id * 71) % 240), UInt8((id * 37) % 240), UInt8((id * 13) % 240), 255]
    }
    static func image(ids: [Int], sheet: Bool) -> Data {
        let width = 129, height = 73
        var bytes: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let slot = sheet ? (y >= height / 2 ? 2 : 0) + (x >= width / 2 ? 1 : 0) : 0
                bytes += slot < ids.count ? color(ids[slot]) : [255, 255, 255, 255]
            }
        }
        let bitmap = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bitmap,
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let result = NSMutableData()
        let output = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, image, nil)
        precondition(CGImageDestinationFinalize(output))
        return result as Data
    }
}

@main struct Checks {
    static func checkFrame(_ data: Data, id: Int, slot: Int, sheet: Bool) {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(image.width == (sheet ? 64 + slot % 2 : 129))
        precondition(image.height == (sheet ? 36 + slot / 2 : 73))
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = context.data!.assumingMemoryBound(to: UInt8.self)
        let expected = CodexArtwork.color(id)
        for channel in 0..<3 { precondition(abs(Int(pixel[channel]) - Int(expected[channel])) < 8, "Wrong crop for shot \(id)") }
    }

    @MainActor static func main() async throws {
        // Register in-process defaults so this fixture never uses a configured account.
        try ArtworkConfiguration().save()
        defer { UserDefaults.standard.removeObject(forKey: ArtworkConfiguration.defaultsKey) }
        var board = VideoStoryboard(track: "translation", look: VideoLook())
        precondition(board.imageGeneration == StoryboardImageGeneration(parallelWorkers: 4, shotsPerImage: 4))
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as! [String: Any]
        legacy.removeValue(forKey: "imageGeneration")
        let restored = try JSONDecoder().decode(VideoStoryboard.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(restored.imageGeneration == StoryboardImageGeneration(parallelWorkers: 4, shotsPerImage: 1))
        precondition(restored.imageModel == nil && restored.artworkConfiguration.provider == .codex)
        var pinned = restored
        let model = ArtworkModel(id: "board-model", name: "Board model", chat: true)
        pinned.imageModel = StoryboardImageModel(provider: .gateway, model: model)
        pinned = try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(pinned))
        precondition(pinned.artworkConfiguration.provider == .gateway && pinned.artworkConfiguration.model == model)
        precondition(ArtworkConfiguration.load().provider == .codex)
        var sample = VideoStoryboard.Shot(id: "test", start: 0)
        precondition(pinned.frameKey(sample) != restored.frameKey(sample))
        precondition(pinned.mediaRevision(sample) != restored.mediaRevision(sample))
        sample.userMedium = .video
        precondition(pinned.clipKey(sample) == restored.clipKey(sample))
        for (workers, perImage, count) in [(4, 4, 18), (3, 4, 13), (2, 1, 7), (1, 4, 5)] {
            board.imageGeneration = StoryboardImageGeneration(parallelWorkers: workers, shotsPerImage: perImage)
            board.title = "Fixture"
            board.concept = "Follow the character"
            board.palette = ["#000000", "#777777", "#ffffff"]
            board.shots = (0..<count).map { i in
                var shot = VideoStoryboard.Shot(id: String(i), start: Double(i * 2), end: Double(i * 2 + 2), title: "Shot", action: "Walk",
                    picture: "The camera sees a walking character [fixture-\(i)]")
                shot.camera = i.isMultiple(of: 2) ? "push-in" : "drift"
                shot.effects = ["rain"]
                shot.layers = ["background", "subject", "foreground"].map { .init(role: $0, prompt: "Draw the distinct \($0) for shot \(i)") }
                return shot
            }
            precondition(board.problems.isEmpty, board.problems.joined(separator: "\n"))
            let saved = try JSONDecoder().decode(VideoStoryboard.self, from: JSONEncoder().encode(board))
            precondition(saved.imageGeneration == board.imageGeneration)
            let studio = Studio(saved)
            await CodexArtwork.fixture.reset(expectedPeak: workers)
            studio.drawPictures()
            await studio.drawTask?.value
            let batches = await CodexArtwork.fixture.batches
            let peak = await CodexArtwork.fixture.peak
            let expectedBatches = stride(from: 0, to: count, by: perImage).map { Array($0..<min($0 + perImage, count)) }
            precondition(batches.sorted { $0[0] < $1[0] } == expectedBatches && peak == workers)
            precondition(studio.failures.isEmpty && studio.drawing.isEmpty && !studio.waitingPictures)
            for (index, shot) in studio.board.shots.enumerated() {
                precondition(shot.frameKey == studio.board.frameKey(shot))
                let batch = expectedBatches[index / perImage]
                checkFrame(shot.frame!, id: index, slot: index % perImage, sheet: batch.count > 1)
            }
        }
        var duet = board
        duet.look = VideoLook(style: .anime)
        var rei = VideoStoryboard.Character(name: "Rei", look: "Black bob and two silver hairpins")
        rei.portrait = CodexArtwork.image(ids: [1], sheet: false)
        rei.portraitKey = duet.portraitKey(rei)
        duet.cast = [rei, .init(name: "Sol", look: "A yellow scarf")]
        duet.shots[0].picture = "Both characters sing together in the courtyard [duet-frame]"
        duet.shots[0].cast = ["Rei", "Sol"]
        let originalKey = duet.frameKey(duet.shots[0])
        duet.cast[0].detailSheet = CodexArtwork.image(ids: [2], sheet: false)
        duet.cast[0].detailSheetKey = duet.portraitKey(rei, details: true)
        precondition(duet.frameKey(duet.shots[0]) != originalKey)
        let document = try JSONEncoder().encode(duet)
        let single = Studio(try JSONDecoder().decode(VideoStoryboard.self, from: document))
        single.redrawPicture(duet.shots[0].id)
        await single.drawTask?.value
        precondition(single.board.hasCurrentFrame(single.board.shots[0]) && single.failures.isEmpty)
        precondition(single.board.shots.dropFirst().allSatisfy { $0.frame == nil })
        print("PASS: single-shot regeneration draws missing turnaround and sends both cast members plus saved details")

        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FLOWCY_FIXTURE_DIR"]!)
        try CodexArtwork.image(ids: [0, 2], sheet: true).write(to: folder.appending(path: "sheet.png"))
        try await checkFlowcyRecovery(board)
        print("PASS: configured concurrency, provider request counts, quadrant pixels and order, partial sheets, individual shots, saved and legacy plans")
    }
}
'''

with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    source = root / "checks.swift"
    source.write_text(harness + drawing + checks)
    files = ["AppNotifications.swift", "ImageGeneration.swift", "VideoArtist.swift", "FlowcyMedia.swift", "VideoStoryboard.swift", "StoryboardVersions.swift", "VideoKit.swift", "VideoLook.swift"]
    subprocess.run(["swiftc", "-swift-version", "6", "-module-cache-path", "/tmp/lyric-storyboard-test-cache",
                    *(str(lyrics / name) for name in files), str(source), str(Path(__file__).with_name("flowcy-media-fixture.swift")), "-o", str(root / "checks")], check=True)
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x72:rate=12",
                    "-t", "2", "-c:v", "libx264", str(root / "clip.mp4")], check=True)
    for shot, color in [(0, "red"), (1, "green"), (2, "blue")]:
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"color=c={color}:s=2560x1440",
                        "-frames:v", "1", str(root / f"shot-{shot}.png")], check=True)
    server = MediaServer(root)
    try:
        env = dict(os.environ, FLOWCY_FIXTURE_URL=f"http://127.0.0.1:{server.server_port}", FLOWCY_FIXTURE_DIR=str(root))
        subprocess.run([str(root / "checks")], check=True, timeout=30, env=env)
        assert (len(server.sheets), len(server.posts), server.polls, server.downloads) == (1, 2, 4, 3)
        assert len(server.stills[0]) == 1 and len(server.stills[1]) == 1 and len(server.stills[2]) == 2
        # The lost answer is replayed with the picture that was already uploaded.
        assert len(server.uploads) == 5 and all(frame.startswith(b"\xff\xd8") for frame in server.uploads)
        assert server.stills[2][0] == server.stills[2][1]
        assert len({server.sheets[0], server.stills[0][0][0], server.stills[2][0][0]}) == 3
    finally:
        server.stop()
