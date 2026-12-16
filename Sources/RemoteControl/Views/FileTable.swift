import AppKit
import QuickLookUI
import SwiftUI
import RemoteControlKit

/// The file list.
///
/// A real `NSTableView` rather than a SwiftUI `List`, because the list has to be
/// a drag source and a `List` can't be one: starting a drag from a row leaves
/// the table wedged inside `-[NSTableView mouseDown:]`'s own event-tracking
/// loop, and the main thread never comes back. From the first drag onwards,
/// clicks read as though a modifier were held, redrawing crawls, and even ⌘Q
/// waits ten seconds for a loop that has no intention of ending. (Caught with
/// `sample`: every sample of the main thread inside `trackEventsMatchingMask:`
/// under `mouseDown:`.)
///
/// Owning the table buys the things a file browser wants anyway: dragging a
/// whole selection at once, dropping *onto* a folder rather than between two
/// rows, file promises the Finder understands, and row reuse in big folders.
struct FileTable: NSViewRepresentable {
    /// Rows, already filtered and sorted.
    let entries: [FileEntry]
    @Binding var selection: Set<FileEntry.ID>
    /// The row being renamed in place, or nil. Setting it opens an editor on
    /// that row; the table puts it back to nil when the edit ends, however it
    /// ended.
    @Binding var renaming: FileEntry.ID?
    /// Sizes worked out on request, and the ones still being counted.
    let folderSizes: [String: FolderSize]
    let measuring: Set<String>
    /// Rows cut and not yet pasted, shown faded.
    let cutPaths: Set<String>
    /// Changing this scrolls back to the top — a new folder starts at its top.
    let scrollToken: String
    /// The Quick Look panel while this pane is the one driving it; nil when the
    /// panel is closed or belongs to the other pane.
    let quickLook: AppModel.QuickLookState?

    /// Double-click, or Return.
    var activate: (FileEntry) -> Void
    /// The table took focus, so this is the pane menu commands act on.
    var becameActive: () -> Void
    var keyCommand: (Key) -> Void
    /// Edit ▸ Cut, Copy and Paste, which reach the focused table by themselves.
    var copySelection: (_ cut: Bool) -> Void
    var paste: () -> Void
    var canPaste: () -> Bool
    /// Show this entry in the Quick Look panel, opening it if it's closed. Also
    /// how the arrow keys move the panel while it's up.
    var preview: (FileEntry) -> Void
    /// The panel closed; whatever it was showing can go.
    var previewEnded: () -> Void
    /// A rename the user confirmed. The name is trimmed, non-empty, legal, and
    /// not the one the entry already had.
    var commitRename: (FileEntry, String) -> Void
    var dragItem: (FileEntry) -> NSPasteboardWriting?
    /// A drop landed. `directory` is nil when it belongs in the folder on screen.
    var acceptDrop: (NSPasteboard, String?, Bool) -> Bool
    /// Menu for a right-click; the set is empty when it landed past the rows.
    var menu: (Set<FileEntry.ID>) -> NSMenu?

    enum Key { case quickLook, open, clearSelection, rename }

