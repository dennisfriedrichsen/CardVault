import CryptoKit
import Foundation

public enum FileSystemOperation: String, Sendable {
    case read, write, createDirectory, remove, move, attributes
    /// Flushing and closing a copy whose bytes are all written: the moment a
    /// share's server is asked to make them durable, and where a full or
    /// vanished device can still refuse them.
    case commit
}

/// Why an injected fault stopped an operation. Each kind names a failure the
/// hardware really produces, so a test reproduces a situation rather than a
/// generic error.
public enum FaultKind: String, Sendable, Equatable {
    case generic
    /// The volume went away mid-operation: a card pulled, a cable knocked out.
    case disconnected
    /// The file, or the directory holding it, stopped being readable or writable.
    case permissionDenied
    /// The destination ran out of space.
    case deviceFull
}

public enum FileSystemError: Error, Equatable, Sendable {
    case injected(FileSystemOperation, String)
    case disconnected(FileSystemOperation, String)
    case permissionDenied(FileSystemOperation, String)
    case destinationFull(String)
    /// The read ended before the file did, with nothing reported about why.
    case shortRead(String, bytesRead: Int64)
    /// Fewer bytes reached the destination than the source held.
    case shortWrite(String, bytesWritten: Int64)
    case unexpectedEndOfFile(String)
    case existingConflict(String)
    case sourceChanged(String)
    /// The destination's format caps file size below what the source file needs.
    /// Preflight blocks this before any copying starts; reaching it at runtime
    /// means the destination changed after preflight ran.
    case fileTooLargeForFormat(String, byteCount: Int64)
}

/// These reach the user through `localizedDescription`, so every case says what
/// happened in a sentence. Without this a failure renders as "FileSystemError
/// error 7", which tells the user nothing about whether their files are safe.
extension FileSystemError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .injected(let operation, let name):
            "A simulated \(operation) fault stopped work on \(name)"
        case .disconnected(let operation, let name):
            "The volume disconnected during \(operation) of \(name)"
        case .permissionDenied(let operation, let name):
            "CardVault was not allowed to \(operation) \(name)"
        case .destinationFull(let name):
            "The destination ran out of space writing \(name)"
        case .shortRead(let name, let bytesRead):
            "Reading \(name) ended early after \(bytesRead.formatted(.byteCount(style: .file)))"
        case .shortWrite(let name, let bytesWritten):
            "Writing \(name) ended early after \(bytesWritten.formatted(.byteCount(style: .file)))"
        case .unexpectedEndOfFile(let name):
            "\(name) ended sooner than its recorded size"
        case .existingConflict(let path):
            "\(path) already exists, and CardVault never overwrites existing content"
        case .sourceChanged(let name):
            "\(name) changed on the card while it was being read"
        case .fileTooLargeForFormat(let name, let byteCount):
            "\(name) is \(byteCount.formatted(.byteCount(style: .file))), which is larger than the destination's format can store in one file"
        }
    }
}

extension FaultKind {
    func error(operation: FileSystemOperation, url: URL) -> FileSystemError {
        switch self {
        case .generic: .injected(operation, url.lastPathComponent)
        case .disconnected: .disconnected(operation, url.lastPathComponent)
        case .permissionDenied: .permissionDenied(operation, url.lastPathComponent)
        case .deviceFull: .destinationFull(url.lastPathComponent)
        }
    }
}

/// A fault that lets an operation start and then stops it partway.
public struct InjectedFault: Sendable {
    /// Bytes the operation may move before it stops.
    public let byteLimit: Int64
    /// What to raise once the limit is reached. Nil stops silently, the way a
    /// short read or a short write does.
    public let kind: FaultKind?
}

