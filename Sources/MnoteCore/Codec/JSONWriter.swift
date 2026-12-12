// mnote — GPL-3.0-or-later.
import Foundation

/// Writes the Swift JSON tree built by RnoteEncode. Much faster than JSONSerialization on a large `[String: Any]`
/// (keys are fixed ASCII identifiers; string values are escaped by JSONSerialization).
enum JSONWriter {
    static func data(_ root: Any) -> Data {
        var s = ""
        s.reserveCapacity(1 << 22)
        write(root, &s)
        return Data(s.utf8)
    }

    private static func write(_ v: Any, _ s: inout String) {
        switch v {
        case let d as [String: Any]:
            s += "{"
            var first = true
            for (k, x) in d.sorted(by: { $0.key < $1.key }) { // sorted: deterministic output (OCR cache key)
                if !first { s += "," }
                first = false
                s += "\""; s += k; s += "\":"
                write(x, &s)
            }
            s += "}"
        case let a as [Double]: // points, affines
            s += "["
            for (i, x) in a.enumerated() { if i > 0 { s += "," }; s += x.isFinite ? x.description : "0" }
            s += "]"
        case let a as [Any]:
            s += "["
            for (i, x) in a.enumerated() { if i > 0 { s += "," }; write(x, &s) }
            s += "]"
        case let str as String:
            let q = try? JSONSerialization.data(withJSONObject: str, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            s += String(decoding: q ?? Data("\"\"".utf8), as: UTF8.self)
        case let x as Double: s += x.isFinite ? x.description : "0"
        case let b as Bool: s += b ? "true" : "false"
        case let i as Int: s += String(i)
        case let u as UInt64: s += String(u)
        default: s += "null" // NSNull
        }
    }
}
