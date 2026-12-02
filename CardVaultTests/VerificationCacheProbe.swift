import CardVaultCore
import Darwin
import Foundation
import Testing

/// Measures whether reading a destination copy back for verification reaches the
/// device or is answered from the unified buffer cache. A read served from cache
/// proves the kernel holds the right bytes, not that the media does.
///
/// Opt-in: copies real files with `LocalFileSystem`, the coordinator's own I/O path.
///
///     CARDVAULT_CACHE_PROBE_SOURCE=/Volumes/CARD/DCIM/100EOSR7 \
///     CARDVAULT_CACHE_PROBE_DEST=/Volumes/Drive \
///     CARDVAULT_CACHE_PROBE_BYTES=6000000000 \
///     swift test --disable-sandbox --filter VerificationCacheProbe
@Suite("Verification cache residency probe",
       .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_CACHE_PROBE_DEST"] != nil),
       .serialized)
struct VerificationCacheProbe {
    @Test func residencyAtVerification() async throws {
        let env = ProcessInfo.processInfo.environment
        let sourceRoot = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_SOURCE"]), directoryHint: .isDirectory)
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_DEST"]), directoryHint: .isDirectory)
        let budget = Int64(env["CARDVAULT_CACHE_PROBE_BYTES"] ?? "") ?? 6_000_000_000

        let candidates = try FileManager.default.contentsOfDirectory(
            at: sourceRoot, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var sources: [(url: URL, size: Int64)] = []
        var total: Int64 = 0
        for url in candidates where total < budget {
            let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard size > 0 else { continue }
            sources.append((url, size))
            total += size
        }
        try #require(!sources.isEmpty)

        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        let fs = LocalFileSystem()
        let mem = ProcessInfo.processInfo.physicalMemory
        print("probe: \(sources.count) files, \(mb(total)) MB, RAM \(mb(Int64(mem))) MB, dest \(destParent.path)")

        // Copy phase, exactly as the coordinator does it: hash pass, then copy.
        var checksums: [String] = []
        var postCopyResidency: [Double] = []
        let copyStart = Date()
        for (index, source) in sources.enumerated() {
            let sum = try await fs.checksum(source.url, expectedSize: source.size)
            let target = dest.appending(path: source.url.lastPathComponent)
            let failures = try await fs.copyExclusive(from: source.url, to: [target], expectedSize: source.size,
                                                      expectedChecksum: sum)
            try #require(failures == [nil], "copy failed: \(String(describing: failures))")
            checksums.append(sum)
            postCopyResidency.append(try residency(target))
            if index % 50 == 0 { print("probe: copied \(index + 1)/\(sources.count)") }
        }
        let copySeconds = Date().timeIntervalSince(copyStart)
        print("probe: copy phase \(fmt(copySeconds)) s, \(fmt(Double(total) / 1e6 / copySeconds)) MB/s of photos")

        // Verify phase, in the coordinator's order: residency just before each read-back.
        var rows: [(name: String, size: Int64, resident: Double, mbps: Double)] = []
        for (index, source) in sources.enumerated() {
            let target = dest.appending(path: source.url.lastPathComponent)
            let resident = try residency(target)
            let start = Date()
            let sum = try await fs.checksum(target, expectedSize: source.size)
            let seconds = Date().timeIntervalSince(start)
            #expect(sum == checksums[index])
            rows.append((source.url.lastPathComponent, source.size, resident, Double(source.size) / 1e6 / seconds))
        }

        // Cold baseline: a file written with F_NOCACHE, then checked for residency and read.
        let coldSource = sources[sources.count / 2]
        let coldTarget = dest.appending(path: "nocache-" + coldSource.url.lastPathComponent)
        try writeNoCache(from: coldSource.url, to: coldTarget)
        let coldResidency = try residency(coldTarget)
        let coldStart = Date()
        _ = try await fs.checksum(coldTarget, expectedSize: coldSource.size)
        let coldMBps = Double(coldSource.size) / 1e6 / Date().timeIntervalSince(coldStart)

        // Does F_NOCACHE on the read side bypass pages that are already resident?
        let warm = rows.last!
        let warmURL = dest.appending(path: warm.name)
        let warmBefore = try residency(warmURL)
        let ncStart = Date()
        try readNoCache(warmURL)
        let ncMBps = Double(warm.size) / 1e6 / Date().timeIntervalSince(ncStart)

        print("\nprobe: post-copy residency (what a pipelined verify would see)")
        print("probe:   mean \(pct(mean(postCopyResidency))), min \(pct(postCopyResidency.min()!))")
        print("\nprobe: verify phase, in order (deciles of the transfer)")
        print("probe:   decile  files  resident  read MB/s (median)")
        let decile = max(1, rows.count / 10)
        for start in stride(from: 0, to: rows.count, by: decile) {
            let slice = Array(rows[start..<min(start + decile, rows.count)])
            let res = slice.map(\.resident)
            let speeds = slice.map(\.mbps).sorted()
            print("probe:   \(String(format: "%5d", start / decile + 1))  \(String(format: "%5d", slice.count))  "
                  + "\(String(format: "%8s", (pct(mean(res)) as NSString).utf8String!))  \(fmt(speeds[speeds.count / 2]))")
        }
        let cachedBytes = rows.reduce(0.0) { $0 + Double($1.size) * $1.resident }
        print("\nprobe: bytes verified from cache: \(pct(cachedBytes / Double(total)))")
        print("probe: cold baseline (F_NOCACHE write): residency \(pct(coldResidency)), read \(fmt(coldMBps)) MB/s")
        print("probe: F_NOCACHE read of a \(pct(warmBefore))-resident file: \(fmt(ncMBps)) MB/s")
    }
}

/// Fraction of a file's pages resident in memory, from mincore over a mapping
/// that is never touched, so measuring does not fault anything in.
func residency(_ url: URL) throws -> Double {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_size > 0 else { return 0 }
    let length = Int(st.st_size)
    guard let map = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else {
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    defer { munmap(map, length) }
    let page = Int(getpagesize())
    let pages = (length + page - 1) / page
    var vec = [CChar](repeating: 0, count: pages)
    guard mincore(map, length, &vec) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    return Double(vec.count { $0 & CChar(MINCORE_INCORE) != 0 }) / Double(pages)
}

private func writeNoCache(from source: URL, to target: URL) throws {
    let input = open(source.path, O_RDONLY)
    let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard input >= 0, output >= 0 else { throw POSIXError(.EIO) }
    defer { close(input); close(output) }
    _ = fcntl(output, F_NOCACHE, 1)
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while true {
        let n = read(input, &buffer, buffer.count)
        guard n > 0 else { break }
        guard write(output, buffer, n) == n else { throw POSIXError(.EIO) }
    }
    fsync(output)
}

private func readNoCache(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    _ = fcntl(fd, F_NOCACHE, 1)
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while read(fd, &buffer, buffer.count) > 0 {}
}

/// Right-aligns a column without pushing a String through `%s`, which the type
/// checker struggles with once several are interpolated in one expression.
private func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
}

private func mean(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
private func mb(_ bytes: Int64) -> Int64 { bytes / 1_000_000 }
private func fmt(_ value: Double) -> String { String(format: "%.1f", value) }
private func pct(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }

extension VerificationCacheProbe {
    /// How long a freshly copied file stays resident, sampled over time with nothing else running.
    @Test func residencyDecay() async throws {
        let env = ProcessInfo.processInfo.environment
        let sourceRoot = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_SOURCE"]), directoryHint: .isDirectory)
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_DEST"]), directoryHint: .isDirectory)
        let source = try FileManager.default.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "CR3" }.sorted { $0.lastPathComponent < $1.lastPathComponent }[40]
        let size = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }
        let fs = LocalFileSystem()
        let target = dest.appending(path: source.lastPathComponent)
        _ = try await fs.copyExclusive(from: source, to: [target], expectedSize: size)
        let start = Date()
        var line = "probe: decay \(mb(size)) MB file:"
        for wait in [0.0, 0.5, 1, 2, 4, 8, 16, 30] {
            let elapsed = Date().timeIntervalSince(start)
            if wait > elapsed { try await Task.sleep(for: .seconds(wait - elapsed)) }
            line += " t=\(fmt(wait))s \(pct(try residency(target)))"
        }
        print(line)
        let readStart = Date()
        _ = try await fs.checksum(target, expectedSize: size)
        print("probe: decay read-back after 30 s: \(fmt(Double(size) / 1e6 / Date().timeIntervalSince(readStart))) MB/s, "
              + "residency after read \(pct(try residency(target)))")
    }
}

