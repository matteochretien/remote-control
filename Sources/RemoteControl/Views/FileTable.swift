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
    /// Sizes worked out on request, and the ones still being counted.
    let folderSizes: [String: FolderSize]
    let measuring: Set<String>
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
    /// Show this entry in the Quick Look panel, opening it if it's closed. Also
    /// how the arrow keys move the panel while it's up.
    var preview: (FileEntry) -> Void
    /// The panel closed; whatever it was showing can go.
    var previewEnded: () -> Void
    var dragItem: (FileEntry) -> NSPasteboardWriting?
    /// A drop landed. `directory` is nil when it belongs in the folder on screen.
    var acceptDrop: (NSPasteboard, String?, Bool) -> Bool
    /// Menu for a right-click; the set is empty when it landed past the rows.
    var menu: (Set<FileEntry.ID>) -> NSMenu?

    enum Key { case quickLook, open, clearSelection, rename }

    private enum Column {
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
            context.coordinator.entries = entries
            table.reloadData()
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

        context.coordinator.applySelection(selection, to: table)
        context.coordinator.syncQuickLook(quickLook)

        if context.coordinator.scrollToken != scrollToken {
            context.coordinator.scrollToken = scrollToken
            if !entries.isEmpty { table.scrollRowToVisible(0) }
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: FileTable
        var entries: [FileEntry] = []
        var sizesShown: [String: FolderSize] = [:]
        var measuringShown: Set<String> = []
        var scrollToken = ""
        /// What the panel was last told to show, so an unchanged state doesn't
        /// reload it on every SwiftUI pass.
        private(set) var quickLookShown: AppModel.QuickLookState?
        weak var table: NSTableView?
        /// Set while the selection is being pushed *into* the table, so the
        /// change coming back out isn't mistaken for the user's doing.
        private var isApplyingSelection = false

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
                cell.imageView?.image = NSImage(
                    systemSymbolName: entry.symbol, accessibilityDescription: nil
                )
                cell.imageView?.contentTintColor = entry.isDirectory
                    ? .controlAccentColor : .secondaryLabelColor
                cell.textField?.stringValue = entry.name
                cell.textField?.alphaValue = entry.isHidden ? 0.55 : 1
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

        // MARK: Quick Look

        /// Bring the panel in line with the state the model holds.
        func syncQuickLook(_ state: AppModel.QuickLookState?) {
            guard state != quickLookShown else { return }
            quickLookShown = state
            guard let table = table as? FileTableView else { return }
            table.previewURL = state?.url
            guard let panel = QLPreviewPanel.shared() else { return }

            guard let state else {
                // Only close a panel we're actually driving: in the same pass
                // the other pane may have taken it over.
                if panel.isVisible, panel.dataSource === table { panel.orderOut(nil) }
                return
            }
            guard panel.isVisible else {
                // Nothing to show yet — a copy still coming down from a server.
                // Opening an empty panel only to fill it in a moment later is
                // worse than opening it once, when the file is actually here.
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

// MARK: - The table view

/// Keyboard and menu behaviour that belongs to the view rather than the
/// delegate, plus the one thing the table has to be told: that its own rows may
/// be dragged anywhere, so a drop inside the app isn't refused.
private final class FileTableView: NSTableView {
    weak var coordinator: FileTable.Coordinator?
    /// The copy the Quick Look panel is showing while this table drives it.
    /// nil while a remote file is still downloading, and for anything that has
    /// no preview — the panel shows itself empty until one arrives.
    var previewURL: URL?
    /// Watches keys while the panel is ours. See `startWatchingKeys`.
    private var keyMonitor: Any?

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        coordinator?.parent.becameActive()
        return super.becomeFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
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
        previewURL = nil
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
                return self.stepping(on: event) ? nil : event
            }
        }
    }

    private func stopWatchingKeys() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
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

    /// Right-click acts on the row it landed on, selecting it first when it
    /// wasn't already part of the selection — as every file manager does.
    override func menu(for event: NSEvent) -> NSMenu? {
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

// MARK: - Quick Look panel

extension FileTableView: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }

    /// Keys the panel doesn't want come here before it beeps at them. The
    /// monitor above normally takes the arrows first; this is the belt to its
    /// braces, and costs nothing when it never fires.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        event.type == .keyDown && stepping(on: event)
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
