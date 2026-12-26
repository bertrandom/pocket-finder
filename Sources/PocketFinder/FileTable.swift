import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileRow: Hashable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date?
    let isHidden: Bool
}

struct PaneMenuItem {
    let title: String
    let run: @MainActor () -> Void
    static let separator = PaneMenuItem(title: "-") {}
}

/// One side of the window: what its list shows and what can be done there.
@MainActor
protocol Pane: AnyObject {
    var rows: [FileRow] { get }
    var selection: Set<String> { get set }
    /// Whether its list takes keyboard focus when it appears.
    var takesFocus: Bool { get }

    func open(_ row: FileRow)
    func goUp()

    var canCopy: Bool { get }
    func copy()
    var canPaste: Bool { get }
    func paste()

    /// `onSelection` is false for a right-click on empty space.
    func menu(onSelection: Bool) -> [PaneMenuItem]

    func dragItem(for row: FileRow) -> NSPasteboardWriting?
    /// `source` is the pane the drag began in, or nil if it came from another app.
    func canDrop(from source: Pane?, _ pasteboard: NSPasteboard) -> Bool
    func drop(from source: Pane?, names: [String], _ pasteboard: NSPasteboard, into folder: FileRow?)
}

/// AppKit table, because dragging files out of the card needs file promises.
struct FileTable: NSViewRepresentable {
    let pane: Pane
    // Passed in so SwiftUI updates the table when they change.
    let rows: [FileRow]
    let selection: Set<String>

    func makeCoordinator() -> Coordinator { Coordinator(pane) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyTable()
        let c = context.coordinator
        c.table = table
        table.coordinator = c
        for (id, title, width, least) in [("name", "Name", 120.0, 100.0), ("size", "Size", 70, 60), ("modified", "Modified", 125, 80)] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = width
            col.minWidth = least
            col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            table.addTableColumn(col)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.style = .fullWidth
        table.dataSource = c
        table.delegate = c
        table.target = c
        table.doubleAction = #selector(Coordinator.openClicked)
        table.registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) })
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.menu = NSMenu()
        table.menu!.delegate = c
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.sync() }

    final class KeyTable: NSTableView {
        weak var coordinator: Coordinator?

        // So Copy and Paste work before anything is clicked.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard coordinator?.pane.takesFocus == true else { return }
            DispatchQueue.main.async { [weak self] in _ = self?.window?.makeFirstResponder(self) }
        }

        // Edit > Copy and Edit > Paste find these through the responder chain.
        @objc func copy(_ sender: Any?) { coordinator?.pane.copy() }
        @objc func paste(_ sender: Any?) { coordinator?.pane.paste() }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(copy(_:)) { return coordinator?.pane.canCopy ?? false }
            if item.action == #selector(paste(_:)) { return coordinator?.pane.canPaste ?? false }
            return super.validateUserInterfaceItem(item)
        }

        override func keyDown(with event: NSEvent) {
            let command = event.modifierFlags.contains(.command)
            switch (event.keyCode, command) {
            case (36, false), (76, false), (125, true): coordinator?.openSelected()
            case (126, true): coordinator?.pane.goUp()
            default: super.keyDown(with: event)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let pane: Pane
        weak var table: NSTableView?
        private var rows: [FileRow] = []
        private var syncing = false
        private var draggedNames: [String] = []

        private static let dates: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .short
            f.timeStyle = .short
            return f
        }()

        init(_ pane: Pane) { self.pane = pane }

        func sync() {
            guard let table else { return }
            syncing = true
            defer { syncing = false }
            let new = sorted(pane.rows)
            if new != rows { rows = new; table.reloadData() }
            let wanted = IndexSet(rows.indices.filter { pane.selection.contains(rows[$0].name) })
            if wanted != table.selectedRowIndexes { table.selectRowIndexes(wanted, byExtendingSelection: false) }
        }

        private func sorted(_ list: [FileRow]) -> [FileRow] {
            let d = table?.sortDescriptors.first
            let up = d?.ascending ?? true
            return list.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                let byName = a.name.localizedStandardCompare(b.name)
                switch d?.key {
                case "size" where a.size != b.size: return (a.size < b.size) == up
                case "modified" where a.modified != b.modified:
                    return ((a.modified ?? .distantPast) < (b.modified ?? .distantPast)) == up
                case "name": return byName == (up ? .orderedAscending : .orderedDescending)
                default: return byName == .orderedAscending
                }
            }
        }

        // MARK: Contents

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ t: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) { sync() }

        func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let e = rows[row], id = column!.identifier
            let cell = t.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.makeCell(id)
            switch id.rawValue {
            case "name":
                cell.textField!.stringValue = e.name
                cell.imageView!.image = NSWorkspace.shared.icon(for: e.contentType)
            case "size": cell.textField!.stringValue = e.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file)
            default: cell.textField!.stringValue = e.modified.map(Self.dates.string) ?? "—"
            }
            cell.toolTip = id.rawValue == "name" ? e.name : nil
            cell.alphaValue = e.isHidden ? 0.5 : 1
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(text)
            cell.textField = text
            var left = cell.leadingAnchor
            if id.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                ])
                left = image.trailingAnchor
            } else {
                text.textColor = .secondaryLabelColor
                if id.rawValue == "size" { text.alignment = .right }
            }
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: left, constant: 5),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ n: Notification) {
            guard !syncing, let table else { return }
            pane.selection = Set(table.selectedRowIndexes.map { rows[$0].name })
        }

        @objc func openClicked() {
            guard let row = table?.clickedRow, rows.indices.contains(row) else { return }
            pane.open(rows[row])
        }

        func openSelected() {
            guard let table, table.selectedRowIndexes.count == 1 else { return }
            pane.open(rows[table.selectedRow])
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let onRow = table.clickedRow >= 0
            if onRow, !table.selectedRowIndexes.contains(table.clickedRow) {
                table.selectRowIndexes([table.clickedRow], byExtendingSelection: false)
            }
            for entry in pane.menu(onSelection: onRow) {
                if entry.title == "-" { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: entry.title, action: #selector(runItem), keyEquivalent: "")
                item.target = self
                item.representedObject = entry
                menu.addItem(item)
            }
        }

        @objc private func runItem(_ item: NSMenuItem) { (item.representedObject as? PaneMenuItem)?.run() }

        // MARK: Drag and drop

        func tableView(_ t: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? { pane.dragItem(for: rows[row]) }

        func tableView(_ t: NSTableView, draggingSession session: NSDraggingSession, willBeginAt point: NSPoint, forRowIndexes indexes: IndexSet) {
            draggedNames = indexes.map { rows[$0].name }
        }

        func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            let source = info.draggingSource as? KeyTable
            guard source !== t, pane.canDrop(from: source?.coordinator?.pane, info.draggingPasteboard) else { return [] }
            if !(op == .on && rows.indices.contains(row) && rows[row].isDirectory) { t.setDropRow(-1, dropOperation: .on) }
            return .copy
        }

        func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let source = (info.draggingSource as? KeyTable)?.coordinator
            pane.drop(from: source?.pane, names: source?.draggedNames ?? [], info.draggingPasteboard,
                      into: rows.indices.contains(row) ? rows[row] : nil)
            return true
        }
    }
}

extension FileRow {
    var contentType: UTType {
        isDirectory ? .folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
    }
}
