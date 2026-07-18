import Foundation

/// A byte buffer for short-lived secrets that is explicitly zeroed when cleared
/// or deallocated.
///
/// Swift's `String` and `Array` are the wrong containers for a password: the
/// runtime is free to copy them when they're passed around or when storage
/// grows, and freed memory keeps whatever was in it. So this owns a single
/// manually allocated buffer, never reallocates it, and wipes it with
/// `memset_s` — which, unlike `memset`, the optimiser is not permitted to elide
/// as a dead store.
///
/// This is a mitigation, not a guarantee. The password necessarily exists as a
/// `String` first, inside the SwiftUI text field that collected it, and those
/// copies are out of our control.
public final class SecureBytes: @unchecked Sendable {
    private let buffer: UnsafeMutableRawBufferPointer
    private var wiped = false

    public init(_ string: String) {
        var scratch = Array(string.utf8)
        // Copy through a local so the closure doesn't capture a half-built self.
        let allocated = UnsafeMutableRawBufferPointer.allocate(
            byteCount: max(scratch.count, 1), alignment: 1
        )
        scratch.withUnsafeBytes { source in
            if let base = source.baseAddress, !source.isEmpty {
                allocated.baseAddress?.copyMemory(from: base, byteCount: source.count)
            }
        }
        self.buffer = allocated
        self.count = scratch.count
        // Wipe the temporary we built the buffer from.
        scratch.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
    }

    public private(set) var count: Int

    public var isEmpty: Bool { count == 0 || wiped }

    /// Access the raw bytes. Don't let them escape the closure.
    public func withBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        guard !wiped, let base = buffer.baseAddress else {
            return try body(UnsafeRawBufferPointer(start: nil, count: 0))
        }
        return try body(UnsafeRawBufferPointer(start: base, count: count))
    }

    /// Overwrite the secret with zeroes. Safe to call more than once.
    public func wipe() {
        guard !wiped, let base = buffer.baseAddress, buffer.count > 0 else { return }
        _ = memset_s(base, buffer.count, 0, buffer.count)
        wiped = true
        count = 0
    }

    deinit {
        wipe()
        buffer.deallocate()
    }
}
