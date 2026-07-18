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
                .frame(minWidth: 960, minHeight: 600)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { model.editingConnection = .init() }
                    .keyboardShortcut("n")
            }
        }
    }
}
