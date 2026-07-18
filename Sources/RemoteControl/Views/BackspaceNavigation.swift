import SwiftUI
import AppKit
import Carbon.HIToolbox

/// Makes a bare Backspace go up a folder, the way it does in a browser.
///
/// This can't be a SwiftUI `onKeyPress` on the list: the `NSTableView` behind
/// `List` consumes Delete before SwiftUI's handler runs. Nor can it be a menu
/// item, because a key equivalent with no modifier is matched ahead of the
/// responder chain and would swallow Backspace in every text field in the app.
///
/// A local event monitor sees the key first and can decide per-event, which is
/// what lets it stand down while text is being edited.
struct BackspaceNavigation: ViewModifier {
    let model: AppModel
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    handle(event) ? nil : event
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
    }

    /// True when the event was consumed as a navigation command.
    private func handle(_ event: NSEvent) -> Bool {
        guard event.keyCode == UInt16(kVK_Delete) else { return false }

        // Bare Backspace only. Cmd-Backspace belongs to the Delete menu item.
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isEmpty else { return false }

        guard let window = NSApp.keyWindow else { return false }

        // Never while text is being edited — renaming, or any form field. The
        // field editor is an NSTextView, so this covers NSTextField too.
        if let responder = window.firstResponder,
           responder is NSTextView || responder is NSTextField {
            return false
        }

        // Not while a sheet or alert is up — Backspace there means whatever the
        // dialog wants it to mean.
        if window.sheetParent != nil || window is NSPanel { return false }
        if window.attachedSheet != nil { return false }

        Task { @MainActor in await model.activePane.goUp() }
        return true
    }
}

extension View {
    /// Bare Backspace navigates up in the active pane.
    func backspaceNavigation(_ model: AppModel) -> some View {
        modifier(BackspaceNavigation(model: model))
    }
}
