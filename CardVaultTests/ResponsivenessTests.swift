import Foundation
import Synchronization
import Testing
@testable import CardVaultCore

/// A share whose server has gone away holds a call in the kernel rather than
/// failing it. The stall here is an `.interpose` that does not return until the
/// test opens its gate, which holds the operation exactly as a hard mount would
/// (#133).
@Suite("A network destination that stops answering is reported, and nothing else")
struct ResponsivenessTests {
    @Test("A stalled network backup is reported as not responding, alone, and the transfer finishes once it answers",
          .timeLimit(.minutes(1)))
    func stalledBackupIsReported() async throws {
        try await withStallFixture(stalling: "nas-share") { fixture in
            let task = Task { try await fixture.coordinator.execute(plan: fixture.plan,
                                                                    responsiveness: { await fixture.events.add($0) }) }
            try await fixture.events.wait { $0.contains { !$0.isResponding } }
            #expect(await fixture.events.all.map(\.label) == ["Backup"])
            #expect(await fixture.events.all.first?.volumeName == "nas-share")

            // The file in flight when the share stopped is recorded as in progress,
            // so recovery would retry it and never take it as copied.
            let record = try await ManifestStore().load(from: fixture.manifestURL(0))
            #expect(record.files[0].destinations[fixture.backupID]?.copyState == .copying)

            await fixture.gate.open()
            let outcome = try await task.value
            #expect(outcome.state == .verified)
            try await fixture.events.wait { $0.last?.isResponding == true }
            #expect(await fixture.events.all.map(\.isResponding) == [false, true])
        }
    }

    @Test("Stop during a stall takes effect once the share answers, and leaves an accurate record",
          .timeLimit(.minutes(1)))
    func stopDuringStall() async throws {
        try await withStallFixture(stalling: "nas-share") { fixture in
            let task = Task { try await fixture.coordinator.execute(plan: fixture.plan,
                                                                    responsiveness: { await fixture.events.add($0) }) }
            try await fixture.events.wait { $0.contains { !$0.isResponding } }
            task.cancel()
            await fixture.gate.open()
            await #expect(throws: CancellationError.self) { try await task.value }

            for index in 0..<2 {
                let record = try await ManifestStore().load(from: fixture.manifestURL(index))
                #expect(record.state == .cancelled)
                let stalled = try #require(record.files[0].destinations[fixture.backupID])
                #expect(stalled.copyState != .copied)
                #expect(stalled.verification != .verified)
            }
            // Nothing half-written is left at either destination for the file in flight.
            let path = fixture.plan.files[0].relativePath
            for index in 0..<2 {
                let copy = TransferLayout.originalsRoot(inStaging: fixture.stagingRoot(index)).appending(path: path)
                #expect(!FileManager.default.fileExists(atPath: copy.path))
            }
        }
    }

    @Test("A local destination is never reported, however long a call takes", .timeLimit(.minutes(1)))
    func localDestinationIsNotWatched() async throws {
        try await withStallFixture(stalling: "local-drive") { fixture in
            let task = Task { try await fixture.coordinator.execute(plan: fixture.plan,
                                                                    responsiveness: { await fixture.events.add($0) }) }
            try await fixture.gate.waitForArrival()
            // Many thresholds and check intervals pass while the call is held.
            try await Task.sleep(for: .milliseconds(300))
            #expect(await fixture.events.all.isEmpty)
            await fixture.gate.open()
            #expect(try await task.value.state == .verified)
        }
    }

    @Test("Only operations still in flight under a root count, and only from when they began")
    func longestWait() {
        let clock = ManualClock()
        let activity = FileActivity(clock: { clock.now })
        let share = URL(filePath: "/Volumes/share", directoryHint: .isDirectory)
        let neighbour = URL(filePath: "/Volumes/share2", directoryHint: .isDirectory)

        #expect(activity.longestWait(under: share) == nil)
        let first = activity.begin(share.appending(path: "Shoot/Originals/A.CR3"))
        clock.advance(10)
        let second = activity.begin(share.appending(path: "Shoot/.cardvault/transfer-manifest.json"))
        clock.advance(6)
        #expect(activity.longestWait(under: share) == 16)
        #expect(activity.longestWait(under: neighbour) == nil)

        activity.end(first)
        #expect(activity.longestWait(under: share) == 6)
        activity.end(second)
        #expect(activity.longestWait(under: share) == nil)
    }
}

// MARK: - Fixture

private final class ManualClock: Sendable {
    private let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { date.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
}

private actor Gate {
    private var isOpen = false
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func waitForArrival() async throws {
        while arrivals == 0 { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private actor EventLog {
    private(set) var all: [DestinationResponsiveness] = []
    func add(_ event: DestinationResponsiveness) { all.append(event) }

    func wait(_ condition: @Sendable ([DestinationResponsiveness]) -> Bool) async throws {
        while !condition(all) { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private struct StallFixture {
    let plan: TransferPlan
    let coordinator: TransferCoordinator
    let gate: Gate
    let events: EventLog
    let roots: [URL]

    var backupID: UUID { plan.destinations[1].id }
    func stagingRoot(_ index: Int) -> URL { TransferLayout(plan: plan).stagingRoot(in: roots[index]) }
    func manifestURL(_ index: Int) -> URL { TransferLayout.manifestURL(inStaging: stagingRoot(index)) }
}

/// A local primary on "local-drive" and a network backup on "nas-share". The
/// first write to the folder named by `stalling` is held until the gate opens.
private func withStallFixture(stalling: String, _ body: (StallFixture) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultResponsiveness-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let card = root.appending(path: "CARD/DCIM")
    try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
    for name in ["first.CR3", "second.CR3", "third.JPG"] {
        try Data("contents of \(name)".utf8).write(to: card.appending(path: name))
    }
    let roots = [root.appending(path: "local-drive"), root.appending(path: "nas-share")]
    for url in roots { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    let destinations = [
        DestinationPlan(label: "Primary", rootPath: roots[0].path,
                        volume: VolumeIdentity(volumeUUID: UUID(), displayName: "local-drive", fileSystem: "apfs")),
        DestinationPlan(label: "Backup", rootPath: roots[1].path,
                        volume: VolumeIdentity(displayName: "nas-share", fileSystem: "nfs", isLocal: false,
                                               networkOrigin: NetworkVolumeOrigin(host: "nas.local",
                                                                                  exportPath: "/mnt/tank/share",
                                                                                  fileSystemType: "nfs"))),
    ]
    let source = root.appending(path: "CARD")
    let plan = TransferPlan(name: "Stall Test", mode: .preserveCard, sourceRootPath: source.path,
                            sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true),
                            files: try SourceScanner().scan(root: source, mode: .preserveCard).files,
                            destinations: destinations)
    let gate = Gate()
    let injector = FaultInjector(rules: [.init(.write, pathContains: "/\(stalling)/",
                                               effect: .interpose { await gate.wait() })])
    let tuning = TransferTuning(stallThreshold: 0.05, stallCheckInterval: 0.01)
    let coordinator = TransferCoordinator(fileSystem: LocalFileSystem(injector: injector), tuning: tuning)
    try await body(StallFixture(plan: plan, coordinator: coordinator, gate: gate, events: EventLog(), roots: roots))
}
