import Foundation

/// Small path helpers for POSIX-style remote paths, shared across the engine,
/// the helper daemon, and the File Provider extension.
public enum RemotePath {
    public static func join(_ base: String, _ name: String) -> String {
        if base.isEmpty || base == "." { return name }
        if base == "/" { return "/" + name }
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    public static func parent(of path: String) -> String {
        let trimmed = path.hasSuffix("/") && path != "/" ? String(path.dropLast()) : path
        guard let idx = trimmed.lastIndex(of: "/") else { return "" }
        if idx == trimmed.startIndex { return "/" }
        return String(trimmed[trimmed.startIndex..<idx])
    }

    public static func lastComponent(of path: String) -> String {
        let trimmed = path.hasSuffix("/") && path != "/" ? String(path.dropLast()) : path
        guard let idx = trimmed.lastIndex(of: "/") else { return trimmed }
        return String(trimmed[trimmed.index(after: idx)...])
    }

    /// Tidy a path: collapse repeated slashes, resolve `.` and `..`, and drop a
    /// trailing slash. Purely textual — resolving a symlink would mean a round
    /// trip to the server, and `..` from one is rare enough not to pay for that.
    public static func normalize(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        var components: [String] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".":
                continue
            case "..":
                if let last = components.last, last != ".." {
                    components.removeLast()
                } else if !isAbsolute {
                    // Above a relative root there is still somewhere to go.
                    components.append("..")
                }
                // `..` at the root is the root, so absolute paths drop it.
            default:
                components.append(String(part))
            }
        }
        if isAbsolute { return "/" + components.joined(separator: "/") }
        return components.isEmpty ? "." : components.joined(separator: "/")
    }

    /// Turn a path the user typed into one the server can list.
    ///
    /// `~` is home, which for SFTP is just a relative path — the server resolves
    /// those from the login directory. Anything else relative is taken from
    /// `current`, the folder on screen, as a file manager's address bar would.
    public static func resolve(_ input: String, from current: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return current }

        if text == "~" { return "." }
        if text.hasPrefix("~/") {
            text = String(text.dropFirst(2))
        } else if !text.hasPrefix("/") {
            text = join(current, text)
        }
        return normalize(text)
    }
}
