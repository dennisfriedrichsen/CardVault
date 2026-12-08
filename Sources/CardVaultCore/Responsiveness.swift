import Foundation
import Synchronization

/// The file operations in flight, by path, and since when.
///
/// A share whose server has gone away does not fail the way an unplugged drive
/// does: with macOS's default `hard` NFS mount a read, write or `stat` blocks in
/// the kernel until the server returns. Nothing can interrupt that call, but it
/// can be seen: an operation that began long ago and has not ended is the only
/// sign a stalled share gives. Each blocking call is recorded on its own — one
/// chunk, one open, one flush — rather than a whole file, so a slow share that
/// is still moving never looks stalled, and a destination that is merely
/// waiting its turn behind a stalled one has nothing outstanding of its own.
public final class FileActivity: Sendable {
    private struct Operation: Sendable {
        let path: String
        let began: Date
    }

    private let operations = Mutex<[UUID: Operation]>([:])
    private let clock: @Sendable () -> Date

    public init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    public func begin(_ url: URL) -> UUID {
        let token = UUID()
        let operation = Operation(path: url.standardizedFileURL.path, began: clock())
        operations.withLock { $0[token] = operation }
        return token
    }

    public func end(_ token: UUID) {
        _ = operations.withLock { $0.removeValue(forKey: token) }
    }

    public func during<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let token = begin(url)
        defer { end(token) }
        return try body()
    }

    /// How long the oldest operation still in flight under `root` has been
    /// waiting, or nil when nothing under it is in flight.
    public func longestWait(under root: URL) -> TimeInterval? {
        let base = root.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let oldest = operations.withLock { operations in
            operations.values.lazy
                .filter { $0.path == base || $0.path.hasPrefix(prefix) }
                .map(\.began).min()
        }
        return oldest.map { max(0, clock().timeIntervalSince($0)) }
    }
}

/// A network destination stopped, or started again, answering CardVault's file
/// operations. Reported per destination, so a stalled backup never relabels a
/// primary that is still working.
public struct DestinationResponsiveness: Sendable, Equatable {
    public let destinationID: UUID
    public let label: String
    /// The share's own name, which is what a person recognises.
    public let volumeName: String
    public let isResponding: Bool

    public init(destinationID: UUID, label: String, volumeName: String, isResponding: Bool) {
        self.destinationID = destinationID
        self.label = label
        self.volumeName = volumeName
        self.isResponding = isResponding
    }
}
