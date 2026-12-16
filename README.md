# RemoteControl

A native macOS client for **SFTP, FTP, SMB and WebDAV** with a two-pane browser.
SFTP authenticates through the **ssh-agent** at `$SSH_AUTH_SOCK` (e.g. the
**Bitwarden** SSH agent), or via key files / passwords.

## Features

**Connections**
- SFTP, FTP, SMB and WebDAV (HTTPS or HTTP), several servers connected at once
- Sign-in by ssh-agent, private key file, password, access token or anonymously,
  depending on the protocol; secrets are stored in the Keychain
- Server groups and reordering in the sidebar
- Test Connection before saving

**Browsing**
- Two panes, each showing This Mac, a mounted disk or a server
- Breadcrumb and Go to Folder, hidden-file toggle, Finder-like keyboard shortcuts
- New folder, rename, delete, Get Info and on-demand folder sizes
- Show in Finder, and Open in Terminal (local folders, or SSH on SFTP servers)

**Transfers**
- Local, server and server-to-server copies and moves
- Drag and drop between panes and with Finder; cut, copy and paste
- Several files at once, and large files split across connections where the
  protocol allows it
- Speed and connection limits, per server or for everything at once
- Automatic retry of transient failures, and manual retry from the Transfers panel
- A prompt before overwriting: Replace, Keep Both, Skip or Cancel

**Opening files**
- Quick Look previews
- Audio and video stream without downloading the whole file first
- Other files open in their app, and saved changes are uploaded back

**Administrator access (SFTP)**
- Retry as Admin runs an operation through `sudo`; the password is never written
  to disk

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

Or install it for good:

```sh
Scripts/install.sh           # builds, then moves it to /Applications
open -a RemoteControl
```

`install.sh` quits a running copy first, refuses to overwrite anything in
`/Applications` that isn't this app, and re-registers the bundle so Finder and
the Dock notice the new build.

### The icon

The app icon is drawn in code — `Scripts/AppIconArt.swift` — so there is no
binary design file to keep in sync. `make-app.sh` copies `Resources/AppIcon.icns`
into the bundle and regenerates it if it is missing. Three designs are in the
art file; to switch, redraw and rebuild:

```sh
Scripts/make-icon.sh transfer   # folder (default) | transfer | remote
```

The tile fills its whole square with a 22.5% corner radius rather than sitting
inset the way pre-Tahoe icons did: macOS 26 draws a grey plate behind any icon
whose silhouette it doesn't recognise, and that shape is the one it adopts as
its own — mask, shadow and all.

## Using it

### Connections

Click **+** in the sidebar: name, protocol, host, port, username, then an
authentication method — **ssh-agent** (SFTP), **private key file**, **password**,
**access token** (WebDAV bearer) or **anonymous** (FTP, public WebDAV).
**Test Connection** verifies the settings before saving.

Several servers can be connected at once; each shows a status dot in the sidebar.

For **SMB**, leaving the share name empty makes the root of the connection list
every share on the server, so you can browse into whichever you want.

For **WebDAV**, set **Base path** to where the DAV tree starts — Nextcloud and
ownCloud serve it from `/remote.php/dav/files/<username>`, others from the host
root (leave it empty). **Use HTTPS** is on by default and picks port 443; turning
it off moves to 80 and warns you that the password would cross the network in
the clear.

### The two panes

Neither pane is fixed to "local" or "remote". The menu at the top of each pane
switches it between **This Mac** and any connected server, and each pane
remembers where you were per source. **Server-to-server transfers** are just a
matter of pointing one pane at each — the file is relayed through your Mac.

Per pane: navigate, refresh, create folders, and toggle **hidden files** (the eye
button). A pane showing **This Mac** or a mounted disk can hand what it's looking
at to **Finder** — the selection, or the folder itself when nothing is selected.

### Files

| Action | Shortcut |
|---|---|
| Open folder / file | **Return** or double-click |
| Quick Look (read-only) | **Space** — ↑/↓ (or ←/→) move the preview through the folder |
| Rename | **F2** — Return confirms, Escape cancels |
| Delete | **Cmd-Delete** — Return confirms in the dialog |
| Go up a folder | **Backspace**, or Cmd-↑ |
| Open selection | Cmd-↓ |
| Clear selection | **Escape** |
| Copy / cut / paste | **Cmd-C** / **Cmd-X** / **Cmd-V**, the Edit menu, or the context menu |
| Copy / move to the other pane | Context menu, or the arrow buttons in the bar |
| Get Info (size, permissions, owner) | Context menu |
| Show in Finder (local panes) | **Cmd-Shift-F**, the Finder button, or the context menu |
| Show/hide hidden files | **Cmd-Shift-.**, the eye button, or the context menu |

