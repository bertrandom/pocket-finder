import AppKit
import FatCore
import SwiftUI

@MainActor
final class CardModel: ObservableObject {
    struct Folder: Equatable { let name: String; let cluster: UInt32 }

    let monitor = DiskMonitor()
    @Published private(set) var disk: CardDisk?
    @Published private(set) var isConnecting = false
    @Published private(set) var path: [Folder] = []
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var freeSpace: Int64?
    /// Names of the card's top-level folders, for Settings.
    @Published private(set) var rootFolders: [String] = []
    @Published private(set) var needsRepair = false
    @Published private(set) var transfer: Transfer?
    /// Short operations and queued drags; the window ignores input meanwhile.
    @Published private(set) var isBusy = false
    @Published var selection: Set<String> = [] { didSet { if selection != oldValue { notice = nil } } }
    /// Shown in the status bar until the selection changes or something else starts.
    @Published private(set) var notice: String?
    @Published var message: String?
    @AppStorage("showHidden") var showHidden = false { didSet { objectWillChange.send() } }

    init() { Clipboard.cleanUp() }

    private var session: CardSession?
    private var last: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private var pending = 0
    private var cancelGeneration = 0

    var isOpen: Bool { session != nil && !path.isEmpty }
    var isTransferring: Bool { transfer != nil }
    var visibleEntries: [Entry] { showHidden ? entries : entries.filter { !$0.isHidden } }
    var selectedEntries: [Entry] { visibleEntries.filter { selection.contains($0.name) } }
    /// The open folder's path on the card, without the card's own name.
    private var cardPath: [String] { path.dropFirst().map(\.name) }
    private var current: UInt32 { path.last?.cluster ?? 0 }

    // MARK: Connecting

    func connect(_ disk: CardDisk) async {
        guard !isConnecting, session == nil else { return }
        isConnecting = true
        defer { isConnecting = false }
        await closing?.value // A lost card may still be letting go of the disk.
        monitor.openDisk = disk.id
        do {
            if disk.mountPoint != nil { try await monitor.unmount(disk.id) }
            let s = CardSession(disk: disk)
            try await s.open()
            guard monitor.disks.contains(where: { $0.id == disk.id }) else { throw Failure("The card was disconnected.") }
            let (root, dirty) = try await s.run { ($0.root, $0.wasDirty) }
            session = s
            self.disk = disk
            needsRepair = dirty
            path = [Folder(name: disk.name, cluster: root)]
            await reload()
            rootFolders = entries.filter { $0.isDirectory && !$0.isHidden }.map(\.name)
        } catch {
            monitor.openDisk = nil
            message = error.localizedDescription
        }
    }

    func disksChanged() {
        guard let disk, !monitor.disks.contains(where: { $0.id == disk.id }) else { return }
        let interrupted = isTransferring
        transfer?.cancel()
        reset()
        if interrupted { message = "The card was disconnected during a copy. Files already on it are safe, but the one being copied wasn't finished." }
    }

    private func reset() {
        let s = session
        session = nil; disk = nil; path = []; entries = []; selection = []; freeSpace = nil; needsRepair = false; rootFolders = []
        cancelGeneration += 1
        monitor.openDisk = nil
        closing = Task { await s?.close() }
    }

    func eject() async {
        guard let disk, let session, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await session.close()
        do { try await monitor.eject(disk.id) } catch { message = error.localizedDescription }
        reset()
    }

    // MARK: Browsing

    func reload() async {
        guard let session else { return }
        let dir = current
        do {
            let (list, free) = try await session.run { (try $0.list(dir), $0.freeSpace) }
            guard self.session === session, dir == current else { return }
            entries = list
            freeSpace = free
            selection.formIntersection(list.map(\.name))
        } catch { report(error) }
    }

    func open(_ e: Entry) { if e.isDirectory { go(to: path + [Folder(name: e.name, cluster: e.cluster)]) } }
    func goUp() { if path.count > 1 { go(to: Array(path.dropLast())) } }

