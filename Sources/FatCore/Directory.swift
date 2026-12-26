import Foundation

public struct Entry: Hashable {
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modified: Date?
    public let isHidden: Bool
    /// First cluster; identifies a folder when passed back to `FatVolume`.
    public let cluster: UInt32

    // Position of the record in its directory: long-name slots followed by the short entry.
    let firstSlot: Int
    let lastSlot: Int
}

/// In-memory copy of one directory, kept in step with the card by `FatVolume`.
final class Directory {
    let cluster: UInt32
    var clusters: [UInt32]
    var bytes: [UInt8]
    private(set) var entries: [String: Entry] = [:]
    private(set) var shortNames: Set<[UInt8]> = []
    /// Index of the first never-used slot; everything from here on is free.
    private(set) var end = 0

    init(cluster: UInt32, clusters: [UInt32], bytes: [UInt8]) {
        self.cluster = cluster
        self.clusters = clusters
        self.bytes = bytes
        parse()
    }

    var slotCount: Int { bytes.count / 32 }

    func u16(_ o: Int) -> UInt16 { UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }

    func parse() {
        entries = [:]
        shortNames = []
        end = slotCount
        var units: [UInt16] = [], expected = 0, sum: UInt8 = 0, start = 0
        for i in 0..<slotCount {
            let o = i * 32
            if bytes[o] == 0 { end = i; break }
            if bytes[o] == 0xE5 { expected = 0; units = []; continue }
            let attr = bytes[o + 11]
            if attr & 0x3F == 0x0F {
                let seq = Int(bytes[o] & 0x1F)
                if bytes[o] & 0x40 != 0, seq > 0 {
                    units = []; sum = bytes[o + 13]; start = i; expected = seq
                }
                guard seq > 0, seq == expected, bytes[o + 13] == sum else { expected = 0; units = []; continue }
                let part = Self.lfnOffsets.map { u16(o + $0) }
                units = part + units
                expected -= 1
                // `expected` reaching 0 with units present means a complete name precedes the short entry.
                continue
            }
            defer { expected = 0; units = [] }
            let raw = Array(bytes[o..<o + 11])
            if attr & 0x08 != 0 { continue } // volume label
            if raw[0] == UInt8(ascii: ".") { continue } // "." and ".."
            shortNames.insert(raw)
            var name = FatName.decodeShort(raw, caseFlags: bytes[o + 12])
            var first = i
            if !units.isEmpty, expected == 0, FatName.checksum(raw) == sum {
                name = String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
                first = start
            }
            insert(name: name, first: first, last: i)
        }
    }

    private static let lfnOffsets = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]

    private func insert(name: String, first: Int, last: Int) {
        let o = last * 32
        entries[FatName.key(name)] = Entry(
            name: name, isDirectory: bytes[o + 11] & 0x10 != 0, size: Int64(u32(o + 28)),
            modified: DosTime.decode(date: u16(o + 24), time: u16(o + 22)),
            isHidden: bytes[o + 11] & 0x02 != 0 || name.hasPrefix("."),
            cluster: (UInt32(u16(o + 20)) << 16 | UInt32(u16(o + 26))) & 0x0FFF_FFFF,
            firstSlot: first, lastSlot: last)
    }

    /// Long-name slots plus short entry for a new item. `template` carries over an existing
    /// record's attributes and timestamps (for renames).
    func record(name: String, attr: UInt8, cluster: UInt32, size: UInt32, modified: Date,
                template: [UInt8]? = nil) -> [UInt8] {
        var short: [UInt8], long = false
        if let exact = FatName.exactShort(name), !shortNames.contains(exact) {
            short = exact
        } else {
            short = FatName.alias(for: name, taken: shortNames)
            long = true
        }
        var out: [UInt8] = []
        if long {
            var units = Array(name.utf16)
            let count = (units.count + 12) / 13
            if units.count % 13 != 0 { units.append(0) }
            units += [UInt16](repeating: 0xFFFF, count: count * 13 - units.count)
            let sum = FatName.checksum(short)
            for n in stride(from: count, through: 1, by: -1) {
                var slot = [UInt8](repeating: 0, count: 32)
                slot[0] = UInt8(n) | (n == count ? 0x40 : 0)
                slot[11] = 0x0F
                slot[13] = sum
                for (k, o) in Self.lfnOffsets.enumerated() {
                    let u = units[(n - 1) * 13 + k]
                    slot[o] = UInt8(u & 0xFF); slot[o + 1] = UInt8(u >> 8)
                }
                out += slot
            }
        }
        var entry = template ?? [UInt8](repeating: 0, count: 32)
        entry.replaceSubrange(0..<11, with: short)
        entry[12] = 0
        if template == nil {
            entry[11] = attr
            let now = DosTime.encode(Date())
            Self.put16(&entry, 14, now.time); Self.put16(&entry, 16, now.date); Self.put16(&entry, 18, now.date)
            Self.setContents(&entry, at: 0, cluster: cluster, size: size, modified: modified)
        }
        return out + entry
    }

    static func setContents(_ b: inout [UInt8], at o: Int, cluster: UInt32, size: UInt32, modified: Date) {
        let m = DosTime.encode(modified)
        put16(&b, o + 22, m.time); put16(&b, o + 24, m.date)
        put16(&b, o + 20, UInt16(cluster >> 16)); put16(&b, o + 26, UInt16(cluster & 0xFFFF))
        put16(&b, o + 28, UInt16(size & 0xFFFF)); put16(&b, o + 30, UInt16(size >> 16))
    }

    static func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) {
        b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8)
    }

    /// First run of `count` free slots, or nil if the directory has to grow.
    func freeRun(_ count: Int) -> Int? {
        var run = 0
        for i in 0..<slotCount {
            run = (i >= end || bytes[i * 32] == 0xE5) ? run + 1 : 0
            if run == count { return i - count + 1 }
        }
        return nil
    }

    /// Stores a record at `slot`; returns the changed byte range.
    func place(_ record: [UInt8], at slot: Int, name: String) -> Range<Int> {
        let count = record.count / 32
        bytes.replaceSubrange(slot * 32..<(slot + count) * 32, with: record)
        var upper = slot + count
        if upper > end {
            end = upper
            // Slots after the old end marker may hold stale data, so move the marker explicitly.
            if upper < slotCount { bytes[upper * 32] = 0; upper += 1 }
        }
        shortNames.insert(Array(record.suffix(32).prefix(11)))
        insert(name: name, first: slot, last: slot + count - 1)
        return slot * 32..<upper * 32
    }

    /// Marks an entry deleted; returns the changed byte range.
    func erase(_ e: Entry) -> Range<Int> {
        shortNames.remove(Array(bytes[e.lastSlot * 32..<e.lastSlot * 32 + 11]))
        for i in e.firstSlot...e.lastSlot { bytes[i * 32] = 0xE5 }
        entries[FatName.key(e.name)] = nil
        return e.firstSlot * 32..<(e.lastSlot + 1) * 32
    }

    func updateContents(_ e: Entry, cluster: UInt32, size: UInt32, modified: Date) -> Range<Int> {
        let o = e.lastSlot * 32
        Self.setContents(&bytes, at: o, cluster: cluster, size: size, modified: modified)
        insert(name: e.name, first: e.firstSlot, last: e.lastSlot)
        return o..<o + 32
    }
}
