import CryptoKit
import Foundation

/// A storyboard can pin a provider and model. Endpoint addresses and credentials come from this Mac.
struct StoryboardImageModel: Codable, Hashable, Sendable {
    var provider: ArtworkConfiguration.Provider
    var model: ArtworkModel?
    /// The installed model, when the provider is on this Mac.
    var localModel: LocalModelRef?

    /// This Mac's configuration with the provider and model replaced. Endpoint addresses and credentials stay local.
    var configuration: ArtworkConfiguration {
        var config = ArtworkConfiguration.load()
        config.provider = provider
        config.model = model
        config.localModel = localModel
        return config
    }

    /// Identifies the model in cache keys and footage records, including a local model's revision.
    var identity: String {
        [provider.rawValue, model?.id ?? "", localModel?.id ?? ""].joined(separator: "|")
    }
}

struct StoryboardImageGeneration: Codable, Equatable, Sendable {
    static let workerRange = 1...4
    let parallelWorkers: Int
    let shotsPerImage: Int

    init(parallelWorkers: Int = 4, shotsPerImage: Int = 4) {
        self.parallelWorkers = min(Self.workerRange.upperBound, max(Self.workerRange.lowerBound, parallelWorkers))
        self.shotsPerImage = shotsPerImage == 4 ? 4 : 1
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(parallelWorkers: try fields.decode(Int.self, forKey: .parallelWorkers),
                  shotsPerImage: try fields.decode(Int.self, forKey: .shotsPerImage))
    }
}

enum StoryboardPlanningMode: String, Codable, CaseIterable {
    case imagesOnly, suggestVideo

    var label: String { self == .imagesOnly ? "Images only" : "Let AI suggest video" }
}

enum StoryboardMedium: String, Codable, CaseIterable {
    case image, video

    var label: String { self == .image ? "Image" : "Video" }
}

private extension KeyedDecodingContainer {
    func decode(_ type: StoryboardPlanningMode.Type, forKey key: Key) throws -> StoryboardPlanningMode {
        try decodeIfPresent(type, forKey: key) ?? .imagesOnly
    }

    /// Plans saved before sheet generation used four workers and one picture per shot.
    func decode(_ type: StoryboardImageGeneration.Type, forKey key: Key) throws -> StoryboardImageGeneration {
        try decodeIfPresent(type, forKey: key) ?? StoryboardImageGeneration(shotsPerImage: 1)
    }
}

/// The plan for a music video: the story, its cast and every shot, with pictures the user reviews before rendering.
struct VideoStoryboard: Codable, Identifiable, Sendable {
    struct Layer: Codable, Hashable {
        var role: String
        var prompt: String
        var motion = "breathe"
        var x = 0.5
        var y = 0.5
        var height = 0.85
    }
    struct Shot: Codable, Identifiable, Hashable {
        var id: String
        var start: Double
        var end = 0.0
        var title = ""
        /// What happens, for the user.
        var action = ""
        /// What the finished frame shows, for the image model.
        var picture = ""
        var proposedMedium: StoryboardMedium?
        var userMedium: StoryboardMedium?
        var medium: StoryboardMedium { userMedium ?? proposedMedium ?? .image }
        var mediumLocked: Bool { userMedium != nil }
        var movementPrompt: String?
        var movement: String {
            get { movementPrompt ?? "" }
            set { movementPrompt = newValue }
        }
        var clip: Data?
        var clipKey: String?
        var clipRequestID: UUID?
        var cast: [String] = []
        var appearances: [String: [String]]?
        var setting: String?
        var camera = "push-in"
        var transition = "cut"
        var effects: [String] = []
        var energy = 0.5
        var lyrics = "bottom"
        var layers: [Layer] = []
        var frame: Data?
        /// Identifies the plan the frame was drawn from, so only changed shots are redrawn.
        var frameKey: String?
        /// True only for a provider's individual image stored at its original dimensions.
        var frameIsFullResolution: Bool?
        var frameProvider: String?
        var frameRequestID: UUID?
        /// The raw footage shown as `clip` and `frame`.
        var clipTakeID: UUID?
        /// The picture the clip starts from; nil for a clip made from text alone.
        var clipFrameTakeID: UUID?
        var frameTakeID: UUID?
        /// The take a refined frame is redrawn from.
        var refinedTake: UUID?
        /// Lyric speakers whose lines move the mouth in lip sync, "" for lines without a speaker. Nil follows the cast.
        var lipSyncSingers: [String]?
        /// Mouth shapes painted on the still frame, so the picture sings.
        var mouthSync: MouthSync?
        /// Which face in the still sings each lyric speaker's lines.
        var singingFaces: SingingFaces?
        /// Links on the first frame of the original clip.
        var clipSingingFaces: SingingFaces?
    }

    /// The faces of a still's singers, chosen in lip sync. They belong to one picture; another picture forgets them.
    struct SingingFaces: Codable, Hashable {
        var frameTakeID: UUID
        /// Lyric speaker to the face that sings their lines; `LipSyncSingers.unnamed` for lines without a speaker,
        /// or for the whole vocal when the words are not timed.
        var faces: [String: FaceBox]
    }

    /// A face's box in a picture's top-left pixels.
    struct FaceBox: Codable, Hashable {
        var x: Double, y: Double, width: Double, height: Double
        init(_ rect: CGRect) { x = rect.minX; y = rect.minY; width = rect.width; height = rect.height }
        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    /// A singing still: copies of the frame with the mouth closed, half open and open, and which one shows when.
    struct MouthSync: Codable, Hashable {
        /// The picture the mouths were painted on. Another picture makes them outdated.
        var frameTakeID: UUID
        /// JPEG copies of the frame, from closed to wide open.
        var mouths: [Data]
        /// Frames per second of `track`.
        var fps: Double
        /// Song time of the first frame of `track`.
        var start: Double
        /// One base-36 digit per frame: the index of the mouth that shows. Before and after it the mouth is closed.
        /// With several singing faces each copy is one mix of their mouths, the first with every mouth closed.
        var track: String
        var singers: [String]

