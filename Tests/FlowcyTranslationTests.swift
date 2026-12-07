import Foundation
import RxAuthSwift
import SwiftUI
import XCTest
@testable import LyricStudio

/// Exercises real URLSession byte streams without accessing RxAuth Keychain or a subscribed account.
private final class FlowcyFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let bearer = request.value(forHTTPHeaderField: "Authorization")
        precondition(bearer == "Bearer fixture" || bearer == "Bearer second-account")
        var status = 200
        var headers = ["Content-Type": "application/json"]
        var body: String
        switch url.path {
        case "/api/oauth/userinfo":
            body = bearer == "Bearer fixture" ? #"{"sub":"account-a","name":"Test Singer","email":"a@example.test"}"# : #"{"sub":"account-b"}"#
        case "/api/v1/models":
            precondition(request.httpMethod == "GET")
            body = """
            {"models":[{"id":"text","provider":"gateway","displayName":"Text","capability":"work"},
                       {"id":"image","provider":"google","displayName":"Art","capability":"image"},
                       {"id":"video","provider":"google","displayName":"Clips","capability":"video"},
                       {"id":"bytedance/seedance-2.5-flash","provider":"gateway","displayName":"Seedance 2.5 Flash","capability":"video"}]}
            """
        case "/api/v1/ai/videos":
            let key = request.value(forHTTPHeaderField: "Idempotency-Key")!
            body = #"{"job_id":"\#(key)","poll_url":"/api/v1/jobs/\#(key)"}"#
        case let path where path.hasPrefix("/api/v1/jobs/"):
            body = #"{"id":"\#(url.lastPathComponent)","status":"failed","error":{"message":"Video generation failed."}}"#
        case "/api/v1/agent/chat":
            precondition(request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "Accept") == "application/x-ndjson")
            var bytes = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
            }
            let json = try! JSONSerialization.jsonObject(with: bytes) as! [String: Any]
            precondition(json["modelId"] as? String == "text" && json["label"] as? String == "work")
            precondition((json["tools"] as? [Any])?.isEmpty == true)
            let messages = json["messages"] as! [[String: String]]
            precondition(messages.count == 1 && messages[0]["role"] == "user")
            let prompt = messages[0]["content"]!
            let pipelineTurn = prompt.hasPrefix("You are a lyric adaptation specialist.")
            precondition(pipelineTurn || prompt.hasPrefix("Keep the rhyme\n\n"))
            body = #"{"type":"text","text":"Hello "}"# + "\n"
            headers["Content-Type"] = "application/x-ndjson"
            if pipelineTurn {
                if bearer == "Bearer fixture", prompt.contains("Find every rhyme between line 2 ") {
                    // An accepted text turn whose connection closed before settlement/finish.
                    break
                }
                let text: String
                if prompt.contains("Plan the original song’s") || prompt.contains("Plan the original song's") {
                    text = #"{"groups":[],"conflicts":[]}"#
                } else if prompt.contains("Find every rhyme between line 2 ") {
                    text = #"{"syllables":2,"stress":"01","rhymes":[{"words":"Merci / mer","sound":"ɛʁ","relatedLines":[3]}]}"#
                } else if prompt.contains("Find every rhyme between line") {
                    text = #"{"syllables":1,"stress":"1","rhymes":[]}"#
                } else if prompt.contains("Independently verify this candidate") {
                    text = #"{"passes":true,"corrections":"Meter and sounds checked","checks":[]}"#
                } else {
                    text = prompt.contains("Current line 2:") ? "Thank you" : "Hi there"
                }
                let delta = try! JSONEncoder().encode(["type":"text", "text":text])
                body = String(decoding: delta, as: UTF8.self) + "\n" + #"{"type":"finish"}"# + "\n"
            } else {
                switch prompt.components(separatedBy: "\n").last {
                case "success": body += #"{"type":"text","text":"world"}"# + "\n" + #"{"type":"finish"}"# + "\n"
                case "truncated": break
                case "error": body += #"{"type":"error"}"# + "\n"
                case "malformed": body += "{\n"
                case "allowance": status = 429; body = #"{"error":"Allowance exhausted"}"#
                case "rate": status = 429; headers["Retry-After"] = "12"; body = #"{"error":"Rate limited"}"#
                case "expired": status = 401; body = #"{"error":"Invalid or expired token"}"#
                case "down": status = 503; body = #"{"error":"Catalog unavailable"}"#
                default: preconditionFailure("Unexpected prompt")
                }
            }
        default: preconditionFailure("Unexpected route \(url.path)")
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(body.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

final class FlowcyTranslationTests: XCTestCase {
    @MainActor func testMediaFailureLogForProxyAndApplicationErrors() throws {
        let url = URL(string: "https://example.test/api/v1/ai/videos?signature=private")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer private", forHTTPHeaderField: "Authorization")
        request.setValue("clip-123", forHTTPHeaderField: "Idempotency-Key")
        request.httpBody = Data(#"{"model":"bytedance/seedance-2.5-flash","duration_seconds":4,"prompt":"private","first_frame":{"object_key":"private"}}"#.utf8)
        for (type, body, code) in [("text/html", "<html>private</html>", "-"),
                                   ("application/json", #"{"code":"media_unavailable","error":"private"}"#, "media_unavailable")] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 502, httpVersion: nil, headerFields: [
                "Content-Type": type, "CF-Ray": "abc-HKG", "X-Request-ID": "trace-123"
            ]))
            let log = FlowcyClient.failureLog(request: request, response: response, data: Data(body.utf8))
            XCTAssertEqual(log, "POST /api/v1/ai/videos host=example.test status=502 request_key=clip-123 model=bytedance/seedance-2.5-flash duration_s=4 first_frame=true type=\(type) code=\(code) request_id=trace-123 cf_ray=abc-HKG")
        }
    }

    @MainActor func testRegeneratingFailedClipsAfterReopeningStoryboard() async throws {
        let storage = InMemoryTokenStorage()
        try storage.saveAccessToken("fixture")
        try storage.saveExpiresAt(.distantFuture)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FlowcyFixture.self]
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("video", forKey: FlowcyCapability.video.key)
        let client = FlowcyClient(session: URLSession(configuration: config), storage: storage, defaults: defaults)

        var board = VideoStoryboard(track: "Original", look: VideoLook(style: .typography))
        board.title = "Concert"
        board.concept = "A curtain rises"
        board.palette = ["#000000", "#777777", "#FFFFFF"]
        for (index, id) in ["first", "second", "finished", "unrequested"].enumerated() {
            let start = Double(index * 4)
            board.shots.append(.init(id: id, start: start, end: start + 4, title: id, action: "Pan", picture: "Stage", userMedium: .video))
        }
        let savedClip = Data([1, 2, 3])
        board.receive(savedClip, medium: .video, at: 2, requestID: UUID())
        let journal = FlowcyMediaJournal(boardID: board.id)
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        for shot in board.shots.prefix(2) {
            var record = try FlowcyMediaRequest.video(board: board, shot: shot, model: "video", provider: "google", account: "account-a")
            record.failure = "Video generation failed."
            try journal.save(record)
        }
        var song = Song()
        song.storyboards = [board]
        let studio = StoryboardStudio(board: board, song: .constant(song), title: board.title, lines: [], duration: 16, flowcy: client)
        studio.resumeMedia()
        await studio.waitForMedia()
        XCTAssertEqual(studio.failedClipIDs, ["first", "second"])
        XCTAssertEqual(try journal.records().count, 2)

        defaults.set("different-setting", forKey: FlowcyCapability.video.key)
        XCTAssertEqual(studio.retryVideoModelID, "video")
        let alternate = "bytedance/seedance-2.5-flash"
        studio.regenerateFailedClips(only: "first", video: .flowcy(alternate))
        studio.regenerateFailedClips(only: "first", video: .flowcy("video")) // A second click during submission.
        await studio.waitForMedia()
        let firstRetry = try XCTUnwrap(journal.records().first)
        XCTAssertEqual(firstRetry.scenes.first?.id, "first")
        XCTAssertEqual(firstRetry.jobID, firstRetry.id.uuidString)
        func submittedModel(_ request: FlowcyMediaRequest) throws -> String? {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            return body["model"] as? String
        }
        XCTAssertEqual(try submittedModel(firstRetry), alternate)
        XCTAssertEqual(FlowcyClient(storage: storage, defaults: defaults).retryVideoModelID(), alternate)
        XCTAssertEqual(defaults.string(forKey: FlowcyCapability.video.key), "different-setting")
        XCTAssertNotNil(firstRetry.failure)
        XCTAssertEqual(try journal.records().count, 3)

        studio.regenerateFailedClips(video: .flowcy(studio.retryVideoModelID))
        await studio.waitForMedia()
        let records = try journal.records()
        XCTAssertEqual(records.count, 5)
        XCTAssertEqual(try records.prefix(2).map(submittedModel), [alternate, alternate])
        XCTAssertEqual(Set(records.prefix(2).compactMap { $0.scenes.first?.id }), ["first", "second"])
        XCTAssertEqual(Set(records.compactMap(\.jobID)).count, 3)
        XCTAssertEqual(studio.failedClipIDs, ["first", "second"])
        XCTAssertEqual(studio.board.shots[2].clip, savedClip)
        XCTAssertNil(studio.board.shots[3].clip)
    }

    @MainActor func testTextOnlyFlowcyContractAndRecovery() async throws {
        #if DEBUG
        XCTAssertEqual(FlowcyClient.server.absoluteString, "http://localhost:3000")
        #else
        XCTAssertEqual(FlowcyClient.server.absoluteString, "https://www.flowcy.dev")
        #endif
        let storage = InMemoryTokenStorage()
        try storage.saveAccessToken("fixture")
        try storage.saveExpiresAt(.distantFuture)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FlowcyFixture.self]
        let client = FlowcyClient(session: URLSession(configuration: config), storage: storage)
        try await client.refreshCatalog()
        precondition(client.accountName == "Test Singer (a@example.test)")
        for (capability, ids): (FlowcyCapability, [String]) in [(.translation, ["text"]), (.image, ["image"]), (.video, ["video", "bytedance/seedance-2.5-flash"])] {
            precondition(client.models(for: capability).map(\.id) == ids)
        }
        let seedance = try await client.selectedModel(.video, id: "bytedance/seedance-2.5-flash")
        XCTAssertEqual(seedance.name, "Seedance 2.5 Flash")
        let board = VideoStoryboard(track: "Original", look: VideoLook(style: .typography))
        let shot = VideoStoryboard.Shot(id: "verse", start: 0, end: 9.5, action: "Pan across the stage.")
        let request = try FlowcyMediaRequest.video(board: board, shot: shot, model: seedance.id, provider: seedance.provider, account: "account-a")
        let options = try XCTUnwrap(JSONSerialization.jsonObject(with: request.submission()) as? [String: Any])
        XCTAssertEqual(options["model"] as? String, seedance.id)
        XCTAssertEqual(options["duration_seconds"] as? Int, 10)
        XCTAssertNil(options["person_generation"])
        do {
            _ = try await client.selectedModel(.translation, id: "removed")
            preconditionFailure("Accepted a removed model")
        } catch let error as FlowcyError { precondition(error.message.contains("removed") && error.message.contains("translation")) }
        var deltas = ""
        let result = try await client.chat(modelID: "text", instructions: "Keep the rhyme", prompt: "success") { deltas += $0 }
        precondition(result == "Hello world" && deltas == result)
        for (prompt, reason) in [("truncated", "finish"), ("error", "finish"), ("malformed", "finish"),
                                 ("allowance", "allowance"), ("rate", "12 seconds"), ("expired", "Sign in"), ("down", "service")] {
            do {
                _ = try await client.chat(modelID: "text", instructions: "Keep the rhyme", prompt: prompt) { _ in }
                preconditionFailure("Accepted \(prompt)")
            } catch let error as FlowcyError {
                precondition(error.message.localizedCaseInsensitiveContains(reason), error.message)
            }
        }
        try storage.saveAccessToken("second-account")
        do {
            _ = try await client.data(path: "/api/v1/jobs/original", accountID: "account-a")
            preconditionFailure("Replayed another account's request")
        } catch let error as FlowcyError { precondition(error.message.contains("account that started")) }
    }

    @MainActor func testTranslateSelectedLinesAndRecoverInterruptedStream() async throws {
        try await checkSelectedTranslation(interrupt: true)
    }

    @MainActor func testTranslateSelectedLinesWithFixedRhymePartner() async throws {
        try await checkSelectedTranslation(interrupt: false)
    }

    @MainActor private func checkSelectedTranslation(interrupt: Bool) async throws {
        let storage = InMemoryTokenStorage()
        try storage.saveAccessToken(interrupt ? "fixture" : "second-account")
        try storage.saveExpiresAt(.distantFuture)
        let suite = "test.flowcy.translation." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("text", forKey: FlowcyCapability.translation.key)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FlowcyFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = FlowcyClient(session: session, storage: storage, defaults: defaults)
        var song = Song()
        song.lines = [LyricLine(original: "Bonjour"), LyricLine(original: "Merci"),
                      LyricLine(original: "La mer", translated: "The sea", syllables: 9, stress: "existing", approved: true)]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let untouched = try encoder.encode(song.lines[2])
        let binding = Binding(get: { song }, set: { song = $0 })
        let pipeline = Pipeline(flowcy: client)
        pipeline.start(song: binding, lines: Set(song.lines.prefix(2).map(\.id)), instruction: "Use simple words", useFlowcy: true)
        try await wait(for: pipeline)
        if interrupt {
            XCTAssertEqual(song.lines.map(\.translated), ["Hi there", "", "The sea"])
            XCTAssertEqual(try encoder.encode(song.lines[2]), untouched)
            let paused = try XCTUnwrap(song.jobs.first)
            XCTAssertEqual(paused.state, .failed)
            XCTAssertEqual(paused.pendingIDs, [song.lines[1].id])
            XCTAssertTrue(pipeline.canRetryTranslation)
            try storage.saveAccessToken("second-account")
            pipeline.resume(paused, song: binding)
            try await wait(for: pipeline)
        }
        XCTAssertNil(pipeline.error)
        XCTAssertEqual(client.accountName, "account-b")
        XCTAssertEqual(song.lines.map(\.translated), ["Hi there", "Thank you", "The sea"])
        XCTAssertEqual(song.lines.map(\.syllables), [1, 2, 9])
        XCTAssertTrue(song.lines.prefix(2).allSatisfy { $0.review.contains("Meter and sounds checked") })
        XCTAssertEqual(song.lines[1].rhymes, [Rhyme(words: "Merci / mer", sound: "ɛʁ", relatedLines: [3])])
        XCTAssertEqual(try encoder.encode(song.lines[2]), untouched)
        XCTAssertEqual(song.jobs.count, 1)
        XCTAssertEqual(song.jobs[0].state, .completed)
        XCTAssertTrue(song.jobs[0].pendingIDs.isEmpty)
    }

    @MainActor private func wait(for pipeline: Pipeline) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while pipeline.running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(pipeline.running, "Translation did not finish")
    }
}
