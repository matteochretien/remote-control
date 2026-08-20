import AppKit
import Foundation
import RemoteControlKit
import UniformTypeIdentifiers

// MARK: - The private drag type

extension UTType {
    /// Marks a drag that started in one of our own panes.
    ///
    /// It names the pane and the row, so a drop on the other pane transfers
    /// exactly what was picked up — over the protocol, server to server where
    /// that applies — instead of making the file promise fetch everything to a
    /// temporary folder first.
    ///
    /// Declared in the app's Info.plist by `Scripts/make-app.sh`.
    static let paneFileDrag = UTType(
        exportedAs: "com.matteochretien.remotecontrol.file-drag",
        conformingTo: .data
    )
}

extension NSPasteboard.PasteboardType {
    static let paneFileDrag = NSPasteboard.PasteboardType(UTType.paneFileDrag.identifier)
}

/// What a pane writes to the pasteboard for one dragged row.
struct PaneDragPayload: Codable, Sendable {
    let paneID: UUID
    let entries: [FileEntry]
}

// MARK: - Dragging out

/// Building the pasteboard item for a dragged row, and reading one back at the
/// other end.
enum FileDrag {
    /// What a pane will take a drop of: one of our own rows, or files from
    /// Finder. A dragged web link or a snippet of text isn't something a folder
    /// can hold, so nothing wider is offered.
    static let acceptedTypes: [NSPasteboard.PasteboardType] = [.paneFileDrag, .fileURL]

    /// The pasteboard item for one dragged row.
    ///
    /// Two things ride on it, and which one is read decides what happens:
    ///
    /// * **`.paneFileDrag`** — read by the other pane: the entry itself, so the
    ///   transfer runs over the protocol and never touches this Mac.
    /// * **the file** — read by Finder and everything else. A local row hands
    ///   over the file it already has; a remote row hands over a *promise*, and
    ///   the bytes are only fetched if the drop actually happens.
    @MainActor
    static func pasteboardItem(
        for entry: FileEntry, in pane: PaneModel, app: AppModel
    ) -> NSPasteboardWriting? {
        let payload = try? JSONEncoder().encode(
            PaneDragPayload(paneID: pane.id, entries: [entry])
        )

        guard !pane.isLocal else {
            let item = NSPasteboardItem()
            // A file that already exists travels as its URL — exactly what
            // Finder itself puts on the pasteboard for a file drag.
            item.setString(URL(fileURLWithPath: entry.path).absoluteString, forType: .fileURL)
            if let payload { item.setData(payload, forType: .paneFileDrag) }
            return item
        }

        return PaneFilePromise(
            entry: entry,
            access: pane.access,
            route: pane.title,
            app: app,
            fileType: contentType(of: entry).identifier,
            payload: payload
        )
    }

    /// The type to promise. Folders have to be announced as folders, or the
    /// receiver expects a single file and refuses the drop.
    private static func contentType(of entry: FileEntry) -> UTType {
        if entry.isDirectory { return .folder }
        let suffix = (entry.name as NSString).pathExtension
        guard !suffix.isEmpty else { return .data }
        return UTType(filenameExtension: suffix) ?? .data
    }

    // MARK: - Reading a drop

    /// The rows behind a drop that started in one of our panes. One item per
    /// dragged row, so a drag of a whole selection arrives as several.
    static func payloads(on pasteboard: NSPasteboard) -> [PaneDragPayload] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.data(forType: .paneFileDrag).flatMap {
                try? JSONDecoder().decode(PaneDragPayload.self, from: $0)
            }
        }
    }

    /// Files behind a drop that came from Finder.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }
}

// MARK: - Promising a remote file

/// A file that only exists on a server, offered to Finder as a promise.
///
/// Finder shows the drag as a file straight away and asks for the contents only
/// once it lands, which is what makes dragging a 4 GB file out of a server free
/// until you let go of it — and it names the destination, so the download goes
/// where the file is wanted instead of through a staging copy.
final class PaneFilePromise: NSFilePromiseProvider {
    /// Our own payload, so a drop that never leaves the app fetches nothing.
    private var payload: Data?
    /// `NSFilePromiseProvider` holds its delegate weakly, so whoever does the
    /// work has to be kept alive by the item itself.
    private var worker: PaneFilePromiseWorker?

    @MainActor
    convenience init(
        entry: FileEntry,
        access: FileAccess,
        route: String,
        app: AppModel,
        fileType: String,
        payload: Data?
    ) {
        let worker = PaneFilePromiseWorker(entry: entry, access: access, route: route, app: app)
        self.init(fileType: fileType, delegate: worker)
        self.worker = worker
        self.payload = payload
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + (payload == nil ? [] : [.paneFileDrag])
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == .paneFileDrag ? payload : super.pasteboardPropertyList(forType: type)
    }
}

/// Fulfils a promise: downloads the item to where the receiver asked for it.
final class PaneFilePromiseWorker: NSObject, NSFilePromiseProviderDelegate {
    private let entry: FileEntry
    private let access: FileAccess
    private let route: String
    private let app: AppModel

    init(entry: FileEntry, access: FileAccess, route: String, app: AppModel) {
        self.entry = entry
        self.access = access
        self.route = route
        self.app = app
    }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, fileNameForType type: String
    ) -> String {
        entry.name
    }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        Task { @MainActor in
            do {
                try await app.exportForDrag(entry, from: access, titled: route, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
