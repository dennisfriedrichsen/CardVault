import Foundation
import Synchronization
import Testing
@testable import CardVaultCore

/// A network copy's read-back proves something about the server only if it
/// reaches the server. `F_NOCACHE` on the write is meant to see to that, but
/// nothing reports whether the hint took, so every network read-back measures
/// residency first, evicts what it finds, and records which of those happened.
///
/// Residency depends on the mount, the server and memory pressure, none of
/// which a temp directory reproduces, so these tests script it through
/// `PageCache` and pose the destination as a network volume. What the real
/// mounts do is measured by `NetworkVerificationCacheProbe`.
@Suite("Network read-back reaches the server, or says it did not")
struct NetworkReadBackTests {

    // MARK: - What each read-back records

    @Test("A copy with nothing in memory is recorded as read from the server")
    func nothingResident() async throws {
        let cache = ScriptedPageCache { _, _ in 0 }
        try await withReadBackFixture(destinations: [.network]) { fixture in
            let outcome = try await fixture.coordinator(cache).execute(plan: fixture.plan)

            #expect(outcome.state == .verified)
            #expect(!outcome.hasReadBackFromMemory)
            for name in fixture.fileNames {
                let result = try await fixture.result(name, destination: 0, outcome: outcome)
                #expect(result.verification == .verified)
                #expect(result.networkReadBack == .server)
            }
            // Nothing was there to drop.
            #expect(cache.invalidations.isEmpty)
            #expect(try await fixture.manifest(destination: 0, outcome: outcome).warnings.isEmpty)
        }
    }

    @Test("Cached pages are dropped and the read-back confirmed to reach the server")
    func evictedBeforeReading() async throws {
        // Resident until asked to let go, which is what MS_INVALIDATE did on
        // both NFS and SMB when the write hint was withheld.
        let cache = ScriptedPageCache { url, invalidations in invalidations.contains(url.path) ? 0 : 1 }
        try await withReadBackFixture(destinations: [.network]) { fixture in
            let outcome = try await fixture.coordinator(cache).execute(plan: fixture.plan)

            #expect(outcome.state == .verified)
            #expect(!outcome.hasReadBackFromMemory)
            for name in fixture.fileNames {
                let result = try await fixture.result(name, destination: 0, outcome: outcome)
                #expect(result.networkReadBack == .serverAfterEviction)
            }
            // Once per file: eviction is the remedy for a failed hint, not a
            // second read of every copy.
            #expect(cache.invalidations.count == fixture.fileNames.count)
            #expect(try await fixture.manifest(destination: 0, outcome: outcome).warnings.isEmpty)
        }
    }

    @Test("A copy still in memory after eviction is verified, finalised, and qualified",
          arguments: [true, false])
    func stillResident(overlap: Bool) async throws {
        let cache = ScriptedPageCache { _, _ in 0.5 }
        try await withReadBackFixture(destinations: [.network]) { fixture in
            let outcome = try await fixture.coordinator(cache, overlap: overlap).execute(plan: fixture.plan)

            // The digest matched what the client returned. That is not nothing,
            // and it is not a failure; it is a narrower claim.
            #expect(outcome.state == .verified)
            #expect(outcome.destinations[0].isVerified)
            #expect(outcome.destinations[0].finalURL != nil)
            #expect(outcome.destinations[0].readBackFromMemoryFiles == fixture.fileNames.count)
            #expect(outcome.hasReadBackFromMemory)
            for name in fixture.fileNames {
                let result = try await fixture.result(name, destination: 0, outcome: outcome)
                #expect(result.verification == .verified)
                #expect(result.networkReadBack == .clientMemory)
            }
            let notes = try await fixture.manifest(destination: 0, outcome: outcome)
                .warnings.filter { $0.contains("read back from this Mac's memory") }
            #expect(notes.count == 1)
            #expect(notes.first?.hasPrefix("Primary: \(fixture.fileNames.count) copies") == true)
        }
    }

    @Test("A residency that cannot be measured is recorded as unmeasured and claims nothing")
    func unmeasurable() async throws {
        let cache = ScriptedPageCache { _, _ in throw POSIXError(.EACCES) }
        try await withReadBackFixture(destinations: [.network]) { fixture in
            let outcome = try await fixture.coordinator(cache).execute(plan: fixture.plan)

            #expect(outcome.state == .verified)
            #expect(!outcome.hasReadBackFromMemory)
            let result = try await fixture.result(fixture.fileNames[0], destination: 0, outcome: outcome)
            #expect(result.networkReadBack == .unmeasured)
            #expect(cache.invalidations.isEmpty)
        }
    }

