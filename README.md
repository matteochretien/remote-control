# RemoteControl

A native macOS client for **SFTP, FTP, and SMB** with a two-pane (local ↔ remote)
browser and a **Liquid Glass** UI. SFTP authenticates through the **ssh-agent** at
`$SSH_AUTH_SOCK` (e.g. the **Bitwarden** SSH agent), or via key files / passwords.

## Requirements

- macOS 26 (Tahoe) — required for Liquid Glass.
- **Full Xcode** to build the GUI. SwiftUI on macOS 26 needs the `SwiftUIMacros`
  compiler plugin, which ships only with Xcode, not the Command Line Tools.
  Select it once:
  ```sh
  sudo xcode-select -s /Applications/Xcode-beta.app
  ```
- `brew install libssh2` — the app links against it for SFTP.

No Apple developer account is needed: the app is non-sandboxed and ad-hoc signed.

## Building & running

Open the package in Xcode and press ▶ (`Cmd+R`), choosing the **RemoteControl**
scheme and **My Mac**:

```sh
open Package.swift
```

Or build a double-clickable app from the command line:

```sh
Scripts/make-app.sh          # → build/RemoteControl.app
open build/RemoteControl.app
```

## Using it

1. Click **+** in the sidebar to add a server: name, protocol, host, port, username.
2. Pick an authentication method:
   - **ssh-agent** (SFTP) — uses `$SSH_AUTH_SOCK`; unlock Bitwarden first.
   - **Private key file** — with an optional passphrase.
   - **Password**, or **Anonymous** for FTP.
   - SMB additionally needs a **share** name.
3. Click the server in the sidebar to connect. The right pane shows the remote
   filesystem, the left your Mac.
4. Select files and use **Upload** / **Download**; progress appears in **Transfers**.
   Right-click for New Folder, Rename, and Delete.

Passwords and key passphrases are stored in the **Keychain**; connection metadata
lives in `~/Library/Application Support/RemoteControl/connections.json`.

## Trying the engine without the GUI — `rc-smoke`

This CLI harness builds with the Command Line Tools alone (no Xcode):

```sh
swift build --product rc-smoke

.build/debug/rc-smoke sftp your-host 22 youruser agent
.build/debug/rc-smoke sftp your-host 22 youruser password:secret
.build/debug/rc-smoke sftp your-host 22 youruser key:/path/to/id_ed25519
.build/debug/rc-smoke ftp  your-host 21 -        anonymous
.build/debug/rc-smoke smb  your-host 445 youruser password:secret ShareName
```

It connects, resolves the start directory, and prints a listing.

## Architecture

| Component | Location | Notes |
|---|---|---|
| Shared types | `Sources/RemoteControlShared` | `Connection`, `FileEntry`, `ConnectionStore`, Keychain, path helpers |
| Engine | `Sources/RemoteControlKit` | SFTP (libssh2), FTP (libcurl via `CCurlShim`), SMB (`SMBClient`) |
| GUI app | `Sources/RemoteControl` | SwiftUI + Liquid Glass, two-pane browser |
| CLI harness | `Sources/rcsmoke` | Headless testing |

Notes on the native bindings:

- **SFTP** uses libssh2. Its convenience entry points are C macros (invisible to
  Swift), so the `_ex` functions are called directly. Agent auth resolves the
  socket itself — falling back to well-known paths (Bitwarden, 1Password) when
  `SSH_AUTH_SOCK` isn't inherited, which happens when launching from Xcode.
- **FTP** uses libcurl. `curl_easy_setopt` is variadic and can't be called from
  Swift, so `Sources/CCurlShim` provides typed wrappers.
