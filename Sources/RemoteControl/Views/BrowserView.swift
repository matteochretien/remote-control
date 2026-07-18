import SwiftUI
import RemoteControlKit

struct BrowserView: View {
    @Bindable var model: AppModel
    @State private var showTransfers = false

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                FileBrowserPane(model: model.localPane)
                    .frame(minWidth: 320)
                if let remote = model.remotePane {
                    FileBrowserPane(model: remote)
                        .frame(minWidth: 320)
                }
            }
            transferBar
        }
    }

    private var canDownload: Bool { model.remotePane?.selectedEntries.contains { !$0.isDirectory } ?? false }

    private var transferBar: some View {
        GlassEffectContainer(spacing: 14) {
            HStack(spacing: 14) {
                Button {
                    Task { await model.uploadSelection() }
                } label: {
                    Label("Upload", systemImage: "arrow.right.circle.fill")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                }
                .buttonStyle(.glassProminent)
                .disabled(!(model.localPane.selectedEntries.contains { !$0.isDirectory }))
                .help("Upload the selected local files to the remote folder")

                Button {
                    Task { await model.downloadSelection() }
                } label: {
                    Label("Download", systemImage: "arrow.left.circle.fill")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                }
                .buttonStyle(.glassProminent)
                .disabled(!canDownload)
                .help("Download the selected remote files to the local folder")

                Spacer()

                if model.transfers.hasActivity {
                    ProgressView().controlSize(.small)
                }

                Button {
                    showTransfers.toggle()
                } label: {
                    Label("Transfers", systemImage: "arrow.up.arrow.down")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                }
                .buttonStyle(.glass)
                .badge(model.transfers.items.count)
                .popover(isPresented: $showTransfers, arrowEdge: .bottom) {
                    TransferPanel(queue: model.transfers)
                }

                Button {
                    Task { await model.disconnect() }
                } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .padding(12)
    }
}

struct TransferPanel: View {
    @Bindable var queue: TransferQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                Button("Clear") { queue.clearCompleted() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .disabled(!queue.items.contains { $0.state != .running })
            }
            .padding(12)
            Divider()
            if queue.items.isEmpty {
                Text("No transfers yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(queue.items) { item in
                            TransferRow(item: item)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 360)
    }
}

struct TransferRow: View {
    let item: TransferQueue.Item

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.direction == .download ? "arrow.down" : "arrow.up")
                .foregroundStyle(.tint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                switch item.state {
                case .running:
                    ProgressView(value: item.progress)
                case .completed:
                    Text("Completed").font(.caption).foregroundStyle(.green)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
            }
            Spacer()
        }
    }
}