private enum WriteMode: String, CaseIterable, Sendable {
    case cached = "cached"
    case noCache = "F_NOCACHE"
    case noCacheAligned = "F_NOCACHE, aligned"
}

/// Copies the way `copyExclusive` does — 1 MiB reads through FileHandle, a write
/// per chunk, synchronize, close — differing only in how the output is opened.
private func probeCopy(from source: URL, to target: URL, mode: WriteMode) throws {
    guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw POSIXError(.EEXIST) }
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    switch mode {
    case .cached, .noCache:
        let output = try FileHandle(forWritingTo: target)
        if mode == .noCache { _ = fcntl(output.fileDescriptor, F_NOCACHE, 1) }
        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty { try output.write(contentsOf: data) }
        try output.synchronize()
        try output.close()
    case .noCacheAligned:
        let fd = open(target.path, O_WRONLY)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var raw: UnsafeMutableRawPointer?
        posix_memalign(&raw, 16384, 1 << 20)
        defer { free(raw) }
        while true {
            let n = read(input.fileDescriptor, raw, 1 << 20)
            guard n > 0 else { break }
            guard write(fd, raw, n) == n else { throw POSIXError(.EIO) }
        }
        fsync(fd)
    }
}

extension VerificationCacheProbe {
    /// What F_NOCACHE costs a copy. Each mode copies its own slice of the card,
    /// so no mode benefits from source pages another mode left in cache; the
    /// slices rotate between rounds so no mode always gets the same files.
    @Test func noCacheWriteCost() async throws {
        let env = ProcessInfo.processInfo.environment
        let sourceRoot = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_SOURCE"]), directoryHint: .isDirectory)
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_DEST"]), directoryHint: .isDirectory)
        let sliceBudget = Int64(env["CARDVAULT_CACHE_PROBE_BYTES"] ?? "") ?? 1_000_000_000
        let rounds = Int(env["CARDVAULT_CACHE_PROBE_ROUNDS"] ?? "") ?? 2
        let modes = WriteMode.allCases

        var all = try FileManager.default.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: [.fileSizeKey])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        // Skip what earlier probes read, so every slice starts cold.
        all = Array(all.dropFirst(Int(env["CARDVAULT_CACHE_PROBE_SKIP"] ?? "") ?? 400))
        var slices: [[(URL, Int64)]] = []
        var cursor = all.startIndex
        for _ in 0..<(modes.count * rounds) {
            var slice: [(URL, Int64)] = []
            var bytes: Int64 = 0
            while bytes < sliceBudget, cursor < all.endIndex {
                let size = Int64(try all[cursor].resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                slice.append((all[cursor], size)); bytes += size; cursor += 1
            }
            try #require(bytes >= sliceBudget, "card has too few files for \(modes.count * rounds) slices")
            slices.append(slice)
        }

        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        var results: [WriteMode: [(mbps: Double, resident: Double)]] = [:]
        var sliceIndex = 0
        for round in 0..<rounds {
            let order = round % 2 == 0 ? modes : modes.reversed()
            for mode in order {
                let slice = slices[sliceIndex]; sliceIndex += 1
                let folder = dest.appending(path: "\(round)-\(mode)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bytes = slice.reduce(Int64(0)) { $0 + $1.1 }
                let start = Date()
                for (url, _) in slice { try probeCopy(from: url, to: folder.appending(path: url.lastPathComponent), mode: mode) }
                let mbps = Double(bytes) / 1e6 / Date().timeIntervalSince(start)
                let residencies = try slice.map { try residency(folder.appending(path: $0.0.lastPathComponent)) }
                // Correctness: the copy must read back identical to the source.
                let fs = LocalFileSystem()
                let probe = slice[slice.count / 2].0
                #expect(try await fs.checksum(probe) == fs.checksum(folder.appending(path: probe.lastPathComponent)))
                results[mode, default: []].append((mbps, mean(residencies)))
                print("probe: round \(round + 1) \(mode.rawValue): \(fmt(mbps)) MB/s, \(mb(bytes)) MB, "
                      + "resident after copy \(pct(mean(residencies)))")
                try FileManager.default.removeItem(at: folder)
            }
        }

        // Same comparison with the card out of the way: sources already in memory,
        // so the destination's write path is the only thing being timed.
        let warm = slices[0].prefix(12).map(\.0)
        for url in warm { _ = try Data(contentsOf: url) }
        print("probe: write-only (sources in memory, \(warm.count) files):")
        for _ in 0..<rounds {
            for mode in modes {
                let folder = dest.appending(path: "warm-\(mode)-\(UUID().uuidString)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bytes = try warm.reduce(Int64(0)) { $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
                let start = Date()
                for url in warm { try probeCopy(from: url, to: folder.appending(path: url.lastPathComponent), mode: mode) }
                print("probe:   \(mode.rawValue): \(fmt(Double(bytes) / 1e6 / Date().timeIntervalSince(start))) MB/s")
                try FileManager.default.removeItem(at: folder)
            }
        }
    }
}

// MARK: - Network destinations

/// `copyExclusive` sets `F_NOCACHE` only on a destination `fstatfs` reports as
/// `MNT_LOCAL`. Network mounts are excluded on the strength of a claim in
/// `Docs/progress-performance.md` that reopening the file is what reaches the
/// server there — a claim the probe above never measured, because every arm of
/// it runs against a card and a local disk.
///
/// This arm measures it. mincore residency alone cannot settle it: pages the
/// client holds for an NFS file may or may not be described the way local ones
/// are. The server's own view is the ground truth, so each read-back is bracketed
/// by `nfsstat -c` and the READ RPCs are converted to bytes at the mount's
/// `rsize`. The source is generated locally and is deliberately uninteresting:
/// the question is what the destination read-back touches.
///
/// Opt-in:
///
///     CARDVAULT_CACHE_PROBE_NETWORK_DEST=/Volumes/share \
///     swift test --disable-sandbox --filter NetworkVerificationCacheProbe
@Suite("Verification cache residency on a network destination",
       .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_CACHE_PROBE_NETWORK_DEST"] != nil),
       .serialized)
struct NetworkVerificationCacheProbe {
    /// How the read-back is performed, to find one that reaches the server.
    enum ReadMode: String, CaseIterable {
        /// CardVault's own order: copy, carry the dates over, read back.
        case dates = "copy+dates"
        /// The same without the date write, to show what the SETATTR is worth.
        case noDates = "copy only"
        /// `F_NOCACHE` on the read handle. The local table above shows it does
        /// not evict an already-resident file; this asks whether NFS differs.
        case noCacheRead = "copy+dates, F_NOCACHE read"
        /// `F_FLUSH_DATA` on a handle to the file before reading it back.
        case flushData = "copy+dates, F_FLUSH_DATA"
        /// `msync(MS_INVALIDATE)` over a mapping of the copy, which asks for the
        /// cached pages to be dropped rather than merely flushed.
        case msyncInvalidate = "copy+dates, MS_INVALIDATE"
        /// `F_NOCACHE` on the *write* handle, which is what `copyExclusive`
        /// already does for local destinations and skips here. The claim that
        /// `F_NOCACHE` is no bypass was about the read side; a write that leaves
        /// nothing resident gives the read-back nothing to hit.
        case noCacheWrite = "F_NOCACHE write"
        /// The same, with the aligned raw-descriptor write path.
        case noCacheWriteAligned = "F_NOCACHE write, aligned"

        /// Which modes bypass `copyExclusive` to force the write-side hint on.
        fileprivate var writeMode: WriteMode? {
            switch self {
            case .noCacheWrite: .noCache
            case .noCacheWriteAligned: .noCacheAligned
            default: nil
            }
        }

        var appliesDates: Bool { self != .noDates }
    }

    @Test func networkResidencyAtVerification() async throws {
        let env = ProcessInfo.processInfo.environment
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_NETWORK_DEST"]),
                             directoryHint: .isDirectory)
        let fileBytes = Int64(env["CARDVAULT_CACHE_PROBE_FILE_BYTES"] ?? "") ?? 6 * 1_048_576
        let perMode = Int(env["CARDVAULT_CACHE_PROBE_FILES"] ?? "") ?? 24

        let facts = mountFacts(destParent)
        print("probe: destination \(destParent.path) local=\(facts.isLocal) fs=\(facts.fileSystem) "
              + "rsize=\(facts.readSize ?? 0)")
        // A local destination would be answering a different question: there
        // `copyExclusive` sets F_NOCACHE and the local arm already covers it.
        try #require(!facts.isLocal, "this arm needs a network mount; \(destParent.path) is local")

        // `nfsstat -c` is the only per-operation client counter macOS exposes, so
        // the server's own view is available on NFS and nowhere else. On SMB the
        // evidence is residency and read rate, which on NFS agreed with the RPC
        // count file for file, in every mode, which is what makes them usable here.
        let serverCounts = facts.fileSystem == "nfs"
        if serverCounts {
            let drift = try driftSample()
            print("probe: idle RPC drift over 2 s: Read +\(drift.read) Getattr +\(drift.getattr)")
        } else {
            print("probe: \(facts.fileSystem) exposes no per-operation counters; "
                  + "judging by mincore residency and read rate instead")
        }

        let sourceRoot = FileManager.default.temporaryDirectory
            .appending(path: "cardvault-netprobe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)",
                                        directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: dest)
        }

        // Pinned off, not inherited: the modes below exist to compare the cached
        // read-back against one that reaches the server, so the baseline has to
        // stay the pre-#108 behaviour whatever the default becomes. Taking the
        // default here silently turned every baseline mode into the fix.
        let fs = LocalFileSystem(keepNetworkCopiesOutOfCache: false)
        let creationSupported = await fs.supportsCreationDates(in: dest)
        print("probe: destination stores creation dates: \(creationSupported)")
        // Dates far from now, so a read-back cannot agree by coincidence.
        let taken = Date(timeIntervalSince1970: 1_500_000_000)

        var rows: [(mode: ReadMode, index: Int, resident: Double, reads: Int?,
                    serverFraction: Double?, mbps: Double, copyMBps: Double)] = []
        for mode in ReadMode.allCases {
            for index in 0..<perMode {
                let source = sourceRoot.appending(path: "\(mode.rawValue.replacing(" ", with: "-"))-\(index).CR3")
                try Data(repeating: UInt8(index &+ 1), count: Int(fileBytes)).write(to: source)
                let target = dest.appending(path: source.lastPathComponent)

                // The coordinator's order: hash the source, copy, then dates.
                let sum = try await fs.checksum(source, expectedSize: fileBytes)
                let copyStart = Date()
                if let writeMode = mode.writeMode {
                    try probeCopy(from: source, to: target, mode: writeMode)
                } else {
                    let failures = try await fs.copyExclusive(from: source, to: [target],
                                                              expectedSize: fileBytes, expectedChecksum: sum)
                    try #require(failures == [nil], "copy failed: \(String(describing: failures))")
                }
                let copyMBps = Double(fileBytes) / 1e6 / Date().timeIntervalSince(copyStart)
                if mode.appliesDates {
                    _ = try await fs.applyTimestamps(to: target, creationDate: taken, modificationDate: taken,
                                                     creationDatesSupported: creationSupported,
                                                     tolerance: TimestampTolerance.exact)
                }
                if mode == .flushData { flushData(target) }
                if mode == .msyncInvalidate { invalidate(target) }

                let resident = try residency(target)
                let before = try counters()
                let start = Date()
                switch mode {
                case .noCacheRead:
                    try readNetworkNoCache(target)
                default:
                    let readBack = try await fs.checksum(target, expectedSize: fileBytes)
                    #expect(readBack == sum)
                }
                let seconds = Date().timeIntervalSince(start)
                let after = try counters()

                // READ RPCs at the mount's rsize are what the server actually served.
                let reads = serverCounts ? after.read - before.read : nil
                let serverFraction = reads.map {
                    Double($0) * Double(facts.readSize ?? 32768) / Double(fileBytes)
                }
                rows.append((mode, index, resident, reads, serverFraction,
                             Double(fileBytes) / 1e6 / seconds, copyMBps))
                try? FileManager.default.removeItem(at: source)
            }
        }

        print("\nprobe: read-back of a \(mb(fileBytes)) MB copy, \(perMode) files per mode")
        print("probe:   mode                        file  mincore  READ RPCs  from server   read MB/s")
        for row in rows {
            let reads: String = row.reads.map { String($0) } ?? "n/a"
            let server: String = row.serverFraction.map { pct($0) } ?? "n/a"
            print("probe:   \(pad(row.mode.rawValue, 26))  \(pad(String(row.index), 4))  "
                  + "\(pad(pct(row.resident), 7))  \(pad(reads, 9))  \(pad(server, 11))  "
                  + "\(pad(fmt(row.mbps), 10))")
        }
        print("\nprobe: summary")
        print("probe:   mode                        mincore  from server  copy MB/s  read MB/s  whole by srv/cache")
        for mode in ReadMode.allCases {
            let slice = rows.filter { $0.mode == mode }
            guard !slice.isEmpty else { continue }
            // Falls back to residency where the counters do not exist. The two
            // agreed exactly on NFS, which is the warrant for substituting one.
            let fromServer = slice.map { $0.serverFraction ?? (1 - $0.resident) }
            let whole = fromServer.count { $0 >= 0.95 }
            let none = fromServer.count { $0 <= 0.05 }
            let reads = slice.map(\.mbps).sorted()
            let copies = slice.map(\.copyMBps).sorted()
            print("probe:   \(pad(mode.rawValue, 26))  \(pad(pct(mean(slice.map(\.resident))), 7))  "
                  + "\(pad(pct(mean(fromServer)), 11))  \(pad(fmt(copies[copies.count / 2]), 9))  "
                  + "\(pad(fmt(reads[reads.count / 2]), 9))  \(pad("\(whole)/\(none)", 6))")
        }
        print("probe: a mode whose \"from server\" is below 100% verified part of the file from memory.")
    }
}

