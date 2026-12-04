import AgentChatUI
import RxAgentSDK
import SwiftUI

/// The plan beside its chat: every shot as a picture, and the director to change them with.
struct StoryboardView: View {
    @Bindable var studio: StoryboardStudio
    let create: () -> Void
    @State private var selected: String?
    @State private var showingFailure = false
    @State private var configuringArtwork = false

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if studio.board.shots.isEmpty { waiting } else { plan }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Group {
                if let agent = studio.agent {
                    AgentChatView(agent: agent, row: { AgentMessageRow(item: Self.readable($0)) }).agentToolbar(.hidden)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 370)
        }
        .overlay(alignment: .bottomLeading) { status.padding(20) }
        .onChange(of: studio.isPlanning) { _, planning in if !planning { studio.save(); studio.drawPictures() } }
        .onChange(of: studio.isReady) { _, ready in if ready, studio.createsWhenReady { studio.createsWhenReady = false; create() } }
        .sensoryFeedback(.success, trigger: studio.isReady) { _, ready in ready }
        .sensoryFeedback(.selection, trigger: selected)
        .sheet(item: Binding(get: { selected.map(ShotID.init) }, set: { selected = $0?.id })) { item in
            ShotSheet(studio: studio, id: item.id)
        }
        .sheet(isPresented: $configuringArtwork) { ArtworkSettingsSheet { studio.retryPictures() } }
        .alert("Couldn’t draw \(studio.failures.count) pictures", isPresented: $showingFailure) {
            Button("Try Again") { studio.retryPictures() }
            Button("Artwork Settings…") { configuringArtwork = true }
            Button("OK", role: .cancel) {}
        } message: { Text(studio.failures.values.first ?? "") }
        .alert("Storyboard", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(studio.error ?? "") }
    }

    private struct ShotID: Identifiable { let id: String }

    /// Shows what the storyboard tools did instead of their internal names.
    private static func readable(_ item: AgentTranscriptItem) -> AgentTranscriptItem {
        guard case .message(var message) = item.kind else { return item }
        message.blocks = message.blocks.map { block in
            guard case .toolCall(var call) = block else { return block }
            switch MCPToolName.bare(call.name) {
            case "read_storyboard": call.name = "Read the storyboard"
            case "write_storyboard": call.name = call.isError ? "Revising the plan" : "Storyboard"
            case "edit_storyboard": call.name = call.isError ? "Revising the change" : "Shot changes"
            case "set_look": call.name = "Look"
            default: return block
            }
            return .toolCall(call)
        }
        return .message(message)
    }

    @ViewBuilder private var waiting: some View {
        if studio.agent == nil || studio.isPlanning {
            VStack(spacing: 22) {
                HStack(spacing: 10) {
                    ForEach(0..<3) { index in
                        RoundedRectangle(cornerRadius: 10).fill(.quaternary).frame(width: 150, height: 84)
                            .phaseAnimator([0.35, 1.0]) { $0.opacity($1) } animation: { _ in .easeInOut(duration: 1).delay(Double(index) * 0.2) }
                    }
                }
                Text("Planning the story…").font(.title3.weight(.medium)).foregroundStyle(.secondary)
            }
        } else {
            ContentUnavailableView {
                Label("No storyboard yet", systemImage: "rectangle.on.rectangle.angled")
            } description: {
                if let failure = studio.planFailure { Text(failure).lineLimit(4) }
            } actions: {
                Button("Plan Again") { studio.plan() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var plan: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(studio.board.title).font(.largeTitle.bold())
                        Spacer()
                        Text("\(studio.board.shots.count) shots · \(ShotPicture.time(studio.duration))").font(.title3).foregroundStyle(.secondary).monospacedDigit()
                        HStack(spacing: -5) {
                            ForEach(studio.board.palette, id: \.self) { hex in
                                Circle().fill(Color(karaokeHex: hex)).frame(width: 22, height: 22).overlay { Circle().strokeBorder(.white.opacity(0.7)) }
                            }
                        }
                        .accessibilityLabel("Palette")
                    }
                    Text(studio.board.concept).font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !studio.board.cast.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 18) {
                            ForEach(studio.board.cast) { character in
                                HStack(spacing: 10) {
                                    StoryboardPicture(data: character.portrait, key: character.portraitKey, drawing: studio.drawing.contains(character.name))
                                        .frame(width: 84, height: 54).clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(character.name).font(.headline)
                                }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 340), spacing: 18, alignment: .top)], alignment: .leading, spacing: 22) {
                    ForEach(studio.board.shots) { shot in card(shot) }
                }
            }
            .padding(24)
            .padding(.bottom, 60)
        }
    }

    private func card(_ shot: VideoStoryboard.Shot) -> some View {
        Button { selected = shot.id } label: {
            VStack(alignment: .leading, spacing: 8) {
                ShotPicture(studio: studio, shot: shot)
                    .overlay(alignment: .bottomLeading) {
                        Text("\(ShotPicture.time(shot.start))–\(ShotPicture.time(shot.end))").font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.55), in: Capsule()).padding(8)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(shot.title).font(.headline).lineLimit(1)
                Text(shot.action).font(.callout).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var status: some View {
        if studio.createsWhenReady {
            pill {
                ProgressView().controlSize(.small)
                Text(studio.isPlanning ? "Planning, then creating the video" : "\(studio.drawnCount) of \(studio.pictureCount) pictures ready, then creating the video")
                Button("Stop") { studio.createsWhenReady = false }
            }
        } else if studio.isDrawing {
            pill {
                ProgressView().controlSize(.small)
                Text("\(studio.drawnCount) of \(studio.pictureCount) pictures ready").monospacedDigit()
                Button("Stop") { studio.stopDrawing() }
            }
        } else if !studio.failures.isEmpty {
            pill {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Button("\(studio.failures.count) pictures failed") { showingFailure = true }
            }
        } else if studio.waitingPictures, !studio.isPlanning, studio.agent != nil {
            pill { Button("Draw \(studio.pictureCount - studio.drawnCount) Pictures", systemImage: "paintbrush") { studio.retryPictures() } }
        }
    }

    private func pill(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 10, content: content).padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }
}

