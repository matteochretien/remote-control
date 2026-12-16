import AppKit
import RemoteControlKit

/// What ⌘C or ⌘X picked up in one of our panes.
///
/// The endpoint is captured as it was then, not looked up from the pane: by the
/// time of the paste the pane has usually moved to another folder, or another
/// server altogether.
struct FileClipboard {
    var entries: [FileEntry]
    let access: FileAccess
    let source: PaneSource
    let title: String
    /// ⌘X: the paste moves instead of copying.
    let isCut: Bool
    /// The system pasteboard's count when we last wrote to it. Once it differs,
    /// something else has been copied and this is history.
    var changeCount: Int
}

extension AppModel {
    /// How much a ⌘C on a server will fetch so that Finder can paste it.
    static let clipboardDownloadLimit: UInt64 = previewSizeLimit

    private static let clipboardCache = FileManager.default.temporaryDirectory
        .appendingPathComponent("RemoteControl-Clipboard", isDirectory: true)

    /// The clipboard, if it's still what's on the system pasteboard.
    var currentClipboard: FileClipboard? {
        guard let clipboard, clipboard.changeCount == NSPasteboard.general.changeCount
        else { return nil }
        return clipboard
    }

    var canPaste: Bool {
        currentClipboard != nil || NSPasteboard.general.canReadObject(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        )
    }

    /// Rows of `pane` waiting to be moved, which the list shows faded.
    func cutPaths(in pane: PaneModel) -> Set<String> {
        guard let clipboard, clipboard.isCut, clipboard.source == pane.source else { return [] }
        return Set(clipboard.entries.map(\.path))
    }

    /// Forget a clipboard that another app has since replaced, so its cut rows
    /// stop looking cut.
    func dropStaleClipboard() {
        if clipboard != nil, currentClipboard == nil { clipboard = nil }
    }

    // MARK: - Copy and cut

    func copyToClipboard(_ entries: [FileEntry], from pane: PaneModel, cut: Bool) {
        guard !entries.isEmpty else { return }
        clipboardDownload?.cancel()
        clipboardDownload = nil
        discardClipboardFiles()

        // A file on this Mac goes out as its URL, which is what Finder reads. A
        // remote one has only its name until there's a copy to point at.
        let urls = pane.isLocal ? entries.map { URL(fileURLWithPath: $0.path) } : []
        let count = writeToPasteboard(names: entries.map(\.name), urls: urls)
        clipboard = FileClipboard(
            entries: entries, access: pane.access, source: pane.source,
            title: pane.title, isCut: cut, changeCount: count
        )

        // Finder can't paste a promise of a file, only a file, so a copy from a
        // server has to be fetched now. Not for a cut: Finder would only ever
        // get a duplicate out of it, never the move that was asked for.
        guard !pane.isLocal, !cut else { return }
        clipboardDownload = Task { [weak self] in
            await self?.downloadForFinder(entries, from: pane, changeCount: count)
        }
    }

    /// Fetch copied server items, then add their URLs to the pasteboard.
    private func downloadForFinder(
        _ entries: [FileEntry], from pane: PaneModel, changeCount: Int
    ) async {
        let access = pane.access
        let title = pane.title
        var isCurrent: Bool {
            !Task.isCancelled && NSPasteboard.general.changeCount == changeCount
        }

        do {
            var total: UInt64 = 0
            for entry in entries {
                total += entry.isDirectory
                    ? try await access.folderSize(of: entry.path) { _ in }.bytes
                    : entry.size
                guard isCurrent else { return }
                guard total <= Self.clipboardDownloadLimit else {
                    pane.errorMessage = "Too large to paste in Finder (over "
                        + "\(FileManager.sizeString(Self.clipboardDownloadLimit))). "
                        + "Drag it there instead; pasting in a pane still works."
                    return
                }
            }

            let folder = Self.clipboardCache
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var urls: [URL] = []
            for entry in entries {
                let url = folder.appendingPathComponent(entry.name)
                try await exportForDrag(entry, from: access, titled: title, to: url)
                urls.append(url)
                guard isCurrent else { return }
            }
            clipboard?.changeCount = writeToPasteboard(names: entries.map(\.name), urls: urls)
        } catch {
            guard isCurrent else { return }
            pane.errorMessage = PaneModel.message(error)
        }
    }