### Copy, cut and paste

Paste goes into the folder the pane is showing, on whichever server or disk that
is. Pasting into the folder the items came from duplicates them ("report 2.pdf");
cut rows are faded until they are pasted.

It works with Finder too. Files copied there paste into any pane, and files
copied from a local pane paste into Finder (Cmd-Option-V there moves them). Finder
can only paste files that exist, so copying from a server also downloads the
selection, up to 100 MB, and Finder can paste it once the transfer has finished.
For anything larger, drag it out. A cut from a server pane pastes into panes only.

### Opening files

**Audio and video stream** on **every protocol** — SFTP (`libssh2_sftp_seek64`),
SMB (`FileReader.read(offset:length:)`), FTP (libcurl `CURLOPT_RANGE`, i.e.
`REST`) and WebDAV (an HTTP `Range` header). Rather than downloading first, the file is published on a loopback HTTP
server (127.0.0.1 only, with a random per-file token) and the player is handed a
URL, so playback starts immediately and seeking fetches only the bytes it lands
on. A multi-gigabyte film never has to come down in full.

A protocol with an open handle (SFTP, SMB) is fed in 256 KB reads, which cost a
single round trip each. One where every read is a fresh request — **WebDAV** (an
HTTP request) or **FTP** (a whole login: connect, `USER`/`PASS`, `PASV`, `REST`,
`RETR`) — implements `RangeStreamable` instead, so the player's range becomes a
*single* upstream request whose bytes are forwarded as they arrive. The chunked
loop is invisible on a LAN and reduces a remote server to a stutter: measured
against a server with 50 ms of per-request overhead, streaming an 8 MB range is
**~30x** faster on both protocols.

**Everything else downloads, opens, and syncs back.** The copy is watched, and
saving in the app that opened it uploads the change to the server automatically.

**Temporary copies are cleaned up** — when the app that opened them quits, when
the session disconnects, when RemoteControl quits, and on next launch for
anything a crash left behind. Quick Look previews are deleted as soon as the
panel closes. The **Transfers** popover lists what's currently open and lets you
close an item early (saving any pending change first).

### Elevated (sudo) access over SFTP

When a folder can't be read, or an upload is refused for permissions, the pane
offers **Retry as Admin**. RemoteControl then runs the operation through `sudo`
on a parallel SSH exec channel (the SFTP subsystem itself has no notion of
privilege escalation).

Passwordless (NOPASSWD) sudo is **probed first**, so on a host that doesn't want a
password you are never asked for one. The pane shows an **Admin** badge while
elevated; clicking it returns to normal privileges *and wipes the credential*.

#### How the sudo password is handled

It is never persisted. It does not go to disk, the Keychain, `connections.json`,
any log, or the process arguments. It exists only in the memory of the running
app, and only for as long as it's useful:

| Protection | Detail |
|---|---|
| Storage | A manually allocated buffer (`SecureBytes`), not a `String` or `Array` — the runtime is free to copy and reallocate those, leaving plaintext in freed memory. |
| Erasure | Zeroed with `memset_s`, which the optimiser may not elide as a dead store, unlike `memset`. |
| Idle expiry | Wiped after **5 minutes** unused, mirroring sudo's own `timestamp_timeout` so the cache never outlives what the server honours. |
| Explicit wipe | On disconnect, on leaving admin mode, on app quit, and immediately if the server rejects it. |
| In transit | Written to `sudo -S` once to refresh its timestamp, then the buffer that carried it is zeroed. Real commands run under `sudo -n`, so the password is never sent again and stdin stays free for file data. |
| Core dumps | Disabled at launch (`RLIMIT_CORE = 0`) so a crash can't spill it to disk. |
| Never logged | It is not interpolated into any error, message, or command string. |

**The honest limits.** The password necessarily exists as a `String` first, inside
the SwiftUI field that collected it, and those copies are outside our control.
Nothing here defends against malware already running as your user, a debugger
attached to the process, or memory paged to an unencrypted swap file. This
reduces the window and the number of copies; it is not a guarantee.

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
.build/debug/rc-smoke webdav cloud.example.com 443 alice password:secret /remote.php/dav/files/alice
.build/debug/rc-smoke webdav dav.example.com 443 alice token:xoxb-... -
RC_PLAINTEXT=1 .build/debug/rc-smoke webdav nas.lan 80 alice password:secret /dav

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
| Engine | `Sources/RemoteControlKit` | SFTP (libssh2), FTP (libcurl via `CCurlShim`), SMB (`SMBClient`), WebDAV (`URLSession`) |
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