/// Whether the destination is a local device, and the block size every read of it
/// costs a round trip at.
private func mountFacts(_ url: URL) -> (isLocal: Bool, fileSystem: String, readSize: Int?) {
    var st = statfs()
    guard statfs(url.path, &st) == 0 else { return (true, "unknown", nil) }
    let name = withUnsafePointer(to: st.f_fstypename) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
    }
    // `nfsstat -m` is the only place the negotiated rsize is reported; the
    // server may have talked the mount down from what was asked for.
    var readSize: Int?
    if let text = try? run("/usr/bin/nfsstat", ["-m"]) {
        for block in text.components(separatedBy: "\n\n") where block.contains(url.path) || block.contains(name) {
            if let match = block.firstMatch(of: /rsize=(\d+)/) { readSize = Int(match.1); break }
        }
    }
    return (st.f_flags & UInt32(MNT_LOCAL) != 0, name, readSize)
}

/// NFSv3 client RPC counts, which are per host rather than per mount: anything
/// else talking to a share adds to them, so the probe reports idle drift first.
private func counters() throws -> (read: Int, getattr: Int, setattr: Int) {
    let text = try run("/usr/bin/nfsstat", ["-c"])
    guard let sectionStart = text.range(of: "NFSv3 RPC Counts:")?.upperBound else { return (0, 0, 0) }
    let tail = text[sectionStart...]
    let sectionEnd = tail.range(of: "NLM RPC Counts:")?.lowerBound ?? tail.endIndex
    // The section is rows of labels each followed by a row of counts in the same
    // order, so labels accumulate until a number appears and the two are zipped.
    var values: [String: Int] = [:]
    var labels: [String] = []
    var numbers: [Int] = []
    func commit() {
        for (label, number) in zip(labels, numbers) { values[label] = number }
        labels = []
        numbers = []
    }
    for token in tail[..<sectionEnd].split(whereSeparator: \.isWhitespace).map(String.init) {
        if let number = Int(token) {
            numbers.append(number)
        } else {
            if !numbers.isEmpty { commit() }
            labels.append(token)
        }
    }
    commit()
    return (values["Read"] ?? 0, values["Getattr"] ?? 0, values["Setattr"] ?? 0)
}

