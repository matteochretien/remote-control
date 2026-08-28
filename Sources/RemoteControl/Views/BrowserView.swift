import SwiftUI
import RemoteControlKit

/// The two-pane browser. Below `Theme.singlePaneThreshold` it collapses to a
/// single pane with a switcher, so shrinking the window narrows the layout
/// instead of clipping the right-hand side.
struct BrowserView: View {
    @Bindable var model: AppModel
    @State private var showTransfers = false
    @State private var visiblePane = 0

    var body: some View {
        GeometryReader { proxy in
            let isNarrow = proxy.size.width < Theme.singlePaneThreshold
            VStack(spacing: 0) {
                if isNarrow {
                    narrowLayout
                } else {
                    wideLayout
                }
                transferBar(compact: isNarrow)
            }
        }
    }

    // MARK: - Layouts

    private var wideLayout: some View {
        HSplitView {
            FileBrowserPane(app: model, pane: model.leftPane)
                .frame(minWidth: 260)
            FileBrowserPane(app: model, pane: model.rightPane)
                .frame(minWidth: 260)
        }
    }

    private var narrowLayout: some View {
        VStack(spacing: 0) {
            Picker("", selection: $visiblePane) {
                Text(model.leftPane.title).tag(0)
                Text(model.rightPane.title).tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
            .padding(.top, 8)

            FileBrowserPane(
                app: model,
                pane: visiblePane == 0 ? model.leftPane : model.rightPane
            )
        }
    }

    // MARK: - Transfer bar

    private func transferBar(compact: Bool) -> some View {
        let leftSelected = !model.leftPane.selectedEntries.isEmpty
        let rightSelected = !model.rightPane.selectedEntries.isEmpty

        return HStack(spacing: 10) {
            Button {
                Task { await model.transferSelection(from: model.leftPane) }
            } label: {
                AdaptiveLabel("To \(model.rightPane.title)",
                              systemImage: "arrow.right", iconOnly: compact)
            }
            .buttonStyle(.glassProminent)
            .disabled(!leftSelected)
            .help("Copy the left pane’s selection to \(model.rightPane.title)")

            Button {
                Task { await model.transferSelection(from: model.rightPane) }
            } label: {
                AdaptiveLabel("To \(model.leftPane.title)",
                              systemImage: "arrow.left", iconOnly: compact)
            }
            .buttonStyle(.glassProminent)
            .disabled(!rightSelected)
            .help("Copy the right pane’s selection to \(model.leftPane.title)")

            Spacer(minLength: 8)

            if model.transfers.hasActivity {
                ProgressView().controlSize(.small)
                // The live figure, right where the transfer is started from:
                // it's the quickest way to tell whether a server is the
                // bottleneck or the limit you set is.
                if let speed = model.transfers.speedSummary, !compact {
                    Text(speed)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }

            Button {
                showTransfers.toggle()
            } label: {
                AdaptiveLabel("Transfers",
                              systemImage: "arrow.up.arrow.down", iconOnly: compact)
            }
            .buttonStyle(.glass)
            .badge(model.transfers.activeCount)
            .popover(isPresented: $showTransfers, arrowEdge: .bottom) {
                TransferPanel(model: model)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floatingBar(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(10)
    }
}

/// A label that drops its title when the bar is too narrow to spell things out.
struct AdaptiveLabel: View {
    let title: String
    let systemImage: String
    let iconOnly: Bool

    init(_ title: String, systemImage: String, iconOnly: Bool) {
        self.title = title
        self.systemImage = systemImage
        self.iconOnly = iconOnly
    }

    var body: some View {
        Group {
            if iconOnly {
                Label(title, systemImage: systemImage).labelStyle(.iconOnly)
            } else {
                Label(title, systemImage: systemImage)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Transfer panel

struct TransferPanel: View {
    // Plain rather than @Bindable: the two throttle pickers need bindings that
    // push through the model (so every live session hears about the change),
    // not ones that write a property behind its back.
    let model: AppModel

    private var queue: TransferQueue { model.transfers }
    private var opener: RemoteFileOpener { model.opener }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !opener.watches.isEmpty || !opener.streams.isEmpty {
                openFilesSection
                Divider()
            }
            HStack {
                Text("Transfers").font(.headline)
                if let speed = queue.speedSummary {
                    Text(speed)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if queue.retryableItems.count > 1 {
                    Button("Retry All") { Task { await model.retryAllFailed() } }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                }
                Button("Clear") { queue.clearCompleted() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .disabled(!queue.items.contains { $0.state.isFinished })
            }
            .padding(12)
            throttleSection
            Divider()
            if queue.items.isEmpty {
                Text("No transfers yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(queue.items) { item in
                            TransferRow(item: item) {
                                Task { await model.retry(item) }
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 380)
    }

    /// Live throttle. Changing either control reaches transfers that are
    /// already running, so this is the place to come when a copy is in the way
    /// of whatever else the machine is meant to be doing.
    private var throttleSection: some View {
        HStack(spacing: 10) {
            Picker("Speed", selection: speedBinding) {
                ForEach(TransferPolicy.speedChoices, id: \.self) { choice in
                    Text(TransferPolicy.speedLabel(choice)).tag(choice)
                }
            }
            .fixedSize()

            Picker("Connections", selection: connectionsBinding) {
                ForEach(TransferPolicy.connectionChoices, id: \.self) { choice in
                    Text(TransferPolicy.connectionLabel(choice)).tag(choice)
                }
            }
            .fixedSize()
            .help("Connections opened per server. More is usually faster, up to "
                  + "the point where the server or the link gives out.")
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private var speedBinding: Binding<Int> {
        Binding(
            get: { model.throttle.policy.speedLimitKiBps },
            set: { newValue in
                var policy = model.throttle.policy
                policy.speedLimitKiBps = newValue
                Task { await model.setThrottle(policy) }
            }
        )
    }

    private var connectionsBinding: Binding<Int> {
        Binding(
            get: { model.throttle.policy.maxConnections },
            set: { newValue in
                var policy = model.throttle.policy
                policy.maxConnections = newValue
                Task { await model.setThrottle(policy) }
            }
        )
    }

    /// Files currently open in another app. They're temporary copies, so this
    /// says so and offers a way to finish with them without hunting for the app.
    private var openFilesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Open Files").font(.headline)
            Text("Temporary copies, removed once you close them or the app quits.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            ForEach(opener.watches) { watch in
                HStack(spacing: 8) {
                    Image(systemName: watch.isSyncing ? "arrow.up.circle" : "square.and.pencil")
                        .foregroundStyle(.tint)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(watch.displayName).lineLimit(1).truncationMode(.middle)
                        Text("editing · \(watch.route)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    Button("Close") { Task { await opener.close(watch.id) } }
                        .controlSize(.small)
                        .help("Save any change back, then delete the local copy")
                }
            }

            ForEach(opener.streams) { stream in
                HStack(spacing: 8) {
                    Image(systemName: "play.circle")
                        .foregroundStyle(.tint)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(stream.displayName).lineLimit(1).truncationMode(.middle)
                        Text("streaming — not downloaded")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    Button("Stop") { Task { await opener.stopStream(stream.id) } }
                        .controlSize(.small)
                }
            }
        }
        .padding(12)
    }
}

struct TransferRow: View {
    let item: TransferQueue.Item
    var retry: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(isRetrying ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text(item.route)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                switch item.state {
                case .running:
                    // Indeterminate when the size is unknown (an FTP listing
                    // that didn't say), rather than a bar stuck at zero.
                    if item.bytesTotal > 0 {
                        ProgressView(value: item.progress)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    if !item.detail.isEmpty {
                        Text(item.detail)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                case .retrying(let reason):
                    // Say what went wrong and that something is being done
                    // about it — a bar that simply stops looks like a hang.
                    Text("Retrying (\(item.attempt) of \(item.maxAttempts)) — \(reason)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                case .completed:
                    HStack(spacing: 6) {
                        Text("Completed").font(.caption).foregroundStyle(.green)
                        if item.bytesTotal > 0 {
                            Text(TransferQueue.Item.size(item.bytesTotal))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if case .failed = item.state, item.retryContext != nil {
                Button("Retry", action: retry)
                    .controlSize(.small)
                    .help("Try this file again")
            }
        }
    }

    private var isRetrying: Bool {
        if case .retrying = item.state { return true }
        return false
    }

    private var symbol: String {
        isRetrying ? "arrow.clockwise" : item.direction.symbol
    }
}
