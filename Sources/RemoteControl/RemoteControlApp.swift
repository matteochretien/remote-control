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

        if ProcessInfo.processInfo.environment["RC_DUMP_MENU"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                Self.dumpMenu(NSApp.mainMenu, depth: 0)
                exit(0)
            }
        }
    }

    /// Print the built menu tree with key equivalents. Menus are assembled by
    /// SwiftUI at runtime, so this is the only way to confirm from outside the
    /// app that a command and its shortcut actually made it in.
    private static func dumpMenu(_ menu: NSMenu?, depth: Int) {
        guard let menu else { return }
        let indent = String(repeating: "  ", count: depth)
        for item in menu.items {
            if item.isSeparatorItem { continue }
            var line = "\(indent)\(item.title)"
            if !item.keyEquivalent.isEmpty {
                let mods = item.keyEquivalentModifierMask
                var keys = ""
                if mods.contains(.command) { keys += "cmd-" }
                if mods.contains(.shift) { keys += "shift-" }
                if mods.contains(.option) { keys += "opt-" }
                let ch = item.keyEquivalent
                let named: String
                switch ch.unicodeScalars.first!.value {
                case 0x7F, 0x08: named = "delete"
                case 0xF700: named = "up"
                case 0xF701: named = "down"
                case 0x0D: named = "return"
                default: named = ch
                }
                line += "   [\(keys)\(named)]  enabled=\(item.isEnabled)"
            }
            print(line)
            if depth < 1 { dumpMenu(item.submenu, depth: depth + 1) }
        }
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
            // One group for the whole File menu. Declaring both
            // `replacing: .newItem` and `after: .newItem` anchors two groups to
            // the same slot — one of them silently loses, which is what killed
            // these items.
            //
            // Nothing here is `.disabled`: a commands block doesn't reliably
            // re-evaluate when state on a nested object changes, so a condition
            // that starts out false can leave the item — and its key equivalent
            // — dead for the rest of the session. The actions guard instead.
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { model.editingConnection = .init() }
                    .keyboardShortcut("n")

                Divider()

                Button("Open") {
                    let pane = model.activePane
                    guard let entry = pane.selectedEntries.first else { return }
                    Task { await model.activate(entry, in: pane) }
                }
                .keyboardShortcut(.downArrow, modifiers: .command)

                Button("Get Info") {
                    let pane = model.activePane
                    guard let entry = pane.selectedEntries.first else { return }
                    model.inspect(entry, from: pane)
                }
                .keyboardShortcut("i")

                Button("Delete…") {
                    let pane = model.activePane
                    model.requestDelete(pane.selectedEntries, in: pane)
                }
                .keyboardShortcut(.delete, modifiers: .command)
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

                // Finder's shortcut for the same idea: type where you want to go.
                // It turns the pane's breadcrumb into a field rather than opening
                // a sheet, so the path you're editing stays in place.
                Button("Go to Folder…") {
                    model.activePane.isEditingPath = true
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])

                Divider()
                // Finder has nowhere to go for a server pane; the action says
                // so itself rather than sitting there disabled — see the note
                // above about why nothing in here is `.disabled`.
                Button("Show in Finder") {
                    let pane = model.activePane
                    model.revealInFinder(pane.selectedEntries, in: pane)
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                // Remote panes get an ssh session on the same folder; the action
                // reports it itself when the pane's protocol has no shell.
                Button("Open in Terminal") {
                    model.openInTerminal(model.activePane)
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])

                Divider()
                Button("Refresh") {
                    let pane = model.activePane
                    Task { await pane.load() }
                }
                .keyboardShortcut("r")

                Divider()
                Button("Disconnect All") {
                    Task { await model.disconnectAll() }
                }
            }

            CommandGroup(after: .toolbar) {
                // Static title: a dynamic one depends on observation that a
                // commands block doesn't reliably re-run, so it would go stale.
                Button("Show or Hide Hidden Files") {
                    model.activePane.showHiddenFiles.toggle()
                }
                // Finder's shift-cmd-. — but only with `.custom` localization.
                // The default remaps punctuation through the active keyboard
                // layout, which lands this on cmd-/ instead. `.custom` takes the
                // key equivalent literally, so AppKit registers "." with
                // shift+command, the same pair Finder's own menu item carries.
                .keyboardShortcut(
                    KeyboardShortcut(".", modifiers: [.command, .shift], localization: .custom)
                )
            }
        }
    }
}
