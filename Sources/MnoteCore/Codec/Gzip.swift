// mnote — GPL-3.0-or-later.
import Compression
import Foundation

/// Minimal RFC 1952 gzip: multi-member reader, single-member writer. COMPRESSION_ZLIB is raw deflate.
enum Gzip {
    static func decompress(_ data: Data) throws -> Data {
        let src = [UInt8](data)
        var out = Data()
        var pos = 0
        while pos < src.count {
            guard src.count - pos >= 18, src[pos] == 0x1f, src[pos + 1] == 0x8b, src[pos + 2] == 8 else {
                if pos == 0 { throw RnoteFileError.notGzip }
                break // trailing garbage after a valid member
            }
            let flags = src[pos + 3]
            pos += 10
            if flags & 4 != 0 { pos += 2 + Int(src[pos]) + (Int(src[pos + 1]) << 8) } // FEXTRA
            for bit in [UInt8(8), 16] where flags & bit != 0 { // FNAME, FCOMMENT: zero-terminated
                while pos < src.count, src[pos] != 0 { pos += 1 }
                pos += 1
            }
            if flags & 2 != 0 { pos += 2 } // FHCRC
            guard pos < src.count else { throw RnoteFileError.malformed("truncated gzip header") }
            let start = out.count
            let fed = try run(COMPRESSION_STREAM_DECODE, src, from: pos, into: &out)
            // Compression reads ahead, so the member end is unknown: find the trailer (CRC32, ISIZE) matching what we inflated.
            let crc = crc32(out[start...]), size = UInt32(truncatingIfNeeded: out.count - start)
            guard let end = stride(from: min(fed, src.count - 8), through: pos, by: -1).first(where: { le32(src, $0) == crc && le32(src, $0 + 4) == size })
            else { throw RnoteFileError.malformed("gzip trailer mismatch") }
            pos = end + 8
        }
        return out
    }

    static func compress(_ data: Data) throws -> Data {
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff])
        _ = try run(COMPRESSION_STREAM_ENCODE, [UInt8](data), from: 0, into: &out)
        for v in [crc32(data), UInt32(truncatingIfNeeded: data.count)] {
            out.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) })
        }
        return out
    }

    private static func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }

    /// Runs a compression_stream over `src[from...]`; returns the offset up to which input was fed
    /// (an upper bound of the deflate stream's end when decoding).
    private static func run(_ op: compression_stream_operation, _ src: [UInt8], from: Int, into out: inout Data) throws -> Int {
        let bufSize = 1 << 16
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        let s = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { dst.deallocate(); s.deallocate() }
        guard compression_stream_init(s, op, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw RnoteFileError.malformed("deflate init failed") }
        defer { compression_stream_destroy(s) }
        let chunk = op == COMPRESSION_STREAM_DECODE ? 1 << 14 : Int.max
        return try src.withUnsafeBufferPointer { buf in
            var fed = from
            s.pointee.src_ptr = UnsafePointer(dst)
            s.pointee.src_size = 0
            while true {
                if s.pointee.src_size == 0, fed < src.count, let base = buf.baseAddress {
                    let n = min(chunk, src.count - fed)
                    s.pointee.src_ptr = base + fed
                    s.pointee.src_size = n
                    fed += n
                }
                s.pointee.dst_ptr = dst
                s.pointee.dst_size = bufSize
                let st = compression_stream_process(s, fed == src.count ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                out.append(dst, count: bufSize - s.pointee.dst_size)
                switch st {
                case COMPRESSION_STATUS_END: return fed
                case COMPRESSION_STATUS_OK: continue
                default: throw RnoteFileError.malformed("deflate failed")
                }
            }
        }
    }

    private static let table: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func crc32(_ d: Data) -> UInt32 {
        let t = table
        return d.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            var c = ~UInt32(0)
            var i = 0
            while i < p.count { c = t[Int((c ^ UInt32(p[i])) & 0xff)] ^ (c >> 8); i += 1 }
            return ~c
        }
    }
}
