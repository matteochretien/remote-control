# RemoteControl

A native macOS client for **SFTP, FTP, and SMB** with a two-pane browser.
SFTP authenticates through the **ssh-agent** at `$SSH_AUTH_SOCK` (e.g. the
**Bitwarden** SSH agent), or via key files / passwords.

## Requirements

- macOS 26 (Tahoe).
- **Full Xcode** to build the GUI. SwiftUI on macOS 26 needs the `SwiftUIMacros`
  compiler plugin, which ships only with Xcode, not the Command Line Tools:
  ```sh
  sudo xcode-select -s /Applications/Xcode-beta.app
  ```
- `brew install libssh2` — the app links against it for SFTP.

No Apple developer account is needed: the app is non-sandboxed and ad-hoc signed.

## Building & running

```sh
open Package.swift        # then press Cmd+R with the RemoteControl scheme
```

Or build a double-clickable app:

```sh
Scripts/make-app.sh          # → build/RemoteControl.app
open build/RemoteControl.app
```

## Using it

### Connections

Click **+** in the sidebar: name, protocol, host, port, username, then an
authentication method — **ssh-agent** (SFTP), **private key file**, **password**,
or **anonymous** (FTP). **Test Connection** verifies the settings before saving.

Several servers can be connected at once; each shows a status dot in the sidebar.

For **SMB**, leaving the share name empty makes the root of the connection list
every share on the server, so you can browse into whichever you want.

### The two panes

Neither pane is fixed to "local" or "remote". The menu at the top of each pane
switches it between **This Mac** and any connected server, and each pane
remembers where you were per source. **Server-to-server transfers** are just a
matter of pointing one pane at each — the file is relayed through your Mac.

Per pane: navigate, refresh, create folders, and toggle **hidden files** (the eye
button).

### Files

| Action | How |
|---|---|
| Open folder | Double-click |
| Open file in its default app | Double-click or Return |
| Quick Look | Select and press **Space** |
| Copy / move to the other pane | Context menu, or the arrow buttons in the bar |
| Get Info (size, permissions, owner) | Context menu |
| Rename / delete / new folder | Context menu and toolbar |

Opening a remote file downloads it, hands it to the default app, and then
**watches it — saving in that app uploads the change straight back**. Quick Look
is read-only.

### Elevated (sudo) access over SFTP

When a folder can't be read, or an upload is refused for permissions, the pane
offers **Retry as Admin**. RemoteControl then runs the operation through `sudo`
on a parallel SSH exec channel (the SFTP subsystem itself has no notion of
privilege escalation).

The sudo password is asked for once and held **in memory for that session only** —
never written to disk or the Keychain. It's used solely to refresh sudo's
credential timestamp (`sudo -v`), after which commands run under `sudo -n`, which
keeps stdin free for file data. Passwordless (NOPASSWD) sudo is detected and used
without prompting. The pane shows an **Admin** badge while elevated; click it to
drop back to normal privileges.

## Trying the engine without the GUI — `rc-smoke`

This CLI harness builds with the Command Line Tools alone (no Xcode):

```sh
swift build --product rc-smoke

.build/debug/rc-smoke sftp your-host 22 youruser agent
.build/debug/rc-smoke sftp your-host 22 youruser password:secret
.build/debug/rc-smoke sftp your-host 22 youruser key:/path/to/id_ed25519
.build/debug/rc-smoke ftp  your-host 21 -        anonymous
.build/debug/rc-smoke smb  your-host 445 youruser password:secret ShareName
.build/debug/rc-smoke smb  your-host 445 youruser password:secret -    # list shares

# Exercise the sudo path headlessly:
RC_SUDO=1 RC_SUDO_PASSWORD=hunter2 \
  .build/debug/rc-smoke sftp your-host 22 youruser agent /root
```

It connects, resolves the start directory, and prints a listing with permissions,
owner, and hidden flags.

## Tests

```sh
swift test
```

Covers the fiddly parsing: POSIX mode bits, the GNU `ls -lAQ` parser behind
elevated listings (quoted names, escapes, symlink targets), the FTP `LIST`
parser, sorting/hidden filtering, and shell-quoting safety.

## Architecture

| Component | Location | Notes |
|---|---|---|
| Shared types | `Sources/RemoteControlShared` | `Connection`, `FileEntry`, `ConnectionStore`, Keychain, path helpers |
| Engine | `Sources/RemoteControlKit` | SFTP (libssh2), FTP (libcurl via `CCurlShim`), SMB (`SMBClient`) |
| GUI app | `Sources/RemoteControl` | SwiftUI, two-pane browser |
| CLI harness | `Sources/rcsmoke` | Headless testing |

Key pieces in the engine:

- **`FileAccess`** is one endpoint — local disk, or a server, optionally elevated.
  Panes and transfers talk to it instead of branching on local-vs-remote
  everywhere.
- **`TransferEngine`** walks a selection into a flat plan of directories and
  files, then copies each one. Server-to-server staging happens here.
- **SFTP** uses libssh2. Its convenience entry points are C macros (invisible to
  Swift), so the `_ex` functions are called directly. Agent auth resolves the
  socket itself — falling back to well-known paths (Bitwarden, 1Password) when
  `SSH_AUTH_SOCK` isn't inherited, which happens when launching from Xcode.
- **FTP** uses libcurl. `curl_easy_setopt` is variadic and can't be called from
  Swift, so `Sources/CCurlShim` provides typed wrappers.
