import SwiftUI
import RemoteControlKit

/// "Get Info" for a file or folder: size, permissions, ownership, dates.
struct PropertiesView: View {
    let target: AppModel.InspectionTarget
    @Environment(\.dismiss) private var dismiss

    /// Filled in as the folder is walked. Nil until the first numbers arrive.
    @State private var folderSize: FolderSize?
    @State private var sizeFailure: String?

    private var entry: FileEntry { target.entry }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("General") {
                        row("Kind", kindDescription)
                        if entry.isDirectory {
                            folderSizeRow
                        } else {
                            row("Size", FileManager.sizeString(entry.size))
                            if entry.size > 0 {
                                row("Bytes", entry.size.formatted(.number) + " bytes")
                            }
                        }
                        row("Where", target.paneTitle)
                        row("Path", entry.path, monospaced: true, selectable: true)
                    }

                    section("Permissions") {
                        if let symbolic = entry.permissionString, let octal = entry.permissionOctal {
                            row("Mode", "\(symbolic)  (\(octal))", monospaced: true)
                        } else {
                            row("Mode", "Not reported by this protocol")
                        }
                        row("Owner", entry.owner ?? "—")
                        row("Group", entry.group ?? "—")
                    }

                    section("Dates") {
                        if let modified = entry.modified {
                            row("Modified", modified.formatted(date: .abbreviated, time: .shortened))
                        } else {
                            row("Modified", "Not reported")
                        }
                    }

                    if entry.isHidden || entry.isSymlink {
                        section("Flags") {
                            if entry.isHidden { row("Hidden", "Yes") }
                            if entry.isSymlink { row("Symbolic link", "Yes") }
                        }
                    }
                }
                .padding(20)
            }
            // Folders have no size of their own in any of these protocols, so
            // it has to be gathered by walking the tree. Starting when the
            // sheet opens means the number is usually there by the time you've
            // read the rest; leaving the sheet cancels the walk.
            .task(id: entry.path) {
                guard entry.isDirectory else { return }
                do {
                    folderSize = try await target.access.folderSize(of: entry.path) { partial in
                        Task { @MainActor in folderSize = partial }
                    }
                } catch is CancellationError {
                    // Sheet dismissed; nothing to report.
                } catch {
                    sizeFailure = PaneModel.message(error)
                }
            }

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 460, height: 520)
    }

    /// The running total while the folder is being walked, then the answer.
    @ViewBuilder
    private var folderSizeRow: some View {
        if let failure = sizeFailure {
            row("Size", failure)
        } else if let size = folderSize {
            row("Size", size.formattedBytes)
            row("Contents", contentsDescription(size))
            row("Bytes", size.bytes.formatted(.number) + " bytes")
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Size")
                    .foregroundStyle(.secondary)
                    .frame(width: 78, alignment: .trailing)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Adding up…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout)
        }
    }

    private func contentsDescription(_ size: FolderSize) -> String {
        var text = "\(size.files.formatted()) \(size.files == 1 ? "file" : "files")"
        if size.folders > 0 {
            text += " in \(size.folders.formatted()) \(size.folders == 1 ? "folder" : "folders")"
        }
        if size.isPartial {
            text += " — some folders couldn't be read"
        }
        return text
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: entry.symbol)
                .font(.system(size: 34))
                .foregroundStyle(entry.isDirectory ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(entry.isDirectory ? "Folder" : FileManager.sizeString(entry.size))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
    }

    private var kindDescription: String {
        if entry.isDirectory { return "Folder" }
        if entry.isSymlink { return "Symbolic link" }
        let ext = (entry.name as NSString).pathExtension
        return ext.isEmpty ? "Document" : "\(ext.uppercased()) document"
    }

    @ViewBuilder
    private func section<Content: View>(
        _ title: String,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 6) { content() }
        }
    }

    private func row(
        _ label: String,
        _ value: String,
        monospaced: Bool = false,
        selectable: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .trailing)
            Group {
                if selectable {
                    Text(value).textSelection(.enabled)
                } else {
                    Text(value)
                }
            }
            .font(monospaced ? .body.monospaced() : .body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
}
