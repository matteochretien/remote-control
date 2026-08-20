import AppKit
import Foundation

/// A mounted disk — the boot drive, a USB key, a disk image, a network share
/// someone else mounted in Finder.
///
/// Volumes are local as far as the app is concerned: a pane showing one is still
/// browsing this Mac's filesystem, just somewhere other than the home folder.
struct VolumeInfo: Identifiable, Hashable {
    let url: URL
    let name: String
    let symbol: String
    /// True for the disk the system booted from, which is listed first.
    let isRoot: Bool

    var path: String { url.path }
    var id: String { path }
}

enum Volumes {
    private static let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
        .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey,
        .volumeIsBrowsableKey,
    ]

    /// Everything currently mounted and worth showing, boot disk first.
    static func mounted() -> [VolumeInfo] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        return urls.compactMap(describe).sorted { a, b in
            if a.isRoot != b.isRoot { return a.isRoot }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private static func describe(_ url: URL) -> VolumeInfo? {
        let values = try? url.resourceValues(forKeys: Set(keys))
        // Volumes the Finder itself wouldn't show (helper mounts, snapshots)
        // have no business in the picker either.
        guard values?.volumeIsBrowsable ?? true else { return nil }

        let isRoot = values?.volumeIsRootFileSystem ?? (url.path == "/")
        let isNetwork = !(values?.volumeIsLocal ?? true)
        let isRemovable = (values?.volumeIsRemovable ?? false) || (values?.volumeIsEjectable ?? false)

        return VolumeInfo(
            url: url,
            name: values?.volumeName ?? url.lastPathComponent,
            symbol: isNetwork ? "externaldrive.connected.to.line.below"
                  : isRemovable ? "externaldrive"
                  : "internaldrive",
            isRoot: isRoot
        )
    }

    /// Call `changed` whenever a disk is plugged in, ejected or renamed.
    ///
    /// Returns the observer tokens; keeping them alive is the caller's job, and
    /// dropping them stops the notifications.
    static func observe(_ changed: @escaping @MainActor (URL?) -> Void) -> [any NSObjectProtocol] {
        let center = NSWorkspace.shared.notificationCenter
        return [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                // `didUnmount` names the disk that went away, so a pane showing
                // it can be sent home before it starts erroring.
                let gone = name == NSWorkspace.didUnmountNotification
                    ? note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                    : nil
                MainActor.assumeIsolated { changed(gone) }
            }
        }
    }
}
