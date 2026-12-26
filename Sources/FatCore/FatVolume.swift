import Foundation

/// A FAT32 file system accessed directly through a raw device. Not thread-safe: use from one queue.
///
/// Writes are ordered so that being interrupted never damages existing files: data goes to
/// unused clusters first, then the allocation table, then the directory entry that makes it
/// visible. The worst an unplugged cable leaves behind is some unreferenced space.
///
/// The Pocket's USB link moves about 1 MB/s, so the allocation table (tens of MB on a large
/// card) is read in pages on demand and free space comes from the volume's own counter.
public final class FatVolume {
    private let device: BlockDevice
    private let sectorSize: Int
    public let clusterSize: Int
    private let fatStart: Int64
    private let fatBytes: Int
    private let fatCopies: Int
    private let dataStart: Int64
    private let maxCluster: UInt32
    private let infoSector: Int
    public let root: UInt32

    private var fat: [UInt32]
    private var loadedPages: Set<Int> = []
    private var dirtyFatSectors: Set<Int> = []
    private var freeClusters: Int?
    private var nextFree: UInt32 = 2
    private var directories: [UInt32: Directory] = [:]
    private var broken = false
    private var sessionOpen = false

    /// The card was not cleanly unmounted last time.
    public private(set) var wasDirty = false

    /// As recorded on the card; nil if it doesn't say.
    public var freeSpace: Int64? { freeClusters.map { Int64($0) * Int64(clusterSize) } }
    public var capacity: Int64 { Int64(maxCluster - 1) * Int64(clusterSize) }

    private static let cleanBit: UInt32 = 0x0800_0000
    private static let endOfChain: UInt32 = 0x0FFF_FFFF
    private static let chunk = 128 * 1024
    private static let fatPage = 32 * 1024

    // MARK: Opening

