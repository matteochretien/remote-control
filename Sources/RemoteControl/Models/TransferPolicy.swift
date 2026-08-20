import Foundation
import Observation
import RemoteControlKit

/// A ceiling applied to every server at once, on top of whatever each
/// connection is configured for.
///
/// The per-connection settings say how a server is *normally* treated; this is
/// the knob for right now — you're on a hotspot, or you want the machine's
/// attention on something else while a hundred gigabytes crawl across in the
/// background. Both take effect immediately, including on transfers already
/// running, because the limiter each connection consults is the same object
/// throughout the session.
struct TransferPolicy: Equatable, Codable, Sendable {
    /// Total throughput allowed per server, in KiB/s. 0 leaves it to the
    /// connection's own setting.
    var speedLimitKiBps: Int = 0
    /// Connections allowed per server. 0 leaves it to the connection's own
    /// setting.
    var maxConnections: Int = 0

    static let unrestricted = TransferPolicy()

    var isRestricted: Bool { speedLimitKiBps > 0 || maxConnections > 0 }

    /// The tighter of this policy and a connection's own limit. Zero means
    /// "no opinion" on either side, so it never wins.
    func speedLimitKiBps(with connectionLimit: Int) -> Int {
        let limits = [speedLimitKiBps, connectionLimit].filter { $0 > 0 }
        return limits.min() ?? 0
    }

    func connections(with connectionLimit: Int) -> Int {
        maxConnections > 0 ? min(maxConnections, connectionLimit) : connectionLimit
    }

    /// A short description for the toolbar, e.g. "5 MB/s · 2 connections".
    var summary: String {
        guard isRestricted else { return "Full speed" }
        var parts: [String] = []
        if speedLimitKiBps > 0 {
            parts.append(Self.speedLabel(speedLimitKiBps))
        }
        if maxConnections > 0 {
            parts.append("\(maxConnections) connection\(maxConnections == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Presets

    /// Speed choices offered in the transfers popover, in KiB/s.
    static let speedChoices: [Int] = [0, 512, 1024, 2 * 1024, 5 * 1024, 10 * 1024, 25 * 1024, 50 * 1024]

    static func speedLabel(_ kiBps: Int) -> String {
        guard kiBps > 0 else { return "Unlimited" }
        return "\((Int64(kiBps) * 1024).formatted(.byteCount(style: .file)))/s"
    }

    /// Connection choices offered alongside the speed.
    static let connectionChoices: [Int] = [0, 1, 2, 4, 8]

    static func connectionLabel(_ count: Int) -> String {
        switch count {
        case 0: return "Per connection"
        case 1: return "1 (one at a time)"
        default: return "\(count)"
        }
    }
}

/// Remembers the policy between launches.
@MainActor
@Observable
final class TransferPolicyStore {
    private static let key = "transferPolicy"

    var policy: TransferPolicy {
        didSet { save() }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let stored = try? JSONDecoder().decode(TransferPolicy.self, from: data) {
            policy = stored
        } else {
            policy = .unrestricted
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(policy) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}
