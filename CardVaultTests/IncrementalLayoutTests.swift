import Foundation
import Testing
@testable import CardVaultCore

/// A build that cannot add to a transfer folder will still meet folders a later
/// build has added to. These pin what it does then: read the first run as it
/// always has, never resume, abandon, or rewrite anything under the runs folder,
/// never count a later run's files as its own, and say that later runs exist
/// (#126).
@Suite("Incremental-run layout is left alone by builds that predate it")
struct IncrementalLayoutTests {
    @Test("Run paths live inside the transfer folder under .cardvault/runs")
    func runPaths() {
        let transferRoot = URL(filePath: "/Volumes/Archive/August Shoot", directoryHint: .isDirectory)
        let runID = UUID()
        let run = TransferLayout.runRoot(inTransfer: transferRoot, runID: runID)
        #expect(run.path == "/Volumes/Archive/August Shoot/.cardvault/runs/\(runID.uuidString)")
        #expect(TransferLayout.runManifestURL(inRun: run).lastPathComponent == "run-manifest.json")
        #expect(TransferLayout.originalsRoot(inStaging: run).path.hasSuffix("/\(runID.uuidString)/Originals"))
        #expect(TransferLayout.runID(fromRunFolderName: runID.uuidString) == runID)
        #expect(TransferLayout.runID(fromRunFolderName: "notes") == nil)
        // A run folder is never mistaken for an unfinished transfer.
        #expect(TransferLayout.transferID(fromStagingName: run.lastPathComponent) == nil)
    }

    @Test("Only run folders holding a run manifest are counted")
    func strayFoldersAreNotRuns() async throws {
        try await withAddedToFolder { folder in
            let runs = TransferLayout.runsFolder(inTransfer: folder.transferRoot)
            try FileManager.default.createDirectory(at: runs.appending(path: "notes"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: runs.appending(path: UUID().uuidString),
                                                    withIntermediateDirectories: true)
            let entry = try #require(await TransferHistoryInspector(resolver: folder.resolver)
                .rebuildEntries(fromDestinationRoots: [folder.destinationRoot]).first)
            #expect(await TransferHistoryInspector(resolver: folder.resolver).detail(for: entry).laterRunCount == 2)
        }
    }

    @Test("A folder no newer version added to says nothing extra")
    func untouchedFolderHasNoNote() {
        let detail = HistoryDetail(entry: TransferHistoryEntry(manifest: TransferManifest(plan: TransferPlan(
            name: "Shoot", mode: .preserveCard, sourceRootPath: "/Volumes/CARD",
            sourceVolume: VolumeIdentity(displayName: "CARD"), files: [], destinations: [])), manifestPaths: [:]),
            destinations: [], manifest: nil, manifestURL: nil, manifestUnavailableReason: nil, discrepancies: [])
        #expect(detail.laterRunsNote == nil)
    }

    @Test("Recovery, history, and duplicate lookup see only the first run, and change nothing")
    func laterRunsAreInvisible() async throws {
        try await withAddedToFolder { folder in
            let originalBytes = try Data(contentsOf: folder.originalManifestURL)

            let scan = await RecoveryCoordinator(resolver: folder.resolver)
                .scan(destinationRoots: [folder.destinationRoot])
            #expect(scan.isEmpty)

            let entries = await TransferHistoryInspector(resolver: folder.resolver)
                .rebuildEntries(fromDestinationRoots: [folder.destinationRoot])
            #expect(entries.map(\.id) == [folder.originalTransferID])
            #expect(entries.first?.totalFiles == 1)

            let index = await CompatibleManifestIndex.load(searchRoots: [folder.destinationRoot],
                                                           excluding: UUID())
            #expect(index["DCIM/first.CR3"]?.transferID == folder.originalTransferID)
            #expect(index["DCIM/second.CR3"] == nil)
            #expect(index["DCIM/third.CR3"] == nil)

            // It says that more exists than it shows, counting both later runs —
            // the interrupted one too, since its files may already be in the folder.
            let entry = try #require(entries.first)
            let detail = await TransferHistoryInspector(resolver: folder.resolver).detail(for: entry)
            #expect(detail.manifest?.transferID == folder.originalTransferID)
            #expect(detail.laterRunCount == 2)
            #expect(detail.laterRunsNote?.contains("newer version of CardVault") == true)
            #expect(detail.laterRunsNote?.contains("2 later runs") == true)

            #expect(try Data(contentsOf: folder.originalManifestURL) == originalBytes)
            #expect(FileManager.default.fileExists(atPath: folder.interruptedRunManifestURL.path))
            #expect(FileManager.default.fileExists(atPath: folder.stagedFileURL.path))
        }
    }
}

private struct AddedToFolder {
    let destinationRoot: URL
    let transferRoot: URL
    let originalTransferID: UUID
    let originalManifestURL: URL
    let interruptedRunManifestURL: URL
    /// A file the interrupted run copied and had not yet moved into `Originals`.
    let stagedFileURL: URL
    let resolver: VolumeIdentityResolver
}