    // MARK: - Scope

    @Test("A local destination is never measured")
    func localIsLeftAlone() async throws {
        let cache = ScriptedPageCache { _, _ in 1 }
        try await withReadBackFixture(destinations: [.local]) { fixture in
            let outcome = try await fixture.coordinator(cache).execute(plan: fixture.plan)

            #expect(outcome.state == .verified)
            #expect(cache.measurements == 0)
            let result = try await fixture.result(fixture.fileNames[0], destination: 0, outcome: outcome)
            #expect(result.networkReadBack == nil)
        }
    }

    @Test("A memory-served backup is reported against the backup alone")
    func perDestination() async throws {
        let cache = ScriptedPageCache { _, _ in 1 }
        try await withReadBackFixture(destinations: [.local, .network]) { fixture in
            let outcome = try await fixture.coordinator(cache).execute(plan: fixture.plan)

            #expect(outcome.state == .verified)
            #expect(outcome.destinations[0].readBackFromMemoryFiles == 0)
            #expect(outcome.destinations[1].readBackFromMemoryFiles == fixture.fileNames.count)
            let primary = try await fixture.result(fixture.fileNames[0], destination: 0, outcome: outcome)
            #expect(primary.networkReadBack == nil)
            let notes = try await fixture.manifest(destination: 0, outcome: outcome)
                .warnings.filter { $0.contains("read back from this Mac's memory") }
            #expect(notes.count == 1)
            #expect(notes.first?.hasPrefix("Backup:") == true)
        }
    }

    // MARK: - Faults

    @Test("A read-back cut off by a disconnection records no read-back source")
    func disconnectedReadBack() async throws {
        let cache = ScriptedPageCache { _, _ in 0 }
        try await withReadBackFixture(destinations: [.network]) { fixture in
            // Only the destination copy's read: the source path has no Originals.
            let injector = FaultInjector(rules: [
                .init(.read, pathContains: "Originals/DCIM/first.CR3", effect: .fail(.disconnected))
            ])
            let outcome = try await fixture.coordinator(cache, injector: injector).execute(plan: fixture.plan)

            #expect(outcome.state == .failed)
            let result = try await fixture.result("first.CR3", destination: 0, outcome: outcome)
            #expect(result.verification == .failed)
            // There is no digest for it to describe.
            #expect(result.networkReadBack == nil)
        }
    }

    // MARK: - Record

    @Test("Manifests written before read-backs were measured still load")
    func olderManifestsLoad() throws {
        let legacy = Data(#"{"copyState":"copied","verification":"verified","destinationChecksum":"ab"}"#.utf8)
        let decoded = try JSONDecoder().decode(DestinationFileResult.self, from: legacy)
        #expect(decoded.verification == .verified)
        #expect(decoded.networkReadBack == nil)

        // And a local result does not grow the key at all.
        let encoded = try JSONEncoder().encode(DestinationFileResult(copyState: .copied, verification: .verified))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("networkReadBack"))

        let network = DestinationFileResult(copyState: .copied, verification: .verified,
                                            networkReadBack: .clientMemory)
        let roundTrip = try JSONDecoder().decode(DestinationFileResult.self,
                                                 from: JSONEncoder().encode(network))
        #expect(roundTrip.networkReadBack == .clientMemory)
    }

    @Test("The system page cache measures an empty file as holding nothing")
    func systemCacheEmptyFile() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "cardvault-empty-\(UUID().uuidString)")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        #expect(try PageCache.system.residentFraction(url, handle.fileDescriptor) == 0)
        #expect(throws: (any Error).self) { try PageCache.system.residentFraction(url, -1) }
    }

    @Test("The system page cache sees a cached local write, and a plain read-back still digests it")
    func systemCacheSeesResidentPages() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "cardvault-cached-\(UUID().uuidString)")
        let payload = Data(repeating: 0x5A, count: 1 << 20)
        // An ordinary write, without the hint: its pages stay in the buffer cache.
        try payload.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        #expect(try PageCache.system.residentFraction(url, handle.fileDescriptor) > 0)

        // Whatever eviction achieves on a local disk, the digest is the file's.
        let result = try await LocalFileSystem().networkReadBackChecksum(of: url, expectedSize: Int64(payload.count))
        #expect(result.checksum == (try await LocalFileSystem().checksum(url)))
        #expect(result.readBack != .unmeasured)
    }
}

