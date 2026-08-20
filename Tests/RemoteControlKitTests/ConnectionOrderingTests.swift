import Testing
import Foundation
@testable import RemoteControlKit

/// Rearranging the server list by dragging.
///
/// Group headings are rows in the same list as the servers, so a drag both
/// reorders and regroups: a server takes the group of the heading above where
/// it lands. The store itself reads and writes Application Support, so what's
/// exercised here is that arrangement on its own.
@Suite struct ConnectionOrderingTests {
    /// work: a, b · home: x · ungrouped: y
    ///
    ///     0  ▸ work        3  ▸ home       5  ▸ (none)
    ///     1    a           4    x          6    y
    ///     2    b
    private func arrangement() -> [ConnectionRowItem] {
        func server(_ name: String, _ group: String?) -> ConnectionRowItem {
            .server(Connection(name: name, host: name, group: group))
        }
        return [
            .heading("work"), server("a", "work"), server("b", "work"),
            .heading("home"), server("x", "home"),
            .heading(nil), server("y", nil),
        ]
    }

    private func names(_ rows: [ConnectionRowItem], in group: String?) -> [String] {
        ConnectionStore.regrouping(rows).filter { $0.group == group }.map(\.name)
    }

    @Test func aServerDroppedUnderAnotherHeadingJoinsThatGroup() {
        let moved = ConnectionStore.rearranging(
            arrangement(), from: IndexSet(integer: 1), to: 5
        )
        #expect(names(moved, in: "work") == ["b"])
        #expect(names(moved, in: "home") == ["x", "a"])
    }

    @Test func aServerDroppedUnderTheUngroupedHeadingLeavesItsGroup() {
        let moved = ConnectionStore.rearranging(
            arrangement(), from: IndexSet(integer: 4), to: 7
        )
        #expect(names(moved, in: "home") == [])
        #expect(names(moved, in: nil) == ["y", "x"])
    }

    @Test func anUngroupedServerCanBeDroppedIntoAGroup() {
        let moved = ConnectionStore.rearranging(
            arrangement(), from: IndexSet(integer: 6), to: 1
        )
        #expect(names(moved, in: "work") == ["y", "a", "b"])
        #expect(names(moved, in: nil) == [])
    }

    @Test func reorderingInsideAGroupKeepsTheGroup() {
        let moved = ConnectionStore.rearranging(
            arrangement(), from: IndexSet(integer: 2), to: 1
        )
        #expect(names(moved, in: "work") == ["b", "a"])
        #expect(names(moved, in: "home") == ["x"])
    }

    @Test func draggingAHeadingTakesItsServersAlong() {
        let moved = ConnectionStore.rearranging(
            arrangement(), from: IndexSet(integer: 3), to: 0
        )
        // home now leads, still holding its member, and work follows intact.
        #expect(names(moved, in: "home") == ["x"])
        #expect(names(moved, in: "work") == ["a", "b"])
        guard case .heading("home") = moved[0] else {
            Issue.record("the dragged heading should now lead the list")
            return
        }
    }

    @Test func nothingCanBeDroppedAboveTheFirstHeading() {
        // A row there would belong to no heading at all, which isn't a place
        // the sidebar has — so it lands just inside the first group instead.
        let moved = ConnectionStore.rearranging(
            arrangement(), from: IndexSet(integer: 6), to: 0
        )
        #expect(names(moved, in: "work") == ["y", "a", "b"])
    }

    @Test func rearrangingNeverLosesAServer() {
        let rows = arrangement()
        let before = Set(ConnectionStore.regrouping(rows).map(\.id))
        for from in 0..<rows.count {
            for to in 0...rows.count {
                let moved = ConnectionStore.rearranging(rows, from: IndexSet(integer: from), to: to)
                #expect(Set(ConnectionStore.regrouping(moved).map(\.id)) == before)
            }
        }
    }
}
