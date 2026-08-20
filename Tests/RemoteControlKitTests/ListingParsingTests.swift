import Testing
import Foundation
@testable import RemoteControlKit

// MARK: - Permission bits

@Test func modeBitsParsesCommonPermissions() {
    #expect(FileEntry.modeBits(fromListingField: "-rw-r--r--") == 0o644)
    #expect(FileEntry.modeBits(fromListingField: "drwxr-xr-x") == 0o755)
    #expect(FileEntry.modeBits(fromListingField: "-rwxrwxrwx") == 0o777)
    #expect(FileEntry.modeBits(fromListingField: "----------") == 0o000)
    #expect(FileEntry.modeBits(fromListingField: "-rw-------") == 0o600)
}

@Test func modeBitsIgnoresSetuidWithoutExecute() {
    // Capital S/T mean the special bit is set but execute is NOT.
    #expect(FileEntry.modeBits(fromListingField: "-rwSr--r--") == 0o644)
    #expect(FileEntry.modeBits(fromListingField: "drwxrwxrwT") == 0o776)
}

@Test func modeBitsRejectsShortFields() {
    #expect(FileEntry.modeBits(fromListingField: "-rw-") == nil)
    #expect(FileEntry.modeBits(fromListingField: "") == nil)
}

@Test func permissionStringRoundTrips() {
    let entry = FileEntry(path: "/a", name: "a", isDirectory: false, permissions: 0o754)
    #expect(entry.permissionString == "rwxr-xr--")
    #expect(entry.permissionOctal == "754")
}

// MARK: - Elevated SFTP listing (GNU `ls -lAQ --time-style=+%s`)

@Test func parsesQuotedListing() {
    let output = """
    total 24
    drwxr-x--- 2 root root 4096 1700000000 "secrets"
    -rw-r--r-- 1 root adm 1234 1700000060 "auth.log"
    lrwxrwxrwx 1 root root 7 1700000120 "current" -> "auth.log"
    """
    let entries = SFTPClient.parseQuotedListing(output, directory: "/var/log")

    #expect(entries.count == 3)

    let dir = entries[0]
    #expect(dir.name == "secrets")
    #expect(dir.path == "/var/log/secrets")
    #expect(dir.isDirectory)
    #expect(dir.permissions == 0o750)
    #expect(dir.owner == "root")

    let file = entries[1]
    #expect(file.name == "auth.log")
    #expect(!file.isDirectory)
    #expect(file.size == 1234)
    #expect(file.group == "adm")
    #expect(file.modified == Date(timeIntervalSince1970: 1700000060))

    let link = entries[2]
    #expect(link.isSymlink)
    // The target must not leak into the name.
    #expect(link.name == "current")
}

@Test func parsesNamesContainingSpaces() {
    let output = #"-rw-r--r-- 1 root root 10 1700000000 "my notes file.txt""#
    let entries = SFTPClient.parseQuotedListing(output, directory: "/tmp")
    #expect(entries.count == 1)
    #expect(entries[0].name == "my notes file.txt")
    #expect(entries[0].path == "/tmp/my notes file.txt")
}

@Test func unescapesQuotedNames() {
    let output = #"-rw-r--r-- 1 root root 10 1700000000 "odd\"name\\here""#
    let entries = SFTPClient.parseQuotedListing(output, directory: "/tmp")
    #expect(entries.count == 1)
    #expect(entries[0].name == #"odd"name\here"#)
}

@Test func skipsTotalLineAndDotEntries() {
    let output = """
    total 8
    drwxr-xr-x 2 root root 4096 1700000000 "."
    drwxr-xr-x 3 root root 4096 1700000000 ".."
    -rw-r--r-- 1 root root 5 1700000000 "real"
    """
    let entries = SFTPClient.parseQuotedListing(output, directory: "/x")
    #expect(entries.map(\.name) == ["real"])
}

@Test func dotFilesAreMarkedHidden() {
    let output = #"-rw------- 1 root root 5 1700000000 ".bashrc""#
    let entries = SFTPClient.parseQuotedListing(output, directory: "/root")
    #expect(entries[0].isHidden)
}

// MARK: - FTP listing

@Test func parsesUnixFTPListing() {
    let output = """
    drwxr-xr-x   2 ftp      ftp          4096 Jan 01 12:00 pub
    -rw-r--r--   1 ftp      ftp        123456 Jan 01 12:00 readme.txt
    """
    let entries = FTPClient.parseUnixListing(output, directory: "/")

    #expect(entries.count == 2)
    #expect(entries[0].name == "pub")
    #expect(entries[0].isDirectory)
    #expect(entries[0].permissions == 0o755)
    #expect(entries[1].size == 123456)
    #expect(entries[1].owner == "ftp")
}

// MARK: - Hidden-file filtering

@Test func visibleFiltersHiddenEntries() {
    let entries = [
        FileEntry(path: "/a/.hidden", name: ".hidden", isDirectory: false),
        FileEntry(path: "/a/shown", name: "shown", isDirectory: false),
    ]
    #expect(entries.visible(showingHidden: false).map(\.name) == ["shown"])
    #expect(entries.visible(showingHidden: true).count == 2)
}

@Test func sortingPutsDirectoriesFirst() {
    let entries = [
        FileEntry(path: "/z", name: "zebra", isDirectory: false),
        FileEntry(path: "/a", name: "apple", isDirectory: false),
        FileEntry(path: "/m", name: "Mango", isDirectory: true),
    ]
    #expect(entries.sortedForBrowser().map(\.name) == ["Mango", "apple", "zebra"])
}

// MARK: - Shell quoting

@Test func shellQuotingIsInjectionSafe() {
    #expect(SSHExec.quote("/var/log") == "'/var/log'")
    #expect(SSHExec.quote("a b") == "'a b'")
    // A single quote in the path must not break out of the quoted string.
    #expect(SSHExec.quote("it's") == #"'it'\''s'"#)
    #expect(SSHExec.quote("; rm -rf /") == "'; rm -rf /'")
}

// MARK: - What FTP can do

@Test func ftpStreamsARangeOnOneLogin() {
    let client: TransferClient = TransferClientFactory.make(
        for: Connection(name: "ftp", proto: .ftp, host: "h", username: "u", authKind: .password),
        secret: "pw"
    )
    // The casts `FileAccess` and `MediaStreamServer` make to decide what a
    // connection can do — asserting those is what stops a capability being
    // dropped by accident.
    #expect(client is RandomAccessReadable)
    #expect(client is RangedFileDownloadable)
    // Without this, playing a film means a fresh FTP login per 256 KB, which
    // is invisible on a LAN and reduces a remote server to a stutter.
    #expect(client is RangeStreamable)
    // FTP can't write at an offset, and has no copy command at all.
    #expect(!(client is RandomAccessWritable))
    #expect(!(client is ServerSideCopyable))
}
