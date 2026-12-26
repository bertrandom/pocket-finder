import AppKit
import SwiftUI

/// The Mac folder shown beside the card. Follows changes made by other apps.
@MainActor
final class LocalFolder: ObservableObject {
    @Published private(set) var url: URL
    @Published private(set) var rows: [FileRow] = []
    @Published private(set) var problem: String?
    @Published var selection: Set<String> = []

    private var watcher: DispatchSourceFileSystemObject?
    private var reloadTask: Task<Void, Never>?
    private static let key = "localFolder"

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let saved = UserDefaults.standard.string(forKey: Self.key).map { URL(fileURLWithPath: $0, isDirectory: true) }
        url = saved.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? home
        show(url)
    }

    var displayName: String { FileManager.default.displayName(atPath: url.path) }
    var ancestors: [URL] {
        var list = [url]
        while list.last!.path != "/" { list.append(list.last!.deletingLastPathComponent()) }
        return list
    }

    func visibleRows(hidden: Bool) -> [FileRow] { hidden ? rows : rows.filter { !$0.isHidden } }
    func selectedURLs(hidden: Bool) -> [URL] {
        visibleRows(hidden: hidden).filter { selection.contains($0.name) }.map { url.appendingPathComponent($0.name) }
    }

    func show(_ folder: URL) {
        url = folder.standardizedFileURL
        rows = []
        selection = []
        UserDefaults.standard.set(url.path, forKey: Self.key)
        watch()
        reload()
    }

    func goUp() { if url.path != "/" { show(url.deletingLastPathComponent()) } }

    func reload(after delay: Double = 0) {
        reloadTask?.cancel()
        let folder = url
        reloadTask = Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            if Task.isCancelled { return }
            let result = await Task.detached { Result { try Self.read(folder) } }.value
            if Task.isCancelled || folder != url { return }
            switch result {
            case .success(let list):
                if list != rows { rows = list }
                problem = nil
                let kept = selection.intersection(list.map(\.name))
                if kept != selection { selection = kept }
            case .failure(let e): rows = []; problem = e.localizedDescription
            }
        }
    }

    private nonisolated static func read(_ folder: URL) throws -> [FileRow] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).compactMap { u in
            guard let v = try? u.resourceValues(forKeys: keys) else { return nil }
            var isDirectory = v.isDirectory ?? false
            if v.isSymbolicLink == true {
                isDirectory = (try? u.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            }
            return FileRow(name: u.lastPathComponent, isDirectory: isDirectory, size: Int64(v.fileSize ?? 0),
                           modified: v.contentModificationDate, isHidden: v.isHidden ?? false)
        }
    }

    private func watch() {
        watcher?.cancel()
        watcher = nil
        let fd = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        w.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reload(after: 0.3) } }
        w.setCancelHandler { Darwin.close(fd) }
        w.resume()
        watcher = w
    }
}

/// The Mac's side of the window. Deliberately can't delete or rename: that's Finder's job.
@MainActor
final class LocalPane: Pane {
    let local: LocalFolder
    let model: CardModel

    init(local: LocalFolder, model: CardModel) { self.local = local; self.model = model }

    var rows: [FileRow] { local.visibleRows(hidden: model.showHidden) }
    var selection: Set<String> { get { local.selection } set { local.selection = newValue } }
    var takesFocus: Bool { false }
    private var picked: [URL] { local.selectedURLs(hidden: model.showHidden) }

    func open(_ row: FileRow) {
        if row.isDirectory { local.show(local.url.appendingPathComponent(row.name).resolvingSymlinksInPath()) }
    }
    func goUp() { local.goUp() }

    var canCopy: Bool { !picked.isEmpty }
    func copy() { Clipboard.write(picked) }
    var canPaste: Bool { Clipboard.hasFiles }

    func paste() {
        let files = Clipboard.files, folder = local.url
        Task {
            let problem: String? = await Task.detached {
                do {
                    for f in files { try FileManager.default.copyItem(at: f, to: Self.free(f.lastPathComponent, in: folder)) }
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let problem { model.message = problem }
            local.reload()
        }
    }

    /// `name` in `folder`, numbered if that's taken.
    private nonisolated static func free(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = folder.appendingPathComponent(name), n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        return url
    }

    func menu(onSelection: Bool) -> [PaneMenuItem] {
        guard onSelection else {
            return (canPaste ? [PaneMenuItem(title: "Paste") { self.paste() }] : [])
                + [PaneMenuItem(title: "Open in Finder") { NSWorkspace.shared.open(self.local.url) }]
        }
        let urls = picked
        var items: [PaneMenuItem] = []
        if model.isOpen, !model.isBusy { items.append(PaneMenuItem(title: "Copy to Card") { self.model.upload(urls) }) }
        return items + [PaneMenuItem(title: "Copy") { self.copy() },
                        PaneMenuItem(title: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(urls) }]
    }

    func dragItem(for row: FileRow) -> NSPasteboardWriting? { local.url.appendingPathComponent(row.name) as NSURL }

    // Only from the card: moving files around the Mac is Finder's job too.
    func canDrop(from source: Pane?, _ pasteboard: NSPasteboard) -> Bool { source is CardPane && !model.isBusy }

    func drop(from source: Pane?, names: [String], _ pasteboard: NSPasteboard, into folder: FileRow?) {
        let entries = model.entries.filter { names.contains($0.name) }
        let target = folder.map { local.url.appendingPathComponent($0.name).resolvingSymlinksInPath() } ?? local.url
        DispatchQueue.main.async { [model] in model.download(entries, to: target) }
    }
}
