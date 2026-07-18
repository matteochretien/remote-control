import SwiftUI
import RemoteControlKit

struct FileBrowserPane: View {
    @Bindable var model: PaneModel

    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var renameTarget: FileEntry?
    @State private var renameText = ""

    var body: some View {
        VStack(spacing: 10) {
            headerBar
            Breadcrumb(path: model.path, isLocal: model.isLocal) { target in
                Task { await model.navigate(to: target) }
            }
            fileList
                .overlay { if model.isLoading { ProgressView().controlSize(.large) } }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") {
                let name = newFolderName
                Task { await model.makeDirectory(named: name) }
                newFolderName = ""
            }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        }
        .alert("Rename", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("New name", text: $renameText)
            Button("Rename") {
                if let target = renameTarget {
                    let text = renameText
                    Task { await model.rename(target, to: text) }
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: model.isLocal ? "desktopcomputer" : "network")
                .foregroundStyle(.tint)
            Text(model.title)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            Group {
                Button { Task { await model.goUp() } } label: { Image(systemName: "arrow.up") }
                    .help("Parent folder")
                Button { Task { await model.goHome() } } label: { Image(systemName: "house") }
                    .help("Home")
                Button { Task { await model.load() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh")
                Button { showNewFolder = true } label: { Image(systemName: "folder.badge.plus") }
                    .help("New folder")
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }

    private var fileList: some View {
        List(selection: $model.selection) {
            ForEach(model.entries) { entry in
                FileRow(entry: entry)
                    .tag(entry.id)
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded { Task { await model.open(entry) } }
                    )
                    .contextMenu {
                        if entry.isDirectory {
                            Button("Open") { Task { await model.open(entry) } }
                        }
                        Button("Rename…") {
                            renameText = entry.name
                            renameTarget = entry
                        }
                        Button("Delete", role: .destructive) {
                            model.selection = [entry.id]
                            Task { await model.deleteSelected() }
                        }
                    }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .glassPanel(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct FileRow: View {
    let entry: FileEntry

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.symbol)
                .foregroundStyle(entry.isDirectory ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 20)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if !entry.isDirectory {
                Text(FileManager.sizeString(entry.size))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let modified = entry.modified {
                Text(modified, format: .dateTime.year().month().day())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 96, alignment: .trailing)
            }
        }
        .padding(.vertical, 2)
    }
}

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
            HStack(spacing: 4) {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button(segment.name == "/" ? "Root" : segment.name) {
                        onNavigate(segment.path)
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(index == segments.count - 1 ? .semibold : .regular))
                    .foregroundStyle(index == segments.count - 1 ? .primary : .secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .glassPanel(Capsule())
    }
}
