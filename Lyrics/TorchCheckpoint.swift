import Foundation
import MLX

/// Reads the tensors of a PyTorch `torch.save` state dict: an uncompressed zip whose `data.pkl` names
/// the raw storages beside it. Only the pickle opcodes a plain state dict uses are understood, and
/// only `_rebuild_tensor_v2` and `OrderedDict` are ever "called", so a checkpoint cannot run code.
struct TorchCheckpoint {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { "The lip sync model file is unreadable: \(message)" }
    }

    struct Tensor {
        let storage: String
        let dtype: DType
        let offset: Int
        let shape: [Int]
    }

    private let archive: Data
    private let entries: [String: Range<Int>]
    private let prefix: String
    let tensors: [String: Tensor]

    init(url: URL) throws {
        archive = try Data(contentsOf: url, options: .alwaysMapped)
        entries = try Self.zipEntries(archive)
        guard let pickle = entries.keys.first(where: { $0.hasSuffix("/data.pkl") }) else { throw Failure("no data.pkl") }
        prefix = String(pickle.dropLast("data.pkl".count))
        var reader = PickleReader(bytes: archive[entries[pickle]!])
        guard case .dict(let items) = try reader.run() else { throw Failure("the checkpoint is not a state dict") }
        var tensors: [String: Tensor] = [:]
        for (key, value) in items {
            guard case .string(let name) = key, case .tensor(let tensor) = value else { continue }
            tensors[name] = tensor
        }
        self.tensors = tensors
    }

    /// One tensor as an MLX array in the given type.
    func array(_ name: String, as type: DType = .float16) throws -> MLXArray {
        guard let tensor = tensors[name], let range = entries[prefix + "data/" + tensor.storage] else { throw Failure("missing \(name)") }
        let count = tensor.shape.reduce(1, *)
        let start = range.lowerBound + tensor.offset * tensor.dtype.size
        guard start + count * tensor.dtype.size <= range.upperBound else { throw Failure("truncated \(name)") }
        let bytes = archive[start ..< start + count * tensor.dtype.size]
        let array: MLXArray
        switch tensor.dtype {
        case .float32: array = MLXArray(bytes, tensor.shape, type: Float.self)
        case .float16: array = MLXArray(bytes, tensor.shape, type: Float16.self)
        default: throw Failure("unsupported type for \(name)")
        }
        return array.asType(type)
    }

    /// The stored bytes of one tensor, for rewriting a checkpoint without converting its values.
    func raw(_ name: String) throws -> (dtype: DType, shape: [Int], bytes: Data) {
        guard let tensor = tensors[name], let range = entries[prefix + "data/" + tensor.storage] else { throw Failure("missing \(name)") }
        let length = tensor.shape.reduce(1, *) * tensor.dtype.size
        let start = range.lowerBound + tensor.offset * tensor.dtype.size
        guard start + length <= range.upperBound else { throw Failure("truncated \(name)") }
        return (tensor.dtype, tensor.shape, archive[start ..< start + length])
    }

    // MARK: Zip

    private static func zipEntries(_ data: Data) throws -> [String: Range<Int>] {
        func u16(_ at: Int) -> Int { Int(data[data.startIndex + at]) | Int(data[data.startIndex + at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        func u64(_ at: Int) -> Int { u32(at) | u32(at + 4) << 32 }
        let size = data.count
        guard size > 22 else { throw Failure("too short") }
        var end = -1
        for at in stride(from: size - 22, through: max(0, size - 22 - 65_535), by: -1) where u32(at) == 0x0605_4b50 { end = at; break }
        guard end >= 0 else { throw Failure("no zip directory") }
        var count = u16(end + 10), directory = u32(end + 16)
        if end >= 20, u32(end - 20) == 0x0706_4b50 {
            let record = u64(end - 20 + 8)
            guard record + 56 <= size, u32(record) == 0x0606_4b50 else { throw Failure("bad zip64 directory") }
            count = u64(record + 32)
            directory = u64(record + 48)
        }
        var entries: [String: Range<Int>] = [:]
        var at = directory
        for _ in 0 ..< count {
            guard at + 46 <= size, u32(at) == 0x0201_4b50 else { throw Failure("bad zip entry") }
            guard u16(at + 10) == 0 else { throw Failure("compressed entries are not supported") }
            var length = u32(at + 24), local = u32(at + 42)
            let nameLength = u16(at + 28), extraLength = u16(at + 30), commentLength = u16(at + 32)
            let name = String(decoding: data[data.startIndex + at + 46 ..< data.startIndex + at + 46 + nameLength], as: UTF8.self)
            var extra = at + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = u16(extra), fieldSize = u16(extra + 2)
                if id == 1 {
                    var field = extra + 4
                    if length == 0xFFFF_FFFF { length = u64(field); field += 8 }
                    if u32(at + 20) == 0xFFFF_FFFF { field += 8 }
                    if local == 0xFFFF_FFFF { local = u64(field) }
                }
                extra += 4 + fieldSize
            }
            guard local + 30 <= size, u32(local) == 0x0403_4b50 else { throw Failure("bad local header") }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + length <= size else { throw Failure("truncated entry") }
            entries[name] = data.startIndex + start ..< data.startIndex + start + length
            at += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }
}

private indirect enum PickleValue {
    case none, bool(Bool), int(Int), float(Double), string(String), bytes(Data)
    case tuple([PickleValue]), list([PickleValue]), dict([(PickleValue, PickleValue)])
    case global(String), storage(key: String, dtype: DType), tensor(TorchCheckpoint.Tensor), mark, object
}

private struct PickleReader {
    let bytes: Data
    var at: Int
    var stack: [PickleValue] = []
    var memo: [Int: PickleValue] = [:]

    init(bytes: Data) { self.bytes = bytes; at = bytes.startIndex }

    private mutating func byte() throws -> UInt8 {
        guard at < bytes.endIndex else { throw TorchCheckpoint.Failure("pickle ended early") }
        defer { at += 1 }
        return bytes[at]
    }
    private mutating func read(_ count: Int) throws -> Data {
        guard count >= 0, at + count <= bytes.endIndex else { throw TorchCheckpoint.Failure("pickle ended early") }
        defer { at += count }
        return bytes[at ..< at + count]
    }
    private mutating func int(_ count: Int, signed: Bool = false) throws -> Int {
        let data = try read(count)
        var value = 0
        for (index, byte) in data.enumerated() { value |= Int(byte) << (8 * index) }
        if signed, count < 8, value & (1 << (8 * count - 1)) != 0 { value -= 1 << (8 * count) }
        return value
    }
    private mutating func line() throws -> String {
        var data = Data()
        while true { let next = try byte(); if next == 0x0A { break }; data.append(next) }
        return String(decoding: data, as: UTF8.self)
    }
    private mutating func pop() throws -> PickleValue {
        guard let value = stack.popLast() else { throw TorchCheckpoint.Failure("pickle stack underflow") }
        return value
    }
    private mutating func popMark() throws -> [PickleValue] {
        guard let mark = stack.lastIndex(where: { if case .mark = $0 { true } else { false } }) else {
            throw TorchCheckpoint.Failure("pickle mark missing")
        }
        let items = Array(stack[(mark + 1)...])
        stack.removeSubrange(mark...)
        return items
    }
    private mutating func append(_ items: [PickleValue]) throws {
        guard case .list(var list) = try pop() else { throw TorchCheckpoint.Failure("append to a non-list") }
        list += items
        stack.append(.list(list))
    }
    private mutating func setItems(_ items: [PickleValue]) throws {
        let target = try pop()
        guard case .dict(var pairs) = target else {
            // Objects rebuilt from unknown globals (such as metadata) are kept opaque.
            stack.append(target)
            return
        }
        guard items.count.isMultiple(of: 2) else { throw TorchCheckpoint.Failure("odd dict items") }
        for index in stride(from: 0, to: items.count, by: 2) { pairs.append((items[index], items[index + 1])) }
        stack.append(.dict(pairs))
    }

    private static func dtype(_ storage: String) throws -> DType {
        switch storage {
        case "torch.FloatStorage": .float32
        case "torch.HalfStorage": .float16
        case "torch.BFloat16Storage": .bfloat16
        default: throw TorchCheckpoint.Failure("unsupported storage \(storage)")
        }
    }

    private func reduce(_ callable: PickleValue, _ arguments: PickleValue) throws -> PickleValue {
        guard case .global(let name) = callable else { return .object }
        switch name {
        case "collections.OrderedDict": return .dict([])
        case "torch._utils._rebuild_tensor_v2":
            guard case .tuple(let fields) = arguments, fields.count >= 4,
                  case .storage(let key, let dtype) = fields[0], case .int(let offset) = fields[1],
                  case .tuple(let size) = fields[2], case .tuple(let stride) = fields[3] else {
                throw TorchCheckpoint.Failure("unexpected tensor layout")
            }
            let shape = try size.map { value -> Int in guard case .int(let n) = value else { throw TorchCheckpoint.Failure("bad shape") }; return n }
            let strides = try stride.map { value -> Int in guard case .int(let n) = value else { throw TorchCheckpoint.Failure("bad stride") }; return n }
            var expected = 1
            for (dimension, step) in zip(shape, strides).reversed() {
                guard dimension == 1 || step == expected else { throw TorchCheckpoint.Failure("non-contiguous tensor") }
                expected *= dimension
            }
            return .tensor(.init(storage: key, dtype: dtype, offset: offset, shape: shape))
        default: return .object
        }
    }

    mutating func run() throws -> PickleValue {
        while true {
            let code = try byte()
            switch code {
            case 0x80: _ = try byte()                                  // PROTO
            case 0x95: _ = try read(8)                                 // FRAME
            case 0x2E: return try pop()                                // STOP
            case 0x7D: stack.append(.dict([]))                         // EMPTY_DICT
            case 0x5D: stack.append(.list([]))                         // EMPTY_LIST
            case 0x29: stack.append(.tuple([]))                        // EMPTY_TUPLE
            case 0x28: stack.append(.mark)                             // MARK
            case 0x74: stack.append(.tuple(try popMark()))             // TUPLE
            case 0x85: stack.append(.tuple([try pop()]))               // TUPLE1
            case 0x86: let b = try pop(), a = try pop(); stack.append(.tuple([a, b]))
            case 0x87: let c = try pop(), b = try pop(), a = try pop(); stack.append(.tuple([a, b, c]))
            case 0x61: try append([try pop()])                         // APPEND
            case 0x65: try append(try popMark())                       // APPENDS
            case 0x73: let v = try pop(), k = try pop(); try setItems([k, v])
            case 0x75: try setItems(try popMark())                     // SETITEMS
            case 0x4E: stack.append(.none)
            case 0x88: stack.append(.bool(true))
            case 0x89: stack.append(.bool(false))
            case 0x4A: stack.append(.int(try int(4, signed: true)))    // BININT
            case 0x4B: stack.append(.int(try int(1)))                  // BININT1
            case 0x4D: stack.append(.int(try int(2)))                  // BININT2
            case 0x8A:                                                 // LONG1
                let count = try int(1)
                stack.append(.int(count == 0 ? 0 : try int(count, signed: true)))
            case 0x47:                                                 // BINFLOAT
                let data = try read(8)
                stack.append(.float(Double(bitPattern: data.reduce(0) { $0 << 8 | UInt64($1) })))
            case 0x58: stack.append(.string(String(decoding: try read(try int(4)), as: UTF8.self)))
            case 0x8C: stack.append(.string(String(decoding: try read(try int(1)), as: UTF8.self)))
            case 0x8D: stack.append(.string(String(decoding: try read(try int(8)), as: UTF8.self)))
            case 0x43: stack.append(.bytes(try read(try int(1))))      // SHORT_BINBYTES
            case 0x42: stack.append(.bytes(try read(try int(4))))      // BINBYTES
            case 0x63: let module = try line(), name = try line(); stack.append(.global("\(module).\(name)"))
            case 0x93:                                                 // STACK_GLOBAL
                guard case .string(let name) = try pop(), case .string(let module) = try pop() else { throw TorchCheckpoint.Failure("bad global") }
                stack.append(.global("\(module).\(name)"))
            case 0x71: memo[try int(1)] = stack.last                   // BINPUT
            case 0x72: memo[try int(4)] = stack.last                   // LONG_BINPUT
            case 0x94: memo[memo.count] = stack.last                   // MEMOIZE
            case 0x68, 0x6A:                                           // BINGET, LONG_BINGET
                let index = try int(code == 0x68 ? 1 : 4)
                guard let value = memo[index] else { throw TorchCheckpoint.Failure("missing memo") }
                stack.append(value)
            case 0x51:                                                 // BINPERSID
                guard case .tuple(let id) = try pop(), id.count >= 3, case .global(let type) = id[1], case .string(let key) = id[2] else {
                    throw TorchCheckpoint.Failure("bad storage reference")
                }
                stack.append(.storage(key: key, dtype: try Self.dtype(type)))
            case 0x52: let arguments = try pop(), callable = try pop(); stack.append(try reduce(callable, arguments))
            case 0x81: _ = try pop(); _ = try pop(); stack.append(.object) // NEWOBJ
            case 0x62: _ = try pop()                                   // BUILD keeps the object
            default: throw TorchCheckpoint.Failure(String(format: "unsupported pickle opcode 0x%02X", code))
            }
        }
    }
}
