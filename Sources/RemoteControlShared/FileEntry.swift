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
    /// POSIX mode bits (permissions only, e.g. 0o644) when the protocol reports them.
    /// SMB has no POSIX modes, so it stays nil there.
    public var permissions: UInt16?
    /// Owner / group names, or numeric ids when only those are available.
    public var owner: String?
    public var group: String?
    /// True for dot-files, and for items the server explicitly flags as hidden (SMB).
    public var isHidden: Bool

    public init(
        path: String,
        name: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        size: UInt64 = 0,
        modified: Date? = nil,
        permissions: UInt16? = nil,
        owner: String? = nil,
        group: String? = nil,
        isHidden: Bool? = nil
    ) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.modified = modified
        self.permissions = permissions
        self.owner = owner
        self.group = group
        self.isHidden = isHidden ?? name.hasPrefix(".")
    }

    public var id: String { path }

    /// Convert the mode field of an `ls -l` line (e.g. `drwxr-xr-x`) into POSIX
    /// permission bits. Shared by the FTP and elevated-SFTP listing parsers.
    public static func modeBits(fromListingField field: String) -> UInt16? {
        let chars = Array(field)
        guard chars.count >= 10 else { return nil }
        var bits: UInt16 = 0
        for (index, char) in chars[1..<10].enumerated() where char != "-" {
            // S/T mark setuid/sticky *without* execute; they don't set the x bit.
            if char == "S" || char == "T" { continue }
            bits |= UInt16(0o400) >> UInt16(index)
        }
        return bits
    }

    /// `rwxr-xr-x` style rendering of `permissions`.
    public var permissionString: String? {
        guard let permissions else { return nil }
        let flags = ["r", "w", "x"]
        var out = ""
        for shift in stride(from: 6, through: 0, by: -3) {
            let bits = (Int(permissions) >> shift) & 0b111
            for (index, flag) in flags.enumerated() {
                out += (bits & (0b100 >> index)) != 0 ? flag : "-"
            }
        }
        return out
    }

    /// Octal rendering, e.g. "644".
    public var permissionOctal: String? {
        permissions.map { String($0 & 0o777, radix: 8) }
    }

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

    /// Drop hidden entries unless the pane is showing them.
    func visible(showingHidden: Bool) -> [FileEntry] {
        showingHidden ? self : filter { !$0.isHidden }
    }
}
