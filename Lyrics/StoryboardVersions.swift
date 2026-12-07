import Foundation

extension VideoStoryboard {
    /// One generated picture or clip. It stays with the storyboard after another take replaces it, so it can be compared and reused.
    struct Take: Codable, Identifiable, Hashable {
        /// What the user wants to happen to the footage in the next version.
        enum Mark: String, Codable { case regenerate, refine }

        var id = UUID()
        var shotID: String
        var created = Date()
        var medium: StoryboardMedium
        var data: Data
        /// The picture description or movement it was generated from.
        var prompt: String
        var requestID: UUID?
        var provider: String?
        /// The model the job ran with, as the menu beside Generate named it, including a local model's revision.
        var model: String?
        var isFullResolution: Bool?
        /// The picture a clip starts from.
        var sourceTake: UUID?
        /// The clip whose mouth this clip re-synced to the vocals.
        var lipSyncedFrom: UUID?
        var mark: Mark?
        var note = ""
    }

    // MARK: Footage

    func takes(for shotID: String) -> [Take] { (footage ?? []).filter { $0.shotID == shotID }.sorted { $0.created > $1.created } }

    func take(_ id: UUID?) -> Take? { id.flatMap { id in footage?.first { $0.id == id } } }

    /// The footage a shot shows now.
    func currentTake(of shot: Shot) -> Take? {
        shot.medium == .video || look.style.usesArtwork ? take(shot.takeID(shot.medium)) : nil
    }

    /// Shots whose current footage the user marked, in story order.
    var markedShots: [(shot: Shot, take: Take)] {
        shots.compactMap { shot in
            guard let take = currentTake(of: shot), take.mark != nil else { return nil }
            return (shot, take)
        }
    }

    /// Gives media saved by earlier builds a place in the footage, so its first replacement cannot lose it.
    mutating func adoptFootage() {
        let known = Set((footage ?? []).map(\.id))
        for index in shots.indices {
            for medium in StoryboardMedium.allCases {
                let shot = shots[index]
                guard let data = medium == .video ? shot.clip : shot.frame else { continue }
                if let id = shot.takeID(medium), known.contains(id) { continue }
                let requestID = medium == .video ? shot.clipRequestID : shot.frameRequestID
                let take = Take(shotID: shot.id, created: versionDate ?? created, medium: medium, data: data,
                                prompt: medium == .video ? clipPrompt(shot) : shot.picture, requestID: requestID,
                                provider: medium == .video ? nil : shot.frameProvider,
                                isFullResolution: medium == .video ? nil : shot.frameIsFullResolution,
                                sourceTake: medium == .video ? shot.clipFrameTakeID : nil)
                footage = (footage ?? []) + [take]
                if medium == .image, let previous = shot.frameTakeID, shot.clipFrameTakeID == previous { shots[index].clipFrameTakeID = take.id }
                shots[index].setTakeID(take.id, medium)
                if let requestID { settle(requestID, shotID: shot.id) }
            }
        }
    }

    /// Adds new footage and shows it in its shot. Whatever the shot showed before stays in the footage.
    mutating func receive(_ data: Data, medium: StoryboardMedium, at index: Int, requestID: UUID? = nil,
                          provider: String? = nil, model: String? = nil, isFullResolution: Bool? = nil, sourceTake: UUID? = nil) {
        adoptFootage()
        let shot = shots[index]
        let take = Take(shotID: shot.id, medium: medium, data: data, prompt: medium == .video ? clipPrompt(shot) : shot.picture,
                        requestID: requestID, provider: provider, model: model, isFullResolution: isFullResolution, sourceTake: sourceTake)
        footage = (footage ?? []) + [take]
        if let requestID { settle(requestID, shotID: shot.id) }
        show(take, at: index)
    }

