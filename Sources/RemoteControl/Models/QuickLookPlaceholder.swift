import Foundation

/// The page Quick Look shows when there is no file to show yet.
///
/// A preview on a server can't be instant, and the panel has nowhere to say so:
/// with no item it renders empty, and left closed until the bytes land, Space
/// on a slow server reads as a keystroke that didn't register. This stands in.
/// The panel opens straight away on a page naming the file and saying what is
/// happening to it, and the copy replaces it when it arrives.
///
/// HTML because it's the one format Quick Look renders that we can generate in
/// a few lines and style to match the system — including following the panel
/// into dark mode, which it does on its own through `prefers-color-scheme`.
///
/// **The page can't update itself**, so it doesn't try. Quick Look's web view
/// runs no JavaScript and ignores `http-equiv="refresh"` (both checked against
/// the real previewer), and rewriting the file under it changes nothing, since
/// nothing asks for it again. A counting percentage would therefore mean a new
/// item and a panel reload for every tick — re-rendering the preview a few
/// times a second to move a number. The bar animates in CSS instead: it says
/// the same thing, and it costs the panel nothing.
enum QuickLookPlaceholder {
    enum State: Equatable {
        /// On its way. `size` is 0 when the listing didn't give one.
        case loading(size: UInt64)
        /// Nothing is coming: what stopped it, and what to do instead.
        case unavailable(reason: String, hint: String?)
    }

    /// Write the page for `state` over whatever is at `url`.
    @discardableResult
    static func write(name: String, route: String, state: State, to url: URL) -> Bool {
        do {
            try Data(html(name: name, route: route, state: state).utf8)
                .write(to: url, options: .atomic)
            return true
        } catch {
            // Nothing to show, then — the panel stays on whatever it had. Not
            // worth interrupting anyone for: this is a stand-in, not the file.
            return false
        }
    }

    static func html(name: String, route: String, state: State) -> String {
        let body: String
        switch state {
        case .loading(let size):
            let detail = size > 0 ? "Copying — \(FileManager.sizeString(size))" : "Copying…"
            body = """
            <div class="bar"><div class="fill"></div></div>
            <p class="status">\(escape(detail))</p>
            """
        case .unavailable(let reason, let hint):
            body = """
            <p class="status">\(escape(reason))</p>
            \(hint.map { #"<p class="hint">\#(escape($0))</p>"# } ?? "")
            """
        }

        return """
        <!doctype html>
        <html><head><meta charset="utf-8"><style>
        :root {
          color-scheme: light dark;
          --ink: #1d1d1f;
          --muted: #6e6e73;
          --track: rgba(0, 0, 0, 0.09);
          --fill: #007aff;
        }
        @media (prefers-color-scheme: dark) {
          :root { --ink: #f5f5f7; --muted: #98989d; --track: rgba(255, 255, 255, 0.14); }
        }
        html, body { height: 100%; margin: 0; }
        body {
          display: flex; flex-direction: column;
          align-items: center; justify-content: center;
          gap: 10px; padding: 32px; box-sizing: border-box;
          font: 13px -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
          color: var(--muted); text-align: center;
          background: transparent;
        }
        .name {
          font-size: 15px; font-weight: 600; color: var(--ink);
          max-width: 32em; overflow-wrap: anywhere; margin: 0;
        }
        .route, .status, .hint { margin: 0; }
        .hint { opacity: 0.85; }
        .bar {
          width: min(260px, 70vw); height: 4px; margin-top: 6px;
          border-radius: 2px; background: var(--track); overflow: hidden;
        }
        .fill {
          width: 35%; height: 100%; border-radius: 2px;
          background: var(--fill);
          /* Negative delay starts it mid-sweep: at rest the bar would begin
             just off the left edge, and the first frame the panel draws is
             the one people see it appear on. */
          animation: sweep 1.4s ease-in-out infinite -0.7s;
        }
        @keyframes sweep {
          from { transform: translateX(-100%); }
          to { transform: translateX(285%); }
        }
        @media (prefers-reduced-motion: reduce) {
          .fill { animation: none; width: 100%; opacity: 0.4; }
        }
        </style></head><body>
        <p class="name">\(escape(name))</p>
        <p class="route">\(escape(route))</p>
        \(body)
        </body></html>
        """
    }

    /// A file name is not markup. Escaped rather than trusted: names come off a
    /// server, and one containing `<script>` is a name, not an instruction.
    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
