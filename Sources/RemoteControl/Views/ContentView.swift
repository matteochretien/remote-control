import SwiftUI
import RemoteControlKit

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        splitView
            .task { await model.loadInitial() }
            .backspaceNavigation(model)
            // Something may have been copied elsewhere while we were away, which
            // ends a pending cut.
            .onReceive(NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification
            )) { _ in model.dropStaleClipboard() }
            .modifier(SheetPresentation(model: model))
            .modifier(AlertPresentation(model: model))
    }

    private var splitView: some View {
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
    }
}

/// Sheets.
///
/// Split out of `ContentView.body` — with everything inline the type checker
/// took long enough that SourceKit gave up, which shows up as red squiggles and
/// dead completion in Xcode even though the build succeeds.
private struct SheetPresentation: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.editingConnection) { draft in
                ConnectionEditor(model: model, draft: draft)
            }
            .sheet(item: $model.inspecting) { target in
                PropertiesView(target: target)
            }
    }
}

private struct AlertPresentation: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .modifier(CollisionAlert(model: model))
            .alert(
                model.pendingDeletion?.prompt ?? "Delete?",
                isPresented: Binding(
                    get: { model.pendingDeletion != nil },
                    set: { if !$0 { model.pendingDeletion = nil } }
                ),
                // `presenting:` hands the value to the action closure.
                // Dismissing the alert clears model.pendingDeletion
                // synchronously, so a Task that read it back would find nil and
                // delete nothing.
                presenting: model.pendingDeletion
            ) { pending in
                // Default button, so Return confirms; Escape cancels.
                Button("Delete", role: .destructive) {
                    Task { await model.delete(pending) }
                }
                .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) { model.pendingDeletion = nil }
                    .keyboardShortcut(.cancelAction)
            } message: { _ in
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

/// Asked before a transfer overwrites anything, so a copy into a folder that
/// already holds those names is a decision rather than a surprise.
///
/// The transfer is suspended on this answer — it's `await`ing the button — so
/// every path out of the alert has to answer it, including the one Escape takes.
private struct CollisionAlert: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content.alert(
            model.collisionPrompt?.title ?? "",
            isPresented: Binding(
                get: { model.collisionPrompt != nil },
                // Dismissed without a button — Escape, say. Answering here is
                // what keeps the waiting transfer from hanging; a button that
                // has already answered makes this a no-op.
                set: { showing in if !showing { model.answerCollision(.cancel) } }
            ),
            presenting: model.collisionPrompt
        ) { prompt in
            Button("Replace", role: .destructive) { model.answerCollision(.replace) }
            Button("Keep Both") { model.answerCollision(.keepBoth) }
            if prompt.canSkip {
                Button("Skip These") { model.answerCollision(.skip) }
            }
            Button("Cancel", role: .cancel) { model.answerCollision(.cancel) }
        } message: { prompt in
            Text(prompt.message)
        }
    }
}
