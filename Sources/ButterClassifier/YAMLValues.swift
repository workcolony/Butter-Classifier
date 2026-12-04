import Foundation

enum YAMLValues {
    static func double(_ value: Any?) -> Double? {
        switch value {
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func doubleArray(_ value: Any?) -> [Double] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { double($0) }
    }

    /// Keeps only the top-level `key:` blocks named in `keys` from block-style YAML (as written
    /// by PyYAML and the lite engine), so Yams parses kilobytes instead of a multi-MB sidecar.
    /// A block runs from its column-0 key line until the next column-0 key line.
    static func keepingTopLevelKeys(_ keys: Set<String>, in data: Data) -> String {
        var out = [UInt8]()
        out.reserveCapacity(min(data.count, 256 * 1024))
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var start = 0
            var keep = false
            while start < count {
                var end = start
                while end < count && bytes[end] != 0x0A { end += 1 }
                let first = bytes[start]
                let isKeyLine = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || first == 0x5F
                if isKeyLine {
                    var k = start
                    while k < end && bytes[k] != 0x3A { k += 1 }
                    let key = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<k]), as: UTF8.self)
                    keep = keys.contains(key)
                }
                if keep {
                    out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[start..<min(end + 1, count)]))
                    if end >= count { out.append(0x0A) }
                }
                start = end + 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
