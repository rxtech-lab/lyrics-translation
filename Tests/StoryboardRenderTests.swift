import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import LyricStudio

final class StoryboardRenderTests: XCTestCase {
    @MainActor func testSavedClipInPreviewAndExport() async throws {
        try await verifySavedStoryboard(mode: .original)
    }

    @MainActor func testPictureOnlyStoryboardInPreviewAndExport() async throws {
        try await verifySavedStoryboard(mode: .none)
    }

    @MainActor func testEnhancedFootageIn1080pPreviewAnd4KExport() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LYRIC_VERIFY_UPSCALE"] == "1",
                          "Enable LYRIC_VERIFY_UPSCALE to download and run the real MLX models.")
        try await verifySavedStoryboard(mode: .original, enhance: true)
    }

    func testModelOutputAgainstFloat32Reference() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LYRIC_VERIFY_UPSCALE"] == "1")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var rgba = Data()
        for pixel in 0..<(9 * 7) {
            for channel in 0..<3 { rgba.append(UInt8(truncatingIfNeeded: (3 * pixel + channel) * 73 + 19)) }
            rgba.append(255)
        }
        // Independent float32 OIHW convolution and NCHW pixel-shuffle reference, with the pinned weights.
        let cases: [(FootageModel, [Int])] = [
            (.general, [43, 43, 108, 44, 151, 189, 154, 129, 29, 14, 83, 144]),
            (.animation, [114, 84, 75, 70, 189, 185, 153, 174, 91, 0, 58, 169])
        ]
        for (model, expected) in cases {
            let url = try await model.weights(in: directory)
            let network = try FootageNetwork(model: model, url: url)
            if model == .animation { try verifyCutout(network) }
            let actual = try network.upscale(rgba, width: 9, height: 7)
            XCTAssertEqual(actual.count, 36 * 28 * 3)
            let points = [(0, 0), (8, 11), (13, 17), (27, 35)]
            for (index, (row, col)) in points.enumerated() {
                for channel in 0..<3 {
                    XCTAssertEqual(Int(actual[(row * 36 + col) * 3 + channel]), expected[index * 3 + channel],
                                   accuracy: 3, model.title)
                }
            }
        }
    }

    private func verifyCutout(_ network: FootageNetwork) throws {
        let colors = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 300, height: 32, bitsPerComponent: 8,
                                             bytesPerRow: 1200, space: colors, bitmapInfo: info))
        canvas.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
        canvas.fill(CGRect(x: 0, y: 0, width: 300, height: 16))
        let output = try network.render(XCTUnwrap(canvas.makeImage()), target: CGSize(width: 1200, height: 128))
        for (x, y, alpha) in [(512, 20, 0), (512, 96, 128), (1023, 96, 128), (1024, 96, 128)] {
            let pixel = try XCTUnwrap(output.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: 4, space: colors, bitmapInfo: info))
            ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let rgba = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertEqual(Int(rgba[3]), alpha, accuracy: 1)
            if alpha > 0 { XCTAssertGreaterThan(rgba[0], 100) }
        }
    }

    func testFootageTarget() {
        XCTAssertEqual(footageTarget(CGSize(width: 1280, height: 720), video: true), CGSize(width: 3840, height: 2160))
        XCTAssertEqual(footageTarget(CGSize(width: 360, height: 640), video: true), CGSize(width: 2160, height: 3840))
        XCTAssertEqual(footageTarget(CGSize(width: 800, height: 800), video: false), CGSize(width: 2160, height: 2160))
        XCTAssertNil(footageTarget(CGSize(width: 3840, height: 2160), video: true))
        XCTAssertNil(footageTarget(CGSize(width: 7680, height: 4320), video: false))
    }

    /// The red-to-green clip carries its own audio. The blue stills contain the
    /// provider's full image, embedded in the document before it is reopened.
    @MainActor private func verifySavedStoryboard(mode: VideoLyricMode, enhance: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let fixture = root.appendingPathComponent("fixture.mp4")
        try ffmpeg(["-f", "lavfi", "-i", "color=c=red:s=160x90:r=8:d=0.5",
                    "-f", "lavfi", "-i", "color=c=lime:s=160x90:r=8:d=1.5",
                    "-f", "lavfi", "-i", "sine=frequency=800:duration=2",
                    "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]", "-map", "[v]", "-map", "2:a",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", fixture.path])
        let still = root.appendingPathComponent("blue.jpg")
        try ffmpeg(["-f", "lavfi", "-i", "color=c=blue:s=2560x1440", "-frames:v", "1", still.path])

        var board = VideoStoryboard(track: mode.rawValue, look: VideoLook())
        board.imageModel = StoryboardImageModel(provider: .flowcy, model: ArtworkModel(id: "fixture", name: "Fixture", chat: false))
        var verse = VideoStoryboard.Shot(id: "verse", start: 0, end: 1)
        verse.frame = try Data(contentsOf: still)
        verse.frameKey = board.frameKey(verse)
        verse.frameProvider = "Flowcy"
        verse.frameIsFullResolution = true
        var chorus = VideoStoryboard.Shot(id: "chorus", start: 1, end: 2)
        chorus.userMedium = .video
        chorus.movement = "Turn toward the camera"
        chorus.clip = try Data(contentsOf: fixture)
        chorus.clipKey = board.clipKey(chorus)
        var outro = verse
        outro.id = "outro"; outro.start = 2; outro.end = 3
        board.shots = [verse, chorus, outro]
        var song = Song()
        song.storyboards = [board]
        let document = root.appendingPathComponent("song.lyricstudio")
        try JSONEncoder().encode(song).write(to: document)
        try FileManager.default.removeItem(at: fixture)
        try FileManager.default.removeItem(at: still)
        let reopened = try XCTUnwrap(JSONDecoder().decode(Song.self, from: Data(contentsOf: document)).storyboards.first)
        var (assets, art) = try await VideoArtist(reopened.artworkConfiguration).paint(reopened) { _, _ in }
        XCTAssertEqual(assets.count, 2)
        for data in assets.values {
            XCTAssertEqual(data, verse.frame)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(frame.width, 2560)
            XCTAssertEqual(frame.height, 1440)
        }
        try reopened.addClips(to: &assets)
        try VideoWorkspace.writeAssets(assets, to: root)
        try reopened.source(art).write(to: src.appendingPathComponent("storyboard.ts"), atomically: true, encoding: .utf8)
        try VideoKit.source.write(to: src.appendingPathComponent("kit.tsx"), atomically: true, encoding: .utf8)
        let soundtrack = root.appendingPathComponent("public/song.m4a")
        try ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:duration=3", "-c:a", "aac", soundtrack.path])
        try #"{"fps":8,"audio":"song.m4a","lines":[{"start":1,"end":2,"text":"Chorus","words":[{"start":1}]}]}"#
            .write(to: src.appendingPathComponent("song.json"), atomically: true, encoding: .utf8)
        let lyricStage = """
        import React from 'react';
        import {useCurrentFrame} from 'remotion';
        import {Stage} from './kit';
        import song from './song.json';
        export const Video = () => {
          const t = useCurrentFrame()/8;
          const line = song.lines.find(l => t >= l.start && t < l.end);
          return <><Stage t={t} scrim={false}/>{line && <div style={{position:'absolute',top:0,left:0,
            width:480,height:200,backgroundColor:'#ffffff',color:'#000000',fontSize:24}}>{line.text}</div>}</>;
        };
        """
        try (mode == .none ? LyricVideoSheet.pictureOnlyStage : lyricStage)
            .write(to: src.appendingPathComponent("video.tsx"), atomically: true, encoding: .utf8)
        let entry = """
        import React from 'react';
        import {registerRoot, Composition} from 'remotion';
        import {Video} from './video';
        registerRoot(() => <Composition id="Main" component={Video} width={1920} height={1080} fps={8} durationInFrames={24}/>);
        """
        try entry.write(to: src.appendingPathComponent("index.tsx"), atomically: true, encoding: .utf8)
        let engine = MotionVideoEngine()
        defer { engine.closeAll() }
        var enhanced: [String: String] = [:]
        var previewAssets: [String: String] = [:]
        if enhance {
            let prep = FootagePreparation(cache: root.appending(path: "cache"), models: root.appending(path: "models"))
            enhanced = try await prep.prepare(in: root, model: .general) { _ in }
            let mp4 = try XCTUnwrap(enhanced.values.first(where: { $0.hasSuffix(".mp4") }))
            let clip = AVURLAsset(url: URL(fileURLWithPath: mp4))
            let tracks = try await clip.loadTracks(withMediaType: .video)
            let dimensions = try await XCTUnwrap(tracks.first).load(.naturalSize)
            XCTAssertEqual(dimensions, CGSize(width: 3840, height: 2160))
            let png = try XCTUnwrap(enhanced.values.first(where: { $0.hasSuffix(".png") }))
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: png) as CFURL, nil))
            let still = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(still.width, 3840)
            XCTAssertEqual(still.height, 2160)
            let second = try await prep.prepare(in: root, model: .general) { _ in XCTFail("Unexpected cache miss") }
            XCTAssertEqual(second, enhanced)
            previewAssets = try await prep.prepare(in: root, model: .general, forPreview: true) { _ in }
            let previewPNG = try XCTUnwrap(previewAssets.values.first(where: { $0.hasSuffix(".png") }))
            let previewSource = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: previewPNG) as CFURL, nil))
            let previewStill = try XCTUnwrap(CGImageSourceCreateImageAtIndex(previewSource, 0, nil))
            XCTAssertEqual(previewStill.width, 1920)
            XCTAssertEqual(previewStill.height, 1080)
            let cachedPreview = try await prep.prepare(in: root, model: .general, forPreview: true) { _ in XCTFail("Unexpected preview cache miss") }
            XCTAssertEqual(cachedPreview, previewAssets)
            try FileManager.default.removeItem(at: root.appending(path: "public/scenes"))
        }
        let previewProject = try await engine.prepare(projectURL: root, entryPoint: "src/index.tsx", enhancedAssets: previewAssets)
        let preview = try await engine.makePreviewSession(project: previewProject)
        let frames = [(7, 2), (8, 0), (12, 1), (16, 2), (9, 0)]
        for (frame, channel) in frames {
            try await preview.seek(to: frame)
            for _ in 0..<200 where preview.player.displayedFrame?.frame != frame {
                try await Task.sleep(for: .milliseconds(25))
            }
            let displayed = try XCTUnwrap(preview.player.displayedFrame)
            XCTAssertEqual(displayed.image.width, 1920)
            XCTAssertEqual(displayed.image.height, 1080)
            XCTAssertEqual(displayed.frame, frame)
            try assertColor(displayed.image, channel: channel, frame: frame, lyricsVisible: mode != .none && (8..<16).contains(frame))
        }
        let output = root.appendingPathComponent("export.mp4")
        let project = try await engine.prepare(projectURL: root, entryPoint: "src/index.tsx", enhancedAssets: enhanced)
        try await engine.renderMovie(project: project, to: output,
                                     settings: .init(width: enhance ? 3840 : 320, height: enhance ? 2160 : 180, fps: 8, concurrency: 2)) { _ in }
        let movie = AVURLAsset(url: output)
        let audioTracks = try await movie.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1)
        // Sample the chorus, where the 800 Hz clip audio would otherwise play.
        let pcm = root.appendingPathComponent("audio.raw")
        try ffmpeg(["-ss", "1", "-i", output.path, "-t", "1", "-vn", "-ac", "1", "-ar", "8000", "-f", "s16le", pcm.path])
        let bytes = try Data(contentsOf: pcm)
        let samples = stride(from: 0, to: bytes.count - 1, by: 2).map { i in
            Int(Int16(bitPattern: UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)))
        }
        func energy(at frequency: Double) -> Double {
            var real = 0.0, imag = 0.0
            for (i, sample) in samples.enumerated() {
                let phase = 2 * Double.pi * frequency * Double(i) / 8000
                real += Double(sample) * cos(phase)
                imag += Double(sample) * sin(phase)
            }
            return hypot(real, imag)
        }
        XCTAssertGreaterThan(energy(at: 440), 1_000)
        XCTAssertLessThan(energy(at: 800), energy(at: 440) * 0.05)
        let duration = try await movie.load(.duration)
        XCTAssertEqual(duration.seconds, 3, accuracy: 0.01)
        let reader = AVAssetImageGenerator(asset: movie)
        reader.requestedTimeToleranceBefore = .zero
        reader.requestedTimeToleranceAfter = .zero
        for (frame, channel) in frames {
            let (image, _) = try await reader.image(at: CMTime(value: Int64(frame), timescale: 8))
            if enhance { XCTAssertEqual(image.width, 3840); XCTAssertEqual(image.height, 2160) }
            try assertColor(image, channel: channel, frame: frame, lyricsVisible: mode != .none && (8..<16).contains(frame))
        }
    }

    private func assertColor(_ image: CGImage, channel: Int, frame: Int, lyricsVisible: Bool) throws {
        let lyricArea = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 8, y: image.height / 10, width: 1, height: 1)))
        let picture = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgb = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let rgbMessage = "Frame \(frame), channel \(channel), RGB \(Array(UnsafeBufferPointer(start: rgb, count: 3)))"
        for index in 0..<3 {
            if index == channel { XCTAssertGreaterThan(rgb[index], 160, rgbMessage) }
            else { XCTAssertLessThan(rgb[index], 75, rgbMessage) }
        }
        context.draw(lyricArea, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let isWhite = (0..<3).allSatisfy { rgb[$0] > 220 }
        XCTAssertEqual(isWhite, lyricsVisible, "Lyric visibility at frame \(frame)")
    }

    private func ffmpeg(_ arguments: [String]) throws {
        let executable = try XCTUnwrap(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }, "Install FFmpeg to generate the video fixture.")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-v", "error", "-nostdin"] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
