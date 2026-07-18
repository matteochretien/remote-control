import SwiftUI
import RemoteControlKit

struct FileBrowserPane: View {
    @Bindable var app: AppModel
    @Bindable var pane: PaneModel

    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var renameTarget: FileEntry?
    @State private var renameText = ""
    @State private var sudoPassword = ""
    @State private var deleteTargets: [FileEntry] = []
    @State private var showDeleteConfirm = false

    private var otherPane: PaneModel { app.other(than: pane) }

    var body: some View {
        VStack(spacing: 8) {
            headerBar
            Breadcrumb(path: pane.path, isLocal: pane.isLocal) { target in
                Task { await pane.navigate(to: target) }
            }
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
        .alert("Rename", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("New name", text: $renameText)
            Button("Rename") {
                if let target = renameTarget, !renameText.isEmpty, renameText != target.name {
                    let text = renameText
                    Task { await pane.rename(target, to: text) }
                }
                renameTarget = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { renameTarget = nil }
                .keyboardShortcut(.cancelAction)
        }
        .sheet(isPresented: $pane.isAskingForSudoPassword) {
            SudoPasswordSheet(
                serverName: pane.title,
                action: pane.pendingElevation?.describedAction ?? "continue",
                password: $sudoPassword,
                onCancel: {
                    sudoPassword = ""
                    pane.cancelSudoPrompt()
                },
                onSubmit: {
                    let entered = sudoPassword
                    sudoPassword = ""
                    Task { await pane.submitSudoPassword(entered) }
                }
            )
        }
        .alert(deletePrompt, isPresented: $showDeleteConfirm) {
            // Destructive default action, so Return confirms straight away.
            Button("Delete", role: .destructive) {
                let doomed = deleteTargets
                deleteTargets = []
                Task { await pane.delete(doomed) }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { deleteTargets = [] }
        } message: {
            Text("This can’t be undone.")
        }
    }

    // MARK: - Delete confirmation

    private var deletePrompt: String {
        if deleteTargets.count == 1 {
            return "Delete “\(deleteTargets[0].name)”?"
        }
        return "Delete \(deleteTargets.count) items?"
    }

    private func confirmDelete(_ targets: [FileEntry]) {
        guard !targets.isEmpty else { return }
        deleteTargets = targets
        showDeleteConfirm = true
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
            ForEach(Array(app.availableSources.enumerated()), id: \.offset) { _, option in
                Button {
                    Task { await app.select(option.source, in: pane) }
                } label: {
                    Label(option.title, systemImage: option.symbol)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: pane.isLocal ? "desktopcomputer" : "network")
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
                Button("Dismiss") { pane.cancelSudoPrompt() }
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
        List(selection: $pane.selection) {
            ForEach(pane.visibleEntries) { entry in
                FileRow(entry: entry)
                    .tag(entry.id)
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds()
        .scrollContentBackground(.hidden)
        .surface()
        // Let AppKit's table own the interaction. This gives full-row hit
        // testing (no dead zones past the file name), double-click as the
        // primary action, and right-click selecting the row it was invoked on —
        // all the things a hand-rolled tap gesture on the row got wrong.
        .contextMenu(forSelectionType: FileEntry.ID.self) { ids in
            rowMenu(for: ids)
        } primaryAction: { ids in
            guard let entry = ids.first.flatMap({ pane.entry(id: $0) }) else { return }
            Task { await activate(entry) }
        }
        .onKeyPress(.space) { quickLookSelection() }
        .onKeyPress(.return) { openSelection() }
        .onKeyPress(.escape) {
            guard !pane.selection.isEmpty else { return .ignored }
            pane.selection = []
            return .handled
        }
        // F2 renames, as it does in most file managers.
        .onKeyPress(.functionF2) { beginRename() }
        .onKeyPress(keys: [.upArrow, .downArrow, .delete], phases: .down) { press in
            switch press.key {
            case .delete where press.modifiers.contains(.command):
                // Cmd-Delete deletes, with a confirmation whose default button
                // is Delete so Return confirms immediately.
                confirmDelete(pane.selectedEntries)
                return pane.selectedEntries.isEmpty ? .ignored : .handled
            case .delete:
                // Plain Backspace goes up a level, like the Finder shortcut
                // people reach for out of browser habit.
                Task { await pane.goUp() }
                return .handled
            case .upArrow where press.modifiers.contains(.command):
                Task { await pane.goUp() }
                return .handled
            case .downArrow where press.modifiers.contains(.command):
                return openSelection()
            default:
                return .ignored
            }
        }
    }

    /// Start renaming the selected item. Confirmation is Return, cancel Escape —
    /// both come from the alert's default/cancel button roles.
    private func beginRename() -> KeyPress.Result {
        guard let entry = pane.selectedEntries.first, pane.selectedEntries.count == 1 else {
            return .ignored
        }
        renameText = entry.name
        renameTarget = entry
        return .handled
    }

    private func quickLookSelection() -> KeyPress.Result {
        guard let entry = pane.selectedEntries.first else { return .ignored }
        Task { await app.quickLook(entry, from: pane) }
        return .handled
    }

    private func openSelection() -> KeyPress.Result {
        guard let entry = pane.selectedEntries.first else { return .ignored }
        Task { await activate(entry) }
        return .handled
    }

    /// Double-click / Return: folders navigate, files open in their default app.
    private func activate(_ entry: FileEntry) async {
        if entry.isDirectory {
            await pane.open(entry)
        } else {
            await app.openInDefaultApp(entry, from: pane)
        }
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

            if let single, !single.isDirectory {
                Button("Quick Look") { Task { await app.quickLook(single, from: pane) } }
            }

            Divider()

            Button(transferVerb(plural: targets.count > 1)) {
                Task { await app.transfer(targets, from: pane, to: otherPane, move: false) }
            }
            Button("Move to \(otherPane.title)") {
                Task { await app.transfer(targets, from: pane, to: otherPane, move: true) }
            }

            Divider()

            Button("Rename…") {
                if let single {
                    renameText = single.name
                    renameTarget = single
                }
            }
            .disabled(single == nil)

            Button("Delete", role: .destructive) { confirmDelete(targets) }

            Divider()

            Button("Get Info") {
                if let single { app.inspect(single, from: pane) }
            }
            .disabled(single == nil)
        }
    }

    @ViewBuilder
    private var emptySpaceMenu: some View {
        Button("New Folder…") { showNewFolder = true }
        Button("Refresh") { Task { await pane.load() } }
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

extension KeyEquivalent {
    /// SwiftUI has no constant for the function keys. AppKit reports them in the
    /// Unicode private-use area — F2 is `NSF2FunctionKey`, U+F705.
    static let functionF2 = KeyEquivalent(Character(UnicodeScalar(0xF705)!))
}

// MARK: - Row

struct FileRow: View {
    let entry: FileEntry

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: entry.symbol)
                .foregroundStyle(entry.isDirectory ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 18)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity(entry.isHidden ? 0.55 : 1)

            Spacer(minLength: 8)

            // Fixed-width columns, always present, so values line up down the
            // list instead of shifting when a folder has no size or date.
            Text(entry.isDirectory ? "—" : FileManager.sizeString(entry.size))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 66, alignment: .trailing)
            Text(entry.modified.map { $0.formatted(.dateTime.year().month().day()) } ?? "")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(width: 84, alignment: .trailing)
        }
        .lineLimit(1)
        .padding(.vertical, 3)
        // Make the whole row width clickable — without this the trailing empty
        // space past the file name is a dead zone.
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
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

/// Clickable path segments for quick navigation up the tree.
struct Breadcrumb: View {
    let path: String
    let isLocal: Bool
    let onNavigate: (String) -> Void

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
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        onNavigate(segment.path)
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
                    .help(segment.path)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
        .overlay { Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1) }
    }
}
