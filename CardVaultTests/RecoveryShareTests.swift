import Foundation
import Testing
@testable import CardVaultCore

/// An interrupted transfer to a NAS is most often found with the share simply
/// not mounted: after a reboot, a sleep, or a Wi-Fi change. What recovery says
/// then decides whether the user mounts it or gives the transfer up for lost
/// (#125).
@Suite("Recovery tells the user to mount a share, not to reconnect a drive")
struct RecoveryShareTests {
    @Test("An unmounted share is named by its server and export, with how to mount it")
    func unmountedShareSaysMount() {
        let share = VolumeIdentity(displayName: "photos", fileSystem: "nfs", isLocal: false,
                                   networkOrigin: NetworkVolumeOrigin(host: "nas.local", exportPath: "/mnt/tank/photos",
                                                                      fileSystemType: "nfs"))
        let advice = RecoverableTransfer.reconnectAdvice(for: share)
        #expect(advice.contains("Mount /mnt/tank/photos from nas.local"))
        #expect(advice.contains("Connect to Server"))
        #expect(!advice.contains("Reconnect"))
    }

    @Test("A share whose origin was not recorded is still called a share")
    func shareWithoutOrigin() {
        let share = VolumeIdentity(displayName: "photos", fileSystem: "smbfs", isLocal: false)
        let advice = RecoverableTransfer.reconnectAdvice(for: share)
        #expect(advice.contains("network share photos"))
        #expect(!advice.contains("Reconnect"))
    }

    @Test("A local drive is still asked to be reconnected")
    func localDriveSaysReconnect() {
        let drive = VolumeIdentity(volumeUUID: UUID(), displayName: "Archive", fileSystem: "apfs")
        #expect(RecoverableTransfer.reconnectAdvice(for: drive) == "Reconnect Archive to continue.")
    }

    @Test("A transfer found on its local primary says to mount its unmounted network backup", .timeLimit(.minutes(1)))
    func scanNamesTheUnmountedShare() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultRecoveryShare-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let primaryRoot = root.appending(path: "Archive")
        let primaryUUID = UUID()
        let primary = DestinationPlan(label: "Primary", rootPath: primaryRoot.path,
                                      volume: VolumeIdentity(volumeUUID: primaryUUID, displayName: "Archive",
                                                             fileSystem: "apfs"))
        let backup = DestinationPlan(label: "Backup", rootPath: "/Volumes/photos",
                                     volume: VolumeIdentity(displayName: "photos", fileSystem: "nfs", isLocal: false,
                                                            networkOrigin: NetworkVolumeOrigin(
                                                                host: "nas.local", exportPath: "/mnt/tank/photos",
                                                                fileSystemType: "nfs")))
        let card = root.appending(path: "CARD")
        let plan = TransferPlan(name: "Shoot", mode: .preserveCard, sourceRootPath: card.path,
                                sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true),
                                files: [SourceFile(relativePath: "DCIM/A.JPG", byteCount: 4, mediaKind: .jpeg)],
                                destinations: [primary, backup])
        var manifest = TransferManifest(plan: plan)
        manifest.state = .copying
        let staging = TransferLayout(plan: plan).stagingRoot(in: primaryRoot)
        try await ManifestStore().save(manifest, to: TransferLayout.manifestURL(inStaging: staging))

        let resolver = VolumeIdentityResolver(provider: nil, factsProvider: { url in
            URLResourceVolumeFacts(volumeUUID: url.path.hasPrefix(primaryRoot.path) ? primaryUUID : nil,
                                   volumeName: url.lastPathComponent, fileSystem: "apfs",
                                   isLocal: true, isRemovable: false)
        }, mountProvider: { _ in nil }, mountPointProvider: { _ in nil })
        let scan = await RecoveryCoordinator(resolver: resolver)
            .scan(destinationRoots: [primaryRoot], sourceRoots: [plan.id: .unscoped(card)])
        let transfer = try #require(scan.transfers.first)
        #expect(transfer.destinations.first { $0.label == "Backup" }?.match == .unavailable)
        #expect(!transfer.canResume)
        #expect(transfer.blockingReason?.contains("Mount /mnt/tank/photos from nas.local") == true)
    }
}
