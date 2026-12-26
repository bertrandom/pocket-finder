import CDisk
import FatCore
import Foundation

/// Owns the open volume and runs everything that touches it on one background queue.
final class CardSession: @unchecked Sendable {
    let disk: CardDisk
    private let queue = DispatchQueue(label: "card", qos: .userInitiated)
    private var volume: FatVolume?

    init(disk: CardDisk) { self.disk = disk }

    func open() async throws {
        try await onQueue {
            let path = "/dev/r" + self.disk.id
            // The exclusive lock matters: without it, any mount attempt (even one that's refused)
            // makes macOS cut off this handle.
            var fd = Darwin.open(path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
            if fd < 0, errno == EACCES || errno == EPERM { fd = cdisk_authopen(path, 0) } else if fd < 0 { fd = -errno }
            if fd == -ECANCELED { throw Failure("macOS didn't grant access to the card. Either the request was declined or the card is busy; wait a few seconds and try again.") }
            if fd == -EBUSY || fd == -EWOULDBLOCK { throw Failure("The card is busy; macOS may still be trying to mount it. Wait a few seconds and try again.") }
            guard fd >= 0 else { throw FatError.io("opening the card", -fd) }
            self.volume = try FatVolume(device: BlockDevice(fd: fd))
        }
    }

    func close() async { try? await onQueue { self.volume = nil } }

    func run<T>(_ body: @escaping (FatVolume) throws -> T) async throws -> T {
        try await onQueue {
            guard let v = self.volume else { throw Failure("The card isn't connected.") }
            return try body(v)
        }
    }

    /// Like `run`, and leaves the card tidy afterwards even if `body` stops part-way.
    func change<T>(_ body: @escaping (FatVolume) throws -> T) async throws -> T {
        try await run { v in
            let result = Result { try body(v) }
            let finish = Result { try v.finish() }
            let value = try result.get()
            try finish.get()
            return value
        }
    }

    private func onQueue<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { k in queue.async { k.resume(with: Result(catching: body)) } }
    }
}

/// Progress of one copy, reported from the card queue and shown in the status bar.
final class Transfer: ObservableObject, @unchecked Sendable {
    let title: String
    @Published private(set) var fraction = 0.0
    @Published private(set) var detail = "Preparing…"

    private let lock = NSLock()
    private var cancelFlag = false
    private var total: Int64 = 0, done: Int64 = 0
    private var file = "", start = Date(), lastReport = Date.distantPast

    init(title: String) { self.title = title }

    func cancel() { lock.withLock { cancelFlag = true } }
    func check() throws { if lock.withLock({ cancelFlag }) { throw FatError.cancelled } }

    func begin(total: Int64) { self.total = total; start = Date() }
    func startFile(_ name: String) { file = name; report(force: false) }
    func advance(_ n: Int) { done += Int64(n); report(force: false) }

    private func report(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) > 0.15 else { return }
        lastReport = now
        let f = ByteCountFormatter()
        var text = "\(file) — \(f.string(fromByteCount: done)) of \(f.string(fromByteCount: total))"
        let elapsed = now.timeIntervalSince(start)
        if elapsed > 2, done > 0 {
            let left = Double(total - done) / (Double(done) / elapsed)
            text += ", \(f.string(fromByteCount: Int64(Double(done) / elapsed)))/s"
            let t = DateComponentsFormatter()
            t.unitsStyle = .abbreviated; t.maximumUnitCount = 2
            if let s = t.string(from: max(1, left)) { text += ", \(s) left" }
        }
        let fraction = total > 0 ? Double(done) / Double(total) : 0
        DispatchQueue.main.async { self.fraction = min(1, fraction); self.detail = text }
    }
}

enum ConflictPolicy {
    case replace, replaceChanged, skip

    func copies(exists: Bool, unchanged: Bool) -> Bool {
        !exists || self == .replace || (self == .replaceChanged && !unchanged)
    }
}

struct Conflict { let name: String; let unchanged: Bool }

