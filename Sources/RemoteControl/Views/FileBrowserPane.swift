import AppKit
import SwiftUI
import UniformTypeIdentifiers
import RemoteControlKit

struct FileBrowserPane: View {
    @Bindable var app: AppModel
    @Bindable var pane: PaneModel

    @State private var newFolderName = ""
    @State private var showNewFolder = false
    /// The row the table is editing in place, by id. The editor lives in the
    /// table; this is only how a menu or a key press reaches it.
    @State private var renaming: FileEntry.ID?
    @State private var sudoPassword = ""

    private var otherPane: PaneModel { app.other(than: pane) }

    var body: some View {
        VStack(spacing: 8) {
            headerBar
            Breadcrumb(
                path: pane.path,
                isLocal: pane.isLocal,
                isEditing: $pane.isEditingPath,
                onNavigate: { target in Task { await pane.navigate(to: target) } },
                onSubmit: { typed in Task { await pane.navigate(toTyped: typed) } }
            )
            if pane.pendingElevation != nil { elevationBanner }
            fileList
                .overlay { if pane.isLoading { ProgressView().controlSize(.small) } }
            if let error = pane.errorMessage { errorBar(error) }
        }
        .padding(10)
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") {
                let name = newFolderName
                Task { await pane.makeDirectory(named: name) }
                newFolderName = ""
            }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        }
        .sheet(isPresented: $pane.isAskingForSudoPassword) {
            SudoPasswordSheet(
                serverName: pane.title,
                action: pane.pendingElevation?.describedAction ?? "continue",
                password: $sudoPassword,
                onCancel: {
                    sudoPassword = ""
                    Task { await pane.cancelSudoPrompt() }
                },
                onSubmit: {
                    let entered = sudoPassword
                    sudoPassword = ""
                    Task { await pane.submitSudoPassword(entered) }
                }
            )
        }
    }

    /// Raise the shared confirmation dialog, which lives on the model so the
    /// menu command and the context menu reach the same one.
    private func confirmDelete(_ targets: [FileEntry]) {
        app.requestDelete(targets, in: pane)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 6) {
            sourcePicker
            if pane.isElevated { adminBadge }
            Spacer(minLength: 4)
            controls
        }
    }

    private var sourcePicker: some View {
        Menu {
            // Disks come and go while the app is running, so this list is built
            // fresh each time the menu opens — a key plugged in a second ago is
            // already there.
            Section("Locations") {
                ForEach(app.localSources) { sourceButton($0) }
            }
            if !app.serverSources.isEmpty {
                Section("Servers") {
                    ForEach(app.serverSources) { sourceButton($0) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: pane.symbol)
                    .foregroundStyle(.tint)
                Text(pane.title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Choose what this pane shows")
    }

    private func sourceButton(_ option: AppModel.SourceOption) -> some View {
        Button {
            Task { await app.select(option.source, in: pane) }
        } label: {
            Label(option.title, systemImage: option.symbol)
        }
    }

    private var adminBadge: some View {
        Button {
            Task { await pane.dropElevation() }
        } label: {
            Label("Admin", systemImage: "lock.open.fill")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .background(Color.accentColor.opacity(0.15), in: Capsule())
        .foregroundStyle(.tint)
        .help("Operations run with sudo. Click to return to normal privileges.")
    }

    private var controls: some View {
        // ControlGroup keeps these compact so the header survives a narrow pane.
        ControlGroup {
            Button { Task { await pane.goUp() } } label: { Image(systemName: "arrow.up") }
                .help("Parent folder")
            Button { Task { await pane.goHome() } } label: { Image(systemName: "house") }
                .help("Home")
            Button { Task { await pane.load() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh")
            Button { showNewFolder = true } label: { Image(systemName: "folder.badge.plus") }
                .help("New folder")
            Button {
                app.revealInFinder(pane.selectedEntries, in: pane)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .disabled(!app.canRevealInFinder(pane))
            .help(pane.selection.isEmpty
                  ? "Open this folder in Finder"
                  : "Show the selection in Finder")
            Button { app.openInTerminal(pane) } label: { Image(systemName: "terminal") }
                .disabled(!app.canOpenTerminal(in: pane))
                .help(pane.isLocal
                      ? "Open a terminal in this folder"
                      : "Open an SSH session on \(pane.title) in this folder")
            Button {
                pane.showHiddenFiles.toggle()
            } label: {
                Image(systemName: pane.showHiddenFiles ? "eye" : "eye.slash")
            }
            .help(pane.showHiddenFiles
                  ? "Hide hidden files"
                  : "Show hidden files (\(pane.hiddenCount) hidden)")
        }
        .controlGroupStyle(.navigation)
        .controlSize(.small)
        .fixedSize()
    }

    // MARK: - Banners

    @ViewBuilder
    private var elevationBanner: some View {
        if let pending = pane.pendingElevation {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("You don’t have permission to \(pending.describedAction).")
                        .font(.caption.weight(.medium))
                    Text("Retry using sudo on \(pane.title)?")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Dismiss") { Task { await pane.cancelSudoPrompt() } }
                    .controlSize(.small)
                Button("Retry as Admin") {
                    Task { await pane.requestElevation() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func errorBar(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - List

    private var fileList: some View {
        FileTable(
            entries: pane.visibleEntries,
            selection: $pane.selection,
            renaming: $renaming,
            folderSizes: pane.folderSizes,
            measuring: pane.measuring,
            cutPaths: app.cutPaths(in: pane),
            scrollToken: pane.path,
            quickLook: app.quickLookState(for: pane),
            activate: { entry in Task { await activate(entry) } },
            // Menu commands act on whichever pane you last worked in.
            becameActive: { app.markActive(pane) },
            keyCommand: handle(_:),
            copySelection: { cut in
                app.copyToClipboard(pane.selectedEntries, from: pane, cut: cut)
            },
            paste: { Task { await app.paste(into: pane) } },
            canPaste: { app.canPaste },
            preview: { entry in app.showQuickLook(entry, from: pane) },
            previewEnded: {
                // Only when it's still ours: the other pane may have just taken
                // the panel over, and its preview mustn't be thrown away.
                if app.quickLookState(for: pane) != nil { app.closeQuickLook() }
            },
            commitRename: { entry, newName in
                Task { await pane.rename(entry, to: newName) }
            },
            dragItem: { entry in FileDrag.pasteboardItem(for: entry, in: pane, app: app) },
            acceptDrop: { pasteboard, folder, move in
                accept(pasteboard, into: folder ?? pane.path, move: move)
            },
            menu: { ids in NSHostingMenu(rootView: rowMenu(for: ids)) }
        )
        .surface()
    }

    // MARK: - Keys and drops

    private func handle(_ key: FileTable.Key) {
        switch key {
        case .quickLook: _ = quickLookSelection()
        case .open: _ = openSelection()
        case .clearSelection: pane.selection = []
        case .rename: _ = beginRename()
        }
    }

    /// Take a drop into `directory`.
    ///
    /// A drag that began in one of our own panes names the rows it carries,
    /// which is what lets a server-to-server drop go straight across without
    /// the bytes ever reaching this Mac; anything else is files from Finder.
    /// The work is started and the drop reported as accepted — the table wants
    /// its answer now, and a transfer takes as long as it takes.
    private func accept(_ pasteboard: NSPasteboard, into directory: String, move: Bool) -> Bool {
        let payloads = FileDrag.payloads(on: pasteboard)
        if !payloads.isEmpty {
            Task { await app.receiveDrop(payloads, onto: pane, directory: directory, move: move) }
            return true
        }
        let urls = FileDrag.fileURLs(on: pasteboard)
        guard !urls.isEmpty else { return false }
        Task { await app.receiveDrop(urls, onto: pane, directory: directory) }
        return true
    }

    /// Start renaming the selected item in the row itself. Return commits,
    /// Escape puts the old name back, Tab carries on to the next row — the
    /// table runs all three.
    private func beginRename() -> KeyPress.Result {
        guard let entry = pane.selectedEntries.first, pane.selectedEntries.count == 1 else {
            return .ignored
        }
        renaming = entry.id
        return .handled
    }

    private func quickLookSelection() -> KeyPress.Result {
        guard let entry = pane.selectedEntries.first else { return .ignored }
        app.showQuickLook(entry, from: pane)
        return .handled
    }

    private func openSelection() -> KeyPress.Result {
        guard let entry = pane.selectedEntries.first else { return .ignored }
        Task { await activate(entry) }
        return .handled
    }

    /// Double-click / Return: folders navigate, files open in their default app.
    private func activate(_ entry: FileEntry) async {
        await app.activate(entry, in: pane)
    }

    /// Menu for a right-click. `ids` is empty when the click landed on empty
    /// space below the rows, which gets the folder-level menu instead.
    @ViewBuilder
    private func rowMenu(for ids: Set<FileEntry.ID>) -> some View {
        let targets = pane.entries(ids: ids)

        if targets.isEmpty {
            emptySpaceMenu
        } else {
            let single = targets.count == 1 ? targets[0] : nil

            Button("Open") {
                if let single { Task { await activate(single) } }
            }
            .disabled(single == nil)

            // A folder has a preview too, but only when it's on this Mac —
            // there is nothing to download for one on a server.
            if let single, pane.isLocal || !single.isDirectory {
                Button("Quick Look") { app.showQuickLook(single, from: pane) }
            }

            if app.canRevealInFinder(pane) {
                Button("Show in Finder") { app.revealInFinder(targets, in: pane) }
            }

            Divider()

            Button("Cut") { app.copyToClipboard(targets, from: pane, cut: true) }
            Button("Copy") { app.copyToClipboard(targets, from: pane, cut: false) }
            if app.canPaste {
                Button("Paste") { Task { await app.paste(into: pane) } }
            }

            Divider()

            Button(transferVerb(plural: targets.count > 1)) {
                Task { await app.transfer(targets, from: pane, to: otherPane, move: false) }
            }
            Button("Move to \(otherPane.title)") {
                Task { await app.transfer(targets, from: pane, to: otherPane, move: true) }
            }

            Divider()

            Button("Rename") {
                if let single { renaming = single.id }
            }
            .disabled(single == nil)

            Button("Delete", role: .destructive) { confirmDelete(targets) }

            Divider()

            let folders = targets.filter(\.isDirectory)
            if !folders.isEmpty {
                Button(folders.count == 1 ? "Calculate Size" : "Calculate Sizes") {
                    pane.measureSizes(of: folders)
                }
                .help("Add up everything inside, which the server doesn't report on its own")
            }

            Button("Get Info") {
                if let single { app.inspect(single, from: pane) }
            }
            .disabled(single == nil)
        }
    }

    @ViewBuilder
    private var emptySpaceMenu: some View {
        Button("New Folder…") { showNewFolder = true }
        if app.canPaste {
            Button("Paste") { Task { await app.paste(into: pane) } }
        }
        Button("Refresh") { Task { await pane.load() } }
        Divider()
        if app.canRevealInFinder(pane) {
            Button("Open in Finder") { app.revealInFinder([], in: pane) }
        }
        Button("Open in Terminal") { app.openInTerminal(pane) }
            .disabled(!app.canOpenTerminal(in: pane))
        Divider()
        Button(pane.showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files") {
            pane.showHiddenFiles.toggle()
        }
    }

    /// "Download to …" when the other side is this Mac, otherwise "Copy to …".
    private func transferVerb(plural: Bool) -> String {
        let noun = plural ? "Items" : "Item"
        if otherPane.isLocal && !pane.isLocal {
            return "Download \(noun) to \(otherPane.title)"
        }
        if !otherPane.isLocal && pane.isLocal {
            return "Upload \(noun) to \(otherPane.title)"
        }
        return "Copy \(noun) to \(otherPane.title)"
    }
}

// MARK: - Sudo prompt

struct SudoPasswordSheet: View {
    let serverName: String
    let action: String
    @Binding var password: String
    let onCancel: () -> Void
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Administrator password", systemImage: "lock.shield")
                .font(.headline)
            Text("**\(serverName)** requires a sudo password to \(action).")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("It is kept in memory for this session only — never written to disk, the Keychain, or a log — and is discarded after 5 minutes unused, when you leave admin mode, and on disconnect.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(onSubmit)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Authenticate", action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

// MARK: - Breadcrumb

/// Clickable path segments for quick navigation up the tree — and, when clicked
/// anywhere that isn't a segment, an editable field for typing a location.
struct Breadcrumb: View {
    let path: String
    let isLocal: Bool
    @Binding var isEditing: Bool
    let onNavigate: (String) -> Void
    let onSubmit: (String) -> Void

    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var segments: [(name: String, path: String)] {
        let parts = path.split(separator: "/").map(String.init)
        if path.hasPrefix("/") {
            var result: [(String, String)] = [("/", "/")]
            var accum = ""
            for part in parts {
                accum += "/" + part
                result.append((part, accum))
            }
            return result
        } else {
            // Relative path (e.g. SFTP "." home-relative listings).
            var result: [(String, String)] = []
            var accum = ""
            for part in parts {
                accum = accum.isEmpty ? part : accum + "/" + part
                result.append((part, accum))
            }
            return result
        }
    }

    var body: some View {
        Group {
            if isEditing { editor } else { trail }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
        .overlay { Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1) }
    }

    private var editor: some View {
        TextField("Path", text: $draft)
            .textFieldStyle(.plain)
            .font(.caption)
            .focused($fieldFocused)
            // Seed from the pane's own path each time the field opens, so an
            // abandoned edit never comes back on the next click.
            .onAppear { draft = path }
            // Focus in a `task` rather than `onAppear`: asking for first
            // responder in the same pass that creates the field is a coin flip.
            .task { fieldFocused = true }
            .onSubmit { onSubmit(draft) }
            // Escape leaves without going anywhere, as it does in Finder's
            // Go to Folder sheet.
            .onExitCommand { isEditing = false }
            // Clicking away is an abandonment too — a field that stays open
            // behind you would swallow the next keystroke meant for the list.
            .onChange(of: fieldFocused) { _, focused in
                if !focused { isEditing = false }
            }
            // Matches the segments' insets (10 on the row + 5 on the label), so
            // the text sits where the path was and the bar keeps its height.
            .padding(.horizontal, 15)
            .padding(.vertical, 8)
    }

    private var trail: some View {
        segmentRow
            // Blank space in the bar starts an edit, the way an address bar
            // does. Segment buttons are hit first, so they still navigate.
            .contentShape(Capsule())
            .onTapGesture { isEditing = true }
            .help("Click the path to type a location")
    }

    private var segmentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        // The last segment is where we already are, so navigating
                        // would do nothing; give the click a use instead.
                        if index == segments.count - 1 {
                            isEditing = true
                        } else {
                            onNavigate(segment.path)
                        }
                    } label: {
                        Text(segment.name == "/" ? "Root" : segment.name)
                            .font(.caption.weight(index == segments.count - 1 ? .semibold : .regular))
                            .foregroundStyle(index == segments.count - 1 ? .primary : .secondary)
                            // Pad inside the label so the clickable area covers
                            // the gap around the text, not just the glyphs.
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(index == segments.count - 1 ? "Type a location" : segment.path)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
    }
}
