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
            // Menu commands, rather than only key handlers on the file list, so
            // these work whenever the window is key and are discoverable with
            // their shortcuts shown. Every one carries a modifier: a bare ⌫ or
            // Return as a menu key equivalent would be stolen from text fields
            // app-wide, so those stay local to the list.
            CommandGroup(after: .newItem) {
                Divider()
                Button("Open") {
                    let pane = model.activePane
                    guard let entry = pane.selectedEntries.first else { return }
                    Task { await model.activate(entry, in: pane) }
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(model.activePane.selectedEntries.isEmpty)

                Button("Get Info") {
                    let pane = model.activePane
                    guard let entry = pane.selectedEntries.first else { return }
                    model.inspect(entry, from: pane)
                }
                .keyboardShortcut("i")
                .disabled(model.activePane.selectedEntries.count != 1)

                Button("Delete…") {
                    let pane = model.activePane
                    model.requestDelete(pane.selectedEntries, in: pane)
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(model.activePane.selectedEntries.isEmpty)
            }

            CommandMenu("Go") {
                Button("Enclosing Folder") {
                    let pane = model.activePane
                    Task { await pane.goUp() }
                }
                .keyboardShortcut(.upArrow, modifiers: .command)

                Button("Home") {
                    let pane = model.activePane
                    Task { await pane.goHome() }
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Divider()
                Button("Refresh") {
                    let pane = model.activePane
                    Task { await pane.load() }
                }
                .keyboardShortcut("r")
            }

            CommandGroup(after: .toolbar) {
                Button(model.activePane.showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files") {
                    model.activePane.showHiddenFiles.toggle()
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            }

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
