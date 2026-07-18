import SwiftUI
import RemoteControlKit

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            ConnectionSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 360)
        } detail: {
            DetailView(model: model)
        }
        .task { await model.loadInitial() }
        .sheet(item: $model.editingConnection) { draft in
            ConnectionEditor(model: model, draft: draft)
        }
    }
}

/// The right-hand detail: either the two-pane browser (when connected) or a
/// welcome / status screen.
struct DetailView: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            switch model.connectionState {
            case .connected where model.remotePane != nil:
                BrowserView(model: model)
            case .connecting:
                statusCard {
                    ProgressView()
                        .controlSize(.large)
                    Text("Connecting to \(model.activeConnection?.host ?? "server")…")
                        .font(.headline)
                }
            case .failed(let message):
                statusCard {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.orange)
                    Text("Couldn’t connect")
                        .font(.title3.weight(.semibold))
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            default:
                WelcomeView(model: model)
            }
        }
    }

    @ViewBuilder
    private func statusCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 16) { content() }
            .padding(40)
            .glassPanel()
            .padding()
    }
}

struct WelcomeView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "network")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.tint)
            Text("RemoteControl")
                .font(.largeTitle.weight(.semibold))
            Text("Connect to an SFTP, FTP, or SMB server to browse and transfer files.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            if model.store.connections.isEmpty {
                Button {
                    model.editingConnection = .init()
                } label: {
                    Label("Add your first connection", systemImage: "plus")
                        .padding(.horizontal, 8).padding(.vertical, 2)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else {
                Text("Pick a server from the sidebar to get started.")
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(48)
        .glassPanel(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding()
    }
}