private func driftSample() throws -> (read: Int, getattr: Int) {
    let before = try counters()
    Thread.sleep(forTimeInterval: 2)
    let after = try counters()
    return (after.read - before.read, after.getattr - before.getattr)
}

private func run(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// `F_NOCACHE` on the read side, with the read performed the way `checksum` does.
private func readNetworkNoCache(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    _ = fcntl(fd, F_NOCACHE, 1)
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while read(fd, &buffer, buffer.count) > 0 {}
}

/// Asks for the file's cached pages to be dropped. On a local mount this is the
/// nearest thing to eviction a process can request without unmounting.
private func invalidate(_ url: URL) {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_size > 0 else { return }
    let length = Int(st.st_size)
    guard let map = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return }
    defer { munmap(map, length) }
    _ = msync(map, length, MS_INVALIDATE)
}

private func flushData(_ url: URL) {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { return }
    defer { close(fd) }
    _ = fcntl(fd, F_FLUSH_DATA)
}

extension NetworkVerificationCacheProbe {
    /// What the coordinator records about each network read-back on a real share,
    /// end to end: once as shipped, where the write hint should leave nothing for
    /// eviction to do, and once with the hint withheld, which is the failure #111
    /// guards against, so eviction has to do the work and be seen doing it.
    ///
    ///     CARDVAULT_CACHE_PROBE_NETWORK_DEST=/Volumes/share \
    ///     swift test --disable-sandbox --filter NetworkVerificationCacheProbe/coordinatorRecordsReadBack
    @Test func coordinatorRecordsReadBack() async throws {
        let env = ProcessInfo.processInfo.environment
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_NETWORK_DEST"]),
                             directoryHint: .isDirectory)
        let fileBytes = Int(env["CARDVAULT_CACHE_PROBE_FILE_BYTES"] ?? "") ?? 6 * 1_048_576
        let count = Int(env["CARDVAULT_CACHE_PROBE_FILES"] ?? "") ?? 12
        let facts = mountFacts(destParent)
        try #require(!facts.isLocal, "this arm needs a network mount; \(destParent.path) is local")

