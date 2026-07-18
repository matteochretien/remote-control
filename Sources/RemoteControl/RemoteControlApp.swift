import SwiftUI
import AppKit
import Darwin

/// Ensures the app shows its window and becomes the foreground app even when run
/// as a bare SwiftPM executable (e.g. from Xcode's Run button), where there is no
/// .app bundle to tell LaunchServices this is a regular GUI application.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // A core dump would contain whatever is in memory, including a cached
        // sudo password. Nothing here is worth debugging from a core file.
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        setrlimit(RLIMIT_CORE, &limit)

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
                // Flush pending edits and delete cached copies on the way out.
                .task {
                    for await _ in NotificationCenter.default.notifications(
                        named: NSApplication.willTerminateNotification
                    ) {
                        await model.shutDown()
                    }
                }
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
