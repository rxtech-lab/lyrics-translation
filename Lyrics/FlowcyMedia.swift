import AVFoundation
import Foundation

enum FlowcyVideoOptions {
    static func usesGoogleOptions(modelID: String, provider: String) -> Bool {
        provider == "google" || (provider == "gateway" && modelID.hasPrefix("google/veo-"))
    }

    /// The app requests 720p clips, from a first frame when the scene has a picture. Neither limits the duration further.
    static func duration(modelID: String, provider: String, sceneLength: Double, aspectRatio: String = "16:9") throws -> Int {
        guard ["16:9", "9:16"].contains(aspectRatio) else {
            throw ArtworkError("Use a landscape or portrait frame, or switch this scene to Image.")
        }
        let durations: [Int]
        switch modelID.lowercased() {
        case _ where !usesGoogleOptions(modelID: modelID, provider: provider): durations = Array(3...15)
        case "gemini-omni-1.2-flash": durations = Array(3...15)
        case "gemini-omni-1.1-flash": durations = Array(3...10)
        case let id where id.contains("veo-2"): durations = [5, 6, 8]
        default: durations = [4, 6, 8]
        }
        guard sceneLength.isFinite, sceneLength > 0, let length = durations.first(where: { Double($0) >= sceneLength }) else {
            throw ArtworkError("This model covers up to \(durations.last!) seconds. Split this scene or switch it to Image.")
        }
        return length
    }
}

/// The exact bytes and key are written before every paid submission. Each board has a journal
/// independent of document autosave. A finished result stays here until a reopened document has it.
struct FlowcyMediaRequest: Codable, Sendable {
    enum Kind: String, Codable { case image, video }
    struct Scene: Codable, Sendable {
        let id: String
        let revision: String
    }
    var id = UUID()
    let boardID: UUID
    let account: String
    let kind: Kind
    let scenes: [Scene]
    let body: Data
    let sheet: Bool
    let minimumDuration: Double?
    var jobID: String?
    var pollPath: String?
    var failure: String?
    var savedScenes: Set<String>?
    var created = Date()
    /// The picture a clip starts from, and its footage in the storyboard.
    var frame: Data?
    var frameTakeID: UUID?
    /// Where Flowcy stored the uploaded picture. It deletes the picture after reading it once.
    var uploadedFrame: String?
    var submissionFailed: Bool?

    // Older journals alternated this flag on repeated 502s. Either value records a failed attempt.
    var hasUnconfirmedSubmission: Bool { jobID == nil && submissionFailed != nil }

    /// The submitted options. Replays send the same upload, so Flowcy recognizes the original request.
    func submission() throws -> Data {
        guard let uploadedFrame else { return body }
        guard var options = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return body }
        options["first_frame"] = ["mime_type": "image/jpeg", "object_key": uploadedFrame]
        return try JSONSerialization.data(withJSONObject: options, options: .sortedKeys)
    }

    static func image(board: VideoStoryboard, shots: [VideoStoryboard.Shot], model: String, account: String, sheet: Bool) throws -> Self {
        let prompts = shots.map(board.framePrompt)
        let prompt = sheet ? VideoArtist.sheetPrompt(prompts) : prompts[0]
        return try image(boardID: board.id, scenes: shots.map { .init(id: $0.id, revision: board.mediaRevision($0, .image)) },
                         prompt: prompt, model: model, account: account, sheet: sheet)
    }

    static func image(boardID: UUID, scenes: [Scene], prompt: String, model: String, account: String, sheet: Bool) throws -> Self {
        let body = try JSONSerialization.data(withJSONObject: ["model": model, "prompt": prompt, "aspect_ratio": "16:9", "format": "png", "n": 1], options: .sortedKeys)
        return Self(boardID: boardID, account: account, kind: .image, scenes: scenes, body: body, sheet: sheet, minimumDuration: nil)
    }

    /// `startsFromFrame` animates the shot's storyboard picture instead of inventing one from the text.
    static func video(board: VideoStoryboard, shot: VideoStoryboard.Shot, model: String, provider: String, account: String, startsFromFrame: Bool = false) throws -> Self {
        let length = shot.end - shot.start
        let duration = try FlowcyVideoOptions.duration(modelID: model, provider: provider, sceneLength: length)
        let frame = startsFromFrame ? try shot.frame.map(ArtworkPNG.firstFrame) : nil
        let prompt = board.clipGenerationPrompt(shot) + (frame == nil ? "" : "\nBegin exactly with the provided image. Keep its characters, setting, light, colours and visual style.")
        var options: [String: Any] = ["model": model, "prompt": prompt, "aspect_ratio": "16:9",
            "resolution": "720p", "duration_seconds": duration, "number_of_videos": 1]
        if FlowcyVideoOptions.usesGoogleOptions(modelID: model, provider: provider) {
            options["person_generation"] = frame == nil && model.lowercased().contains("veo-3") ? "allow_all" : "allow_adult"
        }
        let body = try JSONSerialization.data(withJSONObject: options, options: .sortedKeys)
        return Self(boardID: board.id, account: account, kind: .video, scenes: [.init(id: shot.id, revision: board.mediaRevision(shot, .video))],
                    body: body, sheet: false, minimumDuration: length, frame: frame, frameTakeID: frame == nil ? nil : shot.frameTakeID)
    }
}