    func go(to newPath: [Folder]) {
        guard !isBusy, newPath != path else { return }
        let previous = path
        enqueue { [self] in
            guard let session else { return }
            let dir = newPath.last!.cluster
            do {
                entries = try await session.run { try $0.list(dir) }
                path = newPath
                selection = []
            } catch { path = previous; report(error) }
        }
    }

    // MARK: Changing

    func makeFolder(_ name: String) {
        change { [self] session, dir in
            try await session.change { v in
                if try v.find(FatName.sanitize(name), in: dir) != nil { throw FatError.exists(name) }
                try v.makeDirectory(name, in: dir)
            }
            selection = [(try? FatName.sanitize(name)) ?? name]
        }
    }

    func rename(_ e: Entry, to name: String) {
        change { [self] session, dir in
            try await session.change { try $0.rename(e.name, to: name, in: dir) }
            selection = [(try? FatName.sanitize(name)) ?? name]
        }
    }

    func delete(_ items: [Entry]) {
        change { session, dir in
            try await session.change { v in for e in items { try v.remove(e.name, in: dir) } }
        }
    }

    func upload(_ urls: [URL], into folder: Entry? = nil) {
        let cardPath = cardPath + (folder.map { [$0.name] } ?? [])
        change { [self] session, here in
            let dir = folder?.cluster ?? here
            let t = Transfer(title: "Copying to card")
            transfer = t
            let plan = try await session.run { try UploadPlan(sources: urls, volume: $0, into: dir, cardPath: cardPath, transfer: t) }
            guard let policy = askAbout(plan.conflicts, place: "on the card") else { return }
            try await session.change { try plan.run(on: $0, into: dir, policy: policy, transfer: t) }
            noteUnchanged(plan.conflicts, policy)
        }
    }

    func download(_ items: [Entry], to folder: URL) {
        change { [self] session, dir in
            let targets = try items.map { ($0, folder.appendingPathComponent(try DownloadPlan.localName($0.name))) }
            try await copyOut(targets, from: dir, session)
        }
    }

    func backUpSaves() {
        guard !isBusy else { return }
        let items = BackupSettings.items
        guard !items.isEmpty else { message = "No folders are chosen for backup. Pick some in Settings."; return }
        // Ask on first use, and again if the folder has gone (an unplugged drive, say).
        var parent = BackupSettings.folder
        if let p = parent, !FileManager.default.fileExists(atPath: p.path) { parent = nil }
        guard let parent = parent ?? BackupSettings.chooseFolder() else { return }
        change { [self] session, _ in
            let t = Transfer(title: "Backing up saves")
            transfer = t
            let b = try await session.run { try Backup.run(items: items, into: parent, volume: $0, transfer: t) }
            notice = "Backed up \(b.files) file\(b.files == 1 ? "" : "s") to “\(b.folder.lastPathComponent)”"
                + (b.missing.isEmpty ? "" : " (this card has no \(b.missing.joined(separator: " or ")) folder)")
        }
    }

    /// Fetches items so they can be pasted in Finder.
    func copyToClipboard(_ items: [Entry]) {
        change { [self] session, dir in
            let (folder, token) = try Clipboard.begin()
            defer { Clipboard.cleanUp() } // Also removes this download if it wasn't finished.
            let targets = try items.map { ($0, folder.appendingPathComponent(try DownloadPlan.localName($0.name))) }
            try await copyOut(targets, from: dir, session, title: "Copying to clipboard")
            guard Clipboard.finish(targets.map(\.1), token: token) else {
                notice = "Not copied: something else was copied in the meantime"
                return
            }
            notice = items.count == 1 ? "“\(items[0].name)” is ready to paste" : "\(items.count) items are ready to paste"
        }
    }

    /// Fulfils a drag to Finder, which has already chosen (and de-duplicated) the destination.
    func download(_ e: Entry, from dir: UInt32, toExactly url: URL, completion: @escaping (Error?) -> Void) {
        let generation = cancelGeneration
        enqueue { [self] in
            guard let session, generation == cancelGeneration else { completion(CocoaError(.userCancelled)); return }
            do {
                try await copyOut([(e, url)], from: dir, session)
                completion(nil)
            } catch {
                report(error)
                completion(error)
            }
            transfer = nil
        }
    }