    fileprivate enum Column {
        static let name = NSUserInterfaceItemIdentifier("name")
        static let size = NSUserInterfaceItemIdentifier("size")
        static let date = NSUserInterfaceItemIdentifier("date")
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FileTableView()
        table.coordinator = context.coordinator
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.backgroundColor = .clear
        // The name column takes all the slack; size and date keep their width.
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.registerForDraggedTypes(FileDrag.acceptedTypes)

        let name = NSTableColumn(identifier: Column.name)
        name.resizingMask = .autoresizingMask
        name.minWidth = 120
        let size = NSTableColumn(identifier: Column.size)
        size.width = 70
        size.resizingMask = []
        let date = NSTableColumn(identifier: Column.date)
        date.width = 86
        date.resizingMask = []
        for column in [name, size, date] { table.addTableColumn(column) }

        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = true
        context.coordinator.table = table
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let table = scrollView.documentView as? NSTableView else { return }
        context.coordinator.parent = self

        if context.coordinator.entries != entries {
            context.coordinator.setEntries(entries, in: table)
        } else if context.coordinator.sizesShown != folderSizes
                    || context.coordinator.measuringShown != measuring {
            // Only the size column moved; don't disturb selection or scrolling.
            context.coordinator.sizesShown = folderSizes
            context.coordinator.measuringShown = measuring
            table.reloadData(
                forRowIndexes: IndexSet(integersIn: 0..<entries.count),
                columnIndexes: IndexSet(integer: 1)
            )
        }
        context.coordinator.sizesShown = folderSizes
        context.coordinator.measuringShown = measuring
        context.coordinator.applyCut(cutPaths, to: table)

        context.coordinator.applySelection(selection, to: table)
        context.coordinator.syncQuickLook(quickLook)
        context.coordinator.syncRenaming(renaming, in: table)

        if context.coordinator.scrollToken != scrollToken {
            context.coordinator.scrollToken = scrollToken
            if !entries.isEmpty { table.scrollRowToVisible(0) }
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                             NSTextFieldDelegate {
        var parent: FileTable
        var entries: [FileEntry] = []
        var sizesShown: [String: FolderSize] = [:]
        var measuringShown: Set<String> = []
        var scrollToken = ""
        private var cutShown: Set<String> = []
        /// What the panel was last told to show, so an unchanged state doesn't
        /// reload it on every SwiftUI pass.
        private(set) var quickLookShown: AppModel.QuickLookState?
        weak var table: NSTableView?
        /// Set while the selection is being pushed *into* the table, so the
        /// change coming back out isn't mistaken for the user's doing.
        private var isApplyingSelection = false
        /// The rename in progress, if any.
        private var edit: Edit?
        /// How far a hidden file's name is faded.
        private func alpha(for entry: FileEntry) -> CGFloat {
            if cutShown.contains(entry.path) { return 0.4 }
            return entry.isHidden ? 0.55 : 1
        }

        /// Fade the rows waiting to be moved, leaving an open editor alone.
        func applyCut(_ paths: Set<String>, to table: NSTableView) {
            guard paths != cutShown else { return }
            cutShown = paths
            let column = table.column(withIdentifier: Column.name)
            guard column >= 0 else { return }
            for (row, entry) in entries.enumerated() where entry.id != edit?.id {
                let cell = table.view(atColumn: column, row: row, makeIfNecessary: false)
                    as? NSTableCellView
                cell?.textField?.alphaValue = alpha(for: entry)
            }
        }
        /// What the renaming binding last said, so only a real change acts on
        /// the table — the same guard the selection and the panel use. It keeps
        /// naming the row after that row's edit is over, so a SwiftUI pass that
        /// arrives before the binding has been cleared doesn't read the value
        /// still sitting in it as a fresh request and open the editor again.
        private var renamingShown: FileEntry.ID?
        /// A listing that landed mid-edit, held until the editor is gone.
        private var pendingEntries: [FileEntry]?

        init(_ parent: FileTable) {
            self.parent = parent
            super.init()
        }

        func entry(at row: Int) -> FileEntry? {
            entries.indices.contains(row) ? entries[row] : nil
        }

        var selectedEntries: [FileEntry] {
            guard let table else { return [] }
            return table.selectedRowIndexes.compactMap { entry(at: $0) }
        }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(
            _ tableView: NSTableView,
            viewFor tableColumn: NSTableColumn?,
            row: Int
        ) -> NSView? {
            guard let entry = entry(at: row), let column = tableColumn else { return nil }
            let cell = reusableCell(in: tableView, for: column.identifier)

            switch column.identifier {
            case Column.name:
                // A cell recycled out from under an editor comes back dressed
                // for editing; only the row actually being renamed keeps that.
                if let field = cell.textField, field.isEditable, edit?.id != entry.id {
                    dressAsLabel(field)
                }
                cell.imageView?.image = NSImage(
                    systemSymbolName: entry.symbol, accessibilityDescription: nil
                )
                cell.imageView?.contentTintColor = entry.isDirectory
                    ? .controlAccentColor : .secondaryLabelColor
                cell.textField?.stringValue = entry.name
                cell.textField?.alphaValue = alpha(for: entry)
            case Column.size:
                cell.textField?.stringValue = sizeText(for: entry)
                cell.textField?.textColor = .secondaryLabelColor
            default:
                cell.textField?.stringValue = entry.modified.map {
                    $0.formatted(.dateTime.year().month().day())
                } ?? ""
                cell.textField?.textColor = .tertiaryLabelColor
            }
            return cell
        }

        /// A file shows its own size; a folder has none until someone asks for
        /// it to be counted, so it shows a dash, then the total.
        private func sizeText(for entry: FileEntry) -> String {
            guard entry.isDirectory else { return FileManager.sizeString(entry.size) }
            if let size = sizesShown[entry.path] { return size.formattedBytes }
            return measuringShown.contains(entry.path) ? "…" : "—"
        }

        private func reusableCell(
            in tableView: NSTableView, for identifier: NSUserInterfaceItemIdentifier
        ) -> NSTableCellView {
            if let existing = tableView.makeView(withIdentifier: identifier, owner: self)
                as? NSTableCellView {
                return existing
            }
            let isName = identifier == Column.name
            let cell = NSTableCellView()
            cell.identifier = identifier

            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            text.font = isName
                ? .systemFont(ofSize: NSFont.systemFontSize)
                : .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            text.alignment = isName ? .left : .right
            cell.addSubview(text)
            cell.textField = text

            if isName {
                let icon = NSImageView()
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
                cell.addSubview(icon)
                cell.imageView = icon
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 18),
                    text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
                ])
            } else {
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor).isActive = true
            }

