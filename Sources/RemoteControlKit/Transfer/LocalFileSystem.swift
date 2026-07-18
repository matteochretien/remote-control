import Foundation

/// Local-filesystem browsing, exposed through the same `FileEntry` model used by
/// the remote clients so the two panes share rendering code.
public enum LocalFileSystem {
    public static var homeDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    public static func list(_ path: String) throws -> [FileEntry] {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let contents = try fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants]
        )
        return contents.map { item in
            let values = try? item.resourceValues(forKeys: Set(keys))
            return FileEntry(
                path: item.path,
                name: item.lastPathComponent,
                isDirectory: values?.isDirectory ?? false,
                isSymlink: values?.isSymbolicLink ?? false,
                size: UInt64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate
            )
        }
    }

    public static func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    public static func remove(_ entry: FileEntry) throws {
        try FileManager.default.removeItem(atPath: entry.path)
    }

    public static func rename(_ from: String, to newPath: String) throws {
        try FileManager.default.moveItem(atPath: from, toPath: newPath)
    }
}
