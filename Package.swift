// swift-tools-version: 6.0
import PackageDescription

// RemoteControl — native macOS FTP/SFTP/SMB client with a Liquid Glass UI.
//
// Building the GUI needs full Xcode (SwiftUI on macOS 26 requires the
// SwiftUIMacros plugin, which the Command Line Tools don't ship). The libraries
// and the rc-smoke CLI build with the Command Line Tools alone.
// See Scripts/make-app.sh to assemble a runnable .app bundle.
let package = Package(
    name: "RemoteControl",
    platforms: [.macOS("26.0")],
    products: [
        // Pure-Swift shared types: models, connection store, path helpers.
        .library(name: "RemoteControlShared", targets: ["RemoteControlShared"]),
        // The protocol engine (SFTP/FTP/SMB).
        .library(name: "RemoteControlKit", targets: ["RemoteControlKit"]),
        // The SwiftUI app.
        .executable(name: "RemoteControl", targets: ["RemoteControl"]),
        // Command-line harness to exercise the protocol engine without the GUI.
        .executable(name: "rc-smoke", targets: ["rcsmoke"]),
    ],
    dependencies: [
        // Pure-Swift SMB2/3 client (MIT). No C linkage needed.
        // Fetched over SSH so the Bitwarden ssh-agent handles GitHub auth;
        // see the github.com block in ~/.ssh/config, which pins IdentityAgent
        // so Xcode's git finds the agent without $SSH_AUTH_SOCK.
        .package(url: "git@github.com:kishikawakatsumi/SMBClient.git", from: "0.3.1"),
    ],
    targets: [
        // libssh2 (Homebrew) — provides SFTP + ssh-agent auth via $SSH_AUTH_SOCK.
        .systemLibrary(
            name: "Cssh2",
            path: "Sources/Cssh2",
            pkgConfig: "libssh2",
            providers: [.brew(["libssh2"])]
        ),
        // C shim over libcurl's variadic setopt/getinfo (FTP / FTPS). Its umbrella
        // header includes <curl/curl.h>, so importing it re-exports the curl API.
        .target(
            name: "CCurlShim",
            linkerSettings: [.linkedLibrary("curl")]
        ),
        .target(
            name: "RemoteControlShared",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RemoteControlKit",
            dependencies: [
                "RemoteControlShared",
                "Cssh2",
                "CCurlShim",
                .product(name: "SMBClient", package: "SMBClient"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "RemoteControl",
            dependencies: ["RemoteControlKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "rcsmoke",
            dependencies: ["RemoteControlKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "RemoteControlKitTests",
            dependencies: ["RemoteControlKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