    /// Shows a lip-synced copy of the clip a shot shows. It starts from the same picture, so it stays current for the shot.
    mutating func receiveLipSync(_ data: Data, at index: Int, from source: Take, model: LipSyncModel = .museTalk15) {
        receive(data, medium: .video, at: index, provider: model.title + " lip sync", sourceTake: source.sourceTake)
        guard let id = shots[index].clipTakeID, let taken = footage?.firstIndex(where: { $0.id == id }) else { return }
        footage?[taken].lipSyncedFrom = source.id
        footage?[taken].prompt = source.prompt
    }

    /// Makes the still in a shot sing. The mouths were painted on the picture the shot shows.
    mutating func receiveMouthSync(_ sync: MouthSync, at index: Int) {
        guard shots[index].frameTakeID == sync.frameTakeID else { return }
        shots[index].mouthSync = sync
        shots[index].lipSyncSingers = sync.singers
    }

    /// Puts saved footage back in its shot together with the prompt that made it. A clip also brings back the picture
    /// it starts from. A picture chosen for a video scene becomes the start of its next clip.
    mutating func use(_ id: UUID, at index: Int) {
        adoptFootage()
        guard let take = take(id), take.shotID == shots[index].id else { return }
        annotate(id, mark: nil, note: "")
        shots[index].refinedTake = nil
        guard take.medium == .video else {
            shots[index].picture = take.prompt
            show(take, at: index)
            return
        }
        if shots[index].medium != .video { shots[index].userMedium = .video }
        shots[index].movement = take.prompt
        let source = self.take(take.sourceTake)
        if let source {
            shots[index].picture = source.prompt
            show(source, at: index)
        }
        show(take, at: index)
        if source == nil { shots[index].clipFrameTakeID = nil }
    }

    private mutating func show(_ take: Take, at index: Int) {
        if take.medium == .video {
            shots[index].clip = take.data
            shots[index].clipKey = clipKey(shots[index])
            shots[index].clipRequestID = take.requestID
            shots[index].clipFrameTakeID = take.sourceTake
        } else {
            shots[index].frame = take.data
            shots[index].frameProvider = take.provider
            shots[index].frameKey = frameKey(shots[index])
            shots[index].frameRequestID = take.requestID
            shots[index].frameIsFullResolution = take.isFullResolution
            // Mouths are painted on one picture. Another picture would show them in the wrong place.
            if shots[index].mouthSync?.frameTakeID != take.id { shots[index].mouthSync = nil }
        }
        shots[index].setTakeID(take.id, take.medium)
    }

