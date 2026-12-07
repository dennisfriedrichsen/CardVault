import Foundation
import Testing
@testable import CardVaultCore

/// Not a test: drives this build's own coordinator to write the manifests in
/// `Fixtures/Manifests`, so the decode fixtures are what a release actually put
/// on a drive rather than what someone remembers it writing. Opt-in:
///
///     CARDVAULT_FIXTURE_OUT=/tmp/fixtures swift test --disable-sandbox --filter ManifestFixtureGenerator
///
/// Older fixtures were made by running this file in a checkout of each release
/// tag, trimmed to what that tag's API offered (no network origin before 0.3.0,
/// `customDestination` only in 0.1). Name each output
/// `<version>--<scenario>--<destination>-<final|staging>.json` and add its
/// expectation to `ManifestFixtureTests`; never regenerate a released version's
/// files, which would replace what shipped with what this build writes.
@Suite("Manifest fixture generator", .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_FIXTURE_OUT"] != nil))
struct ManifestFixtureGenerator {
    var out: URL { URL(filePath: ProcessInfo.processInfo.environment["CARDVAULT_FIXTURE_OUT"]!, directoryHint: .isDirectory) }

    @Test func preserveCardVerifiedTwoDestinations() async throws {
        try await scenario("preserve-card-verified", mode: .preserveCard, destinations: 2) { _ in nil }
    }

    @Test func mediaOnlyVerified() async throws {
        try await scenario("media-only-verified", mode: .mediaOnly, destinations: 1) { _ in nil }
    }

    @Test func backupWriteFails() async throws {
        try await scenario("partially-successful-backup-failed", mode: .preserveCard, destinations: 2) { roots in
            FaultInjector(rules: [.init(.write, pathContains: roots[1].lastPathComponent)])
        }
    }

    @Test func onlyDestinationWriteFails() async throws {
        try await scenario("failed-single-destination", mode: .preserveCard, destinations: 1) { _ in
            FaultInjector(rules: [.init(.write, pathContains: "B0000002.JPG")])
        }
    }

    @Test func networkDestinations() async throws {
        try await scenario("network-destinations-verified", mode: .preserveCard, destinations: 2, network: true) { _ in nil }
    }

    @Test func conflictPaused() async throws {
        try await scenario("needs-attention-conflict", mode: .preserveCard, destinations: 1, prepare: { plan, roots in
            let staging = TransferLayout.originalsRoot(inStaging: TransferLayout(plan: plan).stagingRoot(in: roots[0]))
            let folder = staging.appending(path: "DCIM/100CANON")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("someone else's file".utf8).write(to: folder.appending(path: "B0000002.JPG"))
            try Data("raw bytes one".utf8).write(to: folder.appending(path: "A0000001.CR3"))
        }) { _ in nil }
    }

    @Test func interruptedByShortRead() async throws {
        try await scenario("interrupted-short-read", mode: .preserveCard, destinations: 1) { _ in
            FaultInjector(rules: [.init(.read, pathContains: "B0000002.JPG", effect: .stop(afterBytes: 5, reporting: nil))])
        }
    }

    @Test func cancelledMidCopy() async throws {
        try await scenario("cancelled", mode: .preserveCard, destinations: 2) { _ in
            FaultInjector(rules: [.init(.write, pathContains: "B0000002.JPG",
                                        effect: .interpose { withUnsafeCurrentTask { $0?.cancel() } })])
        }
    }

    @Test func abandonedAfterFailure() async throws {
        try await scenario("abandoned", mode: .preserveCard, destinations: 1, after: { plan, roots in
            let table = Dictionary(uniqueKeysWithValues: zip(roots.map(\.standardizedFileURL.path),
                                                             plan.destinations.compactMap(\.volume.volumeUUID)))
            let resolver = VolumeIdentityResolver(provider: nil, factsProvider: { url in
                URLResourceVolumeFacts(volumeUUID: table[url.standardizedFileURL.path], volumeName: url.lastPathComponent,
                                       fileSystem: "apfs", isLocal: true, isRemovable: false)
            })
            let recovery = RecoveryCoordinator(resolver: resolver)
            let scan = await recovery.scan(destinationRoots: roots)
            let transfer = try #require(scan.transfers.first)
            _ = await recovery.abandon(transfer, removingIncompleteArtifacts: false)
        }) { _ in FaultInjector(rules: [.init(.write, pathContains: "B0000002.JPG")]) }
    }

    func scenario(_ name: String, mode: TransferMode, destinations count: Int,
                  network: Bool = false,
                  prepare: (TransferPlan, [URL]) throws -> Void = { _, _ in },
                  after: (TransferPlan, [URL]) async throws -> Void = { _, _ in },
                  injector: ([URL]) -> FaultInjector?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "fixturegen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appending(path: "CARD")
        let dcim = card.appending(path: "DCIM/100CANON")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        try Data("raw bytes one".utf8).write(to: dcim.appending(path: "A0000001.CR3"))
        try Data("jpeg bytes two".utf8).write(to: dcim.appending(path: "B0000002.JPG"))
        try Data("<x:xmpmeta/>".utf8).write(to: dcim.appending(path: "A0000001.xmp"))
        try Data().write(to: dcim.appending(path: "EMPTY.JPG"))
        try Data("video".utf8).write(to: dcim.appending(path: "C0000003.MP4"))
        try FileManager.default.createDirectory(at: card.appending(path: "MISC"), withIntermediateDirectories: true)
        try Data("camera settings".utf8).write(to: card.appending(path: "MISC/SETTINGS.DAT"))
        try Data("unicode".utf8).write(to: dcim.appending(path: "Café.JPG"))
        let roots = (0..<count).map { root.appending(path: "destination-\($0)") }
        for url in roots { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

        let sourceUUID = UUID()
        let source = VolumeIdentity(volumeUUID: sourceUUID, resourceIdentifier: sourceUUID.uuidString,
                                    displayName: "EOS_DIGITAL", fileSystem: "exfat", isRemovable: true)
        let destinations = roots.enumerated().map { index, url -> DestinationPlan in
            let uuid = UUID()
            return DestinationPlan(id: UUID(), label: index == 0 ? "Primary" : "Backup", rootPath: url.path,
                                   volume: destinationVolume(index: index, uuid: uuid, network: network))
        }
        let plan = TransferPlan(name: "2026-08-20 Shoot", mode: mode, sourceRootPath: card.path,
                                sourceVolume: source, files: try SourceScanner().scan(root: card, mode: mode).files,
                                destinations: destinations)
        try prepare(plan, roots)
        let coordinator = TransferCoordinator(fileSystem: LocalFileSystem(injector: injector(roots)),
                                              applicationVersion: "0.6.0 (5)")
        _ = try? await Task { try await coordinator.execute(plan: plan) }.value
        try await after(plan, roots)

        let target = out.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for (index, url) in roots.enumerated() {
            let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            while let file = enumerator?.nextObject() as? URL {
                guard file.lastPathComponent == "transfer-manifest.json" else { continue }
                let label = index == 0 ? "primary" : "backup"
                let place = file.path.contains("cardvault-incomplete") ? "staging" : "final"
                let dest = target.appending(path: "\(label)-\(place).json")
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: file, to: dest)
            }
        }
    }

    func destinationVolume(index: Int, uuid: UUID, network: Bool) -> VolumeIdentity {
        guard network else {
            return VolumeIdentity(volumeUUID: uuid, resourceIdentifier: uuid.uuidString,
                                  displayName: index == 0 ? "Archive" : "Backup Drive", fileSystem: "apfs")
        }
        let export = index == 0 ? "/mnt/tank/photos" : "/mnt/tank001/backup"
        return VolumeIdentity(displayName: (export as NSString).lastPathComponent, fileSystem: "nfs", isLocal: false,
                              networkOrigin: NetworkVolumeOrigin(host: "nas.local", exportPath: export, fileSystemType: "nfs"))
    }
}
