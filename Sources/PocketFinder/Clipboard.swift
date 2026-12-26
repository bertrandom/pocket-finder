import AppKit

/// Files on the clipboard, in both directions.
///
/// Finder can only paste files that exist on the Mac, so copying from the card first downloads
/// into a temporary folder and then puts those files on the clipboard.
@MainActor
enum Clipboard {
    /// A test can name another pasteboard so it leaves the user's clipboard alone.
    private static let pasteboard = ProcessInfo.processInfo.environment["POCKETFINDER_TEST_PASTEBOARD"]
        .map { NSPasteboard(name: .init($0)) } ?? .general

    private static let store = FileManager.default.temporaryDirectory.appendingPathComponent("PocketFinderClipboard")

    static var hasFiles: Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    static var files: [URL] { files(on: pasteboard) }

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    static func write(_ files: [URL]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(files as [NSURL])
    }

    /// Empties the clipboard, so pasting too early does nothing rather than pasting something old.
    /// The token tells `finish` whether anything else was copied in the meantime.
    static func begin() throws -> (folder: URL, token: Int) {
        let folder = store.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, pasteboard.clearContents())
    }

    /// Returns false, leaving the clipboard alone, if the user has copied something else since.
    static func finish(_ files: [URL], token: Int) -> Bool {
        guard pasteboard.changeCount == token else { return false }
        return pasteboard.writeObjects(files as [NSURL])
    }

    /// Deletes downloads the clipboard no longer refers to.
    static func cleanUp() {
        let used = Set(files.map { $0.deletingLastPathComponent().lastPathComponent })
        let folders = (try? FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)) ?? []
        for f in folders where !used.contains(f.lastPathComponent) { try? FileManager.default.removeItem(at: f) }
    }
}
