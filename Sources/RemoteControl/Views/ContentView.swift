import SwiftUI
import QuickLook
import RemoteControlKit

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            ConnectionSidebar(model: model)
                // A narrow floor plus the standard toggle means shrinking the
                // window never traps the sidebar off-screen.
                .navigationSplitViewColumnWidth(min: 190, ideal: 250, max: 340)
        } detail: {
            ZStack {
                AppBackground()
                BrowserView(model: model)
            }
            .navigationTitle("RemoteControl")
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 520, minHeight: 400)
        .task { await model.loadInitial() }
        .sheet(item: $model.editingConnection) { draft in
            ConnectionEditor(model: model, draft: draft)
        }
        .sheet(item: $model.inspecting) { target in
            PropertiesView(target: target)
        }
        .quickLookPreview($model.quickLookURL)
        // Delete confirmation. "Delete" is the default button, so Return
        // confirms without reaching for the mouse; Escape cancels.
        .alert(
            model.pendingDeletion?.prompt ?? "Delete?",
            isPresented: Binding(
                get: { model.pendingDeletion != nil },
                set: { if !$0 { model.pendingDeletion = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                Task { await model.confirmPendingDeletion() }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { model.pendingDeletion = nil }
                .keyboardShortcut(.cancelAction)
        } message: {
            Text("This can’t be undone.")
        }
        .alert(
            "RemoteControl",
            isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { if !$0 { model.alertMessage = nil } }
            ),
            presenting: model.alertMessage
        ) { _ in
            Button("OK", role: .cancel) { model.alertMessage = nil }
        } message: { message in
            Text(message)
        }
    }
}
