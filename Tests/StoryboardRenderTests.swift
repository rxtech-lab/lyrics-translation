import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import RxAgentSDK
import XCTest
@testable import LyricStudio

final class StoryboardRenderTests: XCTestCase {
    @MainActor func testSceneReviewReturnsCurrentDraftImagesOverMCP() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = VideoWorkspace(root: root, probeFrame: 0, locked: [
            "song.json": #"{"audio":""}"#,
            "index.tsx": """
                import React from 'react';
                import {Composition, registerRoot} from 'remotion';
                import {Video} from './video';
                registerRoot(() => <Composition id="Main" component={Video} width={1920} height={1080} fps={4} durationInFrames={8}/>);
                """
        ], drawsArtwork: false, artwork: ArtworkConfiguration())
        defer { workspace.close() }
        try workspace.restoreLocked()
        let draft = """
        import React from 'react';
        import {useCurrentFrame} from 'remotion';
        export const Video = () => <div style={{width:1920,height:1080,backgroundColor:useCurrentFrame() < 3 ? '#ff0000' : '#00ff00'}}/>;
        """
        try workspace.write(["video.tsx": draft, "storyboard.ts":
            #"export const storyboard = {"shots":[{"id":"chorus","title":"Chorus","start":0.5,"end":1.25}]};"#])
        let server = try await workspace.startSceneReview(useStdio: false)
        guard case .http(let endpoint, _) = server.transport else { return XCTFail("Expected HTTP MCP transport.") }
        let client = MCPHTTPClient(endpoint: endpoint)
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["review_scene"])

        func screenshots(_ arguments: JSONValue, frames: [Int], channels: [Int]) async throws {
            let result = try await client.callTool(name: "review_scene", arguments: arguments)
            let blocks = try XCTUnwrap(result["content"]?.arrayValue)
            XCTAssertEqual(result["isError"]?.boolValue, false, blocks.first?["text"]?.stringValue ?? "")
            guard blocks.count == frames.count * 2 else { return XCTFail("Expected a label and image for every frame.") }
            for (index, frame) in frames.enumerated() {
                XCTAssertTrue(blocks[index * 2]["text"]?.stringValue?.hasSuffix("(frame \(frame))") == true)
                let block = blocks[index * 2 + 1]
                XCTAssertEqual(block["type"]?.stringValue, "image")
                XCTAssertEqual(block["mimeType"]?.stringValue, "image/jpeg")
                let encoded = try XCTUnwrap(block["data"]?.stringValue)
                let data = try XCTUnwrap(Data(base64Encoded: encoded))
                let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(image.width, 1280)
                XCTAssertEqual(image.height, 720)
                try assertColor(image, channel: channels[index], frame: frame, lyricsVisible: false)
            }
        }

        try await screenshots([:], frames: [0], channels: [0])
        try await screenshots(["shot_id": "chorus"], frames: [2, 3, 4], channels: [0, 1, 1])
        try workspace.write(["video.tsx": draft.replacingOccurrences(of: "#00ff00", with: "#0000ff")])
        try await screenshots(["timestamps": [1, 0.5, 0.51]], frames: [2, 4], channels: [0, 2])
        let invalid = try await client.callTool(name: "review_scene", arguments: ["timestamps": [2]])
        XCTAssertEqual(invalid["isError"]?.boolValue, true)
        XCTAssertEqual(invalid["content"]?[0]?["type"]?.stringValue, "text")
    }

    @MainActor func testExportResolutionPresetsProduceExpectedMP4Sizes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appending(path: "src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try #"{"audio":""}"#.write(to: src.appending(path: "song.json"), atomically: true, encoding: .utf8)
        try """
        import React from 'react';
        import {Composition, registerRoot} from 'remotion';
        const Video = () => <div style={{width:1920,height:1080,backgroundColor:'blue'}}/>;
        registerRoot(() => <Composition id="Main" component={Video} width={1920} height={1080} fps={30} durationInFrames={2}/>);
        """.write(to: src.appending(path: "index.tsx"), atomically: true, encoding: .utf8)

        let engine = MotionVideoEngine()
        defer { engine.closeAll() }
        let project = try await engine.prepare(projectURL: root, entryPoint: "src/index.tsx")
        XCTAssertEqual(VideoResolution.allCases.map(\.label), ["720p", "1080p", "4K"])
        let sizes = [CGSize(width: 1280, height: 720), CGSize(width: 1920, height: 1080), CGSize(width: 3840, height: 2160)]
        for (resolution, expected) in zip(VideoResolution.allCases, sizes) {
            let url = root.appending(path: "\(resolution.label).mp4")
            try await engine.renderMovie(project: project, to: url,
                                         settings: .init(width: resolution.width, height: resolution.height, fps: 30, concurrency: 1)) { _ in }
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let actual = try await XCTUnwrap(tracks.first).load(.naturalSize)
            XCTAssertEqual(actual, expected, resolution.label)
        }
    }

