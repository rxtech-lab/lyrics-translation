import CryptoKit
import Foundation
import Synchronization

/// Writes a document's pictures and clips once each. Versions of a storyboard and its videos share most of their
/// media, so every later use only refers to the stored copy.
enum MediaArchive {
    private static let prefix = "media:"
    private static let key = Key("media")

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ value: String) { stringValue = value }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    private final class Store: Sendable {
        let items = Mutex<[String: Data]>([:])
        private struct Buffer: Hashable { let address: Int; let count: Int }
        /// Versions share their buffers in memory. Each one is hashed once while the document holds it.
        private let names = Mutex<[Buffer: String]>([:])

        func add(_ data: Data) -> String {
            // Small values can live on the stack, where an address says nothing about the content.
            let buffer = data.count < 1024 ? nil : data.withUnsafeBytes { bytes in
                bytes.baseAddress.map { Buffer(address: Int(bitPattern: $0), count: bytes.count) }
            }
            if let buffer, let name = names.withLock({ $0[buffer] }) { return name }
            let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            items.withLock { $0[name] = data }
            if let buffer { names.withLock { $0[buffer] = name } }
            return name
        }
    }

    private struct Packed<Value: Encodable>: Encodable {
        let value: Value
        let store: Store
        func encode(to encoder: any Encoder) throws {
            try value.encode(to: encoder)
            // Encoding the value has filled the store.
            let media = store.items.withLock { $0 }
            guard !media.isEmpty else { return }
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(media.mapValues { $0.base64EncodedString() }, forKey: MediaArchive.key)
        }
    }

    private struct Unpacked<Value: Decodable>: Decodable {
        let value: Value
        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            if let media = try fields.decodeIfPresent([String: String].self, forKey: MediaArchive.key),
               let store = decoder.userInfo[MediaArchive.storeKey] as? Store {
                store.items.withLock { $0 = media.compactMapValues { Data(base64Encoded: $0) } }
            }
            value = try Value(from: decoder)
        }
    }
    private static let storeKey = CodingUserInfoKey(rawValue: "MediaArchive.store")!

    static func encode(_ value: some Encodable) throws -> Data {
        let store = Store(), encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { data, encoder in
            var field = encoder.singleValueContainer()
            try field.encode(prefix + store.add(data))
        }
        return try encoder.encode(Packed(value: value, store: store))
    }

    /// Also reads documents saved before the archive, which hold each picture in place.
    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        let store = Store(), decoder = JSONDecoder()
        decoder.userInfo[storeKey] = store
        decoder.dataDecodingStrategy = .custom { decoder in
            let field = try decoder.singleValueContainer(), text = try field.decode(String.self)
            if text.hasPrefix(prefix) {
                guard let media = store.items.withLock({ $0[String(text.dropFirst(prefix.count))] }) else {
                    throw DecodingError.dataCorruptedError(in: field, debugDescription: "The document is missing one of its pictures or clips.")
                }
                return media
            }
            guard let media = Data(base64Encoded: text) else {
                throw DecodingError.dataCorruptedError(in: field, debugDescription: "A picture or clip is not valid base64.")
            }
            return media
        }
        return try decoder.decode(Unpacked<Value>.self, from: data).value
    }
}