/// Guesses whether two files are the same without reading them, which would take as long as copying.
enum Unchanged {
    /// `cardPath` is the file's path on the card, from the top.
    static func check(cardPath: [String], sizes: (Int64, Int64), dates: (Date?, Date?)) -> Bool {
        guard sizes.0 == sizes.1, let a = dates.0, let b = dates.1 else { return false }
        let top = cardPath.first.map(FatName.key), gap = abs(a.timeIntervalSince(b))
        func isTop(_ name: String) -> Bool { FatName.key(name) == top }
        // These can keep their size when they change, so only the date gives them away. The Pocket updates it.
        if isTop("Saves") || isTop("Memories") { return gap <= 2 }
        // Not known for whatever else is worth backing up.
        if BackupSettings.items.contains(where: isTop) { return false }
        // FAT rounds to 2 seconds, and its local times are ambiguous for an hour when clocks go back.
        return gap <= 2 || abs(gap - 3600) <= 2
    }
}

// MARK: Mac → card

struct UploadPlan {
    struct Item { let source: URL; let path: [String]; let isDirectory: Bool; let size: Int64; let modified: Date; let exists: Bool; let unchanged: Bool }
    var items: [Item] = []
    var conflicts: [Conflict] {
        items.filter { $0.exists && !$0.isDirectory }.map { Conflict(name: $0.path.joined(separator: "/"), unchanged: $0.unchanged) }
    }

    static func isJunk(_ name: String) -> Bool {
        name.hasPrefix("._") || [".DS_Store", ".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems"].contains(name)
    }

    /// `cardPath` is where `dir` is on the card.
    init(sources: [URL], volume: FatVolume, into dir: UInt32, cardPath: [String], transfer: Transfer) throws {
        var seen: Set<String> = []
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        // `parent` is nil below folders that don't exist on the card yet.
        func add(_ url: URL, _ prefix: [String], _ parent: UInt32?) throws {
            try transfer.check()
            guard !Self.isJunk(url.lastPathComponent) else { return }
            let info = try url.resourceValues(forKeys: keys)
            let isDirectory = info.isDirectory ?? false
            guard isDirectory || info.isRegularFile == true else { return } // links, sockets…
            let name = try FatName.sanitize(url.lastPathComponent), path = prefix + [name]
            guard seen.insert(path.map(FatName.key).joined(separator: "/")).inserted else {
                throw Failure("Two of the items would both be called “\(path.joined(separator: "/"))” on the card. Rename one and try again.")
            }
            let old = try parent.flatMap { try volume.find(name, in: $0) }
            if let old, old.isDirectory != isDirectory {
                throw Failure("“\(name)” is a \(old.isDirectory ? "folder" : "file") on the card but a \(isDirectory ? "folder" : "file") on your Mac.")
            }
            let size = isDirectory ? 0 : Int64(info.fileSize ?? 0)
            if size > 0xFFFF_FFFF { throw FatError.tooLarge(name) }
            items.append(Item(source: url, path: path, isDirectory: isDirectory, size: size,
                              modified: info.contentModificationDate ?? Date(), exists: old != nil,
                              unchanged: old.map {
                                  Unchanged.check(cardPath: cardPath + path, sizes: (size, $0.size), dates: (info.contentModificationDate, $0.modified))
                              } ?? false))
            if isDirectory {
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
                    .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    try add(child, path, old?.cluster)
                }
            }
        }
        for s in sources { try add(s.resolvingSymlinksInPath(), [], dir) }
    }

    func run(on volume: FatVolume, into dir: UInt32, policy: ConflictPolicy, transfer: Transfer) throws {
        let work = items.filter { $0.isDirectory || policy.copies(exists: $0.exists, unchanged: $0.unchanged) }
        let total = work.reduce(0) { $0 + $1.size }
        // The recorded free space is only trustworthy if the card was cleanly unmounted.
        if !volume.wasDirty, let free = volume.freeSpace, total > free { throw FatError.noSpace(needed: total, free: free) }
        transfer.begin(total: total)
        var folders: [[String]: UInt32] = [[]: dir]
        for item in work {
            try transfer.check()
            let parent = folders[Array(item.path.dropLast())]!, name = item.path.last!
            if item.isDirectory { folders[item.path] = try volume.makeDirectory(name, in: parent); continue }
            transfer.startFile(name)
            let fd = Darwin.open(item.source.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure("“\(item.source.lastPathComponent)” couldn't be read: \(String(cString: strerror(errno))).") }
            defer { Darwin.close(fd) }
            try volume.write(name, in: parent, size: item.size, modified: item.modified) { buffer in
                try transfer.check()
                var at = 0
                while at < buffer.count {
                    let n = Darwin.read(fd, buffer.baseAddress! + at, buffer.count - at)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw FatError.sourceChanged(name) }
                    at += n
                }
                transfer.advance(buffer.count)
            }
        }
    }
}

