import Foundation

public enum FatName {
    private static let codePage437 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
    private static let illegal = Set("\"*/:<>?\\|".unicodeScalars)
    private static let shortPunctuation = Set("!#$%&'()-@^_`{}~".utf8)

    /// The closest legal FAT name: reserved characters become "_", trailing dots and spaces go.
    public static func sanitize(_ name: String) throws -> String {
        var out = String.UnicodeScalarView()
        for s in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            out.append(s.value < 0x20 || s.value == 0x7F || illegal.contains(s) ? "_" : s)
        }
        while let last = out.last, last == "." || last == " " { out.removeLast() }
        while out.first == " " { out.removeFirst() }
        let result = String(out)
        guard !result.isEmpty, result.utf16.count <= 255 else { throw FatError.badName(name) }
        return result
    }

    /// Case-insensitive comparison key, using one-to-one case mapping like FAT does (so ß ≠ SS).
    public static func key(_ name: String) -> String {
        var out = String.UnicodeScalarView()
        for s in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            let up = s.properties.uppercaseMapping.unicodeScalars
            out.append(up.count == 1 ? up.first! : s)
        }
        return String(out)
    }

    /// The 11-byte on-disk form if `name` is already a plain uppercase 8.3 name.
    static func exactShort(_ name: String) -> [UInt8]? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, (1...8).contains(parts[0].utf8.count) else { return nil }
        if parts.count == 2, !(1...3).contains(parts[1].utf8.count) { return nil }
        guard parts.allSatisfy({ $0.utf8.allSatisfy(isShort) }) else { return nil }
        return pack(Array(parts[0].utf8), parts.count == 2 ? Array(parts[1].utf8) : [])
    }

    /// A unique 8.3 alias for a name that also gets a long-name record.
    static func alias(for name: String, taken: Set<[UInt8]>) -> [UInt8] {
        func squeeze(_ s: Substring) -> [UInt8] {
            s.unicodeScalars.filter { $0 != " " && $0 != "." }.map {
                let up = $0.isASCII ? UInt8($0.value) : UInt8(ascii: "_")
                let c = (0x61...0x7A).contains(up) ? up - 32 : up
                return isShort(c) ? c : UInt8(ascii: "_")
            }
        }
        let trimmed = name.drop { $0 == "." }
        var base = trimmed, ext: Substring = ""
        if let dot = trimmed.lastIndex(of: ".") {
            base = trimmed[..<dot]
            ext = trimmed[trimmed.index(after: dot)...]
        }
        let b = squeeze(base), e = Array(squeeze(ext).prefix(3))
        for n in 1...4 {
            let candidate = pack(Array(b.prefix(6)) + Array("~\(n)".utf8), e)
            if !taken.contains(candidate) { return candidate }
        }
        // Like Windows, switch to a hash so folders of similarly named files stay fast.
        var hash: UInt32 = 2166136261
        for u in name.utf16 { hash = (hash ^ UInt32(u)) &* 16777619 }
        while true {
            let hex = Array(String(format: "%04X", hash & 0xFFFF).utf8)
            for n in 1...9 {
                let candidate = pack(Array(b.prefix(2)) + hex + Array("~\(n)".utf8), e)
                if !taken.contains(candidate) { return candidate }
            }
            hash = hash &* 16777619 &+ 1
        }
    }

    private static func isShort(_ c: UInt8) -> Bool {
        (0x41...0x5A).contains(c) || (0x30...0x39).contains(c) || shortPunctuation.contains(c)
    }

    private static func pack(_ base: [UInt8], _ ext: [UInt8]) -> [UInt8] {
        base + [UInt8](repeating: 0x20, count: 8 - base.count) + ext + [UInt8](repeating: 0x20, count: 3 - ext.count)
    }

    static func checksum(_ short: [UInt8]) -> UInt8 {
        short.reduce(0) { (($0 & 1) << 7 | $0 >> 1) &+ $1 }
    }

    static func decodeShort(_ raw: [UInt8], caseFlags: UInt8) -> String {
        func text(_ bytes: ArraySlice<UInt8>, lower: Bool) -> String {
            var b = Array(bytes)
            while b.last == 0x20 { b.removeLast() }
            let s = String(data: Data(b), encoding: codePage437) ?? String(decoding: b, as: UTF8.self)
            return lower ? s.lowercased() : s
        }
        var r = raw
        if r[0] == 0x05 { r[0] = 0xE5 }
        let base = text(r[0..<8], lower: caseFlags & 0x08 != 0)
        let ext = text(r[8..<11], lower: caseFlags & 0x10 != 0)
        return ext.isEmpty ? base : base + "." + ext
    }
}

enum DosTime {
    static func encode(_ date: Date) -> (date: UInt16, time: UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard c.year! >= 1980 else { return (0x21, 0) }
        guard c.year! <= 2107 else { return (0xFF9F, 0xBF7D) }
        return (UInt16((c.year! - 1980) << 9 | c.month! << 5 | c.day!),
                UInt16(c.hour! << 11 | c.minute! << 5 | min(c.second!, 59) / 2))
    }

    static func decode(date: UInt16, time: UInt16) -> Date? {
        guard date != 0 else { return nil }
        var c = DateComponents()
        c.year = 1980 + Int(date >> 9); c.month = Int(date >> 5 & 15); c.day = Int(date & 31)
        c.hour = Int(time >> 11); c.minute = Int(time >> 5 & 63); c.second = Int(time & 31) * 2
        return Calendar(identifier: .gregorian).date(from: c)
    }
}
