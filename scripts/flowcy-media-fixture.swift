// Compiled by test-storyboard-images.py with the real storyboard queue and durable journal.
import Foundation
import ImageIO

enum FlowcyCapability { case image, video }
struct FlowcyModel { let id: String; let provider: String }
struct FlowcyError: LocalizedError {
    let status: Int?
    let errorDescription: String?
}
@MainActor final class FlowcyClient {
    static let shared = FlowcyClient()
    var account = "fixture-user"
    var videoModel = "veo-3.1"
    func accountID() async throws -> String { account }
    func selectedModel(_ capability: FlowcyCapability, id: String? = nil) async throws -> FlowcyModel {
        let model = id ?? (capability == .video ? videoModel : "fixture-art")
        return FlowcyModel(id: model, provider: model.hasPrefix("bytedance/") ? "gateway" : "google")
    }
    static nonisolated var origin: URL { URL(string: ProcessInfo.processInfo.environment["FLOWCY_FIXTURE_URL"]!)! }
    func data(path: String, body: Data? = nil, idempotencyKey: String? = nil, accountID: String) async throws -> Data {
        precondition(accountID == account)
        var request = URLRequest(url: URL(string: path, relativeTo: Self.origin)!)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        request.setValue("Bearer fixture-user", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as! HTTPURLResponse).statusCode
        guard (200..<300).contains(status) else { throw FlowcyError(status: status, errorDescription: String(decoding: data, as: UTF8.self)) }
        return data
    }
}