    @MainActor func testSavedClipInPreviewAndExport() async throws {
        try await verifySavedStoryboard(mode: .original)
    }

    @MainActor func testMLXSceneVideoJoinsTwoShotsAndContinuesFromTheCut() async throws {
        let plan = try MLXSceneVideoPlan(duration: 8, fps: 24, frameStep: 17, frameOffset: 5, frameReserve: 1)
        XCTAssertEqual(plan.shots.map(\.frames), [96, 96])
        XCTAssertEqual(plan.shots.map(\.generatedFrames), [107, 107])
        let boundary = try MLXSceneVideoPlan(duration: 107.0 / 24, fps: 24, frameStep: 17, frameOffset: 5, frameReserve: 1)
        XCTAssertEqual(boundary.shots.map(\.frames), [107])
        XCTAssertEqual(boundary.shots.map(\.generatedFrames), [124])
        let ltx = try MLXSceneVideoPlan(duration: 8.001, fps: 24, frameStep: 8, frameOffset: 1)
        XCTAssertEqual(ltx.shots.map(\.frames), [97, 96])
        XCTAssertEqual(ltx.shots.map(\.generatedFrames), [97, 97])

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let opening = try LocalFrames.syntheticFrame(layout: 0, width: 128, height: 96)
        let continuation = try LocalFrames.syntheticFrame(layout: 1, width: 128, height: 96)
        let expected = try LocalFrames.Samples(png: continuation)
        var requests: [Int] = []
        let mp4 = try await EngineVideo.assembleScene(plan, startFrame: opening, continueFromLastFrame: true) { index, shot, frame in
            requests.append(index)
            if index == 0 {
                XCTAssertEqual(frame, opening)
            } else {
                let actual = try LocalFrames.Samples(png: XCTUnwrap(frame))
                XCTAssertLessThan(actual.difference(expected), 0.03)
            }
            // Only the last retained frame in shot 1 shows the continuation. Its encoded tail is trimmed.
            var images = Array(repeating: index == 0 ? opening : continuation, count: shot.generatedFrames)
            images[shot.frames - 1] = continuation
            let file = root.appending(path: "fixture-\(index).mp4")
            let audio = EngineVideo.Soundtrack(sampleRate: 24_000, channels: 1,
                                               pcm: Data(count: 2_000 * shot.generatedFrames))
            try EngineVideo.write(.init(frames: images, soundtrack: audio), fps: 24, to: file)
            return try Data(contentsOf: file)
        }
        XCTAssertEqual(requests, [0, 1])
        let file = root.appending(path: "scene.mp4")
        try mp4.write(to: file)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 8, accuracy: 0.001)
        let inspection = try await EngineVideo.inspect(mp4)
        XCTAssertTrue(inspection.hasAudio)
        XCTAssertLessThan(inspection.last.difference(expected), 0.03)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        let cut = try await generator.image(at: CMTime(seconds: 4, preferredTimescale: 24)).image
        XCTAssertLessThan(try LocalFrames.Samples(cut).difference(expected), 0.03)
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

    private func artwork(_ width: Int, _ height: Int, _ shapes: [CGRect], ellipses: [CGRect] = []) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Shapes use image coordinates, with y pointing down.
        canvas.translateBy(x: 0, y: CGFloat(height)); canvas.scaleBy(x: 1, y: -1)
        canvas.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        canvas.fill(shapes)
        for ellipse in ellipses { canvas.fillEllipse(in: ellipse) }
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @MainActor func testImportImagePastPreviousSceneAssetLimits() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let workspace = VideoWorkspace(root: root, probeFrame: 0, artwork: ArtworkConfiguration())
        defer {
            workspace.close()
            try? FileManager.default.removeItem(at: root)
        }
        let png = try artwork(1, 1, [CGRect(x: 0, y: 0, width: 1, height: 1)])
        try VideoWorkspace.writeAssets(["clip.mp4": Data()], to: root)
        let clip = try FileHandle(forWritingTo: workspace.assetURL(named: "clip.mp4"))
        defer { try? clip.close() }
        try clip.truncate(atOffset: 256_000_001)
        let source = root.appending(path: "source.png")
        try png.write(to: source)
        let context = AgentToolContext(threadID: .init(), workingDirectory: root)
        let importImage = try XCTUnwrap(workspace.tools.first { $0.name == "import_image" })

