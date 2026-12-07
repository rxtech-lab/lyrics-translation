import SwiftUI

/// The same cast and model sheets appear in Finder and in the read-only document window.
struct CharacterDesignPreview: View {
    let file: CharacterDesignFile

    var body: some View {
        if file.characters.isEmpty {
            ContentUnavailableView("No characters in this file", systemImage: "person.2")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(file.characters.indices, id: \.self) { index in
                        let character = file.characters[index]
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(character.name).font(.title.bold())
                                Spacer()
                                if file.characters.count > 1 {
                                    Text("\(index + 1) of \(file.characters.count)").foregroundStyle(.secondary)
                                }
                            }
                            if let turnaround = character.turnaround {
                                CharacterSheetImage(data: turnaround, title: "Turnaround")
                            }
                            Text(character.look).textSelection(.enabled)
                            if let details = character.details {
                                CharacterSheetImage(data: details, title: "Expressions and details")
                            }
                            ForEach(character.appearances ?? []) { appearance in
                                Text(appearance.name).font(.headline)
                                Text(appearance.description).textSelection(.enabled)
                                if let sheet = appearance.sheet {
                                    CharacterSheetImage(data: sheet, title: appearance.name)
                                }
                            }
                        }
                        if index != file.characters.indices.last { Divider() }
                    }
                }
                .frame(maxWidth: 920, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct CharacterSheetImage: View {
    let data: Data
    let title: String
    @State private var image: CGImage?
    @State private var unreadable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .accessibilityLabel(title)
            } else if unreadable {
                Label("Image unavailable", systemImage: "photo").foregroundStyle(.secondary)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .task(id: data) {
            let decoded = await Task.detached(priority: .userInitiated) {
                CharacterDesignFile.image(data, maxPixels: 1800)
            }.value
            guard !Task.isCancelled else { return }
            image = decoded
            unreadable = decoded == nil
        }
    }
}
