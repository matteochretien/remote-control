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
}
