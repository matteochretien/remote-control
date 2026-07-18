import SwiftUI
import RemoteControlKit

struct ConnectionSidebar: View {
    @Bindable var model: AppModel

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

    private var connectionList: some View {
        List {
            Section("Servers") {
                ForEach(model.store.connections) { connection in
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
        }
        .listStyle(.sidebar)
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
