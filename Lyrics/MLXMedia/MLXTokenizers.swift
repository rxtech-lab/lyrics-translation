import Foundation
import Tokenizers

/// Stages content-addressed verified blobs into a temporary directory tree restoring each tokenizer's
/// repository-relative layout (`tokenizer/`, `tokenizer_2/`, etc.) so `swift-transformers` loads strictly offline.
final class MLXTokenizerMount: @unchecked Sendable {
    let root: URL
    private let directories: [MLXManifest.TokenizerRole: URL]

    init(tokenizers: [MLXManifest.TokenizerComponent], sources: [String: URL]) throws {
        let fm = FileManager.default
        let mountRoot = fm.temporaryDirectory.appending(path: "LyricMLXTok-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: mountRoot, withIntermediateDirectories: true)
        var dirs: [MLXManifest.TokenizerRole: URL] = [:]
        do {
            for tokenizer in tokenizers {
                guard MLXManifestValidator.isSafeRelativePath(tokenizer.directory) else {
                    throw LocalModelError("Unsafe tokenizer directory \(tokenizer.directory).")
                }
                let folder = mountRoot.appending(path: tokenizer.directory, directoryHint: .isDirectory)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let prefix = tokenizer.directory + "/"
                for path in tokenizer.files {
                    guard path.hasPrefix(prefix) else {
                        throw LocalModelError("Tokenizer file \(path) is outside \(tokenizer.directory).")
                    }
                    guard let blob = sources[path], fm.fileExists(atPath: blob.path) else {
                        throw LocalModelError("Missing verified tokenizer file \(path).")
                    }
                    let relativeName = String(path.dropFirst(prefix.count))
                    let link = folder.appending(path: relativeName)
                    try fm.createSymbolicLink(at: link, withDestinationURL: blob)
                }
                dirs[tokenizer.role] = folder
            }
        } catch {
            try? fm.removeItem(at: mountRoot)
            throw error
        }
        root = mountRoot
        directories = dirs
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func folder(for role: MLXManifest.TokenizerRole) throws -> URL {
        guard let url = directories[role] else {
            throw LocalModelError("Tokenizer \(role.rawValue) is not mounted.")
        }
        return url
    }

    /// Loads a `swift-transformers` `Tokenizer` strictly from the staged offline folder (no network access).
    func loadTokenizer(for role: MLXManifest.TokenizerRole) async throws -> any Tokenizer {
        let folder = try folder(for: role)
        do {
            return try await AutoTokenizer.from(modelFolder: folder, strict: false)
        } catch {
            throw LocalModelError("Could not load offline \(role.rawValue) tokenizer: \(error.localizedDescription)")
        }
    }
}

/// Tokenizes prompts into fixed-length padded ID arrays matching CLIP-L and T5-XXL expectations.
enum MLXPromptTokenization {
    /// CLIP-L tokenization: BOS + prompt tokens + EOS, padded/truncated to `maxLength` (77).
    /// Returns token IDs and the 0-based index of the EOS token (used for CLIP pooled output).
    static func clipIDs(prompt: String, tokenizer: any Tokenizer, maxLength: Int = 77) -> (ids: [Int32], eosIndex: Int) {
        let bos = tokenizer.bosTokenId ?? 49406
        let eos = tokenizer.eosTokenId ?? 49407
        let pad = eos

        var encoded = tokenizer.encode(text: prompt, addSpecialTokens: true)
        if encoded.first != bos { encoded.insert(bos, at: 0) }
        if encoded.count > maxLength {
            encoded = Array(encoded.prefix(maxLength - 1)) + [eos]
        } else if encoded.last != eos {
            if encoded.count == maxLength {
                encoded[maxLength - 1] = eos
            } else {
                encoded.append(eos)
            }
        }
        let eosIndex = min(maxLength - 1, max(0, (encoded.firstIndex(of: eos) ?? (encoded.count - 1))))
        if encoded.count < maxLength {
            encoded.append(contentsOf: repeatElement(pad, count: maxLength - encoded.count))
        }
        return (encoded.map(Int32.init), eosIndex)
    }

    /// T5-XXL tokenization: prompt tokens + EOS (`</s>` = 1), padded/truncated to `maxLength` with pad (`<pad>` = 0).
    /// Returns token IDs and a 1/0 attention mask (1 for real tokens including EOS, 0 for padding).
    static func t5IDs(prompt: String, tokenizer: any Tokenizer, maxLength: Int = 256) -> (ids: [Int32], attentionMask: [Int32]) {
        let eos = tokenizer.eosTokenId ?? 1
        let pad = tokenizer.convertTokenToId("<pad>") ?? 0

        var encoded = tokenizer.encode(text: prompt, addSpecialTokens: true)
        if encoded.count > maxLength {
            encoded = Array(encoded.prefix(maxLength - 1)) + [eos]
        } else if encoded.last != eos {
            if encoded.count == maxLength {
                encoded[maxLength - 1] = eos
            } else {
                encoded.append(eos)
            }
        }
        let validCount = encoded.count
        var mask = [Int32](repeating: 1, count: validCount)
        if encoded.count < maxLength {
            let padCount = maxLength - encoded.count
            encoded.append(contentsOf: repeatElement(pad, count: padCount))
            mask.append(contentsOf: repeatElement(0, count: padCount))
        }
        return (encoded.map(Int32.init), mask)
    }
}
