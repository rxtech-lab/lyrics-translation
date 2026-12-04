import SwiftUI

/// The genre a music video borrows its staging, pacing and colour from.
enum VideoTheme: String, CaseIterable, Identifiable {
    case auto, cinematic, kpop, jpop, hyperpop
    var id: Self { self }
    var label: String {
        switch self {
        case .auto: "Auto"
        case .cinematic: "Cinematic"
        case .kpop: "K-pop"
        case .jpop: "J-pop"
        case .hyperpop: "Hyperpop"
        }
    }
    var image: String? { self == .auto ? nil : "theme-\(rawValue)" }

    /// How to plan the shots.
    var staging: String {
        switch self {
        case .auto:
            "Choose the genre language that suits the lyrics' meaning and timing density."
        case .cinematic:
            "Cinematic: a short film with a protagonist, a want and a change. Wide establishing shots against intimate close-ups, motivated light, few but patient cuts (6–13 s). Favour push-in, crane-up, dolly-zoom, follow and drift; dissolve, light-leak and cut. Favour rays, dust, fog, flare, film, vignette, rain, embers. A restrained palette with one accent."
        case .kpop:
            "K-pop: high-concept sets, one striking look per set, and performance cut against story. Alternate full-group formations, solo close-ups and detail inserts; build to the biggest set in the final chorus. Fast in choruses (3–6 s), longer in verses. Favour orbit, snap-zoom, push-in, pan and roll; whip, zoom-through, flash and wipe. Favour echo, panels, spotlights, neon-frame, rings, sparkles, confetti, bokeh. Saturated two-tone palettes that change per set."
        case .jpop:
            "J-pop: a bright, sincere everyday story — streets, trains, classrooms, seaside, rooftops, seasons — that bursts open in the chorus. Mix band or singer performance with small narrative details. Moderate cuts (4–9 s). Favour follow, pan, tilt-up, handheld and crane-up; slide-up, iris, flash and dissolve. Favour petals, bubbles, sparkles, rays, flare, stars, leaves. Fresh, airy colour with clear skies and one vivid accent."
        case .hyperpop:
            "Hyperpop: surreal, glossy, over-saturated and playful; objects at impossible scale, each shot a new visual joke on the lyric. Quick cuts (2.5–6 s). Favour snap-zoom, roll, orbit and dolly-zoom; glitch, zoom-through, spin and whip. Favour speed-lines, stars, hearts, shapes, glitch, echo, panels, confetti. Acid yellow, magenta, cyan and one deep tone."
        }
    }
    /// How the lyrics should be set over the finished picture.
    var lettering: String {
        switch self {
        case .auto: "Match the lettering to the picture's mood."
        case .cinematic: "Elegant, restrained lettering: refined serif or wide-tracked sans, slow eased reveals, one accent colour."
        case .kpop: "Bold fashion lettering: heavy condensed sans with sharp scale contrast, crisp word entrances, palette-coloured key words."
        case .jpop: "Fresh, friendly lettering: clean rounded or gothic faces with occasional handwritten key words, light springy entrances."
        case .hyperpop: "Loud lettering: oversized, tilted and layered words, chunky outlines made from offset copies, colour pops on key words."
        }
    }
}

/// The medium every picture is made in.
enum VideoStyle: String, CaseIterable, Identifiable {
    case auto, realistic, anime, flat = "2d", threeD = "3d", painted, typography = "type"
    var id: Self { self }
    var label: String {
        switch self {
        case .auto: "Auto"
        case .realistic: "Realistic"
        case .anime: "Anime"
        case .flat: "2D"
        case .threeD: "3D"
        case .painted: "Painted"
        case .typography: "Type"
        }
    }
    var image: String? { self == .auto ? nil : "style-\(rawValue)" }
    var usesArtwork: Bool { self != .typography }