            NSLayoutConstraint.activate([
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        /// Finder's type-select: start typing and the matching row is picked.
        func tableView(
            _ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int
        ) -> String? {
            entry(at: row)?.name
        }

        // MARK: Selection

        func applySelection(_ ids: Set<FileEntry.ID>, to table: NSTableView) {
            let wanted = IndexSet(entries.indices.filter { ids.contains(entries[$0].id) })
            guard wanted != table.selectedRowIndexes else { return }
            isApplyingSelection = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            isApplyingSelection = false
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { entry(at: $0)?.id })
            guard ids != parent.selection else { return }
            parent.selection = ids

            // With the panel up, moving the selection moves the preview — which
            // is what makes the arrow keys work in Quick Look, and what makes
            // clicking another row while it's open do the obvious thing.
            if quickLookShown != nil, table.selectedRowIndexes.count == 1,
               let entry = entry(at: table.selectedRow) {
                parent.preview(entry)
            }
        }

        // MARK: Renaming

        /// A rename in progress: which row it belongs to, what the row was
        /// called before it started, and how the editor is expected to close.
        private struct Edit {
            let id: FileEntry.ID
            let original: String
            /// Escape: put the old name back and tell no one.
            var isCancelled = false
            /// Rows to move on by once this one is done — Tab and ⇧Tab.
            var advance = 0
        }

        /// Take a new listing — but not while an editor is open on a row the
        /// listing still has: swapping the rows out from under a half-typed
        /// name loses the typing, and a pane refreshes itself for all sorts of
        /// reasons the person renaming a file doesn't care about. The rows on
        /// screen and `entries` have to move together, or row indices start
        /// addressing the wrong files.
        func setEntries(_ new: [FileEntry], in table: NSTableView) {
            if let edit {
                if new.contains(where: { $0.id == edit.id }) {
                    pendingEntries = new
                    return
                }
                // The row being edited is gone — deleted, or the pane has moved
                // on. Nothing left to hold the listing back for.
                self.edit?.isCancelled = true
                closeEditor()
            }
            pendingEntries = nil
            entries = new
            table.reloadData()
        }

        /// Let in whatever the pane tried to show while the editor was open.
        private func applyPendingEntries() {
            guard let pending = pendingEntries, let table else { return }
            pendingEntries = nil
            entries = pending
            table.reloadData()
        }

        func syncRenaming(_ id: FileEntry.ID?, in table: NSTableView) {
            guard id != renamingShown else { return }
            renamingShown = id
            if let id {
                beginEditing(id, in: table)
            } else if edit != nil {
                edit?.isCancelled = true
                closeEditor()
            }
        }

        private func beginEditing(_ id: FileEntry.ID, in table: NSTableView) {
            guard let row = entries.firstIndex(where: { $0.id == id }),
                  let entry = entry(at: row) else { clearRenaming(); return }
            table.scrollRowToVisible(row)
            let column = max(table.column(withIdentifier: Column.name), 0)
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true)
                    as? NSTableCellView,
                  let field = cell.textField else { clearRenaming(); return }

            edit = Edit(id: id, original: entry.name)
            field.delegate = self
            dressForEditing(field)
            guard table.window?.makeFirstResponder(field) == true else {
                edit = nil
                dressAsLabel(field)
                clearRenaming()
                return
            }
            // Finder preselects the name and leaves the extension alone, so
            // retyping a name doesn't quietly change what the file is.
            field.currentEditor()?.selectedRange =
                NSRange(location: 0, length: Self.stem(of: entry).utf16.count)
        }