        /// The mouth that shows at song time `time`.
        func mouth(at time: Double) -> Int {
            let frame = Int(((time - start) * fps).rounded(.down))
            guard frame >= 0, frame < track.count else { return 0 }
            let digit = Int(String(track[track.index(track.startIndex, offsetBy: frame)]), radix: 36) ?? 0
            return min(max(0, digit), mouths.count - 1)
        }
    }
    struct Character: Codable, Hashable, Identifiable {
        var name: String
        var look: String
        var portrait: Data?
        var portraitKey: String?
        var detailSheet: Data?
        var detailSheetKey: String?
        var turnaroundInstructions: String?
        var detailInstructions: String?
        /// Set when the character came from a character file. Its sheets are reused as drawn,
        /// so the character looks the same across songs, until its description or the art style changes.
        var imported: ImportedSheets?
        var appearances: [CharacterAppearance]?
        var id: String { name }

        /// The most recent drawing can guide a new turnaround even when its outfit is outdated.
        var importedReference: Data? { imported == nil ? nil : portrait ?? detailSheet }
    }

    struct ImportedSheets: Codable, Hashable {
        /// The description the sheets were drawn from.
        var look: String
        /// `VideoStyle` raw value the sheets were drawn in.
        var style: String
        /// After a revision each new sheet must match its own generation key.
        var adapted: Bool?
    }

    struct SceneDesign: Codable, Hashable, Identifiable {
        var name: String
        var look: String
        var reference: Data?
        var referenceKey: String?
        var referenceInstructions: String?
        var id: String { name }
    }

    var id = UUID()
    var created = Date()
    /// Which lyrics the video shows; matches LyricVideoScript.track.
    var track: String
    var look: VideoLook
    var direction = ""
    var planningMode = StoryboardPlanningMode.imagesOnly
    var imageGeneration = StoryboardImageGeneration()
    var imageModel: StoryboardImageModel?
    var title = ""
    var concept = ""
    var palette: [String] = []
    var cast: [Character] = []
    var sceneDesigns: [SceneDesign]?
    var designsConfirmed: Bool?
    var shots: [Shot] = []

    var needsDesignReview: Bool { designsConfirmed != true && shots.isEmpty }
    /// Every picture and clip generated for this storyboard, shared by all its versions.
    var footage: [Take]?
    /// Requests whose media already arrived, per shot.
    var settledRequests: Set<String>?
    /// Earlier versions, newest first.
    var history: [VideoStoryboard]?
    var versionNumber: Int?
    var versionID: UUID?
    var versionDate: Date?
    /// What changed from the version before.
    var versionNote: String?

    var imageShots: [Shot] { shots.filter { $0.medium == .image } }
    var clipCount: Int { shots.count - imageShots.count }
    var layerCount: Int { imageShots.reduce(0) { $0 + $1.layers.count } }
    var thumbnail: Data? { shots.lazy.compactMap(\.frame).first }

    var artworkConfiguration: ArtworkConfiguration { imageModel?.configuration ?? ArtworkConfiguration.load() }

    var flowcyImageModelID: String? {
        imageModel?.provider == .flowcy ? imageModel?.model?.id : nil
    }

    // MARK: Agent edits

    /// Fields an agent may send; anything missing keeps its current value.
    struct Edit: Decodable {
        struct Layer: Decodable {
            var role: String
            var prompt: String
            var motion: String?
            var x: Double?, y: Double?, height: Double?
        }
        struct Shot: Decodable {
            var id: String
            var start: Double?
            var title: String?, action: String?, picture: String?
            var medium: StoryboardMedium?, movement: String?
            var cast: [String]?
            var appearances: [String: [String]]?
            var setting: String?
            var camera: String?, transition: String?
            var effects: [String]?
            var energy: Double?
            var lyrics: String?
            var layers: [Layer]?
        }
        struct Appearance: Codable { var name: String; var age: String?; var look: String }
        struct Character: Decodable { var name: String; var look: String; var appearances: [Appearance]? }
        var title: String?, concept: String?
        var palette: [String]?
        var cast: [Character]?
        var shots: [Shot]?
        var remove: [String]?
    }

    struct DesignProposal: Decodable {
        var title: String
        var concept: String
        var palette: [String]
        var cast: [Edit.Character]
        var scenes: [Edit.Character]
    }