    var currentFolderID: UInt32 { current }

    private func copyOut(_ targets: [(Entry, URL)], from dir: UInt32, _ session: CardSession,
                         title: String = "Copying to Mac") async throws {
        let t = Transfer(title: title), cardPath = cardPath
        transfer = t
        let plan = try await session.run { try DownloadPlan(targets: targets, in: dir, cardPath: cardPath, volume: $0, transfer: t) }
        guard let policy = askAbout(plan.conflicts, place: "in the destination") else { throw FatError.cancelled }
        try await session.run { try plan.run(on: $0, policy: policy, transfer: t) }
        noteUnchanged(plan.conflicts, policy)
    }

    func cancelTransfers() {
        cancelGeneration += 1
        transfer?.cancel()
    }

    private func change(_ body: @escaping (CardSession, UInt32) async throws -> Void) {
        guard !isBusy else { return }
        let dir = current
        enqueue { [self] in
            guard let session else { return }
            do { try await body(session, dir) } catch { report(error) }
            transfer = nil
            await reload()
        }
    }

    private func enqueue(_ body: @escaping () async -> Void) {
        let before = last
        notice = nil
        pending += 1
        isBusy = true
        last = Task {
            await before?.value
            await body()
            pending -= 1
            isBusy = pending > 0
        }
    }

    private func report(_ error: Error) {
        if case FatError.cancelled = error { return }
        guard let session else { return } // Disconnection has its own message.
        guard case FatError.io = error else { message = error.localizedDescription; return }
        Task {
            // Tell a bad spot on the card from having lost access to it altogether.
            if (try? await session.run { try $0.checkAccess() }) != nil { message = error.localizedDescription; return }
            guard self.session === session else { return }
            reset()
            message = "The connection to the card was lost. Files already on it are safe, but anything being copied wasn't finished. Open the card again to carry on."
        }
    }

    private func noteUnchanged(_ conflicts: [Conflict], _ policy: ConflictPolicy) {
        guard policy == .replaceChanged else { return }
        let n = conflicts.filter(\.unchanged).count
        notice = "Left \(n) unchanged file\(n == 1 ? "" : "s") alone"
    }

    /// nil means the user backed out.
    private func askAbout(_ conflicts: [Conflict], place: String) -> ConflictPolicy? {
        guard !conflicts.isEmpty else { return .replace }
        let total = conflicts.count, changed = conflicts.filter { !$0.unchanged }, same = total - changed.count
        let mixed = same > 0 && !changed.isEmpty
        func list(_ c: [Conflict]) -> String { c.prefix(6).map(\.name).joined(separator: "\n") + (c.count > 6 ? "\n…" : "") }
        let a = NSAlert()
        if total == 1 {
            a.messageText = "“\(conflicts[0].name)” already exists \(place)."
            if same == 1 { a.informativeText = "It looks unchanged: the size and date match." }
        } else {
            a.messageText = "\(total) files already exist \(place)."
            a.informativeText = mixed ? "\(same) look unchanged: their size and date match.\n\nChanged:\n" + list(changed)
                : (same > 0 ? "They all look unchanged: their size and date match.\n\n" : "") + list(conflicts)
        }
        var choices: [ConflictPolicy?] = []
        func add(_ title: String, _ policy: ConflictPolicy?) { a.addButton(withTitle: title); choices.append(policy) }
        // When they're all the same or all different, this would only repeat one of the others.
        if mixed { add("Replace Changed Only", .replaceChanged) }
        add(total == 1 ? "Replace" : "Replace All", .replace)
        add(total == 1 ? "Skip" : "Skip Existing", .skip)
        add("Cancel", nil)
        a.buttons.last!.keyEquivalent = "\u{1b}"
        let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(i) ? choices[i] : nil
    }
}
