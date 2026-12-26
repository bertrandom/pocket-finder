import FatCore
import SwiftUI

@main
struct PocketFinderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = CardModel()
    @StateObject private var local = LocalFolder()

    var body: some Scene {
        Window("Pocket Finder", id: "main") {
            ContentView(model: model, local: local)
                .frame(minWidth: 860, minHeight: 400)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1100, height: 620)
        .commands {
            let actions = CardActions(model: model)
            let ready = model.isOpen && !model.isBusy
            CommandGroup(replacing: .newItem) {
                Button("Copy to Card") { model.upload(local.selectedURLs(hidden: model.showHidden)) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                    .disabled(!ready || local.selection.isEmpty)
                Button("Copy to Mac") { model.download(model.selectedEntries, to: local.url) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                    .disabled(!ready || model.selection.isEmpty)
                Divider()
                Button("New Folder on Card…") { actions.newFolder() }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!ready)
                Button("Add Files to Card…") { actions.addFiles() }.keyboardShortcut("o").disabled(!ready)
                Divider()
                Button("Copy to Other Mac Folder…") { actions.copyToOtherFolder() }.keyboardShortcut("s").disabled(!ready || model.selection.isEmpty)
                Button("Rename on Card…") { actions.rename() }.disabled(!ready || model.selection.count != 1)
                Button("Delete from Card…") { actions.delete() }.keyboardShortcut(.delete).disabled(!ready || model.selection.isEmpty)
                Divider()
                Button("Back Up Saves") { model.backUpSaves() }.keyboardShortcut("b").disabled(!ready)
                Button("Show Backups in Finder") {
                    if let f = BackupSettings.folder { NSWorkspace.shared.open(f) }
                }.disabled(BackupSettings.folder == nil)
                Divider()
                Button("Eject Card") { Task { await model.eject() } }.keyboardShortcut("e").disabled(!ready)
            }
            CommandGroup(before: .toolbar) {
                Toggle("Show Hidden Files", isOn: $model.showHidden).keyboardShortcut(".", modifiers: [.command, .shift])
            }
        }

        Settings { SettingsView(model: model) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: CardModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isBusy else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "The card is still in use."
        a.informativeText = "Wait for the copy to finish, or cancel it, before quitting."
        a.runModal()
        return .terminateCancel
    }
}

/// The dialogs behind the toolbar, menu bar and context menu commands.
@MainActor
struct CardActions {
    let model: CardModel

    func addFiles() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.prompt = "Copy to Card"
        if p.runModal() == .OK { model.upload(p.urls) }
    }

    func copyToOtherFolder() {
        let items = model.selectedEntries
        guard !items.isEmpty else { return }
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "Copy Here"
        if p.runModal() == .OK, let url = p.url { model.download(items, to: url) }
    }

    func newFolder() {
        if let name = ask("New folder", value: "untitled folder", button: "Create") { model.makeFolder(name) }
    }

    func rename() {
        guard let e = model.selectedEntries.first else { return }
        if let name = ask("Rename “\(e.name)”", value: e.name, button: "Rename"), name != e.name { model.rename(e, to: name) }
    }

    func delete() {
        let items = model.selectedEntries
        guard !items.isEmpty else { return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = items.count == 1 ? "Delete “\(items[0].name)” from the card?" : "Delete \(items.count) items from the card?"
        a.informativeText = (items.contains(where: \.isDirectory) ? "Everything inside folders is deleted too. " : "") + "This can't be undone."
        a.addButton(withTitle: "Delete").hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { model.delete(items) }
    }

    private func ask(_ title: String, value: String, button: String) -> String? {
        let a = NSAlert()
        a.messageText = title
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

struct ContentView: View {
    @ObservedObject var model: CardModel
    @ObservedObject var local: LocalFolder
    @ObservedObject private var monitor: DiskMonitor
    @State private var localPane: LocalPane
    @State private var cardPane: CardPane

    init(model: CardModel, local: LocalFolder) {
        self.model = model
        self.local = local
        monitor = model.monitor
        _localPane = State(initialValue: LocalPane(local: local, model: model))
        _cardPane = State(initialValue: CardPane(model: model, local: local))
    }

    private var idle: Bool { model.isOpen && !model.isBusy }

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                macSide.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 0) {
                    arrows
                    Divider()
                    cardSide.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            statusBar
        }
        .toolbar {
            ToolbarItemGroup {
                Button { model.backUpSaves() } label: { Label("Back Up Saves", systemImage: "clock.arrow.circlepath") }
                    .disabled(!idle).help("Back up saves to a dated folder on your Mac")
                Button { Task { await model.eject() } } label: { Label("Eject", systemImage: "eject") }
                    .disabled(!idle).help("Eject the card")
            }
        }
        .onChange(of: monitor.disks) { model.disksChanged() }
        .onChange(of: model.isBusy) { if !model.isBusy { local.reload() } }
        .alert("Pocket Finder", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") {}
        } message: { Text(model.message ?? "") }
    }

    // MARK: Mac

    private var macSide: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                upButton(to: local.ancestors.dropFirst().first.map { FileManager.default.displayName(atPath: $0.path) }) { local.goUp() }
                Menu {
                    ForEach(local.ancestors.dropFirst(), id: \.self) { place($0) }
                    Divider()
                    place(FileManager.default.homeDirectoryForCurrentUser)
                    ForEach([FileManager.SearchPathDirectory.desktopDirectory, .documentDirectory, .downloadsDirectory], id: \.rawValue) { d in
                        if let u = FileManager.default.urls(for: d, in: .userDomainMask).first { place(u) }
                    }
                    if let u = BackupSettings.folder { place(u) }
                    Divider()
                    Button("Choose Folder…") { chooseFolder() }
                } label: { Label(local.displayName, systemImage: "laptopcomputer").labelStyle(.titleAndIcon) }
                    .menuStyle(.borderlessButton).fixedSize().help(local.url.path)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 30)
            Divider()
            if let problem = local.problem {
                Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FileTable(pane: localPane, rows: localPane.rows, selection: local.selection)
            }
        }
    }

    /// `parent` is nil at the top, where there's nowhere to go.
    private func upButton(to parent: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label { Text("Up") } icon: { FolderUpIcon() }.labelStyle(.titleAndIcon) }
            .buttonStyle(.bordered).controlSize(.small).fixedSize()
            .disabled(parent == nil)
            .help(parent.map { "Go up to “\($0)” (⌘↑)" } ?? "This is the top folder")
    }

    private func place(_ url: URL) -> some View {
        Button(FileManager.default.displayName(atPath: url.path)) { local.show(url) }
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.directoryURL = local.url
        p.prompt = "Show"
        if p.runModal() == .OK, let u = p.url { local.show(u) }
    }

    // MARK: Between

    private var arrows: some View {
        VStack(spacing: 12) {
            Button { model.upload(local.selectedURLs(hidden: model.showHidden)) } label: { Image(systemName: "arrow.right").frame(width: 18, height: 18) }
                .disabled(!idle || local.selection.isEmpty)
                .help("Copy the selected Mac files to the card").accessibilityLabel("Copy to Card")
            Button { model.download(model.selectedEntries, to: local.url) } label: { Image(systemName: "arrow.left").frame(width: 18, height: 18) }
                .disabled(!idle || model.selection.isEmpty)
                .help("Copy the selected card files to the Mac folder").accessibilityLabel("Copy to Mac")
        }
        .frame(width: 52).frame(maxHeight: .infinity)
    }

    // MARK: Card

    @ViewBuilder private var cardSide: some View {
        if model.isOpen {
            VStack(spacing: 0) {
                if model.needsRepair { repairNote }
                cardHeader
                Divider()
                FileTable(pane: cardPane, rows: cardPane.rows, selection: model.selection)
            }
        } else {
            picker
        }
    }

    private var cardHeader: some View {
        let actions = CardActions(model: model)
        return HStack(spacing: 8) {
            upButton(to: model.path.dropLast().last?.name) { model.goUp() }
            Image(systemName: "sdcard").foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(model.path.enumerated()), id: \.offset) { i, folder in
                        if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                        Button(folder.name) { model.go(to: Array(model.path.prefix(i + 1))) }
                            .buttonStyle(.plain)
                            .foregroundStyle(i == model.path.count - 1 ? .primary : .secondary)
                    }
                }
            }
            Button { actions.newFolder() } label: { Image(systemName: "folder.badge.plus") }
                .help("New folder on the card").accessibilityLabel("New Folder on Card")
            Button { actions.delete() } label: { Image(systemName: "trash") }
                .disabled(model.selection.isEmpty).help("Delete the selected items from the card").accessibilityLabel("Delete from Card")
        }
        .buttonStyle(.borderless)
        .disabled(model.isBusy)
        .padding(.horizontal, 10).frame(height: 30)
    }

    private var picker: some View {
        VStack(spacing: 14) {
            Image(systemName: "sdcard").font(.system(size: 44)).foregroundStyle(.secondary)
            if model.isConnecting {
                ProgressView().controlSize(.small)
                Text("Opening the card…")
            } else if monitor.disks.isEmpty {
                Text("No card found").font(.title3)
                Text("On the Pocket, turn on USB SD access, then connect it to this Mac.").foregroundStyle(.secondary)
            } else {
                Text("Choose a card").font(.title3)
                ForEach(monitor.disks) { d in
                    Button { Task { await model.connect(d) } } label: {
                        VStack(spacing: 2) {
                            Text(d.name).fontWeight(.medium)
                            Text("\(d.isPocket ? "Analogue Pocket, " : "")\(ByteCountFormatter.string(fromByteCount: d.size, countStyle: .file)), \(d.id)")
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(width: 260).padding(.vertical, 5)
                    }
                }
                Text("macOS will ask for your password, because the app reads the card directly instead of mounting it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var repairNote: some View {
        Label("This card wasn't cleanly ejected at some point. It's usable, but worth checking with Disk Utility's First Aid in a card reader.",
              systemImage: "exclamationmark.triangle")
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.yellow.opacity(0.18))
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: 10) {
            if let t = model.transfer {
                TransferView(transfer: t) { model.cancelTransfers() }
            } else {
                Text(summary(localPane.rows, local.selection))
                Spacer()
                if model.isBusy { ProgressView().controlSize(.small) }
                if model.isOpen {
                    Text(model.notice ?? summary(cardPane.rows, model.selection)).lineLimit(1).truncationMode(.middle)
                    if let free = model.freeSpace {
                        Text("\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free on card").fixedSize()
                    }
                }
            }
        }
        .foregroundStyle(.secondary)
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 30)
    }

    private func summary(_ rows: [FileRow], _ selection: Set<String>) -> String {
        let picked = rows.filter { selection.contains($0.name) }
        guard !picked.isEmpty else { return rows.count == 1 ? "1 item" : "\(rows.count) items" }
        let bytes = picked.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size) }
        return "\(picked.count) of \(rows.count) selected" + (bytes > 0 ? ", \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))" : "")
    }
}

struct TransferView: View {
    @ObservedObject var transfer: Transfer
    let cancel: () -> Void

    var body: some View {
        Text(transfer.title).fontWeight(.medium).fixedSize()
        ProgressView(value: transfer.fraction).frame(width: 130)
        Text(transfer.detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).monospacedDigit()
        Spacer(minLength: 0)
        Button("Cancel", action: cancel).controlSize(.small)
    }
}
