import CDisk
import Foundation

public enum FatError: LocalizedError {
    case io(String, Int32)
    case unsupported(String)
    case corrupt(String)
    case notFound(String)
    case exists(String)
    case noSpace(needed: Int64, free: Int64)
    case tooLarge(String)
    case badName(String)
    case sourceChanged(String)
    case broken
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .io(let what, let code):
            if code == ENXIO || code == ENODEV { return "The card was disconnected (while \(what))." }
            return "I/O error while \(what): \(String(cString: strerror(code)))"
        case .unsupported(let why): return why
        case .corrupt(let why): return "The card's file system looks damaged: \(why)"
        case .notFound(let name): return "“\(name)” isn't on the card any more."
        case .exists(let name): return "“\(name)” already exists on the card."
        case .noSpace(let needed, let free):
            let f = ByteCountFormatter()
            return "Not enough space on the card: \(f.string(fromByteCount: needed)) needed, \(f.string(fromByteCount: free)) free."
        case .tooLarge(let name): return "“\(name)” is 4 GB or larger, which FAT32 can't store."
        case .badName(let name): return "“\(name)” can't be used as a name on the card."
        case .sourceChanged(let name): return "“\(name)” changed while it was being copied."
        case .broken: return "An earlier write to the card failed part-way. Reconnect the card before changing anything else."
        case .cancelled: return "Cancelled."
        }
    }
}

/// Sector-aligned access to a raw disk (or an image file) through a file descriptor it owns.
public final class BlockDevice {
    private let fd: Int32
    public let size: Int64
    public let blockSize: Int
    public private(set) var bytesRead: Int64 = 0
    /// Test hook: once this many writes have succeeded, all further ones fail.
    public var writesBeforeFailure: Int?

    public init(fd: Int32) throws {
        self.fd = fd
        let size = cdisk_size(fd), block = cdisk_block_size(fd)
        guard size >= 0, block > 0 else {
            close(fd)
            throw FatError.io("opening the card", Int32(size < 0 ? -size : Int64(-block)))
        }
        self.size = size
        self.blockSize = Int(block)
    }

    deinit { close(fd) }

    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer, _ what: String) throws {
        bytesRead += Int64(buffer.count)
        try transfer(offset, buffer.count, what) { done in
            pread(fd, buffer.baseAddress! + done, buffer.count - done, offset + Int64(done))
        }
    }

    public func write(at offset: Int64, from buffer: UnsafeRawBufferPointer, _ what: String) throws {
        if let n = writesBeforeFailure {
            if n == 0 { throw FatError.io(what, ENXIO) }
            writesBeforeFailure = n - 1
        }
        try transfer(offset, buffer.count, what) { done in
            pwrite(fd, buffer.baseAddress! + done, buffer.count - done, offset + Int64(done))
        }
    }

    public func sync() throws {
        let r = cdisk_sync(fd)
        if r != 0 { throw FatError.io("flushing the card", -r) }
    }

    /// Both directions are idempotent, so transient errors from slow USB devices are retried.
    private func transfer(_ offset: Int64, _ count: Int, _ what: String, _ op: (Int) -> Int) throws {
        precondition(offset >= 0 && offset + Int64(count) <= size, "access outside the volume")
        precondition(offset % Int64(blockSize) == 0 && count % blockSize == 0, "unaligned access")
        var done = 0, attempts = 0
        while done < count {
            let n = op(done)
            if n > 0 { done += n; attempts = 0; continue }
            let code = n == 0 ? EIO : errno
            if code == EINTR { continue }
            attempts += 1
            let retryable = code == EIO || code == EBUSY || code == EAGAIN || code == ETIMEDOUT
            if !retryable || attempts > 3 { throw FatError.io(what, code) }
            Thread.sleep(forTimeInterval: 0.3 * Double(attempts))
        }
    }
}