        /// Hand focus back to the table, which is what actually ends an edit:
        /// `controlTextDidEndEditing` then does the rest.
        private func closeEditor() {
            guard edit != nil, let table else { return }
            table.window?.makeFirstResponder(table)
        }

        /// The part of a name Finder preselects: everything before the last dot.
        /// A folder is all name, and so is a dot-file — the dot that starts
        /// `.gitignore` separates nothing.
        static func stem(of entry: FileEntry) -> String {
            let name = entry.name
            guard !entry.isDirectory else { return name }
            let body = name.dropFirst(name.hasPrefix(".") ? 1 : 0)
            guard let dot = body.lastIndex(of: "."), dot != body.startIndex else { return name }
            return String(name[name.startIndex..<dot])
        }

        /// One text field, two looks: the label the row normally shows turns
        /// into an editable field for the length of the edit and back again
        /// after, so nothing has to be swapped in and out of the cell.
        private func dressForEditing(_ field: NSTextField) {
            field.isEditable = true
            field.isSelectable = true
            field.isBezeled = true
            field.bezelStyle = .squareBezel
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.focusRingType = .default
            field.usesSingleLineMode = true
            // Whatever the row is, its editor is not the thing to fade out.
            field.alphaValue = 1
            // Truncation belongs to a label; a name being edited scrolls.
            field.lineBreakMode = .byClipping
            (field.cell as? NSTextFieldCell)?.isScrollable = true
        }

        private func dressAsLabel(_ field: NSTextField) {
            field.isEditable = false
            field.isSelectable = false
            field.isBezeled = false
            field.isBordered = false
            field.drawsBackground = false
            field.backgroundColor = .clear
            field.focusRingType = .none
            field.lineBreakMode = .byTruncatingMiddle
            (field.cell as? NSTextFieldCell)?.isScrollable = false
        }