/// A finished transfer of one file, a later run that verified a second file and
/// moved it into the folder, and a run interrupted while a third was staged.
private func withAddedToFolder(_ body: (AddedToFolder) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "CardVaultIncrementalLayoutTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let destinationRoot = root.appending(path: "Archive")
    let destinationUUID = UUID()
    let destination = DestinationPlan(
        id: UUID(), label: "Primary", rootPath: destinationRoot.path,
        volume: VolumeIdentity(volumeUUID: destinationUUID, resourceIdentifier: destinationUUID.uuidString,
                               displayName: "Archive", fileSystem: "APFS"))
    let sourceUUID = UUID()
    let source = VolumeIdentity(volumeUUID: sourceUUID, resourceIdentifier: sourceUUID.uuidString,
                                displayName: "CARD", fileSystem: "exFAT", isRemovable: true)

    func plan(id: UUID, files: [String]) -> TransferPlan {
        TransferPlan(id: id, name: "August Shoot", mode: .preserveCard, sourceRootPath: "/Volumes/CARD",
                     sourceVolume: source,
                     files: files.map { SourceFile(relativePath: $0, byteCount: 4, mediaKind: .raw) },
                     destinations: [destination])
    }
    func verified(_ plan: TransferPlan, checksum: String) -> TransferManifest {
        var manifest = TransferManifest(plan: plan, applicationVersion: "1.0.0 (9)")
        manifest.state = .verified
        manifest.completedAt = Date()
        manifest.verifiedAt = Date()
        for index in manifest.files.indices {
            manifest.files[index].sourceChecksum = checksum
            manifest.files[index].destinations[destination.id] =
                DestinationFileResult(copyState: .copied, verification: .verified, destinationChecksum: checksum)
        }
        return manifest
    }

    let originalID = UUID()
    let transferRoot = TransferLayout(transferID: originalID, transferName: "August Shoot")
        .finalRoot(in: destinationRoot)
    let originals = TransferLayout.originalsRoot(inStaging: transferRoot)
    try FileManager.default.createDirectory(at: originals.appending(path: "DCIM"), withIntermediateDirectories: true)
    try Data("one!".utf8).write(to: originals.appending(path: "DCIM/first.CR3"))
    try Data("two!".utf8).write(to: originals.appending(path: "DCIM/second.CR3"))
    let originalManifestURL = TransferLayout.manifestURL(inStaging: transferRoot)
    try await ManifestStore().save(verified(plan(id: originalID, files: ["DCIM/first.CR3"]), checksum: "a1"),
                                   to: originalManifestURL)

    // A run that finished: it verified the second file and moved it into place.
    let finishedRun = TransferLayout.runRoot(inTransfer: transferRoot, runID: UUID())
    try await ManifestStore().save(verified(plan(id: UUID(), files: ["DCIM/second.CR3"]), checksum: "b2"),
                                   to: TransferLayout.runManifestURL(inRun: finishedRun))

    // A run that was interrupted with the third file staged but not moved.
    let interruptedID = UUID()
    let interruptedRun = TransferLayout.runRoot(inTransfer: transferRoot, runID: interruptedID)
    let runOriginals = TransferLayout.originalsRoot(inStaging: interruptedRun)
    try FileManager.default.createDirectory(at: runOriginals.appending(path: "DCIM"), withIntermediateDirectories: true)
    let staged = runOriginals.appending(path: "DCIM/third.CR3")
    try Data("thr!".utf8).write(to: staged)
    var interrupted = verified(plan(id: interruptedID, files: ["DCIM/third.CR3"]), checksum: "c3")
    interrupted.state = .interrupted
    interrupted.completedAt = nil
    interrupted.verifiedAt = nil
    let interruptedManifestURL = TransferLayout.runManifestURL(inRun: interruptedRun)
    try await ManifestStore().save(interrupted, to: interruptedManifestURL)
    // Saved twice so the run folder also holds the `.previous` a real run leaves.
    try await ManifestStore().save(interrupted, to: interruptedManifestURL)

    let table = [destinationRoot.standardizedFileURL.path: destinationUUID,
                 transferRoot.standardizedFileURL.path: destinationUUID]
    let resolver = VolumeIdentityResolver(provider: nil, factsProvider: { url in
        URLResourceVolumeFacts(volumeUUID: table[url.standardizedFileURL.path], volumeName: url.lastPathComponent,
                               fileSystem: "APFS", isLocal: true, isRemovable: false)
    })
    try await body(AddedToFolder(destinationRoot: destinationRoot, transferRoot: transferRoot,
                                 originalTransferID: originalID,
                                 originalManifestURL: originalManifestURL,
                                 interruptedRunManifestURL: interruptedManifestURL,
                                 stagedFileURL: staged, resolver: resolver))
}