public actor FaultInjector {
    /// What a matched rule does. Every effect is deterministic: no timing, no
    /// randomness, and no dependence on the speed of the drive underneath.
    public enum Effect: Sendable {
        /// Raise before a single byte moves.
        case fail(FaultKind)
        /// Let `afterBytes` bytes through, then stop. A nil kind is a silently
        /// short read or write; a kind is a device that says why it stopped.
        case stop(afterBytes: Int64, reporting: FaultKind?)
        /// Run at the operation boundary and let the operation proceed. Used to
        /// change a file underneath the transfer, to open a sleep/wake gap, or
        /// to let a test cancel at a known point.
        case interpose(@Sendable () async -> Void)
    }

    public struct Rule: Sendable {
        public let operation: FileSystemOperation
        public let pathContains: String?
        public var remainingPasses: Int
        public let effect: Effect
        /// A repeating rule is a condition rather than an event: a volume that
        /// is gone stays gone for every operation that follows.
        public let repeats: Bool

        public init(_ operation: FileSystemOperation, pathContains: String? = nil, after passes: Int = 0,
                    effect: Effect = .fail(.generic), repeats: Bool = false) {
            self.operation = operation
            self.pathContains = pathContains
            self.remainingPasses = passes
            self.effect = effect
            self.repeats = repeats
        }
    }

    private var rules: [Rule]
    public init(rules: [Rule] = []) { self.rules = rules }

    /// Returns a byte budget when the matched rule stops the operation partway,
    /// and nil when the operation may run to completion.
    @discardableResult
    public func check(_ operation: FileSystemOperation, url: URL) async throws -> InjectedFault? {
        guard let index = rules.firstIndex(where: {
            $0.operation == operation && ($0.pathContains.map { url.path.contains($0) } ?? true)
        }) else { return nil }
        if rules[index].remainingPasses > 0 {
            rules[index].remainingPasses -= 1
            return nil
        }
        let rule = rules[index]
        if !rule.repeats { rules.remove(at: index) }
        switch rule.effect {
        case .fail(let kind):
            throw kind.error(operation: operation, url: url)
        case .stop(let bytes, let kind):
            return InjectedFault(byteLimit: bytes, kind: kind)
        case .interpose(let body):
            await body()
            return nil
        }
    }
}

