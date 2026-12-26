import AppKit
import FatCore
import SwiftUI

/// Where backups go and which of the card's top-level folders they contain.
enum BackupSettings {
    static let folderKey = "backupFolder", itemsKey = "backupItems"
    static let defaultItems = "Saves/Memories" // "/" can't occur in a name, so it separates them.

    static var folder: URL? {
        UserDefaults.standard.string(forKey: folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    static var items: [String] { split(UserDefaults.standard.string(forKey: itemsKey) ?? defaultItems) }
    static func split(_ s: String) -> [String] { s.split(separator: "/").map(String.init) }

    /// Asks where to keep backups and remembers the answer.
    @MainActor
    static func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.message = "Choose where to keep backups. Each one gets its own dated folder in here."
        p.prompt = "Keep Backups Here"
        p.directoryURL = folder ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard p.runModal() == .OK, let url = p.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: folderKey)
        return url
    }
}

/// One dated backup. Always reads every file: saves keep the same size when they change, and
/// it isn't known whether the Pocket updates their dates, so nothing is assumed to be unchanged.
struct Backup {
    let files: Int
    let missing: [String]
    let folder: URL

    static func run(items: [String], into parent: URL, volume: FatVolume, transfer: Transfer) throws -> Backup {
        var found: [Entry] = [], missing: [String] = []
        for name in items {
            if let e = try volume.find(name, in: volume.root), e.isDirectory { found.append(e) } else { missing.append(name) }
        }
        guard !found.isEmpty else {
            throw Failure("There's nothing to back up: the card has no folder called \(items.map { "“\($0)”" }.joined(separator: " or ")). You can choose other folders in Settings.")
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        let stamp = f.string(from: Date())
        var name = stamp, n = 2
        func taken(_ name: String) -> Bool {
            [name, name + incomplete].contains { FileManager.default.fileExists(atPath: parent.appendingPathComponent($0).path) }
        }
        while taken(name) { name = "\(stamp) (\(n))"; n += 1 }

        // Only a finished backup gets the plain dated name.
        let partial = parent.appendingPathComponent(name + incomplete), final = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false)
        do {
            let targets = try found.map { ($0, partial.appendingPathComponent(try DownloadPlan.localName($0.name))) }
            let plan = try DownloadPlan(targets: targets, in: volume.root, volume: volume, transfer: transfer)
            let files = plan.items.filter { !$0.isDirectory }.count
            guard files > 0 else { throw Failure("There's nothing to back up: the chosen folders on the card are empty.") }
            try plan.run(on: volume, policy: .replace, transfer: transfer)
            try FileManager.default.moveItem(at: partial, to: final)
            return Backup(files: files, missing: missing, folder: final)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private static let incomplete = " (incomplete)"
}

struct SettingsView: View {
    @ObservedObject var model: CardModel
    @AppStorage(BackupSettings.folderKey) private var folder = ""
    @AppStorage(BackupSettings.itemsKey) private var items = BackupSettings.defaultItems

    var body: some View {
        Form {
            Section("Save backups") {
                LabeledContent("Keep backups in") {
                    HStack {
                        Text(folder.isEmpty ? "Not chosen yet" : (folder as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Choose…") { _ = BackupSettings.chooseFolder() }
                    }
                }
            }
            Section {
                ForEach(names, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: { selected.contains(name) }, set: { on in
                        items = (on ? selected + [name] : selected.filter { $0 != name }).joined(separator: "/")
                    }))
                }
            } header: { Text("Folders to back up") } footer: {
                if !model.isOpen { Text("Open a card to choose from all its folders.").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 380)
    }

    private var selected: [String] { BackupSettings.split(items) }

    /// The card's folders, plus any already chosen that this card doesn't have.
    private var names: [String] {
        let known = Set(model.rootFolders.map(FatName.key))
        let extra = (selected + BackupSettings.split(BackupSettings.defaultItems)).reduce(into: [String]()) { list, n in
            if !known.contains(FatName.key(n)), !list.contains(n) { list.append(n) }
        }
        // Show the chosen spelling so its tick matches.
        let shown = model.rootFolders.map { n in selected.first { FatName.key($0) == FatName.key(n) } ?? n }
        return (shown + extra).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
