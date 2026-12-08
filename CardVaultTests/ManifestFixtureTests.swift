import Foundation
import Testing
@testable import CardVaultCore

/// Every manifest shape a release has written, decoded by this build.
///
/// The files in `Fixtures/Manifests` were written by the transfer coordinator of
/// the release their name begins with (`ManifestFixtureGenerator` run against
/// that tag), not edited by hand, so they are what is on users' drives. A
/// manifest is read back by recovery, history rebuilding, and duplicate lookup
/// for as long as the drive exists; a change that stops one of these decoding,
/// or reads it as something else, fails here (#134).
@Suite("Manifest schema v1 decodes every shape that has shipped")
struct ManifestFixtureTests {
    struct Counts: Equatable, CustomStringConvertible {
        var verified = 0, failed = 0, conflicted = 0, skipped = 0
        init(verified: Int, failed: Int, conflicted: Int, skipped: Int) {
            self.verified = verified; self.failed = failed; self.conflicted = conflicted; self.skipped = skipped
        }
        var description: String { "verified \(verified), failed \(failed), conflicted \(conflicted), skipped \(skipped)" }
    }

    struct Expectation {
        let state: TransferState
        let mode: TransferMode
        let files: Int
        let abandoned: Bool
        let timestamps: Bool
        let networkDestinations: Int
        let readBack: NetworkReadBack?
        let destinations: [String: Counts]
    }

