import AppKit
import FatCore

/// The card's side of the window.
@MainActor
final class CardPane: NSObject, Pane, NSFilePromiseProviderDelegate {
    let model: CardModel
    let local: LocalFolder

    init(model: CardModel, local: LocalFolder) { self.model = model; self.local = local }

    var rows: [FileRow] {
        model.visibleEntries.map { FileRow(name: $0.name, isDirectory: $0.isDirectory, size: $0.size, modified: $0.modified, isHidden: $0.isHidden) }
    }
    var selection: Set<String> { get { model.selection } set { model.selection = newValue } }
    var takesFocus: Bool { true }

    private func entry(_ name: String) -> Entry? { model.entries.first { $0.name == name } }

    func open(_ row: FileRow) { if let e = entry(row.name) { model.open(e) } }
    func goUp() { model.goUp() }

    var canCopy: Bool { !model.isBusy && !model.selectedEntries.isEmpty }
    func copy() { if canCopy { model.copyToClipboard(model.selectedEntries) } }
    var canPaste: Bool { !model.isBusy && Clipboard.hasFiles }
    func paste() { if canPaste { model.upload(Clipboard.files) } }

    func menu(onSelection: Bool) -> [PaneMenuItem] {
        guard !model.isBusy else { return [] }
        let actions = CardActions(model: model), picked = model.selectedEntries
        guard onSelection else {
            return (canPaste ? [PaneMenuItem(title: "Paste") { self.paste() }] : [])
                + [PaneMenuItem(title: "New Folder…") { actions.newFolder() }]
        }
        var items: [PaneMenuItem] = []
        if picked.count == 1, picked[0].isDirectory { items.append(PaneMenuItem(title: "Open") { self.model.open(picked[0]) }) }
        items.append(PaneMenuItem(title: "Copy to “\(local.displayName)” on Mac") { self.model.download(picked, to: self.local.url) })
        items.append(PaneMenuItem(title: "Copy to Other Mac Folder…") { actions.copyToOtherFolder() })
        items.append(PaneMenuItem(title: "Copy") { self.copy() })
        if picked.count == 1 { items.append(PaneMenuItem(title: "Rename…") { actions.rename() }) }
        return items + [.separator, PaneMenuItem(title: "Delete…") { actions.delete() }]
    }

    // MARK: Dropping onto the card

    func canDrop(from source: Pane?, _ pasteboard: NSPasteboard) -> Bool {
        !model.isBusy && !(source is CardPane) && pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    func drop(from source: Pane?, names: [String], _ pasteboard: NSPasteboard, into folder: FileRow?) {
        let urls = Clipboard.files(on: pasteboard), target = folder.flatMap { entry($0.name) }
        guard !urls.isEmpty else { return }
        // Let the drag finish first: the copy may need to ask about replacing files.
        DispatchQueue.main.async { [model] in model.upload(urls, into: target) }
    }

    // MARK: Dragging off the card (to other apps; the Mac pane takes the names directly)

    private struct Promise { let entry: Entry; let dir: UInt32 }

    func dragItem(for row: FileRow) -> NSPasteboardWriting? {
        guard !model.isBusy, let e = entry(row.name) else { return nil }
        let p = NSFilePromiseProvider(fileType: row.contentType.identifier, delegate: self)
        p.userInfo = Promise(entry: e, dir: model.currentFolderID)
        return p
    }

    nonisolated func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType type: String) -> String {
        MainActor.assumeIsolated { (try? DownloadPlan.localName((p.userInfo as! Promise).entry.name)) ?? "untitled" }
    }

    nonisolated func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        MainActor.assumeIsolated {
            let promise = p.userInfo as! Promise
            model.download(promise.entry, from: promise.dir, toExactly: url, completion: completionHandler)
        }
    }

    nonisolated func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { .main }
}
