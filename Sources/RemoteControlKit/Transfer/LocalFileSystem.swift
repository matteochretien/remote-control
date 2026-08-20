import Foundation

/// Local-filesystem browsing, exposed through the same `FileEntry` model used by
/// the remote clients so the two panes share rendering code.
public enum LocalFileSystem {
    public static var homeDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// Turn a path the user typed into an absolute one: `~` and `~user` expand,
    /// and anything relative is taken from `current`, the folder on screen.
    public static func resolve(_ input: String, from current: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return current }
        // A path dragged in from Finder or copied from a shell arrives escaped.
        text = text.replacingOccurrences(of: "\\ ", with: " ")
        if !text.hasPrefix("/"), !text.hasPrefix("~") {
            text = (current as NSString).appendingPathComponent(text)
        }
        let standardized = ((text as NSString).expandingTildeInPath as NSString).standardizingPath
        return standardized.isEmpty ? "/" : standardized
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

    /// Describe a single item on disk, for something that arrived as a bare path
    /// rather than through a listing — a file dropped in from Finder, say.
    /// Returns nil when there's nothing there.
    public static func entry(at path: String) -> FileEntry? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [
            .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey,
        ])
        let posix = try? fm.attributesOfItem(atPath: path)
        return FileEntry(
            path: path,
            name: url.lastPathComponent,
            isDirectory: isDirectory.boolValue,
            isSymlink: values?.isSymbolicLink ?? false,
            size: UInt64(values?.fileSize ?? 0),
            modified: values?.contentModificationDate,
            permissions: (posix?[.posixPermissions] as? NSNumber).map { UInt16(truncating: $0) },
            owner: posix?[.ownerAccountName] as? String,
            group: posix?[.groupOwnerAccountName] as? String,
            isHidden: values?.isHidden ?? url.lastPathComponent.hasPrefix(".")
        )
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

    // MARK: - Ranged access
    //
    // The local end of a segmented transfer: several workers read or write
    // disjoint slices of the same file at once. Each gets its own descriptor,
    // so there's no shared seek position to fight over.

    public static func size(of path: String) -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    public static func read(_ path: String, offset: UInt64, length: Int) throws -> Data {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw TransferError.operationFailed("Could not read \(path)")
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: length) ?? Data()
    }

    /// Make a file of exactly `size` bytes, ready to be filled in any order.
    public static func createEmpty(_ path: String, size: UInt64) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
        guard fm.createFile(atPath: path, contents: nil) else {
            throw TransferError.operationFailed("Could not create \(path)")
        }
        guard size > 0, let handle = FileHandle(forWritingAtPath: path) else { return }
        defer { try? handle.close() }
        // Sparse until written, so this costs nothing but reserves the length.
        try handle.truncate(atOffset: size)
    }

    public static func write(_ path: String, offset: UInt64, data: Data) throws {
        guard let handle = FileHandle(forWritingAtPath: path) else {
            throw TransferError.operationFailed("Could not write to \(path)")
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: data)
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
