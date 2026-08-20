import SwiftUI
import RemoteControlKit

struct ConnectionSidebar: View {
    @Bindable var model: AppModel

    /// A group name being typed — for a new one, or a rename.
    private enum GroupPrompt: Identifiable {
        case create(Connection)
        case rename(String)

        var id: String {
            switch self {
            case .create(let connection): return "create:\(connection.id)"
            case .rename(let group): return "rename:\(group)"
            }
        }

        var title: String {
            switch self {
            case .create: return "New Group"
            case .rename(let group): return "Rename “\(group)”"
            }
        }
    }

    @State private var groupPrompt: GroupPrompt?
    @State private var groupName = ""

    private var store: ConnectionStore { model.store }

    var body: some View {
        VStack(spacing: 0) {
            if model.store.connections.isEmpty {
                emptyState
            } else {
                connectionList
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItem {
                Button {
                    model.editingConnection = .init()
                } label: {
                    Label("Add Connection", systemImage: "plus")
                }
                .help("Add a connection")
            }
        }
        .navigationTitle("Servers")
        .alert(
            groupPrompt?.title ?? "",
            isPresented: Binding(
                get: { groupPrompt != nil },
                set: { if !$0 { groupPrompt = nil } }
            ),
            presenting: groupPrompt
        ) { prompt in
            TextField("Name", text: $groupName)
            Button("OK") {
                let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    switch prompt {
                    case .create(let connection): store.setGroup(name, for: connection)
                    case .rename(let group): store.renameGroup(group, to: name)
                    }
                }
                groupPrompt = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { groupPrompt = nil }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("No servers yet")
                .foregroundStyle(.secondary)
            Button("Add a Server") { model.editingConnection = .init() }
                .buttonStyle(.link)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    /// One flat list: group headings and servers together.
    ///
    /// Headings are rows rather than SwiftUI `Section`s so that a server can be
    /// dragged under a different one — that's what changes its group, with no
    /// drag source of our own. A row that starts its own drag leaves the table
    /// wedged inside `mouseDown:`, which is what `Views/FileTable.swift` exists
    /// to explain; the list's built-in reordering is the one safe way in.
    private var connectionList: some View {
        List {
            ForEach(store.arrangement) { row in
                switch row {
                case .heading(let group):
                    heading(group)
                case .server(let connection):
                    ConnectionRow(
                        connection: connection,
                        state: model.state(for: connection),
                        shownInPane: paneShowing(connection)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await model.connect(connection) } }
                    .contextMenu { menu(for: connection) }
                }
            }
            .onMove { offsets, destination in
                store.apply(ConnectionStore.rearranging(
                    store.arrangement, from: offsets, to: destination
                ))
            }
        }
        .listStyle(.sidebar)
    }

    private func heading(_ group: String?) -> some View {
        Text(group ?? (store.groups.isEmpty ? "Servers" : "Ungrouped"))
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                if let group {
                    Button("Rename Group…") {
                        groupName = group
                        groupPrompt = .rename(group)
                    }
                    Button("Ungroup Servers") { store.dissolveGroup(group) }
                } else {
                    Text("Drag a server here to take it out of its group")
                }
            }
    }

    /// Which pane, if any, is currently displaying this connection.
    private func paneShowing(_ connection: Connection) -> String? {
        for pane in model.panes where pane.source == .session(connection.id) {
            return pane.label
        }
        return nil
    }

    @ViewBuilder
    private func menu(for connection: Connection) -> some View {
        let session = model.session(connection.id)

        if session?.state.isConnected == true {
            Button("Show in Left Pane") {
                Task { await model.select(.session(connection.id), in: model.leftPane) }
            }
            Button("Show in Right Pane") {
                Task { await model.select(.session(connection.id), in: model.rightPane) }
            }
            Divider()
            Button("Disconnect") {
                if let session { Task { await model.disconnect(session) } }
            }
        } else {
            Button("Connect") { Task { await model.connect(connection) } }
        }

        Divider()
        Menu("Move to Group") {
            Button("New Group…") {
                groupName = ""
                groupPrompt = .create(connection)
            }
            if !store.groups.isEmpty {
                Divider()
                ForEach(store.groups, id: \.self) { group in
                    Button(group) { store.setGroup(group, for: connection) }
                        .disabled(connection.group == group)
                }
            }
            if connection.group != nil {
                Divider()
                Button("None") { store.setGroup(nil, for: connection) }
            }
        }

        Divider()
        Button("Edit…") { model.editingConnection = connection }
        Button("Delete", role: .destructive) {
            if let session { Task { await model.disconnect(session) } }
            model.store.delete(connection)
        }
    }
}

struct ConnectionRow: View {
    let connection: Connection
    let state: Session.State?
    /// "Left"/"Right" when a pane is showing this server.
    let shownInPane: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: connection.proto.symbol)
                .font(.system(size: 15))
                .foregroundStyle(state?.isConnected == true ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(connection.name.isEmpty ? connection.host : connection.name)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            status
        }
        .padding(.vertical, 3)
    }

    private var subtitle: String {
        if let shownInPane { return "\(shownInPane) pane · \(connection.subtitle)" }
        return connection.subtitle
    }

    @ViewBuilder
    private var status: some View {
        switch state {
        case .connecting:
            ProgressView().controlSize(.small)
        case .connected:
            Circle().fill(.green).frame(width: 8, height: 8)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        case nil:
            EmptyView()
        }
    }
}
