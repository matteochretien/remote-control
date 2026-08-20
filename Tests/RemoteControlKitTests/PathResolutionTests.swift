import Testing
import Foundation
@testable import RemoteControlKit

// What the address field does with whatever gets typed into it.

// MARK: - Normalising

@Test func normalizeCollapsesSlashesAndDots() {
    #expect(RemotePath.normalize("/var//log/./nginx") == "/var/log/nginx")
    #expect(RemotePath.normalize("/var/log/") == "/var/log")
    #expect(RemotePath.normalize("/") == "/")
    #expect(RemotePath.normalize("") == ".")
}

@Test func normalizeResolvesParentReferences() {
    #expect(RemotePath.normalize("/var/log/../lib") == "/var/lib")
    #expect(RemotePath.normalize("/var/log/../..") == "/")
    // Above the root there is nowhere to go, so `..` is dropped.
    #expect(RemotePath.normalize("/../../etc") == "/etc")
    // A relative path can genuinely climb, so there it's kept.
    #expect(RemotePath.normalize("docs/../..") == "..")
}

// MARK: - Remote input

@Test func remoteResolveTakesRelativeInputFromCurrentFolder() {
    #expect(RemotePath.resolve("nginx", from: "/var/log") == "/var/log/nginx")
    #expect(RemotePath.resolve("../lib", from: "/var/log") == "/var/lib")
    #expect(RemotePath.resolve("/etc/ssh", from: "/var/log") == "/etc/ssh")
}

@Test func remoteResolveTreatsTildeAsHome() {
    // SFTP resolves relative paths from the login directory, so home is ".".
    #expect(RemotePath.resolve("~", from: "/var/log") == ".")
    #expect(RemotePath.resolve("~/projects", from: "/var/log") == "projects")
}

@Test func remoteResolveTidiesTypedInput() {
    #expect(RemotePath.resolve("  /srv/www/  ", from: "/") == "/srv/www")
    #expect(RemotePath.resolve("", from: "/var/log") == "/var/log")
    // Home-relative browsing, where the pane's own path is ".".
    #expect(RemotePath.resolve("projects/site", from: ".") == "projects/site")
}

// MARK: - Local input

@Test func localResolveExpandsTildeAndRelativePaths() {
    let home = LocalFileSystem.homeDirectory
    #expect(LocalFileSystem.resolve("~/Documents", from: "/tmp") == home + "/Documents")
    #expect(LocalFileSystem.resolve("Documents", from: home) == home + "/Documents")
    #expect(LocalFileSystem.resolve("/usr/local", from: home) == "/usr/local")
    #expect(LocalFileSystem.resolve("", from: home) == home)
}

@Test func localResolveAcceptsAShellEscapedPath() {
    let home = LocalFileSystem.homeDirectory
    #expect(LocalFileSystem.resolve("~/My\\ Files", from: "/") == home + "/My Files")
}

@Test func localResolveClimbsAndTidies() {
    #expect(LocalFileSystem.resolve("../local", from: "/usr/share") == "/usr/local")
    #expect(LocalFileSystem.resolve("/usr//share/", from: "/") == "/usr/share")
}
