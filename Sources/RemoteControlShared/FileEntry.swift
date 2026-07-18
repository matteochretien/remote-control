import Foundation

/// A single file or directory entry in a browsed listing, local or remote.
public struct FileEntry: Identifiable, Hashable, Sendable, Codable {
    /// Full path to the item (POSIX-style for remotes, filesystem path for local).
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: UInt64
    public var modified: Date?

    public init(
        path: String,
        name: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        size: UInt64 = 0,
        modified: Date? = nil
    ) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.modified = modified
    }

    public var id: String { path }

    /// SF Symbol representing this entry.
    public var symbol: String {
        if isDirectory { return "folder.fill" }
        if isSymlink { return "arrowshape.turn.up.right" }
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff": return "photo"
        case "mp4", "mov", "mkv", "avi", "m4v": return "film"
        case "mp3", "wav", "flac", "aac", "m4a": return "music.note"
        case "zip", "tar", "gz", "bz2", "7z", "xz": return "doc.zipper"
        case "pdf": return "doc.richtext"
        case "txt", "md", "log", "json", "yaml", "yml", "xml": return "doc.text"
        case "swift", "c", "h", "cpp", "py", "js", "ts", "go", "rs", "rb", "sh": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

/// Sort helpers shared by local and remote panes.
public extension Array where Element == FileEntry {
    /// Directories first, then case-insensitive name order.
    func sortedForBrowser() -> [FileEntry] {
        sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory && !b.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}
