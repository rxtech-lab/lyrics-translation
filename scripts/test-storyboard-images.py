"""Run the storyboard drawing queue and image pipeline with a deterministic offline provider."""
from pathlib import Path
import subprocess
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
    var closed = false, isPlanning = false
    var drawTask: Task<Void, Never>?
    var drawing: Set<String> = []
    var failures: [String: String] = [:]
    init(_ board: VideoStoryboard) { self.board = board }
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
        try await fixture.render(prompt)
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
        UserDefaults.standard.register(defaults: [ArtworkConfiguration.defaultsKey: try JSONEncoder().encode(ArtworkConfiguration())])
        var board = VideoStoryboard(track: "translation", look: VideoLook())
        precondition(board.imageGeneration == StoryboardImageGeneration(parallelWorkers: 4, shotsPerImage: 4))
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as! [String: Any]
        legacy.removeValue(forKey: "imageGeneration")
        let restored = try JSONDecoder().decode(VideoStoryboard.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(restored.imageGeneration == StoryboardImageGeneration(parallelWorkers: 4, shotsPerImage: 1))
        for (workers, perImage, count) in [(4, 4, 18), (3, 4, 13), (2, 1, 7), (1, 4, 5)] {
            board.imageGeneration = StoryboardImageGeneration(parallelWorkers: workers, shotsPerImage: perImage)
            board.shots = (0..<count).map { .init(id: String($0), start: Double($0), picture: "[fixture-\($0)]") }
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
                checkFrame(shot.frame!, id: index, slot: index % perImage, sheet: perImage == 4)
            }
        }
        print("PASS: configured concurrency, provider request counts, quadrant pixels and order, partial sheets, individual shots, saved and legacy plans")
    }
}
'''

with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    source = root / "checks.swift"
    source.write_text(harness + drawing + checks)
    files = ["ImageGeneration.swift", "VideoArtist.swift", "VideoStoryboard.swift", "VideoKit.swift", "VideoLook.swift"]
    subprocess.run(["swiftc", "-swift-version", "6", "-module-cache-path", "/tmp/lyric-storyboard-test-cache",
                    *(str(lyrics / name) for name in files), str(source), "-o", str(root / "checks")], check=True)
    subprocess.run([str(root / "checks")], check=True, timeout=20)