        let pastByteLimit = await importImage.call(["source_path": .string(source.path), "name": "first.png"], context: context)
        XCTAssertFalse(pastByteLimit.isError, pastByteLimit.content)
        XCTAssertEqual(try Data(contentsOf: workspace.assetURL(named: "first.png")), png)

        let layers = Dictionary(uniqueKeysWithValues: (1...78).map { ("existing-\($0).png", png) })
        try VideoWorkspace.writeAssets(layers, to: root)
        let pastCountLimit = await importImage.call(["source_path": .string(source.path), "name": "extra.png"], context: context)
        XCTAssertFalse(pastCountLimit.isError, pastCountLimit.content)
        XCTAssertEqual(try Data(contentsOf: workspace.assetURL(named: "extra.png")), png)

        let duplicate = await importImage.call(["source_path": .string(source.path), "name": "extra.png"], context: context)
        XCTAssertTrue(duplicate.isError)
        XCTAssertTrue(duplicate.content.contains("already exists"))
    }

    func testCutOffSides() throws {
        // A rail only 7% as wide as the artwork that leaves through the top.
        let rail = try artwork(800, 400, [CGRect(x: 40, y: 0, width: 50, height: 300), CGRect(x: 40, y: 250, width: 700, height: 50)])
        XCTAssertEqual(try ArtworkPNG.cutout(rail).edges, "t")
        // Hair that just touches the top border above shoulders that leave through the base.
        let bust = try artwork(800, 800, [CGRect(x: 100, y: 500, width: 600, height: 300)], ellipses: [CGRect(x: 250, y: 0, width: 300, height: 600)])
        XCTAssertEqual(try ArtworkPNG.cutout(bust, figure: true).edges, "b")
        // A person cut straight at the waist above the border.
        let waist = try artwork(800, 800, [CGRect(x: 200, y: 40, width: 400, height: 700)])
        XCTAssertEqual(try ArtworkPNG.cutout(waist, figure: true).edges, "b")
    }

    /// One shot per case on a dark plate. The artwork is red and fills its image, so a visible cut-off side shows as plate in the probed strip.
    @MainActor func testCutOffArtworkStaysAgainstTheFrameAndLightIsSoft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let plate = root.appendingPathComponent("plate.png")
        try ffmpeg(["-f", "lavfi", "-i", "color=c=0x202840:s=1920x1080", "-frames:v", "1", plate.path])
        try VideoWorkspace.writeAssets(["plate.png": Data(contentsOf: plate), "art.png": artwork(160, 90, [CGRect(x: 0, y: 0, width: 160, height: 90)])], to: root)

        struct Case { var edges: String, role = "subject", camera: String, motion: String, x: Double, y: Double, height: Double }
        let cases = [Case(edges: "tb", camera: "tilt-down", motion: "breathe", x: 0.28, y: 0.73, height: 1.08),
                     Case(edges: "t", role: "foreground", camera: "tilt-up", motion: "still", x: 0.5, y: 0.48, height: 0.76),
                     Case(edges: "b", camera: "crane-up", motion: "bounce", x: 0.5, y: 0.6, height: 0.5),
                     Case(edges: "l", role: "foreground", camera: "orbit", motion: "pass-left", x: 0.4, y: 0.5, height: 0.6),
                     Case(edges: "r", role: "midground", camera: "pan-left", motion: "enter-left", x: 0.6, y: 0.5, height: 0.6),
                     Case(edges: "lr", role: "midground", camera: "roll", motion: "sway", x: 0.5, y: 0.5, height: 0.5)]
        let lights = ["bokeh", "rays", "fog"]
        var shots: [[String: Any]] = [], layer: [String: Any] = ["src": "plate.png", "role": "background", "motion": "still", "x": 0.5, "y": 0.5, "height": 0.85, "aspect": 1.778, "edges": ""]
        let background = layer
        for (index, item) in cases.enumerated() {
            layer = ["src": "art.png", "role": item.role, "motion": item.motion, "x": item.x, "y": item.y, "height": item.height, "aspect": 16.0 / 9, "edges": item.edges]
            shots.append(["id": "case\(index)", "start": index * 6, "end": index * 6 + 6, "title": "", "camera": item.camera, "transition": "cut", "energy": 0.9,
                          "effects": [String](), "lyrics": "top", "layers": [background, layer]])
        }
        for (index, light) in lights.enumerated() {
            let start = (cases.count + index) * 6
            shots.append(["id": light, "start": start, "end": start + 6, "title": "", "camera": "drift", "transition": "cut", "energy": 0.9,
                          "effects": [light], "lyrics": "top", "layers": [background]])
        }
        let board = try JSONSerialization.data(withJSONObject: ["title": "", "palette": ["#8A98AD", "#D4C4AE", "#F2EBDE"], "shots": shots])
        try "export const storyboard = \(String(decoding: board, as: UTF8.self));".write(to: src.appendingPathComponent("storyboard.ts"), atomically: true, encoding: .utf8)
        try VideoKit.source.write(to: src.appendingPathComponent("kit.tsx"), atomically: true, encoding: .utf8)
        try #"{"fps":2,"audio":"","lines":[]}"#.write(to: src.appendingPathComponent("song.json"), atomically: true, encoding: .utf8)
        try """
        import React from 'react';
        import {registerRoot, Composition, useCurrentFrame} from 'remotion';
        import {Stage} from './kit';
        const Video = () => <Stage t={useCurrentFrame() / 2} scrim={false}/>;
        registerRoot(() => <Composition id="Main" component={Video} width={1920} height={1080} fps={2} durationInFrames={\(shots.count * 12)}/>);
        """.write(to: src.appendingPathComponent("index.tsx"), atomically: true, encoding: .utf8)
        let engine = MotionVideoEngine()
        defer { engine.closeAll() }
        let project = try await engine.prepare(projectURL: root, entryPoint: "src/index.tsx")
        func render(_ frame: Int) async throws -> (bytes: [UInt8], row: Int) {
            let url = root.appendingPathComponent("\(frame).png")
            try await engine.renderStill(project: project, frame: frame, to: url)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            var bytes = [UInt8](repeating: 0, count: 1920 * 1080 * 4)
            bytes.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 7680, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.draw(image, in: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            }
            return (bytes, 7680)
        }
        for (index, item) in cases.enumerated() {
            for step in [4, 6, 8, 11] { // after the entrance
                let (bytes, row) = try await render(index * 12 + step)
                func red(_ x: Int, _ y: Int) -> Bool { bytes[y * row + x * 4] > 180 && bytes[y * row + x * 4 + 2] < 80 }
                // Somewhere along each cut-off side the artwork has to meet the frame itself.
                for side in item.edges {
                    let touches = switch side {
                    case "l": (0..<1080).contains { red(1, $0) }
                    case "r": (0..<1080).contains { red(1918, $0) }
                    case "t": (0..<1920).contains { red($0, 1) }
                    default: (0..<1920).contains { red($0, 1078) }
                    }
                    XCTAssertTrue(touches, "\(item.camera) \(item.motion): the \(side) side of \(item.edges) artwork is inside the frame at step \(step)")
                }
            }
        }
        for (index, light) in lights.enumerated() {
            let (bytes, row) = try await render((cases.count + index) * 12 + 6)
            var step = 0, brightest = 0
            for y in stride(from: 4, to: 1076, by: 3) {
                for x in stride(from: 4, to: 1912, by: 3) {
                    let p = y * row + x * 4 + 1, value = Int(bytes[p])
                    step = max(step, abs(value - Int(bytes[p + 16])), abs(value - Int(bytes[p + 4 * row])))
                    brightest = max(brightest, value)
                }
            }
            XCTAssertLessThan(step, 12, "\(light) has a visible outline")
            XCTAssertGreaterThan(brightest, 50, "\(light) is not visible")
            XCTAssertLessThan(brightest, 190, "\(light) washes out the picture")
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
        try (mode == .none ? LyricVideoView.pictureOnlyStage : lyricStage)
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

    @MainActor func testPreviewRefinementConvertsClipToStillAndBack() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = VideoWorkspace(root: root, probeFrame: 0)
        defer { workspace.close() }
        var board = VideoStoryboard(track: "Original", look: .initial)
        board.shots = [.init(id: "scene", start: 0, end: 1, title: "Opening", userMedium: .video),
                       .init(id: "next", start: 1, end: 2, title: "Next")]
        let source = try board.source([:])
        let script = LyricVideoScript(track: board.track, files: ["storyboard.ts": source], style: "Concert", agent: "Storyboard")
        try workspace.write(script.files ?? [:])
        try VideoWorkspace.writeAssets([:], to: root)
        let clip = VideoStoryboard.clipFilename(index: 0)
        try ffmpeg(["-f", "lavfi", "-i", "color=c=red:s=160x90:r=8:d=1", "-c:v", "libx264", workspace.assetDirectory.appending(path: clip).path])
        workspace.sceneMedia = PreviewSceneMedia(video: script, board: board)
        try await workspace.convertScene("scene", to: .image, movement: "")
        let image = try XCTUnwrap(PreviewScenePlan(workspace.files()["storyboard.ts"]))
        XCTAssertEqual(image.scenes[0].medium, .image)
        let filename = try XCTUnwrap(image.shots[0]["layers"]?[0]?["src"]?.stringValue)
        let data = try XCTUnwrap(workspace.assets()[filename])
        XCTAssertNotNil(CGImageSourceCreateWithData(data as CFData, nil))
        try await workspace.convertScene("scene", to: .video, movement: "")
        let restored = try XCTUnwrap(PreviewScenePlan(workspace.files()["storyboard.ts"]))
        XCTAssertEqual(restored.shots[0]["clip"]?.stringValue, clip)
        XCTAssertEqual(restored.scenes[0].medium, .video)
        XCTAssertEqual(restored.shots[1], PreviewScenePlan(source)?.shots[1])
        XCTAssertEqual(script.files?["storyboard.ts"], source)

        // An explicit motion prompt must reach generation even when the shot already uses video.
        let staged = workspace.files()["storyboard.ts"]
        do {
            try await workspace.convertScene("scene", to: .video, movement: "The singer turns to the camera.")
            XCTFail("Regeneration should require a clip model.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("No clip model is chosen"))
        }
        XCTAssertEqual(workspace.files()["storyboard.ts"], staged)
    }

    @MainActor func testLocalRefinementToolQueuesConversionAndPreservesItsFailureForFinalCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let workspace = VideoWorkspace(root: root, probeFrame: 0)
        defer {
            workspace.close()
            try? FileManager.default.removeItem(at: root)
        }
        var board = VideoStoryboard(track: "Original", look: .initial)
        board.shots = [.init(id: "opening", start: 0, end: 1, title: "Opening", userMedium: .video),
                       .init(id: "closing", start: 1, end: 2, title: "Closing")]
        let source = try board.source([:])
        let script = LyricVideoScript(track: board.track, files: ["storyboard.ts": source], style: "Concert", agent: "Storyboard")
        try workspace.write(["storyboard.ts": source])
        try VideoWorkspace.writeAssets([:], to: root)
        let clip = VideoStoryboard.clipFilename(index: 0)
        let png = try LocalFrames.syntheticFrame(layout: 0, width: 128, height: 96)
        try EngineVideo.write(.init(frames: Array(repeating: png, count: 8)), fps: 8, to: workspace.assetURL(named: clip))

        let missing = LocalModelRef(repo: "fixture/missing-model", revision: "fixture", variant: "fixture")
        workspace.sceneMedia = PreviewSceneMedia(video: script, board: board, videoChoice: .local(missing))
        workspace.expectedMedia = ["opening": .image, "closing": .video]
        let context = AgentToolContext(threadID: .init(), workingDirectory: root)
        let convert = try XCTUnwrap(workspace.tools.first { $0.name == "set_scene_medium" })
        let opening = await convert.call(["id": "opening", "medium": "image"], context: context)
        XCTAssertTrue(opening.content.hasPrefix("Queued shot opening"), opening.content)
        let closing = await convert.call(["id": "closing", "medium": "video"], context: context)
        XCTAssertTrue(closing.content.hasPrefix("Queued shot closing"), closing.content)

        try await workspace.waitForSceneConversions()
        XCTAssertFalse(workspace.isConvertingScene)
        let scenes = try XCTUnwrap(PreviewScenePlan(workspace.files()["storyboard.ts"])).scenes
        XCTAssertEqual(scenes.map(\.medium), [.image, .image])
        let failure = await workspace.check()
        XCTAssertEqual(failure, "Shot closing: fixture/missing-model was deleted. Choose another model.")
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
