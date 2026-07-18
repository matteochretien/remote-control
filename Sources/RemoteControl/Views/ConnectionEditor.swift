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

    private let isNew: Bool

    init(model: AppModel, draft: Connection) {
        self.model = model
        self._draft = State(initialValue: draft)
        self.isNew = !model.store.connections.contains { $0.id == draft.id }
    }

    private var availableAuth: [AuthKind] { AuthKind.available(for: draft.proto) }
    private var needsSecret: Bool { draft.authKind == .password || draft.authKind == .keyFile }
    private var secretLabel: String { draft.authKind == .keyFile ? "Key passphrase" : "Password" }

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
                    }
                }

                Section("Server") {
                    TextField("Host", text: $draft.host, prompt: Text("example.com or 192.168.1.10"))
                    TextField("Port", text: $portText, prompt: Text("\(draft.proto.defaultPort)"))
                        .onChange(of: portText) { _, newValue in
                            if let p = Int(newValue.filter(\.isNumber)) { draft.port = p }
                        }
                    if draft.proto.usesShare {
                        TextField("Share", text: shareBinding, prompt: Text("shared-folder"))
                    }
                    TextField("Start path", text: $draft.remotePath, prompt: Text(draft.proto == .smb ? "/" : "~ or /home/user"))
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
                        SecureField(secretLabel, text: $secret, prompt: Text(draft.authKind == .keyFile ? "Optional" : "Required"))
                    }
                }

            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(draft.host.isEmpty)
            }
            .padding(20)
        }
        .frame(width: 520, height: 620)
        .onAppear {
            portText = String(draft.port)
            secret = model.store.secret(for: draft) ?? ""
        }
        .fileImporter(isPresented: $showKeyImporter, allowedContentTypes: [.data, .item]) { result in
            if case .success(let url) = result { draft.privateKeyPath = url.path }
        }
    }

    private var shareBinding: Binding<String> {
        Binding(get: { draft.shareName ?? "" }, set: { draft.shareName = $0 })
    }

    private func save() {
        model.store.upsert(draft)
        if needsSecret {
            model.store.setSecret(secret, for: draft)
        }
        dismiss()
    }
}
