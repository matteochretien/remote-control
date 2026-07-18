import SwiftUI
import AppKit

/// Ensures the app shows its window and becomes the foreground app even when run
/// as a bare SwiftPM executable (e.g. from Xcode's Run button), where there is no
/// .app bundle to tell LaunchServices this is a regular GUI application.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct RemoteControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        // A standard title bar keeps the sidebar toggle available, so a narrow
        // window can always get the server list back.
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { model.editingConnection = .init() }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .sidebar) {
                Divider()
                Button("Disconnect All") {
                    Task { await model.disconnectAll() }
                }
                .disabled(model.sessions.isEmpty)
            }
        }
    }
}