struct FlowcyMediaJournal: Sendable {
    let directory: URL
    let download: @Sendable (URL) async throws -> (URL, URLResponse)
    let upload: @Sendable (URLRequest, Data) async throws -> URLResponse

    init(boardID: UUID, root: URL = URL.applicationSupportDirectory.appending(path: "LyricStudio/MediaRequests"),
         download: @escaping @Sendable (URL) async throws -> (URL, URLResponse) = { try await URLSession.shared.download(from: $0) },
         upload: @escaping @Sendable (URLRequest, Data) async throws -> URLResponse = { try await URLSession.shared.upload(for: $0, from: $1).1 }) {
        self.download = download
        self.upload = upload
        directory = root.appending(path: boardID.uuidString, directoryHint: .isDirectory)
    }

    func records() throws -> [FlowcyMediaRequest] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try JSONDecoder().decode(FlowcyMediaRequest.self, from: Data(contentsOf: $0)) }
            .sorted { $0.created > $1.created }
    }

    func save(_ item: FlowcyMediaRequest) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(item).write(to: directory.appending(path: item.id.uuidString + ".json"), options: .atomic)
    }

    func result(_ item: FlowcyMediaRequest) -> URL {
        directory.appending(path: item.id.uuidString + (item.kind == .video ? ".mp4" : ".image"))
    }

    func discard(_ item: FlowcyMediaRequest) throws {
        try FileManager.default.removeItem(at: directory.appending(path: item.id.uuidString + ".json"))
        if FileManager.default.fileExists(atPath: result(item).path) { try FileManager.default.removeItem(at: result(item)) }
    }

    /// Called only with a document decoded from disk. Remove older requests for these same
    /// targets before the newest, so interrupted cleanup cannot revive an obsolete job.
    func pruneSavedResults(in saved: VideoStoryboard) throws {
        let records = try records()
        let dates = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.created) })
        for var item in records.reversed() {
            var settled = item.savedScenes ?? []
            for target in item.scenes {
                guard let shot = saved.shots.first(where: { $0.id == target.id }) else { continue }
                if saved.isSettled(item.id, shotID: target.id) { settled.insert(target.id); continue }
                let assetID = item.kind == .video ? shot.clipRequestID : shot.frameRequestID
                let hasAsset = item.kind == .video ? shot.clip != nil : shot.frame != nil
                guard hasAsset, let assetID, let savedAt = dates[assetID], savedAt >= item.created else { continue }
                settled.insert(target.id)
            }
            if settled.count == item.scenes.count {
                try discard(item)
            } else if !settled.isEmpty, settled != item.savedScenes {
                // A batch can be saved or replaced one scene at a time. Keep the remaining
                // slots recoverable while making it impossible to restore an obsolete slot.
                item.savedScenes = settled
                try save(item)
            }
        }
    }

    struct Upload: Decodable { let upload_url: URL; let object_key: String; let headers: [String: String] }

    /// Sends a picture straight to storage. Only the request for the address carries the account's token.
    @MainActor private func store(_ picture: Data, account: String, client: FlowcyClient) async throws -> String {
        let options = try JSONSerialization.data(withJSONObject: ["filename": "first-frame.jpg", "content_type": "image/jpeg", "size_bytes": picture.count])
        let response = try await client.data(path: "/api/v1/uploads", body: options, accountID: account)
        let target = try JSONDecoder().decode(Upload.self, from: response)
        guard target.upload_url.scheme == "https" else { throw ArtworkError("Flowcy returned an invalid upload address. Resume this request.") }
        var request = URLRequest(url: target.upload_url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 300
        for (name, value) in target.headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let reply = try await upload(request, picture) as? HTTPURLResponse, (200..<300).contains(reply.statusCode) else {
            throw ArtworkError("The storyboard picture could not be uploaded. Resume this request.")
        }
        return target.object_key
    }

    struct Accepted: Decodable { let job_id: String; let poll_url: String }
    struct Status: Decodable {
        struct Failure: Decodable { let message: String? }
        let id: String
        let status: String
        let progress_percent: Int?
        let result_url: URL?
        let result_urls: [URL]?
        let error: Failure?
    }
    struct ImageResponse: Decodable {
        struct Picture: Decodable { let b64_json: Data }
        let images: [Picture]
    }

    @MainActor func run(_ original: FlowcyMediaRequest, client: FlowcyClient = .shared, onPercent: (Int) -> Void = { _ in }, progress: (String) -> Void) async throws -> [Data] {
        var item = original
        let file = result(item)
        guard try await client.accountID() == item.account else {
            throw ArtworkError("Reconnect the Flowcy account that started this request in Settings.")
        }
        do {
            if !FileManager.default.fileExists(atPath: file.path) {
                try Task.checkCancellation()
                if item.kind == .image {
                    progress("Drawing image…")
                    let response = try await client.data(path: "/api/v1/ai/images", body: item.body, idempotencyKey: item.id.uuidString, accountID: item.account)
                    guard let data = try JSONDecoder().decode(ImageResponse.self, from: response).images.first?.b64_json else {
                        throw ArtworkError("Flowcy returned no image. Generate the image again.")
                    }
                    try data.write(to: file, options: .atomic)
                } else {
                    if item.jobID == nil {
                        if let frame = item.frame, item.uploadedFrame == nil {
                            // Some older journals discarded the upload key after a second 502.
                            guard !item.hasUnconfirmedSubmission else {
                                throw ArtworkError("The original frame upload is unavailable. Regenerate this clip.")
                            }
                            progress("Uploading picture…")
                            item.uploadedFrame = try await store(frame, account: item.account, client: client)
                            try save(item)
                        }
                        progress("Submitting clip…")
                        let response: Data
                        do {
                            response = try await client.data(path: "/api/v1/ai/videos", body: item.submission(), idempotencyKey: item.id.uuidString, accountID: item.account)
                        } catch let failure as FlowcyError where failure.status == 502 {
                            // Automatic recovery needs the exact submitted bytes to look up a possibly accepted job.
                            item.submissionFailed = true
                            try save(item)
                            throw failure
                        }
                        let job = try JSONDecoder().decode(Accepted.self, from: response)
                        guard job.job_id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
                              job.poll_url == "/api/v1/jobs/" + job.job_id else { throw ArtworkError("Flowcy returned an invalid job address. Resume this request.") }
                        item.jobID = job.job_id
                        item.pollPath = job.poll_url
                        item.submissionFailed = nil
                        item.frame = nil
                        try save(item)
                    }
                    guard let path = item.pollPath, let jobID = item.jobID, path == "/api/v1/jobs/" + jobID else {
                        throw ArtworkError("The saved job address is invalid.")
                    }
                    while true {
                        try Task.checkCancellation()
                        let response = try await client.data(path: path, accountID: item.account)
                        let job = try JSONDecoder().decode(Status.self, from: response)
                        guard job.id == jobID else { throw ArtworkError("Flowcy returned a different clip job. Resume this request.") }
                        switch job.status {
                        case "submitting", "running", "queued", "pending":
                            if let percent = job.progress_percent { onPercent(percent) }
                            // Flowcy reserves 90% for saving an already-generated video.
                            if job.status == "running", let percent = job.progress_percent, percent >= 90 {
                                progress("Finalizing clip on Flowcy…")
                            } else if let percent = job.progress_percent {
                                progress("Generating clip · \(percent)%")
                            } else {
                                progress("Generating clip…")
                            }
                            try await Task.sleep(for: .seconds(3))
                        case "succeeded":
                            guard let url = job.result_url ?? job.result_urls?.first, url.scheme == "https" else { throw ArtworkError("The download is unavailable. Resume to refresh the link.") }
                            progress("Downloading clip…")
                            // Presigned storage URLs never receive the user's bearer token.
                            let (temp, reply) = try await download(url)
                            guard let http = reply as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                                throw ArtworkError("The download failed. Resume to refresh the link.")
                            }
                            // AVFoundation selects its MPEG-4 reader using the filename extension.
                            let staging = directory.appending(path: UUID().uuidString + ".mp4")
                            try FileManager.default.copyItem(at: temp, to: staging)
                            defer { try? FileManager.default.removeItem(at: staging) }
                            do { try await Self.checkClip(staging, duration: item.minimumDuration ?? 0) }
                            catch {
                                item.failure = "The downloaded video is unreadable or too short. \(error.localizedDescription) Generate this scene again."
                                try save(item)
                                throw ArtworkError(item.failure!)
                            }
                            try FileManager.default.moveItem(at: staging, to: file)
                        case "failed", "cancelled", "canceled":
                            let reason = (job.error?.message ?? "Flowcy could not complete the clip.") + " Generate this scene again."
                            item.failure = reason
                            try save(item)
                            throw ArtworkError(reason)
                        default: throw ArtworkError("Flowcy reported an unknown clip status. Resume later.")
                        }
                        if job.status == "succeeded" { break }
                    }
                }
            }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            if item.kind == .video { return [data] }
            let count = item.scenes.count, sheet = item.sheet
            do {
                return try await Task.detached {
                    if sheet { return try ArtworkPNG.storyboardFrames(from: data, count: count) }
                    return [try ArtworkPNG.fullResolutionJPEG(data)]
                }.value
            } catch {
                item.failure = "Flowcy returned an unreadable image. Generate this scene again."
                try save(item)
                throw ArtworkError(item.failure!)
            }
        } catch let failure as FlowcyError {
            // A processing image can be replayed with the same key. A failed original or an
            // expired object requires a fresh, explicitly requested generation.
            if failure.status == 410 || failure.status == 400 ||
                (failure.status == 409 && !failure.localizedDescription.localizedCaseInsensitiveContains("still processing")) {
                item.failure = failure.localizedDescription
                try save(item)
            }
            throw failure
        }
    }

    /// Production requests live in the render cache. Reuse their idempotency key after interruption,
    /// even if another video window reaches the same shot before its first response arrives.
    @MainActor func productionRequests(board: VideoStoryboard, shots: [VideoStoryboard.Shot], model: String,
                                       account: String) throws -> [String: FlowcyMediaRequest] {
        let existing = try records().filter { $0.failure == nil && $0.account == account && !$0.sheet && $0.kind == .image && $0.scenes.count == 1 }
        let byShot = Dictionary(grouping: existing, by: { $0.scenes[0].id })
        var requests: [String: FlowcyMediaRequest] = [:]
        for shot in shots {
            let request = try FlowcyMediaRequest.image(board: board, shots: [shot], model: model, account: account, sheet: false)
            if let prior = byShot[shot.id]?.first(where: { $0.body == request.body }) {
                requests[shot.id] = prior
            } else {
                try save(request)
                requests[shot.id] = request
            }
        }
        return requests
    }

    static func checkClip(_ file: URL, duration: Double) async throws {
        let asset = AVURLAsset(url: file)
        guard try await asset.load(.isPlayable), !(try await asset.loadTracks(withMediaType: .video)).isEmpty,
              try await asset.load(.duration).seconds + 0.001 >= duration else {
            throw ArtworkError("The downloaded clip cannot play for the whole scene. Generate this scene again.")
        }
        // Decode a frame as well as its container. Truncated or unsupported files can have a valid header.
        _ = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
    }
}