    /// Replace the pasteboard with one item per name; returns the new count.
    private func writeToPasteboard(names: [String], urls: [URL]) -> Int {
        let items = names.enumerated().map { index, name in
            let item = NSPasteboardItem()
            if urls.indices.contains(index) {
                item.setString(urls[index].absoluteString, forType: .fileURL)
            }
            item.setString(name, forType: .string)
            return item
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        return pasteboard.changeCount
    }

    // MARK: - Paste

    /// Paste into the folder `pane` is showing: what was copied or cut in a
    /// pane, or else files copied in Finder.
    func paste(into pane: PaneModel) async {
        let directory = pane.path

        if let clipboard = currentClipboard {
            if case .session(let id) = clipboard.source,
               session(id)?.client as AnyObject? !== clipboard.access.client as AnyObject? {
                alertMessage = "\(clipboard.title) has been disconnected since you copied this."
                return
            }
            // A cut is spent by its paste. Taking it now also stops a second ⌘V
            // from starting the same move while this one runs.
            if clipboard.isCut { self.clipboard = nil }
            let done = await paste(
                clipboard.entries,
                from: TransferSide(access: clipboard.access, title: clipboard.title),
                sourceSource: clipboard.source,
                to: pane, directory: directory, move: clipboard.isCut
            )
            guard clipboard.isCut,
                  clipboard.changeCount == NSPasteboard.general.changeCount else { return }
            if done {
                // The files aren't where the pasteboard says any more.
                NSPasteboard.general.clearContents()
            } else {
                self.clipboard = clipboard
            }
            return
        }

        let entries = FileDrag.fileURLs(on: .general)
            .compactMap { LocalFileSystem.entry(at: $0.path) }
        await paste(
            entries, from: TransferSide(access: .local, title: "Finder"),
            sourceSource: nil, to: pane, directory: directory, move: false
        )
    }

    @discardableResult
    private func paste(
        _ entries: [FileEntry], from source: TransferSide, sourceSource: PaneSource?,
        to pane: PaneModel, directory: String, move: Bool
    ) async -> Bool {
        guard !entries.isEmpty else { return false }
        let access = pane.access
        let sharesEndpoint = source.access.sharesEndpoint(with: access)

        if sharesEndpoint, entries.contains(where: {
            $0.isDirectory && isInside(directory, of: $0.path)
        }) {
            alertMessage = "You can’t put a folder inside itself."
            return false
        }

        // Items already in this folder: moving them is nothing to do, and
        // copying them makes a numbered duplicate, as in Finder. They must not
        // reach the transfer under their own name — it clears the destination
        // before writing, which here is the original.
        var incoming = entries
        if sharesEndpoint {
            let here = incoming.map {
                isSameFolder(source.access.parent(of: $0.path), directory, on: access)
            }
            if move {
                incoming = zip(incoming, here).filter { !$0.1 }.map(\.0)
                if incoming.isEmpty { return true }
            } else if here.contains(true) {
                guard let listing = try? await access.list(directory) else {
                    alertMessage = "Couldn’t read the folder to paste into."
                    return false
                }
                var taken = Set(listing.map(\.name))
                for index in incoming.indices where here[index] {
                    incoming[index].name = Self.freeName(
                        from: incoming[index].name, avoiding: &taken
                    )
                }
            }
        }

        // The pane the items came from, if it's still showing that place, so a
        // move takes them off its list.
        let origin = panes.first { $0.source == sourceSource && $0 !== pane }
        let before = Set(pane.entries.map(\.path))
        let done = await run(
            incoming,
            from: TransferSide(access: source.access, title: source.title, pane: origin),
            to: TransferSide(pane, directory: directory),
            move: move
        )
        // Select what arrived.
        if pane.path == directory {
            let arrived = Set(pane.entries.map(\.path)).subtracting(before)
            if !arrived.isEmpty { pane.selection = arrived }
        }
        return done
    }

    /// Whether two paths name one folder. On this Mac a symlink or a different
    /// letter case can spell it two ways, so ask the filesystem.
    private func isSameFolder(_ first: String, _ second: String, on access: FileAccess) -> Bool {
        if first == second { return true }
        guard access.isLocal else { return false }
        func identity(_ path: String) -> NSObject? {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            return try? url.resourceValues(forKeys: [.fileResourceIdentifierKey])
                .fileResourceIdentifier as? NSObject
        }
        guard let one = identity(first), let other = identity(second) else { return false }
        return one.isEqual(other)
    }

    // MARK: - Clean-up

    /// Delete what was fetched for Finder. Run at launch and at quit too.
    func discardClipboardFiles() {
        try? FileManager.default.removeItem(at: Self.clipboardCache)
    }

    /// Quitting: don't leave the pasteboard pointing at files about to go.
    func discardClipboard() {
        clipboardDownload?.cancel()
        if let clipboard = currentClipboard, !clipboard.access.isLocal {
            NSPasteboard.general.clearContents()
        }
        clipboard = nil
        discardClipboardFiles()
    }
}
