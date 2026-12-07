import AVFoundation
import SwiftUI

/// Plays a singing still the way the video does: the scene's audio with the painted mouths swapped in time.
struct MouthSyncPreview: View {
    let sync: VideoStoryboard.MouthSync
    let soundtrack: URL?
    let start: Double
    let end: Double

    @State private var images: [NSImage] = []
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var time: Double
    /// Wall clock and scene time when playback without a recording started.
    @State private var clock: (date: Date, time: Double)?

    init(sync: VideoStoryboard.MouthSync, soundtrack: URL?, start: Double, end: Double) {
        self.sync = sync
        self.soundtrack = soundtrack
        self.start = start
        self.end = end
        _time = State(initialValue: start)
    }

    private static let names = ["Closed", "Half open", "Open"]

    var body: some View {
        VStack(spacing: 10) {
            Color.black
                .overlay {
                    if images.indices.contains(sync.mouth(at: time)) {
                        Image(nsImage: images[sync.mouth(at: time)]).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        ProgressView().controlSize(.small).colorScheme(.dark)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Text(StoryboardView.time(time)).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.55), in: Capsule()).padding(8)
                }
                .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 12) {
                Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing ? pause() : play() }
                    .keyboardShortcut(.space, modifiers: [])
                ProgressView(value: min(1, max(0, (time - start) / max(0.1, end - start))))
                // Several singing faces make one picture per mix of mouths; the three shapes are named for one face.
                ForEach(images.count == Self.names.count ? Array(images.indices) : [], id: \.self) { index in
                    VStack(spacing: 2) {
                        Image(nsImage: images[index]).resizable().aspectRatio(contentMode: .fit).frame(height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay {
                                if sync.mouth(at: time) == index {
                                    RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 2)
                                }
                            }
                        Text(Self.names[min(index, Self.names.count - 1)]).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .task(id: sync.track) {
            let mouths = sync.mouths
            images = await Task.detached { mouths.compactMap(NSImage.init(data:)) }.value
        }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                let now = player.map { $0.currentTime().seconds } ?? clock.map { $0.time + Date().timeIntervalSince($0.date) } ?? time
                if now >= end { pause(); time = start; break }
                if now.isFinite { time = max(start, now) }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        .onDisappear { pause(); player = nil }
    }

    private func play() {
        if time >= end - 0.05 { time = start }
        if let soundtrack {
            let player = self.player ?? AVPlayer(url: soundtrack)
            self.player = player
            player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
        } else {
            clock = (Date(), time)
        }
        playing = true
    }

    private func pause() {
        player?.pause()
        clock = nil
        playing = false
    }
}

/// The singing still beside nothing else: it is the same picture, so the result is shown playing.
struct StillLipSyncReview: View {
    let sync: VideoStoryboard.MouthSync
    let soundtrack: URL?
    let start: Double
    let end: Double
    let discard: () -> Void
    var redraw: (() -> Void)? = nil
    let apply: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            MouthSyncPreview(sync: sync, soundtrack: soundtrack, start: start, end: end)
            Text(sync.singers.isEmpty
                 ? "The mouth follows the vocals."
                 : "The mouth follows \(sync.singers.map(LipSyncSingers.label).formatted(.list(type: .and))) and rests otherwise.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Review Singing Picture")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Discard", action: discard) }
            if let redraw {
                ToolbarItem(placement: .primaryAction) {
                    Button("Redraw Mouths", systemImage: "arrow.clockwise", action: redraw)
                        .help("Asks the image model for three new mouths.")
                }
            }
            ToolbarItem(placement: .confirmationAction) { Button("Use Singing Picture", action: apply) }
        }
    }
}