    /// Medium instruction for generated pictures and clips.
    var medium: String {
        switch self {
        case .auto: "Choose one polished visual medium that suits the subject and keep it identical across the whole video."
        case .realistic: "Photorealistic live-action film still: real skin, fabric and materials, natural lens depth and motivated lighting. Not an illustration or a render."
        case .anime: "Japanese anime throughout every frame. Use stylised anime facial proportions, clean expressive linework, cel-shaded characters, painted backgrounds and luminous light. Avoid live-action actors and photorealistic skin."
        case .flat: "Flat 2D motion-graphics illustration: bold simple shapes, crisp edges, limited palette, no photographic texture and no 3D shading."
        case .threeD: "Stylised 3D animated feature-film render: sculpted characters, tactile materials, soft global illumination and cinematic depth."
        case .painted: "Hand-painted gouache and watercolour on textured paper: visible brushwork, pigment blooms and layered washes."
        case .typography: "Abstract graphic design built from letterforms, planes of colour and geometric shapes. No people or scenery."
        }
    }
}

struct VideoLook: RawRepresentable, Hashable, Codable {
    var theme = VideoTheme.auto
    var style = VideoStyle.auto

    init(theme: VideoTheme = .auto, style: VideoStyle = .auto) { self.theme = theme; self.style = style }
    /// "theme/style". Unknown values from other versions fall back to Auto.
    init(rawValue: String) {
        let parts = rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        theme = parts.first.flatMap(VideoTheme.init) ?? .auto
        style = parts.count > 1 ? VideoStyle(rawValue: parts[1]) ?? .auto : .auto
    }
    var rawValue: String { "\(theme.rawValue)/\(style.rawValue)" }

    var label: String {
        if theme == .auto && style == .auto { return "Auto" }
        return [theme == .auto ? nil : theme.label, style == .auto ? nil : style.label].compactMap { $0 }.joined(separator: " · ")
    }

    static let defaultsKey = "lyricVideoLook"
    /// The look matching the single preset earlier versions stored.
    static var initial: VideoLook {
        switch UserDefaults.standard.string(forKey: "lyricVideoTheme") {
        case "Anime Layers": VideoLook(style: .anime)
        case "Hyperpop Zoom": VideoLook(theme: .hyperpop)
        case "Kinetic Type": VideoLook(style: .typography)
        case "Cinematic": VideoLook(theme: .cinematic)
        case "Art": VideoLook(style: .painted)
        default: VideoLook()
        }
    }
}

/// A bundled example picture, or a neutral wash for Auto.
struct LookImage: View {
    let name: String?
    var body: some View {
        if let name, let image = NSImage(named: name) {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
        } else {
            LinearGradient(colors: [.indigo, .pink, .orange], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay { Image(systemName: "wand.and.stars").font(.system(size: 30, weight: .light)).foregroundStyle(.white) }
        }
    }
}

struct LookTile: View {
    let title: String
    let image: String?
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            Color.clear
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay { LookImage(name: image) }
                .overlay(alignment: .bottomLeading) {
                    Text(title).font(.headline).foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                }
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(.title2).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .tint).padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: selected ? 3 : 1) }
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Picks a theme and a style from example pictures.
struct VideoLookSheet: View {
    @State private var look: VideoLook
    private let initial: VideoLook
    private let action: String
    private let apply: (VideoLook) -> Void
    @Environment(\.dismiss) private var dismiss

    init(look: VideoLook, action: String = "Use Look", apply: @escaping (VideoLook) -> Void) {
        _look = State(initialValue: look)
        initial = look
        self.action = action
        self.apply = apply
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Theme").font(.title2.bold())
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(VideoTheme.allCases) { theme in
                            LookTile(title: theme.label, image: theme.image, selected: look.theme == theme) { look.theme = theme }
                        }
                    }
                    Text("Style").font(.title2.bold()).padding(.top, 14)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(VideoStyle.allCases) { style in
                            LookTile(title: style.label, image: style.image, selected: look.style == style) { look.style = style }
                        }
                    }
                }
                .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sensoryFeedback(.selection, trigger: look)
            .navigationTitle(look.label)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action) { dismiss(); if look != initial { apply(look) } }
                }
            }
        }
        .frame(width: 820, height: 700)
    }
}
