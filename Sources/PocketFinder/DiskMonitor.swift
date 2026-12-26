import DiskArbitration
import Foundation

struct CardDisk: Identifiable, Equatable {
    let id: String // BSD name, e.g. disk7s1
    let name: String
    let size: Int64
    let isPocket: Bool
    let mountPoint: URL?
}

/// Watches for FAT cards, and stops macOS mounting the Pocket's while the app is running:
/// a mount attempt reads the whole allocation table, which saturates its USB link until
/// macOS gives up after 20 seconds.
@MainActor
final class DiskMonitor: ObservableObject {
    @Published private(set) var disks: [CardDisk] = []
    /// The disk the app has open; its mounting is always refused.
    var openDisk: String?

    private let session = DASessionCreate(kCFAllocatorDefault)!

    init() {
        let me = Unmanaged.passUnretained(self).toOpaque()
        // Callbacks arrive on the main run loop.
        DARegisterDiskAppearedCallback(session, nil, { disk, ctx in
            let m = Unmanaged<DiskMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { m.update(disk) }
        }, me)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, ctx in
            let m = Unmanaged<DiskMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { m.update(disk) }
        }, me)
        DARegisterDiskDisappearedCallback(session, nil, { disk, ctx in
            let m = Unmanaged<DiskMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { m.disks.removeAll { $0.id == DiskMonitor.bsdName(disk) } }
        }, me)
        DARegisterDiskMountApprovalCallback(session, nil, { disk, ctx in
            let m = Unmanaged<DiskMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            let refuse = MainActor.assumeIsolated {
                DiskMonitor.isPocket(disk) || (m.openDisk != nil && m.openDisk == DiskMonitor.bsdName(disk))
            }
            guard refuse else { return nil }
            return Unmanaged.passRetained(DADissenterCreate(
                kCFAllocatorDefault, DAReturn(kDAReturnExclusiveAccess), "In use by Pocket Finder" as CFString))
        }, me)
        DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    private nonisolated static func bsdName(_ disk: DADisk) -> String? {
        DADiskGetBSDName(disk).map { String(cString: $0) }
    }

    private nonisolated static func description(_ disk: DADisk) -> [CFString: Any] {
        DADiskCopyDescription(disk) as? [CFString: Any] ?? [:]
    }

    private nonisolated static func isPocket(_ disk: DADisk) -> Bool {
        let d = description(disk)
        let vendor = (d[kDADiskDescriptionDeviceVendorKey] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (d[kDADiskDescriptionDeviceModelKey] as? String ?? "").trimmingCharacters(in: .whitespaces)
        return vendor == "Analogue" && model.hasPrefix("Pocket")
    }

    private func update(_ disk: DADisk) {
        guard let id = Self.bsdName(disk) else { return }
        // While the app holds its lock, a mount attempt makes macOS forget what kind of volume
        // this is. Only real removal matters then.
        if id == openDisk, disks.contains(where: { $0.id == id }) { return }
        let d = Self.description(disk)
        disks.removeAll { $0.id == id }
        let efiPartition = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
        let content = d[kDADiskDescriptionMediaContentKey] as? String ?? ""
        // The volume kind can be missing after a failed probe, so go by partition type as well.
        guard (d[kDADiskDescriptionVolumeKindKey] as? String)?.hasPrefix("msdos") == true || content.hasSuffix("FAT_32"),
              content != efiPartition,
              d[kDADiskDescriptionDeviceInternalKey] as? Bool != true
                || d[kDADiskDescriptionMediaRemovableKey] as? Bool == true
        else { return }
        disks.append(CardDisk(
            id: id, name: d[kDADiskDescriptionVolumeNameKey] as? String ?? id,
            size: (d[kDADiskDescriptionMediaSizeKey] as? NSNumber)?.int64Value ?? 0,
            isPocket: Self.isPocket(disk), mountPoint: d[kDADiskDescriptionVolumePathKey] as? URL))
        disks.sort { ($0.isPocket ? 0 : 1, $0.id) < ($1.isPocket ? 0 : 1, $1.id) }
    }

    func unmount(_ id: String) async throws {
        try await request(id, "unmount") { DADiskUnmount($0, DADiskUnmountOptions(kDADiskUnmountOptionDefault), $1, $2) }
    }

    func eject(_ id: String) async throws {
        try await request(id, "eject") { disk, done, ctx in
            DADiskEject(DADiskCopyWholeDisk(disk) ?? disk, DADiskEjectOptions(kDADiskEjectOptionDefault), done, ctx)
        }
    }

    private final class Reply { let done: (String?) -> Void; init(_ d: @escaping (String?) -> Void) { done = d } }

    private func request(_ id: String, _ verb: String,
                         _ start: (DADisk, @escaping DADiskUnmountCallback, UnsafeMutableRawPointer) -> Void) async throws {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, id) else { return }
        let problem: String? = await withCheckedContinuation { k in
            let reply = Unmanaged.passRetained(Reply { k.resume(returning: $0) })
            start(disk, { _, dissenter, ctx in
                let reason = dissenter.map { DADissenterGetStatusString($0) as String? ?? "it is in use" }
                Unmanaged<Reply>.fromOpaque(ctx!).takeRetainedValue().done(reason)
            }, reply.toOpaque())
        }
        if let problem { throw Failure("macOS couldn't \(verb) the card: \(problem).") }
    }
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