        let sourceRoot = FileManager.default.temporaryDirectory
            .appending(path: "cardvault-readback-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceRoot.appending(path: "DCIM"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceRoot) }
        var files: [SourceFile] = []
        for index in 0..<count {
            let name = "DCIM/IMG_\(String(format: "%04d", index)).CR3"
            try Data(repeating: UInt8(index &+ 7), count: fileBytes).write(to: sourceRoot.appending(path: name))
            files.append(SourceFile(relativePath: name, byteCount: Int64(fileBytes), mediaKind: .raw))
        }

        for hint in [true, false] {
            let parent = destParent.appending(path: ".cardvault-readback-probe-\(UUID().uuidString)",
                                              directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: parent) }
            let destination = DestinationPlan(label: "Primary", rootPath: parent.path,
                                              volume: VolumeIdentity(displayName: destParent.lastPathComponent,
                                                                     fileSystem: facts.fileSystem, isLocal: false))
            let plan = TransferPlan(name: "probe", mode: .preserveCard, sourceRootPath: sourceRoot.path,
                                    sourceVolume: VolumeIdentity(displayName: "local", fileSystem: "apfs"),
                                    files: files, destinations: [destination])
            let coordinator = TransferCoordinator(fileSystem: LocalFileSystem(keepNetworkCopiesOutOfCache: hint))
            let start = Date()
            let outcome = try await coordinator.execute(plan: plan)
            let seconds = Date().timeIntervalSince(start)
            let manifest = try await ManifestStore().load(from: try #require(outcome.destinations[0].manifestURL))
            let readBacks = manifest.files.compactMap { $0.destinations[destination.id]?.networkReadBack }
            let tally = Dictionary(grouping: readBacks, by: \.self).mapValues(\.count)
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: " ")
            print("probe: \(facts.fileSystem) hint=\(hint ? "on " : "off") state=\(outcome.state) "
                  + "\(tally) memory=\(outcome.destinations[0].readBackFromMemoryFiles) "
                  + "\(fmt(Double(fileBytes * count) / 1e6 / seconds)) MB/s")
            #expect(outcome.state == .verified)
            #expect(readBacks.count == count)
            // Whatever the mount does with the hint, no copy may verify against memory
            // here: on both mounts measured in #109, eviction forced every byte from the server.
            #expect(!readBacks.contains(.clientMemory))
            if hint { #expect(readBacks.allSatisfy { $0 == .server }) }
        }
    }
}