        /// Refuse to close on a name no filesystem here would take, the way
        /// Finder refuses: the editor stays open with the typing still in it.
        func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
            guard let edit, !edit.isCancelled else { return true }
            let typed = fieldEditor.string.trimmingCharacters(in: .whitespacesAndNewlines)
            // An empty field is a change of mind, not a bad name: it reverts.
            guard !typed.isEmpty, typed != edit.original else { return true }
            guard !typed.contains("/"), typed != ".", typed != ".." else {
                NSSound.beep()
                return false
            }
            // A name that's already taken. Worth catching here rather than
            // letting it through: SFTP renames with OVERWRITE, WebDAV MOVEs
            // with `Overwrite: T`, and most FTP servers replace on RNTO, so
            // the file that was already wearing this name would go, with
            // nothing asked and nothing to undo it with. Matched exactly —
            // a case-sensitive server is entitled to hold both spellings.
            guard !entries.contains(where: { $0.id != edit.id && $0.name == typed }) else {
                NSSound.beep()
                return false
            }
            return true
        }

        func control(
            _ control: NSControl, textView: NSTextView, doCommandBy selector: Selector
        ) -> Bool {
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                edit?.isCancelled = true
                closeEditor()
                return true
            case #selector(NSResponder.insertTab(_:)):
                edit?.advance = 1
                closeEditor()
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                edit?.advance = -1
                closeEditor()
                return true
            default:
                // Return, and everything else, the field editor handles itself.
                return false
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let edit, let field = notification.object as? NSTextField else { return }
            // Cleared first: making the table first responder below comes back
            // through here, and the second pass has nothing left to do.
            self.edit = nil
            field.delegate = nil

            let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let accepted = !edit.isCancelled && !typed.isEmpty && typed != edit.original
            // A refused edit puts the old name back on screen. An accepted one
            // leaves the new one there, and the listing that follows confirms
            // it — or, if the server said no, quietly puts it right again.
            if !accepted { field.stringValue = edit.original }
            dressAsLabel(field)
            if let entry = entries.first(where: { $0.id == edit.id }) {
                field.alphaValue = alpha(for: entry)
            }
            // Return leaves the field holding focus, and a label doesn't want
            // it: the list has to have it back, or the arrow keys and F2 have
            // nowhere to land.
            if edit.advance == 0, let table, table.window?.firstResponder !== table {
                table.window?.makeFirstResponder(table)
            }
            applyPendingEntries()
            if accepted, let entry = entries.first(where: { $0.id == edit.id }) {
                parent.commitRename(entry, typed)
            }
            advance(by: edit.advance, from: edit.id)
        }

        /// Tab carries the edit on to the next row, as it does in Finder.
        private func advance(by delta: Int, from id: FileEntry.ID) {
            guard delta != 0, let table,
                  let row = entries.firstIndex(where: { $0.id == id }),
                  entries.indices.contains(row + delta)
            else { clearRenaming(); return }

            let next = entries[row + delta].id
            renamingShown = next
            parent.renaming = next
            parent.selection = [next]
            applySelection([next], to: table)
            beginEditing(next, in: table)
        }

        /// Put the binding back to nil now the editor is gone. A new listing
        /// can tear an editor down from inside `updateNSView`, when SwiftUI is
        /// mid-pass and won't take a write, so this one waits for the pass to
        /// finish — and stands down if another edit started in the meantime.
        private func clearRenaming() {
            guard parent.renaming != nil else { return }
            Task { [weak self] in
                guard let self, self.edit == nil else { return }
                self.parent.renaming = nil
            }
        }

        // MARK: Quick Look

        /// Bring the panel in line with the state the model holds.
        func syncQuickLook(_ state: AppModel.QuickLookState?) {
            guard state != quickLookShown else { return }
            quickLookShown = state
            guard let table = table as? FileTableView else { return }
            // The panel is told the file's own name whatever it's rendering, so
            // a placeholder page doesn't put "Loading.html" in the title bar.
            table.previewItem = state?.url.map {
                PreviewItem(url: $0, title: state?.title)
            }
            guard let panel = QLPreviewPanel.shared() else { return }

            guard let state else {
                // Only close a panel we're actually driving: in the same pass
                // the other pane may have taken it over.
                if panel.isVisible, panel.dataSource === table { panel.orderOut(nil) }
                return
            }
            guard panel.isVisible else {
                // There is always something to show now — the file, or a page
                // standing in for it — so the panel opens on the keystroke
                // rather than whenever the bytes happen to arrive.
                //
                // Ordering it in makes it ask the responder chain who's driving,
                // which lands on the focused table.
                if state.url != nil { panel.makeKeyAndOrderFront(nil) }
                return
            }
            // Already up: either it's ours to reload, or it's the other pane's
            // and control has to change hands first.
            if panel.dataSource !== table { panel.updateController() }
            panel.reloadData()
            // A panel that had nothing to show is sitting on no item at all;
            // point it at the one that has just arrived.
            if state.url != nil, panel.currentPreviewItemIndex != 0 {
                panel.currentPreviewItemIndex = 0
            }
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            guard let entry = entry(at: sender.clickedRow) else { return }
            parent.activate(entry)
        }

        // MARK: Dragging out

        func tableView(
            _ tableView: NSTableView, pasteboardWriterForRow row: Int
        ) -> NSPasteboardWriting? {
            entry(at: row).flatMap(parent.dragItem)
        }

        /// Tells the table a drag actually started, so the click that began it
        /// isn't also taken for a click-pause-click rename.
        func tableView(
            _ tableView: NSTableView,
            draggingSession session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint,
            forRowIndexes rowIndexes: IndexSet
        ) {
            (tableView as? FileTableView)?.didDrag = true
        }

        // MARK: Dropping in

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation dropOperation: NSTableView.DropOperation
        ) -> NSDragOperation {
            // Never between two rows: a listing is sorted, so an insertion point
            // means nothing. A drop is either *into* a folder, or into the
            // folder on screen — which is what row -1 means to the table.
            if dropOperation == .on, let entry = entry(at: row), entry.isDirectory {
                if isSelfDrag(info, onto: entry) { return [] }
                tableView.setDropRow(row, dropOperation: .on)
            } else {
                tableView.setDropRow(-1, dropOperation: .on)
            }
            return NSEvent.modifierFlags.contains(.command) ? .move : .copy
        }

        /// A folder can't be dropped into itself.
        private func isSelfDrag(_ info: NSDraggingInfo, onto folder: FileEntry) -> Bool {
            FileDrag.payloads(on: info.draggingPasteboard)
                .flatMap(\.entries)
                .contains { $0.path == folder.path }
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            let folder = entry(at: row).flatMap { $0.isDirectory ? $0.path : nil }
            let move = NSEvent.modifierFlags.contains(.command)
            return parent.acceptDrop(info.draggingPasteboard, folder, move)
        }
    }
}

