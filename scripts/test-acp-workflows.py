"""Run against a Debug build: python3 scripts/test-acp-workflows.py DERIVED_DATA [SOURCE_PACKAGES]."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run_fixture_agent():
    """An ACP agent with a grouped model selector and stdio-only MCP support."""
    selected = "default"
    servers = []

    def emit(message):
        print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)

    for line in sys.stdin:
        message = json.loads(line)
        method = message["method"]
        params = message.get("params", {})
        if method == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {}}
        elif method == "session/new":
            servers = params["mcpServers"]
            result = {"sessionId": "fixture-session", "configOptions": [{
                "category": "model", "type": "select", "id": "model-selector",
                "currentValue": selected, "options": [{"group": "models", "name": "Models", "options": [
                    {"value": "default", "name": "Default"}, {"value": "fixture-model", "name": "Fixture Model"}
                ]}]
            }]}
        elif method == "session/set_config_option":
            assert params["sessionId"] == "fixture-session" and params["configId"] == "model-selector"
            selected = params["value"]
            result = {}
        elif method == "session/prompt":
            assert selected == "fixture-model", "The turn used the wrong model"
            emit({"id": "permission", "method": "session/request_permission", "params": {
                "sessionId": "fixture-session",
                "toolCall": {"toolCallId": "tool-1", "title": "*", "kind": "other"},
                "options": [{"optionId": "decline", "name": "Reject", "kind": "reject_once"},
                            {"optionId": "approve", "name": "Allow", "kind": "allow_once"}]
            }})
            response = json.loads(next(sys.stdin))
            assert response["id"] == "permission"
            if response["result"]["outcome"] != {"outcome": "selected", "optionId": "approve"}:
                emit({"id": message["id"], "error": {"code": -32603, "message": "ACP tool permission was denied"}})
                return
            prompt = params["prompt"][0]["text"]
            if servers:
                server, = servers
                assert server["name"] == "rxagent-tools" and server["command"] == "/bin/sh"
                scene = """import React from 'react';