/// A shot's picture, or its palette when the style has no artwork.
private struct ShotPicture: View {
    let studio: StoryboardStudio
    let shot: VideoStoryboard.Shot

    static func time(_ seconds: Double) -> String { "\(Int(seconds) / 60):\(String(format: "%02d", Int(seconds) % 60))" }

    var body: some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit).overlay {
            if studio.board.look.style.usesArtwork {
                StoryboardPicture(data: shot.frame, key: shot.frameKey, drawing: studio.drawing.contains(shot.id), failed: studio.failures[shot.id] != nil)
                    .opacity(shot.frame == nil || studio.isCurrent(shot) ? 1 : 0.45)
            } else {
                let colors = studio.board.palette.map { Color(karaokeHex: $0) }
                let index = studio.board.shots.firstIndex { $0.id == shot.id } ?? 0
                ZStack {
                    if colors.isEmpty { Color.secondary } else {
                        LinearGradient(colors: [colors[index % colors.count], colors[(index + 1) % colors.count]], startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    Text(words).font(.system(size: 22, weight: .heavy)).foregroundStyle(.white).shadow(radius: 4)
                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.6).padding(14)
                }
            }
        }
        .clipped()
    }
    private var words: String { studio.lyrics(in: shot).first?.text ?? "" }
}

/// Decodes a stored picture once, so scrolling and progress updates stay smooth.
struct StoryboardPicture: View {
    let data: Data?
    let key: String?
    var drawing = false
    var failed = false
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else { Rectangle().fill(.quaternary) }
            }
            .overlay {
                if drawing { ProgressView().controlSize(.small).padding(10).background(.regularMaterial, in: Circle()) }
                else if failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title2) }
            }
            .clipped()
            .task(id: "\(key ?? "")\(data?.count ?? 0)") { image = data.flatMap(NSImage.init(data:)) }
    }
}

/// One shot up close, with a field that asks the director to change just this shot.
private struct ShotSheet: View {
    let studio: StoryboardStudio
    @State var id: String
    @State private var change = ""
    @Environment(\.dismiss) private var dismiss

    private var index: Int? { studio.board.shots.firstIndex { $0.id == id } }

    var body: some View {
        NavigationStack {
            Group {
                if let index { content(studio.board.shots[index]) }
                else { ContentUnavailableView("This shot was removed", systemImage: "rectangle.slash") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button("Previous Shot", systemImage: "chevron.left") { move(-1) }.disabled((index ?? 0) == 0)
                        .keyboardShortcut(.leftArrow, modifiers: .command)
                    Button("Next Shot", systemImage: "chevron.right") { move(1) }.disabled(index.map { $0 + 1 >= studio.board.shots.count } ?? true)
                        .keyboardShortcut(.rightArrow, modifiers: .command)
                }
                if studio.board.look.style.usesArtwork {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Redraw", systemImage: "arrow.clockwise") { studio.redraw(id) }
                            .labelStyle(.titleAndIcon).disabled(studio.drawing.contains(id) || studio.isPlanning)
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationTitle(index.map { studio.board.shots[$0].title } ?? "")
        }
        .frame(width: 820, height: 760)
        .sensoryFeedback(.selection, trigger: id)
    }

    private func move(_ step: Int) {
        guard let index, studio.board.shots.indices.contains(index + step) else { return }
        id = studio.board.shots[index + step].id; change = ""
    }

    private func content(_ shot: VideoStoryboard.Shot) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ShotPicture(studio: studio, shot: shot).clipShape(RoundedRectangle(cornerRadius: 14))
                    Text(shot.action).font(.title3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    let lyrics = studio.lyrics(in: shot)
                    if !lyrics.isEmpty {
                        Text(lyrics.map(\.text).joined(separator: "\n")).italic().foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    FlowTags(items: [
                        ("clock", "\(ShotPicture.time(shot.start))–\(ShotPicture.time(shot.end))"),
                        ("video", Self.name(shot.camera)), ("rectangle.2.swap", Self.name(shot.transition)),
                    ] + shot.effects.map { ("sparkles", Self.name($0)) } + shot.layers.map { ("square.3.layers.3d", "\(Self.name($0.role)) · \(Self.name($0.motion))") })
                    if let failure = studio.failures[shot.id] { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                .padding(24)
            }
            Divider()
            HStack(spacing: 12) {
                TextField("Change this shot", text: $change, axis: .vertical).textFieldStyle(.plain).font(.title3).lineLimit(1...4).onSubmit { send(shot) }
                Button("Send", systemImage: "arrow.up.circle.fill") { send(shot) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).font(.title).foregroundStyle(.tint)
                    .disabled(studio.isPlanning || change.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
    }

    private func send(_ shot: VideoStoryboard.Shot) {
        let text = change.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !studio.isPlanning else { return }
        studio.agent?.send("Shot “\(shot.title)” (\(shot.id)): \(text)")
        dismiss()
    }

    static func name(_ value: String) -> String {
        let words = value.replacingOccurrences(of: "-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

private struct FlowTags: View {
    let items: [(icon: String, text: String)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
            ForEach(items.indices, id: \.self) { index in
                Label(items[index].text, systemImage: items[index].icon).font(.callout).lineLimit(1)
                    .padding(.horizontal, 10).padding(.vertical, 6).background(.quaternary.opacity(0.6), in: Capsule())
            }
        }
    }
}
