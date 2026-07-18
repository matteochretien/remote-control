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

    private let isNew: Bool

    init(model: AppModel, draft: Connection) {
        self.model = model
        self._draft = State(initialValue: draft)
        self.isNew = !model.store.connections.contains { $0.id == draft.id }
    }

    private var availableAuth: [AuthKind] { AuthKind.available(for: draft.proto) }
    private var needsSecret: Bool { draft.authKind == .password || draft.authKind == .keyFile }
    private var secretLabel: String { draft.authKind == .keyFile ? "Key passphrase" : "Password" }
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
                        draft.port = newValue.defaultPort
                        portText = String(newValue.defaultPort)
                        if !AuthKind.available(for: newValue).contains(draft.authKind) {
                            draft.authKind = AuthKind.available(for: newValue).first ?? .password
                        }
                        testOutcome = nil
                    }
                }

                Section("Server") {
                    TextField("Host", text: $draft.host, prompt: Text("example.com or 192.168.1.10"))
                    TextField("Port", text: $portText, prompt: Text("\(draft.proto.defaultPort)"))
                        .onChange(of: portText) { _, newValue in
                            if let p = Int(newValue.filter(\.isNumber)) { draft.port = p }
                        }
                    if draft.proto.usesShare {
                        TextField("Share", text: shareBinding, prompt: Text("Leave empty to browse all shares"))
                        Text("With no share name, the root of the connection lists every share on the server.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TextField("Start path", text: $draft.remotePath,
                              prompt: Text(draft.proto == .smb ? "/" : "~ or /home/user"))
                }

                Section("Authentication") {
                    if draft.authKind != .anonymous || draft.proto == .ftp {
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

                    if needsSecret {
                        SecureField(secretLabel, text: $secret,
                                    prompt: Text(draft.authKind == .keyFile ? "Optional" : "Required"))
                    }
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

    private var shareBinding: Binding<String> {
        Binding(get: { draft.shareName ?? "" }, set: { draft.shareName = $0 })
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
        model.store.upsert(draft)
        if needsSecret {
            model.store.setSecret(secret, for: draft)
        }
        dismiss()
    }
}