import {AbsoluteFill} from 'remotion';
import song from './song.json';
export const Video = () => <AbsoluteFill style={{backgroundColor:'#123456', justifyContent:'center',
  alignItems:'center', color:'#ffd800', fontSize:54}}><div>{song.lyric}</div></AbsoluteFill>;"""
                requests = [{"name": "write_file", "arguments": {"path": "video.tsx", "content": scene}},
                            {"name": "check_video", "arguments": {}}]
                for n, params in enumerate(requests):
                    call = {"jsonrpc": "2.0", "id": n, "method": "tools/call", "params": params}
                    output = subprocess.check_output([server["command"], *server["args"]],
                                                     input=json.dumps(call) + "\n", text=True, timeout=45)
                    response = json.loads(output)["result"]
                    if response["isError"]:
                        emit({"id": message["id"], "error": {"code": -32603, "message": str(response["content"])}})
                        return
                text = "Rendered the translated lyric."
            elif "Plan the original song's" in prompt:
                text = '{"groups":[],"conflicts":[]}'
            elif "Find every rhyme between" in prompt:
                rhymes = []
                if "Night" in prompt and "Find every rhyme between line 1 " in prompt:
                    rhymes = [{"words": "Night / light", "sound": "aɪt", "relatedLines": [3]}]
                text = json.dumps({"syllables": 1, "stress": "1", "rhymes": rhymes})
            elif "Independently verify this candidate" in prompt:
                text = '{"passes":true,"corrections":"","checks":[]}'
            else:
                text = "Light"
            emit({"method": "session/update", "params": {"sessionId": "fixture-session", "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}
            }}})
            result = {"stopReason": "end_turn"}
        else:
            raise AssertionError(f"Unexpected request {method}")
        emit({"id": message["id"], "result": result})


HARNESS = r'''
import Foundation
import SwiftUI
import ImageIO
@testable import LyricStudio

@main struct Check {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let fixture = URL(filePath: CommandLine.arguments[1])
        let temporary = URL(filePath: CommandLine.arguments[2])
        // Only touch a registry inside this run's temporary home.
        precondition(InstalledACPClient.root.resolvingSymlinksInPath().path.hasPrefix(temporary.resolvingSymlinksInPath().path + "/"))
        let client = InstalledACPClient(id: "acp-fixture", name: "Fixture", version: "1", executable: CommandLine.arguments[3],
                                        arguments: [fixture.path, "--agent"], environment: [:])
        let directory = InstalledACPClient.root.appending(path: client.id)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(client).write(to: directory.appending(path: "client.json"))
        var setting = AgentSetting(id: "Director")
        setting.clientSelectionID = AgentSetting.acpSelectionID(client.id)
        setting.model = "fixture-model"
        let models = try await ProviderModels.load(setting)
        precondition(models.map(\.id) == ["default", "fixture-model"])
        var song = Song()
        song.lines = [LyricLine(original: "Luz")]
        song.agents = song.agents.map { role in
            var agent = setting
            agent.id = role.id
            return agent
        }
        let pipeline = Pipeline()
        var analysisSong = Song()
        analysisSong.agents = song.agents
        analysisSong.lines = [
            LyricLine(original: "Night", translated: "Noche", review: "Reviewed", approved: true),
            LyricLine(original: "Rain", syllables: 4),
            LyricLine(original: "Light", syllables: 5)
        ]
        let original = analysisSong.lines[0]
        let analysisBinding = Binding(get: { analysisSong }, set: { analysisSong = $0 })
        analysisSong.setRhymes([Rhyme(words: "stale", sound: "old", relatedLines: [2])], at: 0)
        pipeline.analyze(song: analysisBinding, lines: [original.id])
        while pipeline.running { try await Task.sleep(for: .milliseconds(50)) }
        precondition(pipeline.error == nil, pipeline.error ?? "")
        precondition(analysisSong.lines.map(\.syllables) == [1, 4, 5])
        precondition(analysisSong.lines[0].rhymes.first?.relatedLines == [3])
        precondition(analysisSong.lines[1].rhymes.isEmpty && analysisSong.lines[2].rhymes.first?.relatedLines == [1])
        pipeline.analyze(song: analysisBinding, lines: Set(analysisSong.lines.map(\.id)))
        while pipeline.running { try await Task.sleep(for: .milliseconds(50)) }
        precondition(pipeline.error == nil, pipeline.error ?? "")
        precondition(analysisSong.lines.map(\.stress) == ["1", "1", "1"])
        precondition(analysisSong.lines[0].translated == original.translated && analysisSong.lines[0].approved)
        precondition(analysisSong.lines[0].review == original.review && analysisSong.lines[1].translated.isEmpty)
        precondition(analysisSong.jobs.isEmpty && analysisSong.direction.isEmpty)

        pipeline.start(song: Binding(get: { song }, set: { song = $0 }))
        while pipeline.running { try await Task.sleep(for: .milliseconds(50)) }
        precondition(song.jobs.first?.state == .completed, pipeline.error ?? pipeline.status)
        precondition(song.lines[0].translated == "Light")

        let workspace = VideoWorkspace(root: temporary.appending(path: "project"), probeFrame: 0, artwork: ArtworkConfiguration())
        defer { workspace.close() }
        try fm.createDirectory(at: workspace.src, withIntermediateDirectories: true)
        let entry = """
        import React from 'react';
        import {Composition, registerRoot} from 'remotion';
        import {Video} from './video';
        registerRoot(() => <Composition id="Main" component={Video} width={320} height={180} fps={30} durationInFrames={30}/>);
        """
        try entry.write(to: workspace.src.appending(path: "index.tsx"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(["audio": "", "lyric": song.lines[0].translated])
            .write(to: workspace.src.appending(path: "song.json"))
        let reply = try await pipeline.ask(setting, "Write the video composition and run check_video.", step: "Lyric video",
                                           tools: workspace.tools, workingDirectory: workspace.root,
                                           permissions: VideoToolPermissions(root: workspace.root.path))
        precondition(reply == "Rendered the translated lyric." && workspace.checks == 1)
        let probe = workspace.root.appending(path: "probe.png")
        let source = CGImageSourceCreateWithURL(probe as CFURL, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(image.width == 320 && image.height == 180)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let hasGoldText = stride(from: 0, to: pixels.count, by: 4).contains {
            pixels[$0] > 220 && pixels[$0 + 1] > 160 && pixels[$0 + 2] < 60
        }
        precondition(hasGoldText, "The rendered frame should contain its gold lyric text")
        try fm.removeItem(at: directory)
        do {
            _ = try setting.client()
            fatalError("An uninstalled registry client should fail to resolve.")
        } catch PipelineError.invalid { }
        print("ACP permission bypass, model discovery, standalone rhyme and rhythm analysis, translation, director frame rendering and missing-client checks passed")
    }
}
'''


def run_workflows(derived, packages):
    debug = derived / "Build/Products/Debug"
    app = debug / "LyricStudio.app/Contents"
    dylib = app / "MacOS/LyricStudio.debug.dylib"
    assert dylib.exists(), f"Build the Debug app in {derived} first"
    with tempfile.TemporaryDirectory(prefix="lyric-acp-") as folder:
        temp = Path(folder)
        source = temp / "checks.swift"
        source.write_text(HARNESS)
        checks = temp / "checks"
        subprocess.run([
            "swiftc", "-parse-as-library", "-target", "arm64-apple-macos26.0",
            "-module-cache-path", str(temp / "modules"), "-I", str(debug), "-F", str(debug),
            "-I", str(packages / "checkouts/MotionSwift/Sources/CSkia"),
            "-I", str(packages / "checkouts/yoga"), "-I", str(packages / "checkouts/yoga/yoga"),
            "-F", str(debug / "PackageFrameworks"), str(source), str(dylib),
            "-Xlinker", "-rpath", "-Xlinker", str(app / "MacOS"),
            "-Xlinker", "-rpath", "-Xlinker", str(app / "Frameworks"), "-o", str(checks)
        ], check=True)
        subprocess.run([str(checks), str(Path(__file__).resolve()), str(temp), sys.executable],
                       env={**os.environ, "CFFIXED_USER_HOME": str(temp), "PACKAGE_RESOURCE_BUNDLE_PATH": str(app / "Resources")}, timeout=120, check=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["--agent"]:
        run_fixture_agent()
    elif 2 <= len(sys.argv) <= 3:
        derived = Path(sys.argv[1]).resolve()
        run_workflows(derived, Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else derived / "SourcePackages")
    else:
        sys.exit(__doc__)