public actor LocalFileSystem {
    /// Reports incremental processed bytes while a read or write is in flight.
    /// Handlers are expected to aggregate cheaply; they must never do UI work.
    public typealias ByteHandler = @Sendable (Int64) async -> Void

    private let injector: FaultInjector?
    private let chunkBytes: Int
    private let keepNetworkCopiesOutOfCache: Bool
    private let fileManager = FileManager()

    /// `keepNetworkCopiesOutOfCache` is what makes a network copy's read-back
    /// reach the server. Turning it off reverts to hinting local destinations
    /// only, which is what shipped before #108 and is kept so
    /// `ProgressBenchmark.measureNetworkCacheHint` can still price the
    /// difference; nothing in the app passes false.
    public init(injector: FaultInjector? = nil, chunkBytes: Int = TransferTuning.default.chunkBytes,
                keepNetworkCopiesOutOfCache: Bool = true) {
        self.injector = injector
        self.chunkBytes = max(4096, chunkBytes)
        self.keepNetworkCopiesOutOfCache = keepNetworkCopiesOutOfCache
    }

    /// Creates an independent file system actor that shares this one's fault
    /// injector and chunk size. Bounded-concurrency work needs separate actors
    /// because a single `LocalFileSystem` serialises every operation.
    public func makePeer() -> LocalFileSystem {
        LocalFileSystem(injector: injector, chunkBytes: chunkBytes,
                        keepNetworkCopiesOutOfCache: keepNetworkCopiesOutOfCache)
    }

    public func exists(_ url: URL) -> Bool { fileManager.fileExists(atPath: url.path) }

    public func createDirectory(_ url: URL) async throws {
        try await injector?.check(.createDirectory, url: url)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func removeIncompleteFile(_ url: URL) async throws {
        try await injector?.check(.remove, url: url)
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    public func fileSize(_ url: URL) async throws -> Int64 {
        try await injector?.check(.attributes, url: url)
        // Resource values are cached per URL instance. The size check after a
        // copy is only worth anything if it asks the file system, so an answer
        // cached while a partial file was at this path must not be the one read.
        var url = url
        url.removeAllCachedResourceValues()
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    public func checksum(_ url: URL, expectedSize: Int64? = nil,
                         onBytes: ByteHandler? = nil) async throws -> String {
        let fault = try await injector?.check(.read, url: url) ?? nil
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var bytesRead: Int64 = 0
        var stoppedShort = false
        while true {
            try Task.checkCancellation()
            var limit = chunkBytes
            if let fault {
                let remaining = fault.byteLimit - bytesRead
                guard remaining > 0 else { stoppedShort = true; break }
                limit = min(limit, Int(remaining))
            }
            guard let data = try handle.read(upToCount: limit), !data.isEmpty else { break }
            bytesRead += Int64(data.count)
            hash.update(data: data)
            await onBytes?(Int64(data.count))
        }
        // A digest over part of a file is worse than no digest at all, so a
        // truncated read never returns one.
        if stoppedShort {
            throw fault?.kind?.error(operation: .read, url: url)
                ?? FileSystemError.shortRead(url.lastPathComponent, bytesRead: bytesRead)
        }
        if let expectedSize, bytesRead != expectedSize {
            throw FileSystemError.sourceChanged(url.lastPathComponent)
        }
        return Self.hex(hash.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// A copy whose bytes are all written and whose handle is still open, handed
    /// from the copy to the verification step to commit. Ownership moves with
    /// it: exactly one holder at a time, and that holder must pass it to
    /// `commit` or `abandon`, which is why this is unchecked rather than shared.
    public struct UncommittedCopy: @unchecked Sendable {
        public let url: URL
        fileprivate let handle: FileHandle
        fileprivate let written: Int64
        fileprivate let expectedSize: Int64
        fileprivate let source: URL
    }

    /// One destination of a fanned-out copy, open for writing. The file was
    /// created by this copy, which is what makes removing it on failure safe.
    private struct OpenCopy {
        let slot: Int
        let url: URL
        let handle: FileHandle
        let fault: InjectedFault?
        var written: Int64 = 0
    }

    /// Copies one source file to every destination from a single read of it.
    /// The card is read once per file however many copies it feeds, so a
    /// second destination costs its own write time and not another pass over
    /// removable media — on a network mount, the slow half of the work.
    ///
    /// Returns one entry per destination, in order: nil for a copy that was
    /// written, flushed and sized, otherwise why it was not. A destination's
    /// failure is its own — its partial file is removed and the others carry
    /// on — so a verified primary never depends on a backup, or the reverse.
    /// A source that cannot be read, or that reads back differently from the
    /// hashing pass that produced `expectedChecksum`, fails every destination:
    /// none of them then holds what the card holds. Only cancellation throws.
    public func copyExclusive(from source: URL, to destinations: [URL], expectedSize: Int64,
                              expectedChecksum: String? = nil,
                              onBytes: ByteHandler? = nil) async throws -> [String?] {
        let results = try await fanOutCopy(from: source, to: destinations, expectedSize: expectedSize,
                                           expectedChecksum: expectedChecksum, deferCommit: false, onBytes: onBytes)
        return results.map { if case .failure(let reason) = $0 { reason.description } else { nil } }
    }

    /// `copyExclusive` without the commit: each copy that was fully written
    /// comes back still open, for `commit` to flush, close and size-check
    /// later. Everything up to that point is identical, including discarding
    /// every copy when the source reads back differently from its hash.
    public func copyExclusiveDeferringCommit(from source: URL, to destinations: [URL], expectedSize: Int64,
                                             expectedChecksum: String? = nil,
                                             onBytes: ByteHandler? = nil) async throws
        -> [Result<UncommittedCopy, CopyFailure>] {
        try await fanOutCopy(from: source, to: destinations, expectedSize: expectedSize,
                             expectedChecksum: expectedChecksum, deferCommit: true, onBytes: onBytes)
            .map { $0.map { $0! } }
    }

    /// Why one destination's copy did not happen, already in the words the
    /// manifest records.
    public struct CopyFailure: Error, Sendable, CustomStringConvertible {
        public let description: String
    }

    /// Flushes, closes and size-checks a copy handed over by
    /// `copyExclusiveDeferringCommit`. Returns nil once the device has accepted
    /// the bytes, and otherwise why not, with the partial file removed: it was
    /// created by this copy, and the record still marks it in progress.
    ///
    /// Never cancellable, and never checks for a stop. A handle has to be
    /// closed on every way out, a stop included, and a commit already under way
    /// is the device's to finish.
    public func commit(_ copy: UncommittedCopy) async -> String? {
        do {
            try await injector?.check(.commit, url: copy.url)
            try copy.handle.synchronize()
            try copy.handle.close()
            guard copy.written == copy.expectedSize else {
                throw FileSystemError.shortWrite(copy.url.lastPathComponent, bytesWritten: copy.written)
            }
            return nil
        } catch {
            try? copy.handle.close()
            try? fileManager.removeItem(at: copy.url)
            return Self.describe(error, copying: copy.source, expectedSize: copy.expectedSize)
        }
    }

    /// Closes a handed-over copy that will never be committed, because the
    /// transfer stopped before its turn came. The file is left where it is:
    /// the record marks it in progress, which is what lets recovery remove and
    /// re-copy it, and nothing here can say whether its bytes reached the device.
    public func abandon(_ copy: UncommittedCopy) {
        try? copy.handle.close()
    }

    private func fanOutCopy(from source: URL, to destinations: [URL], expectedSize: Int64,
                            expectedChecksum: String?, deferCommit: Bool,
                            onBytes: ByteHandler?) async throws -> [Result<UncommittedCopy?, CopyFailure>] {
        var failures = [String?](repeating: nil, count: destinations.count)
        var handedOff = [UncommittedCopy?](repeating: nil, count: destinations.count)
        func results() -> [Result<UncommittedCopy?, CopyFailure>] {
            zip(failures, handedOff).map { failure, open in
                failure.map { .failure(CopyFailure(description: $0)) } ?? .success(open)
            }
        }
        let readFault: InjectedFault?
        do { readFault = try await injector?.check(.read, url: source) ?? nil } catch {
            failures = failures.map { _ in Self.describe(error, copying: source, expectedSize: expectedSize) }
            return results()
        }
        var outputs: [OpenCopy] = []
        for (slot, destination) in destinations.enumerated() {
            var created = false
            do {
                let fault = try await injector?.check(.write, url: destination) ?? nil
                guard !fileManager.fileExists(atPath: destination.path) else {
                    throw FileSystemError.existingConflict(destination.path)
                }
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                guard fileManager.createFile(atPath: destination.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                created = true
                let handle = try FileHandle(forWritingTo: destination)
                Self.keepOutOfCache(handle.fileDescriptor, includingNetwork: keepNetworkCopiesOutOfCache)
                outputs.append(OpenCopy(slot: slot, url: destination, handle: handle, fault: fault))
            } catch {
                // Content this copy did not create is never removed.
                if created { try? fileManager.removeItem(at: destination) }
                failures[slot] = Self.describe(error, copying: source, expectedSize: expectedSize)
            }
        }

        func discard(_ output: OpenCopy, because error: Error) {
            try? output.handle.close()
            try? fileManager.removeItem(at: output.url)
            failures[output.slot] = Self.describe(error, copying: source, expectedSize: expectedSize)
        }

        guard !outputs.isEmpty else { return results() }
        var hash = SHA256()
        var bytesRead: Int64 = 0
        var sourceFailure: Error?
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            while !outputs.isEmpty {
                try Task.checkCancellation()
                var limit = chunkBytes
                if let readFault {
                    let remaining = readFault.byteLimit - bytesRead
                    guard remaining > 0 else {
                        sourceFailure = readFault.kind?.error(operation: .read, url: source)
                            ?? FileSystemError.shortRead(source.lastPathComponent, bytesRead: bytesRead)
                        break
                    }
                    limit = min(limit, Int(remaining))
                }
                guard let data = try input.read(upToCount: limit), !data.isEmpty else { break }
                bytesRead += Int64(data.count)
                hash.update(data: data)
                var index = outputs.startIndex
                while index < outputs.endIndex {
                    do {
                        try Self.write(data, to: &outputs[index])
                        await onBytes?(Int64(data.count))
                        index += 1
                    } catch {
                        discard(outputs.remove(at: index), because: error)
                    }
                }
            }
        } catch is CancellationError {
            for output in outputs { discard(output, because: CancellationError()) }
            throw CancellationError()
        } catch {
            sourceFailure = error
        }

        if sourceFailure == nil, !outputs.isEmpty {
            if bytesRead != expectedSize {
                sourceFailure = FileSystemError.sourceChanged(source.lastPathComponent)
            } else if let expectedChecksum, Self.hex(hash.finalize()) != expectedChecksum {
                // The copy's own read disagrees with the hashing read before it:
                // the card changed, or the reader returned different bytes the
                // second time. Either way the source digest no longer describes
                // what was written, and verification would compare against it.
                sourceFailure = FileSystemError.sourceChanged(source.lastPathComponent)
            }
        }
        for output in outputs {
            if let sourceFailure { discard(output, because: sourceFailure); continue }
            if deferCommit {
                handedOff[output.slot] = UncommittedCopy(url: output.url, handle: output.handle,
                                                         written: output.written, expectedSize: expectedSize,
                                                         source: source)
                continue
            }
            do {
                try await injector?.check(.commit, url: output.url)
                try output.handle.synchronize()
                try output.handle.close()
                guard output.written == expectedSize else {
                    throw FileSystemError.shortWrite(output.url.lastPathComponent, bytesWritten: output.written)
                }
            } catch {
                discard(output, because: error)
            }
        }
        return results()
    }

    /// Verification must read a copy back from the thing that stores it. A page
    /// this write leaves in the unified buffer cache would answer that read from
    /// memory instead, which proves the kernel holds the right bytes, not the
    /// disk. Measured on an 8 GB Mac: every fresh copy was fully resident, and
    /// F_NOCACHE writes left none resident while costing nothing at card-reader
    /// speeds.
    ///
    /// This used to be local mounts only, on the grounds that reopening the file
    /// is what reaches the server on NFS and SMB. That was never measured and is
    /// false: the client answered the read-back from its own page cache for an
    /// unpredictable share of each transfer, so a corruption in transit that left
    /// those pages intact would have been reported as a match
    /// (`Docs/network-destinations.md`). The hint is set on every destination
    /// now. On a share it costs nothing on the copy, and about 9% on the transfer
    /// over NFS and 32% over SMB (`Docs/progress-performance.md`). NFS hides most
    /// of it behind the next file's copy; SMB had been answering every read-back
    /// from memory, so there the whole read-back is new work.
    ///
    /// Best effort in two senses: a refused hint leaves a copy as trustworthy as
    /// it was before this existed, and reaching the server is still weaker than
    /// reaching a local device, since the server may answer out of its own cache.
    private static func keepOutOfCache(_ descriptor: Int32, includingNetwork: Bool) {
        guard !includingNetwork else {
            _ = fcntl(descriptor, F_NOCACHE, 1)
            return
        }
        var mount = statfs()
        guard fstatfs(descriptor, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else { return }
        _ = fcntl(descriptor, F_NOCACHE, 1)
    }

    /// Writes one chunk, honouring an injected byte budget the way a device
    /// that fills up or goes away partway through does.
    private static func write(_ data: Data, to output: inout OpenCopy) throws {
        if let fault = output.fault {
            let remaining = fault.byteLimit - output.written
            if remaining < Int64(data.count) {
                if remaining > 0 {
                    try output.handle.write(contentsOf: data.prefix(Int(remaining)))
                    output.written += remaining
                }
                throw fault.kind?.error(operation: .write, url: output.url)
                    ?? FileSystemError.shortWrite(output.url.lastPathComponent, bytesWritten: output.written)
            }
        }
        try output.handle.write(contentsOf: data)
        output.written += Int64(data.count)
    }

    private static func describe(_ error: Error, copying source: URL, expectedSize: Int64) -> String {
        String(describing: named(error, copying: source, expectedSize: expectedSize))
    }

    /// Whether this file system stores a creation date at all, measured by
    /// writing one and reading it back. Asked once per destination: NFS accepts
    /// the write, reports success, and keeps a zero birth time forever, and that
    /// is a property of the mount rather than of any one file.
    public func supportsCreationDates(in directory: URL) async -> Bool {
        let probe = directory.appending(path: ".cardvault-timestamp-probe-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: probe) }
        guard fileManager.createFile(atPath: probe.path, contents: nil) else { return false }
        // A date far from both the epoch and now, so a file system that silently
        // keeps zero or the current time cannot pass by coincidence.
        let reference = Date(timeIntervalSince1970: 1_000_000_000)
        do {
            try fileManager.setAttributes([.creationDate: reference], ofItemAtPath: probe.path)
            let values = try URL(filePath: probe.path).resourceValues(forKeys: [.creationDateKey])
            guard let readBack = values.creationDate else { return false }
            return abs(readBack.timeIntervalSince(reference)) <= TimestampTolerance.fatGranularity
        } catch {
            return false
        }
    }

    /// Carries the source's dates onto a destination copy and confirms them by
    /// reading them back. This never removes or rewrites the file: a date that
    /// will not stick is reported in the returned outcome, and the caller is
    /// expected to keep the verified bytes exactly as they are.
    public func applyTimestamps(to url: URL, creationDate: Date?, modificationDate: Date?,
                                creationDatesSupported: Bool,
                                tolerance: TimeInterval) async throws -> TimestampOutcome {
        try await injector?.check(.attributes, url: url)
        var outcome = TimestampOutcome()
        var failure: Error?

        if creationDate == nil {
            outcome.creationDate = .unrecorded
        } else if !creationDatesSupported {
            outcome.creationDate = .unsupported
        }
        if modificationDate == nil { outcome.modificationDate = .unrecorded }

        // Both dates in one request where both are wanted: on a share each
        // separate write is its own round trip. A refusal falls through to the
        // per-date path below, which costs an extra round trip only when the
        // destination was going to refuse anyway.
        var wroteTogether = false
        if outcome.creationDate == .pending, outcome.modificationDate == .pending,
           let creationDate, let modificationDate {
            wroteTogether = Self.setBothDates(path: url.path,
                                              creation: creationDate, modification: modificationDate)
        }

        // Creation first, so that a file system which touches the modification
        // time as a side effect of the birth-time write cannot undo the date
        // that actually matters.
        if !wroteTogether {
            if outcome.creationDate == .pending, let creationDate {
                do { try fileManager.setAttributes([.creationDate: creationDate], ofItemAtPath: url.path) }
                catch { outcome.creationDate = .failed; failure = error }
            }
            if outcome.modificationDate == .pending, let modificationDate {
                do { try fileManager.setAttributes([.modificationDate: modificationDate], ofItemAtPath: url.path) }
                catch { outcome.modificationDate = .failed; failure = error }
            }
        }

        // Read back from a fresh URL: resource values are cached per instance,
        // and a cached answer would confirm nothing.
        let values = try? URL(filePath: url.path)
            .resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        if outcome.creationDate == .pending, let creationDate {
            outcome.creationDate = agrees(values?.creationDate, creationDate, tolerance) ? .applied : .failed
        }
        if outcome.modificationDate == .pending, let modificationDate {
            outcome.modificationDate = agrees(values?.contentModificationDate, modificationDate, tolerance)
                ? .applied : .failed
        }
        if outcome.hasFailure, let failure { outcome.error = String(describing: failure) }
        return outcome
    }

    /// Both dates in a single `setattrlist(2)`. `FileManager.setAttributes` takes
    /// one date per call and issues one request per call, which on a network
    /// destination is a round trip per date: 18.9–20.0 ms per file against an
    /// SMB share where this costs 14.2–14.8 ms (`Docs/progress-performance.md`). It also
    /// retires the ordering hazard the per-date path has to work around, since
    /// the kernel applies both times in one operation and neither can disturb
    /// the other.
    ///
    /// Returns false when the call was refused, leaving the caller to retry one
    /// date at a time: a combined refusal says nothing about *which* date the
    /// destination would not take, and `TimestampOutcome` promises that
    /// attribution per date.
    private static func setBothDates(path: String, creation: Date, modification: Date) -> Bool {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        // The buffer is read in bitmap order, and ATTR_CMN_CRTIME precedes
        // ATTR_CMN_MODTIME, so the creation time is the first field below.
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_MODTIME)
        var times = (timeValue(creation), timeValue(modification))
        return withUnsafeMutableBytes(of: &times) { buffer in
            setattrlist(path, &list, buffer.baseAddress, buffer.count, 0) == 0
        }
    }

    /// `setattrlist` takes whole nanoseconds, so the sub-second part of a time
    /// the card actually recorded has to be carried across rather than truncated
    /// to the second.
    private static func timeValue(_ date: Date) -> timespec {
        let seconds = date.timeIntervalSince1970
        let whole = floor(seconds)
        let nanoseconds = ((seconds - whole) * 1_000_000_000).rounded()
        return timespec(tv_sec: Int(whole), tv_nsec: min(Int(nanoseconds), 999_999_999))
    }

    private func agrees(_ readBack: Date?, _ expected: Date, _ tolerance: TimeInterval) -> Bool {
        guard let readBack else { return false }
        return abs(readBack.timeIntervalSince(expected)) <= tolerance
    }

    /// `EFBIG` is the destination format refusing the file's size outright — FAT
    /// cannot hold 4 GiB or more — and it arrives as a bare POSIX error, which
    /// would surface to the user as "File too large" with nothing said about the
    /// destination being the cause. Preflight blocks this case, so reaching it
    /// means the destination changed underneath us; it still has to explain
    /// itself when it does.
    private static func named(_ error: Error, copying source: URL, expectedSize: Int64) -> Error {
        guard posixCode(of: error) == EFBIG else { return error }
        return FileSystemError.fileTooLargeForFormat(source.lastPathComponent, byteCount: expectedSize)
    }

    private static func posixCode(of error: Error) -> Int32? {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return Int32(nsError.code) }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain { return Int32(underlying.code) }
        return nil
    }

    public func move(_ source: URL, to destination: URL) async throws {
        try await injector?.check(.move, url: source)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw FileSystemError.existingConflict(destination.path)
        }
        try fileManager.moveItem(at: source, to: destination)
    }
}