/// A scene's faces, each labelled with the lyric speakers it sings for. Clicking a face chooses its singers;
/// a face Vision misses can be marked by dragging around it.
struct SingingFacesPicker: View {
    let image: Data
    /// The speakers whose lines can move a mouth, or `[LipSyncSingers.unnamed]` when the words are not timed.
    let singers: [String]
    /// Speaker to the face that sings their lines, in the picture's top-left pixels.
    @Binding var assignment: [String: CGRect]
    /// Every face found or marked, left to right.
    @Binding var faces: [CGRect]

    @State private var picture: NSImage?
    @State private var size: CGSize?
    @State private var detected: [CGRect] = []
    @State private var marked: [CGRect] = []
    @State private var marking = false
    @State private var dragging: CGRect?
    @State private var editing: CGRect?
    @State private var failure: String?

    private var isMarking: Bool { marking || (size != nil && faces.isEmpty) }

    static func label(_ speaker: String, untimed: Bool) -> String { untimed ? "The vocals" : LipSyncSingers.label(speaker) }
    private var untimed: Bool { singers == [LipSyncSingers.unnamed] }

    var body: some View {
        ZStack {
            Color.black
            if let picture, let size {
                GeometryReader { geometry in
                    let scale = min(geometry.size.width / size.width, geometry.size.height / size.height)
                    let origin = CGPoint(x: (geometry.size.width - size.width * scale) / 2, y: (geometry.size.height - size.height * scale) / 2)
                    Image(nsImage: picture).resizable().aspectRatio(contentMode: .fit)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    ForEach(faces.indices, id: \.self) { index in
                        faceButton(faces[index], number: index + 1)
                            .frame(width: faces[index].width * scale, height: faces[index].height * scale)
                            .position(x: origin.x + faces[index].midX * scale, y: origin.y + faces[index].midY * scale)
                    }
                    if isMarking {
                        Color.white.opacity(0.001).gesture(markGesture(scale: scale, origin: origin, size: size))
                        if let dragging {
                            RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                                .frame(width: dragging.width * scale, height: dragging.height * scale)
                                .position(x: origin.x + dragging.midX * scale, y: origin.y + dragging.midY * scale)
                                .allowsHitTesting(false)
                        }
                    }
                }
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.white).padding()
            } else {
                ProgressView().controlSize(.small).colorScheme(.dark)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .bottom) {
            if size != nil, failure == nil, isMarking {
                Label(faces.isEmpty ? "No face found. Drag around the singer's face to mark it." : "Drag around a face to mark it.",
                      systemImage: faces.isEmpty ? "exclamationmark.triangle" : "rectangle.dashed")
                    .font(.callout).padding(.horizontal, 10).padding(.vertical, 6).background(.regularMaterial, in: Capsule()).padding(10)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if size != nil, failure == nil, !faces.isEmpty {
                Button(marking ? "Done" : "Mark a Face", systemImage: marking ? "checkmark" : "plus.viewfinder") { marking.toggle() }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(marking ? .accentColor : .black.opacity(0.6))
                    .help("Drag around a face the app did not find.")
                    .padding(10)
            }
        }
        .sensoryFeedback(.selection, trigger: assignment)
        .task(id: image.count) {
            let data = image
            picture = NSImage(data: data)
            do {
                let found = try await Task.detached(priority: .userInitiated) { try LipSyncStillEngine.faces(in: data) }.value
                guard !Task.isCancelled else { return }
                detected = found.boxes
                // Faces chosen earlier that Vision does not find were marked by hand.
                marked = Array(Set(assignment.values.map(FaceKey.init))).map(\.rect).filter { box in !found.boxes.contains(box) }
                size = found.size
                update()

            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func update() { faces = (detected + marked).sorted { $0.midX < $1.midX } }

    private func speakers(of box: CGRect) -> [String] { singers.filter { assignment[$0] == box } }

    private func faceButton(_ box: CGRect, number: Int) -> some View {
        let names = speakers(of: box)
        let on = !names.isEmpty, isMarked = marked.contains(box)
        return Button {
            if singers.count == 1, let only = singers.first {
                assignment[only] = assignment[only] == box ? nil : box
            } else {
                editing = box
            }
        } label: {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(on ? Color.accentColor : .white.opacity(0.8), style: StrokeStyle(lineWidth: on ? 3 : 1.5, dash: on ? [] : [5, 4]))
                .background(Color.white.opacity(0.001))
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 3) {
                        Image(systemName: on ? "mouth.fill" : "mouth")
                        Text(([String(number)] + names.map { Self.label($0, untimed: untimed) }).joined(separator: " · ")).lineLimit(1)
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(on ? Color.accentColor : .black.opacity(0.6), in: Capsule())
                    .fixedSize()
                    .offset(x: -8, y: -12)
                }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Section("Link singer to Face \(number)") {
                ForEach(singers, id: \.self) { singer in
                    Toggle(Self.label(singer, untimed: untimed), isOn: Binding(
                        get: { assignment[singer] == box },
                        set: { assignment[singer] = $0 ? box : nil }
                    ))
                }
            }
            if isMarked {
                Button("Remove Marked Face", systemImage: "trash", role: .destructive) { remove(box) }
            }
        }
        .popover(isPresented: Binding(get: { editing == box }, set: { if !$0 { editing = nil } }), arrowEdge: .bottom) {
            FaceSingersMenu(number: number, singers: singers, assignment: $assignment, box: box,
                            isMarked: isMarked) {
                remove(box)
            }
        }
        .help(on ? "Sings for \(names.map { Self.label($0, untimed: untimed) }.formatted(.list(type: .and))). Click to change." : "Click to choose who this face sings for.")
        .accessibilityLabel("Face \(number)\(on ? ", sings for " + names.map { Self.label($0, untimed: untimed) }.joined(separator: ", ") : "")")
    }

    private func remove(_ box: CGRect) {
        marked.removeAll { $0 == box }
        for speaker in speakers(of: box) { assignment[speaker] = nil }
        editing = nil
        update()
    }

    private func markGesture(scale: CGFloat, origin: CGPoint, size: CGSize) -> some Gesture {
        func pixels(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(size.width, max(0, (point.x - origin.x) / scale)), y: min(size.height, max(0, (point.y - origin.y) / scale)))
        }
        return DragGesture(minimumDistance: 4)
            .onChanged { value in
                let a = pixels(value.startLocation), b = pixels(value.location)
                dragging = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            }
            .onEnded { _ in
                defer { dragging = nil }
                guard let box = dragging?.integral, LipSyncStillEngine.marked(box, in: size) != nil else { return }
                for old in marked where LipSyncEngine.overlaps(old, box) {
                    for speaker in speakers(of: old) { assignment[speaker] = box }
                }
                marked.removeAll { LipSyncEngine.overlaps($0, box) }
                marked.append(box)
                marking = false
                update()
                if singers.count == 1, let only = singers.first { assignment[only] = box } else { editing = box }
            }
    }

    /// CGRect is not Hashable; a face's box as a set member.
    private struct FaceKey: Hashable {
        let x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat
        init(_ rect: CGRect) { x = rect.minX; y = rect.minY; width = rect.width; height = rect.height }
        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }
}

/// Chooses whose lines one face sings. A speaker sings from one face, so choosing them here moves them from another.
private struct FaceSingersMenu: View {
    let number: Int
    let singers: [String]
    @Binding var assignment: [String: CGRect]
    let box: CGRect
    let isMarked: Bool
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Face \(number) sings for").font(.headline)
            ForEach(singers, id: \.self) { speaker in
                Toggle(isOn: Binding(get: { assignment[speaker] == box }, set: { assignment[speaker] = $0 ? box : nil })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(LipSyncSingers.label(speaker))
                        if let other = assignment[speaker], other != box {
                            Text("Sings from another face now").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            if isMarked {
                Divider()
                Button("Remove Marked Face", systemImage: "trash", role: .destructive, action: remove)
            }
        }
        .padding(14)
        .frame(minWidth: 220, alignment: .leading)
    }
}
