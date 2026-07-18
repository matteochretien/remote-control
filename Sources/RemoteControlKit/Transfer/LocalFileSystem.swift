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
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
            .contentModificationDateKey, .isHiddenKey,
        ]
        let contents = try fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            // Finder hides dot-files via .isHiddenKey; we want them listed and
            // filtered in the pane, so no .skipsHiddenFiles here.
            options: [.skipsSubdirectoryDescendants]
        )
        return contents.map { item in
            let values = try? item.resourceValues(forKeys: Set(keys))
            let posix = try? fm.attributesOfItem(atPath: item.path)
            return FileEntry(
                path: item.path,
                name: item.lastPathComponent,
                isDirectory: values?.isDirectory ?? false,
                isSymlink: values?.isSymbolicLink ?? false,
                size: UInt64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate,
                permissions: (posix?[.posixPermissions] as? NSNumber).map { UInt16(truncating: $0) },
                owner: posix?[.ownerAccountName] as? String,
                group: posix?[.groupOwnerAccountName] as? String,
                isHidden: values?.isHidden ?? item.lastPathComponent.hasPrefix(".")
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

    public static func copy(_ from: String, to newPath: String) throws {
        try FileManager.default.copyItem(atPath: from, toPath: newPath)
    }

    /// A destination path in `directory` that doesn't collide with an existing
    /// item, by appending " 2", " 3", … the way Finder does.
    public static func uniquePath(in directory: String, name: String) -> String {
        let fm = FileManager.default
        var candidate = (directory as NSString).appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        repeat {
            let suffixed = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = (directory as NSString).appendingPathComponent(suffixed)
            counter += 1
        } while fm.fileExists(atPath: candidate)
        return candidate
    }
}