@MainActor func checkFlowcyRecovery(_ draft: VideoStoryboard) async throws {
    var config = ArtworkConfiguration()
    config.provider = .flowcy
    try config.save()
    var board = draft
    board.imageModel = StoryboardImageModel(provider: .flowcy, model: ArtworkModel(id: "board-art", name: "Board Art", chat: false))
    board.look = VideoLook(theme: .jpop, style: .anime)
    board.direction = "Use pale blue rim lighting."
    board.cast = [.init(name: "Rei", look: "Black bob and two silver hairpins")]
    board.shots = Array(board.shots.prefix(3))
    board.shots[1].cast = ["Rei"]
    board.shots[1].proposedMedium = .video
    board.shots[1].movement = "The singer walks into the spotlight."
    precondition(board.problems.isEmpty)
    let studio = Studio(board)
    let journal = studio.mediaJournal
    let blank = try journal.records()
    precondition(blank.isEmpty)
    studio.resumeMedia()
    await studio.drawTask?.value
    let reviewed = try journal.records()
    precondition(reviewed.isEmpty)
    studio.drawPictures()
    await studio.drawTask?.value
    let generated = studio.board
    precondition(generated.shots[0].frame != nil && generated.shots[2].frame != nil)
    precondition(generated.shots[1].clip == nil && studio.failures["1"] != nil)
    let requests = try journal.records()
    let imageRequest = requests.first { $0.kind == .image && $0.sheet }!
    precondition(generated.shots[1].frame != nil && generated.hasCurrentFrame(generated.shots[1]))
    let body = try JSONSerialization.jsonObject(with: imageRequest.body) as! [String: Any]
    precondition(body["model"] as? String == "board-art")
    let original = requests.first { $0.kind == .video }!
    precondition(requests.count == 3 && original.jobID == nil && original.scenes.count == 1)
    precondition(imageRequest.scenes.map(\.id) == ["0", "2"])
    // Construct a new studio from only the saved document. The response to the first POST
    // never arrived, although the test server already started the job.
    let saved = try JSONEncoder().encode(generated)
    let reopened = Studio(try JSONDecoder().decode(VideoStoryboard.self, from: saved))
    FlowcyClient.shared.account = "different-account"
    reopened.resumeMedia()
    await reopened.drawTask?.value
    precondition(reopened.failures["1"]?.contains("account") == true && reopened.board.shots[1].clip == nil)
    FlowcyClient.shared.account = "fixture-user"
    reopened.resumeMedia()
    await reopened.drawTask?.value
    precondition(reopened.clipProgress.suffix(3) == ["Generating clip · 35%", "Finalizing clip on Flowcy…", "Downloading clip…"])
    let accepted = try journal.records().first { $0.kind == .video }!
    precondition(accepted.id == original.id && accepted.body == original.body && accepted.jobID == "fixture-one")
    precondition(reopened.board.shots[1].clip != nil && reopened.board.shots[1].frame == generated.shots[1].frame, reopened.failures.description)
    precondition(reopened.board.shots[1].clipFrameTakeID == generated.shots[1].frameTakeID && reopened.board.hasCurrentClip(reopened.board.shots[1]))
    precondition(reopened.board.shots[1].clipKey == reopened.board.clipKey(reopened.board.shots[1]))
    precondition(reopened.board.shots[0].frame == generated.shots[0].frame && reopened.board.shots[2].frame == generated.shots[2].frame)
    let downloaded = try JSONEncoder().encode(reopened.board)
    // A saved job with a missing result must poll again without resubmitting. Exercise expiry.
    try FileManager.default.removeItem(at: journal.result(accepted))
    let expired = Studio(try JSONDecoder().decode(VideoStoryboard.self, from: saved))
    expired.resumeMedia()
    await expired.drawTask?.value
    precondition(expired.failures["1"]?.contains("expired") == true && expired.board.shots[0].frame != nil)
    let persistedFailure = try journal.records().first { $0.kind == .video }!.failure
    precondition(persistedFailure != nil)
    expired.resumeMedia()
    await expired.drawTask?.value
    precondition(expired.failures["1"] == persistedFailure)
    let local = try JSONDecoder().decode(VideoStoryboard.self, from: downloaded)
    let playback = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
    defer { try? FileManager.default.removeItem(at: playback) }
    try local.shots[1].clip!.write(to: playback)
    try await FlowcyMediaJournal.checkClip(playback, duration: 2)
    try journal.pruneSavedResults(in: local)
    let pruned = try journal.records()
    precondition(pruned.isEmpty)
    var legacy = local
    legacy.shots[0].frameIsFullResolution = nil
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FLOWCY_FIXTURE_DIR"]!)
    let artist = VideoArtist(legacy.artworkConfiguration, cache: folder.appending(path: "render-cache"))
    do {
        _ = try await artist.paint(legacy) { _, _ in }
        preconditionFailure("The fixture fails one production image on its first request.")
    } catch let error as ArtworkError {
        precondition(error.localizedDescription.contains("temporarily unavailable"))
    }
    let staged = try await artist.paint(legacy) { _, _ in }
    precondition(staged.placed.count == 2 && staged.placed["1"] == nil)
    for shot in legacy.imageShots {
        let placement = staged.placed[shot.id]!.first!
        let frame = staged.assets[placement.file]!
        let source = CGImageSourceCreateWithData(frame as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(placement.isCompleteFrame && image.width == 2560 && image.height == 1440)
        precondition(frame != shot.frame)
    }
    let cached = try await artist.paint(legacy) { _, _ in }
    precondition(cached.assets == staged.assets)
    for switchModel in [false, true] {
        var retryBoard = generated
        retryBoard.id = UUID()
        retryBoard.shots[1].movement += switchModel ? " [retry-switch]" : " [retry-same]"
        let initial = Studio(retryBoard)
        initial.redraw("1")
        await initial.drawTask?.value
        precondition(initial.failedClipIDs == ["1"])
        let failed = try initial.mediaJournal.records().first!
        precondition(failed.jobID == nil && failed.submissionFailed == true)
        let retry = switchModel ? Studio(initial.board) : initial
        if switchModel {
            FlowcyClient.shared.videoModel = "bytedance/seedance-2.5-flash"
            retry.resumeMedia()
            await retry.drawTask?.value
            let recovered = try retry.mediaJournal.records()
            precondition(recovered.count == 1 && recovered[0].id == failed.id && recovered[0].uploadedFrame == failed.uploadedFrame)
            var legacy = failed
            legacy.submissionFailed = false
            legacy.uploadedFrame = nil
            try retry.mediaJournal.save(legacy)
            retry.resumeMedia()
            await retry.drawTask?.value
            precondition(retry.failures["1"]?.contains("Regenerate") == true)
        }
        retry.regenerateFailedClips(only: "1")
        await retry.drawTask?.value
        let requests = try retry.mediaJournal.records()
        precondition(requests.count == 2 && requests[0].id != failed.id && requests[0].jobID == requests[0].id.uuidString,
                     "Regenerate Clip must start a new job on the first click")
        precondition(retry.failedClipIDs.isEmpty && retry.board.hasCurrentClip(retry.board.shots[1]))
        precondition(retry.board.shots[1].frameTakeID == generated.shots[1].frameTakeID)
    }
    print("PASS: failed submissions regenerate with fresh uploads on the same model and after switching models and reopening")
    print("PASS: mixed storyboard sheet, clip recovery, independent 2560×1440 render stills, legacy crop replacement, retry and cache reuse")
}