/// What the Quick Look panel renders, and what it calls it.
///
/// The two come apart on a server: while the copy is on its way the panel is
/// pointed at a placeholder page, and the title has to keep naming the file the
/// user is actually looking at.
private final class PreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String?) {
        previewItemURL = url
        previewItemTitle = title
    }
}

// MARK: - The table view

/// Keyboard and menu behaviour that belongs to the view rather than the
/// delegate, plus the one thing the table has to be told: that its own rows may
/// be dragged anywhere, so a drop inside the app isn't refused.
private final class FileTableView: NSTableView {
    weak var coordinator: FileTable.Coordinator?
    /// What the Quick Look panel is showing while this table drives it: the
    /// file itself, or the page standing in for one still on its way. nil only
    /// when there is no panel to feed.
    var previewItem: PreviewItem?
    /// Watches keys while the panel is ours. See `startWatchingKeys`.
    private var keyMonitor: Any?
    /// Set by the data source when a drag actually leaves the table, so the
    /// click that started the drag isn't also read as a click on a name.
    var didDrag = false
    /// Finder's click-pause-click rename, waiting out the double-click window.
    private var pendingRename: DispatchWorkItem?

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        coordinator?.parent.becameActive()
        return super.becomeFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        cancelPendingRename()
        let bare = event.isUnmodified
        switch event.charactersIgnoringModifiers {
        case " " where bare:
            coordinator?.parent.keyCommand(.quickLook)
        case "\r" where bare:
            coordinator?.parent.keyCommand(.open)
        case "\u{1B}" where bare:
            coordinator?.parent.keyCommand(.clearSelection)
        case String(UnicodeScalar(0xF705)!) where bare:  // F2
            coordinator?.parent.keyCommand(.rename)
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: - Click to rename

    /// Finder's other way into a rename: click the name of the row that is
    /// already selected, pause, and it turns into an editor.
    ///
    /// The pause is the double-click window — a second click cancels this one,
    /// which is what keeps opening an item from turning into renaming it. The
    /// wait can't be shorter for the same reason.
    override func mouseDown(with event: NSEvent) {
        cancelPendingRename()
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        // Only the row that was *already* the whole selection, and only its
        // name: a first click selects, and the empty space beside a name isn't
        // aiming at the name.
        let armed = event.isUnmodified && event.clickCount == 1 && row >= 0
            && selectedRowIndexes == IndexSet(integer: row) && hitsName(at: point, row: row)
        didDrag = false

        // Doesn't return until the mouse does: selection, double-clicks and
        // drag tracking all happen inside here.
        super.mouseDown(with: event)

        guard armed, !didDrag, selectedRowIndexes == IndexSet(integer: row),
              let id = coordinator?.entry(at: row)?.id else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window?.firstResponder === self,
                      self.selectedRowIndexes.count == 1,
                      self.coordinator?.entry(at: self.selectedRow)?.id == id
                else { return }
                self.pendingRename = nil
                self.coordinator?.parent.renaming = id
            }
        }
        pendingRename = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + NSEvent.doubleClickInterval + 0.25, execute: work
        )
    }

    private func cancelPendingRename() {
        pendingRename?.cancel()
        pendingRename = nil
    }

    /// Does this point land on the name itself, rather than on the empty space
    /// the name column leaves after it?
    private func hitsName(at point: NSPoint, row: Int) -> Bool {
        let column = column(withIdentifier: FileTable.Column.name)
        guard column >= 0,
              let cell = view(atColumn: column, row: row, makeIfNecessary: false)
                as? NSTableCellView,
              let field = cell.textField
        else { return false }
        var frame = convert(field.frame, from: cell)
        frame.size.width = min(frame.width, field.attributedStringValue.size().width + 4)
        return frame.contains(point)
    }

    // MARK: - Quick Look

    // AppKit hands the shared Quick Look panel to whoever in the responder chain
    // claims it, so the table drives the panel rather than the model: the focused
    // table is the pane the panel belongs to. Driving it here instead of through
    // SwiftUI's `.quickLookPreview` is also what makes the arrow keys work — the
    // panel offers its key events to its delegate first, and that's us.

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
        startWatchingKeys()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if panel.dataSource === self {
            panel.dataSource = nil
            panel.delegate = nil
        }
        previewItem = nil
        stopWatchingKeys()
        // Closed for good, or handed to the other pane — the model tells those
        // apart; from here both mean this table is done with it.
        coordinator?.parent.previewEnded()
    }

    deinit { MainActor.assumeIsolated { stopWatchingKeys() } }

    /// Take the arrow keys before the panel gets them.
    ///
    /// `previewPanel(_:handle:)` is the documented hook, but it only sees what
    /// the panel and the preview itself haven't already taken — a preview that
    /// scrolls, or a panel build that navigates on its own, and the keys never
    /// reach us. A local monitor sees every key event the app dispatches, ahead
    /// of the panel, so this works whatever the preview happens to be.
    private func startWatchingKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let panel = QLPreviewPanel.shared(),
                      panel.isVisible, panel.isKeyWindow, panel.dataSource === self
                else { return event }
                // Only while the panel has the keyboard: back in the list, the
                // table moves the selection itself and the panel follows.
                return self.takes(event) ? nil : event
            }
        }
    }

    private func stopWatchingKeys() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Keys the list still owns while the panel has the keyboard.
    private func takes(_ event: NSEvent) -> Bool {
        stepping(on: event) || opening(on: event)
    }

    /// Return opens what's on screen in its usual app, as it does in the list.
    ///
    /// This is also the way out of a preview the panel had to decline — a file
    /// too large to fetch on spec still opens, and a film still streams.
    private func opening(on event: NSEvent) -> Bool {
        guard event.isUnmodified, event.charactersIgnoringModifiers == "\r" else { return false }
        coordinator?.parent.keyCommand(.open)
        return true
    }

    /// Move the selection if this is an arrow key. Answers whether it was one.
    private func stepping(on event: NSEvent) -> Bool {
        guard event.isUnmodified,
              let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value
        else { return false }

        switch key {
        case 0xF700, 0xF702: return stepSelection(by: -1)  // up, left
        case 0xF701, 0xF703: return stepSelection(by: 1)   // down, right
        default: return false
        }
    }

    /// Arrow keys page through the folder while the panel is up, exactly as they
    /// do when it's closed: the panel is key, so these events never reach the
    /// table on their own. Moving the selection is all it takes — the panel
    /// follows it.
    private func stepSelection(by delta: Int) -> Bool {
        let count = numberOfRows
        guard count > 0 else { return false }
        // Anything other than a single selected row starts from an end.
        let current = selectedRowIndexes.count == 1 ? selectedRow : -1
        let next = current < 0 ? (delta > 0 ? 0 : count - 1) : current + delta
        // At either end, stay put — but still swallow the key, so the panel
        // doesn't beep at a folder it has already reached the bottom of.
        guard next >= 0, next < count else { return true }
        selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        scrollRowToVisible(next)
        return true
    }

    // MARK: - Cut, copy, paste

    // The standard Edit menu sends these up the responder chain, so they work
    // while the list has the keyboard and a text field keeps its own.

    @objc func copy(_ sender: Any?) { coordinator?.parent.copySelection(false) }
    @objc func cut(_ sender: Any?) { coordinator?.parent.copySelection(true) }
    @objc func paste(_ sender: Any?) { coordinator?.parent.paste() }

    /// Right-click acts on the row it landed on, selecting it first when it
    /// wasn't already part of the selection — as every file manager does.
    override func menu(for event: NSEvent) -> NSMenu? {
        cancelPendingRename()
        guard let coordinator else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)

        if row >= 0, !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else if row < 0 {
            deselectAll(nil)
        }
        window?.makeFirstResponder(self)

        let ids = Set(selectedRowIndexes.compactMap { coordinator.entry(at: $0)?.id })
        return coordinator.parent.menu(row < 0 ? [] : ids)
    }
}

