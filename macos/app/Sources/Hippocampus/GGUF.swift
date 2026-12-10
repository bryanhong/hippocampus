import Foundation

/// Rewrites Ollama's embeddinggemma GGUF with the labels llama.cpp expects:
/// architecture gemma3 -> gemma-embedding (every "gemma3." key renamed),
/// tensors dense.0/dense.1 -> dense_2/dense_3, and the four dense_*_feat_*
/// sizes llama.cpp checks. Metadata values and tensor bytes are copied
/// unchanged, in the order and padding gguf-py's GGUFWriter uses, so the
/// output is byte for byte what macos/llama/relabel.py writes (ModelStore
/// checks its sha256).
enum GGUF {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let oldArch = "gemma3"
    private static let newArch = "gemma-embedding"
    private static let renameTensors = ["dense.0.weight": "dense_2.weight", "dense.1.weight": "dense_3.weight"]
    private static let addUInt32: [(String, UInt32)] = [
        ("dense_2_feat_in", 768), ("dense_2_feat_out", 3072),
        ("dense_3_feat_in", 3072), ("dense_3_feat_out", 768),
    ]

    // GGUF value types.
    private static let tUInt32: UInt32 = 4, tString: UInt32 = 8, tArray: UInt32 = 9
    private static let fixedSize: [UInt32: Int] = [0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8]
    // Bytes per element of the tensor types this model uses: F32, F16, BF16.
    private static let tensorElementSize: [UInt32: Int] = [0: 4, 1: 2, 30: 2]

    private struct Tensor {
        let name: String
        let dims: [UInt64]
        let type: UInt32
        let offset: UInt64
        var nbytes: Int
    }

    static func relabel(from src: URL, to dst: URL) throws {
        let data = try Data(contentsOf: src, options: .alwaysMapped)
        var r = Reader(data: data)
        guard try r.bytes(4) == Data("GGUF".utf8) else { throw Failure(description: "not a GGUF file") }
        let version = try r.u32()
        guard version == 3 else { throw Failure(description: "GGUF version \(version), expected 3") }
        let nTensors = try r.u64()
        let nKV = try r.u64()

        var kvs: [(key: String, type: UInt32, value: Data)] = []
        var alignment = 32
        var arch: String?
        for _ in 0..<nKV {
            let key = try r.string()
            let type = try r.u32()
            let start = r.pos
            try r.skipValue(type)
            let value = data[start..<r.pos]
            if key == "general.architecture" {
                var v = Reader(data: Data(value))
                arch = try v.string()
                continue
            }
            if key == "general.alignment", type == tUInt32 {
                alignment = Int(value.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            }
            let renamed = key.hasPrefix(oldArch + ".") ? newArch + key.dropFirst(oldArch.count) : key
            kvs.append((renamed, type, Data(value)))
        }
        guard arch == oldArch else {
            throw Failure(description: "architecture is \(arch ?? "missing"), expected \(oldArch)")
        }

        var tensors: [Tensor] = []
        for _ in 0..<nTensors {
            let name = try r.string()
            let nDims = try r.u32()
            var dims: [UInt64] = []
            for _ in 0..<nDims { dims.append(try r.u64()) }
            let type = try r.u32()
            let offset = try r.u64()
            guard let size = tensorElementSize[type] else {
                throw Failure(description: "tensor \(name) has type \(type), which this relabeler doesn't size")
            }
            let count = dims.reduce(1, *)
            tensors.append(Tensor(name: name, dims: dims, type: type, offset: offset, nbytes: Int(count) * size))
        }
        let dataStart = pad(r.pos, alignment)

        // The new header: architecture first (GGUFWriter writes it from its
        // constructor), the other keys in their order, then the added sizes.
        var w = Data()
        w.append(Data("GGUF".utf8))
        w.append(le: UInt32(3))
        w.append(le: UInt64(tensors.count))
        w.append(le: UInt64(1 + kvs.count + addUInt32.count))
        w.appendString("general.architecture")
        w.append(le: tString)
        w.appendString(newArch)
        for kv in kvs {
            w.appendString(kv.key)
            w.append(le: kv.type)
            w.append(kv.value)
        }
        for (k, v) in addUInt32 {
            w.appendString("\(newArch).\(k)")
            w.append(le: tUInt32)
            w.append(le: v)
        }
        var offset = 0
        for t in tensors {
            w.appendString(renameTensors[t.name] ?? t.name)
            w.append(le: UInt32(t.dims.count))
            for d in t.dims { w.append(le: d) }
            w.append(le: t.type)
            w.append(le: UInt64(offset))
            offset += pad(t.nbytes, alignment)
        }
        w.append(Data(count: pad(w.count, alignment) - w.count))

        FileManager.default.createFile(atPath: dst.path(percentEncoded: false), contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }
        try out.write(contentsOf: w)
        for t in tensors {
            let start = dataStart + Int(t.offset)
            guard start + t.nbytes <= data.count else { throw Failure(description: "tensor \(t.name) runs past the end") }
            try out.write(contentsOf: data[start..<(start + t.nbytes)])
            let padding = pad(t.nbytes, alignment) - t.nbytes
            if padding > 0 { try out.write(contentsOf: Data(count: padding)) }
        }
    }

    private static func pad(_ n: Int, _ a: Int) -> Int { (n + a - 1) / a * a }

    private struct Reader {
        let data: Data
        var pos: Int

        init(data: Data) {
            self.data = data
            pos = data.startIndex
        }

        mutating func bytes(_ n: Int) throws -> Data {
            guard pos + n <= data.endIndex else { throw Failure(description: "unexpected end of file") }
            defer { pos += n }
            return data[pos..<(pos + n)]
        }

        mutating func u32() throws -> UInt32 { try bytes(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        mutating func u64() throws -> UInt64 { try bytes(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) } }

        mutating func string() throws -> String {
            let n = Int(try u64())
            return String(decoding: try bytes(n), as: UTF8.self)
        }

        mutating func skipValue(_ type: UInt32) throws {
            if let size = fixedSize[type] {
                _ = try bytes(size)
            } else if type == tString {
                _ = try bytes(Int(try u64()))
            } else if type == tArray {
                let elem = try u32()
                let count = try u64()
                if let size = fixedSize[elem] {
                    _ = try bytes(size * Int(count))
                } else {
                    for _ in 0..<count { try skipValue(elem) }
                }
            } else {
                throw Failure(description: "unknown GGUF value type \(type)")
            }
        }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(le value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendString(_ s: String) {
        let bytes = Data(s.utf8)
        append(le: UInt64(bytes.count))
        append(bytes)
    }
}
