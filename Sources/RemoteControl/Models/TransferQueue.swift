import Foundation
import Observation

/// Tracks in-flight and completed file transfers for display in the transfer panel.
@MainActor
@Observable
final class TransferQueue {
    enum Direction {
        case download, upload, copy

        var symbol: String {
            switch self {
            case .download: return "arrow.down"
            case .upload: return "arrow.up"
            case .copy: return "arrow.left.arrow.right"
            }
        }
    }

    enum State: Equatable { case running, completed, failed(String) }

    struct Item: Identifiable {
        let id = UUID()
        let name: String
        /// e.g. "This Mac → hetzner", shown under the file name.
        let route: String
        let direction: Direction
        var progress: Double = 0
        var state: State = .running
    }

    var items: [Item] = []

    var hasActivity: Bool { items.contains { $0.state == .running } }
    var activeCount: Int { items.filter { $0.state == .running }.count }

    func begin(name: String, route: String, direction: Direction) -> UUID {
        let item = Item(name: name, route: route, direction: direction)
        items.insert(item, at: 0)
        return item.id
    }

    func update(_ id: UUID, progress: Double) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].progress = progress
    }

    func finish(_ id: UUID, state: State) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].state = state
        if state == .completed { items[idx].progress = 1 }
    }

    func clearCompleted() {
        items.removeAll { $0.state != .running }
    }
}