    mutating func reviseDesigns(_ proposal: DesignProposal) throws {
        guard needsDesignReview else { throw PipelineError.invalid("The storyboard is already in shot planning.") }
        guard !proposal.scenes.isEmpty,
              !proposal.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !proposal.concept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (3...6).contains(proposal.palette.count),
              proposal.palette.allSatisfy({ $0.wholeMatch(of: /#[0-9a-fA-F]{6}/) != nil }) else {
            throw PipelineError.invalid("Include a title, concept, 3–6 hex colours and at least one scene design.")
        }
        for group in [proposal.cast, proposal.scenes] {
            let names = group.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard Set(names).count == names.count, !names.contains(""),
                  group.allSatisfy({ !$0.look.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw PipelineError.invalid("Give each design a distinct name and a visual description.")
            }
        }
        let imported = cast.filter { $0.imported != nil }
        for item in proposal.cast {
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let person = imported.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
               item.look.trimmingCharacters(in: .whitespacesAndNewlines) != person.look {
                throw PipelineError.invalid("Keep \(person.name)’s current look in propose_designs. To adapt existing designs to the lyrics, use adapt_designs_to_lyrics during design review.")
            }
        }
        var revised = proposal.cast.map { item in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let person = imported.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return person }
            let previous = cast.first { $0.name == name }
            if let previous, previous.look == item.look { return previous }
            return Character(name: name, look: item.look, appearances: previous?.appearances)
        }
        revised += imported.filter { person in !revised.contains { $0.name == person.name } }
        var draft = self
        draft.cast = revised
        for person in proposal.cast {
            let name = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            for appearance in person.appearances ?? [] {
                try draft.applyCharacterDesign(.init(action: .saveAppearance, name: name, appearance: appearance.name,
                                                     age: appearance.age, look: appearance.look))
            }
        }
        title = proposal.title
        concept = proposal.concept
        palette = proposal.palette
        cast = draft.cast
        sceneDesigns = proposal.scenes.map { item in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return sceneDesigns?.first { $0.name == name && $0.look == item.look } ?? SceneDesign(name: name, look: item.look)
        }
        designsConfirmed = false
    }

    enum DesignKind: String, Decodable, Hashable { case character, scene }

    /// Renames or redescribes one character or scene design. Shots that use it follow the new name,
    /// and their pictures become outdated because the description is part of every prompt that uses it.
    mutating func reviseDesign(_ kind: DesignKind, named old: String, name: String, look: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let look = look.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !look.isEmpty else { throw PipelineError.invalid("Give the design a name and a visual description.") }
        let others = kind == .character ? cast.map(\.name) : (sceneDesigns ?? []).map(\.name)
        guard !others.contains(where: { $0 != old && $0.lowercased() == name.lowercased() }) else {
            throw PipelineError.invalid("Another \(kind == .character ? "character" : "scene") is already called “\(name)”.")
        }
        switch kind {
        case .character:
            guard let index = cast.firstIndex(where: { $0.name == old }) else { throw PipelineError.invalid("“\(old)” is no longer in the cast.") }
            cast[index].name = name
            if cast[index].imported != nil, cast[index].look != look {
                cast[index].imported?.adapted = true
                cast[index].turnaroundInstructions = nil
                cast[index].detailInstructions = nil
            }
            cast[index].look = look
            if name != old {
                for shot in shots.indices {
                    shots[shot].cast = shots[shot].cast.map { $0 == old ? name : $0 }
                    if let selection = shots[shot].appearances?.removeValue(forKey: old) {
                        shots[shot].appearances?[name] = selection
                    }
                }
            }
        case .scene:
            guard let index = sceneDesigns?.firstIndex(where: { $0.name == old }) else { throw PipelineError.invalid("“\(old)” is no longer a scene design.") }
            sceneDesigns?[index].name = name
            sceneDesigns?[index].look = look
            if name != old {
                for shot in shots.indices where shots[shot].setting == old { shots[shot].setting = name }
            }
        }
    }

    struct CharacterDesignEdit: Decodable {
        enum Action: String, Decodable, CaseIterable {
            case updateDefault, saveAppearance, removeAppearance, assignAppearances
        }
        var action: Action
        var name: String
        var appearance: String?
        var age: String?
        var look: String?
        var shotID: String?
        var appearances: [String]?
    }

    private func assign(_ labels: [String], to name: String, in shot: inout Shot) throws {
        guard let person = cast.first(where: { $0.name == name }), shot.cast.contains(name) else {
            throw PipelineError.invalid("Choose a character in this shot’s cast.")
        }
        let allowed = Set((person.appearances ?? []).map(\.name) + [CharacterAppearance.defaultName])
        guard Set(labels).isSubset(of: allowed), Set(labels).count == labels.count else {
            throw PipelineError.invalid("Choose each appearance once, using its saved name.")
        }
        var selected = shot.appearances ?? [:]
        selected[name] = labels.isEmpty || labels == [CharacterAppearance.defaultName] ? nil : labels
        shot.appearances = selected.isEmpty ? nil : selected
    }

    mutating func applyCharacterDesign(_ edit: CharacterDesignEdit) throws {
        guard let index = cast.firstIndex(where: { $0.name == edit.name }) else {
            throw PipelineError.invalid("Read the cast and choose an existing character.")
        }
        let previous = self
        let cleanLook = edit.look?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch edit.action {
        case .updateDefault:
            try reviseDesign(.character, named: edit.name, name: edit.name, look: cleanLook)
        case .assignAppearances:
            guard let position = shots.firstIndex(where: { $0.id == edit.shotID }), let labels = edit.appearances else {
                throw PipelineError.invalid("Provide a shot ID and its complete list of appearances for this character.")
            }
            var shot = shots[position]
            try assign(labels, to: edit.name, in: &shot)
            shots[position] = shot
        case .saveAppearance, .removeAppearance:
            let label = edit.appearance?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !label.isEmpty, label.caseInsensitiveCompare(CharacterAppearance.defaultName) != .orderedSame else {
                throw PipelineError.invalid("Give the appearance a distinct name. Default is reserved for the main design.")
            }
            var variants = cast[index].appearances ?? []
            let existing = variants.firstIndex { $0.name.caseInsensitiveCompare(label) == .orderedSame }
            if edit.action == .removeAppearance {
                guard let existing else { throw PipelineError.invalid("The appearance no longer exists.") }
                let removed = variants.remove(at: existing)
                for position in shots.indices {
                    guard let labels = shots[position].appearances?[edit.name], labels.contains(removed.name) else { continue }
                    var shot = shots[position]
                    try assign(labels.filter { $0 != removed.name }, to: edit.name, in: &shot)
                    shots[position] = shot
                }
            } else {
                guard !cleanLook.isEmpty else { throw PipelineError.invalid("Describe this appearance’s look.") }
                if let existing {
                    variants[existing].look = cleanLook
                    if let age = edit.age { variants[existing].age = age.trimmingCharacters(in: .whitespacesAndNewlines) }
                } else {
                    variants.append(.init(name: label, age: edit.age?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", look: cleanLook))
                }
            }
            cast[index].appearances = variants.isEmpty ? nil : variants
        }
        for position in shots.indices where shots[position].refinedTake != nil &&
            previous.people(previous.shots[position]) != people(shots[position]) {
            shots[position].refinedTake = nil
        }
    }

    /// Shots whose pictures depend on a design.
    func shots(using kind: DesignKind, named name: String) -> [Shot] {
        shots.filter { kind == .character ? $0.cast.contains(name) : $0.setting == name }
    }

    static let maxLayers = 90
    /// Effects that tint or frame the picture without moving.
    static let grades = ["wash", "vignette", "letterbox", "film"]

    /// Applies an edit, derives shot ends from the next start, and rejects plans the motion kit cannot stage.
    func applying(_ edit: Edit, replacingShots: Bool, duration: Double) throws -> VideoStoryboard {
        var next = self
        if designsConfirmed == true, shots.isEmpty,
           edit.palette.map({ $0 != palette }) == true || edit.concept.map({ $0 != concept }) == true || edit.title.map({ $0 != title }) == true {
            throw PipelineError.invalid("Keep the confirmed title, concept and palette from read_storyboard when planning the first shots.")
        }
        if let value = edit.title { next.title = value }
        if let value = edit.concept { next.concept = value }
        if let value = edit.palette { next.palette = value }
        if let value = edit.cast {
            if designsConfirmed == true,
               (value.count != cast.count || !zip(value, cast).allSatisfy({ $0.name == $1.name && $0.look == $1.look })) {
                throw PipelineError.invalid("Use the confirmed cast from read_storyboard. Omit cast to keep it.")
            }
            next.cast = value.map { item in
                var character = cast.first { $0.name == item.name } ?? Character(name: item.name, look: item.look)
                character.look = item.look
                return character
            }
        }
        if replacingShots { next.shots = [] }
        if let removed = edit.remove { next.shots.removeAll { removed.contains($0.id) } }
        for item in edit.shots ?? [] {
            let known = shots.first { $0.id == item.id }
            guard known != nil || item.start != nil else { throw PipelineError.invalid("Shot \(item.id) is new, so it needs a start time.") }
            // An existing ID carries both prompts, manual choices and attached media across full rewrites.
            var shot = next.shots.first { $0.id == item.id } ?? known ?? Shot(id: item.id, start: item.start ?? 0)
            // Images-only planning defaults new scenes to stills. A later plan edit keeps
            // any existing scene the user asked the director to switch to video.
            if let proposal = item.medium {
                shot.proposedMedium = planningMode == .imagesOnly ? (known?.proposedMedium ?? .image) : proposal
            }
            let preserveImageStaging = shot.mediumLocked && shot.medium == .image && item.medium == .video
            if let prompt = item.movement, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                shot.movement = prompt
            }

            if let value = item.start { shot.start = value }
            if let value = item.title { shot.title = value }
            if let value = item.action { shot.action = value }
            if let value = item.picture, !preserveImageStaging || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if value != shot.picture { shot.refinedTake = nil }
                shot.picture = value
            }
            if let value = item.cast {
                shot.cast = value
                shot.appearances = shot.appearances?.filter { value.contains($0.key) }
            }
            if let selections = item.appearances {
                for (name, labels) in selections { try next.assign(labels, to: name, in: &shot) }
            }
            if shot.refinedTake != nil, let known, people(known) != next.people(shot) { shot.refinedTake = nil }
            if let value = item.setting { shot.setting = value }
            if let value = item.camera, !preserveImageStaging { shot.camera = value }
            if let value = item.transition { shot.transition = value }
            if let value = item.effects, !preserveImageStaging { shot.effects = value }
            if let value = item.energy { shot.energy = min(1, max(0, value)) }
            if let value = item.lyrics { shot.lyrics = value }
            if let value = item.layers, !preserveImageStaging {
                shot.layers = value.map { layer in
                    Layer(role: layer.role, prompt: layer.prompt, motion: layer.motion ?? (layer.role == "subject" ? "breathe" : "still"),
                          x: min(1.2, max(-0.2, layer.x ?? 0.5)), y: min(1.2, max(-0.2, layer.y ?? 0.5)), height: min(1.6, max(0.08, layer.height ?? 0.85)))
                }
            }
            if let index = next.shots.firstIndex(where: { $0.id == item.id }) { next.shots[index] = shot } else { next.shots.append(shot) }
        }
        next.shots.sort { $0.start < $1.start }
        if !next.shots.isEmpty { next.shots[0].start = 0 }
        for index in next.shots.indices {
            next.shots[index].end = index + 1 < next.shots.count ? next.shots[index + 1].start : duration
        }
        // A manual medium change can expose unfinished staging. Allow independent timing or
        // prompt edits while the remaining validation messages are visible on the saved board.
        let existingProblems = shots.isEmpty ? Set<String>() : Set(problems)
        let problems = next.problems.filter { !existingProblems.contains($0) }
        guard problems.isEmpty else {
            let list = problems.prefix(12).map { "- \($0)" }.joined(separator: "\n")
            throw PipelineError.invalid("The storyboard was not saved. Fix these and send it again:\n\(list)\(problems.count > 12 ? "\n…and \(problems.count - 12) more." : "")")
        }
        return next
    }

    var problems: [String] {
        var result: [String] = []
        guard !shots.isEmpty else { return ["Add at least one shot."] }
        if title.isEmpty || concept.isEmpty { result.append("Give the video a title and a concept.") }
        if palette.count < 3 || palette.contains(where: { $0.wholeMatch(of: /#[0-9a-fA-F]{6}/) == nil }) { result.append("palette needs 3–6 colours written as #RRGGBB.") }
        func check(_ value: String, _ allowed: [String], _ field: String, _ shot: String) {
            if !allowed.contains(value) { result.append("\(shot): \(field) \"\(value)\" is not one of \(allowed.joined(separator: ", ")).") }
        }
        let names = Set(cast.map(\.name))
        var prompts: [String: String] = [:]
        for (index, shot) in shots.enumerated() {
            let length = shot.end - shot.start
            if !length.isFinite || length < 1.5 { result.append("\(shot.id): lasts \(String(format: "%.1f", length)) s; every shot needs at least 1.5 s and must start before the song ends.") }
            if length > 18 { result.append("\(shot.id): lasts \(String(format: "%.0f", length)) s; split anything over 18 s into new shots with new pictures.") }
            if shot.title.isEmpty || shot.action.isEmpty { result.append("\(shot.id): needs a title and an action.") }
            check(shot.transition, VideoKit.transitions, "transition", shot.id)
            check(shot.lyrics, VideoKit.lyricAreas, "lyrics", shot.id)
            for effect in shot.effects { check(effect, VideoKit.effects, "effect", shot.id) }
            if shot.effects.count > 4 { result.append("\(shot.id): use at most 4 effects.") }
            for name in shot.cast where !names.contains(name) { result.append("\(shot.id): \"\(name)\" is not in the cast.") }
            if designsConfirmed == true, sceneDesigns?.contains(where: { $0.name == shot.setting }) != true {
                result.append("\(shot.id): choose a setting by its confirmed scene design name.")
            }
            if shot.medium == .video {
                if shot.picture.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append("\(shot.id): describe the still frame for this scene.") }
                continue
            }
            check(shot.camera, VideoKit.cameras, "camera", shot.id)
            if index > 0, shots[index - 1].medium == .image, shots[index - 1].camera == shot.camera { result.append("\(shot.id): repeats the previous shot's camera move (\(shot.camera)).") }
            for layer in shot.layers {
                check(layer.role, ["background", "midground", "subject", "foreground"], "layer role", shot.id)
                check(layer.motion, VideoKit.motions, "layer motion", shot.id)
                if layer.prompt.count < 12 { result.append("\(shot.id): describe the \(layer.role) layer.") }
                let key = layer.prompt.lowercased().filter { $0.isLetter || $0.isNumber }
                if let other = prompts[key] { result.append("\(shot.id): its \(layer.role) repeats a layer from \(other). Every layer needs its own picture.") }
                prompts[key] = shot.id
            }
            if shot.layers.count > 4 { result.append("\(shot.id): use at most 4 layers.") }
            guard look.style.usesArtwork else { continue }
            if shot.picture.count < 20 { result.append("\(shot.id): picture must describe the finished frame.") }
            if shot.layers.filter({ $0.role == "background" }).count != 1 { result.append("\(shot.id): needs exactly one background layer.") }
            if !shot.effects.contains(where: { !Self.grades.contains($0) }) { result.append("\(shot.id): needs at least one moving effect (\(Self.grades.joined(separator: ", ")) only grade the picture).") }
            let cutouts = shot.layers.filter { $0.role != "background" }
            if !cutouts.isEmpty, cutouts.allSatisfy({ $0.motion == "still" }) { result.append("\(shot.id): every cutout is still; give at least one a motion.") }
        }
        if Set(shots.map(\.id)).count != shots.count { result.append("Shot ids must be unique.") }
        if look.style.usesArtwork {
            if imageShots.filter({ $0.layers.count > 1 }).count * 10 < imageShots.count * 8 {
                result.append("At least four in five shots need a subject, midground or foreground layer in front of the background.")
            }
            if imageShots.filter({ $0.layers.count > 2 }).count * 2 < imageShots.count {
                result.append("At least half of the shots need three or more layers, so planes slide past each other.")
            }
        }
        if layerCount > Self.maxLayers { result.append("\(layerCount) layers in total; the limit is \(Self.maxLayers).") }
        return result
    }

    /// The 1-based number the app shows for a shot, which the user and director both use to refer to it.
    func sceneNumber(of id: String) -> Int? { shots.firstIndex { $0.id == id }.map { $0 + 1 } }

    /// Compact form for the agent.
    var report: String {
        struct Out: Encodable {
            struct Shot: Encodable { var id: String, scene: Int, medium: StoryboardMedium, mediumLocked: Bool, movement: String, start: Double, end: Double, title: String, action: String, picture: String, cast: [String], appearances: [String: [String]]?, setting: String?, camera: String, transition: String, effects: [String], energy: Double, lyrics: String, layers: [Layer] }
            struct Person: Encodable {
                var name: String, look: String, revision: String, importedLook: String?, appearances: [Edit.Appearance]?
            }
            var title: String, concept: String, palette: [String], cast: [Person], scenes: [[String: String]]?, shots: [Shot]
        }
        let castDescriptions = cast.map { person in
            Out.Person(name: person.name, look: person.look, revision: Self.hash(person.look), importedLook: person.imported?.look,
                       appearances: person.appearances?.map { .init(name: $0.name, age: $0.age, look: $0.look) })
        }
        let out = Out(title: title, concept: concept, palette: palette, cast: castDescriptions, scenes: sceneDesigns?.map {
            ["name": $0.name, "look": $0.look, "revision": Self.hash($0.look)]
        }, shots: shots.enumerated().map { number, shot in
            .init(id: shot.id, scene: number + 1, medium: shot.medium, mediumLocked: shot.mediumLocked, movement: shot.movement, start: shot.start, end: shot.end, title: shot.title, action: shot.action,
                  picture: shot.picture, cast: shot.cast, appearances: shot.appearances, setting: shot.setting, camera: shot.camera,
                  transition: shot.transition, effects: shot.effects, energy: shot.energy, lyrics: shot.lyrics, layers: shot.layers)
        })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(out)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return "Look: \(look.label) · \(planningMode.label) · \(needsDesignReview ? "Awaiting design confirmation" : "Shot planning")\n\(json)"
    }

    // MARK: Pictures

    private func people(_ shot: Shot) -> String {
        shot.cast.compactMap { name -> String? in
            guard let person = cast.first(where: { $0.name == name }) else { return nil }
            let base = "\(person.name): \(person.look)"
            guard let labels = shot.appearances?[name], !labels.isEmpty else { return base }
            let looks = labels.compactMap { label -> String? in
                if label == CharacterAppearance.defaultName { return "Default: \(person.look)" }
                return person.appearances?.first { $0.name == label }.map { "\($0.name): \($0.description)" }
            }
            let staging = looks.count > 1 ? "Show these \(looks.count) versions of the same person together." : "Show this version."
            return "\(base) (identity reference). \(staging) Use the age and styling specified for each appearance:\n" + looks.joined(separator: "\n")
        }.joined(separator: "\n")
    }
    /// Shared by every picture so the video reads as one production.
    private var treatment: String {
        let notes = direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let treatment = "\(look.style.medium)\nColour palette: \(palette.joined(separator: ", ")).\(look.theme == .auto ? "" : " \(look.theme.label) music video production design.")"
        return notes.isEmpty ? treatment : "\(treatment)\nDirector's notes (within the selected visual style): \(notes)"
    }
    private static let noText = "No text, letters, lyrics, captions, logos, watermarks, borders or interface elements."

    func portraitPrompt(_ character: Character, details: Bool = false) -> String {
        let instructions = details ? character.detailInstructions : character.turnaroundInstructions
        let identity = character.imported.flatMap { source in
            source.look == character.look ? nil : "Imported design: \(source.look)\nPreserve the character’s identity. Use the current model-sheet description below for all changes.\n"
        } ?? ""
        let layout = details
            ? "Expression and detail sheet. Show consistent close-ups of the same face neutral, smiling, sad, surprised and singing. Show the eyes, hair construction from behind, hands, outfit layers, seams, accessories and footwear in separate readable detail views."
            : "Full-body turnaround on one sheet: front, three-quarter, side and back at the same scale, head to toe. Include a large face close-up. Show the silhouette, proportions, hairstyle, clothing layers, materials, colours, accessories and shoes consistently from every angle."
        return """
        \(treatment)
        \(identity)Character model sheet for \(character.name): \(character.look)
        Show the design as a dimensional 3D character model with clear volume in the selected art style. Use neutral studio lighting and a plain background.
        \(layout)\(instructions.map { "\nRefinement instructions: \($0)" } ?? "")
        \(Self.noText)
        """
    }

    func currentPortrait(_ person: Character) -> Data? {
        person.portraitKey == portraitKey(person) || keepsImportedSheets(person) ? person.portrait : nil
    }

    func currentDetails(_ person: Character) -> Data? {
        person.detailSheetKey == portraitKey(person, details: true) || keepsImportedSheets(person) ? person.detailSheet : nil
    }

    /// Imported sheets stay valid while the character keeps its imported description and the video keeps a compatible style.
    func keepsImportedSheets(_ person: Character) -> Bool {
        guard let imported = person.imported, imported.adapted != true, imported.look == person.look else { return false }
        return look.style == .auto || imported.style == VideoStyle.auto.rawValue || imported.style == look.style.rawValue
    }

    func appearanceModel(_ appearance: CharacterAppearance, of person: Character) -> Character {
        Character(name: "\(person.name) (\(appearance.name))",
                  look: "Identity reference: \(person.look)\nShow this appearance with its specified age and styling: \(appearance.description)")
    }

    func currentSheet(_ appearance: CharacterAppearance, of person: Character) -> Data? {
        let model = appearanceModel(appearance, of: person)
        if appearance.sheetKey == portraitKey(model) { return appearance.sheet }
        guard keepsImportedSheets(person), appearance.sheetKey == portableSheetKey(appearance, of: person) else { return nil }
        return appearance.sheet
    }

    fileprivate func portableSheetKey(_ appearance: CharacterAppearance, of person: Character) -> String {
        let model = appearanceModel(appearance, of: person)
        return "import:" + Self.hash(model.name + "\n" + model.look)
    }

    func characterReferences(for shot: Shot) -> [Data] {
        shot.cast.compactMap { name in cast.first { $0.name == name } }.flatMap { references(for: $0, in: shot) }
    }

    func references(for person: Character, in shot: Shot) -> [Data] {
        let base = [currentPortrait(person), currentDetails(person)].compactMap { $0 }
        guard let labels = shot.appearances?[person.name], !labels.isEmpty else { return base }
        let sheets = labels.flatMap { label -> [Data] in
            if label == CharacterAppearance.defaultName { return base }
            guard let appearance = person.appearances?.first(where: { $0.name == label }),
                  let sheet = currentSheet(appearance, of: person) else { return [] }
            return [sheet]
        }
        return sheets.isEmpty ? base : sheets
    }

    func sceneDesignPrompt(_ scene: SceneDesign) -> String {
        let notes = scene.referenceInstructions.map { "\nRefinement instructions: \($0)" } ?? ""
        return "\(treatment)\nEnvironment reference, wide establishing view of the empty set.\n\(scene.name): \(scene.look)\(notes)\n\(Self.noText)"
    }

    func currentSceneReference(_ scene: SceneDesign) -> Data? {
        scene.referenceKey == sceneDesignKey(scene) ? scene.reference : nil
    }
    private func settingDescription(_ shot: Shot) -> String {
        guard let scene = sceneDesigns?.first(where: { $0.name == shot.setting }) else { return "" }
        return "Setting — \(scene.name): \(scene.look)\n"
    }
    func framePrompt(_ shot: Shot) -> String {
        let people = people(shot)
        return """
        \(treatment)
        One finished 16:9 music video frame.
        \(settingDescription(shot))\(shot.picture)
        \(people.isEmpty ? "" : "Cast in this shot. Match each character’s features and wardrobe. Use model sheets for identity only and compose a single scene:\n\(people)\n")Keep the \(shot.lyrics == "center" ? "centre" : "\(shot.lyrics) part") of the frame calm and uncluttered.
        \(Self.noText)
        """
    }
    func layerPrompt(_ layer: Layer, in shot: Shot) -> String {
        let people = people(shot)
        switch layer.role {
        case "background":
            return """
            \(treatment)
            The empty environment of this music video shot, 16:9. These are painted separately and must be completely absent, with the space behind them filled in naturally: every person; \(shot.layers.filter { $0.role != "background" }.map { String($0.prompt.prefix(90)) }.joined(separator: "; ")). When a reference frame is attached, match its place, camera angle, light and colour.
            \(settingDescription(shot))\(layer.prompt)
            \(Self.noText)
            """
        default:
            return """
            \(treatment)
            A single isolated cutout for this music video shot: \(layer.prompt)
            Only that \(layer.role == "subject" ? "subject, complete and uncropped; if the description shows only part of a person, let the body run off the bottom edge of the image" : "element"), with clean edges and nothing else. When a reference frame is attached, match that element's design, pose, light and colour in it.
            \(people.isEmpty || layer.role != "subject" ? "" : "Characters:\n\(people)\n")\(Self.noText)
            """
        }
    }

    /// What happens in the clip. A scene without its own movement plays out its action.
    func clipPrompt(_ shot: Shot) -> String {
        shot.movement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? shot.action : shot.movement
    }

    func clipGenerationPrompt(_ shot: Shot) -> String {
        return [treatment, settingDescription(shot), people(shot), shot.picture, clipPrompt(shot)].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Every scene of an illustrated video has a picture. A video scene's clip starts from it.
    var drawsFrames: Bool { look.style.usesArtwork }
    func hasCurrentFrame(_ shot: Shot) -> Bool { shot.frame != nil && shot.frameKey == frameKey(shot) }
    /// A still whose painted mouths belong to the picture it shows now.
    func hasCurrentMouthSync(_ shot: Shot) -> Bool {
        guard shot.medium == .image, drawsFrames, let sync = shot.mouthSync, !sync.mouths.isEmpty else { return false }
        return sync.frameTakeID == shot.frameTakeID && hasCurrentFrame(shot)
    }
    func hasCurrentClip(_ shot: Shot) -> Bool {
        guard shot.clip != nil, shot.clipKey == clipKey(shot) else { return false }
        guard let source = shot.clipFrameTakeID else { return true }
        // Another image model alone does not make a finished clip outdated; another picture or description does.
        return source == shot.frameTakeID && take(source).map { $0.prompt == shot.picture } ?? true
    }

    /// Used when committing a media response, so an edit during generation cannot replace newer work.
    func mediaRevision(_ shot: Shot, _ kind: StoryboardMedium? = nil) -> String {
        let medium = kind ?? shot.medium
        let prompt = medium == .image ? framePrompt(shot) : clipGenerationPrompt(shot)
        var fields = [medium.rawValue, String(shot.start), String(shot.end), "16:9", look.rawValue, prompt]
        fields += referenceKeys(for: shot)
        if medium == .image, let imageModel {
            fields += [imageModel.provider.rawValue, imageModel.model?.id ?? ""]
            if let local = imageModel.localModel { fields.append(local.id) }
        }
        return Self.hash((try? JSONEncoder().encode(fields)) ?? Data())
    }
    func clipKey(_ shot: Shot) -> String { mediaRevision(shot, .video) }

    private func imageKey(_ prompt: String) -> String {
        guard let imageModel else { return Self.hash(prompt) }
        return Self.hash(([imageModel.provider.rawValue, imageModel.model?.id ?? ""] + (imageModel.localModel.map { [$0.id] } ?? []) + [prompt])
            .joined(separator: "\u{1F}"))
    }

    func portraitKey(_ character: Character, details: Bool = false) -> String { imageKey(portraitPrompt(character, details: details)) }
    func sceneDesignKey(_ scene: SceneDesign) -> String { imageKey(sceneDesignPrompt(scene)) }
    // Supplemental sheets can be drawn after the shots were planned. A newly available
    // sheet changes the opening frame, and therefore the clip composed from that frame.
    /// A drawn frame follows the model that drew it; a frame still to draw follows the default.
    private func referenceKeys(for shot: Shot) -> [String] {
        let flowcy = shot.frame != nil ? shot.frameProvider == ArtworkConfiguration.Provider.flowcy.rawValue : artworkConfiguration.provider == .flowcy
        guard !flowcy else { return [] }
        if let scene = sceneDesigns?.first(where: { $0.name == shot.setting }), scene.referenceInstructions != nil,
           currentSceneReference(scene) != nil, let key = scene.referenceKey, characterReferences(for: shot).isEmpty {
            return [key]
        }
        return shot.cast.compactMap { name in cast.first { $0.name == name } }.flatMap { person in
            let keys = shot.appearances?[person.name]?.compactMap { label -> String? in
                guard let appearance = person.appearances?.first(where: { $0.name == label }),
                      currentSheet(appearance, of: person) != nil else { return nil }
                return appearance.sheetKey
            } ?? []
            if !keys.isEmpty, shot.appearances?[person.name]?.contains(CharacterAppearance.defaultName) != true { return keys }
            return keys + [person.turnaroundInstructions != nil && currentPortrait(person) != nil ? person.portraitKey : nil,
             currentDetails(person) != nil ? person.detailSheetKey : nil].compactMap { $0 }
        }
    }

    func frameKey(_ shot: Shot) -> String {
        imageKey(([framePrompt(shot)] + referenceKeys(for: shot)).joined(separator: "\u{1F}"))
    }
    static func hash(_ text: String) -> String { hash(Data(text.utf8)) }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: Motion kit data

    /// A painted layer's file and how it sits in its own image.
    struct Placed {
        var file: String; var aspect: Double; var edges: String; var isCompleteFrame = false
        /// Files of a singing still's mouths, closed to open, on the complete frame.
        var mouths: [String]? = nil
    }

    /// A singing still in src/storyboard.ts: the kit swaps the plate for `files[track[frame]]`.
    struct StagedMouths: Encodable {
        var files: [String], fps: Double, start: Double, track: String
    }

    static func mouthFilename(index: Int, mouth: Int) -> String { "shot-\(index + 1)-mouth-\(mouth + 1).jpg" }
    static func frameFilename(index: Int) -> String { "shot-\(index + 1)-frame.jpg" }

    /// Assets and placement of a lip-synced still. It plays as its complete frame, so the mouths line up with it.
    func singingStill(_ shot: Shot, index: Int) -> (assets: [String: Data], placed: Placed)? {
        guard hasCurrentMouthSync(shot), let frame = shot.frame, let sync = shot.mouthSync else { return nil }
        var assets = [Self.frameFilename(index: index): frame]
        let names = sync.mouths.indices.map { Self.mouthFilename(index: index, mouth: $0) }
        for (name, data) in zip(names, sync.mouths) { assets[name] = data }
        return (assets, Placed(file: Self.frameFilename(index: index), aspect: 16.0 / 9.0, edges: "", isCompleteFrame: true, mouths: names))
    }

    /// Filenames use the shot's position so planner-provided IDs never become paths.
    static func clipFilename(index: Int) -> String { "shot-\(index + 1)-clip.mp4" }

    func addClips(to assets: inout [String: Data]) throws {
        for (index, shot) in shots.enumerated() where shot.medium == .video {
            guard let clip = shot.clip, hasCurrentClip(shot) else {
                throw PipelineError.invalid("Generate the clip for “\(shot.title)” before creating the video.")
            }
            assets[Self.clipFilename(index: index)] = clip
        }
    }

    /// src/storyboard.ts, the plan the motion kit reads.
    func source(_ art: [String: [Placed]]) throws -> String {
        struct Out: Encodable {
            struct Layer: Encodable { var src: String, role: String, motion: String, x: Double, y: Double, height: Double, aspect: Double, edges: String }
            struct Shot: Encodable { var id: String, start: Double, end: Double, title: String, camera: String, transition: String, energy: Double, effects: [String], lyrics: String, layers: [Layer], clip: String?, mouths: StagedMouths? }
            var title: String, palette: [String], shots: [Shot]
        }
        let out = Out(title: title, palette: palette, shots: shots.enumerated().map { index, shot in
            let placed = art[shot.id] ?? []
            let layers = placed.first?.isCompleteFrame == true
                ? [Layer(role: "background", prompt: shot.picture, motion: "still")]
                : shot.layers
            return .init(id: shot.id, start: shot.start, end: shot.end, title: shot.title, camera: shot.camera, transition: shot.transition, energy: shot.energy,
                         effects: shot.effects, lyrics: shot.lyrics, layers: zip(layers, placed).map { layer, image in
                .init(src: image.file, role: layer.role, motion: layer.motion, x: layer.x, y: layer.y, height: layer.height, aspect: image.aspect, edges: image.edges)
            }, clip: shot.medium == .video ? Self.clipFilename(index: index) : nil,
                         mouths: placed.first?.mouths.flatMap { files in
                shot.mouthSync.map { StagedMouths(files: files, fps: $0.fps, start: $0.start, track: $0.track) }
            })
        })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return "// The approved storyboard. The motion kit stages each shot from these values.\nexport const storyboard = \(String(decoding: try encoder.encode(out), as: UTF8.self));\n"
    }
}

// MARK: Character files

extension CharacterDesignFile {
    init(_ characters: [VideoStoryboard.Character], from board: VideoStoryboard) {
        self.characters = characters.map { person in
            Entry(name: person.name, look: person.look,
                  // Sheets drawn for this board use its style. Sheets carried over keep the style they were drawn in.
                  style: board.keepsImportedSheets(person) ? person.imported?.style ?? board.look.style.rawValue : board.look.style.rawValue,
                  turnaround: board.currentPortrait(person), details: board.currentDetails(person),
                  turnaroundInstructions: person.turnaroundInstructions, detailInstructions: person.detailInstructions,
                  appearances: person.appearances?.map { appearance in
                      var exported = appearance
                      exported.sheet = board.currentSheet(appearance, of: person)
                      exported.sheetKey = exported.sheet == nil ? nil : board.portableSheetKey(appearance, of: person)
                      return exported
                  })
        }
    }

    /// Characters ready to seed a new storyboard. Their sheets count as drawn while they keep this description.
    var cast: [VideoStoryboard.Character] {
        characters.compactMap { entry in
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let look = entry.look.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !look.isEmpty else { return nil }
            return VideoStoryboard.Character(
                name: name, look: look,
                portrait: entry.turnaround, portraitKey: entry.turnaround.map(VideoStoryboard.hash),
                detailSheet: entry.details, detailSheetKey: entry.details.map(VideoStoryboard.hash),
                turnaroundInstructions: entry.turnaroundInstructions, detailInstructions: entry.detailInstructions,
                imported: .init(look: look, style: entry.style), appearances: entry.appearances)
        }
    }

    /// Adds characters to a list, replacing any with the same name.
    static func merge(_ incoming: [VideoStoryboard.Character], into cast: [VideoStoryboard.Character]) -> [VideoStoryboard.Character] {
        var result = cast
        for person in incoming {
            if let index = result.firstIndex(where: { $0.name.lowercased() == person.name.lowercased() }) { result[index] = person }
            else { result.append(person) }
        }
        return result
    }
}
