import Foundation
import Testing
@testable import CardVaultCore

/// A share whose server has stopped answering blocks URL resource and `statfs`
/// reads in the kernel. These stand in for one with reads that wait on a gate,
/// and check that the waiting stays where it belongs (#132).
@Suite("Mount reads never hold the main actor or the task pool")
struct MountIOTests {
    @Test("Stalled identity lookups leave the main actor and the cooperative pool free", .timeLimit(.minutes(1)))
    func stalledLookupsDoNotBlock() async throws {
        let gate = Gate()
        let resolver = VolumeIdentityResolver(provider: nil, factsProvider: { url in
            gate.wait()
            return URLResourceVolumeFacts(volumeUUID: nil, volumeName: url.lastPathComponent, fileSystem: "nfs",
                                          isLocal: false, isRemovable: false)
        }, mountProvider: { _ in nil }, mountPointProvider: { _ in nil })

        // More stalled lookups than the cooperative pool has threads: if they ran
        // there, nothing below could get a thread until the share came back.
        let count = ProcessInfo.processInfo.activeProcessorCount + 4
        let lookups = (0..<count).map { index in
            Task { await resolver.resolvedIdentity(for: URL(filePath: "/Volumes/share-\(index)"), defaultName: "share") }
        }
        try await gate.waitForArrivals(count)

        #expect(await MainActor.run { true })
        #expect(await Task.detached { 6 * 7 }.value == 42)

        gate.open()
        let names = await withTaskGroup(of: String.self) { group in
            for lookup in lookups { group.addTask { await lookup.value.displayName } }
            return await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(names.count == count)
    }

    @Test("Preflight against a stalled destination leaves the main actor free", .timeLimit(.minutes(1)))
    func stalledPreflightDoesNotBlock() async throws {
        let gate = Gate()
        let service = TransferPreflightService(safetyMarginBytes: 0, capacityProvider: { _ in
            gate.wait()
            return 1_000_000
        }, readabilityProvider: { _ in true }, caseSensitivityProvider: { _ in false })
        let plan = try #require(TransferPlan.assemble(
            name: "Shoot", mode: .preserveCard, sourceURL: URL(filePath: "/Volumes/CARD"),
            sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true),
            files: [SourceFile(relativePath: "DCIM/A.JPG", byteCount: 10, mediaKind: .jpeg)],
            destinations: [DestinationSelection(label: "Primary", url: URL(filePath: "/Volumes/share"),
                                                volume: VolumeIdentity(displayName: "share", isLocal: false))]))

        let result = Task { await service.validated(plan) }
        try await gate.waitForArrivals(1)
        #expect(await MainActor.run { true })
        gate.open()
        #expect(await result.value.canProceed)
    }

    @Test("No plan, and so no preflight, while any identity is still being looked up")
    func noPlanWithPendingIdentity() {
        let source = VolumeIdentity(displayName: "CARD", isRemovable: true)
        let archive = VolumeIdentity(volumeUUID: UUID(), displayName: "Archive")
        let files = [SourceFile(relativePath: "DCIM/A.JPG", byteCount: 10, mediaKind: .jpeg)]
        let card = URL(filePath: "/Volumes/CARD")
        func plan(source: VolumeIdentity?, primary: VolumeIdentity?, backup: VolumeIdentity?) -> TransferPlan? {
            TransferPlan.assemble(name: "Shoot", mode: .preserveCard, sourceURL: card, sourceVolume: source,
                                  files: files,
                                  destinations: [DestinationSelection(label: "Primary", url: URL(filePath: "/Volumes/Archive"),
                                                                      volume: primary),
                                                 DestinationSelection(label: "Backup", url: URL(filePath: "/Volumes/Backup"),
                                                                      volume: backup)])
        }
        #expect(plan(source: nil, primary: archive, backup: archive) == nil)
        #expect(plan(source: source, primary: nil, backup: archive) == nil)
        #expect(plan(source: source, primary: archive, backup: nil) == nil)

        let ready = plan(source: source, primary: archive, backup: archive)
        #expect(ready?.sourceVolume == source)
        #expect(ready?.destinations.map(\.volume) == [archive, archive])
        #expect(ready?.destinations.map(\.label) == ["Primary", "Backup"])
    }
}

/// Holds every caller of `wait()` until `open()`, counting arrivals so a test
/// knows the reads really are parked before it checks anything.
private final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var arrivals = 0

    func wait() {
        condition.lock()
        arrivals += 1
        condition.broadcast()
        while !isOpen { condition.wait() }
        condition.unlock()
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    /// Polls rather than blocking, so the test task never parks a pool thread itself.
    func waitForArrivals(_ count: Int) async throws {
        while arrived() < count { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func arrived() -> Int {
        condition.lock()
        defer { condition.unlock() }
        return arrivals
    }
}