// MARK: - Fixture

/// Residency as a function of the file and of which files have been evicted, so
/// a test states the mount's behaviour rather than a sequence of return values.
private final class ScriptedPageCache: Sendable {
    private struct State {
        var invalidated: [String] = []
        var measurements = 0
    }
    private let state = Mutex(State())
    private let resident: @Sendable (URL, Set<String>) throws -> Double

    init(_ resident: @escaping @Sendable (URL, Set<String>) throws -> Double) { self.resident = resident }

    var invalidations: [String] { state.withLock { $0.invalidated } }
    var measurements: Int { state.withLock { $0.measurements } }

    var pageCache: PageCache {
        PageCache(
            residentFraction: { url, _ in
                let evicted = self.state.withLock { state in
                    state.measurements += 1
                    return Set(state.invalidated)
                }
                return try self.resident(url, evicted)
            },
            invalidate: { url, _ in self.state.withLock { $0.invalidated.append(url.path) } })
    }
}

private enum DestinationKind { case local, network }

private struct ReadBackFixture {
    let plan: TransferPlan
    let fileNames = ["first.CR3", "second.CR3", "third.jpg"]

    func coordinator(_ cache: ScriptedPageCache, overlap: Bool = TransferTuning.default.overlapVerification,
                     injector: FaultInjector? = nil) -> TransferCoordinator {
        var tuning = TransferTuning.default
        tuning.overlapVerification = overlap
        return TransferCoordinator(fileSystem: LocalFileSystem(injector: injector, pageCache: cache.pageCache),
                                   tuning: tuning)
    }

    func manifest(destination: Int, outcome: TransferOutcome) async throws -> TransferManifest {
        try await ManifestStore().load(from: try #require(outcome.destinations[destination].manifestURL))
    }

    func result(_ name: String, destination: Int, outcome: TransferOutcome) async throws -> DestinationFileResult {
        let manifest = try await manifest(destination: destination, outcome: outcome)
        let file = try #require(manifest.files.first { $0.relativeSourcePath == "DCIM/\(name)" })
        return try #require(file.destinations[outcome.destinations[destination].id])
    }
}

private func withReadBackFixture(destinations: [DestinationKind],
                                 _ body: (ReadBackFixture) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultReadBack-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = root.appending(path: "card")
    try FileManager.default.createDirectory(at: source.appending(path: "DCIM"), withIntermediateDirectories: true)
    var files: [SourceFile] = []
    for (index, name) in ["first.CR3", "second.CR3", "third.jpg"].enumerated() {
        let payload = Data(repeating: UInt8(index + 1), count: 64 * 1024 + index)
        try payload.write(to: source.appending(path: "DCIM/\(name)"))
        files.append(SourceFile(relativePath: "DCIM/\(name)", byteCount: Int64(payload.count),
                                mediaKind: name.hasSuffix("jpg") ? .jpeg : .raw))
    }

    let plans = try destinations.enumerated().map { index, kind in
        let url = root.appending(path: "destination-\(index)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // A temp directory posing as a share: the coordinator decides what to
        // measure from the destination's identity, as it does for a real mount.
        let volume = switch kind {
        case .local:
            VolumeIdentity(displayName: "Drive \(index)", fileSystem: "APFS", physicalStoreIdentifier: "disk\(index + 2)")
        case .network:
            VolumeIdentity(displayName: "share-\(index)", fileSystem: "nfs", isLocal: false,
                           networkOrigin: NetworkVolumeOrigin(host: "nas.local", exportPath: "/share-\(index)",
                                                            fileSystemType: "nfs"))
        }
        return DestinationPlan(label: index == 0 ? "Primary" : "Backup", rootPath: url.path, volume: volume)
    }
    let plan = TransferPlan(name: "Read-back", mode: .preserveCard, sourceRootPath: source.path,
                            sourceVolume: VolumeIdentity(displayName: "CARD", fileSystem: "exFAT", isRemovable: true,
                                                         physicalStoreIdentifier: "disk9"),
                            files: files, destinations: plans)
    try await body(ReadBackFixture(plan: plan))
}