    mutating func annotate(_ id: UUID, mark: Take.Mark?, note: String) {
        guard let index = footage?.firstIndex(where: { $0.id == id }) else { return }
        footage?[index].mark = mark
        footage?[index].note = mark == .refine ? note.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    /// Earlier versions hold their own reference to the footage, so deleting a take never changes them.
    mutating func deleteTake(_ id: UUID) {
        guard !shots.contains(where: { $0.clipTakeID == id || $0.frameTakeID == id }) else { return }
        footage?.removeAll { $0.id == id }
    }

    /// Remembers that a request already delivered its media for a shot. Without this, a finished request
    /// in the journal would put back footage the user threw away.
    mutating func settle(_ requestID: UUID, shotID: String) {
        settledRequests = (settledRequests ?? []).union([Self.settledKey(requestID, shotID)])
    }
    func isSettled(_ requestID: UUID, shotID: String) -> Bool {
        settledRequests?.contains(Self.settledKey(requestID, shotID)) == true
    }
    private static func settledKey(_ requestID: UUID, _ shotID: String) -> String { "\(requestID.uuidString)/\(shotID)" }

    // MARK: Versions

    /// Boards start at version 1, which has no id. Videos made before versions existed point to it the same way.
    var version: Int { versionNumber ?? 1 }
    var pastVersions: [VideoStoryboard] { history ?? [] }
    var nextVersion: Int { (pastVersions.map(\.version) + [version]).max()! + 1 }

    /// The plan a video was made from.
    func snapshot(_ versionID: UUID?) -> VideoStoryboard? {
        versionID == self.versionID ? self : pastVersions.first { $0.versionID == versionID }
    }

    /// Freezes the plan as it is and continues in a new version of the same storyboard.
    mutating func startVersion(_ note: String) {
        adoptFootage()
        let number = nextVersion
        var past = self
        past.history = nil
        past.footage = nil
        past.settledRequests = nil
        history = [past] + pastVersions
        versionNumber = number
        versionID = UUID()
        versionDate = Date()
        versionNote = note
    }

    /// Continues from an earlier version. The version it replaces stays in the history.
    mutating func restore(_ past: VideoStoryboard) {
        startVersion("Restored from version \(past.version)")
        replacePlan(with: past)
        // An annotation that led to a later version does not apply to the plan being restored.
        for shot in shots { if let take = currentTake(of: shot) { annotate(take.id, mark: nil, note: "") } }
    }

    /// Takes over a plan. The footage, the history and the version belong to this storyboard and stay.
    mutating func replacePlan(with plan: VideoStoryboard) {
        let current = self
        self = plan
        id = current.id
        created = current.created
        history = current.history
        footage = current.footage
        settledRequests = current.settledRequests
        versionNumber = current.versionNumber
        versionID = current.versionID
        versionDate = current.versionDate
        versionNote = current.versionNote
        adoptFootage()
    }

    /// Starts a version in which marked footage is thrown away and every other shot keeps its own. Returns the shots to generate.
    mutating func applyMarks() -> Set<String> {
        let marked = markedShots
        guard !marked.isEmpty else { return [] }
        let refined = marked.filter { $0.take.mark == .refine }.count, regenerated = marked.count - refined
        startVersion([regenerated == 0 ? nil : "Regenerated \(regenerated) \(regenerated == 1 ? "shot" : "shots")",
                      refined == 0 ? nil : "\(regenerated == 0 ? "Refined" : "refined") \(refined) \(refined == 1 ? "shot" : "shots")"]
            .compactMap { $0 }.joined(separator: ", "))
        for (shot, take) in marked {
            guard let index = shots.firstIndex(where: { $0.id == shot.id }) else { continue }
            shots[index].clearMedia(take.medium)
            shots[index].refinedTake = nil
            guard take.mark == .refine else { continue }
            if take.medium == .video { shots[index].movement = "\(clipPrompt(shot))\n\(take.note)" }
            else {
                shots[index].picture += "\n\(take.note)"
                shots[index].refinedTake = take.id
            }
        }
        return Set(marked.map(\.shot.id))
    }

    /// Image providers that accept a reference redraw a refined frame from the take it refines.
    func refinementRequest(_ shot: Shot) -> (prompt: String, reference: Data)? {
        guard let take = take(shot.refinedTake), take.medium == .image else { return nil }
        return ("""
        \(framePrompt(shot))
        The attached reference image is the previous take of this exact frame. Keep its composition, characters, light and colour. Change only this: \(take.note)
        """, take.data)
    }

    /// Whether lettering designed over one version still fits the other: the same words, cuts, lyric areas and look.
    func hasSameStaging(as other: VideoStoryboard) -> Bool {
        track == other.track && look == other.look && palette == other.palette && shots.count == other.shots.count &&
            zip(shots, other.shots).allSatisfy { $0.id == $1.id && $0.start == $1.start && $0.end == $1.end && $0.lyrics == $1.lyrics }
    }
}

extension VideoStoryboard.Shot {
    func takeID(_ medium: StoryboardMedium) -> UUID? { medium == .video ? clipTakeID : frameTakeID }
    mutating func setTakeID(_ id: UUID?, _ medium: StoryboardMedium) {
        if medium == .video { clipTakeID = id } else { frameTakeID = id }
    }
    mutating func clearMedia(_ medium: StoryboardMedium) {
        if medium == .video {
            clip = nil; clipKey = nil; clipRequestID = nil; clipFrameTakeID = nil
        } else {
            frame = nil; frameKey = nil; frameRequestID = nil; frameProvider = nil; frameIsFullResolution = nil; mouthSync = nil
        }
        setTakeID(nil, medium)
    }
}