extension FileTableView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)), #selector(cut(_:)):
            return numberOfSelectedRows > 0
        case #selector(paste(_:)):
            return coordinator?.parent.canPaste() ?? false
        default:
            return true
        }
    }
}

// MARK: - Quick Look panel

extension FileTableView: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewItem == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewItem
    }

    /// Keys the panel doesn't want come here before it beeps at them. The
    /// monitor above normally takes the arrows first; this is the belt to its
    /// braces, and costs nothing when it never fires.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        event.type == .keyDown && takes(event)
    }

    /// The row the panel zooms out of and back into. A row that has been
    /// scrolled out of sight has no frame to fly from, so the panel just fades.
    func previewPanel(
        _ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!
    ) -> NSRect {
        let row = selectedRow
        guard row >= 0 else { return .zero }
        let rect = rect(ofRow: row)
        guard visibleRect.intersects(rect) else { return .zero }
        return window?.convertToScreen(convert(rect, to: nil)) ?? .zero
    }
}

// MARK: - Modifiers

extension NSEvent {
    /// True when no modifier the user actually pressed is held.
    ///
    /// `.function` and `.numericPad` are not modifiers anyone holds down: AppKit
    /// sets them on the arrow keys and the F-keys to say what kind of key it is.
    /// Testing `modifierFlags.isEmpty` therefore rejects exactly the keys a file
    /// list cares about — which is why a bare arrow key, or F2, looked to this
    /// table as though ⌘ were being held.
    var isUnmodified: Bool {
        modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.function, .numericPad])
            .isEmpty
    }
}
