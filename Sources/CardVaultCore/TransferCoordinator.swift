import Foundation

public struct DestinationOutcome: Sendable, Identifiable {
    public let id: UUID
    public let label: String
    public let verifiedFiles: Int
    public let failedFiles: Int
    public let finalURL: URL?
    /// Where this destination's manifest is now: inside the finalised folder
    /// when the destination finished, and still in staging when it did not. A
    /// destination without a `finalURL` has a durable record all the same, and
    /// history that cannot name it reports a connected drive as missing.
    public let manifestURL: URL?
    public var isVerified: Bool { failedFiles == 0 }
}

/// How long a run spent in each phase, measured by the coordinator's own clock.
///
/// Copy and verification are timed separately for the same reason their progress is: a
/// finished copy is not a finished transfer, and the read-back is real time the user waited
/// for. `total` runs from the start of the call to the end of finalisation, so it also covers
/// preparing the destinations and moving each verified tree into place — it is not the sum
/// of the two phases. A resumed run reports only its own time; work an earlier run did is
/// not time anyone waited for now.
public struct TransferTimings: Sendable, Equatable {
    public let copy: Duration
    public let verify: Duration
    public let total: Duration
    /// True when files were read back while later ones copied. `verify` then measures only
    /// what was left after the last copy, often under a second, and reported on its own it
    /// would read as verification having been skipped rather than done alongside the copy.
    public let verifiedDuringCopy: Bool

    public init(copy: Duration, verify: Duration, total: Duration, verifiedDuringCopy: Bool = false) {
        self.copy = copy
        self.verify = verify
        self.total = total
        self.verifiedDuringCopy = verifiedDuringCopy
    }
}

public struct TransferOutcome: Sendable {
    public let transferID: UUID
    public let state: TransferState
    public let destinations: [DestinationOutcome]
    public let safeToEject: Bool
    /// Destination content CardVault refused to overwrite. Non-empty means the
    /// transfer paused before verification and is waiting on a decision.
    public let conflicts: [DestinationConflict]
    /// Nil when the run stopped before verification, as a conflict pause does: a copy
    /// duration with no verification beside it would read as a finished transfer.
    public var timings: TransferTimings?

    public init(transferID: UUID, state: TransferState, destinations: [DestinationOutcome],
                safeToEject: Bool, conflicts: [DestinationConflict] = [], timings: TransferTimings? = nil) {
        self.transferID = transferID
        self.state = state
        self.destinations = destinations
        self.safeToEject = safeToEject
        self.conflicts = conflicts
        self.timings = timings
    }

    public var requiresConflictResolution: Bool { !conflicts.isEmpty }

    /// Whether every destination this run produced a result for is on network storage.
    ///
    /// The plan is consulted rather than the outcome because locality is a property of the
    /// destination and the outcome deliberately carries only results. A verified run that
    /// answers true is still verified and the card is still safe to eject — the bytes were read
    /// back off the server to prove it — but nothing landed on a disk attached to this Mac, and
    /// no count of verified files can show that.
    public func isOnNetworkStorageOnly(given destinations: [DestinationPlan]) -> Bool {
        guard !self.destinations.isEmpty else { return false }
        let volumes = Dictionary(destinations.map { ($0.id, $0.volume) }, uniquingKeysWith: { first, _ in first })
        return self.destinations.allSatisfy { volumes[$0.id]?.isLocal == false }
    }
}