    /// Written down from the fixtures when they were captured. 0.1 recorded
    /// `safeToEject` even for a transfer whose only destination failed; that is
    /// what the drive says, so it is what this build must read.
    static let expectations: [String: Expectation] = [
        "0.1--custom-destination-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.1--failed-single-destination--primary-staging": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.1--media-only-verified--primary-final": .init(state: .safeToEject, mode: .mediaOnly, files: 6, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 0, conflicted: 0, skipped: 0)]),
        "0.1--partially-successful-backup-failed--backup-staging": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.1--partially-successful-backup-failed--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.1--preserve-card-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.1--preserve-card-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: false, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.2.0--failed-single-destination--primary-staging": .init(state: .failed, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.2.0--media-only-verified--primary-final": .init(state: .safeToEject, mode: .mediaOnly, files: 6, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 0, conflicted: 0, skipped: 0)]),
        "0.2.0--partially-successful-backup-failed--backup-staging": .init(state: .partiallySuccessful, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.2.0--partially-successful-backup-failed--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.2.0--preserve-card-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.2.0--preserve-card-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.3.0--failed-single-destination--primary-staging": .init(state: .failed, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.3.0--media-only-verified--primary-final": .init(state: .safeToEject, mode: .mediaOnly, files: 6, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 0, conflicted: 0, skipped: 0)]),
        "0.3.0--network-destinations-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.3.0--network-destinations-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.3.0--partially-successful-backup-failed--backup-staging": .init(state: .partiallySuccessful, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.3.0--partially-successful-backup-failed--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.3.0--preserve-card-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.3.0--preserve-card-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.4.0--failed-single-destination--primary-staging": .init(state: .failed, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.4.0--media-only-verified--primary-final": .init(state: .safeToEject, mode: .mediaOnly, files: 6, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 0, conflicted: 0, skipped: 0)]),
        "0.4.0--network-destinations-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.4.0--network-destinations-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.4.0--partially-successful-backup-failed--backup-staging": .init(state: .partiallySuccessful, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.4.0--partially-successful-backup-failed--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.4.0--preserve-card-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.4.0--preserve-card-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.5.0--failed-single-destination--primary-staging": .init(state: .failed, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.5.0--media-only-verified--primary-final": .init(state: .safeToEject, mode: .mediaOnly, files: 6, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 0, conflicted: 0, skipped: 0)]),
        "0.5.0--network-destinations-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: .server,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.5.0--network-destinations-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: .server,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.5.0--partially-successful-backup-failed--backup-staging": .init(state: .partiallySuccessful, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.5.0--partially-successful-backup-failed--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.5.0--preserve-card-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.5.0--preserve-card-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--abandoned--primary-staging": .init(state: .failed, mode: .preserveCard, files: 7, abandoned: true,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.6.0--cancelled--backup-staging": .init(state: .cancelled, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 0, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 0, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--cancelled--primary-staging": .init(state: .cancelled, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 0, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 0, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--failed-single-destination--primary-staging": .init(state: .failed, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.6.0--interrupted-short-read--primary-staging": .init(state: .interrupted, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 0, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--media-only-verified--primary-final": .init(state: .safeToEject, mode: .mediaOnly, files: 6, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 6, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--needs-attention-conflict--primary-staging": .init(state: .needsAttention, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 1, failed: 0, conflicted: 1, skipped: 1)]),
        "0.6.0--network-destinations-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: .server,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--network-destinations-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 2, readBack: .server,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--partially-successful-backup-failed--backup-staging": .init(state: .partiallySuccessful, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.6.0--partially-successful-backup-failed--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 6, failed: 1, conflicted: 0, skipped: 0)]),
        "0.6.0--preserve-card-verified--backup-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "0.6.0--preserve-card-verified--primary-final": .init(state: .safeToEject, mode: .preserveCard, files: 7, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 7, failed: 0, conflicted: 0, skipped: 0)]),
        "1.1-planned--incremental-run--run-manifest": .init(state: .safeToEject, mode: .preserveCard, files: 2, abandoned: false,
            timestamps: true, networkDestinations: 0, readBack: nil,
            destinations: ["Primary": .init(verified: 2, failed: 0, conflicted: 0, skipped: 0), "Backup": .init(verified: 2, failed: 0, conflicted: 0, skipped: 0)]),
    ]

    static let directory = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "Fixtures/Manifests", directoryHint: .isDirectory)

    static var fixtureNames: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    @Test("Every fixture has an expectation and every expectation a fixture")
    func fixturesAndExpectationsAgree() {
        #expect(Self.fixtureNames.count >= 50)
        #expect(Set(Self.fixtureNames) == Set(Self.expectations.keys))
    }

    @Test("Each fixture decodes to the transfer it recorded", arguments: fixtureNames)
    func decodes(_ name: String) async throws {
        let expected = try #require(Self.expectations[name])
        let manifest = try await ManifestStore().load(from: Self.directory.appending(path: "\(name).json"))
        #expect(manifest.schemaVersion == 1)
        #expect(manifest.state == expected.state)
        #expect(manifest.mode == expected.mode)
        #expect(manifest.files.count == expected.files)
        #expect((manifest.abandonedAt != nil) == expected.abandoned)
        #expect(manifest.destinations.filter { $0.volume.networkOrigin != nil }.count == expected.networkDestinations)

        let results = manifest.files.flatMap { $0.destinations.values }
        #expect(results.contains { $0.timestamps != nil } == expected.timestamps)
        #expect(Set(results.compactMap(\.networkReadBack)) == Set([expected.readBack].compactMap { $0 }))

        var counts: [String: Counts] = [:]
        for destination in manifest.destinations {
            var tally = Counts(verified: 0, failed: 0, conflicted: 0, skipped: 0)
            for file in manifest.files {
                guard let result = file.destinations[destination.id] else { continue }
                if result.verification == .verified { tally.verified += 1 }
                if result.copyState == .failed { tally.failed += 1 }
                if result.copyState == .conflicted { tally.conflicted += 1 }
                if result.copyState == .skipped { tally.skipped += 1 }
            }
            counts[destination.label] = tally
        }
        #expect(counts == expected.destinations)
    }

    @Test("A verified record's reread digest is its source digest", arguments: fixtureNames)
    func verifiedMeansDigestsMatch(_ name: String) async throws {
        let manifest = try await ManifestStore().load(from: Self.directory.appending(path: "\(name).json"))
        for file in manifest.files {
            for result in file.destinations.values where result.verification == .verified {
                let source = try #require(file.sourceChecksum, "\(file.relativeSourcePath) verified without a source digest")
                #expect(source.count == 64)
                #expect(result.destinationChecksum == source, "\(file.relativeSourcePath)")
            }
        }
    }

    /// A field removed from the model would still decode, since unknown keys are
    /// ignored, and then vanish the next time recovery saved the manifest. So the
    /// re-encoded document has to carry every key the fixture did, and the same
    /// values for the ones that matter.
    @Test("Re-encoding with this build drops nothing it read", arguments: fixtureNames.filter { !$0.hasPrefix("1.1-planned") })
    func roundTrips(_ name: String) async throws {
        let url = Self.directory.appending(path: "\(name).json")
        let original = try await ManifestStore().load(from: url)
        let copy = FileManager.default.temporaryDirectory
            .appending(path: "CardVaultManifestFixture-\(UUID().uuidString)/transfer-manifest.json")
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        try await ManifestStore().save(original, to: copy)
        let reread = try await ManifestStore().load(from: copy)

        let before = Self.keyPaths(in: try JSONSerialization.jsonObject(with: Data(contentsOf: url)))
        let after = Self.keyPaths(in: try JSONSerialization.jsonObject(with: Data(contentsOf: copy)))
        #expect(before.subtracting(after).isEmpty, "dropped on re-encode: \(before.subtracting(after).sorted())")

        #expect(reread.transferID == original.transferID)
        #expect(reread.applicationVersion == original.applicationVersion)
        #expect(reread.state == original.state)
        #expect(reread.mode == original.mode)
        #expect(reread.source == original.source)
        #expect(reread.destinations == original.destinations)
        #expect(reread.abandonedAt == original.abandonedAt)
        #expect(reread.warnings == original.warnings)
        #expect(reread.errors == original.errors)
        #expect(reread.files.map(\.relativeDestinationPath) == original.files.map(\.relativeDestinationPath))
        #expect(reread.files.map(\.sourceChecksum) == original.files.map(\.sourceChecksum))
        #expect(reread.files.map(\.destinations) == original.files.map(\.destinations))
    }

    /// Each field added to v1 without a version bump has to be readable both
    /// before it existed and after, or "additive" was never true of it.
    @Test("Every additive field is covered both absent and present")
    func additiveFieldsCovered() throws {
        let fields: [(String, (Any) -> Bool)] = [
            ("timestamps", { Self.contains(key: "timestamps", in: $0) }),
            ("conflict", { Self.contains(key: "conflict", in: $0) }),
            ("networkOrigin", { Self.contains(key: "networkOrigin", in: $0) }),
            ("networkReadBack", { Self.contains(key: "networkReadBack", in: $0) }),
            ("abandonedAt", { Self.contains(key: "abandonedAt", in: $0) }),
            ("addsToTransfer", { Self.contains(key: "addsToTransfer", in: $0) }),
        ]
        let documents = try Self.fixtureNames.map { name in
            try JSONSerialization.jsonObject(with: Data(contentsOf: Self.directory.appending(path: "\(name).json")))
        }
        for (field, present) in fields {
            #expect(documents.contains(where: present), "no fixture carries \(field)")
            #expect(documents.contains { !present($0) }, "every fixture carries \(field)")
        }
    }

    @Test("0.1's Custom Destination reads as Preserve Card, the transfer it actually made")
    func customDestinationReadsAsPreserveCard() throws {
        let decoded = try JSONDecoder().decode([TransferMode].self, from: Data(#"["customDestination"]"#.utf8))
        #expect(decoded == [.preserveCard])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([TransferMode].self, from: Data(#"["somethingElse"]"#.utf8))
        }
    }

    static func contains(key: String, in object: Any) -> Bool {
        if let dictionary = object as? [String: Any] {
            return dictionary.keys.contains(key) || dictionary.values.contains { contains(key: key, in: $0) }
        }
        if let array = object as? [Any] { return array.contains { contains(key: key, in: $0) } }
        return false
    }

    /// Dictionary keys by path, with array positions folded together. A
    /// UUID-keyed dictionary encodes as a flat [key, value, …] array, so its
    /// UUID strings fold into the array as values rather than becoming paths.
    static func keyPaths(in object: Any, prefix: String = "") -> Set<String> {
        if let dictionary = object as? [String: Any] {
            return dictionary.reduce(into: Set<String>()) { paths, entry in
                let path = prefix + "." + entry.key
                paths.insert(path)
                paths.formUnion(keyPaths(in: entry.value, prefix: path))
            }
        }
        if let array = object as? [Any] {
            return array.reduce(into: Set<String>()) { $0.formUnion(keyPaths(in: $1, prefix: prefix + "[]")) }
        }
        return []
    }
}
