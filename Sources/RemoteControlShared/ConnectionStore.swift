import Foundation
import Observation

/// One line of the server list as it is arranged: a group heading, or a server
/// belonging to whichever heading is above it. `nil` heads the ungrouped ones.
public enum ConnectionRowItem: Identifiable, Hashable, Sendable {
    case heading(String?)
    case server(Connection)

    public var id: String {
        switch self {
        case .heading(let group): return "heading:\(group ?? "")"
        case .server(let connection): return "server:\(connection.id)"
        }
    }
}

/// Observable, persistent list of saved connections.
///
/// Non-secret metadata is stored as JSON in Application Support; passwords and key
/// passphrases live in the Keychain (see `KeychainStore`).
@MainActor
@Observable
public final class ConnectionStore {
    public private(set) var connections: [Connection] = []

    public init() {
        connections = Self.load()
    }

    // MARK: - Mutations

    /// Insert a new connection, or replace the existing one with the same id.
    public func upsert(_ connection: Connection) {
        if let idx = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[idx] = connection
        } else {
            connections.append(connection)
        }
        save()
    }

    public func delete(_ connection: Connection) {
        connections.removeAll { $0.id == connection.id }
        KeychainStore.remove(account: connection.keychainAccount)
        save()
    }

    public func delete(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) {
            KeychainStore.remove(account: connections[index].keychainAccount)
            connections.remove(at: index)
        }
        save()
    }

    // MARK: - Arrangement

    /// The sidebar as one flat list: each group's heading followed by its
    /// servers, and a heading for the ones in no group at all.
    ///
    /// Headings are rows like any other, which is what lets a server be dragged
    /// under a different one to change its group — and a whole group be picked
    /// up by its heading — using nothing but the list's own reordering.
    public var arrangement: [ConnectionRowItem] {
        var rows: [ConnectionRowItem] = []
        for group in groups {
            rows.append(.heading(group))
            rows += connections(in: group).map(ConnectionRowItem.server)
        }
        // Always present, even when empty: it's the place to drag a server to
        // take it out of a group.
        rows.append(.heading(nil))
        rows += connections(in: nil).map(ConnectionRowItem.server)
        return rows
    }

    /// Apply a rearranged sidebar: every server takes the group of the nearest
    /// heading above it.
    public func apply(_ rows: [ConnectionRowItem]) {
        let rebuilt = Self.regrouping(rows)
        // A bug in the arrangement must never cost someone a saved server.
        guard Set(rebuilt.map(\.id)) == Set(connections.map(\.id)) else { return }
        guard rebuilt != connections else { return }
        connections = rebuilt
        save()
    }

    /// Read the groups back out of a flat arrangement.
    public nonisolated static func regrouping(_ rows: [ConnectionRowItem]) -> [Connection] {
        var group: String?
        return rows.compactMap { row in
            switch row {
            case .heading(let name):
                group = name
                return nil
            case .server(var connection):
                connection.group = group
                return connection
            }
        }
    }

    /// Move rows within the arrangement, the way the list reports a drag.
    ///
    /// A heading takes its servers with it, wherever they are in the list, so
    /// dragging a group by its title moves the group rather than stranding it.
    public nonisolated static func rearranging(
        _ rows: [ConnectionRowItem], from offsets: IndexSet, to destination: Int
    ) -> [ConnectionRowItem] {
        var lifting = Set(offsets)
        for offset in offsets {
            guard case .heading(let group) = rows[offset] else { continue }
            for (index, row) in rows.enumerated() {
                if case .server(let connection) = row, connection.group == group {
                    lifting.insert(index)
                }
            }
        }

        let ordered = lifting.sorted()
        guard !ordered.isEmpty else { return rows }
        let lifted = ordered.map { rows[$0] }
        var rest = rows.enumerated().filter { !lifting.contains($0.offset) }.map(\.element)

        // `destination` counts positions in the list as it stands, so what's
        // lifted from above it shifts the landing point down. And nothing can
        // land above the first heading: a row there would belong to no group at
        // all, which isn't a place the sidebar has.
        let liftedAbove = ordered.filter { $0 < destination }.count
        var insertAt = min(max(destination - liftedAbove, 0), rest.count)
        if case .heading = rest.first, case .server = lifted.first {
            insertAt = max(insertAt, 1)
        }
        rest.insert(contentsOf: lifted, at: insertAt)
        return rest
    }

    // MARK: - Groups and order

    /// Group names, in the order their first member appears.
    ///
    /// There's no separate list of groups: a group exists exactly as long as
    /// something is in it. Reordering the servers reorders the groups with
    /// them, and emptying one makes it go away instead of leaving a heading
    /// with nothing under it.
    public var groups: [String] {
        var seen = Set<String>()
        return connections.compactMap(\.group).filter { seen.insert($0).inserted }
    }

    /// The servers in one group — nil for the ones in no group at all.
    public func connections(in group: String?) -> [Connection] {
        connections.filter { $0.group == group }
    }

    /// Put a server in a group — nil for none — at the end of it.
    public func setGroup(_ group: String?, for connection: Connection) {
        guard var moved = connections.first(where: { $0.id == connection.id }),
              moved.group != group else { return }
        moved.group = group
        connections.removeAll { $0.id == connection.id }
        if let last = connections.lastIndex(where: { $0.group == group }) {
            connections.insert(moved, at: last + 1)
        } else {
            connections.append(moved)
        }
        save()
    }

    /// Rename a group, taking its members with it.
    public func renameGroup(_ group: String, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != group else { return }
        for index in connections.indices where connections[index].group == group {
            connections[index].group = name
        }
        save()
    }

    /// Dissolve a group; its members keep their order and become ungrouped.
    public func dissolveGroup(_ group: String) {
        for index in connections.indices where connections[index].group == group {
            connections[index].group = nil
        }
        save()
    }

    // MARK: - Secrets convenience

    public func secret(for connection: Connection) -> String? {
        KeychainStore.get(account: connection.keychainAccount)
    }

    public func setSecret(_ secret: String, for connection: Connection) {
        KeychainStore.set(secret, account: connection.keychainAccount)
    }

    // MARK: - Persistence

    private static var storeURL: URL {
        let fm = FileManager.default
        let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("RemoteControl", isDirectory: true)
            .appendingPathComponent("connections.json")
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        return url
    }

    private static func load() -> [Connection] {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([Connection].self, from: data)
        else { return [] }
        return decoded
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(connections) else { return }
        try? data.write(to: Self.storeURL, options: .atomic)
    }
}