public actor TransferCoordinator {
    public typealias ProgressHandler = @Sendable (TransferProgress) async -> Void
    private let fileSystem: LocalFileSystem
    private let manifestStore: ManifestStore
    private let tuning: TransferTuning
    private let classifier: ConflictClassifier
    private let now: @Sendable () -> Date

    /// Destination copies this run itself read back and matched to the source,
    /// as the classifier does when it satisfies a file instead of copying it.
    /// A claim made by an earlier run is not in here, which is what makes it
    /// possible to reread exactly those.
    private var readBackThisRun: Set<ReadBack> = []

    /// Per destination, the last file its durable record already covers: as in
    /// progress before copying, or as allowed to wait for the next save after
    /// verifying. Every full save clears it, because a full save writes the
    /// in-memory record, which marks nothing ahead.
    private var recordCovers: [UUID: Int] = [:]

    /// Read-backs that ran alongside the copy phase, by file. They are held
    /// here rather than recorded as they finish: a conflict pauses the transfer
    /// before verification, and a paused transfer claims nothing verified. A
    /// resume reads every copy back again, so a result held here and lost to an
    /// interruption costs nothing a recorded one would have saved.
    private var readBackDuringCopy: [Int: [VerificationOutcomeRecord]] = [:]

    /// One reader per destination for the whole run. Verification that overlaps
    /// the copy must not share the copy's actor, which would serialise the two.
    private var verificationReaders: [UUID: LocalFileSystem] = [:]

    /// Precise counters live here, on the coordinator, one aggregator per phase:
    /// copy and verification can be in flight together and never share counters.
    /// Only throttled snapshots ever reach the progress handler, so a fast drive
    /// cannot flood the caller.
    private var aggregators: [TransferProgress.Phase: ProgressAggregator] = [:]
    private var progressHandler: ProgressHandler?

    public init(fileSystem: LocalFileSystem = LocalFileSystem(), manifestStore: ManifestStore = ManifestStore(),
                tuning: TransferTuning = .default,
                classifier: ConflictClassifier = ConflictClassifier(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileSystem = fileSystem
        self.manifestStore = manifestStore
        self.tuning = tuning
        self.classifier = classifier
        self.now = now
    }

    public func execute(plan: TransferPlan, progress: ProgressHandler? = nil) async throws -> TransferOutcome {
        let began = now()
        var manifest = TransferManifest(plan: plan, now: now())
        let locations = try await prepare(locations: destinationLocations(plan))
        manifest.startedAt = now()
        return try await run(plan: plan, manifest: &manifest, locations: locations, began: began, progress: progress)
    }

    public func resume(plan: TransferPlan, manifestURL: URL,
                       progress: ProgressHandler? = nil) async throws -> TransferOutcome {
        let began = now()
        var manifest = try await manifestStore.load(from: manifestURL)
        guard manifest.transferID == plan.id else { throw ManifestError.noValidManifest }
        let locations = try await prepare(locations: destinationLocations(plan))
        return try await run(plan: plan, manifest: &manifest, locations: locations, began: began, progress: progress)
    }

    private func run(plan: TransferPlan, manifest: inout TransferManifest, locations: [Location],
                     began: Date, progress: ProgressHandler?) async throws -> TransferOutcome {
        progressHandler = progress
        readBackThisRun = []
        recordCovers = [:]
        readBackDuringCopy = [:]
        defer {
            progressHandler = nil; aggregators = [:]; readBackThisRun = []; recordCovers = [:]
            readBackDuringCopy = [:]; verificationReaders = [:]
        }
        verificationReaders = await makeVerificationReaders(locations: locations)
        manifest.state = .copying
        try await persist(manifest, locations: locations)

        do {
            let copyBegan = now()
            let conflicts = try await copy(plan: plan, manifest: &manifest, locations: locations)
            let copyEnded = now()
            // A conflict is a question for the user, not a failure to push past.
            // Verification and finalisation both wait until it is answered.
            if !conflicts.isEmpty {
                return try await pause(manifest: &manifest, locations: locations, conflicts: conflicts)
            }
            manifest.state = .copyComplete
            try await persist(manifest, locations: locations)
            manifest.state = .verifying
            for (index, records) in readBackDuringCopy { apply(records, fileIndex: index, manifest: &manifest) }
            try await persist(manifest, locations: locations)
            let verifyBegan = now()
            try await verify(plan: plan, manifest: &manifest, locations: locations)
            let verifyEnded = now()
            // Only a read-back that actually read something, and that a later file's
            // copy ran alongside, earns the "verified together" line. The last
            // file's read-back has no later copy beside it, and a file whose
            // copies all failed has nothing to read back: claiming either would
            // describe verification that did not happen.
            let lastIndex = manifest.files.indices.last ?? -1
            let verifiedDuringCopy = readBackDuringCopy.contains { $0.key < lastIndex && !$0.value.isEmpty }
            var outcome = try await finish(plan: plan, manifest: &manifest, locations: locations)
            outcome.timings = TransferTimings(copy: Self.duration(from: copyBegan, to: copyEnded),
                                              verify: Self.duration(from: verifyBegan, to: verifyEnded),
                                              total: Self.duration(from: began, to: now()),
                                              verifiedDuringCopy: verifiedDuringCopy)
            return outcome
        } catch is CancellationError {
            manifest.state = .cancelled
            manifest.errors.append("Transfer cancelled at a safe file boundary.")
            await persistBestEffort(manifest, locations: locations)
            throw CancellationError()
        } catch {
            manifest.state = .interrupted
            manifest.errors.append(String(describing: error))
            await persistBestEffort(manifest, locations: locations)
            throw error
        }
    }

    /// Wall-clock dates, clamped: a clock stepped backwards mid-run must not
    /// report a phase as having taken negative time.
    private static func duration(from start: Date, to end: Date) -> Duration {
        .milliseconds(Int64((max(0, end.timeIntervalSince(start)) * 1000).rounded()))
    }

    private struct ReadBack: Hashable, Sendable {
        let fileIndex: Int
        let destinationID: UUID
    }

    private struct Location: Sendable {
        let destination: DestinationPlan
        let stagingRoot: URL
        let originalsRoot: URL
        let manifestURL: URL
        let finalRoot: URL
        /// Measured once, in `prepare`, rather than inferred from the volume
        /// kind: a mount that stores no birth time has to be recognised before
        /// the first file, or every file reports the same shortfall.
        var creationDatesSupported: Bool = false
        /// Slack allowed when a written date is read back, from the destination
        /// file system's own granularity.
        var timestampTolerance: TimeInterval = TimestampTolerance.exact
    }

    private func destinationLocations(_ plan: TransferPlan) -> [Location] {
        let layout = TransferLayout(plan: plan)
        return plan.destinations.map { destination in
            let parent = URL(filePath: destination.rootPath, directoryHint: .isDirectory)
            let staging = layout.stagingRoot(in: parent)
            return Location(destination: destination, stagingRoot: staging,
                            originalsRoot: TransferLayout.originalsRoot(inStaging: staging),
                            manifestURL: TransferLayout.manifestURL(inStaging: staging),
                            finalRoot: layout.finalRoot(in: parent),
                            timestampTolerance: TimestampTolerance.forFileSystem(destination.volume.fileSystem))
        }
    }

    private func prepare(locations: [Location]) async throws -> [Location] {
        var prepared: [Location] = []
        for var location in locations {
            if await fileSystem.exists(location.finalRoot) { throw FileSystemError.existingConflict(location.finalRoot.path) }
            try await fileSystem.createDirectory(location.originalsRoot)
            location.creationDatesSupported = await fileSystem.supportsCreationDates(in: location.originalsRoot)
            prepared.append(location)
        }
        return prepared
    }

    private func persist(_ manifest: TransferManifest, locations: [Location]) async throws {
        recordCovers = [:]
        for location in locations { try await manifestStore.save(manifest, to: location.manifestURL) }
    }

    private enum Checkpoint {
        /// Before a file's copies start: each one must already be recorded as in
        /// progress wherever its bytes are about to land.
        case beforeCopy
        case afterCopy
        case afterVerification
    }

    /// The per-file save, written once per batch of files. Every save encodes
    /// the whole record, which lists every file of the transfer; on a network
    /// mount it is also a run of synchronous round trips to the server. Before a
    /// batch's first copy, the record marks every file of the batch that is
    /// about to be copied as in progress, so recovery's rule — only a file
    /// recorded in progress may be removed and retried — holds for each of
    /// them; the results follow with the next batch, or with the phase's
    /// closing save. A network batch is smaller than a local one because a
    /// save there costs more per file it covers, not less.
    ///
    /// A record that is behind only ever claims less than is true: a finished
    /// copy still marked in progress is copied again, an unrecorded
    /// verification is read again, and recovery resumes from whichever
    /// destination's record shows the most progress.
    private func checkpoint(_ manifest: TransferManifest, fileIndex: Int, locations: [Location],
                            _ moment: Checkpoint) async throws {
        for location in locations {
            let id = location.destination.id
            if let covered = recordCovers[id], fileIndex <= covered { continue }
            let end = batchEnd(from: fileIndex, in: manifest, isLocal: location.destination.volume.isLocal)
            var record = manifest
            if moment == .beforeCopy {
                await markInProgress(&record, after: fileIndex, through: end, location: location)
            }
            try await manifestStore.save(record, to: location.manifestURL)
            if moment != .afterCopy { recordCovers[id] = end }
        }
    }

    private func batchEnd(from start: Int, in manifest: TransferManifest, isLocal: Bool) -> Int {
        let maxFiles = isLocal ? tuning.localManifestBatchFiles : tuning.networkManifestBatchFiles
        let maxBytes = isLocal ? tuning.localManifestBatchBytes : tuning.networkManifestBatchBytes
        var end = start
        var bytes = manifest.files[start].byteCount
        while end + 1 < manifest.files.count, end - start + 1 < maxFiles,
              bytes + manifest.files[end + 1].byteCount <= maxBytes {
            end += 1
            bytes += manifest.files[end].byteCount
        }
        return end
    }

    /// Only a file nothing has happened to yet, at a path where nothing exists
    /// yet, is marked ahead. Marking an existing file in progress would make it
    /// eligible for removal, and an existing file is a conflict to classify
    /// when the copy reaches it, never something to clear out of the way.
    private func markInProgress(_ record: inout TransferManifest, after fileIndex: Int, through end: Int,
                                location: Location) async {
        guard fileIndex < end else { return }
        let id = location.destination.id
        for index in (fileIndex + 1)...end where record.files[index].destinations[id]?.copyState == .pending {
            guard let url = TransferLayout.containedURL(relativePath: record.files[index].relativeDestinationPath,
                                                        under: location.originalsRoot),
                  await !fileSystem.exists(url) else { continue }
            record.files[index].destinations[id]?.copyState = .copying
        }
    }

    /// Error-path persistence, which must never make things worse than the
    /// failure already did. A staging tree that is no longer there is left
    /// alone: finalisation may already have moved it, and recreating it would
    /// offer the user a transfer that has in fact finished. A destination that
    /// cannot take the record keeps the last one it accepted.
    private func persistBestEffort(_ manifest: TransferManifest, locations: [Location]) async {
        for location in locations where await fileSystem.exists(location.stagingRoot) {
            try? await manifestStore.save(manifest, to: location.manifestURL)
        }
    }

    // MARK: - Progress

    /// Starts a phase measured in work bytes: every pass over a file's bytes
    /// counts once, so the bar and the estimate describe the same quantity. The
    /// pass count travels with the snapshots so the rate people read can be
    /// stated in photo bytes instead.
    private func beginPhase(_ phase: TransferProgress.Phase, totalFiles: Int, plan: TransferPlan, passes: Int) {
        aggregators[phase] = ProgressAggregator(phase: phase, totalFiles: totalFiles,
                                                totalBytes: plan.totalBytes * Int64(max(0, passes)),
                                                passesPerFile: passes, tuning: tuning, startedAt: now())
    }

    /// Called from the file system for every chunk. Cheap, and never touches the
    /// main actor unless a throttling threshold has been reached.
    private func recordBytes(_ delta: Int64, _ phase: TransferProgress.Phase) async {
        guard var current = aggregators[phase] else { return }
        let snapshot = current.record(bytes: delta, at: now())
        aggregators[phase] = current
        if let snapshot { await progressHandler?(snapshot) }
    }

    private func beginFile(_ relativePath: String?, _ phase: TransferProgress.Phase) async {
        guard var current = aggregators[phase] else { return }
        let snapshot = current.beginFile(relativePath, at: now())
        aggregators[phase] = current
        if let snapshot { await progressHandler?(snapshot) }
    }

    private func completeFile(_ phase: TransferProgress.Phase) async {
        guard var current = aggregators[phase] else { return }
        let snapshot = current.completeFile(at: now())
        aggregators[phase] = current
        if let snapshot { await progressHandler?(snapshot) }
    }

    /// Publishes the final state of a phase unconditionally.
    private func flushPhase(_ phase: TransferProgress.Phase, currentRelativePath: String?? = nil) async {
        guard var current = aggregators[phase] else { return }
        let snapshot = current.flush(at: now(), currentRelativePath: currentRelativePath)
        aggregators[phase] = current
        await progressHandler?(snapshot)
    }

    private func byteHandler(_ phase: TransferProgress.Phase) -> LocalFileSystem.ByteHandler {
        { [weak self] delta in await self?.recordBytes(delta, phase) }
    }

    /// One wording for every site that refuses a path, so the record reads the
    /// same whether the copy, the dates, or the verification stopped on it.
    private static func escapingPathError(_ relativePath: String) -> String {
        "The transfer record names \(relativePath) as a destination path outside this transfer's folder. "
            + "Nothing was read, written, or removed for it."
    }

    // MARK: - Copy

    private func copy(plan: TransferPlan, manifest: inout TransferManifest,
                      locations: [Location]) async throws -> [DestinationConflict] {
        // One source hash pass plus one write pass per destination.
        beginPhase(.copying, totalFiles: manifest.files.count, plan: plan, passes: 1 + locations.count)
        let overlapping = tuning.overlapVerification
        if overlapping {
            beginPhase(.verifying, totalFiles: manifest.files.count, plan: plan, passes: locations.count)
        }
        let onBytes = byteHandler(.copying)
        var indexes: [UUID: CompatibleManifestIndex] = [:]
        for location in locations {
            indexes[location.destination.id] = await CompatibleManifestIndex.load(
                searchRoots: [location.stagingRoot,
                              URL(filePath: location.destination.rootPath, directoryHint: .isDirectory)],
                excluding: manifest.transferID, store: manifestStore)
        }
        var conflicts: [DestinationConflict] = []
        var inFlight: InFlightVerification?
        // Copies written but not yet committed, between the copy that wrote them
        // and the verification step that takes them over. Held here so a failure
        // in that gap still closes them.
        var uncommitted: [(destinationID: UUID, copy: LocalFileSystem.UncommittedCopy)] = []
        let deferring = overlapping && tuning.deferCopyCommit
        var prefetch: SourceHashPrefetch?
        var copyPublished = false
        // Its own actor, so the next file's hash is not queued behind this
        // file's copy on the shared one.
        let hasher = tuning.prefetchSourceHash ? await fileSystem.makePeer() : fileSystem
        do {
            for index in manifest.files.indices {
                try Task.checkCancellation()
                let file = manifest.files[index]
                await beginFile(file.relativeSourcePath, .copying)
                let source = Self.sourceURL(file, plan: plan)
                if let current = prefetch, current.fileIndex == index {
                    prefetch = nil
                    manifest.files[index].sourceChecksum = try await withTaskCancellationHandler {
                        try await current.task.value
                    } onCancel: {
                        current.task.cancel()
                    }
                } else {
                    manifest.files[index].sourceChecksum = try await Self.hashSource(
                        file, at: source, reader: hasher, onBytes: onBytes)
                }
                // A failure here is held until the next file's turn, so it
                // stops the transfer where it always did: after this file.
                if tuning.prefetchSourceHash, index + 1 < manifest.files.endIndex {
                    let next = manifest.files[index + 1]
                    let nextSource = Self.sourceURL(next, plan: plan)
                    prefetch = SourceHashPrefetch(fileIndex: index + 1, task: Task {
                        try await Self.hashSource(next, at: nextSource, reader: hasher, onBytes: onBytes)
                    })
                }
                var pending: [(location: Location, url: URL)] = []
                for location in locations {
                    let result = manifest.files[index].destinations[location.destination.id]
                    guard result?.copyState != .copied && result?.verification != .verified else {
                        // A file an earlier run copied still needs its dates, or the
                        // archive ends up recording which run copied each file.
                        if result?.timestamps?.needsApplication ?? true {
                            await applyTimestamps(&manifest, fileIndex: index, location: location)
                            try await persist(manifest, locations: locations)
                        }
                        // Resumed work still counts toward the phase so the bar stays honest.
                        await recordBytes(file.byteCount, .copying)
                        continue
                    }
                    guard let destination = TransferLayout.containedURL(
                        relativePath: file.relativeDestinationPath, under: location.originalsRoot) else {
                        // Nothing outside this transfer's own tree is ever removed or
                        // written, whatever the record says. Recorded as a failure so
                        // the destination cannot be reported verified.
                        manifest.files[index].destinations[location.destination.id]?.copyState = .failed
                        manifest.files[index].destinations[location.destination.id]?.verification = .failed
                        manifest.files[index].destinations[location.destination.id]?.error =
                            Self.escapingPathError(file.relativeDestinationPath)
                        try await persist(manifest, locations: locations)
                        await recordBytes(file.byteCount, .copying)
                        continue
                    }
                    if await fileSystem.exists(destination) {
                        let evidence = ConflictEvidence(
                            relativePath: file.relativeDestinationPath,
                            expectedByteCount: file.byteCount,
                            sourceChecksum: manifest.files[index].sourceChecksum,
                            currentResult: result,
                            compatibleRecord: indexes[location.destination.id]?[file.relativeDestinationPath])
                        let assessment = await classifier.assess(existingFileAt: destination, evidence: evidence,
                                                                 fileSystem: fileSystem)
                        manifest.files[index].destinations[location.destination.id]?.conflict = assessment.classification
                        if assessment.classification.isSatisfied {
                            // Skipped only because the bytes on disk were hashed and
                            // matched the source. A matching name and size alone
                            // never reaches this branch.
                            manifest.files[index].destinations[location.destination.id]?.copyState = .skipped
                            manifest.files[index].destinations[location.destination.id]?.destinationChecksum =
                                assessment.existingChecksum
                            manifest.files[index].destinations[location.destination.id]?.verification = .verified
                            manifest.files[index].destinations[location.destination.id]?.error = nil
                            // The digest came from this run's own read of the bytes
                            // on disk, so verification has nothing left to confirm.
                            readBackThisRun.insert(ReadBack(fileIndex: index, destinationID: location.destination.id))
                            // A satisfied file is part of this archive, so it carries
                            // the same dates as everything copied beside it.
                            await applyTimestamps(&manifest, fileIndex: index, location: location)
                            try await persist(manifest, locations: locations)
                            await recordBytes(file.byteCount, .copying)
                            continue
                        }
                        if assessment.classification.isReplaceable {
                            try await fileSystem.removeIncompleteFile(destination)
                        } else {
                            // Never overwritten, never renamed around.
                            manifest.files[index].destinations[location.destination.id]?.copyState = .conflicted
                            manifest.files[index].destinations[location.destination.id]?.verification = .pending
                            manifest.files[index].destinations[location.destination.id]?.error = assessment.explanation
                            conflicts.append(DestinationConflict(
                                destinationID: location.destination.id,
                                destinationLabel: location.destination.label,
                                relativePath: file.relativeDestinationPath,
                                classification: assessment.classification,
                                existingByteCount: assessment.existingByteCount,
                                explanation: assessment.explanation))
                            try await persist(manifest, locations: locations)
                            await recordBytes(file.byteCount, .copying)
                            continue
                        }
                    }
                    manifest.files[index].destinations[location.destination.id]?.copyState = .copying
                    pending.append((location, destination))
                }
                if !pending.isEmpty {
                    // Every copy about to start is recorded as in progress before its
                    // first byte lands, so recovery may remove any of them.
                    try await checkpoint(manifest, fileIndex: index, locations: locations, .beforeCopy)
                    if deferring {
                        // Still `copying` in the record: `copied` means committed,
                        // and that happens in the verification step, which also
                        // carries the dates over once the commit is in.
                        let results = try await fileSystem.copyExclusiveDeferringCommit(
                            from: source, to: pending.map(\.url), expectedSize: file.byteCount,
                            expectedChecksum: manifest.files[index].sourceChecksum, onBytes: onBytes)
                        for ((location, _), result) in zip(pending, results) {
                            switch result {
                            case .success(let copy):
                                uncommitted.append((location.destination.id, copy))
                            case .failure(let failure):
                                manifest.files[index].destinations[location.destination.id]?.copyState = .failed
                                manifest.files[index].destinations[location.destination.id]?.error = failure.description
                            }
                        }
                    } else {
                        let failures = try await fileSystem.copyExclusive(
                            from: source, to: pending.map(\.url), expectedSize: file.byteCount,
                            expectedChecksum: manifest.files[index].sourceChecksum, onBytes: onBytes)
                        for ((location, _), failure) in zip(pending, failures) {
                            if let failure {
                                manifest.files[index].destinations[location.destination.id]?.copyState = .failed
                                manifest.files[index].destinations[location.destination.id]?.error = failure
                            } else {
                                manifest.files[index].destinations[location.destination.id]?.copyState = .copied
                                await applyTimestamps(&manifest, fileIndex: index, location: location)
                            }
                        }
                    }
                    try await checkpoint(manifest, fileIndex: index, locations: locations, .afterCopy)
                }
                await completeFile(.copying)
                // Published before the last read-back starts: that read-back
                // completes the verification phase, and a verification bar must
                // never reach the end before the copy's has. A complete copy
                // phase is still not a successful transfer.
                if index == manifest.files.indices.last {
                    await flushPhase(.copying, currentRelativePath: .some(nil))
                    copyPublished = true
                }
                // The read-back of this file runs while the next one copies, so the
                // card and each destination are not left idle in turn. A conflict
                // pauses the transfer before verification, so once there is one no
                // further read-back starts.
                if overlapping {
                    try await settle(&inFlight, manifest: &manifest, locations: locations)
                    // A paused transfer reads nothing back, but a copy already
                    // written is still committed: its handle has to be closed,
                    // and its bytes are kept for the resume.
                    let handoff = uncommitted
                    uncommitted = []
                    if conflicts.isEmpty || !handoff.isEmpty {
                        inFlight = await startVerification(fileIndex: index, manifest: &manifest, locations: locations,
                                                           committing: handoff, readBack: conflicts.isEmpty)
                    }
                }
            }
            if !copyPublished { await flushPhase(.copying, currentRelativePath: .some(nil)) }
            try await settle(&inFlight, manifest: &manifest, locations: locations)
        } catch {
            // A read-back still in flight is stopped and dropped: nothing read
            // back alongside a copy that failed is recorded. Waited for, because
            // it holds handed-over copies and closes each one on its way out.
            if let inFlight {
                inFlight.task.cancel()
                Self.recordCommits(await inFlight.task.value, fileIndex: inFlight.fileIndex, manifest: &manifest)
            }
            // Never handed over, so never committed. Still `copying` in the
            // record, which is what lets recovery re-copy them.
            for (_, copy) in uncommitted { await fileSystem.abandon(copy) }
            // Waited for, not just cancelled: no read of the card may still be
            // running once the transfer has said it stopped.
            if let prefetch {
                prefetch.task.cancel()
                _ = try? await prefetch.task.value
            }
            throw error
        }
        return conflicts
    }

    private struct SourceHashPrefetch {
        let fileIndex: Int
        let task: Task<String, Error>
    }

    private static func sourceURL(_ file: ManifestFile, plan: TransferPlan) -> URL {
        URL(filePath: plan.sourceRootPath).appending(path: file.relativeSourcePath)
    }

    /// The independent read that produces the source digest every copy is
    /// verified against.
    private static func hashSource(_ file: ManifestFile, at source: URL, reader: LocalFileSystem,
                                   onBytes: @escaping LocalFileSystem.ByteHandler) async throws -> String {
        let size = try await reader.fileSize(source)
        guard size == file.byteCount else { throw FileSystemError.sourceChanged(file.relativeSourcePath) }
        return try await reader.checksum(source, expectedSize: file.byteCount, onBytes: onBytes)
    }

    // MARK: - Timestamps

    /// Carries the source's dates onto a destination copy CardVault stands
    /// behind. Deliberately non-throwing: the bytes are the product, and a date
    /// that would not write is a metadata shortfall, never a reason to fail a
    /// copy whose digest matched. Writing to the destination is not a breach of
    /// the never-touch-the-source rule — the source is still never written to.
    private func applyTimestamps(_ manifest: inout TransferManifest, fileIndex: Int, location: Location) async {
        let file = manifest.files[fileIndex]
        guard let url = TransferLayout.containedURL(relativePath: file.relativeDestinationPath,
                                                    under: location.originalsRoot) else {
            // `setAttributes` on a path out of the tree would write metadata to
            // whatever it landed on — the mounted card included.
            manifest.files[fileIndex].destinations[location.destination.id]?.timestamps = TimestampOutcome(
                creationDate: .failed, modificationDate: .failed,
                error: Self.escapingPathError(file.relativeDestinationPath))
            return
        }
        let outcome: TimestampOutcome
        do {
            outcome = try await fileSystem.applyTimestamps(
                to: url, creationDate: file.creationDate, modificationDate: file.modificationDate,
                creationDatesSupported: location.creationDatesSupported,
                tolerance: location.timestampTolerance)
        } catch {
            outcome = TimestampOutcome(creationDate: .failed, modificationDate: .failed,
                                       error: String(describing: error))
        }
        manifest.files[fileIndex].destinations[location.destination.id]?.timestamps = outcome
    }

    /// One line per destination rather than one per file. A destination that
    /// stores no creation dates at all is silent by design; only a date that was
    /// expected to stick and did not is worth telling the user about.
    private func noteTimestampShortfalls(_ manifest: inout TransferManifest, locations: [Location]) {
        for location in locations {
            let failed = manifest.files.count { $0.destinations[location.destination.id]?.timestamps?.hasFailure == true }
            guard failed > 0 else { continue }
            manifest.warnings.append(
                "\(location.destination.label): \(failed) verified \(failed == 1 ? "file" : "files") kept the copy date "
                + "instead of the original date. The copies themselves are complete and verified.")
        }
    }

    /// Stops before verification with everything already written left intact and
    /// durably recorded, so the user can resolve each conflict and resume.
    private func pause(manifest: inout TransferManifest, locations: [Location],
                       conflicts: [DestinationConflict]) async throws -> TransferOutcome {
        manifest.state = .needsAttention
        for conflict in conflicts {
            manifest.warnings.append("\(conflict.destinationLabel): \(conflict.relativePath) — \(conflict.explanation)")
        }
        try await persist(manifest, locations: locations)
        let outcomes = locations.map { location -> DestinationOutcome in
            let values = manifest.files.map { $0.destinations[location.destination.id] }
            return DestinationOutcome(id: location.destination.id, label: location.destination.label,
                                      verifiedFiles: values.count { $0?.verification == .verified },
                                      failedFiles: values.count { $0?.verification != .verified },
                                      finalURL: nil, manifestURL: location.manifestURL)
        }
        // Resuming needs the card again, so this is not the moment to eject it.
        return TransferOutcome(transferID: manifest.transferID, state: .needsAttention,
                               destinations: outcomes, safeToEject: false, conflicts: conflicts)
    }

    // MARK: - Verify

    private struct VerificationJob: Sendable {
        let destinationID: UUID
        let url: URL
        /// A copy to commit before it is read back, when the copy handed its
        /// handle over rather than committing it itself.
        var uncommitted: LocalFileSystem.UncommittedCopy? = nil
        /// The source's dates, carried onto a handed-over copy once it is
        /// committed and before it is read back: the same order as inline,
        /// and the date write's round trip leaves the copy path with it.
        var dates: DatesToApply? = nil
        var readBack = true
    }

    private struct DatesToApply: Sendable {
        let creation: Date?
        let modification: Date?
        let creationSupported: Bool
        let tolerance: TimeInterval
    }

    private struct VerificationOutcomeRecord: Sendable {
        let destinationID: UUID
        let checksum: String?
        let error: String?
        /// True when this job committed a handed-over copy, so the record also
        /// settles the copy itself.
        var committed = false
        /// Why the device would not accept the bytes. A different fact from a
        /// digest that came back wrong, and recorded as a copy failure.
        var commitFailure: String? = nil
        var timestamps: TimestampOutcome? = nil
    }

    private struct InFlightVerification {
        let fileIndex: Int
        let task: Task<[VerificationOutcomeRecord], Never>
        /// False for a commit-only step, which leaves the file's read-back for later.
        var readBack = true
    }

    private func startVerification(fileIndex: Int, manifest: inout TransferManifest, locations: [Location],
                                   committing: [(destinationID: UUID, copy: LocalFileSystem.UncommittedCopy)] = [],
                                   readBack: Bool = true) async -> InFlightVerification {
        var jobs: [VerificationJob] = []
        if readBack {
            await beginFile(manifest.files[fileIndex].relativeSourcePath, .verifying)
            jobs = await verificationJobs(fileIndex: fileIndex, manifest: &manifest, locations: locations,
                                          committing: Set(committing.map(\.destinationID)))
        }
        let file = manifest.files[fileIndex]
        for (destinationID, copy) in committing {
            let location = locations.first { $0.destination.id == destinationID }
            let dates = location.map {
                DatesToApply(creation: file.creationDate, modification: file.modificationDate,
                             creationSupported: $0.creationDatesSupported, tolerance: $0.timestampTolerance)
            }
            jobs.append(.init(destinationID: destinationID, url: copy.url, uncommitted: copy,
                              dates: dates, readBack: readBack))
        }
        let expectedSize = manifest.files[fileIndex].byteCount
        let limit = verificationConcurrency(locations: locations)
        let readers = verificationReaders
        let fallback = fileSystem
        let onBytes = byteHandler(.verifying)
        let task = Task {
            await Self.checksums(for: jobs, expectedSize: expectedSize, limit: limit,
                                 readers: readers, fallback: fallback, onBytes: onBytes)
        }
        return InFlightVerification(fileIndex: fileIndex, task: task, readBack: readBack)
    }

    private func settle(_ inFlight: inout InFlightVerification?, manifest: inout TransferManifest,
                        locations: [Location]) async throws {
        guard let current = inFlight else { return }
        let records = await withTaskCancellationHandler {
            await current.task.value
        } onCancel: {
            current.task.cancel()
        }
        inFlight = nil
        // Copy facts first, before a stop is honoured: a commit is never
        // cancelled, so one that returned really did land, and a stopped
        // transfer's record should say so exactly as an inline copy's would.
        Self.recordCommits(records, fileIndex: current.fileIndex, manifest: &manifest)
        // A read cut short by cancellation reports an error, not a mismatch,
        // and must not be kept as either.
        try Task.checkCancellation()
        guard current.readBack else { return }
        readBackDuringCopy[current.fileIndex] = records.filter { $0.commitFailure == nil }
        await completeFile(.verifying)
    }

    /// A paused transfer claims nothing verified, but a committed copy is
    /// copied, and its dates belong on it, whatever becomes of the read-back.
    private static func recordCommits(_ records: [VerificationOutcomeRecord], fileIndex: Int,
                                      manifest: inout TransferManifest) {
        for record in records where record.committed {
            if let failure = record.commitFailure {
                manifest.files[fileIndex].destinations[record.destinationID]?.copyState = .failed
                manifest.files[fileIndex].destinations[record.destinationID]?.error = failure
            } else {
                manifest.files[fileIndex].destinations[record.destinationID]?.copyState = .copied
                if let timestamps = record.timestamps {
                    manifest.files[fileIndex].destinations[record.destinationID]?.timestamps = timestamps
                }
            }
        }
    }

    private func verify(plan: TransferPlan, manifest: inout TransferManifest, locations: [Location]) async throws {
        // Continues the phase the copy already began when the two overlapped, so
        // the bar does not restart at zero.
        if aggregators[.verifying] == nil {
            beginPhase(.verifying, totalFiles: manifest.files.count, plan: plan, passes: locations.count)
        }
        let limit = verificationConcurrency(locations: locations)
        for index in manifest.files.indices where readBackDuringCopy[index] == nil {
            try Task.checkCancellation()
            let file = manifest.files[index]
            await beginFile(file.relativeSourcePath, .verifying)
            let jobs = await verificationJobs(fileIndex: index, manifest: &manifest, locations: locations)
            let records = await Self.checksums(for: jobs, expectedSize: file.byteCount, limit: limit,
                                               readers: verificationReaders, fallback: fileSystem,
                                               onBytes: byteHandler(.verifying))
            apply(records, fileIndex: index, manifest: &manifest)
            // One record per file: a result lost to an interruption here is only
            // a copy read back again on resume, never a claim made without a read.
            if !records.isEmpty {
                try await checkpoint(manifest, fileIndex: index, locations: locations, .afterVerification)
            }
            await completeFile(.verifying)
        }
        await flushPhase(.verifying, currentRelativePath: .some(nil))
    }

    private func verificationJobs(fileIndex index: Int, manifest: inout TransferManifest,
                                  locations: [Location], committing: Set<UUID> = []) async -> [VerificationJob] {
        let file = manifest.files[index]
        var jobs: [VerificationJob] = []
        // A copy being committed in the same step is read back by that job.
        for location in locations where !committing.contains(location.destination.id) {
            // `.copied` and `.skipped` both mean bytes CardVault stands
            // behind are supposed to be at this path, and both are read
            // back here. A `.skipped` file recorded by an earlier run is
            // the one case where a verified claim would otherwise rest on
            // a read this process never performed — however long ago that
            // run was, and whatever happened to the file since.
            let copyState = manifest.files[index].destinations[location.destination.id]?.copyState
            let alreadyReadBack = readBackThisRun.contains(
                ReadBack(fileIndex: index, destinationID: location.destination.id))
            guard copyState == .copied || (copyState == .skipped && !alreadyReadBack) else {
                await recordBytes(file.byteCount, .verifying)
                continue
            }
            guard let url = TransferLayout.containedURL(relativePath: file.relativeDestinationPath,
                                                        under: location.originalsRoot) else {
                manifest.files[index].destinations[location.destination.id]?.verification = .failed
                manifest.files[index].destinations[location.destination.id]?.error =
                    Self.escapingPathError(file.relativeDestinationPath)
                await recordBytes(file.byteCount, .verifying)
                continue
            }
            jobs.append(.init(destinationID: location.destination.id, url: url))
        }
        return jobs
    }

    private func apply(_ records: [VerificationOutcomeRecord], fileIndex index: Int,
                       manifest: inout TransferManifest) {
        let sourceChecksum = manifest.files[index].sourceChecksum
        for record in records {
            if let checksum = record.checksum {
                manifest.files[index].destinations[record.destinationID]?.destinationChecksum = checksum
                manifest.files[index].destinations[record.destinationID]?.verification =
                    checksum == sourceChecksum ? .verified : .mismatch
            } else {
                manifest.files[index].destinations[record.destinationID]?.verification = .failed
                manifest.files[index].destinations[record.destinationID]?.error = record.error
            }
        }
    }

    /// Reads on one device compete for the same hardware, which is the shape
    /// most likely to hurt removable media. Reads on two separate devices do
    /// not, so destinations that are provably apart are read back together.
    private func verificationConcurrency(locations: [Location]) -> Int {
        let volumes = locations.map(\.destination.volume)
        let apart = volumes.indices.allSatisfy { first in
            volumes.indices.allSatisfy { second in
                first == second || volumes[first].isOnSeparateHardware(from: volumes[second])
            }
        }
        guard apart, volumes.count > 1 else { return tuning.destinationConcurrency }
        return max(tuning.destinationConcurrency, tuning.separateDeviceConcurrency)
    }

    /// One file system actor per destination when reads overlap each other or
    /// the copy; a single shared actor would serialise the reads it is meant to
    /// overlap.
    private func makeVerificationReaders(locations: [Location]) async -> [UUID: LocalFileSystem] {
        guard tuning.overlapVerification || (verificationConcurrency(locations: locations) > 1 && locations.count > 1)
        else {
            return locations.reduce(into: [:]) { $0[$1.destination.id] = fileSystem }
        }
        var readers: [UUID: LocalFileSystem] = [:]
        for location in locations { readers[location.destination.id] = await fileSystem.makePeer() }
        return readers
    }

    private static func checksums(for jobs: [VerificationJob], expectedSize: Int64, limit: Int,
                                  readers: [UUID: LocalFileSystem], fallback: LocalFileSystem,
                                  onBytes: @escaping LocalFileSystem.ByteHandler) async -> [VerificationOutcomeRecord] {
        guard !jobs.isEmpty else { return [] }
        let limit = min(limit, jobs.count)
        guard limit > 1 else {
            var records: [VerificationOutcomeRecord] = []
            for job in jobs {
                records.append(await checksum(job: job, expectedSize: expectedSize,
                                              reader: readers[job.destinationID] ?? fallback, onBytes: onBytes))
            }
            return records
        }
        var records: [VerificationOutcomeRecord] = []
        await withTaskGroup(of: VerificationOutcomeRecord.self) { group in
            var next = jobs.startIndex
            func addTask() {
                let job = jobs[next]
                next = jobs.index(after: next)
                let reader = readers[job.destinationID] ?? fallback
                group.addTask { await checksum(job: job, expectedSize: expectedSize, reader: reader, onBytes: onBytes) }
            }
            for _ in 0..<limit { addTask() }
            while let record = await group.next() {
                records.append(record)
                if next < jobs.endIndex { addTask() }
            }
        }
        // Deterministic manifest writes regardless of completion order.
        let order = jobs.map(\.destinationID)
        return records.sorted { (order.firstIndex(of: $0.destinationID) ?? 0) < (order.firstIndex(of: $1.destinationID) ?? 0) }
    }

    private static func checksum(job: VerificationJob, expectedSize: Int64, reader: LocalFileSystem,
                                 onBytes: @escaping LocalFileSystem.ByteHandler) async -> VerificationOutcomeRecord {
        let committed = job.uncommitted != nil
        // Commit first, before anything that can be cancelled: the handle is
        // closed on every way out. Flush, then size, then read back, as inline.
        if let copy = job.uncommitted, let failure = await reader.commit(copy) {
            return .init(destinationID: job.destinationID, checksum: nil, error: nil,
                         committed: true, commitFailure: failure)
        }
        var timestamps: TimestampOutcome?
        if let dates = job.dates {
            // Never fails the copy, exactly as inline: a date is not content.
            do {
                timestamps = try await reader.applyTimestamps(
                    to: job.url, creationDate: dates.creation, modificationDate: dates.modification,
                    creationDatesSupported: dates.creationSupported, tolerance: dates.tolerance)
            } catch {
                timestamps = TimestampOutcome(creationDate: .failed, modificationDate: .failed,
                                              error: String(describing: error))
            }
        }
        guard job.readBack else {
            return .init(destinationID: job.destinationID, checksum: nil, error: nil, committed: committed,
                         timestamps: timestamps)
        }
        do {
            let size = try await reader.fileSize(job.url)
            guard size == expectedSize else { throw FileSystemError.unexpectedEndOfFile(job.url.lastPathComponent) }
            let checksum = try await reader.checksum(job.url, expectedSize: expectedSize, onBytes: onBytes)
            return .init(destinationID: job.destinationID, checksum: checksum, error: nil, committed: committed,
                         timestamps: timestamps)
        } catch {
            return .init(destinationID: job.destinationID, checksum: nil, error: String(describing: error),
                         committed: committed, timestamps: timestamps)
        }
    }

    // MARK: - Finish

    private func finish(plan: TransferPlan, manifest: inout TransferManifest,
                        locations: [Location]) async throws -> TransferOutcome {
        // Every file is counted, present in the destination's record or not: a
        // file with no entry has not been verified, and dropping it from both
        // counts would finalise a destination on a record that never mentions it.
        let destinationResults = locations.map { location -> (Location, Int, Int) in
            let values = manifest.files.map { $0.destinations[location.destination.id] }
            return (location, values.count { $0?.verification == .verified },
                    values.count { $0?.verification != .verified })
        }
        let successes = destinationResults.count { $0.2 == 0 }
        noteTimestampShortfalls(&manifest, locations: locations)
        manifest.completedAt = now()
        let outcomeState: TransferState =
            successes == locations.count ? .verified : (successes > 0 ? .partiallySuccessful : .failed)
        manifest.state = outcomeState
        if outcomeState == .verified { manifest.verifiedAt = now() }
        try await persist(manifest, locations: locations)
        beginPhase(.finalizing, totalFiles: manifest.files.count, plan: plan, passes: 1)
        await recordBytes(plan.totalBytes, .finalizing)
        await flushPhase(.finalizing, currentRelativePath: .some(nil))
        var outcomes: [DestinationOutcome] = []
        var finalized: [Location] = []
        for (location, verified, failed) in destinationResults {
            guard failed == 0 else {
                // Nothing is moved, so this destination's record stays in
                // staging — where it keeps `outcomeState`, and where recovery
                // finds it at the next launch.
                outcomes.append(.init(id: location.destination.id, label: location.destination.label,
                                      verifiedFiles: verified, failedFiles: failed, finalURL: nil,
                                      manifestURL: location.manifestURL))
                continue
            }
            try await fileSystem.move(location.stagingRoot, to: location.finalRoot)
            let finalLocation = Location(
                destination: location.destination, stagingRoot: location.finalRoot,
                originalsRoot: TransferLayout.originalsRoot(inStaging: location.finalRoot),
                manifestURL: TransferLayout.manifestURL(inStaging: location.finalRoot),
                finalRoot: location.finalRoot,
                creationDatesSupported: location.creationDatesSupported,
                timestampTolerance: location.timestampTolerance)
            finalized.append(finalLocation)
            outcomes.append(.init(id: location.destination.id, label: location.destination.label,
                                  verifiedFiles: verified, failedFiles: failed, finalURL: location.finalRoot,
                                  manifestURL: finalLocation.manifestURL))
        }
        // All source FileHandles are scoped and closed before this durable
        // transition. `.safeToEject` describes the card and is recorded only
        // where the transfer actually finished: writing it over a destination
        // that still holds a staging tree would erase the one record saying
        // that tree is unfinished, and recovery would never offer it again.
        var ejectable = manifest
        ejectable.state = .safeToEject
        try await persist(ejectable, locations: finalized)
        return TransferOutcome(transferID: plan.id, state: outcomeState,
                               destinations: outcomes, safeToEject: true)
    }
}
