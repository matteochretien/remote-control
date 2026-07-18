import SwiftUI
import RemoteControlKit

struct ConnectionSidebar: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            AppBackground().opacity(0.6)
            VStack(spacing: 0) {
                header
                if model.store.connections.isEmpty {
                    emptyState
                } else {
                    connectionList
                }
            }
        }
        .toolbar(removing: .sidebarToggle)
    }

    private var header: some View {
        HStack {
            Label("Servers", systemImage: "server.rack")
                .font(.headline)
            Spacer()
            Button {
                model.editingConnection = .init()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.glass)
            .help("Add a connection")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("No servers yet")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var connectionList: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(model.store.connections) { connection in
                    ConnectionRow(
                        connection: connection,
                        isActive: model.activeConnection?.id == connection.id,
                        state: model.connectionState
                    )
                    .onTapGesture { Task { await model.connect(connection) } }
                    .contextMenu {
                        Button("Edit…") { model.editingConnection = connection }
                        if model.activeConnection?.id == connection.id {
                            Button("Disconnect") { Task { await model.disconnect() } }
                        }
                        Divider()
                        Button("Delete", role: .destructive) {
                            model.store.delete(connection)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

struct ConnectionRow: View {
    let connection: Connection
    let isActive: Bool
    let state: AppModel.ConnectionState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: connection.proto.symbol)
                .font(.system(size: 18))
                .foregroundStyle(.tint)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name.isEmpty ? connection.host : connection.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(connection.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            statusDot
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassPanel(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isActive ? Color.accentColor : .clear, lineWidth: 2)
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        if isActive {
            switch state {
            case .connecting:
                ProgressView().controlSize(.small)
            case .connected:
                Circle().fill(.green).frame(width: 9, height: 9)
            case .failed:
                Circle().fill(.orange).frame(width: 9, height: 9)
            case .disconnected:
                EmptyView()
            }
        }
    }
}