// MARK: Card → Mac

struct DownloadPlan {
    struct Item { let name: String; let dir: UInt32; let target: URL; let isDirectory: Bool; let size: Int64; let modified: Date?; let exists: Bool; let unchanged: Bool }
    var items: [Item] = []
    var conflicts: [Conflict] {
        items.filter { $0.exists && !$0.isDirectory }.map { Conflict(name: $0.target.lastPathComponent, unchanged: $0.unchanged) }
    }

    /// `targets` pairs each entry of `dir` with where it should end up. `cardPath` is where `dir` is on the card.
    init(targets: [(Entry, URL)], in dir: UInt32, cardPath: [String] = [], volume: FatVolume, transfer: Transfer) throws {
        var visited: Set<UInt32> = []
        func add(_ e: Entry, _ dir: UInt32, _ parent: [String], _ target: URL) throws {
            try transfer.check()
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir)
            if exists, isDir.boolValue != e.isDirectory {
                throw Failure("“\(target.lastPathComponent)” already exists there and isn't the same kind of item.")
            }
            let path = parent + [e.name]
            var unchanged = false
            // A fresh URL, because a URL caches what it has already looked up.
            if exists, !e.isDirectory,
               let info = try? URL(fileURLWithPath: target.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                unchanged = Unchanged.check(cardPath: path, sizes: (e.size, Int64(info.fileSize ?? -1)), dates: (e.modified, info.contentModificationDate))
            }
            items.append(Item(name: e.name, dir: dir, target: target, isDirectory: e.isDirectory,
                              size: e.isDirectory ? 0 : e.size, modified: e.modified, exists: exists, unchanged: unchanged))
            if e.isDirectory {
                guard visited.insert(e.cluster).inserted else { throw FatError.corrupt("folders form a loop.") }
                for child in try volume.list(e.cluster) where !UploadPlan.isJunk(child.name) {
                    try add(child, e.cluster, path, target.appendingPathComponent(try Self.localName(child.name)))
                }
            }
        }
        for (e, target) in targets { try add(e, dir, cardPath, target) }
    }

    /// Names come from the card, so don't let a damaged one point outside the destination.
    static func localName(_ name: String) throws -> String {
        let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\0", with: "_")
        guard safe != ".", safe != "..", !safe.isEmpty else { throw FatError.badName(name) }
        return safe
    }

    func run(on volume: FatVolume, policy: ConflictPolicy, transfer: Transfer) throws {
        let work = items.filter { $0.isDirectory || policy.copies(exists: $0.exists, unchanged: $0.unchanged) }
        transfer.begin(total: work.reduce(0) { $0 + $1.size })
        for item in work {
            try transfer.check()
            if item.isDirectory {
                try FileManager.default.createDirectory(at: item.target, withIntermediateDirectories: true)
                continue
            }
            transfer.startFile(item.name)
            // Copy beside the target, then swap in, so a half-copied file never replaces a good one.
            let partial = item.target.deletingLastPathComponent().appendingPathComponent(".pocketfinder-\(UUID().uuidString)")
            let fd = Darwin.open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            func fail() -> Failure { Failure("“\(item.target.lastPathComponent)” couldn't be saved: \(String(cString: strerror(errno))).") }
            guard fd >= 0 else { throw fail() }
            do {
                defer { Darwin.close(fd) }
                try volume.read(item.name, in: item.dir) { data in
                    try transfer.check()
                    var at = 0
                    while at < data.count {
                        let n = Darwin.write(fd, data.baseAddress! + at, data.count - at)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { throw fail() }
                        at += n
                    }
                    transfer.advance(data.count)
                }
            } catch { unlink(partial.path); throw error }
            if let m = item.modified { try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: partial.path) }
            guard rename(partial.path, item.target.path) == 0 else { let e = fail(); unlink(partial.path); throw e }
        }
    }
}
