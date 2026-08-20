import SwiftUI
import UniformTypeIdentifiers
import RemoteControlKit

struct ConnectionEditor: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var draft: Connection
    @State private var secret: String = ""
    @State private var portText: String = ""
    @State private var showKeyImporter = false

    @State private var isTesting = false
    @State private var testOutcome: AppModel.TestOutcome?

    /// The picked group: a name, "" for none, or the sentinel meaning a new one
    /// whose name is being typed below.
    @State private var groupChoice = ""
    @State private var newGroupName = ""
    /// Can't collide with a real group: a name is trimmed before it's stored,
    /// so no group can be called this.
    private static let newGroupTag = "\u{1}new"

    private let isNew: Bool

    init(model: AppModel, draft: Connection) {
        self.model = model
        self._draft = State(initialValue: draft)
        self.isNew = !model.store.connections.contains { $0.id == draft.id }
    }

    private var availableAuth: [AuthKind] { AuthKind.available(for: draft.proto) }
    private var needsSecret: Bool { draft.authKind.needsStoredSecret }
    private var secretLabel: String {
        switch draft.authKind {
        case .keyFile: return "Key passphrase"
        case .token: return "Access token"
        default: return "Password"
        }
    }
    private var canSubmit: Bool { !draft.host.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Text(isNew ? "New Connection" : "Edit Connection")
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)

            Form {
                Section("General") {
                    TextField("Name", text: $draft.name, prompt: Text("My Server"))
                    Picker("Protocol", selection: $draft.proto) {
                        ForEach(ConnectionProtocol.allCases) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .onChange(of: draft.proto) { _, newValue in
                        let port = newValue.defaultPort(secure: draft.useTLS)
                        draft.port = port
                        portText = String(port)
                        if !AuthKind.available(for: newValue).contains(draft.authKind) {
                            draft.authKind = AuthKind.available(for: newValue).first ?? .password
                        }
                        testOutcome = nil
                    }

                    Picker("Group", selection: $groupChoice) {
                        Text("None").tag("")
                        ForEach(model.store.groups, id: \.self) { Text($0).tag($0) }
                        Divider()
                        Text("New Group…").tag(Self.newGroupTag)
                    }
                    if groupChoice == Self.newGroupTag {
                        TextField("Group name", text: $newGroupName,
                                  prompt: Text("Work, Home, Clients…"))
                    }
                }

                Section("Server") {
                    TextField("Host", text: $draft.host, prompt: Text("example.com or 192.168.1.10"))
                    if draft.proto.usesTLSChoice {
                        Toggle("Use HTTPS", isOn: $draft.useTLS)
                            .onChange(of: draft.useTLS) { oldValue, newValue in
                                // Follow the scheme with the port, but only
                                // while it's still the default one — a port
                                // typed by hand is there for a reason.
                                let previous = draft.proto.defaultPort(secure: oldValue)
                                guard draft.port == previous else { return }
                                let port = draft.proto.defaultPort(secure: newValue)
                                draft.port = port
                                portText = String(port)
                            }
                    }
                    TextField("Port", text: $portText,
                              prompt: Text("\(draft.proto.defaultPort(secure: draft.useTLS))"))
                        .onChange(of: portText) { _, newValue in
                            if let p = Int(newValue.filter(\.isNumber)) { draft.port = p }
                        }
                    if draft.proto.usesShare {
                        TextField("Share", text: shareBinding, prompt: Text("Leave empty to browse all shares"))
                        Text("With no share name, the root of the connection lists every share on the server.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if draft.proto.usesBasePath {
                        TextField("Base path", text: basePathBinding,
                                  prompt: Text("/remote.php/dav/files/username"))
                        Text("The URL path the WebDAV tree starts at — everything you browse "
                             + "sits under it. Leave empty if the server serves WebDAV from "
                             + "its root.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TextField("Start path", text: $draft.remotePath,
                              prompt: Text(startPathPrompt))
                }

                Section("Authentication") {
                    // A bearer token carries its own identity; there's nothing
                    // for a username to do next to it.
                    if draft.authKind != .token, draft.authKind != .anonymous || draft.proto == .ftp {
                        TextField("Username", text: $draft.username, prompt: Text("user"))
                            .disabled(draft.authKind == .anonymous)
                    }
                    Picker("Method", selection: $draft.authKind) {
                        ForEach(availableAuth) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }

                    if draft.authKind == .agent {
                        Label {
                            Text("Uses the ssh-agent at $SSH_AUTH_SOCK (e.g. Bitwarden). Unlock the agent before connecting.")
                        } icon: {
                            Image(systemName: "key.radiowaves.forward")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }

                    if draft.authKind == .keyFile {
                        HStack {
                            Text("Private key")
                            Spacer()
                            Text(draft.privateKeyPath.map { ($0 as NSString).lastPathComponent } ?? "None")
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Button("Choose…") { showKeyImporter = true }
                        }
                    }

                    if draft.authKind == .token {
                        Label {
                            Text("Sent as an \"Authorization: Bearer\" header. Nextcloud app "
                                 + "passwords are ordinary passwords, not tokens — use "
                                 + "Password for those.")
                        } icon: {
                            Image(systemName: "key.horizontal")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }

                    if needsSecret {
                        SecureField(secretLabel, text: $secret,
                                    prompt: Text(draft.authKind == .keyFile ? "Optional" : "Required"))
                    }

                    if draft.proto.usesTLSChoice, !draft.useTLS, needsSecret {
                        Label {
                            Text("Without HTTPS this \(secretLabel.lowercased()) crosses the "
                                 + "network in the clear. Fine on a trusted LAN, not over "
                                 + "the internet.")
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        .font(.callout)
                        .foregroundStyle(.orange)
                    }
                }

                Section("Transfers") {
                    Picker("Connections", selection: $draft.parallelTransfers) {
                        Text("Automatic (\(draft.proto.defaultParallelTransfers))").tag(0)
                        ForEach([1, 2, 3, 4, 6, 8], id: \.self) { count in
                            Text("\(count)").tag(count)
                        }
                    }
                    Text(parallelismHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField("Speed limit", text: speedLimitBinding,
                              prompt: Text("No limit"))
                        .help("Total for this server across every connection, in MB/s.")
                    Text("Megabytes per second, shared across the connections above. "
                         + "Leave empty to go as fast as the server allows.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let testOutcome {
                    Section("Test") { testResult(testOutcome) }
                }
            }
            .formStyle(.grouped)
            .onChange(of: draft) { _, _ in testOutcome = nil }

            Divider()
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button {
                    Task { await test() }
                } label: {
                    if isTesting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Testing…")
                        }
                    } else {
                        Text("Test Connection")
                    }
                }
                .disabled(!canSubmit || isTesting)
                .help("Connect and list the start folder without saving")

                Spacer()
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
            }
            .padding(20)
        }
        .frame(width: 540, height: 660)
        .onAppear {
            portText = String(draft.port)
            secret = model.store.secret(for: draft) ?? ""
            groupChoice = draft.group ?? ""
        }
        .fileImporter(isPresented: $showKeyImporter, allowedContentTypes: [.data, .item]) { result in
            if case .success(let url) = result { draft.privateKeyPath = url.path }
        }
    }

    @ViewBuilder
    private func testResult(_ outcome: AppModel.TestOutcome) -> some View {
        switch outcome {
        case .success(let detail):
            Label {
                Text(detail)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            .font(.callout)
        case .failure(let detail):
            Label {
                Text(detail).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            }
            .font(.callout)
        }
    }

    /// The group to save: the one picked, or the one just typed. An empty name
    /// means no group rather than a group called nothing.
    private var chosenGroup: String? {
        let name = groupChoice == Self.newGroupTag
            ? newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
            : groupChoice
        return name.isEmpty ? nil : name
    }

    private var shareBinding: Binding<String> {
        Binding(get: { draft.shareName ?? "" }, set: { draft.shareName = $0 })
    }

    private var basePathBinding: Binding<String> {
        Binding(get: { draft.basePath ?? "" }, set: { draft.basePath = $0 })
    }

    private var startPathPrompt: String {
        switch draft.proto {
        case .smb, .webdav: return "/"
        default: return "~ or /home/user"
        }
    }

    /// Stored in KiB/s, typed in MB/s — nobody thinks about a speed limit in
    /// kibibytes. Empty means no limit.
    private var speedLimitBinding: Binding<String> {
        Binding(
            get: {
                guard draft.speedLimitKiBps > 0 else { return "" }
                let megabytes = Double(draft.speedLimitKiBps) / 1024
                return megabytes.formatted(.number.precision(.fractionLength(0...2)))
            },
            set: { typed in
                let cleaned = typed.replacingOccurrences(of: ",", with: ".")
                    .filter { $0.isNumber || $0 == "." }
                let megabytes = Double(cleaned) ?? 0
                draft.speedLimitKiBps = Int((megabytes * 1024).rounded())
            }
        )
    }

    private var parallelismHint: String {
        switch draft.proto {
        case .sftp, .smb:
            return "Several connections usually beat one on a server that's "
                + "quick per request but slow to answer. A large file is split "
                + "between them; a folder of small ones goes several at a time."
        case .webdav:
            return "Downloads split across connections, which HTTP handles well. "
                + "Uploads go whole-file, several at a time — WebDAV has no way "
                + "to write part of one. A reverse proxy in front of the server "
                + "is the usual reason to keep this low."
        case .ftp:
            return "Downloads split across connections, which is the fix for a "
                + "server that throttles each login separately — try raising "
                + "this if one is slow. Uploads go whole-file, several at a "
                + "time. Some servers limit how many logins you may hold; being "
                + "refused one simply means fewer."
        }
    }

    /// Test the draft as typed — including the password in the field, which may
    /// not be what's in the Keychain yet.
    private func test() async {
        isTesting = true
        testOutcome = nil
        testOutcome = await model.testConnection(draft, secret: needsSecret ? secret : nil)
        isTesting = false
    }

    private func save() {
        draft.group = chosenGroup
        model.store.upsert(draft)
        if needsSecret {
            model.store.setSecret(secret, for: draft)
        }
        dismiss()
    }
}