    public init(device: BlockDevice) throws {
        self.device = device
        var boot = [UInt8](repeating: 0, count: max(512, device.blockSize))
        try boot.withUnsafeMutableBytes { try device.read(at: 0, into: $0, "reading the boot sector") }
        func b16(_ o: Int) -> Int { Int(boot[o]) | Int(boot[o + 1]) << 8 }
        func b32(_ o: Int) -> Int { b16(o) | b16(o + 2) << 16 }

        if String(decoding: boot[3..<8], as: UTF8.self) == "EXFAT" {
            throw FatError.unsupported("This card is formatted as exFAT; only FAT32 is supported.")
        }
        let notFat = FatError.unsupported("This doesn't look like a FAT32 volume.")
        sectorSize = b16(11)
        let perCluster = Int(boot[13]), reserved = b16(14), sectors = b32(32), fatSectors = b32(36)
        fatCopies = Int(boot[16])
        guard boot[510] == 0x55, boot[511] == 0xAA,
              [512, 1024, 2048, 4096].contains(sectorSize), sectorSize % device.blockSize == 0,
              perCluster > 0, perCluster & (perCluster - 1) == 0,
              reserved > 0, (1...4).contains(fatCopies),
              b16(17) == 0, b16(19) == 0, b16(22) == 0, fatSectors > 0, b16(42) == 0
        else { throw notFat }
        guard b16(40) & 0x80 == 0 else {
            throw FatError.unsupported("This card uses FAT32 without FAT mirroring, which isn't supported.")
        }
        clusterSize = perCluster * sectorSize
        fatStart = Int64(reserved * sectorSize)
        fatBytes = fatSectors * sectorSize
        let dataSector = reserved + fatCopies * fatSectors
        dataStart = Int64(dataSector * sectorSize)
        guard sectors > dataSector else { throw notFat }
        let count = (sectors - dataSector) / perCluster
        guard Int64(sectors) * Int64(sectorSize) <= device.size else {
            throw FatError.corrupt("it claims to be larger than the card.")
        }
        guard count >= 65525, (count + 2) * 4 <= fatBytes, count < 0x0FFF_FFF5 else { throw notFat }
        maxCluster = UInt32(count + 1)
        root = UInt32(b32(44))
        guard root >= 2, root <= maxCluster else { throw FatError.corrupt("bad root folder location.") }
        infoSector = (1..<reserved).contains(b16(48)) ? b16(48) : 0

        fat = [UInt32](repeating: 0, count: fatBytes / 4)
        try loadFat(1)
        wasDirty = fat[1] & Self.cleanBit == 0
        if let info = try readInfo() {
            let hint = info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 492, as: UInt32.self) }
            if hint >= 2, hint <= maxCluster { nextFree = hint }
            let free = info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 488, as: UInt32.self) }
            if free <= count { freeClusters = Int(free) }
        }
        _ = try directory(root)
    }

    private func readInfo() throws -> [UInt8]? {
        guard infoSector > 0 else { return nil }
        var s = [UInt8](repeating: 0, count: sectorSize)
        try s.withUnsafeMutableBytes { try device.read(at: Int64(infoSector * sectorSize), into: $0, "reading volume info") }
        let valid = s[0..<4].elementsEqual("RRaA".utf8) && s[484..<488].elementsEqual("rrAa".utf8)
        return valid ? s : nil
    }

    /// Throws if the device can no longer be read at all.
    public func checkAccess() throws {
        var sector = [UInt8](repeating: 0, count: sectorSize)
        try sector.withUnsafeMutableBytes { try device.read(at: 0, into: $0, "checking the card") }
    }

    // MARK: Browsing

    public func list(_ dir: UInt32) throws -> [Entry] { Array(try directory(dir).entries.values) }

    public func find(_ name: String, in dir: UInt32) throws -> Entry? {
        try directory(dir).entries[FatName.key(name)]
    }

    private func existing(_ name: String, in dir: UInt32) throws -> Entry {
        guard let e = try find(name, in: dir) else { throw FatError.notFound(name) }
        return e
    }

    /// Streams a file's contents.
    public func read(_ name: String, in dir: UInt32, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let e = try existing(name, in: dir)
        guard !e.isDirectory else { throw FatError.notFound(name) }
        var left = Int(e.size)
        guard left > 0 else { return }
        let clusters = try chain(e.cluster)
        guard clusters.count * clusterSize >= left else {
            throw FatError.corrupt("“\(name)” is shorter than its listed size.")
        }
        var buffer = [UInt8](repeating: 0, count: max(Self.chunk, clusterSize))
        for (offset, length) in extents(clusters) where left > 0 {
            let want = min(length, roundUp(left, sectorSize))
            try buffer.withUnsafeMutableBytes { raw in
                try device.read(at: offset, into: UnsafeMutableRawBufferPointer(rebasing: raw[0..<want]), "reading “\(name)”")
                try body(UnsafeRawBufferPointer(rebasing: raw[0..<min(want, left)]))
            }
            left -= min(want, left)
        }
    }

    // MARK: Changing

    /// Creates or replaces a file. `fill` must fill the buffer it is given completely; throwing
    /// from it abandons the copy and leaves the card as it was.
    public func write(_ name: String, in dir: UInt32, size: Int64, modified: Date,
                      fill: (UnsafeMutableRawBufferPointer) throws -> Void) throws {
        let name = try FatName.sanitize(name)
        guard size <= 0xFFFF_FFFF else { throw FatError.tooLarge(name) }
        let d = try directory(dir)
        let old = try find(name, in: dir)
        if let old, old.isDirectory { throw FatError.exists(name) }

        let oldChain = try old.map { $0.cluster == 0 ? [] : try chain($0.cluster) } ?? []
        try begin()
        if old == nil { try makeRoom(in: d, for: name) }
        let clusters = try allocate((Int(size) + clusterSize - 1) / clusterSize)
        do {
            var left = Int(size)
            var buffer = [UInt8](repeating: 0, count: max(Self.chunk, clusterSize))
            for (offset, room) in extents(clusters) {
                let used = min(room, left)
                let length = roundUp(used, sectorSize)
                try buffer.withUnsafeMutableBytes { raw in
                    try fill(UnsafeMutableRawBufferPointer(rebasing: raw[0..<used]))
                    raw[used..<length].initializeMemory(as: UInt8.self, repeating: 0)
                    try device.write(at: offset, from: UnsafeRawBufferPointer(rebasing: raw[0..<length]), "writing “\(name)”")
                }
                left -= used
            }
        } catch {
            free(clusters) // Only ever allocated in memory.
            throw error
        }
        let first = clusters.first ?? 0
        try metadata {
            if let old {
                try flushFat()
                // One sector write switches the entry from the old contents to the new.
                try store(d, d.updateContents(old, cluster: first, size: UInt32(size), modified: modified))
                free(oldChain)
                try flushFat()
            } else {
                try flushFat()
                try add(d, name: name) { d.record(name: name, attr: 0x20, cluster: first, size: UInt32(size), modified: modified) }
            }
        }
    }

    /// Creates a folder, or returns the existing one of that name.
    @discardableResult
    public func makeDirectory(_ name: String, in dir: UInt32) throws -> UInt32 {
        let name = try FatName.sanitize(name)
        let d = try directory(dir)
        if let e = try find(name, in: dir) {
            guard e.isDirectory else { throw FatError.exists(name) }
            return e.cluster
        }
        try begin()
        try makeRoom(in: d, for: name)
        let cluster = try allocate(1)[0]
        var bytes = [UInt8](repeating: 0, count: clusterSize)
        let now = Date()
        for (i, target) in [cluster, dir == root ? 0 : dir].enumerated() {
            let o = i * 32
            for k in 0..<11 { bytes[o + k] = k <= i ? UInt8(ascii: ".") : 0x20 }
            bytes[o + 11] = 0x10
            Directory.setContents(&bytes, at: o, cluster: target, size: 0, modified: now)
        }
        do {
            try bytes.withUnsafeBytes { try device.write(at: position(cluster), from: $0, "creating “\(name)”") }
        } catch {
            free([cluster])
            throw error
        }
        try metadata {
            try flushFat()
            try add(d, name: name) { d.record(name: name, attr: 0x10, cluster: cluster, size: 0, modified: now) }
        }
        return cluster
    }

    /// Deletes a file, or a folder and everything in it.
    public func remove(_ name: String, in dir: UInt32) throws {
        let e = try existing(name, in: dir)
        let d = try directory(dir)
        var chains: [[UInt32]] = [], folders: Set<UInt32> = []
        // Read the whole tree first so a damaged one is refused before anything changes.
        func collect(_ e: Entry) throws {
            guard e.cluster != 0 else { return }
            if e.isDirectory {
                guard e.cluster != root, folders.insert(e.cluster).inserted else { throw FatError.corrupt("folders form a loop.") }
                for child in try list(e.cluster) { try collect(child) }
            }
            chains.append(try chain(e.cluster))
        }
        try collect(e)
        try begin()
        try metadata {
            try store(d, d.erase(e), order: .erasing)
            chains.forEach(free)
            folders.forEach { directories[$0] = nil }
            try flushFat()
        }
    }

    public func rename(_ name: String, to newName: String, in dir: UInt32) throws {
        let newName = try FatName.sanitize(newName)
        let e = try existing(name, in: dir)
        let d = try directory(dir)
        if newName == e.name { return }
        if FatName.key(newName) != FatName.key(name), try find(newName, in: dir) != nil { throw FatError.exists(newName) }
        try begin()
        try makeRoom(in: d, for: newName)
        try metadata {
            let template = Array(d.bytes[e.lastSlot * 32..<(e.lastSlot + 1) * 32])
            // Add before erasing, so an interruption leaves two names rather than none.
            try add(d, name: newName) {
                d.record(name: newName, attr: 0, cluster: 0, size: 0, modified: Date(), template: template)
            }
            try store(d, d.erase(e), order: .erasing)
            if FatName.key(newName) == FatName.key(name) { d.parse() }
        }
    }

    /// Finishes a batch of changes: records free space, marks the volume clean, flushes the drive.
    public func finish() throws {
        guard sessionOpen, !broken else { return }
        try metadata {
            if var info = try readInfo() {
                info.withUnsafeMutableBytes {
                    $0.storeBytes(of: freeClusters.map(UInt32.init) ?? 0xFFFF_FFFF, toByteOffset: 488, as: UInt32.self)
                    $0.storeBytes(of: nextFree, toByteOffset: 492, as: UInt32.self)
                }
                try info.withUnsafeBytes { try device.write(at: Int64(infoSector * sectorSize), from: $0, "updating volume info") }
            }
            try device.sync()
            if !wasDirty {
                fat[1] |= Self.cleanBit
                dirtyFatSectors.insert(0)
            }
            try flushFat()
            try device.sync()
        }
        sessionOpen = false
    }

    // MARK: Internals

    private func begin() throws {
        if broken { throw FatError.broken }
        guard !sessionOpen else { return }
        try metadata {
            fat[1] &= ~Self.cleanBit
            dirtyFatSectors.insert(0)
            try flushFat()
        }
        sessionOpen = true
    }

    /// If one of these writes fails, memory and card disagree, so refuse further changes.
    private func metadata(_ body: () throws -> Void) throws {
        do { try body() } catch { broken = true; throw error }
    }

    private func roundUp(_ n: Int, _ m: Int) -> Int { (n + m - 1) / m * m }

    private func position(_ cluster: UInt32) -> Int64 {
        precondition(cluster >= 2 && cluster <= maxCluster)
        return dataStart + Int64(cluster - 2) * Int64(clusterSize)
    }

    private func loadFat(_ c: UInt32) throws {
        let page = Int(c) * 4 / Self.fatPage
        guard !loadedPages.contains(page) else { return }
        let start = page * Self.fatPage, end = min(start + Self.fatPage, fatBytes)
        try fat.withUnsafeMutableBytes {
            try device.read(at: fatStart + Int64(start), into: UnsafeMutableRawBufferPointer(rebasing: $0[start..<end]),
                            "reading the allocation table")
        }
        loadedPages.insert(page)
    }

    private func next(_ c: UInt32) throws -> UInt32 {
        try loadFat(c)
        return fat[Int(c)] & 0x0FFF_FFFF
    }

    private func chain(_ first: UInt32) throws -> [UInt32] {
        var out: [UInt32] = [], c = first
        repeat {
            guard c >= 2, c <= maxCluster, out.count < Int(maxCluster) else {
                throw FatError.corrupt("a file's cluster chain is invalid.")
            }
            out.append(c)
            c = try next(c)
        } while c < 0x0FFF_FFF8
        return out
    }

    /// Byte ranges covering `clusters` in order, merging neighbours up to the I/O chunk size.
    private func extents(_ clusters: [UInt32]) -> [(offset: Int64, length: Int)] {
        let limit = max(1, Self.chunk / clusterSize)
        var out: [(offset: Int64, length: Int)] = [], i = 0
        while i < clusters.count {
            var n = 1
            while n < limit, i + n < clusters.count, clusters[i + n] == clusters[i] + UInt32(n) { n += 1 }
            out.append((position(clusters[i]), n * clusterSize))
            i += n
        }
        return out
    }

    /// Only for clusters whose page is loaded, which `chain` and `allocate` guarantee.
    private func setFat(_ c: UInt32, _ value: UInt32) {
        fat[Int(c)] = fat[Int(c)] & 0xF000_0000 | value
        dirtyFatSectors.insert(Int(c) * 4 / sectorSize)
    }

    /// Reserves clusters in memory. Searches onwards from the last allocation, which on a card
    /// that is mostly free means contiguous space and very little of the table to read.
    private func allocate(_ count: Int) throws -> [UInt32] {
        guard count > 0 else { return [] }
        var picked: [UInt32] = [], c = nextFree
        for _ in 2...maxCluster {
            if try next(c) == 0 {
                picked.append(c)
                if picked.count == count { break }
            }
            c = c == maxCluster ? 2 : c + 1
        }
        guard picked.count == count else {
            freeClusters = picked.count // Every entry has been looked at, so this is exact.
            throw FatError.noSpace(needed: Int64(count) * Int64(clusterSize), free: Int64(picked.count) * Int64(clusterSize))
        }
        for (i, c) in picked.enumerated() { setFat(c, i + 1 < count ? picked[i + 1] : Self.endOfChain) }
        freeClusters = freeClusters.map { max(0, $0 - count) }
        nextFree = picked.last! < maxCluster ? picked.last! + 1 : 2
        return picked
    }

    private func free(_ clusters: [UInt32]) {
        for c in clusters where fat[Int(c)] & 0x0FFF_FFFF != 0 {
            setFat(c, 0)
            freeClusters = freeClusters.map { min($0 + 1, Int(maxCluster) - 1) }
        }
    }

    private func flushFat() throws {
        let sectors = dirtyFatSectors.sorted()
        var i = 0
        while i < sectors.count {
            var n = 1
            while i + n < sectors.count, sectors[i + n] == sectors[i] + n, (n + 1) * sectorSize <= Self.chunk { n += 1 }
            let range = sectors[i] * sectorSize..<(sectors[i] + n) * sectorSize
            try fat.withUnsafeBytes { raw in
                for copy in 0..<fatCopies {
                    try device.write(at: fatStart + Int64(copy * fatBytes + range.lowerBound),
                                     from: UnsafeRawBufferPointer(rebasing: raw[range]), "updating the allocation table")
                }
            }
            i += n
        }
        dirtyFatSectors.removeAll()
    }

    private func directory(_ cluster: UInt32) throws -> Directory {
        if let d = directories[cluster] { return d }
        let clusters = try chain(cluster)
        guard clusters.count * clusterSize <= max(65536 * 32, clusterSize) else { throw FatError.corrupt("a folder is impossibly large.") }
        var bytes = [UInt8](repeating: 0, count: clusters.count * clusterSize)
        // Everything after the end marker is unused, so stop there and treat the rest as zeros.
        let step = min(clusterSize, max(8192, sectorSize))
        reading: for (i, c) in clusters.enumerated() {
            for o in stride(from: 0, to: clusterSize, by: step) {
                let at = i * clusterSize + o
                try bytes.withUnsafeMutableBytes {
                    try device.read(at: position(c) + Int64(o), into: UnsafeMutableRawBufferPointer(rebasing: $0[at..<at + step]), "reading a folder")
                }
                if stride(from: at, to: at + step, by: 32).contains(where: { bytes[$0] == 0 }) { break reading }
            }
        }
        let d = Directory(cluster: cluster, clusters: clusters, bytes: bytes)
        directories[cluster] = d
        return d
    }

    /// Grows a folder if needed, before anything else is touched, so `add` can't run out of space.
    private func makeRoom(in d: Directory, for name: String) throws {
        let slots = (name.utf16.count + 12) / 13 + 1
        while d.freeRun(slots) == nil {
            guard (d.clusters.count + 1) * clusterSize <= 65536 * 32 else {
                throw FatError.unsupported("That folder has reached FAT32's limit on the number of files.")
            }
            let new = try allocate(1)[0]
            let zeros = [UInt8](repeating: 0, count: clusterSize)
            try metadata {
                try zeros.withUnsafeBytes { try device.write(at: position(new), from: $0, "enlarging a folder") }
                // The new cluster's end mark must be on the card before anything links to it.
                try flushFat()
                setFat(d.clusters.last!, new)
                try flushFat()
            }
            d.clusters.append(new)
            d.bytes += zeros
        }
    }

    private func add(_ d: Directory, name: String, record: () -> [UInt8]) throws {
        let bytes = record()
        guard let slot = d.freeRun(bytes.count / 32) else { preconditionFailure("makeRoom not called") }
        let oldEnd = d.end * 32 / sectorSize
        try store(d, d.place(bytes, at: slot, name: name), order: .adding(oldEnd: oldEnd))
    }

    private enum StoreOrder {
        /// Short entry (last) first, so a half-erased long name never exposes the file's alias.
        case erasing
        /// Sectors past the old end marker are invisible until the marker's own sector is
        /// replaced, so they go first. The rest go forwards, leaving the short entry for last.
        case adding(oldEnd: Int)
        case forwards
    }

    /// Writes the sectors covering `range` of a directory back to the card.
    private func store(_ d: Directory, _ range: Range<Int>, order: StoreOrder = .forwards) throws {
        var sectors = Array(range.lowerBound / sectorSize...(range.upperBound - 1) / sectorSize)
        switch order {
        case .erasing: sectors.reverse()
        case .adding(let oldEnd): sectors = sectors.filter { $0 > oldEnd } + sectors.filter { $0 <= oldEnd }
        case .forwards: break
        }
        for s in sectors {
            let o = s * sectorSize
            let at = position(d.clusters[o / clusterSize]) + Int64(o % clusterSize)
            try d.bytes.withUnsafeBytes {
                try device.write(at: at, from: UnsafeRawBufferPointer(rebasing: $0[o..<o + sectorSize]), "updating a folder")
            }
        }
    }
}
